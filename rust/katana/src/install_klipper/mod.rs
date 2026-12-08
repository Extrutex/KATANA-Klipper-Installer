//! Klipper and Moonraker host installation. Behavioural reference:
//! `modules/engine/install_klipper.sh` and `core/service_manager.sh`.
//! Every external program runs through `system::System`; user files are
//! written directly, system files only through the privileged adapter.
mod trust;
use crate::system;

use crate::install_path::{kind, resolved_destination};
use crate::report::{Check, Report, TrustedClients, KEPT_TRUST};
use rustix::fs::{renameat_with, RenameFlags, CWD};
use sha2::{Digest, Sha256};
use std::collections::BTreeMap;
use std::fs::{self, File, OpenOptions};
use std::io::{ErrorKind, IsTerminal, Read, Write};
use std::net::{IpAddr, Ipv4Addr, Ipv6Addr};
use std::os::fd::{AsFd, BorrowedFd};
use std::os::unix::fs::{FileTypeExt, MetadataExt, OpenOptionsExt, PermissionsExt};
use std::path::{Component as PathPart, Path, PathBuf};
use std::time::Duration;
use system::{record_changes, run, Cmd, System};

pub(crate) type Result<T> = std::result::Result<T, Box<dyn std::error::Error>>;
pub(crate) fn fail<T>(message: impl Into<String>) -> Result<T> {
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

#[derive(Clone, Copy)]
pub struct MoonrakerEndpoint {
    // A configured localhost name has no verified numeric address family.
    pub bind: Option<IpAddr>,
    pub port: u16,
}

impl MoonrakerEndpoint {
    pub fn proxy_host(self) -> &'static str {
        match self.bind {
            Some(IpAddr::V4(_)) => "127.0.0.1",
            Some(IpAddr::V6(_)) => "[::1]",
            None => "localhost",
        }
    }
}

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

#[derive(Clone)]
pub struct Options {
    pub unattended: bool,
    pub held_home: Option<std::rc::Rc<File>>,
    component: Component,
    home: PathBuf,
    data_dir: PathBuf,
    service: String,
    user: String,
    systemd_dir: PathBuf,
    polkit_dir: Option<PathBuf>,
    port: Option<u16>,
    trusted_clients: Option<Vec<String>>,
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

type RegistrationRename<'a> =
    dyn Fn(BorrowedFd, &Path, BorrowedFd, &Path, RenameFlags) -> Result<()> + 'a;

impl Options {
    pub fn parse(component: Component, args: &[String]) -> std::result::Result<Self, String> {
        let mut flags = BTreeMap::new();
        let mut args = args.iter();
        while let Some(flag) = args.next() {
            let moonraker = component == Component::Moonraker;
            let value = match flag.as_str() {
                "--json" | "--dry-run" | "--yes" => "",
                "--require-private-on-link" if moonraker => "",
                "--home" | "--data-dir" | "--service" | "--user" | "--systemd-dir"
                | "--log-file" => take(&mut args, flag)?,
                "--port" | "--polkit-dir" | "--trusted-clients" if moonraker => {
                    take(&mut args, flag)?
                }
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
            unattended: false,
            held_home: None,
            component,
            home: path("--home")?,
            data_dir: path("--data-dir")?,
            service: service.to_owned(),
            user: user.to_owned(),
            systemd_dir: path("--systemd-dir")?,
            trusted_clients: flags
                .get("--trusted-clients")
                .map(|v| trust::explicit(v))
                .transpose()?,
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

    pub fn lock_home(&self) -> Result<std::rc::Rc<File>> {
        let home = crate::install_path::home_directory(&self.home, None)?;
        rustix::fs::flock(&home, rustix::fs::FlockOperation::NonBlockingLockExclusive)
            .map_err(|e| format!("cannot lock {}: {e}", self.home.display()))?;
        Ok(std::rc::Rc::new(home))
    }

    pub fn ui_endpoint(&self, planning: bool) -> Result<MoonrakerEndpoint> {
        let path = self.config_path();
        let requested = MoonrakerEndpoint {
            bind: Some(Ipv4Addr::UNSPECIFIED.into()),
            port: self.port.ok_or("missing Moonraker port")?,
        };
        if planning && kind(&path)?.is_none() {
            return Ok(requested);
        }
        let bytes = read_config_snapshot(&path)?;
        let parsed = crate::config_check::parse(&String::from_utf8_lossy(&bytes));
        if let Ok(config) = &parsed {
            if let Some(section) = config.include_section() {
                return fail(format!(
                    "cannot determine the Moonraker port: {} contains [{section}]",
                    path.display()
                ));
            }
        }
        match parsed.and_then(|config| Ok((config.server_port()?, config))) {
            Ok((port, config)) => {
                let host = config.option("server", "host").unwrap_or("0.0.0.0");
                let bind = match host.parse::<IpAddr>() {
                    Ok(ip) if ip.is_unspecified() || ip == Ipv4Addr::LOCALHOST || ip == Ipv6Addr::LOCALHOST => Some(ip),
                    _ if host.eq_ignore_ascii_case("localhost") => None,
                    _ => return fail(format!(
                        "cannot verify the localhost UI upstream: {} sets [server] host to {host:?}",
                        path.display()
                    )),
                };
                Ok(MoonrakerEndpoint { bind, port })
            }
            // The core plan checks consent before regenerating an invalid config.
            Err(_) if planning => Ok(requested),
            Err(error) => Err(error.into()),
        }
    }

    pub fn register_web_ui(&self, ui: &str) -> Result<String> {
        self.register_web_ui_with(ui, &|src, from, dst, to, flags| {
            Ok(renameat_with(src, from, dst, to, flags)?)
        })
    }

    fn register_web_ui_with(&self, ui: &str, rename: &RegistrationRename) -> Result<String> {
        let (name, repo) = match ui {
            "mainsail" => ("Mainsail", "mainsail-crew/mainsail"),
            "fluidd" => ("Fluidd", "fluidd-core/fluidd"),
            _ => return fail("unknown update manager entry"),
        };
        let path = self.config_path();
        let file = fs::OpenOptions::new()
            .read(true)
            .write(true)
            .custom_flags(libc::O_NOFOLLOW | libc::O_NONBLOCK)
            .open(&path)?;
        let meta = file.metadata()?;
        if !meta.is_file() || meta.nlink() != 1 || meta.uid() != rustix::process::geteuid().as_raw()
        {
            return fail("expected a regular, privately owned Moonraker config");
        }
        rustix::fs::flock(&file, rustix::fs::FlockOperation::NonBlockingLockExclusive)?;
        let mut text = String::new();
        (&file).take((8 << 20) + 1).read_to_string(&mut text)?;
        if text.len() > (8 << 20) {
            return fail("Moonraker config exceeds 8 MiB");
        }
        let section_name = format!("update_manager {name}");
        let section = format!("[{section_name}]");
        if crate::config_check::parse(&text)?.has_section(&section_name) {
            return Ok(format!("kept {section}"));
        }
        let entry = format!(
            "\n{section}\ntype: web\nchannel: stable\nrepo: {repo}\npath: {}\n",
            self.home.join(ui).display()
        );
        let parent = path.parent().ok_or("missing config directory")?;
        let dir = tempfile::Builder::new()
            .prefix(".katana-web-registration-")
            .permissions(fs::Permissions::from_mode(0o700))
            .tempdir_in(parent)?;
        // Exchange the staged file directly into place. Its private name then
        // holds the exact previous entry, even if the process stops immediately.
        let backup = dir.path().join("moonraker.conf");
        let mut staged = File::create_new(&backup)?;
        staged.write_all(text.as_bytes())?;
        staged.write_all(entry.as_bytes())?;
        if staged.metadata()?.gid() != meta.gid() {
            rustix::fs::fchown(
                &staged,
                None,
                Some(rustix::process::Gid::from_raw(meta.gid())),
            )?;
        }
        staged.set_permissions(meta.permissions())?;
        preserve_registration_metadata(&file, &staged)?;
        staged.sync_all()?;
        let candidate = fs::read(&backup)?;
        let report = crate::config_check::moonraker_snapshot(&candidate);
        if !report.ready() {
            return fail(format!(
                "invalid staged Moonraker config: {}",
                report.fatal_checks().join(", ")
            ));
        }
        let matches_original = |p: &Path| -> Result<bool> {
            let actual = p.symlink_metadata()?;
            #[cfg(target_os = "linux")]
            require_plain_metadata(&file)?;
            Ok((actual.dev(), actual.ino()) == (meta.dev(), meta.ino())
                && actual.nlink() == 1
                && actual.mode() == meta.mode()
                && actual.uid() == meta.uid()
                && actual.gid() == meta.gid()
                && config_matches(p, text.as_bytes())?)
        };
        let current = file.metadata()?;
        if (current.ctime(), current.ctime_nsec()) != (meta.ctime(), meta.ctime_nsec())
            || !matches_original(&path)?
        {
            return fail("Moonraker config changed during registration");
        }
        rename(CWD, &backup, CWD, &path, RenameFlags::EXCHANGE)?;
        let staging = dir.keep();
        if !matches!(matches_original(&backup), Ok(true)) {
            // An editor saved between inspection and exchange. Return its entry
            // only while our publication is still live. Keep both names on error.
            if matches_published(&path, &staged, &candidate).unwrap_or(false) {
                rename(CWD, &backup, CWD, &path, RenameFlags::EXCHANGE).map_err(|e| {
                    format!("config changed; recovery at {}: {e}", backup.display())
                })?;
            }
            return fail(format!(
                "Moonraker config changed during registration; inspect {} and {}",
                path.display(),
                backup.display()
            ));
        }
        if !matches_published(&path, &staged, &candidate).unwrap_or(false) {
            return fail(format!(
                "published Moonraker config changed; original at {}",
                backup.display()
            ));
        }
        let recovery = match archive_registration(&self.data_dir, &staging, rename) {
            Ok(path) => path,
            Err(error) => return Ok(format!(
                "registered {name} with Moonraker; warning: could not archive recovery copy ({error}); original at {}",
                backup.display()
            )),
        };
        Ok(format!(
            "registered {name} with Moonraker; original at {}",
            recovery.display()
        ))
    }

    pub fn config_target(&self) -> Result<PathBuf> {
        config_destination(self.config_path())
    }

    pub fn checkout_paths(&self) -> [PathBuf; 2] {
        [self.repo(), self.env()]
    }

    pub fn destinations(&self) -> impl Iterator<Item = PathBuf> + '_ {
        [
            self.repo(),
            self.env(),
            self.log_file.clone(),
            self.data_dir.clone(),
            self.systemd_dir.clone(),
        ]
        .into_iter()
        .chain(self.polkit_dir.clone())
        .chain(
            self.component
                .data_subdirs()
                .iter()
                .map(|name| self.data_dir.join(name)),
        )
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
    fn moonraker_conf(&self, trust: &TrustedClients) -> String {
        MOONRAKER_CONF
            .replace("{{TRUSTED_CLIENTS}}", &trust.clients.join("\n    "))
            .replace("{{PORT}}", &self.port.unwrap_or_default().to_string())
            .replace("{{DATA_DIR}}", path_str(&self.data_dir))
    }
}

// Use directory-relative operations throughout. A symlink or cross-device
// rename leaves the exchanged original in its private staging directory.
fn archive_registration(
    data: &Path,
    staging: &Path,
    rename: &RegistrationRename,
) -> Result<PathBuf> {
    use rustix::fs::{mkdirat, openat, Mode, OFlags};
    let flags = OFlags::RDONLY | OFlags::DIRECTORY | OFlags::NOFOLLOW | OFlags::CLOEXEC;
    let open_dir = |parent: &File, name: &Path| -> Result<File> {
        Ok(openat(parent, name, flags, Mode::empty())?.into())
    };
    let mut parent = File::open("/")?;
    for component in data.strip_prefix("/")?.iter() {
        parent = open_dir(&parent, component.as_ref())?;
    }
    let uid = rustix::process::geteuid().as_raw();
    let check_dir = |dir: &File, forbidden_mode: u32| -> Result<()> {
        let meta = dir.metadata()?;
        if meta.uid() != uid || meta.mode() & forbidden_mode != 0 {
            return fail("unsafe recovery directory ownership or permissions");
        }
        Ok(())
    };
    // Debian's default umask 0002 makes the data and config directories
    // group-writable. Accept that only for these two directories, only for the
    // account's primary group and only without an access ACL, whose mask would
    // otherwise hide in the group bits. The backup tree keeps the strict masks.
    // This adds no exposure: the fallback location, the staging directory in
    // config/, sits under the same group-writable parents as the live config.
    let primary = primary_gid(uid);
    let check_data_dir = |dir: &File| -> Result<()> {
        let meta = dir.metadata()?;
        let own_group = primary == Some(meta.gid()) && !has_access_acl(dir)?;
        check_dir(dir, if own_group { 0o002 } else { 0o022 })
    };
    check_data_dir(&parent)?;
    let config = open_dir(&parent, "config".as_ref())?;
    check_data_dir(&config)?;
    let source = config.metadata()?;
    let from = staging
        .file_name()
        .ok_or("missing recovery directory name")?;
    let suffix = from
        .to_str()
        .and_then(|s| s.strip_prefix(".katana-web-registration-"))
        .ok_or("invalid recovery directory name")?;
    let name = format!("web-registration-{suffix}");
    for (child, forbidden_mode) in [("backup", 0o022), ("katana", 0o077)] {
        match mkdirat(&parent, child, Mode::RWXU) {
            Ok(()) | Err(rustix::io::Errno::EXIST) => (),
            Err(e) => return Err(e.into()),
        }
        parent = open_dir(&parent, child.as_ref())?;
        check_dir(&parent, forbidden_mode)?;
        let dest = parent.metadata()?;
        if dest.dev() != source.dev() || dest.ino() == source.ino() {
            return fail("recovery destination must be outside config on the same filesystem");
        }
    }
    rename(
        config.as_fd(),
        from.as_ref(),
        parent.as_fd(),
        name.as_ref(),
        RenameFlags::NOREPLACE,
    )?;
    Ok(data.join("backup/katana").join(name).join("moonraker.conf"))
}

// The account's primary group from the user database, not the process group,
// which newgrp or sg can change. None keeps the strict permission check.
fn primary_gid(uid: u32) -> Option<u32> {
    let mut pwd = std::mem::MaybeUninit::<libc::passwd>::uninit();
    let mut buf = vec![0 as libc::c_char; 16 * 1024];
    let mut result = std::ptr::null_mut();
    // SAFETY: every pointer refers to live, correctly sized storage, and the
    // record is read only after getpwuid_r reports a match.
    let rc = unsafe {
        libc::getpwuid_r(
            uid as libc::uid_t,
            pwd.as_mut_ptr(),
            buf.as_mut_ptr(),
            buf.len(),
            &mut result,
        )
    };
    if rc != 0 || result.is_null() {
        return None;
    }
    // SAFETY: getpwuid_r initialised the record it returned.
    Some(unsafe { pwd.assume_init() }.pw_gid)
}

// Any access ACL, or an error while checking for one, counts as present.
pub(crate) fn has_access_acl(dir: &File) -> Result<bool> {
    #[cfg(target_os = "linux")]
    {
        match rustix::fs::fgetxattr(dir, "system.posix_acl_access", &mut [0u8; 0][..]) {
            Err(rustix::io::Errno::NODATA) | Err(rustix::io::Errno::OPNOTSUPP) => Ok(false),
            _ => Ok(true),
        }
    }
    // No ACL inspection elsewhere: keep the strict permission check.
    #[cfg(not(target_os = "linux"))]
    {
        let _ = dir;
        Ok(true)
    }
}

// Linux exposes named POSIX access ACLs as system.posix_acl_access.
#[cfg(target_os = "linux")]
fn require_plain_metadata(file: &File) -> Result<()> {
    match rustix::fs::flistxattr_query(file) {
        Ok(0) => Ok(()),
        Ok(_) => fail("cannot preserve extended ACLs or attributes on the Moonraker config"),
        Err(e) => fail(format!(
            "cannot inspect extended Moonraker config metadata: {e}"
        )),
    }
}

fn preserve_registration_metadata(original: &File, staged: &File) -> Result<()> {
    #[cfg(target_os = "linux")]
    {
        require_plain_metadata(original)?;
        // A default ACL on the staging parent can also change the access policy.
        require_plain_metadata(staged)
    }
    #[cfg(target_os = "macos")]
    {
        use std::os::fd::AsRawFd;
        // SAFETY: both owned descriptors are open. Only metadata is copied.
        let rc = unsafe {
            libc::fcopyfile(
                original.as_raw_fd(),
                staged.as_raw_fd(),
                std::ptr::null_mut(),
                libc::COPYFILE_ACL | libc::COPYFILE_XATTR,
            )
        };
        if rc != 0 {
            return fail(format!(
                "cannot preserve extended Moonraker config metadata: {}",
                std::io::Error::last_os_error()
            ));
        }
        Ok(())
    }
    #[cfg(not(any(target_os = "linux", target_os = "macos")))]
    {
        let _ = (original, staged);
        fail("cannot verify extended Moonraker config metadata on this platform")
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
    prior: Option<String>,
}

enum Conf {
    Keep,
    Create,
    Regenerate { findings: String, original: Vec<u8> },
}

struct Plan {
    clone: bool,
    create_env: bool,
    conf: Conf,
    polkit_dirs: Vec<PathBuf>,
    files: Vec<SystemFile>,
}

fn backup_path(path: &Path) -> PathBuf {
    let mut name = path.as_os_str().to_owned();
    name.push(".katana-bak");
    PathBuf::from(name)
}

#[derive(Clone, Copy, PartialEq, Eq)]
enum EntryKind {
    Missing,
    File,
    Directory,
    Other,
}

// One affirmative answer from the privileged process distinguishes absence
// from a sudo failure. A directory link is usable as a parent only.
const CLASSIFY: &str = r#"if [ -d "$1" ]; then echo directory
elif [ -L "$1" ]; then echo other
elif [ -f "$1" ]; then echo file
elif [ -e "$1" ]; then echo other
else
    # Confirm the first missing component in a directory we can enumerate.
    # An inaccessible ancestor or a failed lookup must not imply absence.
    path=$1
    while ! [ -d "${path%/*}/" ]; do path=${path%/*}; done
    found=$(find "${path%/*}/" -mindepth 1 -maxdepth 1 -name "${path##*/}" -print) || exit 1
    [ -z "$found" ] || exit 1
    echo missing
fi"#;

fn entry_kind(sys: &dyn System, path: &Path) -> Result<EntryKind> {
    match fs::symlink_metadata(path) {
        Ok(m) if m.is_file() => Ok(EntryKind::File),
        Ok(m) if m.is_dir() || (m.is_symlink() && is_dir(path)) => Ok(EntryKind::Directory),
        Ok(_) => Ok(EntryKind::Other),
        Err(e) if e.kind() == ErrorKind::NotFound => Ok(EntryKind::Missing),
        Err(e) if e.kind() == ErrorKind::PermissionDenied => {
            let out = sys.exec(
                &Cmd::sudo("sh", FILE_OP)
                    .args(["-c", CLASSIFY, "sh"])
                    .arg(path),
                true,
            )?;
            match (out.status.success(), out.stdout.trim()) {
                (true, "missing") => Ok(EntryKind::Missing),
                (true, "file") => Ok(EntryKind::File),
                (true, "directory") => Ok(EntryKind::Directory),
                (true, "other") => Ok(EntryKind::Other),
                _ => fail(format!(
                    "cannot inspect {} ({})",
                    path.display(),
                    out.status
                )),
            }
        }
        Err(e) => fail(format!("cannot inspect {}: {e}", path.display())),
    }
}

// Compare the whole file even when it is private, binary or larger than the
// command adapter's output limit. The backup remains the source for restore.
fn existing_digest(sys: &dyn System, path: &Path) -> Result<Option<String>> {
    match entry_kind(sys, path)? {
        EntryKind::Missing => return Ok(None),
        EntryKind::File => {}
        _ => {
            return fail(format!(
                "{} is a symlink or special file (masked or linked?); refusing to change it",
                path.display()
            ))
        }
    }
    match File::open(path) {
        Ok(mut file) => {
            let mut hash = Sha256::new();
            std::io::copy(&mut file, &mut hash)?;
            Ok(Some(format!("{:x}", hash.finalize())))
        }
        Err(e) if e.kind() == ErrorKind::PermissionDenied => {
            let out = sys.exec(&Cmd::sudo("sha256sum", FILE_OP).arg("--").arg(path), true)?;
            let digest = out.stdout.split_whitespace().next().unwrap_or("");
            if !out.status.success()
                || digest.len() != 64
                || !digest.bytes().all(|b| b.is_ascii_hexdigit())
            {
                return fail(format!("cannot hash {} ({})", path.display(), out.status));
            }
            Ok(Some(digest.to_owned()))
        }
        Err(e) => fail(format!("cannot read {}: {e}", path.display())),
    }
}

fn check_backup(sys: &dyn System, path: &Path) -> Result<()> {
    let backup = backup_path(path);
    if !matches!(
        entry_kind(sys, &backup)?,
        EntryKind::Missing | EntryKind::File
    ) {
        return fail(format!(
            "backup destination {} is not a regular file",
            backup.display()
        ));
    }
    Ok(())
}

// A unit or rule that is a symlink is masked or linked elsewhere; changing
// its target is never part of an install.
fn system_file(sys: &dyn System, path: PathBuf, content: String) -> Result<SystemFile> {
    let content = content.into_bytes();
    let prior = existing_digest(sys, &path)?;
    let action = match &prior {
        None => Action::Create,
        Some(hash) if *hash == format!("{:x}", Sha256::digest(&content)) => Action::Keep,
        Some(_) => {
            check_backup(sys, &path)?;
            Action::Replace
        }
    };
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

// Read-only preflight for both plan and apply.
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
    if !id.status.success() || id.stdout.trim().parse::<u32>().ok() != Some(euid) {
        return fail(format!("--user {} is not the invoking account", o.user));
    }
    match fs::metadata(&o.home) {
        Ok(m) if m.is_dir() && m.uid() == euid => {}
        _ => return fail("--home must be a directory owned by the invoking account"),
    }
    check_log_destination(o)?;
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
    let owned = [resolved_destination(&repo)?, resolved_destination(&env)?];
    let data = std::iter::once(o.data_dir.clone())
        .chain(c.data_subdirs().iter().map(|d| o.data_dir.join(d)));
    for dir in data {
        let resolved = resolved_destination(&dir)?;
        if owned.iter().any(|p| overlaps(&resolved, p)) {
            return fail("--data-dir resolves into the checkout or virtualenv");
        }
        if kind(&dir)?.is_some() && !is_dir(&dir) {
            return fail(format!("{} exists and is not a directory", dir.display()));
        }
    }
    let config = o.config_path();
    let conf = match (c, kind(&config)?) {
        (_, None) => Conf::Create,
        (Component::Klipper, Some(_)) => Conf::Keep,
        (Component::Moonraker, Some(_)) => {
            let original = read_config_snapshot(&config)?;
            let report = crate::config_check::moonraker_snapshot(&original);
            if report.ready() {
                Conf::Keep
            } else {
                if o.unattended && !overwrite {
                    return fail(
                        "regenerating moonraker.conf requires KATANA_ALLOW_DESTRUCTIVE=overwrite",
                    );
                }
                Conf::Regenerate {
                    findings: report.fatal_checks().join(", "),
                    original,
                }
            }
        }
    };
    if !is_dir(&o.systemd_dir) {
        return fail(format!(
            "systemd unit directory {} does not exist",
            o.systemd_dir.display()
        ));
    }
    let unit = system_file(sys, o.unit_path(), o.unit())?;
    let creating_unit = unit.action == Action::Create;
    let mut files = vec![unit];
    let mut polkit_dirs = Vec::new();
    if let Some(dir) = &o.polkit_dir {
        if entry_kind(sys, dir.parent().ok_or("missing polkit parent")?)? != EntryKind::Directory {
            return fail(format!(
                "{} is not a usable polkit directory",
                dir.display()
            ));
        }
        for (parent, path, template) in o.polkit_files() {
            for d in parent.ancestors().take_while(|d| d.starts_with(dir)) {
                match entry_kind(sys, d)? {
                    EntryKind::Other | EntryKind::File => {
                        return fail(format!("{} exists and is not a directory", d.display()))
                    }
                    EntryKind::Missing if !polkit_dirs.iter().any(|dir| dir == d) => {
                        polkit_dirs.push(d.to_owned());
                    }
                    _ => {}
                }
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
    service_state(sys, o, unit_check(creating_unit))?;
    polkit_dirs.sort_by_key(|dir| dir.components().count());
    Ok(Plan {
        clone,
        create_env,
        conf,
        polkit_dirs,
        files,
    })
}

// A kept config can itself be a dangling symlink. Resolve that target too:
// opening a new log at its destination would make the config point at the log.
fn config_destination(mut path: PathBuf) -> Result<PathBuf> {
    for _ in 0..40 {
        if !kind(&path)?.is_some_and(|t| t.is_symlink()) {
            return resolved_destination(&path);
        }
        path = path
            .parent()
            .ok_or("missing config parent")?
            .join(fs::read_link(&path)?);
    }
    fail("too many symlinks in configuration path")
}

fn check_log_destination(o: &Options) -> Result<PathBuf> {
    check_log_file(&o.log_file)?;
    let log = resolved_destination(&o.log_file)?;
    for dir in [o.repo(), o.env(), o.systemd_dir.clone()]
        .into_iter()
        .chain(o.polkit_dir.clone())
    {
        if log.starts_with(resolved_destination(&dir)?) {
            return fail("--log-file is inside a managed directory");
        }
    }
    for dir in std::iter::once(o.data_dir.clone()).chain(
        o.component
            .data_subdirs()
            .iter()
            .map(|d| o.data_dir.join(d)),
    ) {
        if log == resolved_destination(&dir)? {
            return fail("--log-file resolves to a required instance directory");
        }
    }
    let dir = resolved_destination(&o.data_dir.join("config"))?;
    let log_meta = fs::metadata(&log).ok();
    for name in ["printer.cfg", "moonraker.conf"] {
        let config = config_destination(dir.join(name))?;
        if log == config
            || log_meta.as_ref().is_some_and(|a| {
                fs::metadata(&config).is_ok_and(|b| (a.dev(), a.ino()) == (b.dev(), b.ino()))
            })
        {
            return fail("--log-file aliases an instance configuration file");
        }
    }
    Ok(log)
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
        Conf::Regenerate { findings, .. } => format!(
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
    // Replaced files retain their cp -p backups; created files have none.
    written: Vec<(PathBuf, Option<PathBuf>)>,
    prior: ServiceState,
    added_links: Vec<(PathBuf, PathBuf)>,
    links_unknown: bool,
    restarted: bool,
    /// Directories created exclusively by this transaction.
    created_dirs: Vec<PathBuf>,
    config: Option<ConfigChange>,
}

struct ConfigChange {
    path: PathBuf,
    backup: Option<PathBuf>,
    // Keep the published inode open so a replacement cannot reuse its identity.
    published: Option<File>,
    content: Vec<u8>,
}

fn open_config(path: &Path) -> Result<File> {
    OpenOptions::new()
        .read(true)
        .custom_flags(libc::O_NONBLOCK)
        .open(path)
        .map_err(|e| format!("cannot read {}: {e}; leaving it unchanged", path.display()).into())
}

fn read_config_snapshot(path: &Path) -> Result<Vec<u8>> {
    let file = open_config(path)?;
    let meta = file.metadata()?;
    if !meta.is_file() {
        return fail(format!("{} is not a regular file", path.display()));
    }
    let mut original = Vec::new();
    file.take(meta.len() + 1).read_to_end(&mut original)?;
    if original.len() as u64 != meta.len() {
        return fail(format!("{} changed during inspection", path.display()));
    }
    Ok(original)
}

// A replacement FIFO must never wait for a writer. Inspect the opened
// descriptor and read at most one byte beyond the expected contents.
fn config_matches(path: &Path, expected: &[u8]) -> Result<bool> {
    let file = open_config(path)?;
    let meta = file.metadata()?;
    if !meta.is_file() || meta.len() != expected.len() as u64 {
        return Ok(false);
    }
    let mut bytes = Vec::new();
    file.take(meta.len() + 1).read_to_end(&mut bytes)?;
    Ok(bytes == expected)
}

fn matches_published(path: &Path, file: &File, content: &[u8]) -> Result<bool> {
    let live = path.symlink_metadata()?;
    let owned = file.metadata()?;
    Ok((live.dev(), live.ino()) == (owned.dev(), owned.ino()) && config_matches(path, content)?)
}

impl ConfigChange {
    fn restore(&self) -> Result<()> {
        self.restore_if(|path, file| matches_published(path, file, &self.content))
    }

    fn restore_if(&self, verify: impl FnOnce(&Path, &File) -> Result<bool>) -> Result<()> {
        if let Some(file) = &self.published {
            let dir = tempfile::Builder::new()
                .prefix(".katana-rollback-")
                .permissions(fs::Permissions::from_mode(0o700))
                .tempdir_in(self.path.parent().ok_or("missing config parent")?)?;
            let entry = dir.path().join("config");
            match fs::rename(&self.path, &entry) {
                Ok(()) => {
                    // Verify the entry actually taken. If it belongs to the operator,
                    // return it exclusively or retain it at an explicit recovery path.
                    let verified = verify(&entry, file);
                    if !matches!(verified, Ok(true)) {
                        let reason = verified.err().map(|e| e.to_string()).unwrap_or_else(|| {
                            format!("{} changed during installation", self.path.display())
                        });
                        if let Err(e) =
                            renameat_with(CWD, &entry, CWD, &self.path, RenameFlags::NOREPLACE)
                        {
                            let _ = dir.keep();
                            return fail(format!(
                                "{reason}; preserved at {}: {e}",
                                entry.display()
                            ));
                        }
                        return fail(format!("{reason}; preserved"));
                    }
                    fs::remove_file(entry)?;
                }
                Err(e) if e.kind() == ErrorKind::NotFound => {}
                Err(e) => return Err(e.into()),
            }
        }
        if let Some(backup) = &self.backup {
            renameat_with(CWD, backup, CWD, &self.path, RenameFlags::NOREPLACE).map_err(|e| {
                format!(
                    "cannot restore {} from {}: {e}",
                    self.path.display(),
                    backup.display()
                )
            })?;
        } else if self.published.is_some() && kind(&self.path)?.is_some() {
            return fail(format!(
                "{} changed during installation; preserved",
                self.path.display()
            ));
        }
        Ok(())
    }
}

// link(1) publishes the completed inode exclusively, including against a
// concurrent symlink or directory. Only a successful link transfers ownership.
const PUBLISH_NEW: &str = r#"set -eu
tmp=$(mktemp "${1}.katana-XXXXXXXX") || exit 1
trap 'rm -f -- "$tmp"' EXIT
cat > "$tmp"
chmod 0644 "$tmp"
link "$tmp" "$1""#;

// Keep the raw symlink target for rollback, including relative targets.
const LINK_REPORT_LIMIT: u64 = 4 * 1024 * 1024;
const UNIT_LINKS: &str = r#"set -eu
etc=$(systemd-path system-configuration)
cd -P -- "$etc/systemd/system"
find "$PWD" -type l -exec sh -ec '
    unit=$1; shift
    for link do
        printf "%s\0" "$link"
        readlink -n "$link"
        if [ "$link" -ef "$unit" ]; then printf "\0main\0"; else printf "\0other\0"; fi
    done
' sh "$1" {} +
printf END"#;

struct EnableLink {
    target: PathBuf,
    main_unit: bool,
}

fn unit_links(sys: &dyn System, unit: &Path) -> Result<BTreeMap<PathBuf, EnableLink>> {
    let out = sys.exec(
        &Cmd::sudo("sh", FILE_OP)
            .capture_limit(LINK_REPORT_LIMIT)
            .args(["-c", UNIT_LINKS, "sh"])
            .arg(unit),
        true,
    )?;
    let mut fields = out.stdout.split('\0');
    // A missing sentinel also detects truncated command output.
    if !out.status.success() || fields.next_back() != Some("END") {
        return fail(format!(
            "cannot inspect enablement links for {}",
            unit.display()
        ));
    }
    let mut links = BTreeMap::new();
    while let Some(path) = fields.next() {
        let target = fields.next().ok_or("missing systemd link target")?;
        let kind = fields.next().ok_or("missing systemd link type")?;
        if !Path::new(path).is_absolute()
            || target.is_empty()
            || [path, target]
                .iter()
                .any(|s| s.contains(char::REPLACEMENT_CHARACTER))
            || !matches!(kind, "main" | "other")
        {
            return fail("unexpected systemd enablement link");
        }
        links.insert(
            path.into(),
            EnableLink {
                target: target.into(),
                main_unit: kind == "main",
            },
        );
    }
    Ok(links)
}

// systemctl reports created links on stderr. Other processes can change
// the system-wide tree concurrently, so a new helper link needs a matching
// change record from this enable invocation before we take ownership.
const ENABLE: &str = r#"export LC_ALL=C SYSTEMD_COLORS=0 SYSTEMD_URLIFY=0 SYSTEMD_LOG_LEVEL=info SYSTEMD_LOG_TARGET=console
exec systemctl enable "$1" 2>&1"#;

fn reported_creation(output: &str, path: &Path, target: &Path) -> bool {
    fn unquote(s: &str) -> &str {
        s.strip_prefix("'")
            .and_then(|v| v.strip_suffix("'"))
            .unwrap_or(s)
    }
    output
        .lines()
        .filter_map(|line| {
            let record = line.strip_prefix("Created symlink ")?.strip_suffix('.')?;
            record
                .split_once(" -> ")
                .or_else(|| record.split_once(" → "))
        })
        .any(|(link, dest)| {
            let link = Path::new(unquote(link));
            let dest = Path::new(unquote(dest));
            let parent = path.parent().unwrap();
            link.file_name() == path.file_name()
                && (link == path
                    || link.parent().and_then(|p| p.canonicalize().ok()).as_deref() == Some(parent))
                && (dest == target
                    || parent
                        .join(target)
                        .canonicalize()
                        .is_ok_and(|p| parent.join(dest).canonicalize().is_ok_and(|q| q == p)))
        })
}

const REMOVE_UNIT_LINK: &str = r#"if [ -L "$1" ]; then
    actual=$(readlink -n "$1" && printf .) || exit 1
    [ "$actual" = "$2." ] && rm -- "$1"
elif [ -e "$1" ]; then
    exit 1
fi"#;

fn copy_preserved(sys: &dyn System, from: &Path, to: &Path) -> Result<()> {
    run(
        sys,
        Cmd::sudo("cp", FILE_OP)
            .args(["-p", "--"])
            .arg(from)
            .arg(to),
    )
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

    fn enable(&mut self) -> Result<()> {
        let unit = self.o.unit_path();
        let before = unit_links(self.sys, &unit)?;
        let result = self.sys.exec(
            &Cmd::sudo("sh", SYSTEMCTL)
                .capture_limit(LINK_REPORT_LIMIT)
                .args(["-c", ENABLE, "sh", &self.o.service]),
            true,
        );
        let report = result.as_ref().map(|out| out.stdout.as_str()).unwrap_or("");
        // Even a failed enable can have created some of its links.
        match unit_links(self.sys, &unit) {
            Ok(after) => {
                for (path, link) in after {
                    if before.contains_key(&path) {
                        continue;
                    }
                    if link.main_unit || reported_creation(report, &path, &link.target) {
                        self.added_links.push((path, link.target));
                    } else {
                        // An unreported change may belong to another administrator.
                        self.links_unknown = true;
                    }
                }
            }
            Err(e) => {
                self.links_unknown = true;
                return fail(format!(
                    "cannot record enablement links: {e}; enable: {report}"
                ));
            }
        }
        let out = result?;
        if !out.status.success() {
            return fail(format!(
                "systemctl enable failed ({}): {}",
                out.status,
                out.stdout.trim()
            ));
        }
        Ok(())
    }

    fn write(&mut self, file: &SystemFile) -> Result<()> {
        let path = &file.path;
        if file.action == Action::Create && *path == self.o.unit_path() {
            service_state(self.sys, self.o, UnitCheck::Creating)?;
        }
        if existing_digest(self.sys, path)? != file.prior {
            return fail(format!("{} changed during installation", path.display()));
        }
        match file.action {
            Action::Keep => Ok(()),
            Action::Create => record_changes(|| {
                run(
                    self.sys,
                    Cmd::sudo("sh", FILE_OP)
                        .args(["-c", PUBLISH_NEW, "sh"])
                        .arg(path)
                        .input(&file.content),
                )?;
                self.written.push((path.clone(), None));
                Ok(())
            }),
            Action::Replace => {
                check_backup(self.sys, path)?;
                let backup = backup_path(path);
                copy_preserved(self.sys, path, &backup)?;
                if existing_digest(self.sys, &backup)? != file.prior
                    || existing_digest(self.sys, path)? != file.prior
                {
                    return fail(format!("{} changed while backing it up", path.display()));
                }
                self.written.push((path.clone(), Some(backup)));
                put(self.sys, path, &file.content)
            }
        }
    }

    fn configure(
        &mut self,
        conf: &Conf,
        trust: Option<&TrustedClients>,
        now: u64,
        warnings: &mut Vec<String>,
    ) -> Result<String> {
        let o = self.o;
        let config = o.config_path();
        if matches!(conf, Conf::Keep) {
            return Ok(format!("kept {}", config.display()));
        }
        let content = match o.component {
            Component::Klipper => PRINTER_CFG.to_owned(),
            Component::Moonraker => o.moonraker_conf(trust.ok_or("missing Moonraker trust list")?),
        }
        .into_bytes();
        let mut staged = tempfile::Builder::new()
            .permissions(fs::Permissions::from_mode(0o644))
            .tempfile_in(config.parent().ok_or("missing config parent")?)?;
        staged.write_all(&content)?;
        let backup = if let Conf::Regenerate { findings, original } = conf {
            let broken = config.with_extension(format!("conf.broken.{now}"));
            if !config_matches(&config, original)? {
                return fail(format!("{} changed during installation", config.display()));
            }
            renameat_with(CWD, &config, CWD, &broken, RenameFlags::NOREPLACE)
                .map_err(|e| format!("cannot preserve the broken Moonraker config: {e}"))?;
            warnings.push(format!(
                "existing moonraker.conf was invalid ({findings}); kept as {}",
                broken.display()
            ));
            Some(broken)
        } else {
            None
        };
        let change = self.config.insert(ConfigChange {
            path: config,
            backup,
            published: None,
            content,
        });
        // The pre-rename comparison cannot pin the live directory entry.
        // Check the entry we actually preserved before publishing its replacement.
        if let (Some(backup), Conf::Regenerate { original, .. }) = (&change.backup, conf) {
            if !config_matches(backup, original)? {
                return fail(format!(
                    "{} changed during installation",
                    change.path.display()
                ));
            }
        }
        match staged.persist_noclobber(&change.path) {
            Ok(file) => change.published = Some(file),
            Err(e)
                if e.error.kind() == ErrorKind::AlreadyExists && matches!(conf, Conf::Create) =>
            {
                if o.component == Component::Klipper {
                    return Ok(format!("kept {}", change.path.display()));
                }
                return fail(format!(
                    "{} appeared during installation",
                    change.path.display()
                ));
            }
            Err(e) => return Err(e.into()),
        }
        let action = if change.backup.is_some() {
            "regenerated"
        } else {
            "created"
        };
        Ok(format!("{action} {}", change.path.display()))
    }

    // Undo in reverse: leave the service as it was, then restore files.
    fn rollback(self, cause: Box<dyn std::error::Error>) -> Box<dyn std::error::Error> {
        let unit = self.o.unit_path();

        let unit_changed = self.written.iter().any(|(p, _)| *p == unit);
        let mut errors = Vec::new();
        let mut note = |r: Result<()>| {
            if let Err(e) = r {
                errors.push(e.to_string());
            }
        };
        if self.restarted && !self.prior.active {
            note(self.systemctl("stop"));
        }
        for (link, target) in &self.added_links {
            note(run(
                self.sys,
                Cmd::sudo("sh", FILE_OP)
                    .args(["-c", REMOVE_UNIT_LINK, "sh"])
                    .arg(link)
                    .arg(target),
            ));
        }
        if self.links_unknown {
            note(fail("could not determine which enablement links to remove"));
        }
        for (path, prior) in self.written.iter().rev() {
            note(match prior {
                Some(backup) => copy_preserved(self.sys, backup, path),
                None => run(
                    self.sys,
                    Cmd::sudo("rm", FILE_OP).args(["-f", "--"]).arg(path),
                ),
            });
        }
        for dir in self.created_dirs.iter().rev() {
            note(run(
                self.sys,
                Cmd::sudo("rmdir", FILE_OP).arg("--").arg(dir),
            ));
        }
        if let Some(swap) = &self.config {
            note(swap.restore());
        }
        if !self.written.is_empty() || !self.added_links.is_empty() {
            note(run(
                self.sys,
                Cmd::sudo("systemctl", SYSTEMCTL).arg("daemon-reload"),
            ));
        }
        if self.prior.active && (unit_changed || self.restarted) {
            note(
                service_state(self.sys, self.o, UnitCheck::Loaded)
                    .and_then(|_| self.systemctl("restart")),
            );
        }
        if errors.is_empty() {
            format!("{cause}; previous service state, units, rules and config restored").into()
        } else {
            let backups: Vec<String> = self
                .written
                .iter()
                .filter_map(|(_, backup)| backup.as_ref().map(|p| p.display().to_string()))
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

struct ServiceState {
    active: bool,
}

// Unlike is-enabled, show supplies an explicit LoadState even for an absent
// unit. An empty reply or an unrecognised state cannot authorise rollback.
#[derive(PartialEq)]
enum UnitCheck {
    Creating,
    Existing,
    Loaded,
}

fn unit_check(creating: bool) -> UnitCheck {
    if creating {
        UnitCheck::Creating
    } else {
        UnitCheck::Existing
    }
}

fn service_state(sys: &dyn System, o: &Options, check: UnitCheck) -> Result<ServiceState> {
    let service = o.service.as_str();
    let out = sys.exec(
        &Cmd::new("systemctl", 30 * SECOND).args([
            "show",
            "--all",
            "--property=LoadState,UnitFileState,ActiveState,FragmentPath",
            service,
        ]),
        true,
    )?;
    let value = |key| out.stdout.lines().find_map(|line| line.strip_prefix(key));
    let missing = value("LoadState=") == Some("not-found");
    if !out.status.success() && !(missing && out.status.code() == Some(4)) {
        return fail(format!("cannot inspect service {service} ({})", out.status));
    }
    if check == UnitCheck::Creating && value("LoadState=") == Some("loaded") {
        return fail(format!(
            "refusing to shadow the existing systemd unit {service}"
        ));
    }
    if !missing && value("LoadState=") != Some("loaded") {
        return fail(format!(
            "unknown or unusable load state for service {service}"
        ));
    }
    if missing && check == UnitCheck::Loaded {
        return fail(format!("systemd did not load the installed unit {service}"));
    }
    if !missing {
        let expected = o.unit_path();
        let fragment = Path::new(value("FragmentPath=").unwrap_or(""));
        if !fragment.is_absolute()
            || (fragment != expected
                && resolved_destination(fragment)? != resolved_destination(&expected)?)
        {
            return fail(format!(
                "systemd loaded {service} from {}, expected {}",
                fragment.display(),
                expected.display()
            ));
        }
    }
    match value("UnitFileState=") {
        Some("" | "not-found") if missing => {}
        Some(
            "disabled" | "bad" | "enabled-runtime" | "enabled" | "static" | "indirect"
            | "generated",
        ) => {}
        _ => return fail(format!("unknown enablement for service {service}")),
    }
    let active = match value("ActiveState=") {
        Some("active" | "activating" | "reloading") => true,
        Some("inactive" | "failed") => false,
        _ => {
            return fail(format!(
                "unknown or changing activity state for service {service}"
            ))
        }
    };
    Ok(ServiceState { active })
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

fn install(
    o: &Options,
    sys: &dyn System,
    overwrite: bool,
    now: u64,
) -> Result<(String, Option<TrustedClients>)> {
    let c = o.component;
    if !o.yes && !o.dry_run {
        return fail("installation requires --yes");
    }
    let plan = inspect(o, sys, overwrite)?;
    let select_trust = |plan: &Plan| -> Result<Option<TrustedClients>> {
        let trust = (c == Component::Moonraker && !matches!(plan.conf, Conf::Keep))
            .then(|| trust::select(sys, o.trusted_clients.as_deref()));
        if system::interrupted() {
            return fail("installation cancelled");
        }
        Ok(trust)
    };
    if o.dry_run {
        return Ok((describe(o, &plan), select_trust(&plan)?));
    }
    // One install per home at a time; the web UI installer takes the same lock.
    let home = crate::install_path::home_directory(&o.home, o.held_home.as_ref())?;
    rustix::fs::flock(&home, rustix::fs::FlockOperation::NonBlockingLockExclusive).map_err(
        |e| {
            format!(
                "cannot lock {}: {e} (another installation running?)",
                o.home.display()
            )
        },
    )?;
    let plan = inspect(o, sys, overwrite)?;
    let trust = select_trust(&plan)?;
    sys.open_log(&check_log_destination(o)?)?;
    let mut warnings = Vec::new();

    sys.progress(&format!("installing {} system packages", c.label()));
    let apt = |action: &str, timeout: u64| {
        Cmd::sudo("apt-get", Duration::from_secs(timeout)).args(["-o", APT_LOCK, action])
    };
    let mut update = apt("update", 600).arg("-qq");
    if o.unattended {
        update = update.args(["-o", "APT::Update::Error-Mode=any"]);
    }
    if let Err(e) = run(sys, update) {
        if o.unattended || !e.is::<system::CommandFailed>() {
            return Err(e);
        }
        warnings.push(format!("package list update failed: {e}"));
    }
    let mut packages = apt("install", 1800).arg("-y");
    if o.unattended {
        packages = packages.arg("--no-remove");
    }
    if let Err(e) = run(sys, packages.args(c.packages())) {
        match c {
            // --yes authorises the installation, not continuing without a
            // toolchain that firmware builds need.
            Component::Klipper => {
                return fail(format!("required build dependencies are missing: {e}"))
            }
            // Package names differ between Debian releases; the pip step is
            // the real gate for missing headers.
            // A timed-out apt may still be running and holding the dpkg lock.
            Component::Moonraker if o.unattended || !e.is::<system::CommandFailed>() => {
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
    let owned_env = if plan.create_env {
        fs::create_dir(&env).map_err(|e| format!("cannot reserve {}: {e}", env.display()))?;
        Some(File::open(&env)?)
    } else {
        None
    };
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
        if let Some(dir) = owned_env {
            let owned = dir.metadata()?;
            if !fs::symlink_metadata(&env)
                .is_ok_and(|m| (m.dev(), m.ino()) == (owned.dev(), owned.ino()))
            {
                return fail(format!(
                    "{cause}; {} changed during provisioning; preserved",
                    env.display()
                ));
            }
            if let Err(e) = fs::remove_dir_all(&env) {
                return fail(format!(
                    "{cause}; cannot remove the new virtualenv {}: {e}",
                    env.display()
                ));
            }
        }
        return Err(cause);
    }

    // Provisioning can take hours. Record the current rollback state before
    // touching instance data or publishing system files.
    let prior = service_state(sys, o, unit_check(plan.files[0].action == Action::Create))?;
    for dir in std::iter::once(o.data_dir.clone())
        .chain(c.data_subdirs().iter().map(|d| o.data_dir.join(d)))
    {
        fs::create_dir_all(&dir).map_err(|e| format!("cannot create {}: {e}", dir.display()))?;
    }
    let mut tx = Transaction {
        o,
        sys,
        written: Vec::new(),
        prior,
        added_links: Vec::new(),
        links_unknown: false,
        restarted: false,
        created_dirs: Vec::new(),
        config: None,
    };
    let activation = (|| -> Result<String> {
        let conf_note = tx.configure(&plan.conf, trust.as_ref(), now, &mut warnings)?;
        for dir in &plan.polkit_dirs {
            if entry_kind(sys, dir)? != EntryKind::Directory {
                record_changes(|| {
                    run(sys, Cmd::sudo("mkdir", FILE_OP).arg("--").arg(dir))?;
                    tx.created_dirs.push(dir.clone());
                    Ok(())
                })?;
            }
        }
        sys.progress("installing systemd unit");
        for f in &plan.files {
            tx.write(f)?;
        }
        run(sys, Cmd::sudo("systemctl", SYSTEMCTL).arg("daemon-reload"))?;
        service_state(sys, o, UnitCheck::Loaded)?;
        record_changes(|| tx.enable())
            .map_err(|e| format!("could not enable {}: {e}", o.service))?;
        // enable may implicitly reload systemd again.
        service_state(sys, o, UnitCheck::Loaded)?;
        tx.restarted = true;
        if let Err(e) = tx.systemctl("restart") {
            match c {
                // On a fresh host there is no MCU yet; Klipper is expected to
                // fail its first start. The unit is installed and enabled.
                Component::Klipper if e.is::<system::CommandFailed>() => warnings.push(format!(
                    "{} did not start yet (expected until printer.cfg and MCU are in place): {e}",
                    o.service
                )),
                _ => return fail(format!("could not restart {}: {e}", o.service)),
            }
        }
        if c == Component::Moonraker {
            sys.progress("waiting for Moonraker");
            let mut streak = 0;
            let deadline = sys.now() + SECOND * HEALTH_WAIT_SECONDS;
            while sys.now() < deadline {
                sys.pause(SECOND.min(deadline.saturating_duration_since(sys.now())));
                let remaining = deadline.saturating_duration_since(sys.now());
                if remaining.is_zero() {
                    break;
                }
                let active = sys.exec(
                    &Cmd::new("systemctl", remaining.min(10 * SECOND))
                        .hard_deadline()
                        .args(["is-active", "--quiet", o.service.as_str()]),
                    false,
                );
                if sys.now() >= deadline {
                    break;
                }
                streak = if active?.status.success() {
                    streak + 1
                } else {
                    0
                };
                if streak >= HEALTH_STABLE_POLLS {
                    return Ok(conf_note);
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
        Ok(conf_note)
    })();
    let conf_note = activation.map_err(|cause| tx.rollback(cause))?;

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
    Ok((detail, trust))
}

pub fn run_command(o: &Options) -> Report {
    let host = system::Host {
        noninteractive: o.unattended
            || std::env::var("KATANA_NONINTERACTIVE").as_deref() == Ok("1")
            || !std::io::stdin().is_terminal(),
        log: std::cell::RefCell::new(None),
    };
    let overwrite =
        overwrite_allowed(&std::env::var("KATANA_ALLOW_DESTRUCTIVE").unwrap_or_default());
    let now = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map_or(0, |d| d.as_secs());
    report(
        o,
        system::handle_cancellation().and_then(|()| install(o, &host, overwrite, now)),
    )
}

fn report(o: &Options, outcome: Result<(String, Option<TrustedClients>)>) -> Report {
    let name = match (o.component, o.dry_run) {
        (Component::Klipper, false) => "install_klipper",
        (Component::Klipper, true) => "plan_klipper",
        (Component::Moonraker, false) => "install_moonraker",
        (Component::Moonraker, true) => "plan_moonraker",
    };
    let check = match outcome {
        Ok((mut detail, trust)) => {
            if o.component == Component::Moonraker {
                detail.push_str("; ");
                detail.push_str(
                    &trust
                        .as_ref()
                        .map_or_else(|| KEPT_TRUST.into(), TrustedClients::summary),
                );
            }
            let mut check = Check::new(name, true, false, detail);
            check.trust = trust;
            check
        }
        Err(e) => Check::new(name, false, true, e.to_string()),
    };
    Report {
        checks: vec![check],
    }
}

#[cfg(test)]
pub(crate) mod tests;
