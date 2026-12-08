use super::*;
use crate::install_ui::bundle::Download;
use crate::system::Output;
use files::{Local, UpdateFiles};
use sha2::{Digest, Sha256};
use std::cell::{Cell, RefCell};
use std::fs::{self, File};
use std::io::{Cursor, Write};
use std::os::unix::fs::PermissionsExt;
use std::os::unix::process::ExitStatusExt;
use tempfile::TempDir;

#[derive(Default)]
struct Recorder {
    moves: Cell<usize>,
    fail_move: Cell<usize>,
    commands: RefCell<Vec<Vec<String>>>,
    output: RefCell<String>,
    status: Cell<i32>,
    urls: RefCell<Vec<String>>,
    git: RefCell<std::collections::BTreeMap<String, (i32, String)>>,
    replace_stage: Cell<bool>,
}
impl UpdateFiles for Recorder {
    fn prepare_bundle(
        &self,
        stage: &files::Stage,
        url: &str,
        tag: &str,
        download: &dyn Download,
    ) -> Result<files::Payload> {
        let payload = Local.prepare_bundle(stage, url, tag, download)?;
        if self.replace_stage.get() {
            fs::rename(&stage.path, stage.path.with_extension("original"))?;
            fs::create_dir(&stage.path)?;
            let other = stage.path.join("payload");
            fs::create_dir(&other)?;
            fs::write(other.join(".version"), tag)?;
            fs::write(other.join("index.html"), "substitute")?;
        }
        Ok(payload)
    }
    fn rename(
        &self,
        from: &File,
        x: &std::ffi::OsStr,
        to: &File,
        y: &std::ffi::OsStr,
    ) -> Result<()> {
        self.moves.set(self.moves.get() + 1);
        if self.moves.get() == self.fail_move.get() {
            return fail("recorded rename failure");
        }
        Local.rename(from, x, to, y)
    }
}
impl Download for Recorder {
    fn fetch(&self, url: &str, mut dest: File, _limit: u64) -> Result<()> {
        self.urls.borrow_mut().push(url.into());
        let mut zip = zip::ZipWriter::new(Cursor::new(Vec::new()));
        zip.start_file("index.html", zip::write::SimpleFileOptions::default())?;
        zip.write_all(b"new")?;
        let bytes = zip.finish()?.into_inner();
        if url.ends_with(".sha256") {
            writeln!(dest, "{:x}  horizon.zip", Sha256::digest(&bytes))?
        } else {
            dest.write_all(&bytes)?
        }
        Ok(())
    }
}
impl System for Recorder {
    fn update_files(&self) -> &dyn UpdateFiles {
        self
    }
    fn update_download(&self) -> &dyn Download {
        self
    }
    fn open_log(&self, _: &Path) -> Result<()> {
        panic!("unexpected log file")
    }
    fn euid(&self) -> u32 {
        1000
    }
    fn exec(&self, cmd: &Cmd, _capture: bool) -> Result<Output> {
        assert!(!cmd.timeout.is_zero());
        self.commands.borrow_mut().push(
            std::iter::once(&cmd.program)
                .chain(&cmd.args)
                .map(|s| s.to_string_lossy().to_string())
                .collect(),
        );
        if cmd.program == "git" {
            let at = cmd.args.iter().position(|v| v == "-C").unwrap();
            let query = cmd.args[at + 2..]
                .iter()
                .map(|s| s.to_string_lossy())
                .collect::<Vec<_>>()
                .join(" ");
            let records = self.git.borrow();
            let (code, stdout) = records
                .get(&query)
                .unwrap_or_else(|| panic!("unexpected git call: {query}"));
            return Ok(Output {
                stdout: stdout.clone(),
                status: std::process::ExitStatus::from_raw(code << 8),
            });
        }
        Ok(Output {
            stdout: self.output.borrow().clone(),
            status: std::process::ExitStatus::from_raw(self.status.get() << 8),
        })
    }
    fn pause(&self, _: Duration) {
        panic!("unexpected sleep")
    }
    fn progress(&self, _: &str) {}
}
struct Fixture {
    _temp: TempDir,
    home: PathBuf,
}
impl Fixture {
    fn new() -> Self {
        let temp = tempfile::Builder::new()
            .permissions(fs::Permissions::from_mode(0o700))
            .tempdir()
            .unwrap();
        let home = fs::canonicalize(temp.path()).unwrap();
        let fixture = Self { _temp: temp, home };
        fixture.bundle("horizon", "v1");
        fixture.bundle("horizon.old", "v0");
        fixture.conf("[horizon]\nreleases=https://example.invalid/releases\n");
        fixture
    }
    fn conf(&self, text: &str) {
        let p = self.home.join("update.conf");
        fs::write(&p, text).unwrap();
        fs::set_permissions(p, fs::Permissions::from_mode(0o600)).unwrap()
    }
    fn bundle(&self, n: &str, v: &str) {
        let d = self.home.join(n);
        fs::create_dir(&d).unwrap();
        fs::set_permissions(&d, fs::Permissions::from_mode(0o755)).unwrap();
        for (f, data) in [(".version", v), ("index.html", "old")] {
            let p = d.join(f);
            fs::write(&p, data).unwrap();
            fs::set_permissions(p, fs::Permissions::from_mode(0o644)).unwrap()
        }
    }
    fn paths(&self) -> Paths {
        Paths {
            home: self.home.clone(),
            root: None,
            conf: self.home.join("update.conf"),
            state: self.home.join("state"),
            search: vec![],
        }
    }
    fn run(&self, r: &Recorder, action: &str) -> Result<u8> {
        execute(r, self.paths(), action, Some("horizon"))
    }
}
#[test]
fn invocation_matches_wire_grammar() {
    for s in ["a", "1", "a-__..4", &"a".repeat(64)] {
        assert!(valid_name(s))
    }
    for s in ["", "-x", "a/b", "a b", "a\n", "ä", &"x".repeat(65)] {
        assert!(!valid_name(s))
    }
    for args in [
        vec!["upgrade", "x"],
        vec!["rollback"],
        vec!["status", "--", "x"],
        vec!["refresh", "--", "x", "y"],
    ] {
        assert!(parse(&args.into_iter().map(String::from).collect::<Vec<_>>()).is_err())
    }
}
#[test]
fn verified_bundle_failure_recovers_each_generation() {
    for failure in 1..=4 {
        let f = Fixture::new();
        let r = Recorder::default();
        r.fail_move.set(failure);
        *r.output.borrow_mut() = "https://example.invalid/releases/tag/v2".into();
        assert_eq!(f.run(&r, "upgrade").unwrap(), 1);
        assert_eq!(
            fs::read_to_string(f.home.join("horizon.old/.version")).unwrap(),
            "v0"
        );
        assert_eq!(
            fs::read_to_string(f.home.join("horizon/.version")).unwrap(),
            "v1"
        );
        assert!(!f.home.join("state/horizon.webswap").exists());
        assert_eq!(r.urls.borrow().len(), 2);
    }
}
#[test]
fn failed_lookup_never_updates_remote_or_downloads() {
    let f = Fixture::new();
    let r = Recorder::default();
    r.status.set(28);
    *r.output.borrow_mut() = "https://example.invalid/v2".into();
    assert_eq!(f.run(&r, "refresh").unwrap(), 1);
    let calls = r.commands.borrow();
    assert_eq!(calls.len(), 1);
    assert!(calls[0].windows(2).any(|p| p == ["--max-time", "60"]));
    assert!(!f.home.join("state/horizon.remote").exists());
    assert!(r.urls.borrow().is_empty());
}
#[test]
fn foreign_lock_and_invalid_pid_survive() {
    let f = Fixture::new();
    let r = Recorder::default();
    let p = f.home.join("state/lock");
    Local.mkdir(p.parent().unwrap()).unwrap();
    fs::write(&p, "foreign").unwrap();
    assert!(f.run(&r, "refresh").is_err());
    assert_eq!(fs::read_to_string(&p).unwrap(), "foreign");
    fs::remove_file(&p).unwrap();
    std::os::unix::fs::symlink("-1", &p).unwrap();
    assert!(f.run(&r, "upgrade").is_err());
    assert_eq!(fs::read_link(p).unwrap(), Path::new("-1"));
    assert!(r.commands.borrow().is_empty())
}
#[test]
fn unsafe_journal_and_replaced_stage_are_preserved() {
    let f = Fixture::new();
    let r = Recorder::default();
    let state = f.paths().state;
    Local.mkdir(&state).unwrap();
    Local
        .write(&state.join("horizon.webswap"), b"swap=/outside\n")
        .unwrap();
    assert_eq!(f.run(&r, "rollback").unwrap(), 1);
    assert!(state.join("horizon.webswap").exists());
    let p = Local.private_dir(&f.home, "stage-").unwrap();
    let held = Local.open_stage(&p).unwrap();
    fs::rename(&p, p.with_extension("original")).unwrap();
    fs::create_dir(&p).unwrap();
    fs::write(p.join("keep"), "keep").unwrap();
    assert!(Local.clear_stage(&held).is_err());
    assert!(p.join("keep").exists());
}

#[test]
fn replacing_a_verified_stage_cannot_publish_the_substitute() {
    let f = Fixture::new();
    let r = Recorder::default();
    r.replace_stage.set(true);
    *r.output.borrow_mut() = "https://example.invalid/releases/tag/v2".into();
    assert_eq!(f.run(&r, "upgrade").unwrap(), 1);
    assert_eq!(
        fs::read_to_string(f.home.join("horizon/index.html")).unwrap(),
        "old"
    );
    assert_eq!(r.moves.get(), 0);
}

#[test]
fn git_queries_fail_closed_and_retry_preserves_unfinished_point() {
    let f = Fixture::new();
    let r = Recorder::default();
    let repo = f.home.join("repo");
    Local.mkdir(&repo).unwrap();
    Local.mkdir(&repo.join(".git")).unwrap();
    f.conf("[demo]\ntype=git_repo\npath=~/repo\n");
    let head = "a".repeat(40);
    let mut records = r.git.borrow_mut();
    for (q, v) in [
        ("rev-parse --show-toplevel", repo.to_str().unwrap()),
        ("rev-parse -q --verify HEAD^{commit}", &head),
        ("symbolic-ref -q --short HEAD", "main"),
        ("config --get branch.main.remote", "origin"),
        (
            "config --get remote.origin.url",
            "https://user:password@example.invalid/owner/repo.git",
        ),
        ("rev-parse -q --verify @{upstream}^{commit}", &head),
        (&format!("rev-list --count HEAD..{head}"), "0"),
        (&format!("rev-list --count {head}..HEAD"), "0"),
        ("status --porcelain --untracked-files=no", ""),
        (
            "rev-parse --absolute-git-dir",
            repo.join(".git").to_str().unwrap(),
        ),
        (&format!("describe --always --tags --long {head}"), "v1"),
    ] {
        records.insert(q.into(), (0, v.into()));
    }
    drop(records);
    let api = Api {
        system: &r,
        fs: &r,
        paths: f.paths(),
    };
    let c = config::components(&api)
        .unwrap()
        .into_iter()
        .find(|c| c.name == "demo")
        .unwrap();
    let out = git::Probe::status(&api, &c, true).unwrap().compact();
    assert!(out.contains("\"owner\":\"owner\"") && !out.contains("password"));
    assert!(out.contains("\"is_valid\":true") && out.contains("\"commits_behind_count\":0"));
    Local.mkdir(&api.paths.state).unwrap();
    let point = format!(
        "type=git_repo\ncommit={}\nto={head}\nbranch=main\nphase=started\ntime=1\n",
        "b".repeat(40)
    );
    api.save(&c, "rollback", &point).unwrap();
    assert!(git::upgrade(&api, &c)
        .unwrap_err()
        .to_string()
        .contains("unfinished"));
    r.git.borrow_mut().insert(
        "status --porcelain --untracked-files=no".into(),
        (128, "".into()),
    );
    r.git.borrow_mut().insert(
        format!("cat-file -e {}^{{commit}}", "b".repeat(40)),
        (1, "".into()),
    );
    let status = git::Probe::status(&api, &c, true).unwrap().compact();
    assert!(
        status.contains("\"is_valid\":false") && status.contains("cannot inspect tracked files")
    );
    assert!(status.contains(&head));
    assert!(git::upgrade(&api, &c).is_err());
    assert_eq!(api.record(&c, "rollback").unwrap(), point);
    assert!(!r.commands.borrow().iter().any(|args| args
        .iter()
        .any(|s| matches!(s.as_str(), "fetch" | "reset" | "merge"))));
}

#[test]
fn rollback_records_both_identities_before_the_first_rename() {
    let f = Fixture::new();
    let r = Recorder::default();
    let live = f.home.join("horizon");
    let old = f.home.join("horizon.old");
    let before = Local.identity(&live).unwrap().unwrap();
    let after = Local.identity(&old).unwrap().unwrap();
    r.fail_move.set(1);
    assert_eq!(f.run(&r, "rollback").unwrap(), 1);
    let journal = fs::read_to_string(f.paths().state.join("horizon.webswap")).unwrap();
    assert_eq!(field(&journal, "before"), before);
    assert_eq!(field(&journal, "after"), after);
    assert_eq!(f.run(&r, "rollback").unwrap(), 0);
    assert_eq!(Local.identity(&live).unwrap().unwrap(), after);
    assert_eq!(Local.identity(&old).unwrap().unwrap(), before);
}
