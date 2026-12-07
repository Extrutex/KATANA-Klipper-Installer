use super::system::{Cmd, Output, System};
use super::*;
use std::cell::{Cell, RefCell};
use std::os::unix::fs::symlink;
use std::os::unix::process::ExitStatusExt;
use std::process::ExitStatus;
use tempfile::TempDir;

// Recording host: git, virtualenv, pip, apt-get, sudo, systemctl and journalctl
// are never executed. Every absolute operand must be below the fixture root.
type Recorded = (String, Duration, Vec<(&'static str, &'static str)>);
type Case = (&'static str, fn(&Env), &'static str);

struct Fake {
    root: PathBuf,
    euid: u32,
    routes: Option<&'static str>,
    addresses: String,
    id_uid: Option<u32>,
    calls: RefCell<Vec<String>>,
    commands: RefCell<Vec<Recorded>>,
    failing: RefCell<Vec<&'static str>>,
    hanging: RefCell<Vec<&'static str>>,
    enabled: RefCell<String>,
    active: Cell<bool>,
    starts: Cell<bool>,
    incomplete_clone: Cell<bool>,
    /// Successful is-active polls before the service crashes.
    crash_after: Cell<Option<u32>>,
    clock: Cell<std::time::Instant>,
    active_state: RefCell<Option<&'static str>>,
}

impl Fake {
    fn new(root: &Path, euid: u32) -> Self {
        Self {
            root: root.to_owned(),
            euid,
            routes: Some("[]"),
            addresses: String::new(),
            id_uid: Some(euid),
            calls: RefCell::default(),
            commands: RefCell::default(),
            failing: RefCell::default(),
            hanging: RefCell::default(),
            enabled: RefCell::new("not-found".into()),
            active: Cell::new(false),
            starts: Cell::new(true),
            incomplete_clone: Cell::new(false),
            crash_after: Cell::new(None),
            active_state: RefCell::new(None),
            clock: Cell::new(std::time::Instant::now()),
        }
    }
    fn fail(&self, prefix: &'static str) {
        self.failing.borrow_mut().push(prefix);
    }
    fn calls(&self) -> Vec<String> {
        self.calls.borrow().clone()
    }
    fn render(&self, cmd: &Cmd) -> String {
        let root = self.root.to_string_lossy().into_owned();
        let mut words = vec![cmd.program.to_string_lossy().into_owned()];
        words.extend(cmd.args.iter().map(|a| a.to_string_lossy().into_owned()));
        let mut call = words
            .into_iter()
            .map(|w| {
                let w = w.replace(&root, "@");
                match w.find(".katana-clone-") {
                    Some(i) => {
                        let rest = &w[i..];
                        let end = rest.find('/').unwrap_or(rest.len());
                        format!("{}.katana-clone-*{}", &w[..i], &rest[end..])
                    }
                    None => w,
                }
            })
            .collect::<Vec<_>>()
            .join(" ");
        if cmd.program == "sh"
            && cmd
                .args
                .get(1)
                .is_some_and(|s| s == PUBLISH_NEW || s == CLASSIFY)
        {
            let action = if cmd.args[1] == PUBLISH_NEW {
                "publish"
            } else {
                "classify"
            };
            call = format!("{action} {}", call.rsplit_once(' ').unwrap().1);
        }
        if cmd.program == "sh" && cmd.args[1] == ENABLE {
            call = format!("systemctl enable {}", cmd.args[3].to_string_lossy());
        }
        if cmd.program == "sh" && cmd.args[1] == UNIT_LINKS {
            call = "unit-links".into();
        }
        if cmd.program == "sh" && cmd.args[1] == REMOVE_UNIT_LINK {
            call = "remove-unit-link".into();
        }
        if cmd.privileged {
            call = format!("sudo {call}");
        }
        call
    }
}

fn ok(stdout: impl Into<String>) -> Result<Output> {
    Ok(Output {
        status: ExitStatus::from_raw(0),
        stdout: stdout.into(),
    })
}

impl System for Fake {
    fn open_log(&self, _: &Path) -> Result<()> {
        Ok(())
    }
    fn euid(&self) -> u32 {
        self.euid
    }
    fn now(&self) -> std::time::Instant {
        self.clock.get()
    }
    fn pause(&self, duration: Duration) {
        self.clock.set(self.now() + duration);
    }
    fn progress(&self, _: &str) {}
    fn exec(&self, cmd: &Cmd, capture: bool) -> Result<Output> {
        for a in &cmd.args {
            let p = Path::new(a);
            if p.is_absolute() {
                assert!(p.starts_with(&self.root), "operand outside fixture: {p:?}");
            }
        }
        let call = self.render(cmd);
        self.calls.borrow_mut().push(call.clone());
        self.commands
            .borrow_mut()
            .push((call.clone(), cmd.timeout, cmd.env.clone()));
        if self.hanging.borrow().iter().any(|p| call.starts_with(p)) {
            return fail(format!(
                "{} timed out after {} s",
                cmd.label(),
                cmd.timeout.as_secs()
            ));
        }
        if self.failing.borrow().iter().any(|p| call.starts_with(p)) {
            return Ok(Output {
                status: ExitStatus::from_raw(1 << 8),
                stdout: String::new(),
            });
        }
        let program = cmd.program.to_string_lossy().into_owned();
        let a: Vec<&Path> = cmd.args.iter().map(Path::new).collect();
        match program.as_str() {
            "ip" => {
                assert!(capture && !cmd.privileged);
                assert_eq!(cmd.timeout, 3 * SECOND);
                return match call.as_str() {
                    "ip -j -4 route show default" => {
                        ok(self.routes.ok_or("cannot start ip: not found")?)
                    }
                    "ip -j addr show dev lan0" => ok(&self.addresses),
                    "ip -j -4 route show dev lan0" => ok(include_str!(
                        "../../tests/fixtures/moonraker-routes-v4.json"
                    )),
                    "ip -j -6 route show dev lan0" => ok(include_str!(
                        "../../tests/fixtures/moonraker-routes-v6.json"
                    )),
                    _ => panic!("unexpected query: {call}"),
                };
            }
            "id" => {
                return match self.id_uid {
                    Some(uid) => ok(format!("{uid}\n")),
                    None => Ok(Output {
                        status: ExitStatus::from_raw(1 << 8),
                        stdout: String::new(),
                    }),
                }
            }
            "git" => {
                let dest = a.last().unwrap();
                let origin = a[a.len() - 2].to_string_lossy();
                let files = if origin.contains("moonraker") {
                    Component::Moonraker.checkout_files()
                } else {
                    Component::Klipper.checkout_files()
                };
                for f in files
                    .iter()
                    .take(if self.incomplete_clone.get() { 1 } else { 2 })
                {
                    let path = dest.join(f);
                    fs::create_dir_all(path.parent().unwrap())?;
                    fs::write(path, "fixture")?;
                }
            }
            "virtualenv" => {
                let python = a.last().unwrap().join("bin/python");
                fs::create_dir_all(python.parent().unwrap())?;
                fs::write(&python, "#!/bin/sh\n")?;
                fs::set_permissions(&python, fs::Permissions::from_mode(0o755))?;
            }
            "tee" => fs::write(a[1], cmd.input.as_deref().unwrap())?,
            "chmod" => fs::set_permissions(a[2], fs::Permissions::from_mode(0o644))?,
            "cp" => {
                fs::copy(a[2], a[3])?;
            }
            "rm" => fs::remove_file(a[2])?,
            "rmdir" => fs::remove_dir(a[1])?,
            // Privileged view of a directory the user may not read.
            "sh" if cmd.args[1] == PUBLISH_NEW => {
                let mut file = OpenOptions::new()
                    .create_new(true)
                    .write(true)
                    .open(a.last().unwrap())?;
                file.write_all(cmd.input.as_ref().unwrap())?;
                file.set_permissions(fs::Permissions::from_mode(0o644))?;
            }
            "sh" if cmd.args[1] == UNIT_LINKS => {
                let link = self
                    .root
                    .join("systemd/multi-user.target.wants")
                    .join(a[3].file_name().unwrap());
                return ok(if link.is_symlink() {
                    format!(
                        "{}\0{}\0main\0END",
                        link.display(),
                        fs::read_link(&link)?.display()
                    )
                } else {
                    "END".into()
                });
            }
            "sh" if cmd.args[1] == REMOVE_UNIT_LINK => fs::remove_file(a[3])?,
            "sh" if cmd.args[1] == ENABLE => {
                let unit = self
                    .root
                    .join("systemd")
                    .join(format!("{}.service", a[3].display()));
                let wants = self.root.join("systemd/multi-user.target.wants");
                fs::create_dir_all(&wants)?;
                let link = wants.join(unit.file_name().unwrap());
                if !link.is_symlink() {
                    symlink(unit, link)?;
                }
            }
            "sh" | "sha256sum" => {
                let path = a.last().unwrap();
                let parent = path.parent().unwrap();
                let mode = fs::metadata(parent)?.permissions();
                fs::set_permissions(parent, fs::Permissions::from_mode(0o700))?;
                let result = if program == "sha256sum" {
                    format!(
                        "{:x}  {}\n",
                        Sha256::digest(fs::read(path)?),
                        path.display()
                    )
                } else {
                    assert_eq!(cmd.args[1], CLASSIFY);
                    match fs::symlink_metadata(path) {
                        Ok(m) if m.is_dir() => "directory",
                        Ok(m) if m.is_file() => "file",
                        Ok(_) => "other",
                        Err(e) if e.kind() == ErrorKind::NotFound => "missing",
                        Err(e) => return Err(e.into()),
                    }
                    .into()
                };
                fs::set_permissions(parent, mode)?;
                return ok(result);
            }
            "mkdir" => fs::create_dir(a[1])?,
            "journalctl" => return ok("moonraker[1]: boom\n"),
            "systemctl" => match a[0].to_str().unwrap() {
                "show" => {
                    let unit = self
                        .root
                        .join("systemd")
                        .join(format!("{}.service", a.last().unwrap().display()));
                    let load = if unit.exists() { "loaded" } else { "not-found" };
                    let prior = self.enabled.borrow();
                    let enabled = if prior.as_str() == "not-found" && unit.exists() {
                        "disabled"
                    } else {
                        &prior
                    };
                    let active = self.active_state.borrow().unwrap_or(if self.active.get() {
                        "active"
                    } else {
                        "inactive"
                    });
                    return ok(format!(
                        "LoadState={load}\nUnitFileState={enabled}\nActiveState={active}\nFragmentPath={}\n", unit.display()
                    ));
                }
                "--runtime" => {
                    assert_eq!(a[1], Path::new("enable"));
                    *self.enabled.borrow_mut() = "enabled-runtime".into();
                }
                "is-active" => {
                    if let Some(left) = self.crash_after.get() {
                        if left == 0 {
                            self.active.set(false);
                        } else {
                            self.crash_after.set(Some(left - 1));
                        }
                    }
                    return Ok(Output {
                        status: ExitStatus::from_raw(if self.active.get() { 0 } else { 3 << 8 }),
                        stdout: String::new(),
                    });
                }
                "disable" => *self.enabled.borrow_mut() = "disabled".into(),
                "restart" => self.active.set(self.starts.get()),
                "stop" => self.active.set(false),
                "daemon-reload" | "apt-get" => {}
                other => panic!("unexpected systemctl {other}"),
            },
            p if p.ends_with("/bin/python") => assert!(Path::new(p).is_file()),
            "apt-get" => {}
            other => panic!("unexpected program {other}"),
        }
        ok("")
    }
}

struct Env {
    _dir: TempDir,
    root: PathBuf,
    fake: Fake,
}

fn install(options: &Options, sys: &Fake, overwrite: bool, now: u64) -> Result<String> {
    let _guard = crate::INSTALL_FD_GUARD.read().unwrap();
    super::install(options, sys, overwrite, now).map(|(detail, _)| detail)
}

impl Env {
    fn new() -> Self {
        let dir = TempDir::new().unwrap();
        let root = fs::canonicalize(dir.path()).unwrap();
        for d in ["home", "systemd"] {
            fs::create_dir(root.join(d)).unwrap();
        }
        let mut uid = fs::metadata(root.join("home")).unwrap().uid();
        if uid == 0 {
            // Tests running as root model an ordinary account.
            std::os::unix::fs::chown(root.join("home"), Some(1000), None).unwrap();
            uid = 1000;
        }
        let fake = Fake::new(&root, uid);
        Self {
            _dir: dir,
            root,
            fake,
        }
    }
    fn p(&self, rel: &str) -> PathBuf {
        self.root.join(rel)
    }
    fn args(&self, c: Component, extra: &[&str]) -> Vec<String> {
        let r = self.root.display();
        let mut args = vec![
            "--home".to_owned(),
            format!("{r}/home"),
            "--data-dir".into(),
            format!("{r}/home/printer_data"),
            "--service".into(),
            c.name().into(),
            "--user".into(),
            "pi".into(),
            "--systemd-dir".into(),
            format!("{r}/systemd"),
            "--log-file".into(),
            format!("{r}/install.log"),
        ];
        if c == Component::Moonraker {
            args.extend([
                "--port".into(),
                "7125".into(),
                "--polkit-dir".into(),
                format!("{r}/polkit"),
            ]);
        }
        args.extend(extra.iter().map(|s| s.to_string()));
        args
    }
    fn options(&self, c: Component, extra: &[&str]) -> Options {
        Options::parse(c, &self.args(c, extra)).unwrap()
    }
    fn apply(&self, c: Component, overwrite: bool) -> Result<String> {
        install(
            &self.options(c, &["--yes"]),
            &self.fake,
            overwrite,
            1700000000,
        )
    }
    fn plan(&self, c: Component, overwrite: bool) -> Result<String> {
        install(&self.options(c, &["--dry-run"]), &self.fake, overwrite, 0)
    }
    // An existing complete checkout and virtualenv, as after an earlier run.
    fn installed(&self, c: Component) {
        for f in c.checkout_files() {
            let path = self.p("home").join(c.name()).join(f);
            fs::create_dir_all(path.parent().unwrap()).unwrap();
            fs::write(path, "existing").unwrap();
        }
        let python = self.p("home").join(c.env_name()).join("bin/python");
        fs::create_dir_all(python.parent().unwrap()).unwrap();
        fs::write(&python, "").unwrap();
        fs::set_permissions(&python, fs::Permissions::from_mode(0o755)).unwrap();
    }
    fn tree(&self) -> Vec<PathBuf> {
        let mut out = Vec::new();
        let mut pending = vec![self.root.clone()];
        while let Some(dir) = pending.pop() {
            for e in fs::read_dir(dir).unwrap() {
                let path = e.unwrap().path();
                if path.is_dir() && !path.is_symlink() {
                    pending.push(path.clone());
                }
                out.push(path);
            }
        }
        out.sort();
        out
    }
}

fn err(r: Result<String>) -> String {
    r.expect_err("expected a refusal").to_string()
}

fn klipper_sequence() -> Vec<&'static str> {
    vec![
        "id -u -- pi",
        "systemctl show --all --property=LoadState,UnitFileState,ActiveState,FragmentPath klipper",
        "id -u -- pi",
        "systemctl show --all --property=LoadState,UnitFileState,ActiveState,FragmentPath klipper",
        "sudo apt-get -o DPkg::Lock::Timeout=60 update -qq",
        "sudo apt-get -o DPkg::Lock::Timeout=60 install -y virtualenv python3-dev libffi-dev build-essential libncurses-dev libusb-dev avrdude gcc-avr binutils-avr avr-libc stm32flash libnewlib-arm-none-eabi gcc-arm-none-eabi binutils-arm-none-eabi libusb-1.0-0-dev",
        "git -c http.lowSpeedLimit=1000 -c http.lowSpeedTime=60 clone -- https://github.com/Klipper3d/klipper.git @/home/.katana-clone-*/klipper",
        "virtualenv -p python3 -- @/home/klippy-env",
        "@/home/klippy-env/bin/python -m pip install --disable-pip-version-check --no-input --timeout 60 -r @/home/klipper/scripts/klippy-requirements.txt",
        "systemctl show --all --property=LoadState,UnitFileState,ActiveState,FragmentPath klipper",
        "systemctl show --all --property=LoadState,UnitFileState,ActiveState,FragmentPath klipper",
        "sudo publish @/systemd/klipper.service",
        "sudo systemctl daemon-reload",
        "systemctl show --all --property=LoadState,UnitFileState,ActiveState,FragmentPath klipper",
        "sudo unit-links",
        "sudo systemctl enable klipper",
        "sudo unit-links",
        "systemctl show --all --property=LoadState,UnitFileState,ActiveState,FragmentPath klipper",
        "sudo systemctl restart klipper",
    ]
}

#[test]
fn klipper_fresh_install_matches_bash_sequence_and_files() {
    let env = Env::new();
    let detail = env.apply(Component::Klipper, false).unwrap();
    assert_eq!(env.fake.calls(), klipper_sequence());
    assert!(
        detail.starts_with("Klipper instance 'klipper' ready"),
        "{detail}"
    );
    let home = env.p("home");
    let data = home.join("printer_data");
    let unit = fs::read_to_string(env.p("systemd/klipper.service")).unwrap();
    assert!(unit.contains("User=pi\n"));
    assert!(unit.contains(&format!(
        "ExecStart={h}/klippy-env/bin/python {h}/klipper/klippy/klippy.py {d}/config/printer.cfg -l {d}/logs/klippy.log -a {d}/comms/klippy.sock\n",
        h = home.display(),
        d = data.display()
    )));
    for d in ["config", "logs", "comms", "gcodes"] {
        assert!(data.join(d).is_dir());
    }
    assert!(!data.join("systemd").exists());
    assert_eq!(
        fs::read_to_string(data.join("config/printer.cfg")).unwrap(),
        PRINTER_CFG
    );
    assert!(home.join("klipper/klippy/klippy.py").is_file());
    assert!(!fs::read_dir(&home).unwrap().any(|e| e
        .unwrap()
        .file_name()
        .to_string_lossy()
        .starts_with(".katana-clone-")));
}

#[test]
fn network_commands_carry_deadlines_and_no_prompts() {
    let env = Env::new();
    env.apply(Component::Moonraker, false).unwrap();
    for (call, timeout, vars) in env.fake.commands.borrow().iter() {
        assert!(timeout.as_secs() > 0 && timeout.as_secs() <= 3600, "{call}");
        if call.starts_with("git ") {
            assert!(
                call.contains("http.lowSpeedLimit=1000") && call.contains("http.lowSpeedTime=60")
            );
            assert_eq!(vars, &[("GIT_TERMINAL_PROMPT", "0")]);
        }
        if call.contains(" -m pip ") {
            assert!(
                call.contains("--timeout 60") && call.contains("--no-input"),
                "{call}"
            );
        }
        if call.contains("apt-get") {
            assert!(call.contains("DPkg::Lock::Timeout=60"));
        }
    }
}

#[test]
fn plan_reads_account_and_service_state_and_writes_nothing() {
    for c in [Component::Klipper, Component::Moonraker] {
        let env = Env::new();
        let before = env.tree();
        let detail = env.plan(c, false).unwrap();
        let mut expected = vec!["id -u -- pi".to_owned(), format!(
            "systemctl show --all --property=LoadState,UnitFileState,ActiveState,FragmentPath {}", c.name())];
        if c == Component::Moonraker {
            expected.push("ip -j -4 route show default".into());
        }
        assert_eq!(env.fake.calls(), expected);
        assert_eq!(env.tree(), before);
        assert!(detail.starts_with("Plan: clone "), "{detail}");
        assert!(detail.contains(&format!(
            "create {}",
            env.p("systemd")
                .join(format!("{}.service", c.name()))
                .display()
        )));
    }
}

#[test]
fn second_run_reuses_checkout_and_leaves_identical_unit_alone() {
    let env = Env::new();
    env.apply(Component::Klipper, false).unwrap();
    let cfg = env.p("home/printer_data/config/printer.cfg");
    fs::write(&cfg, "[printer]\nkinematics: corexy\n").unwrap();
    env.fake.calls.borrow_mut().clear();
    let detail = env.apply(Component::Klipper, false).unwrap();
    let calls = env.fake.calls();
    assert!(!calls
        .iter()
        .any(|c| c.starts_with("git") || c.starts_with("virtualenv") || c.contains("tee")));
    // Bash parity: requirements go into a new virtualenv only.
    assert!(!calls.iter().any(|c| c.contains("-m pip install")));
    assert!(calls.contains(&"sudo systemctl enable klipper".to_owned()));
    assert!(detail.contains("unchanged"), "{detail}");
    assert_eq!(
        fs::read_to_string(cfg).unwrap(),
        "[printer]\nkinematics: corexy\n"
    );
}

#[test]
fn klipper_dependency_failure_stops_before_any_change() {
    let env = Env::new();
    env.fake
        .fail("sudo apt-get -o DPkg::Lock::Timeout=60 install");
    let e = err(env.apply(Component::Klipper, false));
    assert!(e.contains("required build dependencies are missing"), "{e}");
    assert!(!env.p("home/klipper").exists() && !env.p("systemd/klipper.service").exists());
    assert!(!env.p("home/printer_data").exists());
}

#[test]
fn package_list_failure_is_a_warning() {
    let env = Env::new();
    env.fake
        .fail("sudo apt-get -o DPkg::Lock::Timeout=60 update");
    let detail = env.apply(Component::Klipper, false).unwrap();
    assert!(
        detail.contains("warnings: package list update failed"),
        "{detail}"
    );
}

#[test]
fn moonraker_package_failure_is_tolerated_like_bash() {
    let env = Env::new();
    env.fake.active.set(false);
    env.fake
        .fail("sudo apt-get -o DPkg::Lock::Timeout=60 install");
    let detail = env.apply(Component::Moonraker, false).unwrap();
    assert!(
        detail.contains("some Moonraker system packages were unavailable"),
        "{detail}"
    );
}

#[test]
fn failed_or_timed_out_clone_leaves_no_checkout() {
    for hang in [false, true] {
        let env = Env::new();
        if hang {
            env.fake.hanging.borrow_mut().push("git ");
        } else {
            env.fake.fail("git ");
        }
        let e = err(env.apply(Component::Klipper, false));
        assert!(
            e.contains("cloning https://github.com/Klipper3d/klipper.git failed"),
            "{e}"
        );
        assert_eq!(e.contains("timed out after 900 s"), hang, "{e}");
        let names: Vec<String> = fs::read_dir(env.p("home"))
            .unwrap()
            .map(|e| e.unwrap().file_name().to_string_lossy().into_owned())
            .collect();
        assert!(names.is_empty(), "{names:?}");
        assert!(!env.fake.calls().iter().any(|c| c.starts_with("virtualenv")));
    }
}

#[test]
fn incomplete_clone_is_not_moved_into_place() {
    let env = Env::new();
    env.fake.incomplete_clone.set(true);
    let e = err(env.apply(Component::Klipper, false));
    assert!(
        e.contains("lacks klippy/klippy.py or scripts/klippy-requirements.txt"),
        "{e}"
    );
    assert!(!env.p("home/klipper").exists());
}

#[test]
fn foreign_directories_are_refused_in_plan_and_apply() {
    let cases: [Case; 4] = [
        (
            "klipper",
            |e| fs::create_dir_all(e.p("home/klipper/src")).unwrap(),
            "is not a Klipper checkout",
        ),
        (
            "env",
            |e| fs::create_dir_all(e.p("home/klippy-env")).unwrap(),
            "has no bin/python",
        ),
        (
            "data",
            |e| {
                fs::create_dir_all(e.p("home/printer_data")).unwrap();
                fs::write(e.p("home/printer_data/logs"), "").unwrap();
            },
            "is not a directory",
        ),
        (
            "unit symlink",
            |e| symlink("/dev/null", e.p("systemd/klipper.service")).unwrap(),
            "masked or linked",
        ),
    ];
    for (name, setup, message) in cases {
        let env = Env::new();
        setup(&env);
        let before = env.tree();
        for overwrite in [false, true] {
            assert!(
                err(env.plan(Component::Klipper, overwrite)).contains(message),
                "{name}"
            );
            assert!(
                err(env.apply(Component::Klipper, overwrite)).contains(message),
                "{name}"
            );
        }
        assert_eq!(env.tree(), before, "{name}");
        assert!(
            env.fake.calls().iter().all(|c| c == "id -u -- pi"),
            "{name}"
        );
    }
}

#[test]
fn account_checks_refuse_root_strangers_and_foreign_homes() {
    let env = Env::new();
    let uid = env.fake.euid;
    let mut fake = Fake::new(&env.root, 0);
    fake.id_uid = Some(0);
    let o = env.options(Component::Klipper, &["--yes"]);
    assert!(err(install(&o, &fake, false, 0)).contains("refusing to install as root"));
    let mut fake = Fake::new(&env.root, uid);
    fake.id_uid = Some(uid + 1);
    assert!(err(install(&o, &fake, false, 0)).contains("--user pi is not the invoking account"));
    fake.id_uid = None;
    assert!(err(install(&o, &fake, false, 0)).contains("is not the invoking account"));
    let fake = Fake::new(&env.root, uid + 1);
    assert!(err(install(&o, &fake, false, 0)).contains("owned by the invoking account"));
}

#[test]
fn apply_requires_yes_and_runs_nothing_without_it() {
    let env = Env::new();
    let o = env.options(Component::Klipper, &[]);
    assert_eq!(
        err(install(&o, &env.fake, true, 0)),
        "installation requires --yes"
    );
    assert!(env.fake.calls().is_empty());
}

#[test]
fn pip_failure_removes_a_new_virtualenv_but_keeps_an_existing_one() {
    let env = Env::new();
    env.fake.fail("@/home/klippy-env/bin/python");
    let e = err(env.apply(Component::Klipper, false));
    assert!(
        e.contains("Klipper requirements installation failed"),
        "{e}"
    );
    assert!(!env.p("home/klippy-env").exists());
    assert!(env.p("home/klipper").is_dir(), "a complete clone is kept");
    assert!(!env.p("systemd/klipper.service").exists());

    let env = Env::new();
    env.installed(Component::Moonraker);
    env.fake.fail("@/home/moonraker-env/bin/python");
    err(env.apply(Component::Moonraker, false));
    assert!(env.p("home/moonraker-env/bin/python").is_file());

    // Bash parity: a reused Klipper virtualenv gets no pip run at all.
    let env = Env::new();
    env.installed(Component::Klipper);
    env.fake.fail("@/home/klippy-env/bin/python");
    env.apply(Component::Klipper, false).unwrap();
}

#[test]
fn virtualenv_failure_is_fatal() {
    let env = Env::new();
    env.fake.fail("virtualenv");
    let e = err(env.apply(Component::Klipper, false));
    assert!(
        e.contains("virtualenv @/home/klippy-env failed") || e.contains("virtualenv"),
        "{e}"
    );
    assert!(!env.p("home/klippy-env").exists());
}

#[test]
fn changed_unit_needs_overwrite_and_is_backed_up() {
    let env = Env::new();
    env.installed(Component::Klipper);
    let unit = env.p("systemd/klipper.service");
    fs::write(&unit, "[Service]\nExecStart=/opt/other\n").unwrap();
    let e = err(env.plan(Component::Klipper, false));
    assert!(
        e.contains("requires KATANA_ALLOW_DESTRUCTIVE=overwrite") && e.contains("klipper.service"),
        "{e}"
    );
    err(env.apply(Component::Klipper, false));
    assert_eq!(
        fs::read_to_string(&unit).unwrap(),
        "[Service]\nExecStart=/opt/other\n"
    );
    assert!(env
        .plan(Component::Klipper, true)
        .unwrap()
        .contains("replace "));
    let detail = env.apply(Component::Klipper, true).unwrap();
    assert!(detail.contains("previous files at"), "{detail}");
    assert_eq!(
        fs::read_to_string(backup_path(&unit)).unwrap(),
        "[Service]\nExecStart=/opt/other\n"
    );
    assert!(fs::read_to_string(&unit).unwrap().contains("klippy.py"));
}

#[test]
fn enable_failure_rolls_back_a_new_unit() {
    let env = Env::new();
    env.fake.fail("sudo systemctl enable");
    let e = err(env.apply(Component::Klipper, false));
    assert!(
        e.contains("could not enable klipper") && e.contains("restored"),
        "{e}"
    );
    assert!(!env.p("systemd/klipper.service").exists());
    let calls = env.fake.calls();
    let tail: Vec<&str> = calls
        .iter()
        .rev()
        .take(3)
        .rev()
        .map(String::as_str)
        .collect();
    assert_eq!(
        tail,
        [
            "sudo unit-links",
            "sudo rm -f -- @/systemd/klipper.service",
            "sudo systemctl daemon-reload"
        ]
    );
}

#[test]
fn enable_failure_restores_a_replaced_unit_and_running_service() {
    let env = Env::new();
    env.installed(Component::Klipper);
    let unit = env.p("systemd/klipper.service");
    fs::write(&unit, "old unit\n").unwrap();
    *env.fake.enabled.borrow_mut() = "enabled".into();
    env.fake.active.set(true);
    env.fake.fail("sudo systemctl enable");
    let e = err(env.apply(Component::Klipper, true));
    assert!(e.contains("restored"), "{e}");
    assert_eq!(fs::read_to_string(&unit).unwrap(), "old unit\n");
    let calls = env.fake.calls();
    assert!(
        !calls.iter().any(
            |c| c.starts_with("sudo systemctl disable") || c.starts_with("sudo systemctl stop")
        ),
        "{calls:?}"
    );
    assert_eq!(calls.last().unwrap(), "sudo systemctl restart klipper");
}

#[test]
fn failed_rollback_names_the_backup() {
    let env = Env::new();
    env.installed(Component::Klipper);
    let unit = env.p("systemd/klipper.service");
    fs::write(&unit, "old unit\n").unwrap();
    env.fake.fail("sudo systemctl enable");
    env.fake.fail("sudo systemctl daemon-reload");
    let e = err(env.apply(Component::Klipper, true));
    assert!(
        e.contains("rollback incomplete") && e.contains("klipper.service.katana-bak"),
        "{e}"
    );
}

#[test]
fn klipper_start_failure_is_tolerated_like_bash() {
    let env = Env::new();
    env.fake.fail("sudo systemctl restart");
    let detail = env.apply(Component::Klipper, false).unwrap();
    assert!(detail.contains("did not start yet"), "{detail}");
    assert!(env.p("systemd/klipper.service").is_file());
}

#[test]
fn existing_printer_cfg_and_dangling_symlink_are_never_written() {
    let env = Env::new();
    let config = env.p("home/printer_data/config");
    fs::create_dir_all(&config).unwrap();
    symlink(env.p("elsewhere.cfg"), config.join("printer.cfg")).unwrap();
    let detail = env.apply(Component::Klipper, false).unwrap();
    assert!(detail.contains("kept "), "{detail}");
    assert!(!env.p("elsewhere.cfg").exists());
}

fn moonraker_tail() -> Vec<&'static str> {
    vec![
        "systemctl show --all --property=LoadState,UnitFileState,ActiveState,FragmentPath moonraker",
        "sudo mkdir -- @/polkit",
        "sudo mkdir -- @/polkit/rules.d",
        "sudo mkdir -- @/polkit/localauthority",
        "sudo mkdir -- @/polkit/localauthority/50-local.d",
        "systemctl show --all --property=LoadState,UnitFileState,ActiveState,FragmentPath moonraker",
        "sudo publish @/systemd/moonraker.service",
        "sudo publish @/polkit/rules.d/moonraker.rules",
        "sudo publish @/polkit/localauthority/50-local.d/moonraker.pkla",
        "sudo systemctl daemon-reload",
        "systemctl show --all --property=LoadState,UnitFileState,ActiveState,FragmentPath moonraker",
        "sudo unit-links",
        "sudo systemctl enable moonraker",
        "sudo unit-links",
        "systemctl show --all --property=LoadState,UnitFileState,ActiveState,FragmentPath moonraker",
        "sudo systemctl restart moonraker",
        "systemctl is-active --quiet moonraker",
        "systemctl is-active --quiet moonraker",
        "systemctl is-active --quiet moonraker",
    ]
}

#[test]
fn moonraker_fresh_install_writes_config_unit_and_polkit() {
    let env = Env::new();
    let detail = env.apply(Component::Moonraker, false).unwrap();
    assert!(
        detail.starts_with("Moonraker 'moonraker' is running on port 7125"),
        "{detail}"
    );
    let calls = env.fake.calls();
    assert_eq!(&calls[7..10], [
        "git -c http.lowSpeedLimit=1000 -c http.lowSpeedTime=60 clone -- https://github.com/Arksine/moonraker.git @/home/.katana-clone-*/moonraker",
        "virtualenv -p python3 -- @/home/moonraker-env",
        "@/home/moonraker-env/bin/python -m pip install --disable-pip-version-check --no-input --timeout 60 --upgrade pip setuptools wheel",
    ]);
    assert_eq!(&calls[11..], moonraker_tail());
    let data = env.p("home/printer_data");
    let conf = fs::read_to_string(data.join("config/moonraker.conf")).unwrap();
    assert!(conf.contains("port = 7125\n"));
    assert!(conf.contains(&format!(
        "klippy_uds_address = {}/comms/klippy.sock\n",
        data.display()
    )));
    assert!(data.join("systemd").is_dir());
    let rules = fs::read_to_string(env.p("polkit/rules.d/moonraker.rules")).unwrap();
    assert!(rules.contains("subject.user == \"pi\")"));
    let pkla =
        fs::read_to_string(env.p("polkit/localauthority/50-local.d/moonraker.pkla")).unwrap();
    assert!(pkla.contains("Identity=unix-user:pi\n"));
    let unit = fs::read_to_string(env.p("systemd/moonraker.service")).unwrap();
    assert!(unit.contains(&format!("-d {}\n", data.display())));
}

const ROUTE: &str = r#"[{"dst":"default","dev":"lan0"}]"#;
const ADDRESSES: &str = include_str!("../../tests/fixtures/moonraker-addresses.json");

#[test]
fn same_default_interface_renders_only_eligible_prefixes_in_network_order() {
    let mut env = Env::new();
    env.fake.routes = Some(r#"[{"dev":"lan0","metric":10},{"dev":"lan0","metric":100}]"#);
    env.fake.addresses = ADDRESSES.into();
    env.apply(Component::Moonraker, false).unwrap();
    let conf = fs::read_to_string(env.p("home/printer_data/config/moonraker.conf")).unwrap();
    let (_, entries) = conf.split_once("trusted_clients =\n").unwrap();
    assert_eq!(
        entries.split_once("cors_domains").unwrap().0,
        "    127.0.0.1\n    ::1\n    10.23.42.0/24\n    172.16.0.0/16\n    192.168.3.0/24\n    fd01:2:3:4::/64\n"
    );
}

#[test]
fn uncertain_discovery_discards_every_network_and_explains_recovery() {
    for (routes, addresses, reason) in [
        (None, "", "ip unavailable"),
        (Some("[]"), "", "no IPv4 default route"),
        (
            Some(r#"[{"dev":"lan0"},{"dev":"lan1"}]"#),
            "",
            "different interfaces",
        ),
        (
            Some(r#"[{"nexthops":[{"dev":"lan0"},{"dev":"lan1"}]}]"#),
            "",
            "different interfaces",
        ),
        (Some("{"), "", "invalid ip JSON"),
        (Some(ROUTE), "{", "invalid ip JSON"),
        (
            Some(ROUTE),
            r#"[{"ifname":"lan1","addr_info":[]}]"#,
            "unexpected interface",
        ),
        (
            Some(ROUTE),
            r#"[{"ifname":"lan0","addr_info":[]}]"#,
            "no eligible",
        ),
        (
            Some(ROUTE),
            r#"[{"ifname":"lan0","addr_info":[{"family":"inet","local":"192.0.2.2","prefixlen":24,"scope":"global"},{}]}]"#,
            "invalid address",
        ),
    ] {
        let mut env = Env::new();
        env.fake.routes = routes;
        env.fake.addresses = addresses.into();
        let trust = trust::select(&env.fake, None);
        assert_eq!(trust.clients, ["127.0.0.1", "::1"]);
        let warning = trust.warning.unwrap();
        for part in [
            reason,
            "[authorization] trusted_clients",
            "--trusted-clients",
        ] {
            assert!(warning.contains(part), "{warning}");
        }
    }
}

#[test]
fn rejects_truncated_and_unsuccessful_address_results() {
    let mut env = Env::new();
    env.fake.routes = Some(ROUTE);
    env.fake.addresses = format!("{ADDRESSES}{}", " ".repeat(256 * 1024));
    for reason in ["size limit", "query failed"] {
        let result = trust::select(&env.fake, None);
        assert_eq!(result.clients, ["127.0.0.1", "::1"]);
        assert!(result.warning.unwrap().contains(reason));
        env.fake.fail("ip -j addr");
    }
}

#[test]
fn override_requires_explicit_nonzero_network_prefixes() {
    for value in [
        "",
        "127.0.0.1",
        "::/0",
        "0.0.0.0/0",
        "192.0.2.1/24",
        "192.0.2.0/33",
        "::1/129",
        "192.0.2.0/24,",
        "::1/+128",
        "fd00::%dev/64",
    ] {
        assert!(trust::explicit(value).is_err(), "{value}");
    }
    let networks = trust::explicit("::1/128,2001:db8::/64,192.0.2.0/24,127.0.0.1/32").unwrap();
    assert_eq!(
        networks,
        ["127.0.0.1", "::1", "192.0.2.0/24", "2001:db8::/64"]
    );
    let env = Env::new();
    let result = trust::select(&env.fake, Some(&networks));
    assert_eq!(result.clients, networks);
    assert!(result.warning.is_none() && env.fake.calls().is_empty());
}

#[test]
fn moonraker_conf_valid_is_kept_broken_is_preserved() {
    let env = Env::new();
    let config = env.p("home/printer_data/config");
    fs::create_dir_all(&config).unwrap();
    let conf = config.join("moonraker.conf");
    let valid =
        "[server]\nhost: 0.0.0.0\nport: 7200\n\n[authorization]\ntrusted_clients:\n  127.0.0.1\n";
    fs::write(&conf, valid).unwrap();
    assert!(env
        .plan(Component::Moonraker, false)
        .unwrap()
        .contains("keep "));
    env.apply(Component::Moonraker, false).unwrap();
    assert_eq!(fs::read_to_string(&conf).unwrap(), valid);

    fs::write(&conf, "no section here\n").unwrap();
    assert!(env
        .plan(Component::Moonraker, false)
        .unwrap()
        .contains("regenerate "));
    let detail = env.apply(Component::Moonraker, false).unwrap();
    assert!(
        detail.contains("existing moonraker.conf was invalid"),
        "{detail}"
    );
    assert_eq!(
        fs::read_to_string(config.join("moonraker.conf.broken.1700000000")).unwrap(),
        "no section here\n"
    );
    assert!(fs::read_to_string(&conf).unwrap().contains("port = 7125"));
}

#[test]
fn unreadable_or_special_moonraker_conf_is_left_unchanged() {
    let env = Env::new();
    let config = env.p("home/printer_data/config");
    fs::create_dir_all(config.join("moonraker.conf")).unwrap();
    assert!(err(env.plan(Component::Moonraker, false)).contains("is not a regular file"));
    fs::remove_dir(config.join("moonraker.conf")).unwrap();
    if rustix::process::geteuid().as_raw() != 0 {
        let conf = config.join("moonraker.conf");
        fs::write(&conf, "[server]\n").unwrap();
        fs::set_permissions(&conf, fs::Permissions::from_mode(0o000)).unwrap();
        let e = err(env.apply(Component::Moonraker, false));
        assert!(e.contains("leaving it unchanged"), "{e}");
        assert!(env.fake.calls().iter().all(|c| c == "id -u -- pi"));
        fs::set_permissions(&conf, fs::Permissions::from_mode(0o644)).unwrap();
        assert_eq!(fs::read_dir(&config).unwrap().count(), 1);
    }
}

#[test]
fn moonraker_bootstrap_failure_removes_new_virtualenv() {
    let env = Env::new();
    env.fake.fail("@/home/moonraker-env/bin/python -m pip install --disable-pip-version-check --no-input --timeout 60 --upgrade");
    let e = err(env.apply(Component::Moonraker, false));
    assert!(e.contains("cannot bootstrap pip/setuptools/wheel"), "{e}");
    assert!(!env.p("home/moonraker-env").exists());
    assert!(!env.p("systemd/moonraker.service").exists());
}

#[test]
fn moonraker_health_failure_reports_journal_and_rolls_back() {
    let env = Env::new();
    env.fake.starts.set(false);
    let e = err(env.apply(Component::Moonraker, false));
    assert!(
        e.contains("did not stay active for 3 s within 15 s") && e.contains("moonraker[1]: boom"),
        "{e}"
    );
    assert!(e.contains("restored"), "{e}");
    let calls = env.fake.calls();
    assert_eq!(
        calls
            .iter()
            .filter(|c| *c == "systemctl is-active --quiet moonraker")
            .count(),
        14
    );
    assert!(!env.p("systemd/moonraker.service").exists());
    assert!(!env.p("polkit/rules.d/moonraker.rules").exists());
    let tail: Vec<&str> = calls
        .iter()
        .rev()
        .take(10)
        .rev()
        .map(String::as_str)
        .collect();
    assert_eq!(
        tail,
        [
            "sudo systemctl stop moonraker",
            "sudo remove-unit-link",
            "sudo rm -f -- @/polkit/localauthority/50-local.d/moonraker.pkla",
            "sudo rm -f -- @/polkit/rules.d/moonraker.rules",
            "sudo rm -f -- @/systemd/moonraker.service",
            "sudo rmdir -- @/polkit/localauthority/50-local.d",
            "sudo rmdir -- @/polkit/localauthority",
            "sudo rmdir -- @/polkit/rules.d",
            "sudo rmdir -- @/polkit",
            "sudo systemctl daemon-reload",
        ]
    );
    assert!(!env.p("polkit").exists());
    // A clean rerun is possible: nothing is left that needs consent.
    env.fake.starts.set(true);
    env.apply(Component::Moonraker, false).unwrap();
}

#[test]
fn moonraker_health_failure_restores_previous_working_service() {
    let env = Env::new();
    env.installed(Component::Moonraker);
    fs::write(env.p("systemd/moonraker.service"), "previous unit\n").unwrap();
    *env.fake.enabled.borrow_mut() = "enabled".into();
    env.fake.active.set(true);
    env.fake.starts.set(false);
    let e = err(env.apply(Component::Moonraker, true));
    assert!(e.contains("restored"), "{e}");
    assert_eq!(
        fs::read_to_string(env.p("systemd/moonraker.service")).unwrap(),
        "previous unit\n"
    );
    assert_eq!(
        env.fake.calls().last().unwrap(),
        "sudo systemctl restart moonraker"
    );
}

#[test]
fn changed_polkit_rule_needs_overwrite() {
    let env = Env::new();
    fs::create_dir_all(env.p("polkit/rules.d")).unwrap();
    fs::write(env.p("polkit/rules.d/moonraker.rules"), "// other rule\n").unwrap();
    let e = err(env.plan(Component::Moonraker, false));
    assert!(
        e.contains("moonraker.rules requires KATANA_ALLOW_DESTRUCTIVE=overwrite"),
        "{e}"
    );
    let plan = env.plan(Component::Moonraker, true).unwrap();
    assert!(
        plan.contains("replace ") && plan.contains("moonraker.rules"),
        "{plan}"
    );
}

#[test]
fn held_lock_refuses_apply() {
    let env = Env::new();
    let options = env.options(Component::Klipper, &["--yes"]);
    let _guard = crate::INSTALL_FD_GUARD.read().unwrap();
    let home = File::open(env.p("home")).unwrap();
    rustix::fs::flock(&home, rustix::fs::FlockOperation::NonBlockingLockExclusive).unwrap();
    let e = err(super::install(&options, &env.fake, false, 0).map(|v| v.0));
    assert!(e.contains("another installation running"), "{e}");
    assert!(!env.fake.calls().iter().any(|c| c.starts_with("sudo")));
}

#[test]
fn log_file_must_not_be_a_symlink() {
    let env = Env::new();
    symlink(env.p("elsewhere"), env.p("install.log")).unwrap();
    assert!(err(env.plan(Component::Klipper, false)).contains("must be a regular file"));
    assert!(open_log(&env.p("install.log")).is_err());
    assert!(!env.p("elsewhere").exists());
}

#[test]
fn data_dir_symlink_into_checkout_is_refused() {
    let env = Env::new();
    env.installed(Component::Klipper);
    symlink(env.p("home/klipper"), env.p("data")).unwrap();
    let mut args = env.args(Component::Klipper, &["--dry-run"]);
    args[3] = env.p("data/printer_data").display().to_string();
    let o = Options::parse(Component::Klipper, &args).unwrap();
    assert!(err(install(&o, &env.fake, false, 0)).contains("resolves into the checkout"));
}

#[test]
fn option_parsing_rejects_unsafe_or_missing_values() {
    let env = Env::new();
    let base = env.args(Component::Moonraker, &[]);
    let replace = |flag: &str, value: &str| {
        let mut args = base.clone();
        let i = args.iter().position(|a| a == flag).unwrap();
        args[i + 1] = value.into();
        Options::parse(Component::Moonraker, &args)
            .err()
            .unwrap_or_default()
    };
    assert!(replace("--port", "80").contains("1024"));
    assert!(replace("--port", "seven").contains("1024"));
    assert!(replace("--home", "relative").contains("absolute path"));
    assert!(replace("--home", "/home/p i").contains("absolute path"));
    assert!(replace("--data-dir", "/srv/%h").contains("absolute path"));
    assert!(replace("--data-dir", "/srv/../etc").contains("absolute path"));
    assert!(replace("--service", "moon raker").contains("--service"));
    assert!(replace("--service", "moonraker@1").contains("--service"));
    assert!(replace("--user", "Pi").contains("--user"));
    assert!(replace(
        "--data-dir",
        &format!("{}/home/klipper", env.root.display())
    )
    .is_empty());
    assert!(replace(
        "--data-dir",
        &format!("{}/home/moonraker-env/x", env.root.display())
    )
    .contains("overlaps"));
    assert!(
        replace("--systemd-dir", &format!("{}/home/sd", env.root.display())).contains("overlap")
    );
    assert!(replace(
        "--log-file",
        &format!("{}/systemd/x.log", env.root.display())
    )
    .contains("managed"));
    let mut dup = base.clone();
    dup.extend(["--json".into(), "--json".into()]);
    assert!(Options::parse(Component::Moonraker, &dup)
        .err()
        .unwrap()
        .contains("duplicate"));
    let missing: Vec<String> = base.iter().take(base.len() - 2).cloned().collect();
    assert!(Options::parse(Component::Moonraker, &missing)
        .err()
        .unwrap()
        .contains("--polkit-dir is required"));
    let klipper = env.args(Component::Klipper, &["--port", "7125"]);
    assert!(Options::parse(Component::Klipper, &klipper)
        .err()
        .unwrap()
        .contains("unknown option: --port"));
    let empty = env.args(Component::Klipper, &["--service"]);
    assert!(Options::parse(Component::Klipper, &empty).is_err());
}

#[test]
fn consent_classes_are_whole_tokens() {
    assert!(overwrite_allowed("flash,overwrite"));
    assert!(overwrite_allowed("overwrite uninstall"));
    assert!(!overwrite_allowed("overwrites"));
    assert!(!overwrite_allowed("all"));
}

// The binary embeds copies so that the packaged crate source rebuilds alone.
// These checks keep the copies identical to the files the Bash path uses.
fn repo_file(rel: &str) -> String {
    fs::read_to_string(
        Path::new(env!("CARGO_MANIFEST_DIR"))
            .join("../..")
            .join(rel),
    )
    .unwrap()
}

fn heredoc(script: &str, end: &str, first: &str) -> String {
    let start = script
        .find(&format!("<< {end}\n"))
        .or_else(|| script.find(&format!("<<{end}\n")))
        .unwrap();
    let body = &script[script[start..].find('\n').unwrap() + start + 1..];
    let body = &body[..body.find(&format!("\n{end}\n")).unwrap() + 1];
    assert!(body.starts_with(first), "{end}: {body}");
    body.to_owned()
}

#[test]
fn embedded_templates_match_the_bash_sources() {
    assert_eq!(
        KLIPPER_UNIT,
        repo_file("configs/templates/services/klipper.service.template")
    );
    assert_eq!(
        MOONRAKER_UNIT,
        repo_file("configs/templates/services/moonraker.service.template")
    );
    let bash = repo_file("modules/engine/install_klipper.sh");
    let printer = bash.split("<<EOF\n").nth(1).unwrap();
    assert_eq!(
        &printer[..printer.find("\nEOF\n").unwrap() + 1],
        PRINTER_CFG
    );
    let conf = bash.split("<<EOF\n").nth(2).unwrap();
    assert_eq!(
        &conf[..conf.find("\nEOF\n").unwrap() + 1],
        MOONRAKER_CONF
            .replace("    {{TRUSTED_CLIENTS}}", "$trusted_clients")
            .replace("{{PORT}}", "$port")
            .replace("{{DATA_DIR}}", "$data_dir")
    );
    assert_eq!(
        heredoc(&bash, "POLRULES", "// PolicyKit"),
        POLKIT_RULES.replace("{{USER}}", "$current_user")
    );
    assert_eq!(
        heredoc(&bash, "POLLIT", "[Allow"),
        POLKIT_PKLA.replace("{{USER}}", "$current_user")
    );
}

#[test]
fn unit_rendering_matches_service_manager_substitutions() {
    let env = Env::new();
    let o = env.options(Component::Moonraker, &[]);
    let unit = o.unit();
    assert!(!unit.contains("{{"));
    assert!(unit.ends_with("WantedBy=multi-user.target\n"));
    assert!(unit.contains(&format!(
        "WorkingDirectory={}/home/moonraker\n",
        env.root.display()
    )));
}

// The real adapter, exercised with local POSIX utilities only.
fn host() -> system::Host {
    system::Host {
        noninteractive: true,
        log: RefCell::new(None),
    }
}

#[test]
fn host_adapter_kills_commands_at_their_deadline() {
    let started = std::time::Instant::now();
    let e = host()
        .exec(&Cmd::new("sleep", SECOND).arg("30"), false)
        .err()
        .unwrap()
        .to_string();
    assert_eq!(e, "sleep 30 timed out after 1 s");
    assert!(started.elapsed() < Duration::from_secs(12));
}

#[test]
fn host_adapter_reports_exit_status_input_and_output() {
    let h = host();
    let out = h
        .exec(&Cmd::new("sh", 10 * SECOND).args(["-c", "exit 3"]), false)
        .unwrap();
    assert!(!out.status.success() && out.status.code() == Some(3));
    assert!(
        system::run(&h, Cmd::new("sh", 10 * SECOND).args(["-c", "exit 3"]))
            .unwrap_err()
            .to_string()
            .contains("failed")
    );
    let out = h
        .exec(&Cmd::new("cat", 10 * SECOND).input(b"unit text\n"), true)
        .unwrap();
    assert!(out.status.success());
    assert_eq!(out.stdout, "unit text\n");
    assert!(h
        .exec(&Cmd::new("/nonexistent/katana-tool", SECOND), false)
        .is_err());
}

#[test]
fn host_adapter_appends_command_output_to_the_log() {
    let dir = TempDir::new().unwrap();
    let path = dir.path().join("install.log");
    let h = system::Host {
        noninteractive: true,
        log: RefCell::new(Some(open_log(&path).unwrap())),
    };
    system::run(
        &h,
        Cmd::new("sh", 10 * SECOND).args(["-c", "echo out; echo err >&2"]),
    )
    .unwrap();
    h.progress("step");
    let log = fs::read_to_string(&path).unwrap();
    assert!(log.contains("out\n") && log.contains("err\n") && log.contains("katana: step\n"));
    assert_eq!(
        fs::metadata(&path).unwrap().permissions().mode() & 0o777,
        0o600
    );
}

#[test]
fn moonraker_that_crashes_after_starting_fails_the_health_check() {
    let env = Env::new();
    env.fake.crash_after.set(Some(2));
    let e = err(env.apply(Component::Moonraker, false));
    assert!(e.contains("did not stay active"), "{e}");
    assert!(!env.p("systemd/moonraker.service").exists());
}

#[test]
fn moonraker_apt_timeout_is_fatal() {
    let env = Env::new();
    env.fake
        .hanging
        .borrow_mut()
        .push("sudo apt-get -o DPkg::Lock::Timeout=60 install");
    let e = err(env.apply(Component::Moonraker, false));
    assert!(e.contains("timed out after 1800 s"), "{e}");
    assert!(!env.p("home/moonraker").exists());
}

#[test]
fn rollback_restores_a_regenerated_moonraker_conf() {
    let env = Env::new();
    let config = env.p("home/printer_data/config");
    fs::create_dir_all(&config).unwrap();
    fs::write(config.join("moonraker.conf"), "broken\n").unwrap();
    env.fake.starts.set(false);
    let e = err(env.apply(Component::Moonraker, false));
    assert!(e.contains("config restored"), "{e}");
    assert_eq!(
        fs::read_to_string(config.join("moonraker.conf")).unwrap(),
        "broken\n"
    );
    assert_eq!(fs::read_dir(&config).unwrap().count(), 1);
}

#[test]
fn an_auto_restarting_service_counts_as_previously_running() {
    let env = Env::new();
    env.installed(Component::Klipper);
    fs::write(env.p("systemd/klipper.service"), "old unit\n").unwrap();
    *env.fake.enabled.borrow_mut() = "enabled".into();
    *env.fake.active_state.borrow_mut() = Some("activating");
    env.fake.fail("sudo systemctl enable");
    err(env.apply(Component::Klipper, true));
    let calls = env.fake.calls();
    assert!(
        !calls.contains(&"sudo systemctl stop klipper".to_owned()),
        "{calls:?}"
    );
    assert_eq!(calls.last().unwrap(), "sudo systemctl restart klipper");
}

#[test]
fn enable_failure_does_not_disable_preexisting_links() {
    for prior in ["bad", "enabled-runtime", "static"] {
        let env = Env::new();
        *env.fake.enabled.borrow_mut() = prior.into();
        env.fake.fail("sudo systemctl enable");
        err(env.apply(Component::Klipper, false));
        assert!(!env
            .fake
            .calls()
            .contains(&"sudo systemctl disable klipper".to_owned()));
    }
}

#[test]
fn unreadable_polkit_rules_directory_is_inspected_through_sudo() {
    if rustix::process::geteuid().as_raw() == 0 {
        return;
    }
    let env = Env::new();
    let rules = env.p("polkit/rules.d");
    fs::create_dir_all(&rules).unwrap();
    fs::write(rules.join("moonraker.rules"), "// other rule\n").unwrap();
    fs::set_permissions(&rules, fs::Permissions::from_mode(0o000)).unwrap();
    let e = err(env.plan(Component::Moonraker, false));
    fs::set_permissions(&rules, fs::Permissions::from_mode(0o700)).unwrap();
    assert!(
        e.contains("moonraker.rules requires KATANA_ALLOW_DESTRUCTIVE=overwrite"),
        "{e}"
    );
    let calls = env.fake.calls();
    assert!(
        calls.contains(&"sudo classify @/polkit/rules.d/moonraker.rules".to_owned()),
        "{calls:?}"
    );
    assert!(calls.contains(&"sudo sha256sum -- @/polkit/rules.d/moonraker.rules".to_owned()));

    // An identical rule behind the same permissions is kept without consent.
    let o = env.options(Component::Moonraker, &[]);
    fs::write(
        rules.join("moonraker.rules"),
        POLKIT_RULES.replace("{{USER}}", &o.user),
    )
    .unwrap();
    fs::set_permissions(&rules, fs::Permissions::from_mode(0o000)).unwrap();
    let plan = env.plan(Component::Moonraker, false);
    fs::set_permissions(&rules, fs::Permissions::from_mode(0o700)).unwrap();
    assert!(plan
        .unwrap()
        .contains(&format!("keep {}", rules.join("moonraker.rules").display())));
}

#[test]
fn runtime_enablement_is_restored_after_failed_activation() {
    let env = Env::new();
    fs::write(env.p("systemd/moonraker.service"), "previous").unwrap();
    let runtime = env.p("run/systemd/system/multi-user.target.wants/moonraker.service");
    fs::create_dir_all(runtime.parent().unwrap()).unwrap();
    symlink(env.p("systemd/moonraker.service"), &runtime).unwrap();
    *env.fake.enabled.borrow_mut() = "enabled-runtime".into();
    env.fake.starts.set(false);
    err(env.apply(Component::Moonraker, true));
    assert!(runtime.is_symlink() && runtime.is_file());
    assert!(!env
        .p("systemd/multi-user.target.wants/moonraker.service")
        .is_symlink());
}

#[test]
fn data_and_config_cannot_resolve_into_engine_symlink_targets() {
    for owned in ["klipper", "klippy-env"] {
        for subdir in [false, true] {
            let env = Env::new();
            env.installed(Component::Klipper);
            let engine = env.p("actual-engine");
            let link = env.p("home").join(owned);
            fs::rename(&link, &engine).unwrap();
            symlink(&engine, &link).unwrap();
            let mut options = env.options(Component::Klipper, &["--dry-run"]);
            if subdir {
                fs::create_dir(&options.data_dir).unwrap();
                symlink(&engine, options.data_dir.join("config")).unwrap();
            } else {
                options.data_dir = engine.join("instance");
            }
            assert!(err(install(&options, &env.fake, false, 0)).contains("checkout or virtualenv"));
        }
    }
}

#[test]
fn timeout_kills_a_descendant_even_when_the_parent_exits_on_term() {
    let dir = TempDir::new().unwrap();
    let marker = dir.path().join("survived");
    let cmd = Cmd::new("sh", SECOND)
        .args([
            "-c",
            r#"(trap '' TERM; sleep 2; echo alive > "$1") & wait"#,
            "sh",
        ])
        .arg(&marker);
    assert!(host().exec(&cmd, false).is_err());
    std::thread::sleep(2 * SECOND);
    assert!(!marker.exists());
}

#[test]
fn service_query_timeout_preserves_broken_config() {
    let env = Env::new();
    let o = env.options(Component::Moonraker, &["--yes"]);
    let config = o.config_path();
    fs::create_dir_all(config.parent().unwrap()).unwrap();
    fs::write(&config, "broken original").unwrap();
    env.fake.hanging.borrow_mut().push("systemctl show");
    assert!(err(install(&o, &env.fake, false, 0)).contains("timed out"));
    assert_eq!(fs::read(config).unwrap(), b"broken original");
}

#[test]
fn editor_save_after_rollback_verification_survives() {
    for regenerate in [false, true] {
        let dir = TempDir::new().unwrap();
        let path = dir.path().join("moonraker.conf");
        fs::write(&path, "published").unwrap();
        let backup = regenerate.then(|| dir.path().join("moonraker.conf.broken"));
        if let Some(path) = &backup {
            fs::write(path, "original").unwrap();
        }
        let change = ConfigChange {
            published: Some(File::open(&path).unwrap()),
            path: path.clone(),
            content: b"published".to_vec(),
            backup,
        };
        let saved = dir.path().join("editor-save");
        fs::write(&saved, "operator").unwrap();
        let result = change.restore_if(|entry, file| {
            let owned = matches_published(entry, file, &change.content)?;
            fs::rename(&saved, &path)?;
            Ok(owned)
        });
        assert_eq!(fs::read(&path).unwrap(), b"operator");
        if let Some(backup) = &change.backup {
            assert!(result.is_err());
            assert_eq!(fs::read(backup).unwrap(), b"original");
        }
    }
}

#[test]
fn rollback_returns_or_retains_the_claimed_operator_entry() {
    for second_save in [false, true] {
        let dir = TempDir::new().unwrap();
        let path = dir.path().join("printer.cfg");
        fs::write(&path, "published").unwrap();
        let change = ConfigChange {
            published: Some(File::open(&path).unwrap()),
            path: path.clone(),
            content: b"published".to_vec(),
            backup: None,
        };
        let save = dir.path().join("save");
        fs::write(&save, "first edit").unwrap();
        fs::rename(save, &path).unwrap();
        let mut claimed = PathBuf::new();
        let error = change
            .restore_if(|entry, file| {
                let owned = matches_published(entry, file, &change.content)?;
                claimed = entry.to_owned();
                if second_save {
                    fs::write(&path, "second edit")?;
                }
                Ok(owned)
            })
            .unwrap_err()
            .to_string();
        if second_save {
            assert!(error.contains(claimed.to_str().unwrap()));
            assert_eq!(fs::read(claimed).unwrap(), b"first edit");
            assert_eq!(fs::read(path).unwrap(), b"second edit");
        } else {
            assert_eq!(fs::read(path).unwrap(), b"first edit");
            assert_eq!(fs::read_dir(dir.path()).unwrap().count(), 1);
        }
    }
}

#[test]
fn deadline_and_write_errors_apply_to_child_stdin() {
    let input = vec![b'x'; 2 << 20];
    let h = host();
    assert!(h
        .exec(&Cmd::new("true", SECOND).input(&input), false)
        .is_err());
    let timeout = h
        .exec(&Cmd::new("sleep", SECOND).arg("30").input(&input), false)
        .err()
        .unwrap();
    assert!(timeout.to_string().contains("timed out"));
}

#[test]
fn web_registration_is_idempotent_and_refuses_symlinks_and_hard_links() {
    let env = Env::new();
    let options = env.options(Component::Moonraker, &["--yes"]);
    let path = options.config_path();
    fs::create_dir_all(path.parent().unwrap()).unwrap();
    fs::write(&path, "[server]\n").unwrap();
    options.register_web_ui("mainsail").unwrap();
    options.register_web_ui("mainsail").unwrap();
    let text = fs::read_to_string(&path).unwrap();
    assert_eq!(text.matches("[update_manager Mainsail]").count(), 1);
    assert!(text.starts_with("[server]\n"));
    let other = env.p("other-config");
    fs::rename(&path, &other).unwrap();
    std::os::unix::fs::symlink(&other, &path).unwrap();
    assert!(options.register_web_ui("fluidd").is_err());
    fs::remove_file(&path).unwrap();
    fs::hard_link(&other, &path).unwrap();
    assert!(options.register_web_ui("fluidd").is_err());
    assert_eq!(fs::read_to_string(other).unwrap(), text);
}

#[test]
fn registration_uses_parsed_sections_and_validates_the_new_config() {
    let env = Env::new();
    let options = env.options(Component::Moonraker, &[]);
    let path = options.config_path();
    let parent = path.parent().unwrap();
    fs::create_dir_all(parent).unwrap();
    let local = "[server]\n[update_manager Mainsail] # managed locally\nchannel: beta\n";
    fs::write(&path, local).unwrap();
    assert!(options
        .register_web_ui("mainsail")
        .unwrap()
        .starts_with("kept"));
    assert_eq!(fs::read_to_string(&path).unwrap(), local);
    let invalid = "[server]\nport: 90000\n";
    fs::write(&path, invalid).unwrap();
    assert!(options.register_web_ui("fluidd").is_err());
    assert_eq!(fs::read_to_string(&path).unwrap(), invalid);
    assert_eq!(fs::read_dir(parent).unwrap().count(), 1);
}

pub(crate) fn private_fixture_dir(path: &Path) {
    fs::create_dir(path).unwrap();
    fs::set_permissions(path, fs::Permissions::from_mode(0o700)).unwrap();
}

#[test]
fn registration_keeps_live_config_at_each_publication_boundary() {
    let env = Env::new();
    let options = env.options(Component::Moonraker, &[]);
    let live = options.config_path();
    private_fixture_dir(&options.data_dir);
    private_fixture_dir(live.parent().unwrap());
    let original = "[server]\n# local settings\n";
    fs::write(&live, original).unwrap();
    let original_inode = live.metadata().unwrap().ino();
    let moves = std::cell::Cell::new(0);
    let detail = options
        .register_web_ui_with("fluidd", &|src, from, dst, to, flags| {
            assert!(live.is_file());
            renameat_with(src, from, dst, to, flags)?;
            moves.set(moves.get() + 1);
            assert!(live.is_file(), "live config disappeared during publication");
            Ok(())
        })
        .unwrap();
    assert_eq!(moves.get(), 2);
    assert_eq!(fs::read_dir(live.parent().unwrap()).unwrap().count(), 1);
    let backup = Path::new(detail.split_once("original at ").unwrap().1);
    assert!(backup.starts_with(options.data_dir.join("backup/katana")));
    for dir in backup.ancestors().skip(1).take(3) {
        assert_eq!(dir.metadata().unwrap().mode() & 0o777, 0o700);
    }
    assert_eq!(backup.metadata().unwrap().ino(), original_inode);
    assert_eq!(fs::read_to_string(backup).unwrap(), original);
    assert!(fs::read_to_string(live)
        .unwrap()
        .contains("[update_manager Fluidd]"));
}

// Debian's default umask 0002 leaves printer_data and config group-writable
// for the user's own primary group; a real Raspberry Pi run hit exactly this.
#[test]
fn archive_accepts_group_writable_dirs_of_the_users_own_group_only() {
    // (data/config in own group, world-writable, group-writable backup, archived)
    for (group_is_own, world, open_backup, archived) in [
        (true, false, false, true),
        (true, true, false, false),
        (false, false, false, false),
        (true, false, true, false),
    ] {
        let env = Env::new();
        let options = env.options(Component::Moonraker, &[]);
        let live = options.config_path();
        let own = super::primary_gid(rustix::process::geteuid().as_raw()).unwrap();
        // The exception needs a Linux ACL check; elsewhere it stays strict.
        let archived = archived && cfg!(target_os = "linux");
        let other = rustix::process::getgroups()
            .unwrap()
            .into_iter()
            .map(|g| g.as_raw())
            .find(|&g| g != own);
        if !group_is_own && other.is_none() {
            // A second group is needed to prove that foreign groups stay unsafe.
            continue;
        }
        let group = if group_is_own { own } else { other.unwrap() };
        let mode = if world { 0o777 } else { 0o775 };
        for dir in [options.data_dir.as_path(), live.parent().unwrap()] {
            fs::create_dir_all(dir).unwrap();
            std::os::unix::fs::chown(dir, None, Some(group)).unwrap();
            fs::set_permissions(dir, fs::Permissions::from_mode(mode)).unwrap();
        }
        if open_backup {
            // The exception covers only data and config, never the backup tree.
            let backup = options.data_dir.join("backup");
            fs::create_dir(&backup).unwrap();
            std::os::unix::fs::chown(&backup, None, Some(own)).unwrap();
            fs::set_permissions(&backup, fs::Permissions::from_mode(0o775)).unwrap();
        }
        fs::write(&live, "[server]\n# original\n").unwrap();
        let detail = options
            .register_web_ui_with("fluidd", &|src, from, dst, to, flags| {
                Ok(renameat_with(src, from, dst, to, flags)?)
            })
            .unwrap();
        let backup = Path::new(detail.split_once("original at ").unwrap().1);
        assert_eq!(
            backup.starts_with(options.data_dir.join("backup/katana")),
            archived,
            "group_is_own={group_is_own} world={world} open_backup={open_backup}: {detail}"
        );
        assert_eq!(detail.contains("warning:"), !archived);
        assert_eq!(
            fs::read_to_string(backup).unwrap(),
            "[server]\n# original\n"
        );
    }
}

#[test]
fn unsafe_archive_keeps_and_reports_the_original_in_staging() {
    for unsafe_dir in [
        "backup",
        "backup/katana",
        "public",
        "collision",
        "cross-device",
    ] {
        let env = Env::new();
        let options = env.options(Component::Moonraker, &[]);
        let live = options.config_path();
        private_fixture_dir(&options.data_dir);
        private_fixture_dir(live.parent().unwrap());
        fs::write(&live, "[server]\n# original\n").unwrap();
        let original = live.metadata().unwrap().ino();
        let archive = options.data_dir.join("backup/katana");
        let outside = env.p("outside");
        fs::create_dir(&outside).unwrap();
        if unsafe_dir != "backup" {
            private_fixture_dir(&options.data_dir.join("backup"));
        }
        if unsafe_dir.starts_with("backup") {
            let link = options.data_dir.join(unsafe_dir);
            std::os::unix::fs::symlink(&outside, link).unwrap();
        } else {
            fs::create_dir(&archive).unwrap();
            let mode = if unsafe_dir == "public" { 0o777 } else { 0o700 };
            fs::set_permissions(&archive, fs::Permissions::from_mode(mode)).unwrap();
        }
        let attempted_move = Cell::new(false);
        let detail = options
            .register_web_ui_with("fluidd", &|src, from, dst, to, flags| {
                if flags == RenameFlags::NOREPLACE {
                    attempted_move.set(true);
                    match unsafe_dir {
                        "cross-device" => return Err(rustix::io::Errno::XDEV.into()),
                        "collision" => fs::create_dir(archive.join(to))?,
                        _ => (),
                    }
                }
                Ok(renameat_with(src, from, dst, to, flags)?)
            })
            .unwrap();
        assert_eq!(
            attempted_move.get(),
            matches!(unsafe_dir, "collision" | "cross-device")
        );
        assert!(detail.contains("warning:"));
        let backup = Path::new(detail.split_once("original at ").unwrap().1);
        assert!(backup.starts_with(live.parent().unwrap()));
        assert_eq!(backup.metadata().unwrap().ino(), original);
        assert_eq!(
            fs::read_to_string(backup).unwrap(),
            "[server]\n# original\n"
        );
        assert!(fs::read_to_string(live)
            .unwrap()
            .contains("[update_manager Fluidd]"));
        assert_eq!(fs::read_dir(outside).unwrap().count(), 0);
    }
}

#[test]
fn registration_preserves_edits_racing_with_publication_and_recovery() {
    let env = Env::new();
    let options = env.options(Component::Moonraker, &[]);
    let live = options.config_path();
    let parent = live.parent().unwrap();
    fs::create_dir_all(parent).unwrap();
    fs::write(&live, "[server]\n").unwrap();
    let edits = ["first local edit", "second local edit"];
    let calls = std::cell::Cell::new(0);
    let error = options
        .register_web_ui_with("fluidd", &|src, from, dst, to, flags| {
            let index = calls.get();
            let saved = parent.join("editor-save");
            fs::write(&saved, edits[index])?;
            fs::rename(saved, &live)?;
            renameat_with(src, from, dst, to, flags)?;
            calls.set(index + 1);
            Ok(())
        })
        .unwrap_err();
    let retained = fs::read_dir(parent)
        .unwrap()
        .map(|e| e.unwrap().path())
        .find(|p| p.is_dir())
        .unwrap()
        .join("moonraker.conf");
    assert_eq!(calls.get(), 2);
    assert_eq!(fs::read_to_string(&live).unwrap(), edits[0]);
    assert_eq!(fs::read_to_string(&retained).unwrap(), edits[1]);
    assert!(error.to_string().contains(retained.to_str().unwrap()));
}

pub(crate) fn recorded_install(o: &Options, root: &Path) -> Report {
    let uid = fs::metadata(&o.home).unwrap().uid();
    if uid == 0 {
        std::os::unix::fs::chown(&o.home, Some(1000), None).unwrap();
    }
    let fake = Fake::new(root, fs::metadata(&o.home).unwrap().uid());
    let _guard = crate::INSTALL_FD_GUARD.read().unwrap();
    report(o, super::install(o, &fake, false, 1))
}

#[test]
fn unattended_package_failures_stop_each_component_before_clone() {
    for component in [Component::Klipper, Component::Moonraker] {
        for verb in [
            "sudo apt-get -o DPkg::Lock::Timeout=60 update",
            "sudo apt-get -o DPkg::Lock::Timeout=60 install",
        ] {
            let env = Env::new();
            env.fake.fail(verb);
            let mut options = env.options(component, &["--yes"]);
            options.unattended = true;
            assert!(install(&options, &env.fake, false, 0).is_err());
            assert!(!options.repo().exists());
        }
    }
}

#[test]
fn registration_preserves_extended_config_metadata() {
    let env = Env::new();
    let o = env.options(Component::Moonraker, &[]);
    let path = o.config_path();
    fs::create_dir_all(path.parent().unwrap()).unwrap();
    fs::write(&path, "[server]\n").unwrap();
    let file = File::open(&path).unwrap();
    let key = "user.katana-test";
    rustix::fs::fsetxattr(&file, key, b"private", rustix::fs::XattrFlags::empty()).unwrap();
    let result = o.register_web_ui("mainsail");
    let live = File::open(&path).unwrap();
    let mut value = [0; 32];
    let len = rustix::fs::fgetxattr(&live, key, &mut value[..]).unwrap();
    assert_eq!(&value[..len], b"private");
    if let Err(e) = result {
        assert!(e.to_string().contains("extended"));
        assert_eq!(
            file.metadata().unwrap().ino(),
            live.metadata().unwrap().ino()
        );
        assert_eq!(fs::read(&path).unwrap(), b"[server]\n");
    } else {
        assert!(fs::read_to_string(path)
            .unwrap()
            .contains("[update_manager Mainsail]"));
    }
}

#[test]
#[cfg(target_os = "linux")]
fn registration_leaves_a_named_posix_acl_on_its_original_inode() {
    let env = Env::new();
    let o = env.options(Component::Moonraker, &[]);
    let path = o.config_path();
    fs::create_dir_all(path.parent().unwrap()).unwrap();
    fs::write(&path, "[server]\n").unwrap();
    let file = File::open(&path).unwrap();
    // Linux ACL xattr format v2: owner, named user, owning group, mask, other.
    let mut acl = 2u32.to_le_bytes().to_vec();
    for (tag, perm, id) in [
        (1u16, 6u16, u32::MAX),
        (2, 4, 12345),
        (4, 0, u32::MAX),
        (16, 4, u32::MAX),
        (32, 0, u32::MAX),
    ] {
        acl.extend(tag.to_le_bytes());
        acl.extend(perm.to_le_bytes());
        acl.extend(id.to_le_bytes());
    }
    let key = "system.posix_acl_access";
    rustix::fs::fsetxattr(&file, key, &acl, rustix::fs::XattrFlags::empty()).unwrap();
    let error = o.register_web_ui("mainsail").unwrap_err();
    assert!(error.to_string().contains("ACL"));
    let live = File::open(&path).unwrap();
    assert_eq!(
        file.metadata().unwrap().ino(),
        live.metadata().unwrap().ino()
    );
    let mut bytes = vec![0; acl.len()];
    let len = rustix::fs::fgetxattr(&live, key, &mut bytes[..]).unwrap();
    assert_eq!(&bytes[..len], acl);
    assert_eq!(fs::read(path).unwrap(), b"[server]\n");
}
