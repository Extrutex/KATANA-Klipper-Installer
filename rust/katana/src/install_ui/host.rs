//! Privileged operations use fixed programs and individual arguments. The
//! bundle and its checksum are always handled by the invoking user.
use super::{fail, Result};
use sha2::{Digest, Sha256};
#[cfg(any(test, not(target_os = "macos")))]
use std::ffi::OsStr;
use std::fs::{File, Metadata};
use std::io::{self, Read, Write};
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
    fn verify_site(&self, port: u16, index: &Path, nonce: &str) -> Result<()>;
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

    fn verify_site(&self, port: u16, index: &Path, nonce: &str) -> Result<()> {
        let mut hash = Sha256::new();
        let size = io::copy(&mut File::open(index)?, &mut hash)?;
        let expected = hash.finalize();
        let marker = Sha256::digest(nonce.as_bytes());
        // nginx reload is asynchronous. Give new workers time to accept requests.
        for attempt in 0..5 {
            if attempt > 0 {
                std::thread::sleep(Duration::from_millis(250));
            }
            if probe_response(port, "index.html", size, &expected)?
                && probe_response(port, ".katana-install", nonce.len() as u64, &marker)?
            {
                return Ok(());
            }
        }
        fail(format!(
            "nginx did not serve the expected index.html on port {port} with the new configuration"
        ))
    }

    fn run(&self, program: &str, args: &[&Path], input: Option<&[u8]>) -> Result<()> {
        let mut cmd = Command::new("sudo");
        if self.noninteractive {
            cmd.arg("-n");
        }
        let mut child = cmd
            .arg("--")
            .arg(program)
            .args(args)
            .stdin(if input.is_some() {
                Stdio::piped()
            } else {
                Stdio::null()
            })
            .stdout(Stdio::null())
            .spawn()?;
        let sent = match input {
            Some(data) => child
                .stdin
                .take()
                .ok_or("missing child stdin")?
                .write_all(data),
            None => Ok(()),
        };
        let status = child.wait()?;
        if !status.success() {
            return fail(format!(
                "{program} {} failed ({status})",
                args.first()
                    .map_or_else(String::new, |p| p.display().to_string())
            ));
        }
        sent?;
        Ok(())
    }

    fn service_state(&self) -> Result<ServiceState> {
        let out = Command::new("systemctl")
            .args([
                "show",
                "--property=ActiveState",
                "--property=UnitFileState",
                "nginx",
            ])
            .stdin(Stdio::null())
            .output()?;
        if !out.status.success() {
            return fail("cannot query nginx service state");
        }
        let text = std::str::from_utf8(&out.stdout)?;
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
        let output = Command::new("dpkg-query")
            .args(["-W", "-f=${Conffiles}\n", "nginx-common"])
            .stdin(Stdio::null())
            .output()
            .ok()?;
        if !output.status.success() {
            return None;
        }
        String::from_utf8(output.stdout)
            .ok()?
            .lines()
            .find_map(|line| {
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
    crate::env_check::is_executable(debian_binary) || crate::env_check::find_in_path("nginx", path)
}

fn probe_response(port: u16, path: &str, size: u64, expected: &[u8]) -> Result<bool> {
    let mut child = Command::new("curl")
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
        .stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .spawn()?;
    // Stream at most one byte beyond the expected body size.
    let mut hash = Sha256::new();
    let copied = io::copy(
        &mut child
            .stdout
            .take()
            .ok_or("missing probe stdout")?
            .take(size + 1),
        &mut hash,
    );
    let status = child.wait_with_output()?;
    Ok(copied? == size
        && status.status.success()
        && status.stderr == b"200"
        && &hash.finalize()[..] == expected)
}
