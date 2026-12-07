use std::fs::{self, FileType};
use std::io::ErrorKind;
use std::path::{Path, PathBuf};

type Result<T> = std::result::Result<T, Box<dyn std::error::Error>>;

pub(crate) fn kind(path: &Path) -> Result<Option<FileType>> {
    match fs::symlink_metadata(path) {
        Ok(meta) => Ok(Some(meta.file_type())),
        Err(e) if e.kind() == ErrorKind::NotFound => Ok(None),
        Err(e) => Err(format!("cannot inspect {}: {e}", path.display()).into()),
    }
}

pub(crate) fn existing_ancestor(path: &Path) -> Result<&Path> {
    for parent in path.ancestors() {
        if kind(parent)?.is_some() {
            return Ok(parent);
        }
    }
    Err("destination must have an existing ancestor".into())
}

// Resolve the existing prefix, including symlinks in a not-yet-created path.
pub(crate) fn resolved_destination(path: &Path) -> Result<PathBuf> {
    let parent = existing_ancestor(path)?;
    let resolved = fs::canonicalize(parent)?;
    Ok(if parent == path {
        resolved
    } else {
        resolved.join(path.strip_prefix(parent)?)
    })
}

/// Open and inspect the same descriptor so a FIFO cannot block a plan.
pub fn read_bytes(path: &Path, limit: u64) -> std::io::Result<Vec<u8>> {
    use std::io::Read;
    use std::os::unix::fs::OpenOptionsExt;
    let file = std::fs::OpenOptions::new()
        .read(true)
        .custom_flags(libc::O_NONBLOCK)
        .open(path)?;
    if !file.metadata()?.is_file() {
        return Err(std::io::Error::other(format!(
            "expected a regular file at {}",
            path.display()
        )));
    }
    let mut bytes = Vec::new();
    file.take(limit + 1).read_to_end(&mut bytes)?;
    if bytes.len() as u64 > limit {
        return Err(std::io::Error::other(format!(
            "{} exceeds {} bytes",
            path.display(),
            limit
        )));
    }
    Ok(bytes)
}

pub fn read_text(path: &Path, limit: u64) -> std::io::Result<String> {
    String::from_utf8(read_bytes(path, limit)?)
        .map_err(|e| std::io::Error::new(ErrorKind::InvalidData, e))
}

/// Reuse the locked open file description during an unattended run. Opening
/// the directory again for flock would conflict with the caller's own lock.
pub fn home_directory(path: &Path, held: Option<&std::rc::Rc<fs::File>>) -> Result<fs::File> {
    use std::os::unix::fs::{MetadataExt, OpenOptionsExt};
    let current = fs::OpenOptions::new()
        .read(true)
        .custom_flags(libc::O_DIRECTORY)
        .open(path)?;
    if let Some(held) = held {
        let a = current.metadata()?;
        let b = held.metadata()?;
        if (a.dev(), a.ino()) != (b.dev(), b.ino()) {
            return Err("home directory changed during installation".into());
        }
        return Ok(held.try_clone()?);
    }
    Ok(current)
}
