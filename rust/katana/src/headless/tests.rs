use super::*;
use std::cell::RefCell;

#[derive(Default)]
struct Recorder {
    calls: RefCell<Vec<String>>,
    failure: Option<&'static str>,
    missing: bool,
    unsynchronized: bool,
    malformed: bool,
}

impl Recorder {
    fn call(&self, name: &str) -> Result<String, String> {
        self.calls.borrow_mut().push(name.to_owned());
        if self.failure == Some(name) {
            Err(format!("{name} error"))
        } else {
            Ok(format!("{name} ok"))
        }
    }
}

impl Backend for Recorder {
    fn check_sudo(&self) -> Result<(), String> {
        self.call("sudo").map(drop)
    }
    fn begin(&self, _: &Options) -> Result<(), String> {
        self.call("lock").map(drop)
    }
    fn step(&self, o: &Options, step: Step, plan: bool) -> Result<Check, String> {
        let name = check_name(o, step, plan);
        self.call(name)
            .map(|detail| Check::new(name, true, false, detail))
    }
    fn environment(&self) -> Report {
        let ok = self.call("env-check").is_ok();
        let mut deps = Check::new("binaries", !self.missing, false, "tool check".into());
        deps.missing = Some(if self.missing {
            vec!["git".into()]
        } else {
            vec![]
        });
        let mut checks: Vec<_> = ["not_root", "os", "disk_space"]
            .into_iter()
            .map(|name| Check::new(name, true, false, "fixture".into()))
            .collect();
        let mut packages = Check::new("apt_packages", true, false, "fixture".into());
        packages.missing = Some(Vec::new());
        checks.extend([
            env_check::check_time_sync(Ok(if self.unsynchronized { "no" } else { "yes" }.into())),
            Check::new("connectivity", ok, !ok, "fixture".into()),
            deps,
            packages,
        ]);
        if self.malformed {
            checks.retain(|c| c.name != "disk_space");
        }
        Report { checks }
    }
    fn install_missing(&self, packages: &[&str]) -> Result<(), String> {
        assert_eq!(packages, ["git"]);
        self.call("apt").map(drop)
    }
}

fn options() -> Options {
    let args = "--profile standard --ui mainsail --home /fixture/home --data-dir /fixture/data --user pi --port 7125 --systemd-dir /fixture/systemd --polkit-dir /fixture/polkit --log-file /fixture/log --nginx-dir /fixture/nginx --nginx-log-dir /fixture/logs --versions-file /fixture/pins --yes";
    Options::parse(
        &args
            .split_whitespace()
            .map(str::to_string)
            .collect::<Vec<_>>(),
    )
    .unwrap()
}

#[test]
fn stops_at_the_first_failed_boundary_and_only_completes_after_the_last_step() {
    let calls = [
        "lock",
        "sudo",
        "plan_mainsail",
        "plan_klipper",
        "plan_moonraker",
        "env-check",
        "apt",
        "install_klipper",
        "install_moonraker",
        "install_mainsail",
    ];
    for end in 0..=calls.len() {
        let backend = Recorder {
            failure: calls.get(end).copied(),
            missing: true,
            ..Default::default()
        };
        let result = execute(&options(), &backend);
        let success = end == calls.len();
        assert_eq!(*backend.calls.borrow(), calls[..(end + 1).min(calls.len())]);
        assert_eq!(result.code, u8::from(!success));
        assert_eq!(result.report.ready(), success);
        assert_eq!(
            result
                .stdout
                .iter()
                .any(|line| line.ends_with("install complete.")),
            success
        );
        if calls.get(end) == Some(&"install_klipper") {
            assert!(result
                .stderr
                .iter()
                .any(|s| s.contains("step 'klipper' aborted")));
            assert!(result
                .stderr
                .iter()
                .any(|s| s.contains("step 'klipper' failed")));
        }
    }
}

#[test]
fn preview_collects_all_blockers_without_host_preflight_or_installation() {
    let mut o = options();
    o.dry_run = true;
    o.yes = false;
    let backend = Recorder {
        failure: Some("plan_klipper"),
        ..Default::default()
    };
    let result = execute(&o, &backend);
    assert_eq!(result.code, 1);
    assert_eq!(
        *backend.calls.borrow(),
        ["sudo", "plan_klipper", "plan_moonraker", "plan_mainsail"]
    );
    assert!(result
        .stdout
        .contains(&"    1. klipper   BLOCKED: plan_klipper error".into()));
}

#[test]
fn incomplete_preflight_cannot_provision_missing_packages() {
    let backend = Recorder {
        malformed: true,
        missing: true,
        ..Default::default()
    };
    let result = execute(&options(), &backend);
    assert_eq!(result.code, 1);
    assert_eq!(result.report.fatal_checks(), ["environment"]);
    assert_eq!(backend.calls.borrow().last().unwrap(), "env-check");
}

#[test]
fn refusal_never_enters_a_backend() {
    let mut o = options();
    o.yes = false;
    let backend = Recorder::default();
    let result = execute(&o, &backend);
    assert_eq!(result.code, 3);
    assert!(backend.calls.borrow().is_empty());
}

#[test]
fn checkout_aliases_overlap_by_identity_including_missing_descendants() {
    let root = tempfile::tempdir().unwrap();
    let env = root.path().join("klippy-env");
    let alias = root.path().join("moonraker-env");
    std::fs::create_dir(&env).unwrap();
    std::fs::create_dir(env.join("bin")).unwrap();
    // Supply two distinct path spellings with the same directory identity,
    // as canonicalization does on a bind mount.
    std::os::unix::fs::symlink(&env, &alias).unwrap();
    for (a, b) in [
        (env.clone(), alias.clone()),
        (env.clone(), alias.join("bin")),
        (env.join("missing"), alias.join("missing/child")),
    ] {
        assert!(paths_overlap(&a, &b).unwrap());
        assert!(paths_overlap(&b, &a).unwrap());
    }
    assert!(!paths_overlap(&env.join("one"), &alias.join("two")).unwrap());
}

#[test]
fn standard_apply_publishes_all_three_components_under_the_shared_lock() {
    struct Prefix {
        native: Native,
        ui: install_ui::tests::Fixture,
    }
    impl Backend for Prefix {
        fn check_sudo(&self) -> Result<(), String> {
            Ok(())
        }
        fn begin(&self, o: &Options) -> Result<(), String> {
            self.native.begin(o)
        }
        fn step(&self, o: &Options, step: Step, plan: bool) -> Result<Check, String> {
            self.native.run_component(
                o,
                step,
                plan,
                |opts| core::tests::recorded_install(opts, self.ui.root()),
                |opts| self.ui.recorded_install(opts),
            )
        }
        fn environment(&self) -> Report {
            Recorder::default().environment()
        }
        fn install_missing(&self, _: &[&str]) -> Result<(), String> {
            panic!("unexpected package installation")
        }
    }
    for (existing_port, host, proxy) in [
        (Some(7131), "::1", "[::1]"),
        (Some(7131), "::", "[::1]"),
        (Some(7131), "127.0.0.1", "127.0.0.1"),
        (Some(7131), "localhost", "localhost"),
        (None, "0.0.0.0", "127.0.0.1"),
    ] {
        let prefix = Prefix {
            native: Native::default(),
            ui: install_ui::tests::Fixture::new("mainsail"),
        };
        let root = prefix.ui.root();
        std::fs::create_dir(root.join("systemd")).unwrap();
        for dir in ["data", "data/config"] {
            core::tests::private_fixture_dir(&root.join(dir));
        }
        if let Some(port) = existing_port {
            std::fs::write(
                root.join("data/config/moonraker.conf"),
                format!("[DEFAULT]\nhost = {host}\n[server]\nport = {port} # local\n"),
            )
            .unwrap();
        }
        if host == "127.0.0.1" {
            std::fs::write(
                root.join("nginx/sites-enabled/lan"),
                "server { listen 192.0.2.31:7131; }",
            )
            .unwrap();
        }
        let mut args: Vec<String> = "--profile standard --ui mainsail --user pi --port 7126 --yes"
            .split_whitespace()
            .map(str::to_string)
            .collect();
        for (flag, path) in [
            ("--home", "home"),
            ("--data-dir", "data"),
            ("--systemd-dir", "systemd"),
            ("--polkit-dir", "polkit"),
            ("--nginx-dir", "nginx"),
            ("--nginx-log-dir", "logs"),
            ("--versions-file", "ui_versions.conf"),
            ("--log-file", "install.log"),
        ] {
            args.extend([flag.into(), root.join(path).to_str().unwrap().into()]);
        }
        let result = execute(&Options::parse(&args).unwrap(), &prefix);
        assert_eq!(result.code, 0, "{:?}", result.stderr);
        for file in [
            "home/klipper/klippy/klippy.py",
            "home/moonraker/moonraker/moonraker.py",
            "home/mainsail/index.html",
            "systemd/klipper.service",
            "systemd/moonraker.service",
            "data/config/printer.cfg",
            "nginx/sites-enabled/mainsail",
        ] {
            assert!(root.join(file).is_file(), "{file}");
        }
        let conf = std::fs::read_to_string(root.join("data/config/moonraker.conf")).unwrap();
        let port = existing_port.unwrap_or(7126);
        assert!(
            conf.contains("[update_manager Mainsail]") && conf.contains(&format!("port = {port}"))
        );
        let detail = &result.report.checks.last().unwrap().detail;
        let saved = detail.split_once("original at ").unwrap().1;
        assert!(Path::new(saved).starts_with(root.join("data/backup/katana")));
        assert!(Path::new(saved).is_file() && result.stdout.contains(detail));
        assert!(result.report.to_json().render().contains(saved));
        let site = std::fs::read_to_string(root.join("nginx/sites-enabled/mainsail")).unwrap();
        let upstreams: Vec<_> = site
            .lines()
            .filter_map(|line| line.trim().strip_prefix("proxy_pass "))
            .collect();
        let http = format!("http://{proxy}:{port};");
        let websocket = format!("http://{proxy}:{port}/websocket;");
        assert_eq!(upstreams, [&http, &http, &http, &websocket, &http, &http]);
    }
}

#[test]
fn successful_preflight_renders_nonfatal_findings() {
    let backend = Recorder {
        unsynchronized: true,
        ..Default::default()
    };
    let out = execute(&options(), &backend);
    assert_eq!(out.code, 0);
    assert!(out
        .stderr
        .iter()
        .any(|line| line.contains("time_sync: clock NOT synchronized")));
    let clean = execute(&options(), &Recorder::default());
    assert!(clean.stderr.is_empty());
}

#[test]
fn dependency_preflight_inherits_diagnostics_from_both_commands() {
    use std::os::unix::fs::PermissionsExt;
    use system::System;

    // The host log makes the default destination observable. A failed
    // command sends its diagnostic to the operator and its stdout to the log.
    let dir = tempfile::tempdir().unwrap();
    let stub = dir.path().join("package-stub");
    std::fs::write(
        &stub,
        r#"#!/bin/sh
echo "$@"
echo "package fixture: access refused" >&2
exit 1
"#,
    )
    .unwrap();
    std::fs::set_permissions(&stub, std::fs::Permissions::from_mode(0o755)).unwrap();
    let log = dir.path().join("commands");
    let host = Host::new(true);
    host.open_log(&log).unwrap();
    for mut cmd in dependency_commands(&["git"]) {
        assert!(cmd.privileged);
        assert_eq!(cmd.program, "apt-get");
        cmd.program = stub.as_os_str().into();
        cmd.privileged = false;
        assert!(system::run(&host, cmd).is_err());
    }
    let recorded = std::fs::read_to_string(log).unwrap();
    assert!(!recorded.contains("access refused"));
    assert!(recorded.lines().next().unwrap().ends_with("update"));
    assert!(recorded
        .lines()
        .nth(1)
        .unwrap()
        .ends_with("install -y --no-remove git"));
}
