use super::*;
use bundle::{BundleFs, LocalFs};
use md5::Md5;
use sha2::{Digest, Sha256};
use std::cell::{Cell, RefCell};
use std::io::{Cursor, Write};
use std::os::unix::fs::symlink;
use tempfile::TempDir;
use zip::write::SimpleFileOptions;

// The adapters record operations. Every filesystem operand must be below the
// fixture prefix; nginx, systemctl, sudo, curl and dpkg are never executed.
struct FakeHost {
    root: PathBuf,
    calls: RefCell<Vec<String>>,
    failure: Cell<Option<&'static str>>,
    stock: Option<String>,
    mountinfo: Vec<u8>,
    other_device: Option<PathBuf>,
    active: bool,
    unit_file_state: &'static str,
}
impl Admin for FakeHost {
    fn service_state(&self) -> Result<host::ServiceState> {
        Ok(host::ServiceState {
            active: self.active,
            enablement: host::Enablement::parse(self.unit_file_state)?,
        })
    }

    fn nginx_installed(&self) -> bool {
        host::nginx_available(
            &self.root.join("usr/sbin/nginx"),
            self.root.join("bin").to_str().unwrap(),
        )
    }
    fn nginx_package_dir(&self) -> PathBuf {
        self.root.join("nginx")
    }
    fn check_mount_table(&self, root: &Path) -> Result<()> {
        if self.failure.get() == Some("late mount") && root.ends_with("payload") {
            return fail("mount point appeared during activation");
        }
        host::check_mountinfo(&self.mountinfo, root)
    }
    fn crosses_mount(&self, path: &Path, meta: &fs::Metadata, device: u64) -> Result<bool> {
        Ok(meta.dev() != device
            || self.other_device.as_deref() == Some(path)
            || (self.failure.get() == Some("mounted rollback") && path.ends_with("payload/data")))
    }
    fn verify_site(&self, port: u16, index: &Path, nonce: Option<&str>) -> Result<()> {
        assert_eq!(self.calls.borrow().last().unwrap(), "systemctl reload");
        assert!(index.starts_with(self.root.join("home")) && index.is_file());
        let site = self
            .root
            .join("nginx/sites-enabled")
            .join(index.parent().unwrap().file_name().unwrap());
        let site = fs::read_to_string(site)?;
        let Some(nonce) = nonce else {
            assert!(!site.contains("/.katana-install"));
            self.calls.borrow_mut().push(format!("final site {port}"));
            return Ok(());
        };
        assert!(site.contains(&format!(
            "location = /.katana-install {{ return 200 \"{nonce}\"; }}"
        )));
        self.calls.borrow_mut().push(format!("probe {port}"));
        if self.failure.get() == Some("mounted rollback") {
            let mount = index.with_file_name("data");
            fs::create_dir(&mount)?;
            fs::write(mount.join("keep"), "operator data")?;
            return fail("wrong site served");
        }
        if let Some(command) = self.failure.get().and_then(|f| f.strip_prefix("final ")) {
            self.failure.set(Some(command));
        }
        if self.failure.get() == Some("probe") {
            return fail("wrong site served");
        }
        Ok(())
    }
    fn default_digest(&self) -> Option<String> {
        self.stock.clone()
    }
    fn run(&self, program: &str, a: &[&Path], input: Option<&[u8]>) -> Result<()> {
        for p in a.iter().filter(|p| p.is_absolute()) {
            assert!(p.starts_with(&self.root));
        }
        let call = match program {
            "systemctl" if a[0] == Path::new("--runtime") => "systemctl --runtime enable".into(),
            "systemctl" => format!("systemctl {}", a[0].display()),
            _ => program.to_owned(),
        };
        self.calls.borrow_mut().push(call.clone());
        if self.failure.get() == Some("transaction race") && program == "mkdir" {
            fs::create_dir(a[3])?;
            fs::write(a[3].join("old-site"), "competing transaction")?;
        }
        if self.failure.get() == Some(&call) {
            self.failure.set(None);
            return fail(format!("failed {call}"));
        }
        match program {
            "mkdir" => fs::create_dir(a[3])?,
            "rmdir" => fs::remove_dir(a[1])?,
            "tee" => fs::write(a[0], input.unwrap())?,
            "chmod" => fs::set_permissions(a[1], Permissions::from_mode(0o644))?,
            "ln" => symlink(a[2], a[3])?,
            "mv" => fs::rename(a[2], a[3])?,
            "cp" if a[2].is_symlink() => symlink(fs::read_link(a[2])?, a[3])?,
            "cp" => {
                fs::copy(a[2], a[3])?;
            }
            "rm" if a[0] == Path::new("-rf") => fs::remove_dir_all(a[2])?,
            "rm" => fs::remove_file(a[2])?,
            "nginx" => assert_eq!(
                a,
                [
                    Path::new("-t"),
                    Path::new("-c"),
                    self.root.join("nginx/nginx.conf").as_path()
                ]
            ),
            "systemctl" if a[0] == Path::new("--runtime") => {
                assert_eq!(
                    a,
                    [
                        Path::new("--runtime"),
                        Path::new("enable"),
                        Path::new("nginx")
                    ]
                );
            }
            "apt-get" => {
                let args: Vec<_> = a.iter().map(|p| p.to_str().unwrap()).collect();
                assert!(
                    args == ["install", "-y", "nginx"]
                        || args == ["install", "-y", "--no-remove", "nginx"]
                );
                let dir = self.nginx_package_dir();
                fs::create_dir_all(&dir)?;
                if self.failure.get() != Some("missing package mime")
                    && !dir.join("mime.types").exists()
                {
                    fs::write(dir.join("mime.types"), "types { text/css css; }")?;
                }
                if !dir.join("nginx.conf").exists() {
                    fs::write(
                        dir.join("nginx.conf"),
                        "http { server { listen 80; } include sites-enabled/*; }",
                    )?;
                }
            }
            "systemctl" => assert_eq!(a[1], Path::new("nginx")),
            _ => panic!("unexpected privileged command {program}"),
        }
        Ok(())
    }
}

struct Release {
    bytes: Vec<u8>,
    sum: Option<String>,
    calls: RefCell<Vec<String>>,
}
impl Download for Release {
    fn fetch(&self, url: &str, mut dest: File, _: u64) -> Result<()> {
        self.calls.borrow_mut().push(url.to_owned());
        if url.ends_with(".sha256") {
            dest.write_all(
                self.sum
                    .as_ref()
                    .ok_or("missing checksum asset")?
                    .as_bytes(),
            )?;
        } else {
            dest.write_all(&self.bytes)?;
        }
        Ok(())
    }
}

fn archive(name: &str, link: bool) -> Vec<u8> {
    let mut zip = zip::ZipWriter::new(Cursor::new(Vec::new()));
    let options = SimpleFileOptions::default().compression_method(zip::CompressionMethod::Deflated);
    if link {
        zip.add_symlink(name, "../outside", options).unwrap();
    } else {
        zip.start_file(name, options).unwrap();
        zip.write_all(b"new").unwrap();
    }
    zip.finish().unwrap().into_inner()
}

fn reusable_dir(path: &Path) {
    fs::create_dir(path).unwrap();
    fs::set_permissions(path, Permissions::from_mode(0o755)).unwrap();
}

fn reusable_file(path: &Path, content: &str) {
    fs::write(path, content).unwrap();
    fs::set_permissions(path, Permissions::from_mode(0o644)).unwrap();
}

pub(crate) struct Fixture {
    _root: TempDir,
    o: Options,
    host: FakeHost,
    release: Release,
}
impl Fixture {
    pub(crate) fn new(ui: &str) -> Self {
        let root = tempfile::tempdir().unwrap();
        let base = root.path().canonicalize().unwrap();
        let o = Options {
            unattended: false,
            core_destinations: Vec::new(),
            held_home: None,
            moonraker: None,
            ui: ui.into(),
            home: base.join("home"),
            pins: base.join("ui_versions.conf"),
            nginx: base.join("nginx"),
            logs: base.join("logs"),
            yes: true,
            dry_run: false,
            json: false,
            mirror: None,
            keep_installed: false,
            provision: false,
        };
        for p in [
            &o.home,
            &o.nginx.join("sites-enabled"),
            &o.nginx.join("sites-available"),
        ] {
            fs::create_dir_all(p).unwrap();
        }
        fs::write(
            o.nginx.join("nginx.conf"),
            "events {} http { include conf.d/*.conf; include sites-enabled/*; }",
        )
        .unwrap();
        let release = Release {
            bytes: archive("index.html", false),
            sum: None,
            calls: RefCell::default(),
        };
        let f = Self {
            _root: root,
            o,
            host: FakeHost {
                root: base,
                calls: RefCell::default(),
                failure: Cell::new(None),
                stock: None,
                mountinfo: b"1 0 0:1 / / rw - rootfs rootfs rw\n".to_vec(),
                other_device: None,
                active: false,
                unit_file_state: "disabled",
            },
            release,
        };
        f.pin_digest();
        f
    }
    pub(crate) fn root(&self) -> &Path {
        &self.host.root
    }

    pub(crate) fn recorded_install(&self, o: &Options) -> Report {
        let _guard = crate::INSTALL_FD_GUARD.read().unwrap();
        report(o, install(o, &self.release, &LocalFs, &self.host, false))
    }

    fn pin(&self, version: &str, sum: &str) {
        fs::write(
            &self.o.pins,
            format!("{} owner/project bundle.zip {version} {sum}\n", self.o.ui),
        )
        .unwrap();
    }
    fn pin_digest(&self) {
        self.pin("v1", &format!("{:x}", Sha256::digest(&self.release.bytes)));
    }
    fn run(&self, allow: bool) -> Result<String> {
        self.run_with_fs(allow, &LocalFs)
    }
    fn run_with_fs(&self, allow: bool, files: &dyn BundleFs) -> Result<String> {
        let _guard = crate::INSTALL_FD_GUARD.read().unwrap();
        install(&self.o, &self.release, files, &self.host, allow)
    }
    fn default(&mut self, modified: bool) {
        let mut content = "server { listen [::]:80 default_server; }\n".to_owned();
        self.host.stock = Some(format!("{:x}", Md5::digest(&content)));
        if modified {
            content.push_str("# local\n");
        }
        fs::write(self.o.nginx.join("sites-available/default"), content).unwrap();
        symlink(
            "../sites-available/default",
            self.o.nginx.join("sites-enabled/default"),
        )
        .unwrap();
    }
    fn old_web(&self) {
        reusable_dir(&self.o.web());
        reusable_file(&self.o.web().join("index.html"), "old");
    }
    fn clean(&self) {
        assert!(!self.o.nginx.join(".katana-install-ui").exists());
        assert!(!fs::read_dir(&self.o.home).unwrap().any(|e| e
            .unwrap()
            .file_name()
            .to_string_lossy()
            .starts_with(".katana-")));
    }
}

#[test]
fn fresh_reinstall_second_ui_and_skipped_download() {
    let mut f = Fixture::new("mainsail");
    f.default(false);
    assert!(f.run(false).unwrap().ends_with("port 80"));
    assert!(!f.o.nginx.join("sites-enabled/default").is_symlink());
    assert!(f.o.nginx.join("sites-available/default").is_file());
    let site = f.o.nginx.join("sites-enabled/mainsail");
    let first = fs::read_to_string(&site).unwrap();
    assert!(!first.contains("/.katana-install"));
    let finish = [
        "probe 80",
        "tee",
        "chmod",
        "mv",
        "nginx",
        "systemctl reload",
        "final site 80",
    ];
    assert!(f
        .host
        .calls
        .borrow()
        .windows(finish.len())
        .any(|w| w == finish));
    f.o.keep_installed = true;
    f.release.calls.borrow_mut().clear();
    assert!(f.run(false).unwrap().ends_with("port 80"));
    assert!(f.release.calls.borrow().is_empty());
    assert_eq!(fs::read_to_string(site).unwrap(), first);
    f.o.ui = "fluidd".into();
    f.pin_digest();
    assert!(f.run(false).unwrap().ends_with("port 81"));
    assert!(
        fs::read_to_string(f.o.nginx.join("sites-available/mainsail"))
            .unwrap()
            .contains("listen 80 default_server;")
    );
    f.clean();
}

#[test]
fn modified_default_unknown_digest_and_conf_d() {
    for (record, allow, port) in [(true, false, 81), (true, true, 80), (false, false, 81)] {
        let mut f = Fixture::new("fluidd");
        f.default(record);
        if !record {
            f.host.stock = None;
        }
        assert!(f.run(allow).unwrap().ends_with(&format!("port {port}")));
        assert_eq!(f.o.nginx.join("sites-enabled/default").is_symlink(), !allow);
    }
    let f = Fixture::new("fluidd");
    fs::create_dir(f.o.nginx.join("conf.d")).unwrap();
    fs::write(
        f.o.nginx.join("conf.d/custom.conf"),
        "# listen 82;\nserver { listen 80; listen [::]:81 ssl; }",
    )
    .unwrap();
    assert!(f.run(false).unwrap().ends_with("port 82"));
}

#[test]
fn horizon_release_sidecar_and_marker() {
    let mut f = Fixture::new("horizon");
    f.pin("v1", "release");
    assert!(f
        .run(false)
        .unwrap_err()
        .to_string()
        .contains("cannot retrieve checksum"));
    f.release.sum = Some(format!("{}  bundle.zip\n", "0".repeat(64)));
    assert!(f
        .run(false)
        .unwrap_err()
        .to_string()
        .contains("SHA-256 mismatch"));
    assert!(!f.o.web().exists());
    f.release.sum = Some(format!(
        "{:X}  bundle.zip\r\n",
        Sha256::digest(&f.release.bytes)
    ));
    assert!(f.run(false).is_ok());
    assert_eq!(
        fs::read_to_string(f.o.web().join(".version")).unwrap(),
        "v1\n"
    );
    assert!(f.o.web().join(".horizon-install").is_file());
    assert!(f
        .release
        .calls
        .borrow()
        .last()
        .unwrap()
        .ends_with("/v1/bundle.zip.sha256"));
}

#[test]
fn pin_and_horizon_checkout_refusals_precede_download() {
    let f = Fixture::new("horizon");
    f.pin("-", "release");
    assert!(f.run(true).unwrap_err().to_string().contains("BLOCKED"));
    f.pin("v1", "-");
    assert!(f.run(true).unwrap_err().to_string().contains("checksum"));
    f.pin_digest();
    f.old_web();
    fs::create_dir(f.o.web().join(".git")).unwrap();
    assert!(f
        .run(true)
        .unwrap_err()
        .to_string()
        .contains("managed HORIZON"));
    assert!(f.o.web().join(".git").is_dir());
    assert!(f.release.calls.borrow().is_empty());
}

#[test]
fn checksum_before_zip_reader_and_invalid_archives() {
    let mut f = Fixture::new("mainsail");
    f.release.bytes = b"bad ZIP".to_vec();
    assert!(f
        .run(false)
        .unwrap_err()
        .to_string()
        .contains("SHA-256 mismatch"));
    f.pin_digest();
    assert!(f.run(false).is_err());
    for (name, link, error) in [
        ("../outside", false, "unsafe ZIP"),
        ("/outside", false, "unsafe ZIP"),
        ("index.html", true, "unsafe ZIP"),
        ("other.html", false, "no index.html"),
    ] {
        f.release.bytes = archive(name, link);
        f.pin_digest();
        let e = f.run(false).unwrap_err().to_string();
        assert!(e.contains(error), "{e}");
        f.clean();
    }
    assert!(f.host.calls.borrow().is_empty());
    assert!(!f.o.web().exists());
}

#[test]
fn no_consent_and_no_blanket_overwrite() {
    let mut f = Fixture::new("mainsail");
    f.o.yes = false;
    assert!(f.run(true).unwrap_err().to_string().contains("--yes"));
    f.o.yes = true;
    f.old_web();
    for classes in ["", "all", "uninstall,flash", "overwrites"] {
        assert!(f
            .run(overwrite_allowed(classes))
            .unwrap_err()
            .to_string()
            .contains("overwrite"));
    }
    assert!(f.release.calls.borrow().is_empty());
    f.run(overwrite_allowed("restore, overwrite\tdelete"))
        .unwrap();
    assert_eq!(fs::read(f.o.web().join("index.html")).unwrap(), b"new");
}

#[test]
fn nginx_validation_and_service_failure_restore_exact_state() {
    for failure in [
        "nginx",
        "systemctl enable",
        "systemctl start",
        "systemctl reload",
        "probe",
        "final mv",
        "final nginx",
        "final systemctl reload",
    ] {
        for reinstall in [true, false] {
            let mut f = Fixture::new("mainsail");
            f.default(false);
            let cfg = f.o.nginx.join("sites-available/mainsail");
            let link = f.o.nginx.join("sites-enabled/mainsail");
            if reinstall {
                f.old_web();
                fs::write(&cfg, b"# previous\n").unwrap();
                symlink("../sites-available/default", &link).unwrap();
            }
            f.host.active = failure == "probe";
            f.host.failure.set(Some(failure));
            let e = f.run(true).unwrap_err().to_string();
            assert!(e.contains("restored to its previous state"), "{e}");
            assert_eq!(
                fs::read_link(f.o.nginx.join("sites-enabled/default")).unwrap(),
                Path::new("../sites-available/default")
            );
            if reinstall {
                assert_eq!(fs::read(&cfg).unwrap(), b"# previous\n");
                assert_eq!(
                    fs::read_link(&link).unwrap(),
                    Path::new("../sites-available/default")
                );
                assert_eq!(fs::read(f.o.web().join("index.html")).unwrap(), b"old");
            } else {
                assert!(!cfg.exists() && !link.is_symlink() && !f.o.web().exists());
            }
            assert_eq!(
                f.host
                    .calls
                    .borrow()
                    .iter()
                    .filter(|s| *s == "nginx")
                    .count(),
                if matches!(failure, "final nginx" | "final systemctl reload") {
                    3
                } else {
                    2
                }
            );
            f.clean();
        }
    }
}

struct BrokenFs(&'static str);
impl BundleFs for BrokenFs {
    fn stage(&self, parent: &Path) -> Result<TempDir> {
        if self.0 == "stage" {
            return fail("stage failed");
        }
        LocalFs.stage(parent)
    }
    fn switch(&self, _: &Path, _: &Path, replace: bool) -> Result<()> {
        assert!(replace);
        fail("atomic exchange failed")
    }
}

#[test]
fn staging_and_atomic_swap_failures_preserve_live_tree() {
    for failure in ["stage", "switch"] {
        let f = Fixture::new("fluidd");
        f.old_web();
        assert!(f.run_with_fs(true, &BrokenFs(failure)).is_err());
        assert_eq!(fs::read(f.o.web().join("index.html")).unwrap(), b"old");
        assert!(!f.o.nginx.join("sites-enabled/fluidd").exists());
        f.clean();
    }
}

#[test]
fn metadata_limits_abort_before_creating_the_payload() {
    let f = Fixture::new("fluidd");
    let archive = f.o.home.join("bundle.zip");
    fs::write(&archive, &f.release.bytes).unwrap();
    let payload = f.o.home.join("payload");
    for (count, bytes) in [(0, 3), (1, 2)] {
        assert!(bundle::extract(File::open(&archive).unwrap(), &payload, count, bytes).is_err());
        assert!(!payload.exists());
    }
    bundle::extract(File::open(archive).unwrap(), &payload, 1, 3).unwrap();
    assert_eq!(fs::read(payload.join("index.html")).unwrap(), b"new");
}

#[test]
fn missing_site_directories_created_and_rolled_back() {
    let f = Fixture::new("mainsail");
    let dirs = ["sites-available", "sites-enabled"].map(|s| f.o.nginx.join(s));
    for dir in &dirs {
        fs::remove_dir(dir).unwrap();
    }
    f.host.failure.set(Some("nginx"));
    assert!(f.run(false).unwrap_err().to_string().contains("restored"));
    assert!(dirs.iter().all(|p| !p.exists()));
    f.run(false).unwrap();
    assert!(dirs.iter().all(|p| p.is_dir()));
}

#[test]
fn existing_link_and_private_bundle_are_not_followed_or_served() {
    let mut f = Fixture::new("mainsail");
    f.o.keep_installed = true;
    f.old_web();
    symlink(f.o.pins.clone(), f.o.web().join("unrelated")).unwrap();
    assert!(f.run(false).unwrap_err().to_string().contains("overwrite"));
    assert!(f.release.calls.borrow().is_empty());
    let cfg = f.o.nginx.join("sites-available/mainsail");
    symlink(&f.o.pins, &cfg).unwrap();
    assert!(f
        .run(true)
        .unwrap_err()
        .to_string()
        .contains("regular available site"));
    assert!(cfg.is_symlink() && f.o.pins.is_file());
    f.clean();
}

#[test]
fn active_transaction_is_never_reused_or_removed() {
    let mut f = Fixture::new("mainsail");
    let tx = f.o.nginx.join(".katana-install-ui");
    fs::create_dir(&tx).unwrap();
    fs::write(tx.join("old-site"), "previous").unwrap();
    for dry_run in [true, false] {
        f.o.dry_run = dry_run;
        let err = f.run(true).unwrap_err().to_string();
        assert!(err.contains("recovery") && err.contains(tx.to_str().unwrap()));
        assert!(f.host.calls.borrow().is_empty() && f.release.calls.borrow().is_empty());
        assert_eq!(fs::read(tx.join("old-site")).unwrap(), b"previous");
    }
    assert!(!f.o.web().exists());
}

#[test]
fn restores_running_and_enabled_service_state_on_activation_failure() {
    for active in [true, false] {
        let mut f = Fixture::new("fluidd");
        f.host.active = active;
        f.host.unit_file_state = if active { "enabled" } else { "disabled" };
        f.host.failure.set(Some("systemctl reload"));
        assert!(f.run(false).unwrap_err().to_string().contains("restored"));
        let calls = f.host.calls.borrow();
        let service_calls: Vec<_> = calls
            .iter()
            .map(String::as_str)
            .filter(|s| s.starts_with("systemctl"))
            .collect();
        if active {
            assert_eq!(service_calls, ["systemctl reload", "systemctl reload"]);
        } else {
            assert_eq!(
                service_calls,
                [
                    "systemctl enable",
                    "systemctl start",
                    "systemctl reload",
                    "systemctl stop",
                    "systemctl disable"
                ]
            );
        }
    }
}

#[test]
fn runtime_enablement_is_made_persistent_and_restored_on_probe_failure() {
    for succeeds in [true, false] {
        let mut f = Fixture::new("mainsail");
        f.host.active = true;
        f.host.unit_file_state = "enabled-runtime";
        f.default(true); // port 80 stays occupied
        if !succeeds {
            f.host.failure.set(Some("probe"));
        }
        assert_eq!(f.run(false).is_ok(), succeeds);
        let calls = f.host.calls.borrow();
        let actual: Vec<_> = calls
            .iter()
            .map(String::as_str)
            .filter(|s| s.starts_with("systemctl") || s.starts_with("probe"))
            .collect();
        let mut expected = vec!["systemctl enable", "systemctl reload", "probe 81"];
        expected.push("systemctl reload");
        if !succeeds {
            expected.extend(["systemctl disable", "systemctl --runtime enable"]);
        }
        assert_eq!(actual, expected);
        f.clean();
    }
}

#[test]
fn plan_checks_web_and_site_replacement_without_host_changes() {
    let mut f = Fixture::new("mainsail");
    f.o.dry_run = true;
    f.o.yes = false;
    f.o.keep_installed = true;
    reusable_dir(&f.o.web());
    assert!(f
        .run(false)
        .unwrap_err()
        .to_string()
        .contains("replacing the web root"));
    assert!(f.run(true).is_ok());
    reusable_file(&f.o.web().join("index.html"), "existing");
    fs::write(f.o.nginx.join("sites-available/mainsail"), "# custom").unwrap();
    assert!(f
        .run(false)
        .unwrap_err()
        .to_string()
        .contains("existing nginx site"));
    assert!(f.run(true).is_ok());
    assert!(f.host.calls.borrow().is_empty() && f.release.calls.borrow().is_empty());
    f.clean();
}

#[test]
fn log_symlink_into_retained_web_root_is_refused_before_activation() {
    let mut f = Fixture::new("mainsail");
    f.o.keep_installed = true;
    f.old_web();
    symlink(f.o.web(), &f.o.logs).unwrap();
    for missing_child in [false, true] {
        if missing_child {
            f.o.logs.push("missing");
        }
        for plan in [true, false] {
            f.o.dry_run = plan;
            assert!(f
                .run(true)
                .unwrap_err()
                .to_string()
                .contains("log directory"));
        }
    }
    assert!(f.host.calls.borrow().is_empty() && f.release.calls.borrow().is_empty());
    f.clean();
}

#[test]
fn provision_detects_executable_outside_login_path() {
    for executable in [true, false] {
        let mut f = Fixture::new("mainsail");
        f.o.provision = true;
        let sbin = f.host.root.join("usr/sbin");
        fs::create_dir_all(&sbin).unwrap();
        let nginx = sbin.join("nginx");
        fs::write(&nginx, "").unwrap();
        fs::set_permissions(
            &nginx,
            Permissions::from_mode(if executable { 0o755 } else { 0o644 }),
        )
        .unwrap();
        f.run(false).unwrap();
        assert_eq!(
            f.host.calls.borrow().iter().any(|c| c == "apt-get"),
            !executable
        );
    }
}

#[test]
fn oversized_entry_count_is_refused_before_reading_any_central_header() {
    let mut f = Fixture::new("fluidd");
    let bytes = &mut f.release.bytes;
    let end = bytes.len() - 22;
    bytes[end + 8..end + 10].copy_from_slice(&20_000u16.to_le_bytes());
    bytes[end + 10..end + 12].copy_from_slice(&20_000u16.to_le_bytes());
    // An index-first implementation would report an invalid header instead.
    let central = u32::from_le_bytes(bytes[end + 16..end + 20].try_into().unwrap()) as usize;
    bytes[central] = 0;
    f.pin_digest();
    assert!(f
        .run(false)
        .unwrap_err()
        .to_string()
        .contains("too many ZIP entries"));
    assert!(f.host.calls.borrow().is_empty());
    f.clean();
}

#[test]
fn central_directory_count_includes_duplicate_names() {
    // The full index coalesces duplicate names. A limit applied to archive.len()
    // would accept both directory entries when only one is permitted.
    let mut writer = zip::ZipWriter::new(Cursor::new(Vec::new()));
    for name in ["file1", "file2"] {
        writer
            .start_file(name, SimpleFileOptions::default())
            .unwrap();
    }
    let mut bytes = writer.finish().unwrap().into_inner();
    while let Some(pos) = bytes.windows(5).position(|name| name == b"file2") {
        bytes[pos + 4] = b'1';
    }
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().join("archive");
    fs::write(&path, bytes).unwrap();
    let payload = dir.path().join("payload");
    let err = bundle::extract(File::open(path).unwrap(), &payload, 1, 100).unwrap_err();
    assert!(err.to_string().contains("too many ZIP entries"));
    assert!(!payload.exists());
}

#[test]
fn zip64_directory_count_is_checked_before_indexing() {
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().join("archive");
    let mut bytes = archive("index.html", false);
    let pos = bytes.len() - 22;
    let mut end = bytes.split_off(pos);
    let size = u32::from_le_bytes(end[12..16].try_into().unwrap());
    let offset = u32::from_le_bytes(end[16..20].try_into().unwrap());
    // Standard ZIP64 end record and locator, with sentinel values in the ZIP32 footer.
    bytes.extend_from_slice(b"PK\x06\x06");
    bytes.extend_from_slice(&44u64.to_le_bytes());
    bytes.extend_from_slice(&[45, 0, 45, 0]);
    bytes.extend_from_slice(&[0; 8]);
    for value in [1, 1, u64::from(size), u64::from(offset)] {
        bytes.extend_from_slice(&value.to_le_bytes());
    }
    bytes.extend_from_slice(b"PK\x06\x07\0\0\0\0");
    bytes.extend_from_slice(&(pos as u64).to_le_bytes());
    bytes.extend_from_slice(&1u32.to_le_bytes());
    end[8..20].fill(0xff);
    bytes.extend_from_slice(&end);
    fs::write(&path, &bytes).unwrap();
    let payload = dir.path().join("payload");
    let err = bundle::extract(File::open(&path).unwrap(), &payload, 0, 3).unwrap_err();
    assert!(err.to_string().contains("too many ZIP entries"));
    bundle::extract(File::open(path).unwrap(), &payload, 1, 3).unwrap();
    assert_eq!(fs::read(payload.join("index.html")).unwrap(), b"new");
}

#[test]
fn replacing_a_tree_refuses_mounted_files_and_directories() {
    for bind in [false, true] {
        let mut f = Fixture::new("fluidd");
        f.old_web();
        let data = fs::canonicalize(f.o.web()).unwrap().join("user data");
        fs::create_dir(&data).unwrap();
        fs::write(data.join("keep"), "original").unwrap();
        if bind {
            // Same st_dev as all the other fixture files. Mountinfo escapes spaces.
            let name = data.to_str().unwrap().replace(' ', r"\040");
            f.host.mountinfo = format!("2 1 0:1 /source {name} rw - ext4 /dev/root rw\n").into();
        } else {
            f.host.other_device = Some(data.join("keep"));
        }
        for dry_run in [true, false] {
            f.o.dry_run = dry_run;
            assert!(f.run(true).unwrap_err().to_string().contains("mount point"));
            assert_eq!(fs::read(data.join("keep")).unwrap(), b"original");
            assert_eq!(fs::read(f.o.web().join("index.html")).unwrap(), b"old");
            assert!(f.host.calls.borrow().is_empty() && f.release.calls.borrow().is_empty());
            f.clean();
        }
    }
}

#[test]
fn web_replacement_protects_the_existing_parent_of_a_missing_core_destination() {
    let mut f = Fixture::new("fluidd");
    f.old_web();
    let instance = f.o.web().join("instance");
    reusable_dir(&instance);
    reusable_file(&instance.join("local.cfg"), "keep");
    let alias = f.o.home.join("data");
    symlink(&instance, &alias).unwrap();
    let missing = alias.join("missing/config");
    f.o.core_destinations.push(missing.clone());
    for plan in [true, false] {
        f.o.dry_run = plan;
        let error = f.run(true).unwrap_err().to_string();
        assert!(error.contains(instance.to_str().unwrap()), "{error}");
        assert!(error.contains(missing.to_str().unwrap()), "{error}");
        assert_eq!(fs::read(instance.join("local.cfg")).unwrap(), b"keep");
        assert!(f.host.calls.borrow().is_empty() && f.release.calls.borrow().is_empty());
    }
    f.o.dry_run = true;
    f.o.keep_installed = true;
    assert!(f.run(true).unwrap().contains("reuse existing"));
}

#[test]
fn unsafe_final_log_files_are_refused_in_plan_and_apply() {
    for suffix in ["access", "error"] {
        let mut f = Fixture::new("fluidd");
        f.old_web();
        fs::create_dir(&f.o.logs).unwrap();
        let log = f.o.logs.join(format!("fluidd_{suffix}.log"));
        symlink(f.o.web().join("index.html"), &log).unwrap();
        for symlink in [true, false] {
            if !symlink {
                fs::remove_file(&log).unwrap();
                fs::create_dir(&log).unwrap();
            }
            for dry_run in [true, false] {
                f.o.dry_run = dry_run;
                let err = f.run(true).unwrap_err().to_string();
                assert!(
                    err.contains("unsafe nginx log file") && err.contains(log.to_str().unwrap())
                );
                assert!(f.host.calls.borrow().is_empty() && f.release.calls.borrow().is_empty());
                assert_eq!(fs::read(f.o.web().join("index.html")).unwrap(), b"old");
            }
        }
    }
}

#[test]
fn implicit_listeners_leave_port_80_to_existing_sites() {
    for (name, site, port) in [
        (
            "sites-enabled/other",
            "server { listen 443; } server { location / { return 200; } }",
            81,
        ),
        ("sites-enabled/other", "server { listen localhost; }", 81),
        (
            "nginx.conf",
            "http { server { server_name local; } include sites-enabled/*; }",
            81,
        ),
        (
            "sites-enabled/other",
            "server { # listen 80;\n listen\n443; }",
            80,
        ),
    ] {
        let f = Fixture::new("fluidd");
        fs::write(f.o.nginx.join(name), site).unwrap();
        assert!(
            f.run(false).unwrap().ends_with(&format!("port {port}")),
            "{site}"
        );
        let cfg = fs::read_to_string(f.o.nginx.join("sites-enabled/fluidd")).unwrap();
        assert_eq!(cfg.contains("default_server"), port == 80);
    }
}

#[test]
fn keep_installed_plan_reports_the_bundle_that_apply_will_serve() {
    let mut f = Fixture::new("fluidd");
    f.o.dry_run = true;
    f.o.keep_installed = true;
    assert!(f.run(false).unwrap().contains("deploy fluidd v1"));
    f.old_web();
    let plan = f.run(false).unwrap();
    assert!(plan.contains("reuse existing fluidd bundle") && !plan.contains("v1"));
    assert!(f.host.calls.borrow().is_empty() && f.release.calls.borrow().is_empty());
}

#[test]
fn mount_appearing_during_activation_preserves_staged_old_tree() {
    let f = Fixture::new("fluidd");
    f.old_web();
    f.host.failure.set(Some("late mount"));
    let err = f.run(true).unwrap_err().to_string();
    let old = fs::read_dir(&f.o.home)
        .unwrap()
        .map(|e| e.unwrap().path())
        .find(|path| path.join("payload/index.html").is_file())
        .unwrap();
    assert!(err.contains("UI is active") && err.contains(old.to_str().unwrap()));
    assert_eq!(fs::read(old.join("payload/index.html")).unwrap(), b"old");
    assert_eq!(fs::read(f.o.web().join("index.html")).unwrap(), b"new");
}

#[test]
fn competing_transaction_after_preflight_keeps_its_recovery_files() {
    let f = Fixture::new("fluidd");
    f.host.failure.set(Some("transaction race"));
    let err = f.run(false).unwrap_err().to_string();
    let tx = f.o.nginx.join(".katana-install-ui");
    assert!(err.contains("cannot reserve") && err.contains(tx.to_str().unwrap()));
    assert_eq!(
        fs::read(tx.join("old-site")).unwrap(),
        b"competing transaction"
    );
    assert!(!f.o.web().exists());
}

#[test]
fn rollback_retains_mounted_payload_and_names_recovery_path() {
    for existing in [false, true] {
        let f = Fixture::new("fluidd");
        if existing {
            f.old_web();
        }
        f.host.failure.set(Some("mounted rollback"));
        let err = f.run(existing).unwrap_err().to_string();
        let stage = fs::read_dir(&f.o.home)
            .unwrap()
            .map(|e| e.unwrap().path())
            .find(|path| path.join("payload/data/keep").exists())
            .unwrap();
        assert!(err.contains("wrong site served") && err.contains("mount point"));
        assert!(err.contains(&format!("retained stage at {}", stage.display())));
        assert!(!f.o.nginx.join(".katana-install-ui").exists());
        assert_eq!(
            fs::read(stage.join("payload/data/keep")).unwrap(),
            b"operator data"
        );
        assert_eq!(fs::read(stage.join("payload/index.html")).unwrap(), b"new");
        if existing {
            assert_eq!(fs::read(f.o.web().join("index.html")).unwrap(), b"old");
        } else {
            assert!(!f.o.web().exists());
        }
    }
}

#[test]
fn keep_installed_refuses_group_or_world_writable_entries() {
    for (name, mode) in [
        ("", 0o775),
        ("index.html", 0o646),
        ("assets", 0o757),
        ("assets/app", 0o664),
    ] {
        let mut f = Fixture::new("fluidd");
        f.old_web();
        reusable_dir(&f.o.web().join("assets"));
        reusable_file(&f.o.web().join("assets/app"), "asset");
        f.o.keep_installed = true;
        f.o.dry_run = true;
        assert!(f
            .run(false)
            .unwrap()
            .contains("reuse existing fluidd bundle"));
        fs::set_permissions(f.o.web().join(name), Permissions::from_mode(mode)).unwrap();
        for dry_run in [true, false] {
            f.o.dry_run = dry_run;
            assert!(f.run(false).unwrap_err().to_string().contains("overwrite"));
            assert!(f.release.calls.borrow().is_empty() && f.host.calls.borrow().is_empty());
        }
        assert!(f.run(true).unwrap().contains("fluidd v1"));
        assert_eq!(fs::read(f.o.web().join("index.html")).unwrap(), b"new");
    }
}

#[test]
fn ordinary_nginx_arguments_preserve_listener_and_block_boundaries() {
    let mut f = Fixture::new("fluidd");
    fs::write(
        f.o.nginx.join("sites-enabled/other"),
        r#"server {
            location ~ \.css$ {
                add_header X-Asset ${uri}.css;
                return 200 "escaped \"; listen 82; }";
            }
            location / { return 200 literal\;value; }
            listen 81;
        }
        server { location /${host} { return 200; } }"#,
    )
    .unwrap();
    f.o.dry_run = true;
    f.run(false).unwrap();
    assert!(f.host.calls.borrow().is_empty() && f.release.calls.borrow().is_empty());
    f.o.dry_run = false;
    assert!(f.run(false).unwrap().ends_with("port 82"));
}

#[test]
fn unresolved_listener_or_include_argument_still_blocks_inspection() {
    for (directive, reason) in [
        ("listen ${port};", "unsupported nginx listener"),
        ("include ${dir}/other.conf;", "unresolved nginx include"),
        (r"listen 8\0;", "unsupported nginx listener"),
    ] {
        let mut f = Fixture::new("fluidd");
        fs::write(
            f.o.nginx.join("sites-enabled/other"),
            format!("server {{ {directive} }}"),
        )
        .unwrap();
        for dry_run in [true, false] {
            f.o.dry_run = dry_run;
            assert!(f.run(false).unwrap_err().to_string().contains(reason));
            assert!(f.release.calls.borrow().is_empty() && f.host.calls.borrow().is_empty());
        }
    }
}

#[test]
fn only_included_nginx_files_affect_port_selection() {
    for (name, pattern) in [
        ("conf.d/legacy.conf", "conf.d/*.conf"),
        ("modules-enabled/legacy.conf", "modules-enabled/*.conf"),
        ("mime.types", "mime.types"),
        ("sites-enabled/legacy", "sites-enabled/*"),
    ] {
        let mut f = Fixture::new("fluidd");
        let file = f.o.nginx.join(name);
        fs::create_dir_all(file.parent().unwrap()).unwrap();
        fs::write(file, "include custom/*.conf;").unwrap();
        let main = f.o.nginx.join("nginx.conf");
        fs::write(&main, format!("http {{ include {pattern}; }}")).unwrap();
        f.o.dry_run = true;
        assert!(f
            .run(false)
            .unwrap_err()
            .to_string()
            .contains("unresolved nginx include 'custom/*.conf'"));
        let active = if pattern == "sites-enabled/*" {
            "conf.d/*.conf"
        } else {
            "sites-enabled/*"
        };
        fs::write(main, format!("http {{ include {active}; }}")).unwrap();
        f.run(false).unwrap();
        if pattern != "sites-enabled/*" {
            f.o.dry_run = false;
            assert!(f.run(false).unwrap().ends_with("port 80"));
        }
    }
}

#[test]
fn provisioning_rechecks_preseeded_mime_include_after_package_install() {
    for supplied in [false, true] {
        let mut f = Fixture::new("fluidd");
        let mime = f.o.nginx.join("mime.types");
        fs::write(
            f.o.nginx.join("nginx.conf"),
            format!(
                r#"http {{ include "{}"; include sites-enabled/*; }}"#,
                mime.display()
            ),
        )
        .unwrap();
        f.o.dry_run = true;
        assert!(f.run(false).unwrap_err().to_string().contains("mime.types"));
        f.o.provision = true;
        f.run(false).unwrap();
        assert!(!mime.exists());
        assert!(f.host.calls.borrow().is_empty() && f.release.calls.borrow().is_empty());

        f.o.dry_run = false;
        if supplied {
            assert!(f.run(false).unwrap().ends_with("port 80"));
            assert!(mime.is_file());
        } else {
            f.host.failure.set(Some("missing package mime"));
            assert!(f.run(false).unwrap_err().to_string().contains("mime.types"));
            assert!(!f.o.web().exists());
            f.clean();
        }
        assert_eq!(f.host.calls.borrow()[0], "apt-get");
    }
}

#[test]
fn unresolved_includes_block_port_selection_even_with_overwrite() {
    for (file, config, included) in [
        (
            "nginx.conf",
            "http { include custom/*.conf; include sites-enabled/*; }",
            "server { listen 81; }",
        ),
        (
            "sites-enabled/other",
            "server { listen 80; include custom/listeners.conf; }",
            "listen 81;",
        ),
    ] {
        let mut f = Fixture::new("fluidd");
        fs::create_dir(f.o.nginx.join("custom")).unwrap();
        fs::write(f.o.nginx.join("custom/listeners.conf"), included).unwrap();
        fs::write(f.o.nginx.join(file), config).unwrap();
        for dry_run in [true, false] {
            f.o.dry_run = dry_run;
            let err = f.run(true).unwrap_err().to_string();
            assert!(
                err.contains("cannot select a port")
                    && err.contains("unresolved nginx include 'custom/")
            );
            assert!(f.release.calls.borrow().is_empty() && f.host.calls.borrow().is_empty());
            f.clean();
        }
    }
    let mut f = Fixture::new("fluidd");
    let prefix = f.host.root.join("nginx[12]");
    fs::rename(&f.o.nginx, &prefix).unwrap();
    f.o.nginx = prefix;
    let sites = f.host.root.join("nginx1/sites-enabled");
    fs::create_dir_all(&sites).unwrap();
    fs::write(sites.join("other"), "server { listen 81; }").unwrap();
    f.o.dry_run = true;
    assert!(f
        .run(true)
        .unwrap_err()
        .to_string()
        .contains("unresolved nginx include"));
}

#[test]
fn hard_links_from_nginx_logs_to_retained_assets_block_plan_and_apply() {
    for suffix in ["access", "error"] {
        let mut f = Fixture::new("fluidd");
        f.old_web();
        f.o.keep_installed = true;
        fs::create_dir(&f.o.logs).unwrap();
        let log = f.o.logs.join(format!("fluidd_{suffix}.log"));
        fs::hard_link(f.o.web().join("index.html"), &log).unwrap();
        for dry_run in [true, false] {
            f.o.dry_run = dry_run;
            let err = f.run(true).unwrap_err().to_string();
            assert!(err.contains("unsafe nginx log file") && err.contains(log.to_str().unwrap()));
            assert!(f.release.calls.borrow().is_empty() && f.host.calls.borrow().is_empty());
        }
        assert_eq!(fs::read(log).unwrap(), b"old");
    }
}

#[test]
fn missing_nginx_configuration_requires_pending_package_provisioning() {
    for missing_root in [true, false] {
        let mut f = Fixture::new("fluidd");
        if missing_root {
            fs::remove_dir_all(&f.o.nginx).unwrap();
        } else {
            fs::remove_file(f.o.nginx.join("nginx.conf")).unwrap();
        }
        for dry_run in [true, false] {
            f.o.dry_run = dry_run;
            let err = f.run(false).unwrap_err().to_string();
            assert!(err.contains("cannot read nginx configuration") && err.contains("nginx.conf"));
            assert!(f.release.calls.borrow().is_empty() && f.host.calls.borrow().is_empty());
        }
        f.o.provision = true;
        f.o.dry_run = true;
        let package_dir = f.host.nginx_package_dir();
        f.o.nginx = f.host.root.join("custom-nginx");
        assert!(f
            .run(false)
            .unwrap_err()
            .to_string()
            .contains("custom-nginx"));
        f.o.nginx = package_dir;
        let executable = f.host.root.join("usr/sbin/nginx");
        fs::create_dir_all(executable.parent().unwrap()).unwrap();
        fs::write(&executable, "").unwrap();
        fs::set_permissions(&executable, Permissions::from_mode(0o755)).unwrap();
        assert!(f.run(false).unwrap_err().to_string().contains("nginx.conf"));
        fs::remove_file(executable).unwrap();
        f.run(false).unwrap();
        assert!(f.release.calls.borrow().is_empty() && f.host.calls.borrow().is_empty());
        assert!(!f.o.nginx.join("nginx.conf").exists());
        f.o.dry_run = false;
        assert!(f.run(false).unwrap().ends_with("port 81"));
    }
}

#[test]
fn unchanged_managed_site_keeps_its_port_when_a_lower_port_becomes_free() {
    let mut f = Fixture::new("mainsail");
    f.run(false).unwrap();
    f.o.ui = "fluidd".into();
    f.pin_digest();
    assert!(f.run(false).unwrap().ends_with("port 81"));
    fs::remove_file(f.o.nginx.join("sites-enabled/mainsail")).unwrap();
    f.o.keep_installed = true;
    for allow in [false, true] {
        assert!(f.run(allow).unwrap().ends_with("port 81"));
        assert!(fs::read_to_string(f.o.nginx.join("sites-enabled/fluidd"))
            .unwrap()
            .contains("listen [::]:81;"));
    }
    fs::write(
        f.o.nginx.join("sites-enabled/other"),
        "server { listen 81; }",
    )
    .unwrap();
    assert!(f.run(false).unwrap_err().to_string().contains("overwrite"));
    assert!(f.run(true).unwrap().ends_with("port 80"));
}

#[test]
fn upstream_change_keeps_the_available_ui_listener_with_consent() {
    let mut f = Fixture::new("mainsail");
    let other = f.o.nginx.join("sites-enabled/other");
    fs::write(&other, "server { listen 80; }").unwrap();
    f.o.unattended = true;
    f.o.moonraker = Some(crate::install_klipper::MoonrakerEndpoint {
        bind: Some(std::net::Ipv6Addr::LOCALHOST.into()),
        port: 7125,
    });
    assert!(f.run(false).unwrap().ends_with("port 81"));
    fs::remove_file(other).unwrap();
    let site = f.o.nginx.join("sites-enabled/mainsail");
    let previous = fs::read(&site).unwrap();
    f.o.moonraker = Some(crate::install_klipper::MoonrakerEndpoint {
        bind: Some(std::net::Ipv6Addr::LOCALHOST.into()),
        port: 7131,
    });
    f.o.keep_installed = true;
    for dry_run in [true, false] {
        f.o.dry_run = dry_run;
        assert!(f.run(false).unwrap_err().to_string().contains("overwrite"));
        assert_eq!(fs::read(&site).unwrap(), previous);
    }
    assert!(f.run(true).unwrap().ends_with("port 81"));
    let updated = fs::read_to_string(site).unwrap();
    assert!(updated.contains("listen 81;") && updated.contains("listen [::]:81;"));
    assert_eq!(updated.matches(":7131").count(), 6);
}

#[test]
fn standalone_reinstall_recovers_only_a_verified_upstream_port() {
    for (bind, proxy) in [
        (None, "localhost"),
        (Some(std::net::Ipv4Addr::LOCALHOST.into()), "127.0.0.1"),
        (Some(std::net::Ipv6Addr::LOCALHOST.into()), "[::1]"),
    ] {
        let mut f = Fixture::new("mainsail");
        f.o.unattended = true;
        f.o.moonraker = Some(crate::install_klipper::MoonrakerEndpoint { bind, port: 7131 });
        f.run(false).unwrap();
        let cfg = f.o.nginx.join("sites-available/mainsail");
        let site = fs::read_to_string(&cfg).unwrap();
        f.o.unattended = false;
        f.o.moonraker = None;
        f.o.keep_installed = true;
        for overwrite in [false, true] {
            f.run(overwrite).unwrap();
            let current = fs::read_to_string(&cfg).unwrap();
            assert_eq!(
                current
                    .matches(&format!("proxy_pass http://{proxy}:7131"))
                    .count(),
                6
            );
        }

        let edited = site.replace(":7131/websocket", ":7132/websocket");
        fs::write(&cfg, &edited).unwrap();
        assert!(f.run(false).unwrap_err().to_string().contains("overwrite"));
        assert_eq!(fs::read_to_string(&cfg).unwrap(), edited);
        f.run(true).unwrap();
        assert_eq!(
            fs::read_to_string(cfg)
                .unwrap()
                .matches("proxy_pass http://localhost:7125")
                .count(),
            6
        );
    }
}

#[test]
fn only_tcp_listeners_conflict_with_moonraker() {
    let mut f = Fixture::new("mainsail");
    f.o.unattended = true;
    f.o.moonraker = Some(crate::install_klipper::MoonrakerEndpoint {
        bind: Some(std::net::Ipv4Addr::UNSPECIFIED.into()),
        port: 7125,
    });
    f.o.dry_run = true;
    let main = f.o.nginx.join("nginx.conf");
    for config in [
        "stream { server { listen 7125 udp reuseport; } }",
        "http { server { listen [::]:7125 quic reuseport; } }",
    ] {
        fs::write(&main, config).unwrap();
        f.run(false).unwrap();
    }
    fs::write(
        &main,
        "stream { server { listen 7125 udp; } server { listen 7125; } }",
    )
    .unwrap();
    assert!(f
        .run(false)
        .unwrap_err()
        .to_string()
        .contains("Moonraker port 7125"));
}

#[test]
fn disabled_site_exceeding_the_read_limit_blocks_even_with_overwrite() {
    let mut f = Fixture::new("mainsail");
    f.o.dry_run = true;
    let cfg = f.o.nginx.join("sites-available/mainsail");
    let size = (8 << 20) + 1;
    File::create(&cfg).unwrap().set_len(size).unwrap();
    for overwrite in [false, true] {
        let error = f.run(overwrite).unwrap_err().to_string();
        assert!(error.contains("exceeds 8388608 bytes"), "{error}");
        assert_eq!(fs::metadata(&cfg).unwrap().len(), size);
        assert!(!f.o.nginx.join("sites-enabled/mainsail").exists());
    }
}

#[test]
fn disabled_site_with_non_utf8_bytes_requires_consent_and_can_be_restored() {
    let mut f = Fixture::new("fluidd");
    let cfg = f.o.nginx.join("sites-available/fluidd");
    let original = b"# operator comment: \xff\n";
    fs::write(&cfg, original).unwrap();
    f.o.dry_run = true;
    assert!(f.run(false).unwrap_err().to_string().contains("overwrite"));
    f.run(true).unwrap();
    assert_eq!(fs::read(&cfg).unwrap(), original);
    f.o.dry_run = false;
    f.host.failure.set(Some("nginx"));
    assert!(f.run(true).is_err());
    assert_eq!(fs::read(&cfg).unwrap(), original);
    assert!(!f.o.nginx.join("sites-enabled/fluidd").exists());
    f.host.failure.set(None);
    f.run(true).unwrap();
    assert!(fs::read_to_string(cfg).unwrap().contains("proxy_pass"));
}
