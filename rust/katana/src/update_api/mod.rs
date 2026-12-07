//! Machine interface shared with the Bash update service.
mod config;
pub(crate) mod files;
mod git;
#[cfg(test)]
mod tests;
mod web;

use crate::install_klipper::{fail, Result};
use crate::json::Json;
use crate::system::{self, Cmd, Host, System};
use config::{Component, Paths};
use files::UpdateFiles;
use std::path::{Path, PathBuf};
use std::process::ExitCode;
use std::time::Duration;

const USAGE: &str = include_str!("usage.txt");
const MAX_JSON: usize = 1_000_000;
pub(super) fn strings(list: Vec<String>) -> Json {
    Json::Arr(list.into_iter().map(Json::str).collect())
}
fn old_bundle(p: &Path) -> PathBuf {
    let mut name = p.file_name().unwrap_or_default().to_owned();
    name.push(".old");
    p.with_file_name(name)
}
fn valid_name(s: &str) -> bool {
    s.len() <= 64
        && s.as_bytes().first().is_some_and(u8::is_ascii_alphanumeric)
        && s.bytes()
            .all(|b| b.is_ascii_alphanumeric() || b"_.-".contains(&b))
}
fn parse(args: &[String]) -> std::result::Result<(&str, Option<&str>), String> {
    let Some(sub) = args.first().map(String::as_str) else {
        return Err(USAGE.into());
    };
    if matches!(sub, "help" | "-h" | "--help") {
        return Ok(("help", None));
    }
    if !matches!(
        sub,
        "contract" | "status" | "upgrade" | "rollback" | "refresh"
    ) {
        return Err(format!("update-api: unknown subcommand '{sub}'\n{USAGE}"));
    }
    let name = match &args[1..] {
        [] => None,
        [sep, n] if sep == "--" => {
            if !valid_name(n) {
                return Err(format!("update-api: invalid component name '{n}'"));
            }
            Some(n.as_str())
        }
        _ => {
            return Err(format!(
                "update-api: usage: {sub} [-- NAME] (the name goes after --)"
            ))
        }
    };
    match (sub, name) {
        ("contract" | "status", Some(_)) => Err(format!("update-api: {sub} takes no name")),
        ("rollback", None) => Err("update-api: rollback needs a name: rollback -- NAME".into()),
        _ => Ok((sub, name)),
    }
}
pub fn command(args: &[String]) -> ExitCode {
    let (sub, name) = match parse(args) {
        Ok(v) => v,
        Err(e) => {
            eprintln!("{}", e.trim_end());
            return 2.into();
        }
    };
    match sub {
        "contract" => {
            println!("fluxraker-update/1");
            return ExitCode::SUCCESS;
        }
        "help" => {
            eprint!("{USAGE}");
            return ExitCode::SUCCESS;
        }
        _ => (),
    }
    let result = Paths::environment().and_then(|paths| execute(&Host::new(true), paths, sub, name));
    if system::interrupted() {
        return ((128 + system::cancellation_signal()) as u8).into();
    }
    match result {
        Ok(rc) => rc.into(),
        Err(e) => {
            eprintln!("update-api: {e}");
            1.into()
        }
    }
}

struct Api<'a> {
    system: &'a dyn System,
    fs: &'a dyn UpdateFiles,
    paths: Paths,
}
impl Api<'_> {
    fn state(&self, c: &Component, ext: &str) -> PathBuf {
        self.paths.state.join(format!("{}.{ext}", c.name))
    }
    fn text(&self, p: &Path, max: u64) -> Result<Option<String>> {
        self.fs
            .read(p, max)?
            .map(|s| Ok(String::from_utf8(s)?))
            .transpose()
    }
    fn record(&self, c: &Component, ext: &str) -> Result<String> {
        Ok(self.text(&self.state(c, ext), 65536)?.unwrap_or_default())
    }
    fn save(&self, c: &Component, ext: &str, value: &str) -> Result<()> {
        self.fs.write(&self.state(c, ext), value.as_bytes())
    }
    fn last_error(&self, c: &Component, msg: &str) -> Result<()> {
        if msg.is_empty() {
            let p = self.state(c, "status");
            if self.fs.kind(&p)?.is_some() {
                self.fs.remove(&p, false)?
            }
            Ok(())
        } else {
            self.save(c, "status", &format!("last_error={msg}\n"))
        }
    }
    fn acquire(&self) -> Result<Lock<'_>> {
        let p = self.paths.state.join("lock");
        let pid = std::process::id().to_string();
        let guard = || Lock {
            fs: self.fs,
            path: p.clone(),
            pid: pid.clone(),
        };
        if self.fs.link(&p, &pid)? {
            return Ok(guard());
        }
        let owner = self.fs.link_value(&p).map_err(|_| {
            format!(
                "lock {} is not a link created by update-api – check and remove it by hand",
                p.display()
            )
        })?;
        if self.fs.alive(lock_pid(&owner)?)? {
            return fail(format!("another update run is active (PID {owner}) – busy"));
        }
        let reclaim = self.paths.state.join("lock.reclaim");
        if !self.fs.link(&reclaim, &pid)? {
            let rpid = self.fs.link_value(&reclaim)?;
            if self.fs.alive(lock_pid(&rpid)?)? {
                return fail("another run is reclaiming a stale lock right now – busy");
            }
            if self.fs.age(&reclaim)? > 60 && self.fs.link_value(&reclaim)? == rpid {
                self.fs.remove(&reclaim, false)?;
                return fail(format!(
                    "stale reclaim mutex (PID {rpid}) removed – please run again"
                ));
            }
            return fail(format!(
                "reclaim mutex {} left by a finished run – try again in a minute",
                reclaim.display()
            ));
        }
        let _mutex = Lock {
            fs: self.fs,
            path: reclaim,
            pid: pid.clone(),
        };
        if self.fs.link_value(&p)? == owner && !self.fs.alive(lock_pid(&owner)?)? {
            self.fs.remove(&p, false)?;
            eprintln!("update-api: stale lock (PID {owner}) removed");
        }
        if self.fs.link(&p, &pid)? {
            Ok(guard())
        } else {
            fail(format!("could not acquire lock {}", p.display()))
        }
    }
    fn status(&self, components: &[Component]) -> Result<()> {
        for commits in [true, false] {
            let mut out = String::from("{\"version_info\":{");
            for (i, c) in components.iter().enumerate() {
                let entry = match c.get("type") {
                    "git_repo" => git::Probe::read(self, c)?.json(self, c, commits)?,
                    "web" => web::Probe::read(self, c)?.json(self, c)?,
                    kind => Json::Obj(vec![
                        ("configured_type", Json::str(kind)),
                        ("is_valid", Json::Bool(false)),
                        ("warnings", strings(vec!["unknown type".into()])),
                    ]),
                };
                if i > 0 {
                    out.push(',')
                }
                out.push_str(&Json::str(&c.name).render());
                out.push(':');
                out.push_str(&entry.compact());
                if out.len() > MAX_JSON {
                    break;
                }
            }
            out.push_str("}}");
            if out.len() <= MAX_JSON {
                println!("{out}");
                return Ok(());
            }
        }
        fail("status output larger than 1 MiB – too many components in update.conf?")
    }
    fn restart(&self, services: &mut [String]) -> Result<()> {
        if services.is_empty() {
            return Ok(());
        }
        let names = services.join(" ");
        if !self.has_program("systemctl") {
            println!("NOTE: no systemctl – restart these services by hand: {names}");
            return Ok(());
        }
        services.sort_by_key(|s| {
            matches!(s.as_str(), "klipper" | "klipper.service" | "fluxraker")
                || s.starts_with("fluxraker@")
        });
        println!("restarting services (without waiting): {names}");
        let cmd = Cmd::new("systemctl", Duration::from_secs(30))
            .args(["--no-ask-password", "--no-block", "restart"])
            .args(services.iter());
        if self.system.exec(&cmd, false)?.status.success() {
            return Ok(());
        }
        if self.has_program("sudo") {
            // Keep the command matched by service-specific sudoers rules.
            // systemctl only queues a local request. The host gives sudo its
            // own group and forwards TERM so sudo can cancel the request.
            let cmd = Cmd::new("sudo", Duration::from_secs(30))
                .args(["-n", "-k", "--", "systemctl", "--no-block", "restart"])
                .args(services.iter());
            if self.system.exec(&cmd, false)?.status.success() {
                return Ok(());
            }
        }
        fail(format!("could not restart services (polkit rule or passwordless sudo missing) – by hand: sudo systemctl restart {names}"))
    }
    fn has_program(&self, program: &str) -> bool {
        self.paths
            .search
            .iter()
            .any(|d| d.is_absolute() && self.fs.executable(&d.join(program)))
    }
}
fn lock_pid(value: &str) -> Result<i32> {
    value
        .parse::<i32>()
        .ok()
        .filter(|v| *v > 0 && v.to_string() == value)
        .ok_or_else(|| "invalid update lock PID – check by hand".into())
}
struct Lock<'a> {
    fs: &'a dyn UpdateFiles,
    path: PathBuf,
    pid: String,
}
impl Drop for Lock<'_> {
    fn drop(&mut self) {
        if self.fs.link_value(&self.path).is_ok_and(|v| v == self.pid) {
            if let Err(e) = self.fs.remove(&self.path, false) {
                eprintln!("update-api: cannot release {}: {e}", self.path.display())
            }
        }
    }
}
fn field<'a>(s: &'a str, key: &str) -> &'a str {
    s.lines()
        .filter_map(|line| line.split_once('='))
        .find(|(k, _)| *k == key)
        .map_or("", |(_, v)| v)
}

fn execute(system: &dyn System, paths: Paths, sub: &str, name: Option<&str>) -> Result<u8> {
    let api = Api {
        system,
        fs: system.update_files(),
        paths,
    };
    let mut list = config::components(&api)?;
    if let Some(n) = name {
        if !list.iter().any(|c| c.name == n) {
            eprintln!(
                "update-api: unknown component '{n}' (known: {})",
                list.iter()
                    .map(|c| c.name.as_str())
                    .collect::<Vec<_>>()
                    .join(" ")
            );
            return Ok(2);
        }
    }
    if sub == "status" {
        let _groups = system.monitor_update()?;
        api.status(&list)?;
        return Ok(0);
    }
    let _state = api.fs.lock_state(&api.paths.state)?;
    let _lock = api.acquire()?;
    // The monitor inherits the directory flock. No native run can reclaim
    // the PID lock while the previous run's child group is still exiting.
    let _groups = system.monitor_update()?;
    if sub == "upgrade" {
        list.sort_by_key(|c| c.name == "katana")
    }
    let mut services = Vec::new();
    let mut failed = false;
    let mut attempted = false;
    for c in list.iter().filter(|c| name.is_none_or(|n| c.name == n)) {
        system::check_cancelled()?;
        let result = match (sub, c.get("type")) {
            ("refresh", "git_repo") => git::refresh(&api, c).map(|_| false),
            ("refresh", "web") => web::refresh(&api, c).map(|_| false),
            ("refresh", _) => Ok(false),
            ("rollback", "git_repo") => git::rollback(&api, c),
            ("rollback", "web") => web::rollback(&api, c),
            ("upgrade", kind) => (|| {
                let reason = match kind {
                    "git_repo" => git::Probe::read(&api, c)?.reason,
                    "web" => web::upgrade_reason(&api, c)?,
                    _ => "unknown type".into(),
                };
                if !reason.is_empty() && name.is_none() {
                    println!("{}: skipped ({reason})", c.name);
                    return Ok(false);
                }
                attempted = true;
                match kind {
                    _ if !reason.is_empty() => fail(format!("{}: {reason}", c.name)),
                    "git_repo" => git::upgrade(&api, c),
                    "web" => web::upgrade(&api, c),
                    _ => unreachable!(),
                }
            })(),
            _ => fail(format!("{}: unknown type", c.name)),
        };
        if system::interrupted() {
            return fail("update cancelled");
        }
        match result {
            Ok(true) => {
                for service in c.get("service").split_whitespace() {
                    if !services.iter().any(|s| s == service) {
                        services.push(service.to_string())
                    }
                }
            }
            Ok(false) => (),
            Err(e) => {
                failed = true;
                if sub == "refresh" {
                    eprintln!("update-api: {e}")
                } else {
                    println!("ERROR: {e}")
                }
            }
        }
    }
    if sub == "refresh" {
        api.status(&list)?
    } else {
        if sub == "upgrade" && !attempted {
            println!("no upgradable component found")
        }
        if let Err(e) = api.restart(&mut services) {
            println!("ERROR: {e}");
            failed = true
        }
        match (sub, failed) {
            ("upgrade", true) => println!("upgrade: finished with errors – rollback per component: katanaos.sh update-api rollback -- NAME"),
            ("rollback", true) => println!("rollback: failed"),
            _ => println!("{sub}: done"),
        }
    }
    Ok(u8::from(failed))
}
