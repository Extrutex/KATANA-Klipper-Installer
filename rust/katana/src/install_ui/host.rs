//! Privileged operations use fixed programs and individual arguments. The
//! bundle and its checksum are always handled by the invoking user.
use super::{fail, Result};
use crate::system::{self, Cmd, Host, System};
use sha2::{Digest, Sha256};
#[cfg(any(test, not(target_os = "macos")))]
use std::ffi::OsStr;
use std::fs::{File, Metadata};
use std::io::{self, Read};
#[cfg(any(test, not(target_os = "macos")))]
use std::os::unix::ffi::OsStrExt;
use std::os::unix::fs::MetadataExt;
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};
use std::time::Duration;

#[derive(Clone, Copy, PartialEq, Eq)]
pub enum Enablement {
    Disabled,
    Runtime,
    PersistentOrImplicit,
}
impl Enablement {
    pub fn parse(state: &str) -> Result<Self> {
        match state {
            "disabled" => Ok(Self::Disabled),
            "enabled-runtime" => Ok(Self::Runtime),
            "enabled" | "static" | "indirect" | "generated" => Ok(Self::PersistentOrImplicit),
            _ => fail("nginx unit cannot be enabled"),
        }
    }
}
#[derive(Clone, Copy)]
pub struct ServiceState {
    pub active: bool,
    pub enablement: Enablement,
}

pub trait Admin {
    fn check_mount_table(&self, root: &Path) -> Result<()>;
    fn crosses_mount(&self, _path: &Path, meta: &Metadata, device: u64) -> Result<bool> {
        Ok(meta.dev() != device)
    }
    fn verify_site(&self, port: u16, index: &Path, nonce: Option<&str>) -> Result<()>;
    fn nginx_installed(&self) -> bool;
    fn nginx_package_dir(&self) -> PathBuf {
        PathBuf::from("/etc/nginx")
    }
    fn run(&self, program: &str, args: &[&Path], input: Option<&[u8]>) -> Result<()>;
    fn default_digest(&self) -> Option<String>;
    fn service_state(&self) -> Result<ServiceState>;
}

// mountinfo field 5 is the absolute mount point in the calling process's
// namespace. Linux escapes whitespace and backslashes even in non-UTF-8 paths.
#[cfg(any(test, not(target_os = "macos")))]
pub(super) fn check_mountinfo(table: &[u8], root: &Path) -> Result<()> {
    if table.is_empty() {
        return fail("empty mountinfo");
    }
    for line in table
        .strip_suffix(b"\n")
        .unwrap_or(table)
        .split(|&b| b == b'\n')
    {
        let raw = line
            .split(|&b| b == b' ')
            .nth(4)
            .ok_or("invalid mountinfo")?;
        if !raw.starts_with(b"/") {
            return fail("invalid mountinfo path");
        }
        let mut path = Vec::new();
        let mut bytes = raw.iter().copied();
        while let Some(b) = bytes.next() {
            path.push(if b == b'\\' {
                match [bytes.next(), bytes.next(), bytes.next()] {
                    [Some(b'0'), Some(b'4'), Some(b'0')] => b' ',
                    [Some(b'0'), Some(b'1'), Some(b'1')] => b'\t',
                    [Some(b'0'), Some(b'1'), Some(b'2')] => b'\n',
                    [Some(b'1'), Some(b'3'), Some(b'4')] => b'\\',
                    _ => return fail("invalid mountinfo escape"),
                }
            } else {
                b
            });
        }
        let mount = Path::new(OsStr::from_bytes(&path));
        if mount.starts_with(root) {
            return fail(format!(
                "web root contains a mount point: {}",
                mount.display()
            ));
        }
    }
    Ok(())
}

pub struct Sudo {
    pub noninteractive: bool,
}
impl Admin for Sudo {
    #[cfg(not(target_os = "macos"))]
    fn check_mount_table(&self, root: &Path) -> Result<()> {
        let table = std::fs::read("/proc/self/mountinfo")
            .map_err(|e| format!("cannot verify web root mounts: {e}"))?;
        check_mountinfo(&table, root)
    }

    // Darwin exposes the mounted-on path via statfs for each entry.
    #[cfg(target_os = "macos")]
    fn check_mount_table(&self, _root: &Path) -> Result<()> {
        Ok(())
    }

    #[cfg(target_os = "macos")]
    fn crosses_mount(&self, path: &Path, meta: &Metadata, device: u64) -> Result<bool> {
        if meta.dev() != device {
            return Ok(true);
        }
        if meta.is_symlink() {
            return Ok(false);
        }
        let parent = path.parent().ok_or("missing mount parent")?;
        Ok(rustix::fs::statfs(path)?.f_mntonname != rustix::fs::statfs(parent)?.f_mntonname)
    }

    fn nginx_installed(&self) -> bool {
        nginx_available(
            Path::new("/usr/sbin/nginx"),
            &std::env::var("PATH").unwrap_or_default(),
        )
    }

    fn verify_site(&self, port: u16, index: &Path, nonce: Option<&str>) -> Result<()> {
        let mut hash = Sha256::new();
        let size = io::copy(&mut File::open(index)?, &mut hash)?;
        let expected = hash.finalize();
        // The final site's try_files fallback serves index.html at the old probe URL.
        let (probe_size, probe_digest) = nonce.map_or((size, expected), |n| {
            (n.len() as u64, Sha256::digest(n.as_bytes()))
        });
        // nginx reload is asynchronous. Give new workers time to accept requests.
        for attempt in 0..5 {
            if attempt > 0 {
                std::thread::sleep(Duration::from_millis(250));
            }
            if probe_response(port, "index.html", size, &expected)?
                && probe_response(port, ".katana-install", probe_size, &probe_digest)?
            {
                return Ok(());
            }
        }
        fail(format!(
            "nginx did not serve the expected index.html on port {port} with the new configuration"
        ))
    }

    fn run(&self, program: &str, args: &[&Path], input: Option<&[u8]>) -> Result<()> {
        let seconds = if program == "apt-get" { 1800 } else { 120 };
        let mut cmd = Cmd::sudo(program, Duration::from_secs(seconds))
            .inherit_stderr()
            .args(args.iter().map(|p| p.as_os_str()));
        if let Some(data) = input {
            cmd = cmd.input(data);
        }
        let host = Host::new(self.noninteractive);
        if matches!(program, "mv" | "mkdir" | "rm" | "rmdir") {
            system::finish_change(|| system::run(&host, cmd))
        } else {
            system::run(&host, cmd)
        }
    }

    fn service_state(&self) -> Result<ServiceState> {
        let out = Host::new(self.noninteractive).exec(
            &Cmd::new("systemctl", Duration::from_secs(15)).args([
                "show",
                "--property=ActiveState",
                "--property=UnitFileState",
                "nginx",
            ]),
            true,
        )?;
        if !out.status.success() {
            return fail("cannot query nginx service state");
        }
        let text = out.stdout;
        let value = |key| text.lines().find_map(|line| line.strip_prefix(key));
        let active = match value("ActiveState=") {
            Some("active") => true,
            Some("inactive" | "failed") => false,
            _ => return fail("nginx service state is unavailable or changing"),
        };
        let enablement = Enablement::parse(value("UnitFileState=").unwrap_or(""))?;
        Ok(ServiceState { active, enablement })
    }

    fn default_digest(&self) -> Option<String> {
        let output = Host::new(true)
            .exec(
                &Cmd::new("dpkg-query", Duration::from_secs(15)).args([
                    "-W",
                    "-f=${Conffiles}\n",
                    "nginx-common",
                ]),
                true,
            )
            .ok()?;
        if !output.status.success() {
            return None;
        }
        output.stdout.lines().find_map(|line| {
            let mut fields = line.split_whitespace();
            if fields.next()? == "/etc/nginx/sites-available/default" {
                fields.next().map(str::to_owned)
            } else {
                None
            }
        })
    }
}

pub(super) fn nginx_available(debian_binary: &Path, path: &str) -> bool {
    crate::env_check::find_in_path("nginx", path) || crate::env_check::is_executable(debian_binary)
}

fn probe_response(port: u16, path: &str, size: u64, expected: &[u8]) -> Result<bool> {
    let mut command = Command::new("curl");
    command
        .args([
            "--disable",
            "--noproxy",
            "*",
            "--proto",
            "=http",
            "--silent",
            "--max-time",
            "2",
            "--write-out",
            "%{stderr}%{http_code}",
            "--",
        ])
        .arg(format!("http://127.0.0.1:{port}/{path}"))
        .stderr(Stdio::piped());
    let (status, (copied, digest, code)) = system::stream(
        &mut command,
        Duration::from_secs(4),
        move |stdout, stderr| {
            let mut hash = Sha256::new();
            let copied = io::copy(&mut stdout.take(size + 1), &mut hash)?;
            let mut code = Vec::new();
            if let Some(stderr) = stderr {
                stderr.take(4).read_to_end(&mut code)?;
            }
            Ok((copied, hash.finalize(), code))
        },
    )?;
    Ok(copied == size && status.success() && code == b"200" && &digest[..] == expected)
}
