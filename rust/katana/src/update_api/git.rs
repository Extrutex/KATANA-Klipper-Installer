//! Git worktree inspection and the shared rollback-point format.
use super::{fail, field, files, strings, Api, Component, Result};
use crate::json::Json;
use crate::system::{self, Cmd, Output};
use std::collections::BTreeSet;
use std::path::{Path, PathBuf};
use std::time::Duration;

struct Repo<'a> {
    api: &'a Api<'a>,
    dir: PathBuf,
}
impl Repo<'_> {
    fn command(&self, args: &[&str]) -> Cmd {
        let cmd = Cmd::new(
            "git",
            Duration::from_secs(if args.first() == Some(&"fetch") {
                600
            } else {
                60
            }),
        )
        .args([
            "--no-optional-locks",
            "-c",
            "maintenance.auto=false",
            "-c",
            "gc.auto=0",
            "-C",
        ])
        .arg(&self.dir)
        .args(args.iter().copied())
        .env("GIT_TERMINAL_PROMPT", "0")
        .env("GIT_NO_LAZY_FETCH", "1")
        .env("GIT_PAGER", "cat");
        let cmd = if std::env::var_os("GIT_SSH_COMMAND").is_none_or(|s| s.is_empty()) {
            cmd.env(
                "GIT_SSH_COMMAND",
                "ssh -o BatchMode=yes -o ConnectTimeout=20",
            )
        } else {
            cmd
        };
        if args.first() == Some(&"fetch") {
            cmd.diagnostic()
        } else {
            cmd.env("GIT_ALLOW_PROTOCOL", "")
        }
    }
    fn exec(&self, args: &[&str], limit: u64) -> Result<Output> {
        self.api
            .system
            .exec(&self.command(args).strict_output(limit), true)
    }
    fn output(&self, args: &[&str]) -> Result<String> {
        let out = self.exec(args, 1 << 20)?;
        if !out.status.success() {
            return fail(format!("git {} failed ({})", args[0], out.status));
        }
        Ok(out.stdout.trim_end_matches('\n').to_string())
    }
    fn optional(&self, args: &[&str], missing: &[i32]) -> Result<Option<String>> {
        let out = self.exec(args, 65536)?;
        if out.status.success() {
            Ok(Some(out.stdout.trim_end_matches('\n').to_string()))
        } else if out.status.code().is_some_and(|c| missing.contains(&c)) {
            Ok(None)
        } else {
            fail(format!("git {} failed ({})", args[0], out.status))
        }
    }
    fn desc(&self, rev: &str) -> Result<String> {
        if rev.is_empty() {
            Ok("?".into())
        } else {
            self.output(&["describe", "--always", "--tags", "--long", rev])
        }
    }
}
fn hash(s: &str) -> bool {
    matches!(s.len(), 40 | 64) && s.bytes().all(|b| b.is_ascii_hexdigit())
}
fn clean_url(s: &str) -> String {
    if let Some((proto, rest)) = s.split_once("://") {
        let (auth, path) = rest.split_once('/').unwrap_or((rest, ""));
        if let Some((_, host)) = auth.rsplit_once('@') {
            return format!("{proto}://{host}/{path}");
        }
    }
    s.to_string()
}
#[derive(Default)]
pub(super) struct Probe {
    path: PathBuf,
    git_dir: PathBuf,
    head: String,
    branch: String,
    remote: String,
    url: String,
    upstream: String,
    behind: u64,
    dirty: bool,
    corrupt: bool,
    detached: bool,
    pub reason: String,
    warnings: Vec<String>,
}
impl Probe {
    fn invalid(&mut self, s: impl Into<String>) {
        self.reason = s.into();
        self.warnings.push(self.reason.clone());
    }
    fn empty() -> Self {
        Self {
            branch: "?".into(),
            remote: "?".into(),
            url: "?".into(),
            ..Default::default()
        }
    }
    pub fn read(api: &Api, c: &Component) -> Result<Self> {
        let mut p = Self::empty();
        p.inspect(api, c)?;
        Ok(p)
    }
    pub fn status(api: &Api, c: &Component, with_commits: bool) -> Result<Json> {
        let mut p = Self::empty();
        if let Err(e) = p.inspect(api, c) {
            p.invalid(e.to_string());
        }
        let rollback = api.record(c, "rollback")?;
        let status = api.record(c, "status")?;
        match p.json(api, c, with_commits, &rollback, &status) {
            Ok(entry) => Ok(entry),
            Err(e) => {
                let mut unavailable = Self::empty();
                unavailable.invalid(e.to_string());
                unavailable.json(api, c, false, &rollback, &status)
            }
        }
    }
    fn inspect(&mut self, api: &Api, c: &Component) -> Result<()> {
        let path = c.path(api, "path")?;
        let p = self;
        if path.as_os_str().is_empty()
            || !matches!(
                api.fs.kind(&path)?,
                Some(rustix::fs::FileType::Directory | rustix::fs::FileType::Symlink)
            )
        {
            p.invalid(format!(
                "directory {} is missing",
                path.to_str().filter(|s| !s.is_empty()).unwrap_or("?")
            ));
            return Ok(());
        }
        p.path = api.fs.git_path(&path)?;
        let r = p.repo(api);
        if r.optional(&["rev-parse", "--show-toplevel"], &[128])?
            .as_deref()
            .map(Path::new)
            != Some(&p.path)
        {
            p.invalid(format!("{} is not a git repository", path.display()));
            return Ok(());
        }
        let Some(head) =
            r.optional(&["rev-parse", "-q", "--verify", "HEAD^{commit}"], &[1, 128])?
        else {
            p.corrupt = true;
            p.invalid("HEAD is not readable (repository corrupt?)");
            return Ok(());
        };
        if !hash(&head) {
            return fail("invalid git HEAD");
        }
        p.head = head;
        if let Some(branch) = r.optional(&["symbolic-ref", "-q", "--short", "HEAD"], &[1])? {
            p.remote = r
                .optional(
                    &["config", "--get", &format!("branch.{branch}.remote")],
                    &[1],
                )?
                .unwrap_or_else(|| "?".into());
            p.branch = branch;
            if p.remote != "?" {
                p.url = clean_url(
                    &r.optional(
                        &["config", "--get", &format!("remote.{}.url", p.remote)],
                        &[1],
                    )?
                    .unwrap_or_else(|| "?".into()),
                )
            }
            if let Some(upstream) = r.optional(
                &["rev-parse", "-q", "--verify", "@{upstream}^{commit}"],
                &[1, 128],
            )? {
                if !hash(&upstream) {
                    return fail("invalid git upstream");
                }
                p.behind = r
                    .output(&["rev-list", "--count", &format!("HEAD..{upstream}")])?
                    .parse()?;
                let ahead: u64 = r
                    .output(&["rev-list", "--count", &format!("{upstream}..HEAD")])?
                    .parse()?;
                if ahead > 0 {
                    p.warnings.push(format!("{ahead} local commits that do not exist upstream – fast-forward not possible"))
                }
                p.upstream = upstream;
            } else {
                p.warnings
                    .push(format!("Branch {} has no upstream branch", p.branch))
            }
        } else {
            p.detached = true;
            p.warnings
                .push("No branch checked out (detached HEAD)".into())
        }
        p.dirty = !r
            .output(&["status", "--porcelain", "--untracked-files=no"])
            .map_err(|_| format!("cannot inspect tracked files in {}", path.display()))?
            .is_empty();
        if p.dirty {
            p.warnings.push("Local changes to tracked files".into())
        }
        p.git_dir = PathBuf::from(r.output(&["rev-parse", "--absolute-git-dir"])?);
        if api.fs.kind(&p.git_dir.join("index.lock"))?.is_some() {
            p.warnings
                .push("git lock index.lock present (interrupted run?)".into())
        }
        if c.yes("needs_build") && c.get("build").is_empty() {
            p.invalid("no build step configured (build = … in update.conf) – upgrade blocked");
            return Ok(());
        }
        if p.upstream.is_empty() {
            p.reason = "no branch with an upstream checked out".into()
        }
        Ok(())
    }
    fn repo<'a>(&self, api: &'a Api) -> Repo<'a> {
        Repo {
            api,
            dir: self.path.clone(),
        }
    }
    fn json(
        mut self,
        api: &Api,
        c: &Component,
        with_commits: bool,
        rollback_record: &str,
        status: &str,
    ) -> Result<Json> {
        let r = self.repo(api);
        let version = r.desc(&self.head)?;
        let remote = if self.upstream.is_empty() {
            version.clone()
        } else {
            r.desc(&self.upstream)?
        };
        let commit = field(rollback_record, "commit");
        let rollback = if hash(commit)
            && !self.head.is_empty()
            && r.optional(
                &["cat-file", "-e", &format!("{commit}^{{commit}}")],
                &[1, 128],
            )?
            .is_some()
        {
            r.desc(commit)?
        } else {
            version.clone()
        };
        let mut commits = Vec::new();
        if with_commits && self.behind > 0 {
            let cmd = r
                .command(&[
                    "log",
                    "-n",
                    "30",
                    "--format=%H%x00%an%x00%ct%x00%s",
                    &format!("HEAD..{}", self.upstream),
                ])
                .optional_display_output(1 << 20);
            let log = api.system.exec(&cmd, true)?;
            if !log.status.success() {
                return fail(format!("git log failed ({})", log.status));
            }
            for line in log.stdout.lines() {
                let mut cols = line.splitn(4, '\0');
                let sha = cols.next().unwrap_or("");
                let author = cols.next().ok_or("invalid git log")?;
                let date = cols.next().ok_or("invalid git log")?;
                let subject = cols.next().ok_or("invalid git log")?;
                commits.push(Json::Obj(vec![
                    ("sha", Json::str(sha)),
                    (
                        "author",
                        Json::str(author.chars().take(100).collect::<String>()),
                    ),
                    ("date", Json::str(date)),
                    (
                        "subject",
                        Json::str(subject.chars().take(200).collect::<String>()),
                    ),
                    ("message", Json::str("")),
                    ("tag", Json::Null),
                ]))
            }
        }
        let (owner, repo) = self
            .url
            .trim_end_matches('/')
            .trim_end_matches(".git")
            .rsplit_once('/')
            .map_or(("?", "?"), |(p, n)| {
                (p.rsplit(['/', ':']).next().unwrap_or("?"), n)
            });
        if !field(status, "last_error").is_empty() {
            self.warnings.push(field(status, "last_error").into())
        }
        let mut out = vec![
            ("configured_type", Json::str("git_repo")),
            ("detected_type", Json::str("git_repo")),
            ("channel", Json::str("dev")),
            ("debug_enabled", Json::Bool(false)),
            ("is_valid", Json::Bool(self.reason.is_empty())),
            ("corrupt", Json::Bool(self.corrupt)),
            ("is_dirty", Json::Bool(self.dirty)),
            ("detached", Json::Bool(self.detached)),
            ("pristine", Json::Bool(!self.dirty)),
            (
                "full_version_string",
                Json::str(format!(
                    "{version}{}",
                    if self.dirty { "-dirty" } else { "" }
                )),
            ),
            ("version", Json::str(version)),
            ("remote_version", Json::str(remote)),
            ("rollback_version", Json::str(rollback)),
            (
                "current_hash",
                Json::str(if self.head.is_empty() {
                    "?"
                } else {
                    &self.head
                }),
            ),
            (
                "remote_hash",
                Json::str(if self.upstream.is_empty() {
                    "?"
                } else {
                    &self.upstream
                }),
            ),
            ("commits_behind_count", Json::Number(self.behind)),
            ("commits_behind", Json::Arr(commits)),
            ("branch", Json::str(self.branch)),
            ("remote_alias", Json::str(self.remote)),
            ("owner", Json::str(owner)),
            ("repo_name", Json::str(repo)),
            ("remote_url", Json::str(&self.url)),
            ("recovery_url", Json::str(&self.url)),
            ("git_messages", Json::Arr(vec![])),
            ("anomalies", Json::Arr(vec![])),
            ("info_tags", Json::Arr(vec![])),
            ("warnings", strings(self.warnings)),
        ];
        if c.name == "klipper" && !self.head.is_empty() {
            let name = format!(
                "{}{}",
                self.path.file_name().unwrap_or_default().to_string_lossy(),
                self.url
            )
            .to_ascii_lowercase();
            out.push((
                "engine",
                Json::str(if name.contains("kalico") {
                    "kalico"
                } else if name.contains("ratos") {
                    "ratos"
                } else {
                    "klipper"
                }),
            ))
        }
        Ok(Json::Obj(out))
    }
}
fn fetch(api: &Api, c: &Component, p: &Probe) -> Result<()> {
    if p.remote == "?" {
        eprintln!("update-api: {}: no remote configured – skipped", c.name);
        return Ok(());
    }
    if let Err(e) = p
        .repo(api)
        .output(&["fetch", "--prune", "--quiet", "--", &p.remote])
    {
        let detail = e
            .to_string()
            .split_whitespace()
            .map(clean_url)
            .collect::<Vec<_>>()
            .join(" ");
        let e = detail.chars().take(300).collect::<String>();
        let msg = format!("fetch from {} failed: {e}", p.remote);
        api.last_error(c, &format!("fetch failed: {e}"))?;
        return fail(format!("{}: {msg}", c.name));
    }
    api.last_error(c, "")
}
pub(super) fn refresh(api: &Api, c: &Component) -> Result<()> {
    fetch(api, c, &Probe::read(api, c)?)
}

struct Point {
    commit: String,
    to: String,
    branch: String,
    phase: String,
    time: u64,
}
impl Point {
    fn read(api: &Api, c: &Component) -> Result<Self> {
        let data = api.record(c, "rollback")?;
        if data.is_empty() {
            return fail(format!(
                "{}: no rollback point saved (no upgrade through update-api yet)",
                c.name
            ));
        }
        let get = |k| field(&data, k).to_string();
        let p = Self {
            commit: get("commit"),
            to: get("to"),
            branch: get("branch"),
            phase: get("phase"),
            time: get("time").parse()?,
        };
        if get("type") != "git_repo"
            || !hash(&p.to)
            || !hash(&p.commit)
            || p.branch.is_empty()
            || !matches!(
                p.phase.as_str(),
                "started" | "done" | "rolling_back" | "restored" | "rolled_back"
            )
        {
            return fail("invalid rollback record – refused");
        }
        Ok(p)
    }
    fn save(&mut self, api: &Api, c: &Component, phase: &str) -> Result<()> {
        api.save(
            c,
            "rollback",
            &format!(
                "type=git_repo\ncommit={}\nto={}\nbranch={}\nphase={phase}\ntime={}\n",
                self.commit, self.to, self.branch, self.time
            ),
        )?;
        self.phase = phase.into();
        Ok(())
    }
}
fn post(r: &Repo, c: &Component, from: &str, to: &str) -> Result<()> {
    let name = &c.name;
    let req = c.get("requirements");
    let build = c.get("build");
    if !req.is_empty() && from != to {
        if Path::new(req)
            .components()
            .any(|part| !matches!(part, std::path::Component::Normal(_)))
        {
            return fail("requirements must be relative to the checkout");
        }
        if r.optional(&["diff", "--quiet", from, to, "--", req], &[1])?
            .is_none()
        {
            let venv = c.path(r.api, "venv")?;
            let pip = venv.join("bin/pip");
            if venv.as_os_str().is_empty() || !r.api.fs.executable(&pip) {
                return fail(format!(
                    "{name}: {req} changed, but {}/bin/pip is missing",
                    venv.display()
                ));
            }
            println!("{name}: updating Python dependencies ({req})");
            let cmd = Cmd::new(pip, Duration::from_secs(600))
                .args([
                    "install",
                    "--disable-pip-version-check",
                    "--timeout",
                    "30",
                    "-q",
                    "-r",
                ])
                .arg(r.dir.join(req))
                .progress_output();
            if !r.api.system.exec(&cmd, false)?.status.success() {
                return fail(format!("{name}: pip install -r {req} failed"));
            }
        }
    }
    if !build.is_empty() {
        println!("{name}: build step: {build}");
        let mut cmd = Cmd::new("bash", Duration::from_secs(1800))
            .args(["-c", build])
            .progress_output();
        cmd.cwd = Some(r.dir.clone());
        if !r.api.system.exec(&cmd, false)?.status.success() {
            return fail(format!("{name}: build step failed"));
        }
    }
    Ok(())
}
pub(super) fn upgrade(api: &Api, c: &Component) -> Result<bool> {
    let p = Probe::read(api, c)?;
    let name = &c.name;
    if !p.reason.is_empty() {
        return fail(format!("{name}: {}", p.reason));
    }
    api.fs.writable_dir(&p.path)?;
    api.fs.writable_dir(&p.git_dir)?;
    if p.dirty {
        return fail(format!(
            "{name}: local changes in {} – upgrade refused (save or discard them first)",
            c.path(api, "path")?.display()
        ));
    }
    let previous = api.record(c, "rollback")?;
    if matches!(field(&previous, "phase"), "started" | "rolling_back") {
        return fail(format!(
            "{name}: unfinished rollback point – run rollback first"
        ));
    }
    println!("{name}: fetching from {}", p.remote);
    fetch(api, c, &p)?;
    let next = Probe::read(api, c)?;
    if next.dirty
        || !next.reason.is_empty()
        || next.head != p.head
        || next.branch != p.branch
        || next.path != p.path
        || next.remote != p.remote
    {
        return fail(format!(
            "{name}: changed locally during the fetch – upgrade refused"
        ));
    }
    let r = p.repo(api);
    let old = &p.head;
    let new = &next.upstream;
    if old == new {
        println!("{name}: already up to date ({})", r.desc(old)?);
        return Ok(false);
    }
    if r.optional(&["merge-base", "--is-ancestor", old, new], &[1])?
        .is_none()
    {
        return fail(format!(
            "{name}: local commits that do not exist upstream – no fast-forward, upgrade refused"
        ));
    }
    // Ask Git's two-tree checkout about obstructions before replacing a
    // prior rollback point. Repeat the same check after a refused merge:
    // a partially written new path may still be untracked in the old index.
    let checkout_check = ["read-tree", "--dry-run", "-u", "-m", old, new];
    if !r.exec(&checkout_check, 65536)?.status.success() {
        return fail(format!(
            "{name}: git merge --ff-only refused by checkout preflight"
        ));
    }
    let mut point = Point {
        commit: old.clone(),
        to: new.clone(),
        branch: p.branch,
        phase: String::new(),
        time: files::seconds(),
    };
    let rollback_ref = "refs/katana/rollback";
    let prior = r.optional(&["rev-parse", "-q", "--verify", rollback_ref], &[1])?;
    // An empty expected value requires that the ref does not exist.
    r.output(&[
        "update-ref",
        "-m",
        "katana update-api: rollback point",
        rollback_ref,
        old,
        prior.as_deref().unwrap_or(""),
    ])?;
    if let Err(e) = point.save(api, c, "started") {
        let undo = match &prior {
            Some(commit) => r.output(&["update-ref", rollback_ref, commit, old]),
            None => r.output(&["update-ref", "-d", rollback_ref, old]),
        };
        undo.map_err(|why| format!("{e}; could not restore {rollback_ref}: {why}"))?;
        return Err(e);
    }
    println!("{name}: rollback point saved: {}", r.desc(old)?);
    println!(
        "{name}: {} → {} ({} Commits)",
        r.desc(old)?,
        r.desc(new)?,
        next.behind
    );
    let merge = r.exec(
        &[
            "merge",
            "--ff-only",
            "--no-overwrite-ignore",
            "--quiet",
            new,
        ],
        1 << 20,
    )?;
    if !merge.status.success() {
        // Only a normal refusal with the original clean checkout can close
        // the point. Failed probes and partial merges leave recovery pending.
        if !system::interrupted()
            && matches!(merge.status.code(), Some(1 | 128))
            && r.output(&["rev-parse", "HEAD"])? == *old
            && r.output(&["symbolic-ref", "--short", "HEAD"])? == point.branch
            && api.fs.kind(&p.git_dir.join("index.lock"))?.is_none()
            && api.fs.kind(&p.git_dir.join("MERGE_HEAD"))?.is_none()
            && r.output(&["status", "--porcelain", "--untracked-files=no"])?
                .is_empty()
            && r.exec(&checkout_check, 65536)?.status.success()
        {
            point.save(api, c, "restored")?;
        }
        return fail(format!("{name}: git merge --ff-only failed"));
    }
    if let Err(e) = post(&r, c, old, new) {
        if system::interrupted() {
            return Err(e);
        }
        println!(
            "ERROR: {e}\n{name}: follow-up step failed – restoring {}",
            r.desc(old)?
        );
        restore(&r, c, &mut point, true)?;
        println!("{name}: previous state restored");
        return Err(e);
    }
    point.save(api, c, "done")?;
    println!("{name}: updated to {}", r.desc(new)?);
    Ok(true)
}
fn preserve(r: &Repo, c: &Component, target: &str, hard: bool) -> Result<()> {
    // --keep protects ordinary untracked files itself, but can overwrite
    // ignored files. Only a hard reset needs the full index and patch checks.
    let other = if hard {
        let flags = r.exec(&["ls-files", "-v", "-z"], 8 << 20)?;
        if !flags.status.success()
            || flags
                .stdout
                .split_terminator('\0')
                .any(|entry| !entry.starts_with("H "))
        {
            return fail("index contains hidden, unmerged or special entries – hard reset refused");
        }
        r.exec(&["ls-files", "--others", "-z"], 8 << 20)?
    } else {
        r.exec(
            &[
                "ls-files",
                "--others",
                "--ignored",
                "--exclude-standard",
                "-z",
            ],
            8 << 20,
        )?
    };
    if !other.status.success() {
        return fail("cannot enumerate rollback paths");
    }
    if !hard && other.stdout.is_empty() {
        return Ok(());
    }
    let tree = r.exec(&["ls-tree", "-r", "--name-only", "-z", target], 8 << 20)?;
    if !tree.status.success() {
        return fail("cannot enumerate rollback paths");
    }
    let tracked: BTreeSet<&str> = tree.stdout.split_terminator('\0').collect();
    let mut collisions = Vec::new();
    for f in other.stdout.split_terminator('\0') {
        let name = f.trim_end_matches('/');
        let path = Path::new(name);
        if path
            .components()
            .any(|c| !matches!(c, std::path::Component::Normal(_)))
        {
            return fail("invalid worktree path");
        }
        if path
            .ancestors()
            .filter_map(Path::to_str)
            .any(|p| tracked.contains(p))
            || tracked
                .range(format!("{name}/").as_str()..)
                .next()
                .is_some_and(|s| s.starts_with(&format!("{name}/")))
        {
            if f.ends_with('/') {
                return fail("nested untracked repository – reset refused");
            }
            collisions.push(path)
        }
    }
    if collisions.is_empty()
        && (!hard
            || r.output(&["status", "--porcelain", "--untracked-files=no"])?
                .is_empty())
    {
        return Ok(());
    }
    let fs = r.api.fs;
    let dir = fs.private_dir(&r.api.paths.state, &format!("{}.preserved-", c.name))?;
    if hard {
        for (file, extra) in [
            ("staged.patch", vec!["--cached"]),
            ("worktree.patch", vec![]),
        ] {
            let mut args = vec![
                "diff",
                "--binary",
                "--no-ext-diff",
                "--no-textconv",
                "--full-index",
            ];
            args.extend(extra);
            let out = r.exec(&args, 32 << 20)?;
            if !out.status.success() {
                return fail("cannot save uncommitted changes – not reset");
            }
            fs.write(&dir.join(file), out.stdout.as_bytes())?;
        }
    }
    for f in collisions {
        let dest = dir.join("untracked").join(f);
        fs.mkdir(dest.parent().ok_or("invalid backup path")?)?;
        fs.backup_untracked(&r.dir.join(f), &dest)?
    }
    println!("{}: uncommitted changes saved in {}", c.name, dir.display());
    Ok(())
}
fn unlock(r: &Repo, c: &Component) -> Result<()> {
    let api = r.api;
    let name = &c.name;
    let lock = PathBuf::from(r.output(&["rev-parse", "--absolute-git-dir"])?).join("index.lock");
    let Some(kind) = api.fs.kind(&lock)? else {
        return Ok(());
    };
    if kind != rustix::fs::FileType::RegularFile {
        return fail("unexpected git index lock type");
    }
    if api.fs.age(&lock)? <= 120 {
        return fail(format!("{name}: git lock {} is younger than 2 minutes – is a git operation still running? Try again later",lock.display()));
    }
    let cmd = Cmd::new("pgrep", Duration::from_secs(5)).args(["-x", "git"]);
    if !api.has_program("pgrep") || api.system.exec(&cmd, true)?.status.code() != Some(1) {
        return fail(format!(
            "{name}: git lock {} present – pgrep cannot rule out a running git; check by hand",
            lock.display()
        ));
    }
    api.fs.move_new(
        &lock,
        &api.state(c, &format!("index.lock.{}", files::seconds())),
    )?;
    println!("{name}: moved leftover git lock index.lock aside");
    Ok(())
}
fn restore(r: &Repo, c: &Component, point: &mut Point, automatic: bool) -> Result<bool> {
    let api = r.api;
    let p = Probe::read(api, c)?;
    let name = &c.name;
    if p.head.is_empty() {
        return fail(format!("{name}: {}", p.reason));
    }
    api.fs.writable_dir(&p.path)?;
    api.fs.writable_dir(&p.git_dir)?;
    if p.branch != point.branch {
        return fail(format!(
            "{name}: rollback point belongs to branch '{}', but '{}' is checked out – refused",
            point.branch, p.branch
        ));
    }
    if p.head != point.commit && p.head != point.to {
        return fail(format!(
            "{name}: HEAD moved outside the saved rollback point – refused"
        ));
    }
    if p.head == point.commit
        && matches!(point.phase.as_str(), "rolled_back" | "restored")
        && !p.dirty
    {
        println!(
            "{name}: already at the rollback state {}",
            r.desc(&point.commit)?
        );
        return Ok(true);
    }
    let interrupted = matches!(point.phase.as_str(), "started" | "rolling_back");
    if !interrupted && p.dirty {
        return fail(format!(
            "{name}: local changes in {} – rollback refused",
            r.dir.display()
        ));
    }
    r.output(&["cat-file", "-e", &format!("{}^{{commit}}", point.commit)])?;
    if interrupted {
        println!(
            "{name}: last run was interrupted – fully restoring {}",
            r.desc(&point.commit)?
        );
        unlock(r, c)?;
    } else {
        println!(
            "{name}: {} → {} (rollback)",
            r.desc(&p.head)?,
            r.desc(&point.commit)?
        )
    }
    preserve(r, c, &point.commit, interrupted)?;
    point.save(api, c, "rolling_back")?;
    r.output(&[
        "reset",
        if interrupted { "--hard" } else { "--keep" },
        "--no-recurse-submodules",
        "--quiet",
        &point.commit,
    ])?;
    post(r, c, &point.to, &point.commit)?;
    point.save(api, c, if automatic { "restored" } else { "rolled_back" })?;
    if !automatic {
        println!("{name}: rollback complete ({})", r.desc(&point.commit)?)
    }
    Ok(true)
}
pub(super) fn rollback(api: &Api, c: &Component) -> Result<bool> {
    let mut point = Point::read(api, c)?;
    let p = Probe::read(api, c)?;
    restore(&p.repo(api), c, &mut point, false)
}
