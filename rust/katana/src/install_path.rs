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

// Resolve the existing prefix, including symlinks in a not-yet-created path.
pub(crate) fn resolved_destination(path: &Path) -> Result<PathBuf> {
    for parent in path.ancestors() {
        if kind(parent)?.is_some() {
            let resolved = fs::canonicalize(parent)?;
            return Ok(if parent == path {
                resolved
            } else {
                resolved.join(path.strip_prefix(parent)?)
            });
        }
    }
    Err("destination must have an existing ancestor".into())
}
