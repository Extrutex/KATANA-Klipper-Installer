//! Web UI release installation. Only the nginx adapter runs privileged commands.
pub(crate) mod bundle;
mod host;
mod nginx;

use crate::install_path::{kind, resolved_destination};
use crate::report::{Check, Report};
use bundle::{BundleFs, Download, Pin};
use host::Admin;
use std::collections::BTreeMap;
use std::fs::{self, File, Permissions};
use std::io::{ErrorKind, IsTerminal};
use std::os::unix::fs::{MetadataExt, PermissionsExt};
use std::path::{Component, Path, PathBuf};

type Result<T> = std::result::Result<T, Box<dyn std::error::Error>>;
fn fail<T>(message: impl Into<String>) -> Result<T> {
    Err(message.into().into())
}

#[derive(Clone)]
pub struct Options {
    pub unattended: bool,
    pub core_destinations: Vec<PathBuf>,
    pub held_home: Option<std::rc::Rc<File>>,
    pub moonraker: Option<crate::install_klipper::MoonrakerEndpoint>,
    ui: String,
    pins: PathBuf,
    home: PathBuf,
    nginx: PathBuf,
    logs: PathBuf,
    mirror: Option<String>,
    keep_installed: bool,
    provision: bool,
    pub dry_run: bool,
    pub json: bool,
    yes: bool,
}

impl Options {
    pub fn parse(args: &[String]) -> std::result::Result<Self, String> {
        let mut flags = BTreeMap::new();
        let mut args = args.iter();
        while let Some(flag) = args.next() {
            let value = match flag.as_str() {
                "--json" | "--dry-run" | "--yes" | "--keep-installed" | "--provision-nginx" => "",
                "--ui" | "--versions-file" | "--home" | "--nginx-dir" | "--nginx-log-dir"
                | "--mirror-url" => args
                    .next()
                    .filter(|s| !s.is_empty() && !s.starts_with("--"))
                    .ok_or_else(|| format!("{flag} requires a value"))?,
                _ => return Err(format!("unknown option: {flag}")),
            };
            if flags.insert(flag.as_str(), value).is_some() {
                return Err(format!("duplicate option: {flag}"));
            }
        }
        let path = |flag: &str| -> std::result::Result<PathBuf, String> {
            let value = flags
                .get(flag)
                .ok_or_else(|| format!("{flag} is required"))?;
            let p = PathBuf::from(value);
            if !p.is_absolute()
                || p.parent().is_none()
                || p.components().any(|c| c == Component::ParentDir)
                || value
                    .chars()
                    .any(|c| c.is_control() || matches!(c, '$' | '"' | '\\'))
            {
                return Err(format!("{flag} requires a safe absolute path"));
            }
            Ok(p)
        };
        let ui = *flags.get("--ui").ok_or("--ui is required")?;
        if !matches!(ui, "mainsail" | "fluidd" | "horizon") {
            return Err(format!("unknown UI: {ui}"));
        }
        Ok(Self {
            unattended: false,
            core_destinations: Vec::new(),
            held_home: None,
            moonraker: None,
            ui: ui.to_owned(),
            pins: path("--versions-file")?,
            home: path("--home")?,
            nginx: path("--nginx-dir")?,
            logs: path("--nginx-log-dir")?,
            mirror: flags.get("--mirror-url").map(|s| s.to_string()),
            keep_installed: flags.contains_key("--keep-installed"),
            provision: flags.contains_key("--provision-nginx"),
            dry_run: flags.contains_key("--dry-run"),
            yes: flags.contains_key("--yes"),
            json: flags.contains_key("--json"),
        })
    }

    pub fn destinations(&self) -> [PathBuf; 4] {
        [
            self.web(),
            self.pins.clone(),
            self.nginx.clone(),
            self.logs.clone(),
        ]
    }

    fn web(&self) -> PathBuf {
        self.home.join(&self.ui)
    }
}

fn overwrite_allowed(classes: &str) -> bool {
    classes
        .split(|c: char| c == ',' || c.is_ascii_whitespace())
        .any(|s| s == "overwrite")
}

// A retained bundle will be served directly by the nginx worker. Only reuse
// a plain, publicly readable tree. A verified replacement still needs consent.
fn reusable_tree(root: &Path) -> Result<bool> {
    let mut pending = vec![root.to_owned()];
    while let Some(path) = pending.pop() {
        let meta = fs::symlink_metadata(&path)?;
        let mode = meta.permissions().mode();
        if mode & 0o022 != 0 {
            return Ok(false);
        }
        if meta.is_dir() && mode & 5 == 5 {
            for item in fs::read_dir(path)? {
                pending.push(item?.path());
            }
        } else if !meta.is_file() || mode & 4 == 0 {
            return Ok(false);
        }
    }
    Ok(true)
}

// Do not follow symlinks. An exchange would hand the entire old tree to
// recursive staging cleanup, including mounted files as well as directories.
fn check_replacement_tree(root: &Path, admin: &dyn Admin, o: &Options) -> Result<()> {
    // A bind mount can expose a descendant without changing its device or
    // putting a mount point in the old web tree. Its inode is visible here.
    let mut protected = BTreeMap::new();
    for destination in o
        .core_destinations
        .iter()
        .chain([&o.pins, &o.nginx, &o.logs])
    {
        let meta = fs::metadata(crate::install_path::existing_ancestor(destination)?)?;
        protected
            .entry((meta.dev(), meta.ino()))
            .or_insert(destination);
    }
    admin.check_mount_table(root)?;
    let device = fs::metadata(root.parent().ok_or("missing web root parent")?)?.dev();
    let mut pending = vec![root.to_owned()];
    while let Some(path) = pending.pop() {
        let meta = fs::symlink_metadata(&path)?;
        if let Some(destination) = protected.get(&(meta.dev(), meta.ino())) {
            return fail(format!(
                "cannot remove {}: it contains or aliases installation destination {}",
                path.display(),
                destination.display()
            ));
        }
        if admin.crosses_mount(&path, &meta, device)? {
            return fail(format!(
                "web root contains a mount point: {}",
                path.display()
            ));
        }
        if meta.is_dir() {
            for item in fs::read_dir(path)? {
                pending.push(item?.path());
            }
        }
    }
    Ok(())
}

fn check_staged_payload(stage: &tempfile::TempDir, admin: &dyn Admin, o: &Options) -> Result<()> {
    let payload = fs::canonicalize(stage.path())?.join("payload");
    check_replacement_tree(&payload, admin, o)
}

fn check_nginx_destinations(o: &Options, web: &Path) -> Result<()> {
    let nginx = resolved_destination(&o.nginx)?;
    if nginx.parent().is_none() || web.starts_with(&nginx) || nginx.starts_with(web) {
        return fail("nginx directory overlaps the web root");
    }
    if resolved_destination(&o.logs)?.starts_with(web) {
        return fail("nginx log directory is inside the web root");
    }
    for suffix in ["access", "error"] {
        let path = o.logs.join(format!("{}_{suffix}.log", o.ui));
        let unsafe_file = match fs::symlink_metadata(&path) {
            Ok(meta) => !meta.is_file() || meta.nlink() != 1,
            Err(e) if e.kind() == ErrorKind::NotFound => false,
            Err(e) => return Err(e.into()),
        };
        if unsafe_file || resolved_destination(&path)?.starts_with(web) {
            return fail(format!("unsafe nginx log file: {}", path.display()));
        }
    }
    Ok(())
}

fn install(
    o: &Options,
    download: &dyn Download,
    files: &dyn BundleFs,
    admin: &dyn Admin,
    overwrite: bool,
) -> Result<String> {
    let mut mirror = o.mirror.clone();
    let mut expected = None;
    if o.unattended {
        let prefix = format!("KATANA_{}", o.ui.to_ascii_uppercase());
        let setting = |name| -> Result<Option<String>> {
            std::env::var_os(format!("{prefix}_{name}"))
                .filter(|v| !v.is_empty())
                .map(|v| v.into_string().map_err(|_| "invalid mirror setting".into()))
                .transpose()
        };
        mirror = setting("URL")?;
        expected = setting("SHA256")?;
        if mirror.is_some() && expected.is_none() {
            return fail(format!("{prefix}_URL is set without {prefix}_SHA256"));
        }
        if mirror.is_none() && expected.is_some() {
            return fail(format!("{prefix}_SHA256 is set without {prefix}_URL"));
        }
    }
    let pin = match Pin::parse(
        &crate::install_path::read_text(&o.pins, 1 << 20)
            .map_err(|e| format!("version file: {e}"))?,
        &o.ui,
        mirror.as_deref(),
    ) {
        Ok(pin) => Some(pin),
        Err(e)
            if o.unattended
                && o.ui == "horizon"
                && e.to_string() == "BLOCKED: no released version pinned" =>
        {
            None
        }
        Err(e) => return Err(e),
    };
    if pin
        .as_ref()
        .is_some_and(|p| expected.is_some_and(|sha| !sha.eq_ignore_ascii_case(&p.sha)))
    {
        return fail("SHA-256 mismatch: mirror checksum differs from the version file");
    }
    let web = o.web();
    if o.nginx.starts_with(&web)
        || web.starts_with(&o.nginx)
        || o.pins.starts_with(&web)
        || o.logs.starts_with(&web)
    {
        return fail("web root overlaps the nginx directory, logs or version file");
    }
    if !o.yes && !o.dry_run {
        return fail("installation requires --yes");
    }
    let home = crate::install_path::home_directory(&o.home, o.held_home.as_ref())?;
    if !home.metadata()?.is_dir() {
        return fail("--home must name a directory");
    }
    if !o.dry_run {
        // Keep the destination checks and the entire apply under the same lock.
        rustix::fs::flock(&home, rustix::fs::FlockOperation::NonBlockingLockExclusive)
            .map_err(|e| format!("cannot lock web root parent: {e}"))?;
    }
    let resolved_home = fs::canonicalize(&o.home)?;
    if resolved_home.parent().is_none() {
        return fail("the filesystem root cannot be the web root parent");
    }
    let resolved_web = resolved_home.join(&o.ui);
    if fs::canonicalize(&o.pins)?.starts_with(&resolved_web) {
        return fail("version file is inside the web root");
    }
    check_nginx_destinations(o, &resolved_web)?;
    let tx = o.nginx.join(".katana-install-ui");
    if kind(&tx)?.is_some() {
        return fail(format!(
            "existing nginx transaction; inspect recovery files at {}",
            tx.display()
        ));
    }
    let existing = kind(&web)?;
    if existing.is_some_and(|t| !t.is_dir()) {
        return fail("existing web root is not a plain directory");
    }
    let plain_file =
        |name| -> Result<bool> { Ok(kind(&web.join(name))?.is_some_and(|t| t.is_file())) };
    let installed = plain_file("index.html")?;
    if o.ui == "horizon"
        && existing.is_some()
        && (kind(&web.join(".git"))?.is_some()
            || !(plain_file(".horizon-install")? || (installed && plain_file(".version")?)))
    {
        if pin.is_none() {
            return fail("BLOCKED: no released version pinned");
        }
        return fail("existing web root is not a managed HORIZON bundle");
    }
    let deploy = !(installed && o.keep_installed && reusable_tree(&web)?);
    let release = || pin.as_ref().ok_or("BLOCKED: no released version pinned");
    if deploy {
        release()?;
    }
    if deploy && existing.is_some() && !overwrite {
        return fail("replacing the web root requires KATANA_ALLOW_DESTRUCTIVE=overwrite");
    }
    if deploy && existing.is_some() {
        check_replacement_tree(&resolved_web, admin, o)?;
    }
    let provision = o.provision && !admin.nginx_installed();
    nginx::Plan::read(o, admin, overwrite, provision)?;
    if o.dry_run {
        let action = if deploy {
            format!("deploy {} {}", o.ui, release()?.version)
        } else {
            format!("reuse existing {} bundle", o.ui)
        };
        return Ok(format!(
            "Plan: {action} at {}, nginx in {}",
            web.display(),
            o.nginx.display()
        ));
    }
    let stage = if deploy {
        let stage = files
            .stage(&o.home)
            .map_err(|e| format!("cannot create staging directory: {e}"))?;
        bundle::prepare(release()?, &o.ui, stage.path(), download)?;
        Some(stage)
    } else {
        None
    };
    if provision {
        let mut args = vec![Path::new("install"), Path::new("-y")];
        if o.unattended {
            args.push(Path::new("--no-remove"));
        }
        args.push(Path::new("nginx"));
        admin.run("apt-get", &args, None)?;
    }
    // A single transaction directory also serializes port selection across homes.
    // Creation is exclusive. Recovery material from an interrupted run is kept.
    check_nginx_destinations(o, &resolved_web)?;
    admin
        .run(
            "mkdir",
            &["-m".as_ref(), "0700".as_ref(), "--".as_ref(), &tx],
            None,
        )
        .map_err(|e| format!("cannot reserve nginx transaction at {}: {e}", tx.display()))?;
    let mut activation_started = false;
    let result = (|| {
        let plan = nginx::Plan::read(o, admin, overwrite, false)?;
        let mode = home.metadata()?.permissions().mode();
        if let Some(stage) = &stage {
            if existing.is_some() {
                check_replacement_tree(&resolved_web, admin, o)?;
            }
            files.switch(&stage.path().join("payload"), &web, existing.is_some())?;
        }
        let activation = (|| {
            if mode & 1 == 0 {
                home.set_permissions(Permissions::from_mode(mode | 1))?;
            }
            activation_started = true;
            plan.activate(admin, &tx, &o.nginx, &web.join("index.html"))
        })();
        if let Err(cause) = activation {
            let mut errors = Vec::new();
            if mode & 1 == 0 {
                if let Err(e) = home.set_permissions(Permissions::from_mode(mode)) {
                    errors.push(e.to_string());
                }
            }
            if let Some(stage) = stage {
                let payload = stage.path().join("payload");
                let restore = if existing.is_some() {
                    files.switch(&payload, &web, true)
                } else {
                    files.switch(&web, &payload, false)
                };
                if let Err(e) = restore {
                    errors.push(format!(
                        "web root rollback failed: {e}; retained {}",
                        stage.keep().display()
                    ));
                } else if let Err(e) = check_staged_payload(&stage, admin, o) {
                    let recovery = format!(
                        "rolled-back payload is unsafe to remove: {e}; retained stage at {}",
                        stage.keep().display()
                    );
                    if errors.is_empty() && !cause.is::<nginx::RollbackFailure>() {
                        return fail(format!("{cause}; {recovery}"));
                    }
                    errors.push(recovery);
                }
            }
            if !errors.is_empty() {
                return Err(Box::new(nginx::RollbackFailure(format!(
                    "{cause}; {}; nginx transaction retained at {}",
                    errors.join(", "),
                    tx.display()
                ))) as Box<dyn std::error::Error>);
            }
            return Err(cause);
        }
        if let Some(stage) = stage {
            // Mounts can change while waiting for nginx. Keep the old tree
            // intact if it can no longer be proved safe to recursively remove.
            if existing.is_some() {
                if let Err(e) = check_staged_payload(&stage, admin, o) {
                    return fail(format!(
                        "UI is active; old web tree retained at {}: {e}",
                        stage.keep().display()
                    ));
                }
            }
            let path = stage.path().to_owned();
            stage.close().map_err(|e| {
                format!(
                    "UI is active, but cannot remove staging directory {}: {e}",
                    path.display()
                )
            })?;
        }
        Ok(format!(
            "{}{} {} on port {}",
            if plan.kept_default {
                "REFUSED: 'overwrite' for the modified or unverified default site. Kept it enabled. "
            } else {
                ""
            },
            o.ui,
            if deploy {
                release()?.version.as_str()
            } else {
                if o.ui == "horizon" && o.unattended {
                    "HORIZON already exists"
                } else {
                    "existing bundle"
                }
            },
            plan.port
        ))
    })();
    if result
        .as_ref()
        .is_err_and(|e| e.is::<nginx::RollbackFailure>())
    {
        return result;
    }
    if let Err(e) = crate::system::defer_cancellation(|| {
        if activation_started {
            admin.run("rm", &["-rf".as_ref(), "--".as_ref(), &tx], None)
        } else {
            admin.run("rmdir", &["--".as_ref(), &tx], None)
        }
    }) {
        return fail(format!(
            "{}; cannot clean nginx transaction at {}: {e}",
            result.unwrap_or_else(|e| e.to_string()),
            tx.display()
        ));
    }
    result
}

pub fn run(o: &Options) -> Report {
    let admin = host::Sudo {
        noninteractive: o.unattended
            || std::env::var("KATANA_NONINTERACTIVE").as_deref() == Ok("1")
            || !std::io::stdin().is_terminal(),
    };
    let outcome = install(
        o,
        &bundle::Curl,
        &bundle::LocalFs,
        &admin,
        overwrite_allowed(&std::env::var("KATANA_ALLOW_DESTRUCTIVE").unwrap_or_default()),
    );
    report(o, outcome)
}

fn report(o: &Options, outcome: Result<String>) -> Report {
    let name = match (o.ui.as_str(), o.dry_run) {
        ("mainsail", false) => "install_mainsail",
        ("fluidd", false) => "install_fluidd",
        ("horizon", false) => "install_horizon",
        ("mainsail", true) => "plan_mainsail",
        ("fluidd", true) => "plan_fluidd",
        _ => "plan_horizon",
    };
    let outcome = outcome.and_then(|detail| {
        if crate::system::interrupted() {
            fail("installation cancelled")
        } else {
            Ok(detail)
        }
    });
    let ok = outcome.is_ok();
    Report {
        checks: vec![Check::new(
            name,
            ok,
            !ok,
            outcome.unwrap_or_else(|e| e.to_string()),
        )],
    }
}

#[cfg(test)]
pub(crate) mod tests;
