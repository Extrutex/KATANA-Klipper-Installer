//! Host-Vorabprüfung – Rust-Port von `katana_core/env_check.py` (Vertrag: JSON auf stdout).
//! Dieses Modul meldet nur; es installiert nie etwas. Der Aufrufer entscheidet.

use crate::report::{Check, Report};
use crate::system::{Cmd, Host, System};
use std::net::{SocketAddr, TcpStream, ToSocketAddrs};
use std::path::Path;

use std::time::{Duration, Instant};

pub const REQUIRED_BINARIES: &[&str] = &[
    "git",
    "curl",
    "wget",
    "python3",
    "virtualenv",
    "dfu-util",
    "rsync",
    "make",
    "gcc",
];
pub const REQUIRED_APT_PACKAGES: &[&str] = &["python3-serial", "python3-can"];
pub const MIN_DISK_GB: f64 = 2.0;
pub const CONNECTIVITY_HOSTS: &[(&str, u16)] = &[("github.com", 443), ("raspberrypi.com", 443)];
const CONNECT_TIMEOUT: Duration = Duration::from_secs(3);

extern "C" {
    fn geteuid() -> u32;
}

pub fn check_not_root(euid: u32) -> Check {
    let ok = euid != 0;
    let detail = if ok {
        format!("euid={euid}")
    } else {
        "running as root is forbidden".into()
    };
    Check::new("not_root", ok, !ok, detail)
}

/// Debian-Familie. Nicht fatal: KATANA warnt, läuft aber weiter.
pub fn check_os(content: Result<String, String>) -> Check {
    match content {
        Err(e) => Check::new(
            "os",
            false,
            false,
            format!("cannot read /etc/os-release: {e}"),
        ),
        Ok(text) => {
            let (id, id_like) = parse_os_release(&text);
            let ok = id == "debian"
                || id == "raspbian"
                || id_like.split_whitespace().any(|w| w == "debian");
            let show = |s: &str| {
                if s.is_empty() {
                    "?".to_string()
                } else {
                    s.to_string()
                }
            };
            Check::new(
                "os",
                ok,
                false,
                format!("ID={} ID_LIKE={}", show(&id), show(&id_like)),
            )
        }
    }
}

pub fn parse_os_release(text: &str) -> (String, String) {
    let mut id = String::new();
    let mut id_like = String::new();
    for line in text.lines() {
        if let Some((k, v)) = line.split_once('=') {
            let v = v.trim().trim_matches('"').to_string();
            match k {
                "ID" => id = v,
                "ID_LIKE" => id_like = v,
                _ => {}
            }
        }
    }
    (id, id_like)
}

/// Freier Platz in GB aus der Ausgabe von `df -Pk <pfad>`.
pub fn parse_df_free_gb(output: &str) -> Option<f64> {
    let line = output.lines().nth(1)?;
    let avail_kb: f64 = line.split_whitespace().nth(3)?.parse().ok()?;
    Some(avail_kb / (1024.0 * 1024.0))
}

pub fn check_disk_space(df_output: Result<String, String>, min_gb: f64) -> Check {
    match df_output.ok().and_then(|o| parse_df_free_gb(&o)) {
        None => Check::new(
            "disk_space",
            false,
            true,
            "cannot determine free disk space".into(),
        ),
        Some(free) => {
            let ok = free >= min_gb;
            Check::new(
                "disk_space",
                ok,
                !ok,
                format!("{free:.1} GB free (need >= {min_gb} GB)"),
            )
        }
    }
}

pub fn check_connectivity(
    hosts: &[(&str, u16)],
    connect: &dyn Fn(&str, u16) -> Result<(), String>,
) -> Check {
    let mut errors = Vec::new();
    for (host, port) in hosts {
        match connect(host, *port) {
            Ok(()) => {
                return Check::new(
                    "connectivity",
                    true,
                    false,
                    format!("reached {host}:{port}"),
                )
            }
            Err(e) => errors.push(format!("{host}:{port} -> {e}")),
        }
    }
    let detail = if errors.is_empty() {
        "no hosts configured".to_string()
    } else {
        errors.join("; ")
    };
    Check::new("connectivity", false, true, detail)
}

fn connect_addresses(
    addresses: &[SocketAddr],
    deadline: Instant,
    now: impl Fn() -> Instant,
    mut connect: impl FnMut(&SocketAddr, Duration) -> std::io::Result<()>,
) -> Result<(), String> {
    let mut last = String::from("no address");
    for (index, addr) in addresses.iter().enumerate() {
        let remaining = deadline.saturating_duration_since(now());
        let attempts = u32::try_from(addresses.len() - index).unwrap_or(u32::MAX);
        let timeout = remaining / attempts;
        if timeout.is_zero() {
            return Err("connectivity probe timed out".into());
        }
        match connect(addr, timeout) {
            Ok(()) => return Ok(()),
            Err(e) => last = e.to_string(),
        }
    }
    Err(last)
}

fn tcp_connect(host: &str, port: u16) -> Result<(), String> {
    // The resolver itself has no portable deadline. Bound the total wait,
    // including DNS and every address, before trying the next host.
    if crate::system::interrupted() {
        return Err("connectivity probe cancelled".into());
    }
    let host = host.to_owned();
    let (send, receive) = std::sync::mpsc::sync_channel(1);
    let deadline = std::time::Instant::now() + CONNECT_TIMEOUT;
    std::thread::spawn(move || {
        let result = (|| {
            let addrs = (host.as_str(), port)
                .to_socket_addrs()
                .map_err(|e| e.to_string())?;
            connect_addresses(
                &addrs.collect::<Vec<_>>(),
                deadline,
                Instant::now,
                |addr, timeout| TcpStream::connect_timeout(addr, timeout).map(drop),
            )
        })();
        let _ = send.send(result);
    });
    receive
        .recv_timeout(deadline.saturating_duration_since(Instant::now()))
        .map_err(|e| e.to_string())?
}

/// Nicht fatal: ungesyncte Uhr bricht SSL/APT, `timedatectl` kann aber fehlen.
pub fn check_time_sync(output: Result<String, String>) -> Check {
    match output {
        Err(e) => Check::new(
            "time_sync",
            false,
            false,
            format!("timedatectl unavailable: {e}"),
        ),
        Ok(out) => {
            let synced = out.trim() == "yes";
            let detail = if synced {
                "NTP synchronized"
            } else {
                "clock NOT synchronized"
            };
            Check::new("time_sync", synced, false, detail.into())
        }
    }
}

pub fn find_in_path(name: &str, path_var: &str) -> bool {
    std::env::split_paths(path_var).any(|dir| {
        let candidate = dir.join(name);
        is_executable(&candidate)
    })
}

#[cfg(unix)]
pub(crate) fn is_executable(p: &Path) -> bool {
    use std::os::unix::fs::PermissionsExt;
    p.metadata()
        .map(|m| m.is_file() && m.permissions().mode() & 0o111 != 0)
        .unwrap_or(false)
}

pub fn check_binaries(required: &[&str], present: &dyn Fn(&str) -> bool) -> Check {
    let missing: Vec<String> = required
        .iter()
        .filter(|b| !present(b))
        .map(|b| b.to_string())
        .collect();
    let detail = if missing.is_empty() {
        "all present".to_string()
    } else {
        format!("missing: {}", missing.join(", "))
    };
    let mut c = Check::new("binaries", missing.is_empty(), false, detail);
    c.missing = Some(missing);
    c
}

/// Ergebnis eines Prozessaufrufs: (Exit-Status ok, stdout) oder Fehlertext, falls nicht startbar.
pub type CmdResult = Result<(bool, String), String>;

/// `status`: Ausgabe von `dpkg-query -W -f=${Status}` je Paket; `Err` = dpkg-query fehlt.
pub fn check_apt_packages(required: &[&str], status: &dyn Fn(&str) -> CmdResult) -> Check {
    let mut missing = Vec::new();
    for pkg in required {
        match status(pkg) {
            Err(_) => {
                let mut c = Check::new(
                    "apt_packages",
                    false,
                    false,
                    "dpkg-query unavailable (non-Debian host?)".into(),
                );
                c.missing = Some(required.iter().map(|s| s.to_string()).collect());
                return c;
            }
            Ok((success, text)) => {
                if !success || !text.contains("install ok installed") {
                    missing.push(pkg.to_string());
                }
            }
        }
    }
    let detail = if missing.is_empty() {
        "all installed".to_string()
    } else {
        format!("missing: {}", missing.join(", "))
    };
    let mut c = Check::new("apt_packages", missing.is_empty(), false, detail);
    c.missing = Some(missing);
    c
}

fn run(cmd: &str, args: &[&str]) -> CmdResult {
    if crate::system::interrupted() {
        return Err("environment check cancelled".into());
    }
    let out = Host::new(true)
        .exec(
            &Cmd::new(cmd, Duration::from_secs(10)).args(args.iter().copied()),
            true,
        )
        .map_err(|e| e.to_string())?;
    Ok((out.status.success(), out.stdout))
}

pub fn run_all() -> Report {
    let path_var = std::env::var("PATH").unwrap_or_default();
    // SAFETY: geteuid() hat keine Vorbedingungen und kann nicht fehlschlagen.
    let euid = unsafe { geteuid() };
    let checks = vec![
        check_not_root(euid),
        check_os(std::fs::read_to_string("/etc/os-release").map_err(|e| e.to_string())),
        check_disk_space(
            run("df", &["-Pk", "/"])
                .and_then(|(ok, o)| if ok { Ok(o) } else { Err("df failed".into()) }),
            MIN_DISK_GB,
        ),
        check_connectivity(CONNECTIVITY_HOSTS, &tcp_connect),
        check_time_sync(
            run("timedatectl", &["show", "-p", "NTPSynchronized", "--value"]).and_then(
                |(ok, output)| {
                    if ok {
                        Ok(output)
                    } else {
                        Err("timedatectl failed".into())
                    }
                },
            ),
        ),
        check_binaries(REQUIRED_BINARIES, &|b| find_in_path(b, &path_var)),
        check_apt_packages(REQUIRED_APT_PACKAGES, &|p| {
            run("dpkg-query", &["-W", "-f=${Status}", p])
        }),
    ];
    Report { checks }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn slow_first_address_leaves_time_for_reachable_alternate_after_dns() {
        let start = Instant::now();
        let clock = std::cell::Cell::new(start + Duration::from_secs(1));
        let addresses = [
            "[::1]:443".parse().unwrap(),
            "127.0.0.1:443".parse().unwrap(),
        ];
        let mut calls = Vec::new();
        let deadline = start + CONNECT_TIMEOUT;
        connect_addresses(
            &addresses,
            deadline,
            || clock.get(),
            |addr, timeout| {
                calls.push((*addr, timeout));
                assert!(clock.get() + timeout <= deadline);
                if *addr == addresses[0] {
                    clock.set(clock.get() + timeout);
                    return Err(std::io::ErrorKind::TimedOut.into());
                }
                Ok(())
            },
        )
        .unwrap();
        assert_eq!(
            calls,
            [
                (addresses[0], Duration::from_secs(1)),
                (addresses[1], Duration::from_secs(1))
            ]
        );
    }

    #[test]
    fn root_is_fatal_and_normal_user_is_ok() {
        let root = check_not_root(0);
        assert!(!root.ok && root.fatal);
        let user = check_not_root(1000);
        assert!(user.ok && !user.fatal);
        assert_eq!(user.detail, "euid=1000");
    }

    #[test]
    fn os_accepts_debian_raspbian_and_debian_like() {
        assert!(check_os(Ok("ID=raspbian\n".into())).ok);
        assert!(check_os(Ok("ID=debian\n".into())).ok);
        assert!(check_os(Ok("ID=ubuntu\nID_LIKE=\"debian\"\n".into())).ok);
        let arch = check_os(Ok("ID=arch\n".into()));
        assert!(!arch.ok && !arch.fatal);
    }

    #[test]
    fn os_missing_file_is_a_warning_not_fatal() {
        let c = check_os(Err("No such file".into()));
        assert!(!c.ok && !c.fatal);
    }

    #[test]
    fn os_id_like_matches_whole_words_only() {
        assert!(!check_os(Ok("ID=x\nID_LIKE=\"notdebian\"\n".into())).ok);
    }

    #[test]
    fn df_parsing_and_threshold() {
        let out = "Filesystem 1024-blocks Used Available Capacity Mounted on\n/dev/root 30000000 10000000 5242880 66% /\n";
        let gb = parse_df_free_gb(out).unwrap();
        assert!((gb - 5.0).abs() < 1e-9);
        assert!(check_disk_space(Ok(out.into()), 2.0).ok);
        let low = "h\n/dev/root 1 1 1048576 1% /\n";
        let c = check_disk_space(Ok(low.into()), 2.0);
        assert!(!c.ok && c.fatal);
    }

    #[test]
    fn df_garbage_is_fatal() {
        assert!(check_disk_space(Ok("nonsense".into()), 2.0).fatal);
        assert!(check_disk_space(Err("x".into()), 2.0).fatal);
    }

    #[test]
    fn connectivity_one_success_is_enough() {
        let c = check_connectivity(&[("a", 1), ("b", 2)], &|h, _| {
            if h == "b" {
                Ok(())
            } else {
                Err("down".into())
            }
        });
        assert!(c.ok);
        assert_eq!(c.detail, "reached b:2");
    }

    #[test]
    fn connectivity_all_failing_is_fatal_with_every_error() {
        let c = check_connectivity(&[("a", 1), ("b", 2)], &|_, _| Err("down".into()));
        assert!(!c.ok && c.fatal);
        assert_eq!(c.detail, "a:1 -> down; b:2 -> down");
        let none = check_connectivity(&[], &|_, _| Ok(()));
        assert!(none.fatal);
        assert_eq!(none.detail, "no hosts configured");
    }

    #[test]
    fn time_sync_is_never_fatal() {
        assert!(check_time_sync(Ok("yes\n".into())).ok);
        let no = check_time_sync(Ok("no\n".into()));
        assert!(!no.ok && !no.fatal);
        assert!(!check_time_sync(Err("not found".into())).fatal);
    }

    #[test]
    fn binaries_report_missing_names() {
        let c = check_binaries(&["git", "gcc", "dfu-util"], &|b| b == "git");
        assert!(!c.ok && !c.fatal);
        assert_eq!(c.missing.unwrap(), vec!["gcc", "dfu-util"]);
    }

    #[test]
    fn find_in_path_requires_an_executable_file() {
        assert!(find_in_path("sh", "/bin:/usr/bin"));
        assert!(!find_in_path("katana-does-not-exist", "/bin:/usr/bin"));
        assert!(!find_in_path("sh", ""));
    }

    #[test]
    fn apt_packages_detect_missing_and_unavailable_dpkg() {
        let c = check_apt_packages(&["a", "b"], &|p| {
            if p == "a" {
                Ok((true, "install ok installed".into()))
            } else {
                Ok((false, String::new()))
            }
        });
        assert!(!c.ok && !c.fatal);
        assert_eq!(c.missing.unwrap(), vec!["b"]);
        let half = check_apt_packages(&["a"], &|_| Ok((true, "deinstall ok config-files".into())));
        assert!(!half.ok);
        let none = check_apt_packages(&["a", "b"], &|_| Err("not found".into()));
        assert!(!none.ok && !none.fatal);
        assert_eq!(none.missing.unwrap(), vec!["a", "b"]);
    }

    #[test]
    fn report_ready_only_without_fatal_checks() {
        let r = Report {
            checks: vec![check_not_root(1000), check_os(Ok("ID=arch".into()))],
        };
        assert!(r.ready());
        let r = Report {
            checks: vec![check_not_root(0)],
        };
        assert!(!r.ready());
        assert_eq!(r.fatal_checks(), vec!["not_root"]);
        assert!(r.render_text().ends_with("FATAL: not_root\n"));
        assert!(r.to_json().render().contains("\"ready\": false"));
    }
}
