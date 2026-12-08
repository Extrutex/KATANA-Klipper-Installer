//! Verified release bundles and recovery of the Bash web-swap journal.
use super::{fail, field, files, strings, Api, Component, Result};
use crate::json::Json;
use crate::system::Cmd;
use rustix::fs::FileType;
use std::os::unix::ffi::OsStrExt;
use std::path::{Path, PathBuf};
use std::time::Duration;

pub(super) struct Probe {
    path: PathBuf,
    old: PathBuf,
    base: String,
    asset: String,
    version: String,
    rollback: String,
    pub reason: String,
    interrupted: bool,
}
#[derive(PartialEq)]
enum Recovery {
    Retry,
    RollbackComplete,
    UpgradePublished,
}

fn local_mirror(path: &str) -> Result<PathBuf> {
    let mut decoded = Vec::with_capacity(path.len());
    let mut bytes = path.bytes();
    while let Some(b) = bytes.next() {
        let value = match b {
            b'%' => {
                let mut digit = || {
                    bytes
                        .next()
                        .and_then(|b| char::from(b).to_digit(16))
                        .ok_or("invalid escape in file URL")
                };
                (digit()? * 16 + digit()?) as u8
            }
            b'?' | b'#' => return fail("expected a local mirror URL without query or fragment"),
            _ => b,
        };
        if value == 0 {
            return fail("invalid NUL in file URL");
        }
        decoded.push(value);
    }
    let path = Path::new(std::ffi::OsStr::from_bytes(&decoded));
    files::absolute(path)?;
    Ok(path.to_owned())
}

fn valid_id(id: &str) -> bool {
    id.split_once('-').is_some_and(|(dev, ino)| {
        [dev, ino]
            .iter()
            .all(|n| !n.is_empty() && n.bytes().all(|b| b.is_ascii_digit()))
    })
}
fn version(api: &Api, path: &Path) -> Result<String> {
    let s = api.text(&path.join(".version"), 4096)?.unwrap_or_default();
    let v = s.lines().next().unwrap_or("");
    Ok(if !v.is_empty()
        && v.len() <= 64
        && v.bytes()
            .all(|b| b.is_ascii_alphanumeric() || b".+-".contains(&b))
    {
        v
    } else {
        "?"
    }
    .into())
}
impl Probe {
    pub fn read(api: &Api, c: &Component) -> Result<Self> {
        let path = c.path(api, "path")?;
        let old = super::old_bundle(&path);
        let base = c.get("releases").trim_end_matches('/').to_string();
        let asset = c.get("asset").to_string();
        let mut p = Self {
            path,
            old,
            base,
            asset,
            version: "?".into(),
            rollback: "?".into(),
            reason: String::new(),
            interrupted: !api.record(c, "webswap")?.is_empty(),
        };
        if !p.safe_path(api)? {
            p.reason = format!("path not allowed: '{}'", p.path.display());
            return Ok(p);
        }
        let kind = api.fs.kind(&p.path)?;
        p.reason = match kind {
            Some(FileType::Symlink) => {
                format!("{} is a symbolic link – not managed", p.path.display())
            }
            None => {
                let mut msg = format!("{} is missing", p.path.display());
                if api.fs.managed_bundle(&p.old)? {
                    msg.push_str(&format!(
                        " (previous state is in {} – rollback restores it)",
                        p.old.display()
                    ))
                }
                msg
            }
            _ if !api.fs.managed_bundle(&p.path)? => format!(
                "{} is not a managed bundle (index.html + .version missing)",
                p.path.display()
            ),
            _ => String::new(),
        };
        if p.reason.is_empty() {
            if !p.valid_base() {
                p.reason = "releases must start with https:// or file://".into()
            } else if p.asset.is_empty()
                || p.asset.contains('/')
                || matches!(p.asset.as_str(), "." | "..")
            {
                p.reason = "asset is missing or contains '/'".into()
            }
        }
        if kind == Some(FileType::Directory) {
            p.version = version(api, &p.path)?
        }
        p.rollback = if api.fs.managed_bundle(&p.old)? {
            version(api, &p.old)?
        } else {
            p.version.clone()
        };
        Ok(p)
    }
    fn safe_path(&self, api: &Api) -> Result<bool> {
        if self.path.file_name().is_none() || api.paths.home.starts_with(&self.path) {
            return Ok(false);
        }
        for p in [&self.path, &self.old] {
            for protected in [&api.paths.state, &api.paths.conf]
                .into_iter()
                .chain(api.paths.root.as_ref())
            {
                if api.fs.overlaps(p, protected)? {
                    return Ok(false);
                }
            }
        }
        Ok(true)
    }
    fn valid_base(&self) -> bool {
        self.base.starts_with("https://") || self.base.starts_with("file:///")
    }
    pub fn json(&self, api: &Api, c: &Component) -> Result<Json> {
        let remote = api.record(c, "remote")?;
        let remote = field(&remote, "version");
        let status = api.record(c, "status")?;
        let err = field(&status, "last_error");
        let mut warnings = Vec::new();
        if self.interrupted {
            warnings.push("Rollback swap was interrupted – rollback cleans up".into())
        }
        for msg in [&self.reason, err] {
            if !msg.is_empty() {
                warnings.push(msg.to_string())
            }
        }
        let (owner, repo) = self
            .base
            .strip_prefix("https://github.com/")
            .and_then(|s| s.strip_suffix("/releases"))
            .and_then(|s| s.split_once('/'))
            .filter(|(o, r)| !o.is_empty() && !r.is_empty() && !r.contains('/'))
            .unwrap_or(("?", "?"));
        Ok(Json::Obj(vec![
            ("configured_type", Json::str("web")),
            ("channel", Json::str("stable")),
            ("is_valid", Json::Bool(self.reason.is_empty())),
            ("version", Json::str(&self.version)),
            (
                "remote_version",
                Json::str(if remote.is_empty() { "?" } else { remote }),
            ),
            ("rollback_version", Json::str(&self.rollback)),
            ("owner", Json::str(owner)),
            ("repo_name", Json::str(repo)),
            ("last_error", Json::str(err)),
            ("info_tags", Json::Arr(vec![])),
            ("anomalies", Json::Arr(vec![])),
            ("warnings", strings(warnings)),
        ]))
    }
    fn latest(&self, api: &Api) -> Result<String> {
        let tag = if let Some(local) = self.base.strip_prefix("file://") {
            let p = local_mirror(local)?.join("LATEST");
            api.text(&p, 4096)?
                .ok_or_else(|| format!("{} is missing", p.display()))?
                .lines()
                .next()
                .unwrap_or("")
                .into()
        } else {
            let cmd = Cmd::new("curl", Duration::from_secs(65))
                .args([
                    "--disable",
                    "--globoff",
                    "-fsSL",
                    "--proto",
                    "=https",
                    "--proto-redir",
                    "=https",
                    "--connect-timeout",
                    "20",
                    "--max-time",
                    "60",
                    "--max-filesize",
                    "8388608",
                    "-o",
                    "/dev/null",
                    "-w",
                    "%{url_effective}",
                    "--",
                ])
                .arg(format!("{}/latest", self.base))
                .strict_output(4096);
            let out = api.system.exec(&cmd, true)?;
            if !out.status.success() {
                return fail(format!(
                    "cannot retrieve the latest version from {}",
                    self.base
                ));
            }
            out.stdout.rsplit('/').next().unwrap_or("").to_string()
        };
        let digits = tag.strip_prefix('v').unwrap_or(&tag);
        if tag.len() > 64
            || !digits.as_bytes().first().is_some_and(u8::is_ascii_digit)
            || !digits
                .bytes()
                .all(|b| b.is_ascii_alphanumeric() || b".+-".contains(&b))
        {
            return fail(format!("unusable version tag '{tag}' from {}", self.base));
        }
        Ok(tag)
    }
    fn refresh(&self, api: &Api, c: &Component) -> Result<String> {
        if !self.valid_base() {
            return fail(format!("{}: invalid releases – skipped", c.name));
        }
        let tag = self.latest(api);
        let tag = match tag {
            Ok(tag) => tag,
            Err(e) => {
                api.last_error(c, &format!("fetch from {} failed", self.base))?;
                return Err(e);
            }
        };
        api.save(
            c,
            "remote",
            &format!("version={tag}\ntime={}\n", files::seconds()),
        )?;
        api.last_error(c, "")?;
        Ok(tag)
    }
    fn parent(&self) -> Result<&Path> {
        self.path
            .parent()
            .ok_or_else(|| "invalid bundle directory".into())
    }
    fn prefix(&self, op: &str) -> Result<String> {
        Ok(format!(
            ".{}.katana-{op}.",
            self.path
                .file_name()
                .and_then(|s| s.to_str())
                .ok_or("invalid bundle path")?
        ))
    }
    fn recover_upgrade(
        &self,
        api: &Api,
        c: &Component,
        swap: &Path,
        record: &str,
    ) -> Result<Recovery> {
        let fs = api.fs;
        if fs.kind(swap)? != Some(FileType::Directory) {
            return fail("upgrade swap directory is missing or changed");
        }
        let before = field(record, "before");
        let after = field(record, "after");
        let previous = field(record, "previous");
        let bundle = swap.join("bundle");
        let retained = swap.join("previous");
        let live = fs.identity(&self.path)?;
        let old = fs.identity(&self.old)?;
        let held = fs.identity(&bundle)?;
        let saved = fs.identity(&retained)?;
        if !valid_id(before)
            || !valid_id(after)
            || before == after
            || (!previous.is_empty()
                && (!valid_id(previous) || previous == before || previous == after))
        {
            return fail("invalid web upgrade journal");
        }
        let published = live.as_deref() == Some(after);
        if published {
            if saved.as_deref().unwrap_or("") != previous {
                return fail("previous rollback bundle changed – check by hand");
            }
            if old.is_none() && held.as_deref() == Some(before) {
                fs.move_new(&bundle, &self.old)?
            } else if old.as_deref() != Some(before) || held.is_some() {
                return fail("ambiguous published bundle – check by hand");
            }
        } else {
            let restore_live = live.is_none() && held.as_deref() == Some(before);
            if !restore_live && (live.as_deref() != Some(before) || held.is_some()) {
                return fail("ambiguous staged bundle – check by hand");
            }
            let restore_old =
                saved.is_some() && old.is_none() && saved.as_deref() == Some(previous);
            if !restore_old && (old.as_deref().unwrap_or("") != previous || saved.is_some()) {
                return fail("previous rollback bundle changed – check by hand");
            }
            if restore_live {
                fs.move_new(&bundle, &self.path)?;
            }
            if restore_old {
                fs.move_new(&retained, &self.old)?;
            }
        }
        fs.remove(&api.state(c, "webswap"), false)?;
        if published && saved.is_some() {
            println!(
                "previous rollback bundle retained in {}",
                retained.display()
            )
        } else {
            fs.remove(swap, true)?
        }
        Ok(if published {
            Recovery::UpgradePublished
        } else {
            Recovery::RollbackComplete
        })
    }
    fn recover(&self, api: &Api, c: &Component) -> Result<Recovery> {
        let record = api.record(c, "webswap")?;
        if record.is_empty() {
            return Ok(Recovery::Retry);
        }
        let swap = Path::new(field(&record, "swap"));
        let prefix = self.prefix("swap")?;
        if swap.parent() != Some(self.parent()?)
            || !swap
                .file_name()
                .and_then(|s| s.to_str())
                .and_then(|s| s.strip_prefix(&prefix))
                .is_some_and(|s| {
                    !s.is_empty() && s.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'-')
                })
        {
            return fail(format!(
                "{}: journal {} names a foreign path – check by hand",
                c.name,
                api.state(c, "webswap").display()
            ));
        }
        if field(&record, "operation") == "upgrade" {
            return self.recover_upgrade(api, c, swap, &record);
        }
        let bundle = swap.join("bundle");
        let before = record.lines().find_map(|s| s.strip_prefix("before="));
        let after = record.lines().find_map(|s| s.strip_prefix("after="));
        if before.is_some_and(|id| !valid_id(id) || after.is_none() || Some(id) == after)
            || after.is_some_and(|id| !valid_id(id))
        {
            return fail("invalid web rollback journal");
        }
        let fs = api.fs;
        let bundle_id = |p: &Path| -> Result<Option<String>> {
            let id = fs.identity(p)?;
            if id.is_some() && !api.fs.managed_bundle(p)? {
                return fail("journal contains an unmanaged bundle – check by hand");
            }
            Ok(id)
        };
        let live = bundle_id(&self.path)?;
        let old = bundle_id(&self.old)?;
        let held = bundle_id(&bundle)?;
        // A path-only journal with no held bundle looks identical before the
        // first rename and after the last. Leave that layout for inspection.
        if after.is_none() && held.is_none() {
            return fail("ambiguous path-only rollback journal – check by hand");
        }
        let original = |id: &str| before.is_none_or(|b| b == id) && after != Some(id);
        let target = |id: &str| after.is_none_or(|a| a == id);
        let finished = match (live.as_deref(), old.as_deref(), held.as_deref()) {
            (Some(l), Some(o), None) if original(l) && target(o) => false,
            (None, Some(o), Some(h)) if original(h) && target(o) => {
                fs.move_new(&bundle, &self.path)?;
                println!("{}: undid interrupted rollback", c.name);
                false
            }
            (Some(l), None, Some(h)) if target(l) && original(h) => {
                fs.move_new(&bundle, &self.old)?;
                println!("{}: completed interrupted rollback", c.name);
                true
            }
            (Some(l), Some(o), None) if target(l) && original(o) => true,
            _ => {
                return fail(format!(
                    "{}: ambiguous rollback layout – check by hand",
                    c.name
                ))
            }
        };
        // Keep a foreign/nonempty directory intact if recovery cannot finish.
        if api.fs.kind(swap)?.is_some() {
            api.fs.remove(swap, true)?
        }
        api.fs.remove(&api.state(c, "webswap"), false)?;
        Ok(if finished {
            Recovery::RollbackComplete
        } else {
            Recovery::Retry
        })
    }
}
pub(super) fn refresh(api: &Api, c: &Component) -> Result<()> {
    Probe::read(api, c)?.refresh(api, c).map(drop)
}

pub(super) fn upgrade_reason(api: &Api, c: &Component) -> Result<String> {
    let p = Probe::read(api, c)?;
    if p.interrupted && p.safe_path(api)? {
        Ok(String::new())
    } else {
        Ok(p.reason)
    }
}

fn activate(
    api: &Api,
    c: &Component,
    p: &Probe,
    stage: &files::Stage,
    payload: &files::Payload,
    before: &str,
    previous: Option<&str>,
) -> Result<()> {
    let fs = api.fs;
    if fs.identity(&p.path)?.as_deref() != Some(before)
        || fs.identity(&p.old)?.as_deref() != previous
    {
        return fail("bundle changed during download – upgrade refused");
    }
    stage.check_identity(fs.identity(&stage.path)?)?;
    let after = &payload.id;
    let swap = fs.private_dir(p.parent()?, &p.prefix("swap")?)?;
    let record = format!(
        "swap={}\noperation=upgrade\nbefore={before}\nafter={after}\nprevious={}\n",
        swap.display(),
        previous.unwrap_or("")
    );
    api.save(c, "webswap", &record)?;
    let publish = (|| -> Result<()> {
        fs.move_new(&p.path, &swap.join("bundle"))?;
        if previous.is_some() {
            fs.move_new(&p.old, &swap.join("previous"))?
        }
        fs.move_payload(stage, payload, &p.path, false)?;
        Ok(())
    })();
    if publish.is_ok() {
        if let Err(e) = fs.move_new(&swap.join("bundle"), &p.old) {
            fs.move_payload(stage, payload, &p.path, true)
                .map_err(|why| format!("swap failed: {e}; recovery journal retained: {why}"))?;
            p.recover_upgrade(api, c, &swap, &record)?;
            return fail(format!("swap failed, previous state restored: {e}"));
        }
    }
    p.recover_upgrade(api, c, &swap, &record)?;
    publish
}
pub(super) fn upgrade(api: &Api, c: &Component) -> Result<bool> {
    let mut p = Probe::read(api, c)?;
    let mut published = false;
    if p.interrupted && p.safe_path(api)? {
        published = p.recover(api, c)? == Recovery::UpgradePublished;
        p = Probe::read(api, c)?
    }
    let name = &c.name;
    if !p.reason.is_empty() {
        return fail(format!("{name}: {}", p.reason));
    }
    if api.fs.kind(&p.old)?.is_some() && !api.fs.managed_bundle(&p.old)? {
        return fail(format!(
            "{name}: {} exists but is not a managed bundle – refused",
            p.old.display()
        ));
    }
    api.fs.writable_dir(p.parent()?)?;
    let before = api.fs.identity(&p.path)?.ok_or("live bundle is missing")?;
    let previous = api.fs.identity(&p.old)?;
    println!("{name}: fetching from {}", p.base);
    let tag = p.refresh(api, c)?;
    if tag == p.version {
        println!("{name}: already up to date ({tag})");
        return Ok(published);
    }
    let stage = api.fs.private_dir(p.parent()?, &p.prefix("stage")?)?;
    let held = api.fs.open_stage(&stage)?;
    let result = (|| -> Result<()> {
        // An asset is one URL path segment, including when its name contains
        // a space, percent sign or URL delimiter.
        let mut asset = String::new();
        for b in p.asset.bytes() {
            if b.is_ascii_alphanumeric() || b"-_.~".contains(&b) {
                asset.push(char::from(b));
            } else {
                use std::fmt::Write;
                write!(asset, "%{b:02X}")?;
            }
        }
        let url = format!("{}/download/{tag}/{asset}", p.base);
        println!("{name}: downloading {url}");
        let payload = api
            .fs
            .prepare_bundle(&held, &url, &tag, api.system.update_download())?;
        crate::system::check_cancelled()?;
        println!("{name}: {} → {tag}", p.version);
        activate(api, c, &p, &held, &payload, &before, previous.as_deref())
    })();
    api.fs.clear_stage(&held)?;
    result?;
    println!(
        "{name}: updated to {tag} (previous state in {})",
        p.old.display()
    );
    Ok(true)
}
pub(super) fn rollback(api: &Api, c: &Component) -> Result<bool> {
    let mut p = Probe::read(api, c)?;
    let name = &c.name;
    if !p.safe_path(api)? {
        return fail(format!("{name}: {}", p.reason));
    }
    if p.interrupted {
        if p.recover(api, c)? == Recovery::RollbackComplete {
            println!("{name}: rollback complete ({})", version(api, &p.path)?);
            return Ok(true);
        }
        p = Probe::read(api, c)?;
    }
    if !api.fs.managed_bundle(&p.old)? {
        return fail(format!(
            "{name}: no previous state ({} is missing)",
            p.old.display()
        ));
    }
    if api.fs.kind(&p.path)?.is_none() {
        api.fs.move_new(&p.old, &p.path)?;
        println!(
            "{name}: undid interrupted swap ({})",
            version(api, &p.path)?
        );
        return Ok(true);
    }
    if !api.fs.managed_bundle(&p.path)? {
        return fail(format!(
            "{name}: {} is not a managed bundle – refused",
            p.path.display()
        ));
    }
    let before = api.fs.identity(&p.path)?.ok_or("live bundle disappeared")?;
    let after = api
        .fs
        .identity(&p.old)?
        .ok_or("previous bundle disappeared")?;
    let swap = api.fs.private_dir(p.parent()?, &p.prefix("swap")?)?;
    api.save(
        c,
        "webswap",
        &format!("swap={}\nbefore={before}\nafter={after}\n", swap.display()),
    )?;
    println!("{name}: {} → {} (rollback)", p.version, p.rollback);
    api.fs.move_new(&p.path, &swap.join("bundle"))?;
    if let Err(e) = api.fs.move_new(&p.old, &p.path) {
        p.recover(api, c)?;
        return fail(format!("{name}: rollback failed, nothing changed: {e}"));
    }
    p.recover(api, c)?;
    println!(
        "{name}: rollback complete ({}, the replaced state {} is in {})",
        p.rollback,
        p.version,
        p.old.display()
    );
    Ok(true)
}
