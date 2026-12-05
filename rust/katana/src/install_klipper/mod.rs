//! Klipper and Moonraker host installation. Behavioural reference:
//! `modules/engine/install_klipper.sh` and `core/service_manager.sh`.
//! Every external program runs through `system::System`; user files are
//! written directly, system files only through the privileged adapter.
mod system;

use crate::report::{Check, Report};
use rustix::fs::{renameat_with, RenameFlags, CWD};
use std::collections::BTreeMap;
use std::fs::{self, File, FileType, OpenOptions};
use std::io::{ErrorKind, IsTerminal, Write};
use std::os::unix::fs::{FileTypeExt, MetadataExt, OpenOptionsExt, PermissionsExt};
use std::path::{Component as PathPart, Path, PathBuf};
use std::time::Duration;
use system::{run, Cmd, System};

type Result<T> = std::result::Result<T, Box<dyn std::error::Error>>;
fn fail<T>(message: impl Into<String>) -> Result<T> {
    Err(message.into().into())
}

const SECOND: Duration = Duration::from_secs(1);
const APT_LOCK: &str = "DPkg::Lock::Timeout=60";
const HEALTH_WAIT_SECONDS: u32 = 15;
/// Consecutive one-second polls Moonraker must stay active: `Type=simple`
/// reports active as soon as the process starts, before it can crash.
const HEALTH_STABLE_POLLS: u32 = 3;

const KLIPPER_PACKAGES: &[&str] = &[
    "virtualenv",
    "python3-dev",
    "libffi-dev",
    "build-essential",
    "libncurses-dev",
    "libusb-dev",
    "avrdude",
    "gcc-avr",
    "binutils-avr",
    "avr-libc",
    "stm32flash",
    "libnewlib-arm-none-eabi",
    "gcc-arm-none-eabi",
    "binutils-arm-none-eabi",
    "libusb-1.0-0-dev",
];
const MOONRAKER_PACKAGES: &[&str] = &[
    "python3-virtualenv",
    "python3-dev",
    "liblmdb-dev",
    "libopenjp2-7",
    "libsodium-dev",
    "zlib1g-dev",
    "libjpeg-dev",
    "packagekit",
    "python3-wheel",
    "python3-setuptools",
];

const KLIPPER_UNIT: &str = include_str!("templates/klipper.service");
const MOONRAKER_UNIT: &str = include_str!("templates/moonraker.service");
const PRINTER_CFG: &str = include_str!("templates/printer.cfg");
const MOONRAKER_CONF: &str = include_str!("templates/moonraker.conf");
const POLKIT_RULES: &str = include_str!("templates/moonraker.rules");
const POLKIT_PKLA: &str = include_str!("templates/moonraker.pkla");

#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub enum Component {
    Klipper,
    Moonraker,
}

impl Component {
    fn name(self) -> &'static str {
        match self {
            Self::Klipper => "klipper",
            Self::Moonraker => "moonraker",
        }
    }
    fn label(self) -> &'static str {
        match self {
            Self::Klipper => "Klipper",
            Self::Moonraker => "Moonraker",
        }
    }
    fn origin(self) -> &'static str {
        match self {
            Self::Klipper => "https://github.com/Klipper3d/klipper.git",
            Self::Moonraker => "https://github.com/Arksine/moonraker.git",
        }
    }
    fn env_name(self) -> &'static str {
        match self {
            Self::Klipper => "klippy-env",
            Self::Moonraker => "moonraker-env",
        }
    }
    /// The entry point the unit starts and the requirements file pip reads.
    fn checkout_files(self) -> [&'static str; 2] {
        match self {
            Self::Klipper => ["klippy/klippy.py", "scripts/klippy-requirements.txt"],
            Self::Moonraker => [
                "moonraker/moonraker.py",
                "scripts/moonraker-requirements.txt",
            ],
        }
    }
    fn packages(self) -> &'static [&'static str] {
        match self {
            Self::Klipper => KLIPPER_PACKAGES,
            Self::Moonraker => MOONRAKER_PACKAGES,
        }
    }
    fn data_subdirs(self) -> &'static [&'static str] {
        match self {
            Self::Klipper => &["config", "logs", "comms", "gcodes"],
            Self::Moonraker => &["config", "logs", "comms", "gcodes", "systemd"],
        }
    }
    fn unit_template(self) -> &'static str {
        match self {
            Self::Klipper => KLIPPER_UNIT,
            Self::Moonraker => MOONRAKER_UNIT,
        }
    }
}

pub struct Options {
    component: Component,
    home: PathBuf,
    data_dir: PathBuf,
    service: String,
    user: String,
    systemd_dir: PathBuf,
    polkit_dir: Option<PathBuf>,
    port: Option<u16>,
    log_file: PathBuf,
    pub dry_run: bool,
    pub json: bool,
    yes: bool,
}

// Values end up in unit files, polkit rules and command lines. Restrict them
// to characters that need no quoting there (no whitespace, `%`, `$`, quotes).
fn safe_path(flag: &str, value: &str) -> std::result::Result<PathBuf, String> {
    let path = PathBuf::from(value);
    if !path.is_absolute()
        || path.parent().is_none()
        || path
            .components()
            .any(|c| matches!(c, PathPart::ParentDir | PathPart::CurDir))
        || !value
            .chars()
            .all(|c| c.is_ascii_alphanumeric() || matches!(c, '/' | '.' | '_' | '-' | '+' | '@'))
    {
        return Err(format!(
            "{flag} requires an absolute path of letters, digits and ._+@-"
        ));
    }
    Ok(path)
}

// The log path is never written into a unit or rule; spaces are allowed.
fn log_path(value: &str) -> std::result::Result<PathBuf, String> {
    let path = PathBuf::from(value);
    if !path.is_absolute()
        || path.parent().is_none()
        || path.components().any(|c| c == PathPart::ParentDir)
        || value.chars().any(char::is_control)
    {
        return Err("--log-file requires an absolute path".into());
    }
    Ok(path)
}

fn overlaps(a: &Path, b: &Path) -> bool {
    a.starts_with(b) || b.starts_with(a)
}

impl Options {
    pub fn parse(component: Component, args: &[String]) -> std::result::Result<Self, String> {
        let mut flags = BTreeMap::new();
        let mut args = args.iter();
        while let Some(flag) = args.next() {
            let moonraker = component == Component::Moonraker;
            let value = match flag.as_str() {
                "--json" | "--dry-run" | "--yes" => "",
                "--home" | "--data-dir" | "--service" | "--user" | "--systemd-dir"
                | "--log-file" => take(&mut args, flag)?,
                "--port" | "--polkit-dir" if moonraker => take(&mut args, flag)?,
                _ => return Err(format!("unknown option: {flag}")),
            };
            if flags.insert(flag.as_str(), value).is_some() {
                return Err(format!("duplicate option: {flag}"));
            }
        }
        let required = |flag: &str| -> std::result::Result<&str, String> {
            flags
                .get(flag)
                .copied()
                .ok_or_else(|| format!("{flag} is required"))
        };
        let path = |flag: &str| safe_path(flag, required(flag)?);
        let service = required("--service")?;
        if service.is_empty()
            || service.len() > 64
            || !service.starts_with(|c: char| c.is_ascii_alphanumeric())
            || !service
                .chars()
                .all(|c| c.is_ascii_alphanumeric() || c == '-' || c == '_')
        {
            return Err("--service requires a unit name of letters, digits, - and _".into());
        }
        let user = required("--user")?;
        if user.is_empty()
            || user.len() > 32
            || !user.starts_with(|c: char| c.is_ascii_lowercase() || c == '_')
            || !user
                .chars()
                .all(|c| c.is_ascii_lowercase() || c.is_ascii_digit() || c == '-' || c == '_')
        {
            return Err("--user requires a POSIX account name".into());
        }
        let (polkit_dir, port) = if component == Component::Moonraker {
            let port: u16 = required("--port")?
                .parse()
                .map_err(|_| "--port requires a number from 1024 to 65535")?;
            if port < 1024 {
                return Err(
                    "--port requires a number from 1024 to 65535 (Moonraker runs unprivileged)"
                        .into(),
                );
            }
            (Some(path("--polkit-dir")?), Some(port))
        } else {
            (None, None)
        };
        let options = Self {
            component,
            home: path("--home")?,
            data_dir: path("--data-dir")?,
            service: service.to_owned(),
            user: user.to_owned(),
            systemd_dir: path("--systemd-dir")?,
            polkit_dir,
            port,
            log_file: log_path(required("--log-file")?)?,
            dry_run: flags.contains_key("--dry-run"),
            json: flags.contains_key("--json"),
            yes: flags.contains_key("--yes"),
        };
        let owned = [options.repo(), options.env()];
        if owned.iter().any(|p| overlaps(&options.data_dir, p)) {
            return Err("--data-dir overlaps the checkout or virtualenv".into());
        }
        let system = std::iter::once(&options.systemd_dir).chain(options.polkit_dir.iter());
        for dir in system {
            if overlaps(dir, &options.home) || overlaps(dir, &options.data_dir) {
                return Err("system directories overlap --home or --data-dir".into());
            }
        }
        if owned
            .iter()
            .chain(std::iter::once(&options.systemd_dir))
            .chain(options.polkit_dir.iter())
            .any(|p| options.log_file.starts_with(p))
        {
            return Err("--log-file is inside a managed directory".into());
        }
        Ok(options)
    }

    fn repo(&self) -> PathBuf {
        self.home.join(self.component.name())
    }
    fn env(&self) -> PathBuf {
        self.home.join(self.component.env_name())
    }
    fn unit_path(&self) -> PathBuf {
        self.systemd_dir.join(format!("{}.service", self.service))
    }
    fn config_path(&self) -> PathBuf {
        self.data_dir.join("config").join(match self.component {
            Component::Klipper => "printer.cfg",
            Component::Moonraker => "moonraker.conf",
        })
    }
    fn polkit_files(&self) -> Vec<(PathBuf, PathBuf, &'static str)> {
        self.polkit_dir.as_ref().map_or_else(Vec::new, |dir| {
            vec![
                (
                    dir.join("rules.d"),
                    dir.join("rules.d/moonraker.rules"),
                    POLKIT_RULES,
                ),
                (
                    dir.join("localauthority/50-local.d"),
                    dir.join("localauthority/50-local.d/moonraker.pkla"),
                    POLKIT_PKLA,
                ),
            ]
        })
    }

    // Same substitutions as install_service_from_template; the trailing
    // newline handling matches its `$(sed …)` + printf '%s\n'.
    fn unit(&self) -> String {
        let text = self
            .component
            .unit_template()
            .replace("{{USER}}", &self.user)
            .replace("{{HOME}}", path_str(&self.home))
            .replace("{{SERVICE_NAME}}", &self.service)
            .replace("{{DATA_DIR}}", path_str(&self.data_dir));
        format!("{}\n", text.trim_end_matches('\n'))
    }
    fn moonraker_conf(&self) -> String {
        MOONRAKER_CONF
            .replace("{{PORT}}", &self.port.unwrap_or_default().to_string())
            .replace("{{DATA_DIR}}", path_str(&self.data_dir))
    }
}

// Paths passed validation as ASCII.
fn path_str(path: &Path) -> &str {
    path.to_str().unwrap_or_default()
}

fn take<'a>(
    args: &mut std::slice::Iter<'a, String>,
    flag: &str,
) -> std::result::Result<&'a str, String> {
    args.next()
        .map(String::as_str)
        .filter(|s| !s.is_empty() && !s.starts_with("--"))
        .ok_or_else(|| format!("{flag} requires a value"))
}

fn kind(path: &Path) -> Result<Option<FileType>> {
    match fs::symlink_metadata(path) {
        Ok(meta) => Ok(Some(meta.file_type())),
        Err(e) if e.kind() == ErrorKind::NotFound => Ok(None),
        Err(e) => Err(format!("cannot inspect {}: {e}", path.display()).into()),
    }
}

fn is_dir(path: &Path) -> bool {
    fs::metadata(path).is_ok_and(|m| m.is_dir())
}

pub fn overwrite_allowed(classes: &str) -> bool {
    classes
        .split(|c: char| c == ',' || c.is_ascii_whitespace())
        .any(|s| s == "overwrite")
}

#[derive(Clone, Copy, PartialEq, Eq, Debug)]
enum Action {
    Create,
    Keep,
    Replace,
}
impl Action {
    fn verb(self) -> &'static str {
        match self {
            Self::Create => "create",
            Self::Keep => "keep",
            Self::Replace => "replace",
        }
    }
}

struct SystemFile {
    path: PathBuf,
    content: Vec<u8>,
    action: Action,
    prior: Option<Vec<u8>>,
}

enum Conf {
    Keep,
    Create,
    Regenerate(String),
}

struct Plan {
    clone: bool,
    create_env: bool,
    conf: Conf,
    polkit_dirs: Vec<PathBuf>,
    polkit_created: Vec<PathBuf>,
    files: Vec<SystemFile>,
}

fn backup_path(path: &Path) -> PathBuf {
    let mut name = path.as_os_str().to_owned();
    name.push(".katana-bak");
    PathBuf::from(name)
}

enum Entry {
    Missing,
    File(Vec<u8>),
    Other,
}

fn privileged_test(sys: &dyn System, flag: &str, path: &Path) -> Result<bool> {
    Ok(sys
        .exec(&Cmd::sudo("test", 30 * SECOND).arg(flag).arg(path), false)?
        .success)
}

// Debian's polkitd keeps /etc/polkit-1/rules.d readable only by its own
// account. Where the invoking user may not look, the read-only inspection
// asks the privileged adapter (test, cat) instead of guessing.
fn entry(sys: &dyn System, path: &Path) -> Result<Entry> {
    let denied = match fs::symlink_metadata(path) {
        Ok(m) if m.is_file() => match fs::read(path) {
            Ok(bytes) => return Ok(Entry::File(bytes)),
            Err(e) if e.kind() == ErrorKind::PermissionDenied => true,
            Err(e) => return fail(format!("cannot read {}: {e}", path.display())),
        },
        Ok(_) => return Ok(Entry::Other),
        Err(e) if e.kind() == ErrorKind::NotFound => return Ok(Entry::Missing),
        Err(e) if e.kind() == ErrorKind::PermissionDenied => true,
        Err(e) => return fail(format!("cannot inspect {}: {e}", path.display())),
    };
    debug_assert!(denied);
    if privileged_test(sys, "-L", path)? {
        return Ok(Entry::Other);
    }
    if !privileged_test(sys, "-e", path)? {
        return Ok(Entry::Missing);
    }
    if !privileged_test(sys, "-f", path)? {
        return Ok(Entry::Other);
    }
    let out = sys.exec(&Cmd::sudo("cat", 30 * SECOND).arg("--").arg(path), true)?;
    if !out.success {
        return fail(format!("cannot read {} ({})", path.display(), out.status));
    }
    Ok(Entry::File(out.stdout.into_bytes()))
}

// A unit or rule that is a symlink is masked or linked elsewhere; changing
// its target is never part of an install.
fn system_file(sys: &dyn System, path: PathBuf, content: String) -> Result<SystemFile> {
    let content = content.into_bytes();
    let (action, prior) = match entry(sys, &path)? {
        Entry::Missing => (Action::Create, None),
        Entry::File(prior) => {
            let action = if prior == content {
                Action::Keep
            } else {
                Action::Replace
            };
            (action, Some(prior))
        }
        Entry::Other => {
            return fail(format!(
                "{} is a symlink or special file (masked or linked?); refusing to change it",
                path.display()
            ))
        }
    };
    if action == Action::Replace && matches!(entry(sys, &backup_path(&path))?, Entry::Other) {
        return fail(format!(
            "backup destination {} is not a regular file",
            backup_path(&path).display()
        ));
    }
    Ok(SystemFile {
        path,
        content,
        action,
        prior,
    })
}

fn checkout_complete(c: Component, dir: &Path) -> bool {
    c.checkout_files().iter().all(|f| dir.join(f).is_file())
}

// Read-only. Runs `id` to resolve --user; touches nothing else outside the
// process.
fn inspect(o: &Options, sys: &dyn System, overwrite: bool) -> Result<Plan> {
    let c = o.component;
    let euid = sys.euid();
    if euid == 0 {
        return fail("refusing to install as root; run as the account named by --user");
    }
    let id = sys.exec(
        &Cmd::new("id", 10 * SECOND).args(["-u", "--", o.user.as_str()]),
        true,
    )?;
    if !id.success || id.stdout.trim().parse::<u32>().ok() != Some(euid) {
        return fail(format!("--user {} is not the invoking account", o.user));
    }
    match fs::metadata(&o.home) {
        Ok(m) if m.is_dir() && m.uid() == euid => {}
        _ => return fail("--home must be a directory owned by the invoking account"),
    }
    let home = fs::canonicalize(&o.home)?;
    let repo = o.repo();
    let clone = match kind(&repo)? {
        None => true,
        Some(_) if is_dir(&repo) && checkout_complete(c, &repo) => false,
        Some(_) => {
            return fail(format!(
                "{} exists but is not a {} checkout ({} missing); refusing to touch it",
                repo.display(),
                c.label(),
                c.checkout_files().join(" or ")
            ))
        }
    };
    let env = o.env();
    let create_env = match kind(&env)? {
        None => true,
        Some(_) if crate::env_check::is_executable(&env.join("bin/python")) => false,
        Some(_) => {
            return fail(format!(
                "{} exists but has no bin/python; refusing to touch it",
                env.display()
            ))
        }
    };
    // Resolve the data directory through existing ancestors so that a
    // symlink cannot place it inside the checkout or virtualenv.
    let resolved = o
        .data_dir
        .ancestors()
        .find(|p| p.exists())
        .map(|p| -> Result<PathBuf> { Ok(fs::canonicalize(p)?.join(o.data_dir.strip_prefix(p)?)) })
        .ok_or("--data-dir has no existing ancestor")??;
    for owned in [c.name(), c.env_name()] {
        let owned = home.join(owned);
        if overlaps(&resolved, &owned) {
            return fail("--data-dir resolves into the checkout or virtualenv");
        }
    }
    let data = std::iter::once(o.data_dir.clone())
        .chain(c.data_subdirs().iter().map(|d| o.data_dir.join(d)));
    for dir in data {
        if kind(&dir)?.is_some() && !is_dir(&dir) {
            return fail(format!("{} exists and is not a directory", dir.display()));
        }
    }
    let config = o.config_path();
    let conf = match (c, kind(&config)?) {
        (_, None) => Conf::Create,
        (Component::Klipper, Some(_)) => Conf::Keep,
        (Component::Moonraker, Some(_)) => {
            if !fs::metadata(&config).is_ok_and(|m| m.is_file()) {
                return fail(format!("{} is not a regular file", config.display()));
            }
            fs::read(&config).map_err(|e| {
                format!(
                    "cannot read {}: {e}; leaving it unchanged",
                    config.display()
                )
            })?;
            let report = crate::config_check::run(&crate::config_check::Options {
                moonraker: Some(config.clone()),
                ..Default::default()
            });
            if report.ready() {
                Conf::Keep
            } else {
                Conf::Regenerate(report.fatal_checks().join(", "))
            }
        }
    };
    check_log_file(&o.log_file)?;
    if !is_dir(&o.systemd_dir) {
        return fail(format!(
            "systemd unit directory {} does not exist",
            o.systemd_dir.display()
        ));
    }
    let mut files = vec![system_file(sys, o.unit_path(), o.unit())?];
    let mut polkit_dirs = Vec::new();
    let mut polkit_created: Vec<PathBuf> = Vec::new();
    if let Some(dir) = &o.polkit_dir {
        if (kind(dir)?.is_some() && !is_dir(dir)) || !dir.parent().is_some_and(is_dir) {
            return fail(format!(
                "{} is not a usable polkit directory",
                dir.display()
            ));
        }
        for (parent, path, template) in o.polkit_files() {
            for d in parent.ancestors().take_while(|d| d.starts_with(dir)) {
                match kind(d)? {
                    Some(_) if !is_dir(d) => {
                        return fail(format!("{} exists and is not a directory", d.display()))
                    }
                    None if !polkit_created.iter().any(|c| c == d) => {
                        polkit_created.push(d.to_owned())
                    }
                    _ => {}
                }
            }
            if !is_dir(&parent) {
                polkit_dirs.push(parent);
            }
            files.push(system_file(
                sys,
                path,
                template.replace("{{USER}}", &o.user),
            )?);
        }
    }
    let replaced: Vec<String> = files
        .iter()
        .filter(|f| f.action == Action::Replace)
        .map(|f| f.path.display().to_string())
        .collect();
    if !replaced.is_empty() && !overwrite {
        return fail(format!(
            "replacing {} requires KATANA_ALLOW_DESTRUCTIVE=overwrite",
            replaced.join(", ")
        ));
    }
    Ok(Plan {
        clone,
        create_env,
        conf,
        polkit_dirs,
        polkit_created,
        files,
    })
}

// The log receives apt, git and pip output. It is opened without following
// symlinks; a character device such as /dev/null is accepted.
fn check_log_file(path: &Path) -> Result<()> {
    match fs::symlink_metadata(path) {
        Ok(m) if (m.is_file() && m.nlink() == 1) || m.file_type().is_char_device() => Ok(()),
        Ok(_) => fail(format!(
            "log file {} must be a regular file with one link",
            path.display()
        )),
        Err(e) if e.kind() == ErrorKind::NotFound && path.parent().is_some_and(is_dir) => Ok(()),
        Err(_) => fail(format!("log file {} cannot be created", path.display())),
    }
}

pub fn open_log(path: &Path) -> Result<File> {
    check_log_file(path)?;
    Ok(OpenOptions::new()
        .append(true)
        .create(true)
        .mode(0o600)
        .custom_flags(rustix::fs::OFlags::NOFOLLOW.bits() as i32)
        .open(path)
        .map_err(|e| format!("cannot open log file {}: {e}", path.display()))?)
}

fn describe(o: &Options, plan: &Plan) -> String {
    let c = o.component;
    let mut parts = vec![
        format!(
            "{} {}",
            if plan.clone { "clone" } else { "reuse" },
            o.repo().display()
        ),
        match (plan.create_env, c) {
            (true, _) => format!("create {} and install requirements", o.env().display()),
            (false, Component::Klipper) => format!("reuse {}", o.env().display()),
            (false, Component::Moonraker) => {
                format!("reuse {} and install requirements", o.env().display())
            }
        },
        format!("data directory {}", o.data_dir.display()),
    ];
    let config = o.config_path();
    parts.push(match &plan.conf {
        Conf::Keep => format!("keep {}", config.display()),
        Conf::Create => format!("create {}", config.display()),
        Conf::Regenerate(findings) => format!(
            "regenerate {} (invalid: {findings}; kept as .broken.<time>)",
            config.display()
        ),
    });
    for f in &plan.files {
        parts.push(format!("{} {}", f.action.verb(), f.path.display()));
    }
    parts.push(format!(
        "enable{} {}",
        match c {
            Component::Klipper => " and start",
            Component::Moonraker => ", start and health-check",
        },
        o.service
    ));
    format!("Plan: {}", parts.join("; "))
}

struct Transaction<'a> {
    o: &'a Options,
    sys: &'a dyn System,
    written: Vec<(PathBuf, Option<Vec<u8>>)>,
    prior_enabled: String,
    prior_active: bool,
    enabled_by_us: bool,
    restarted: bool,
    /// Directories created by `mkdir -p`, removed again (if empty) on rollback.
    created_dirs: Vec<PathBuf>,
    /// (preserved original, regenerated config) to swap back on rollback.
    conf_restore: Option<(PathBuf, PathBuf)>,
}

const SYSTEMCTL: Duration = Duration::from_secs(120);
const FILE_OP: Duration = Duration::from_secs(60);

impl Transaction<'_> {
    fn systemctl(&self, verb: &str) -> Result<()> {
        run(
            self.sys,
            Cmd::sudo("systemctl", SYSTEMCTL).args([verb, self.o.service.as_str()]),
        )
    }

    fn write(&mut self, path: &Path, content: &[u8], prior: Option<Vec<u8>>) -> Result<()> {
        if prior.is_some() {
            run(
                self.sys,
                Cmd::sudo("cp", FILE_OP)
                    .args(["-p", "--"])
                    .arg(path)
                    .arg(backup_path(path)),
            )?;
        }
        self.written.push((path.to_owned(), prior));
        put(self.sys, path, content)
    }

    // Undo in reverse: leave the service as it was, then restore files.
    fn rollback(self, cause: Box<dyn std::error::Error>) -> Box<dyn std::error::Error> {
        let unit = self.o.unit_path();
        let unit_new = self
            .written
            .iter()
            .any(|(p, prior)| *p == unit && prior.is_none());
        let unit_changed = self.written.iter().any(|(p, _)| *p == unit);
        let mut errors = Vec::new();
        let mut note = |r: Result<()>| {
            if let Err(e) = r {
                errors.push(e.to_string());
            }
        };
        if (self.restarted || unit_new) && !self.prior_active {
            note(self.systemctl("stop"));
        }
        if self.enabled_by_us {
            note(self.systemctl("disable"));
        }
        for (path, prior) in self.written.iter().rev() {
            note(match prior {
                Some(bytes) => put(self.sys, path, bytes),
                None => run(
                    self.sys,
                    Cmd::sudo("rm", FILE_OP).args(["-f", "--"]).arg(path),
                ),
            });
        }
        let mut created = self.created_dirs.clone();
        created.sort_by_key(|d| std::cmp::Reverse(d.as_os_str().len()));
        for dir in created {
            note(run(
                self.sys,
                Cmd::sudo("rmdir", FILE_OP).arg("--").arg(dir),
            ));
        }
        if let Some((broken, config)) = &self.conf_restore {
            note(
                fs::remove_file(config)
                    .and_then(|()| fs::rename(broken, config))
                    .map_err(|e| format!("cannot restore {}: {e}", config.display()).into()),
            );
        }
        if !self.written.is_empty() {
            note(run(
                self.sys,
                Cmd::sudo("systemctl", SYSTEMCTL).arg("daemon-reload"),
            ));
        }
        if self.prior_active && (unit_changed || self.restarted) {
            note(self.systemctl("restart"));
        }
        if errors.is_empty() {
            format!("{cause}; previous service state, units, rules and config restored").into()
        } else {
            let backups: Vec<String> = self
                .written
                .iter()
                .filter(|(_, prior)| prior.is_some())
                .map(|(p, _)| backup_path(p).display().to_string())
                .collect();
            format!(
                "{cause}; rollback incomplete: {}{}",
                errors.join(", "),
                if backups.is_empty() {
                    String::new()
                } else {
                    format!("; previous files at {}", backups.join(", "))
                }
            )
            .into()
        }
    }
}

fn put(sys: &dyn System, path: &Path, content: &[u8]) -> Result<()> {
    run(
        sys,
        Cmd::sudo("tee", FILE_OP).arg("--").arg(path).input(content),
    )?;
    run(
        sys,
        Cmd::sudo("chmod", FILE_OP).args(["--", "0644"]).arg(path),
    )
}

fn query(sys: &dyn System, verb: &str, service: &str) -> Result<String> {
    let out = sys.exec(
        &Cmd::new("systemctl", 30 * SECOND).args([verb, service]),
        true,
    )?;
    Ok(out.stdout.trim().to_owned())
}

fn create_new(path: &Path, content: &str) -> Result<bool> {
    match OpenOptions::new()
        .write(true)
        .create_new(true)
        .mode(0o644)
        .open(path)
    {
        Ok(mut file) => {
            file.write_all(content.as_bytes())?;
            Ok(true)
        }
        Err(e) if e.kind() == ErrorKind::AlreadyExists => Ok(false),
        Err(e) => Err(format!("cannot create {}: {e}", path.display()).into()),
    }
}

fn pip(env: &Path) -> Cmd {
    Cmd::new(env.join("bin/python"), Duration::from_secs(3600)).args([
        "-m",
        "pip",
        "install",
        "--disable-pip-version-check",
        "--no-input",
        "--timeout",
        "60",
    ])
}

fn install(o: &Options, sys: &dyn System, overwrite: bool, now: u64) -> Result<String> {
    let c = o.component;
    if !o.yes && !o.dry_run {
        return fail("installation requires --yes");
    }
    let plan = inspect(o, sys, overwrite)?;
    if o.dry_run {
        return Ok(describe(o, &plan));
    }
    // One install per home at a time; the web UI installer takes the same lock.
    let home = File::open(&o.home)?;
    rustix::fs::flock(&home, rustix::fs::FlockOperation::NonBlockingLockExclusive).map_err(
        |e| {
            format!(
                "cannot lock {}: {e} (another installation running?)",
                o.home.display()
            )
        },
    )?;
    let plan = inspect(o, sys, overwrite)?;
    let mut warnings = Vec::new();

    sys.progress(&format!("installing {} system packages", c.label()));
    let apt = |action: &str, timeout: u64| {
        Cmd::sudo("apt-get", Duration::from_secs(timeout)).args(["-o", APT_LOCK, action])
    };
    if let Err(e) = run(sys, apt("update", 600).arg("-qq")) {
        warnings.push(format!("package list update failed: {e}"));
    }
    if let Err(e) = run(sys, apt("install", 1800).arg("-y").args(c.packages())) {
        match c {
            // --yes authorises the installation, not continuing without a
            // toolchain that firmware builds need.
            Component::Klipper => {
                return fail(format!("required build dependencies are missing: {e}"))
            }
            // Package names differ between Debian releases; the pip step is
            // the real gate for missing headers.
            // A timed-out apt may still be running and holding the dpkg lock.
            Component::Moonraker if e.to_string().contains("timed out") => {
                return fail(format!("Moonraker system packages: {e}"))
            }
            Component::Moonraker => warnings.push(format!(
                "some Moonraker system packages were unavailable: {e}"
            )),
        }
    }

    let repo = o.repo();
    if plan.clone {
        sys.progress(&format!("cloning {}", c.label()));
        // A partial clone never appears at the final path.
        let stage = tempfile::Builder::new()
            .prefix(".katana-clone-")
            .permissions(fs::Permissions::from_mode(0o700))
            .tempdir_in(&o.home)
            .map_err(|e| format!("cannot create clone staging directory: {e}"))?;
        let dest = stage.path().join(c.name());
        run(
            sys,
            Cmd::new("git", Duration::from_secs(900))
                .env("GIT_TERMINAL_PROMPT", "0")
                .args([
                    "-c",
                    "http.lowSpeedLimit=1000",
                    "-c",
                    "http.lowSpeedTime=60",
                    "clone",
                    "--",
                    c.origin(),
                ])
                .arg(&dest),
        )
        .map_err(|e| format!("cloning {} failed: {e}", c.origin()))?;
        if !checkout_complete(c, &dest) {
            return fail(format!(
                "cloned {} lacks {}",
                c.origin(),
                c.checkout_files().join(" or ")
            ));
        }
        renameat_with(CWD, &dest, CWD, &repo, RenameFlags::NOREPLACE)
            .map_err(|e| format!("cannot move the clone to {}: {e}", repo.display()))?;
        if let Err(e) = stage.close() {
            warnings.push(format!("cannot remove clone staging directory: {e}"));
        }
    }

    let env = o.env();
    let requirements = repo.join(c.checkout_files()[1]);
    let python_env = (|| -> Result<()> {
        if plan.create_env {
            sys.progress("creating virtualenv");
            run(
                sys,
                Cmd::new("virtualenv", Duration::from_secs(300))
                    .args(["-p", "python3", "--"])
                    .arg(&env),
            )?;
        }
        // Bash parity: Klipper requirements are installed into a new
        // virtualenv only; Moonraker's are installed on every run.
        if c == Component::Klipper && !plan.create_env {
            return Ok(());
        }
        sys.progress(&format!("installing {} Python requirements", c.label()));
        if c == Component::Moonraker {
            run(
                sys,
                pip(&env).args(["--upgrade", "pip", "setuptools", "wheel"]),
            )
            .map_err(|e| {
                format!(
                    "cannot bootstrap pip/setuptools/wheel in {}: {e}",
                    env.display()
                )
            })?;
        }
        run(sys, pip(&env).arg("-r").arg(&requirements))
            .map_err(|e| format!("{} requirements installation failed: {e}", c.label()))?;
        Ok(())
    })();
    if let Err(cause) = python_env {
        // A virtualenv created by this run is removed rather than left half
        // provisioned; an existing one is left as it was found.
        if plan.create_env && fs::symlink_metadata(&env).is_ok() {
            if let Err(e) = fs::remove_dir_all(&env) {
                return fail(format!(
                    "{cause}; cannot remove the new virtualenv {}: {e}",
                    env.display()
                ));
            }
        }
        return Err(cause);
    }

    for dir in std::iter::once(o.data_dir.clone())
        .chain(c.data_subdirs().iter().map(|d| o.data_dir.join(d)))
    {
        fs::create_dir_all(&dir).map_err(|e| format!("cannot create {}: {e}", dir.display()))?;
    }
    let config = o.config_path();
    let mut conf_restore = None;
    let conf_note = match (&plan.conf, c) {
        (Conf::Keep, _) => format!("kept {}", config.display()),
        (Conf::Create, Component::Klipper) => {
            if create_new(&config, PRINTER_CFG)? {
                format!("created {}", config.display())
            } else {
                format!("kept {}", config.display())
            }
        }
        (Conf::Create, Component::Moonraker) => {
            if !create_new(&config, &o.moonraker_conf())? {
                return fail(format!("{} appeared during installation", config.display()));
            }
            format!("created {}", config.display())
        }
        (Conf::Regenerate(findings), _) => {
            let mut broken = config.as_os_str().to_owned();
            broken.push(format!(".broken.{now}"));
            renameat_with(
                CWD,
                &config,
                CWD,
                Path::new(&broken),
                RenameFlags::NOREPLACE,
            )
            .map_err(|e| format!("cannot preserve the broken Moonraker config: {e}"))?;
            if !create_new(&config, &o.moonraker_conf())? {
                return fail(format!("{} appeared during installation", config.display()));
            }
            conf_restore = Some((PathBuf::from(&broken), config.clone()));
            warnings.push(format!(
                "existing moonraker.conf was invalid ({findings}); kept as {}",
                Path::new(&broken).display()
            ));
            format!("regenerated {}", config.display())
        }
    };

    let mut tx = Transaction {
        o,
        sys,
        written: Vec::new(),
        prior_enabled: query(sys, "is-enabled", &o.service)?,
        // An auto-restarting or reloading unit counts as running.
        prior_active: matches!(
            query(sys, "is-active", &o.service)?.as_str(),
            "active" | "activating" | "reloading"
        ),
        enabled_by_us: false,
        restarted: false,
        created_dirs: Vec::new(),
        conf_restore,
    };
    let activation = (|| -> Result<()> {
        if !plan.polkit_dirs.is_empty() {
            run(
                sys,
                Cmd::sudo("mkdir", FILE_OP)
                    .args(["-p", "--"])
                    .args(plan.polkit_dirs.iter().map(|d| d.as_os_str().to_owned())),
            )?;
            tx.created_dirs = plan.polkit_created.clone();
        }
        sys.progress("installing systemd unit");
        for f in plan.files.iter().filter(|f| f.action != Action::Keep) {
            tx.write(&f.path, &f.content, f.prior.clone())?;
        }
        run(sys, Cmd::sudo("systemctl", SYSTEMCTL).arg("daemon-reload"))?;
        // Set before the call: a failing enable may still have created links.
        tx.enabled_by_us = matches!(
            tx.prior_enabled.as_str(),
            "disabled" | "not-found" | "bad" | ""
        );
        tx.systemctl("enable")
            .map_err(|e| format!("could not enable {}: {e}", o.service))?;
        tx.restarted = true;
        if let Err(e) = tx.systemctl("restart") {
            match c {
                // On a fresh host there is no MCU yet; Klipper is expected to
                // fail its first start. The unit is installed and enabled.
                Component::Klipper => warnings.push(format!(
                    "{} did not start yet (expected until printer.cfg and MCU are in place): {e}",
                    o.service
                )),
                // Reported by the health check below.
                Component::Moonraker => warnings.push(format!("restart reported: {e}")),
            }
        }
        if c == Component::Moonraker {
            sys.progress("waiting for Moonraker");
            let mut streak = 0;
            for _ in 0..HEALTH_WAIT_SECONDS {
                sys.pause(SECOND);
                let active = sys.exec(
                    &Cmd::new("systemctl", 10 * SECOND).args([
                        "is-active",
                        "--quiet",
                        o.service.as_str(),
                    ]),
                    false,
                )?;
                streak = if active.success { streak + 1 } else { 0 };
                if streak >= HEALTH_STABLE_POLLS {
                    return Ok(());
                }
            }
            let journal = sys
                .exec(
                    &Cmd::sudo("journalctl", 30 * SECOND).args([
                        "-u",
                        o.service.as_str(),
                        "-n",
                        "15",
                        "--no-pager",
                    ]),
                    true,
                )
                .map(|out| out.stdout)
                .unwrap_or_else(|e| e.to_string());
            return fail(format!(
                "Moonraker did not stay active for {HEALTH_STABLE_POLLS} s within {HEALTH_WAIT_SECONDS} s. Last log lines:\n{}",
                journal.trim_end()
            ));
        }
        Ok(())
    })();
    if let Err(cause) = activation {
        return Err(tx.rollback(cause));
    }

    let replaced: Vec<String> = plan
        .files
        .iter()
        .filter(|f| f.action == Action::Replace)
        .map(|f| backup_path(&f.path).display().to_string())
        .collect();
    let mut detail = match c {
        Component::Klipper => format!("Klipper instance '{}' ready", o.service),
        Component::Moonraker if matches!(plan.conf, Conf::Keep) => format!(
            "Moonraker '{}' is running (port from the existing moonraker.conf)",
            o.service
        ),
        Component::Moonraker => format!(
            "Moonraker '{}' is running on port {}",
            o.service,
            o.port.unwrap_or_default()
        ),
    };
    detail.push_str(&format!(
        ": {} {}, {}",
        if plan.clone { "cloned" } else { "reused" },
        repo.display(),
        conf_note
    ));
    for f in &plan.files {
        detail.push_str(&format!(
            ", {} {}",
            match f.action {
                Action::Create => "created",
                Action::Keep => "unchanged",
                Action::Replace => "replaced",
            },
            f.path.display()
        ));
    }
    if !replaced.is_empty() {
        detail.push_str(&format!("; previous files at {}", replaced.join(", ")));
    }
    if !warnings.is_empty() {
        detail.push_str(&format!("; warnings: {}", warnings.join("; ")));
    }
    Ok(detail)
}

pub fn run_command(o: &Options) -> Report {
    let host = system::Host {
        noninteractive: std::env::var("KATANA_NONINTERACTIVE").as_deref() == Ok("1")
            || !std::io::stdin().is_terminal(),
        log: std::cell::RefCell::new(None),
    };
    let overwrite =
        overwrite_allowed(&std::env::var("KATANA_ALLOW_DESTRUCTIVE").unwrap_or_default());
    let now = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map_or(0, |d| d.as_secs());
    let outcome = if o.yes && !o.dry_run {
        open_log(&o.log_file).and_then(|log| {
            *host.log.borrow_mut() = Some(log);
            install(o, &host, overwrite, now)
        })
    } else {
        install(o, &host, overwrite, now)
    };
    report(o, outcome)
}

fn report(o: &Options, outcome: Result<String>) -> Report {
    let name = match (o.component, o.dry_run) {
        (Component::Klipper, false) => "install_klipper",
        (Component::Klipper, true) => "plan_klipper",
        (Component::Moonraker, false) => "install_moonraker",
        (Component::Moonraker, true) => "plan_moonraker",
    };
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
mod tests;
