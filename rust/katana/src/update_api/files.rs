//! Host filesystem operations for the update protocol. Walk from the root with
//! no-follow directory descriptors. Only the configured git checkout may be a link.
use super::{fail, Result};
use crate::install_ui::bundle::{self, Pin};
use rustix::fs::*;
use rustix::io::Errno;
use std::ffi::OsStr;
use std::fs::File;
use std::io::{Read, Write};
use std::os::unix::fs::{MetadataExt, PermissionsExt};
use std::path::{Component, Path, PathBuf};

pub struct Local;
const DIR: OFlags = OFlags::RDONLY
    .union(OFlags::DIRECTORY)
    .union(OFlags::NOFOLLOW)
    .union(OFlags::CLOEXEC);
pub fn absolute(p: &Path) -> Result<()> {
    if !p.is_absolute()
        || p.components().any(|c| matches!(c, Component::ParentDir))
        || p.as_os_str().as_encoded_bytes().contains(&b'\n')
    {
        return fail(format!(
            "expected an absolute path without '..': {}",
            p.display()
        ));
    }
    Ok(())
}
// A group-writable path may contain executable update instructions. Accept
// Debian's user-private group only if the account database confirms that
// nobody else has this group as a primary or supplementary group.
#[cfg(target_os = "linux")]
fn private_group(uid: u32, gid: u32) -> bool {
    use std::ffi::CStr;
    static PRIVATE: std::sync::OnceLock<Option<(u32, u32)>> = std::sync::OnceLock::new();
    let pair = PRIVATE.get_or_init(|| {
        let mut group = std::mem::MaybeUninit::<libc::group>::uninit();
        let mut buf = vec![0i8 as libc::c_char; 16384];
        let mut ptr = std::ptr::null_mut();
        // SAFETY: the reentrant group lookup uses the supplied live buffer.
        // Passwd enumeration is confined to this once-only CLI initialization.
        unsafe {
            if libc::getgrgid_r(
                gid,
                group.as_mut_ptr(),
                buf.as_mut_ptr(),
                buf.len(),
                &mut ptr,
            ) != 0
                || ptr.is_null()
            {
                return None;
            }
            let group = group.assume_init();
            let name = CStr::from_ptr(group.gr_name);
            let mut members = group.gr_mem;
            while !members.is_null() && !(*members).is_null() {
                if CStr::from_ptr(*members) != name {
                    return None;
                }
                members = members.add(1)
            }
            libc::setpwent();
            let mut owner = false;
            let valid = loop {
                *libc::__errno_location() = 0;
                let pw = libc::getpwent();
                if pw.is_null() {
                    break matches!(*libc::__errno_location(), 0 | libc::ENOENT);
                }
                if (*pw).pw_gid == gid {
                    if (*pw).pw_uid != uid || CStr::from_ptr((*pw).pw_name) != name {
                        break false;
                    }
                    owner = true;
                }
            };
            libc::endpwent();
            (valid && owner).then_some((uid, gid))
        }
    });
    *pair == Some((uid, gid))
}
#[cfg(not(target_os = "linux"))]
fn private_group(_: u32, _: u32) -> bool {
    false
}
fn trusted(file: &File, dir: bool) -> Result<()> {
    let m = file.metadata()?;
    let uid = rustix::process::geteuid().as_raw();
    let own = m.uid() == uid;
    let sticky = dir && m.uid() == 0 && m.mode() & 0o1000 != 0;
    let own_group = own
        && m.mode() & 0o020 != 0
        && private_group(uid, m.gid())
        && !crate::install_klipper::has_access_acl(file)?;
    if !(own || m.uid() == 0)
        || (!sticky && (m.mode() & 2 != 0 || (m.mode() & 0o020 != 0 && !own_group)))
    {
        return fail("unsafe owner or permissions in update path");
    }
    Ok(())
}

// A previous run's group monitor inherits the state-directory lock and keeps
// it while it terminates that run's child group (SIGTERM, up to 200 ms, then
// SIGKILL). A run started right after a killed one waits that long instead of
// reporting busy; a lock still held after the grace period is a live run.
const STATE_LOCK_GRACE: std::time::Duration = std::time::Duration::from_secs(3);

fn lock_with_grace(dir: &File, grace: std::time::Duration) -> Result<()> {
    let start = std::time::Instant::now();
    loop {
        match flock(dir, FlockOperation::NonBlockingLockExclusive) {
            Ok(()) => return Ok(()),
            Err(Errno::INTR) => continue,
            Err(Errno::WOULDBLOCK) if start.elapsed() < grace => {
                crate::system::check_cancelled()?;
                std::thread::sleep(std::time::Duration::from_millis(50));
            }
            Err(e) => return fail(format!("another update run is active – busy ({e})")),
        }
    }
}

fn directory(p: &Path, create: bool) -> std::io::Result<File> {
    absolute(p).map_err(|e| std::io::Error::other(e.to_string()))?;
    let mut fd = File::from(open("/", DIR, Mode::empty())?);
    for c in p.components().filter_map(|c| {
        if let Component::Normal(v) = c {
            Some(v)
        } else {
            None
        }
    }) {
        fd = match openat(&fd, c, DIR, Mode::empty()) {
            Err(Errno::NOENT) if create => {
                match mkdirat(&fd, c, Mode::RWXU) {
                    Ok(()) | Err(Errno::EXIST) => (),
                    Err(e) => return Err(e.into()),
                }
                openat(&fd, c, DIR, Mode::empty())?.into()
            }
            result => result?.into(),
        };
        trusted(&fd, true).map_err(|e| std::io::Error::other(format!("{}: {e}", p.display())))?;
    }
    Ok(fd)
}
fn parent(p: &Path) -> std::io::Result<(File, &OsStr)> {
    absolute(p).map_err(|e| std::io::Error::other(e.to_string()))?;
    Ok((
        directory(
            p.parent()
                .ok_or_else(|| std::io::Error::other("expected parent directory"))?,
            false,
        )?,
        p.file_name()
            .ok_or_else(|| std::io::Error::other("expected file name"))?,
    ))
}
fn optional<T>(v: std::io::Result<T>) -> std::io::Result<Option<T>> {
    match v {
        Ok(v) => Ok(Some(v)),
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => Ok(None),
        Err(e) => Err(e),
    }
}
fn stamp() -> u128 {
    std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .unwrap_or_default()
        .as_nanos()
}
pub fn seconds() -> u64 {
    (stamp() / 1_000_000_000) as u64
}

fn managed_directory(dir: &File) -> Result<bool> {
    let kind = |name: &str| -> Result<Option<FileType>> {
        match statat(dir, name, AtFlags::SYMLINK_NOFOLLOW) {
            Ok(s) => Ok(Some(FileType::from_raw_mode(s.st_mode))),
            Err(Errno::NOENT) => Ok(None),
            Err(e) => Err(e.into()),
        }
    };
    let regular = Some(FileType::RegularFile);
    Ok(kind(".git")?.is_none()
        && (kind(".horizon-install")? == regular
            || (kind("index.html")? == regular && kind(".version")? == regular)))
}

pub trait UpdateFiles {
    fn read(&self, p: &Path, limit: u64) -> Result<Option<Vec<u8>>> {
        let file = optional((|| {
            let (dir, n) = parent(p)?;
            Ok(File::from(openat(
                dir,
                n,
                OFlags::RDONLY | OFlags::NOFOLLOW | OFlags::NONBLOCK | OFlags::CLOEXEC,
                Mode::empty(),
            )?))
        })())?;
        let Some(file) = file else { return Ok(None) };
        if !file.metadata()?.is_file() {
            return fail(format!("expected regular file at {}", p.display()));
        }
        trusted(&file, false)?;
        let mut bytes = Vec::new();
        file.take(limit + 1).read_to_end(&mut bytes)?;
        if bytes.len() as u64 > limit {
            return fail(format!("{} exceeds size limit", p.display()));
        }
        Ok(Some(bytes))
    }
    fn kind(&self, p: &Path) -> Result<Option<FileType>> {
        Ok(optional((|| {
            let (dir, n) = parent(p)?;
            Ok(FileType::from_raw_mode(
                statat(dir, n, AtFlags::SYMLINK_NOFOLLOW)?.st_mode,
            ))
        })())?)
    }
    fn overlaps(&self, a: &Path, b: &Path) -> Result<bool> {
        Ok(crate::headless::paths_overlap(a, b)?)
    }
    fn lock_state(&self, p: &Path) -> Result<File> {
        let dir = directory(p, true)?;
        let m = dir.metadata()?;
        if m.uid() != rustix::process::geteuid().as_raw() || m.mode() & 0o002 != 0 {
            return fail(format!("unsafe update state directory {}", p.display()));
        }
        lock_with_grace(&dir, STATE_LOCK_GRACE)?;
        Ok(dir)
    }
    fn identity(&self, p: &Path) -> Result<Option<String>> {
        Ok(optional((|| {
            let (dir, n) = parent(p)?;
            let s = statat(dir, n, AtFlags::SYMLINK_NOFOLLOW)?;
            Ok(format!("{}-{}", s.st_dev, s.st_ino))
        })())?)
    }
    fn git_path(&self, p: &Path) -> Result<PathBuf> {
        let (fd, n) = parent(p)?;
        let real = if FileType::from_raw_mode(statat(&fd, n, AtFlags::SYMLINK_NOFOLLOW)?.st_mode)
            == FileType::Symlink
        {
            std::fs::canonicalize(p)?
        } else {
            p.into()
        };
        directory(&real, false)?;
        Ok(real)
    }
    fn mkdir(&self, p: &Path) -> Result<()> {
        directory(p, true)?;
        Ok(())
    }
    fn private_dir(&self, parent_path: &Path, prefix: &str) -> Result<PathBuf> {
        let dir = directory(parent_path, false)?;
        let n = format!("{prefix}{}-{}", std::process::id(), stamp());
        mkdirat(dir, n.as_str(), Mode::RWXU)?;
        Ok(parent_path.join(n))
    }
    fn write(&self, p: &Path, bytes: &[u8]) -> Result<()> {
        let (dir, n) = parent(p)?;
        let tmp = format!(".katana-{}-{}.tmp", std::process::id(), stamp());
        let mut file = File::from(openat(
            &dir,
            tmp.as_str(),
            OFlags::WRONLY | OFlags::CREATE | OFlags::EXCL | OFlags::CLOEXEC,
            Mode::RUSR | Mode::WUSR,
        )?);
        let result = (|| -> Result<()> {
            file.write_all(bytes)?;
            file.sync_all()?;
            renameat(&dir, tmp.as_str(), &dir, n)?;
            Ok(())
        })();
        if result.is_err() {
            unlinkat(&dir, tmp.as_str(), AtFlags::empty())?;
        }
        result
    }
    fn move_new(&self, from: &Path, to: &Path) -> Result<()> {
        let (a, x) = parent(from)?;
        let (b, y) = parent(to)?;
        self.rename(&a, x, &b, y)
    }
    fn rename(&self, from: &File, x: &OsStr, to: &File, y: &OsStr) -> Result<()> {
        renameat_with(from, x, to, y, RenameFlags::NOREPLACE)?;
        Ok(())
    }
    fn remove(&self, p: &Path, dir: bool) -> Result<()> {
        let (parent, n) = parent(p)?;
        unlinkat(
            parent,
            n,
            if dir {
                AtFlags::REMOVEDIR
            } else {
                AtFlags::empty()
            },
        )?;
        Ok(())
    }
    fn link(&self, p: &Path, target: &str) -> Result<bool> {
        let (fd, n) = parent(p)?;
        match symlinkat(target, fd, n) {
            Ok(()) => Ok(true),
            Err(Errno::EXIST) => Ok(false),
            Err(e) => Err(e.into()),
        }
    }
    fn link_value(&self, p: &Path) -> Result<String> {
        let (fd, n) = parent(p)?;
        Ok(readlinkat(fd, n, Vec::new())?.into_string()?)
    }
    fn alive(&self, pid: i32) -> Result<bool> {
        // Signal zero checks liveness; EPERM is evidence of a live process.
        if unsafe { libc::kill(pid, 0) } == 0 {
            return Ok(true);
        }
        match Errno::from_io_error(&std::io::Error::last_os_error())
            .ok_or("cannot inspect update lock PID")?
        {
            Errno::SRCH => Ok(false),
            Errno::PERM => Ok(true),
            e => Err(e.into()),
        }
    }
    fn writable_dir(&self, p: &Path) -> Result<()> {
        let dir = directory(p, false)?;
        if accessat(&dir, ".", Access::WRITE_OK, AtFlags::empty()).is_err() {
            return fail(format!("{} is not writable (is the caller running with ProtectHome=read-only or as another user?)",p.display()));
        }
        Ok(())
    }
    fn backup_untracked(&self, src: &Path, dst: &Path) -> Result<()> {
        let (source, name) = parent(src)?;
        let (destination, copy) = parent(dst)?;
        if FileType::from_raw_mode(statat(&source, name, AtFlags::SYMLINK_NOFOLLOW)?.st_mode)
            == FileType::Symlink
        {
            let target = readlinkat(&source, name, Vec::new())?;
            symlinkat(target.as_c_str(), destination, copy)?;
            return Ok(());
        }
        let source = File::from(openat(
            source,
            name,
            OFlags::RDONLY | OFlags::NOFOLLOW | OFlags::NONBLOCK | OFlags::CLOEXEC,
            Mode::empty(),
        )?);
        let meta = source.metadata()?;
        if !meta.is_file() || meta.len() > 32 << 20 {
            return fail("untracked file cannot be saved within the recovery limit");
        }
        let mut dest = File::from(openat(
            destination,
            copy,
            OFlags::CREATE | OFlags::EXCL | OFlags::WRONLY | OFlags::CLOEXEC,
            Mode::RUSR | Mode::WUSR,
        )?);
        if std::io::copy(&mut source.take(meta.len() + 1), &mut dest)? != meta.len() {
            return fail("untracked file changed while being saved");
        }
        dest.set_permissions(std::fs::Permissions::from_mode(meta.mode() & 0o777))?;
        dest.sync_all()?;
        Ok(())
    }
    fn age(&self, p: &Path) -> Result<u64> {
        let (fd, n) = parent(p)?;
        let stat = statat(fd, n, AtFlags::SYMLINK_NOFOLLOW)?;
        Ok(seconds().saturating_sub(stat.st_mtime.try_into()?))
    }
    fn executable(&self, p: &Path) -> bool {
        std::fs::metadata(p).is_ok_and(|m| m.is_file() && m.permissions().mode() & 0o111 != 0)
    }
    fn managed_bundle(&self, path: &Path) -> Result<bool> {
        if self.kind(path)? != Some(FileType::Directory) {
            return Ok(false);
        }
        managed_directory(&directory(path, false)?)
    }
    fn prepare_bundle(
        &self,
        stage: &Stage,
        url: &str,
        tag: &str,
        download: &dyn bundle::Download,
    ) -> Result<Payload> {
        stage.check_identity(self.identity(&stage.path)?)?;
        let dir = bundle::prepare_at(
            &Pin {
                url: url.into(),
                version: tag.into(),
                sha: "release".into(),
            },
            "horizon",
            &stage.directory,
            download,
            "managed by KATANA update-api\n",
        )?;
        if !managed_directory(&dir)? {
            return fail("staged release is not a managed web bundle");
        }
        let version = File::from(openat(
            &dir,
            ".version",
            OFlags::RDONLY | OFlags::NOFOLLOW | OFlags::CLOEXEC | OFlags::NONBLOCK,
            Mode::empty(),
        )?);
        if !version.metadata()?.is_file() {
            return fail("invalid bundle version");
        }
        let mut text = String::new();
        version.take(4097).read_to_string(&mut text)?;
        if text.len() > 4096 || text.lines().next() != Some(tag) {
            return fail("release version does not match the verified bundle");
        }
        let m = dir.metadata()?;
        Ok(Payload {
            directory: dir,
            id: format!("{}-{}", m.dev(), m.ino()),
        })
    }
    fn move_payload(
        &self,
        stage: &Stage,
        payload: &Payload,
        live: &Path,
        restore: bool,
    ) -> Result<()> {
        stage.check_identity(self.identity(&stage.path)?)?;
        let (parent, name) = parent(live)?;
        let slot = OsStr::new("payload");
        let (from, x, to, y) = if restore {
            (&parent, name, &stage.directory, slot)
        } else {
            (&stage.directory, slot, &parent, name)
        };
        let expected = payload.directory.metadata()?;
        let actual = statat(from, x, AtFlags::SYMLINK_NOFOLLOW)?;
        if actual.st_dev as u64 != expected.dev() || actual.st_ino as u64 != expected.ino() {
            return fail("verified payload changed before rename");
        }
        self.rename(from, x, to, y)
    }
    fn open_stage(&self, path: &Path) -> Result<Stage> {
        Ok(Stage {
            directory: directory(path, false)?,
            path: path.into(),
        })
    }
    fn clear_stage(&self, stage: &Stage) -> Result<()> {
        stage.check_identity(self.identity(&stage.path)?)?;
        // Never recursively erase a tree during recovery. A failed extraction
        // or activation can leave a payload for inspection in this directory.
        let (fd, n) = parent(&stage.path)?;
        match unlinkat(fd, n, AtFlags::REMOVEDIR) {
            Ok(()) => Ok(()),
            Err(Errno::NOTEMPTY) => {
                eprintln!(
                    "update-api: staged files retained in {}",
                    stage.path.display()
                );
                Ok(())
            }
            Err(e) => Err(e.into()),
        }
    }
}
impl UpdateFiles for Local {}

pub struct Payload {
    directory: File,
    pub id: String,
}
pub struct Stage {
    pub(super) path: PathBuf,
    directory: File,
}
impl Stage {
    pub(super) fn check_identity(&self, current: Option<String>) -> Result<()> {
        let m = self.directory.metadata()?;
        if current != Some(format!("{}-{}", m.dev(), m.ino())) {
            return fail("staging directory changed – refusing cleanup");
        }
        Ok(())
    }
}

#[cfg(test)]
mod lock_tests {
    use super::*;
    use std::time::{Duration, Instant};

    fn open_dir(p: &Path) -> File {
        File::open(p).unwrap()
    }

    // A killed run's monitor still holds the lock for a short cleanup window.
    #[test]
    fn state_lock_waits_for_a_monitor_that_releases_within_the_grace_period() {
        let tmp = tempfile::tempdir().unwrap();
        let holder = open_dir(tmp.path());
        flock(&holder, FlockOperation::NonBlockingLockExclusive).unwrap();
        let release = std::thread::spawn(move || {
            std::thread::sleep(Duration::from_millis(300));
            drop(holder);
        });
        let start = Instant::now();
        lock_with_grace(&open_dir(tmp.path()), Duration::from_secs(2)).unwrap();
        assert!(start.elapsed() >= Duration::from_millis(250));
        release.join().unwrap();
    }

    #[test]
    fn state_lock_reports_busy_when_held_past_the_grace_period() {
        let tmp = tempfile::tempdir().unwrap();
        let holder = open_dir(tmp.path());
        flock(&holder, FlockOperation::NonBlockingLockExclusive).unwrap();
        let error = lock_with_grace(&open_dir(tmp.path()), Duration::from_millis(200))
            .unwrap_err()
            .to_string();
        assert!(error.contains("busy"), "{error}");
        drop(holder);
    }
}
