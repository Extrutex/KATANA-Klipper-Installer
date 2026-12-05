//! Only a verified archive reaches the extractor. Its destination is a private,
//! newly created sibling of the live tree, on the same filesystem.
use super::{fail, Result};
use rustix::fs::{renameat_with, RenameFlags, CWD};
use sha2::{Digest, Sha256};
use std::fs::{self, File, Permissions};
use std::io::{self, Read, Seek, SeekFrom};
use std::os::unix::fs::PermissionsExt;
use std::path::Path;
use std::process::{Command, Stdio};
use tempfile::TempDir;

const ARCHIVE_LIMIT: u64 = 128 << 20;
const EXPANDED_LIMIT: u64 = 512 << 20;
const ENTRY_LIMIT: usize = 16384;
const SUM_LIMIT: u64 = 4096;

pub struct Pin {
    pub version: String,
    url: String,
    sha: String,
}

fn digest_valid(value: &str) -> bool {
    value.len() == 64
        && value
            .bytes()
            .all(|b| b.is_ascii_hexdigit() && !b.is_ascii_uppercase())
}

impl Pin {
    pub fn parse(text: &str, ui: &str, mirror: Option<&str>) -> Result<Self> {
        let mut rows = text
            .lines()
            .map(|line| line.split_whitespace())
            .filter(|fields| fields.clone().next() == Some(ui));
        let fields: Vec<_> = rows.next().ok_or("no entry in version file")?.collect();
        let [_, repo, asset, version, sha] = fields.as_slice() else {
            return fail("expected five columns in version file");
        };
        if rows.next().is_some() {
            return fail("duplicate entry in version file");
        }
        let safe = |s: &str| {
            !s.is_empty()
                && s != "."
                && s != ".."
                && s.bytes()
                    .all(|b| b.is_ascii_alphanumeric() || b"._-".contains(&b))
        };
        if !repo
            .split_once('/')
            .is_some_and(|(a, b)| safe(a) && safe(b))
            || !asset.strip_suffix(".zip").is_some_and(safe)
        {
            return fail("invalid release repository or ZIP asset");
        }
        if *version == "-" {
            return fail("BLOCKED: no released version pinned");
        }
        let tag = version.strip_prefix('v').unwrap_or(version);
        if !tag.as_bytes().first().is_some_and(u8::is_ascii_digit)
            || !tag
                .bytes()
                .all(|b| b.is_ascii_alphanumeric() || b".+-".contains(&b))
        {
            return fail("invalid release tag");
        }
        if *sha != "release" && !digest_valid(sha) {
            return fail("missing or invalid pinned checksum");
        }
        let url = match mirror {
            Some(url)
                if digest_valid(sha)
                    && (url.starts_with("https://") || url.starts_with("file://")) =>
            {
                url.to_owned()
            }
            Some(_) => {
                return fail(
                    "mirror requires an HTTPS or file URL and a digest in the version file",
                )
            }
            None => format!("https://github.com/{repo}/releases/download/{version}/{asset}"),
        };
        Ok(Self {
            version: version.to_string(),
            url,
            sha: sha.to_string(),
        })
    }
}

pub trait Download {
    fn fetch(&self, url: &str, dest: &Path, limit: u64) -> Result<()>;
}

pub struct Curl;
impl Download for Curl {
    fn fetch(&self, url: &str, dest: &Path, limit: u64) -> Result<()> {
        let mut output = File::create_new(dest)?;
        let mut child = Command::new("curl")
            .args([
                "--disable",
                "--globoff",
                "-fsSL",
                "--proto",
                "=https,file",
                "--proto-redir",
                "=https",
                "--connect-timeout",
                "20",
                "--max-time",
                "600",
                "--speed-limit",
                "1024",
                "--speed-time",
                "30",
                "--max-filesize",
            ])
            .arg(limit.to_string())
            .arg("--")
            .arg(url)
            .stdin(Stdio::null())
            .stdout(Stdio::piped())
            .spawn()?;
        // Older curl versions only enforce --max-filesize for known lengths.
        let copied = io::copy(
            &mut child
                .stdout
                .take()
                .ok_or("missing curl stdout")?
                .take(limit + 1),
            &mut output,
        );
        if !matches!(copied, Ok(n) if n <= limit) {
            let _ = child.kill();
        }
        let status = child.wait()?;
        if copied? > limit {
            return fail("download exceeds size limit");
        }
        if !status.success() {
            return fail(format!("download failed ({status})"));
        }
        Ok(())
    }
}

pub trait BundleFs {
    fn stage(&self, parent: &Path) -> Result<TempDir>;
    fn switch(&self, from: &Path, to: &Path, replace: bool) -> Result<()>;
}

pub struct LocalFs;
impl BundleFs for LocalFs {
    fn stage(&self, parent: &Path) -> Result<TempDir> {
        Ok(tempfile::Builder::new()
            .prefix(".katana-web-")
            .permissions(Permissions::from_mode(0o700))
            .tempdir_in(parent)?)
    }
    fn switch(&self, from: &Path, to: &Path, replace: bool) -> Result<()> {
        let flags = if replace {
            RenameFlags::EXCHANGE
        } else {
            RenameFlags::NOREPLACE
        };
        renameat_with(CWD, from, CWD, to, flags)?;
        Ok(())
    }
}

pub fn prepare(pin: &Pin, ui: &str, stage: &Path, download: &dyn Download) -> Result<()> {
    let path = stage.join("bundle.zip");
    download.fetch(&pin.url, &path, ARCHIVE_LIMIT)?;
    let mut archive = File::open(&path)?;
    if !(1..=ARCHIVE_LIMIT).contains(&archive.metadata()?.len()) {
        return fail("empty or oversized download");
    }
    let expected = if pin.sha == "release" {
        let path = stage.join("bundle.zip.sha256");
        download
            .fetch(&format!("{}.sha256", pin.url), &path, SUM_LIMIT)
            .map_err(|e| format!("cannot retrieve checksum: {e}"))?;
        let mut text = String::new();
        File::open(path)?
            .take(SUM_LIMIT + 1)
            .read_to_string(&mut text)?;
        let sum = text
            .lines()
            .next()
            .unwrap_or("")
            .split(' ')
            .next()
            .unwrap_or("")
            .to_ascii_lowercase();
        if text.len() as u64 > SUM_LIMIT || !digest_valid(&sum) {
            return fail("invalid release checksum");
        }
        sum
    } else {
        pin.sha.clone()
    };
    let mut hash = Sha256::new();
    io::copy(&mut archive, &mut hash)?;
    if format!("{:x}", hash.finalize()) != expected {
        return fail("SHA-256 mismatch before extraction");
    }

    let payload = stage.join("payload");
    extract(archive, &payload, ENTRY_LIMIT, EXPANDED_LIMIT)?;
    if !payload.join("index.html").is_file() {
        return fail("bundle contains no index.html");
    }
    if ui == "horizon" {
        let version = payload.join(".version");
        if !version.exists() {
            fs::write(&version, format!("{}\n", pin.version))?;
        }
        if !version.is_file() {
            return fail("invalid HORIZON version file");
        }
        let marker = payload.join(".horizon-install");
        fs::write(&marker, "managed by KATANA install_ui\n")?;
        for file in [version, marker] {
            fs::set_permissions(file, Permissions::from_mode(0o644))?;
        }
    }
    Ok(())
}

// The index builder allocates from the on-disk entry count, before it
// exposes archive.len() (which also coalesces duplicate names).
fn check_directory(file: &mut File, max_entries: usize) -> Result<()> {
    const END_SIZE: usize = 22;
    const HEADER_SIZE: usize = 46;
    const DIRECTORY_LIMIT: u64 = 8 << 20;
    let length = file.metadata()?.len();
    let tail_size = length.min((END_SIZE + u16::MAX as usize) as u64);
    file.seek(SeekFrom::End(-(tail_size as i64)))?;
    let mut tail = vec![0; tail_size as usize];
    file.read_exact(&mut tail)?;
    let pos = tail
        .windows(4)
        .rposition(|sig| sig == b"PK\x05\x06")
        .ok_or("missing ZIP directory end")?;
    let end = &tail[pos..];
    let word = |bytes: &[u8], at| u16::from_le_bytes([bytes[at], bytes[at + 1]]);
    if end.len() < END_SIZE || end.len() != END_SIZE + usize::from(word(end, 20)) {
        return fail("invalid ZIP directory end");
    }
    let mut directory_end = length - end.len() as u64;
    let mut count = u64::from(word(end, 10));
    let mut size = u64::from(u32::from_le_bytes(end[12..16].try_into()?));
    let mut offset = u64::from(u32::from_le_bytes(end[16..20].try_into()?));
    if count == u64::from(u16::MAX) || size == u64::from(u32::MAX) || offset == u64::from(u32::MAX)
    {
        let locator_pos = directory_end
            .checked_sub(20)
            .ok_or("invalid ZIP64 locator")?;
        file.seek(SeekFrom::Start(locator_pos))?;
        let mut locator = [0; 20];
        file.read_exact(&mut locator)?;
        if &locator[..8] != b"PK\x06\x07\0\0\0\0" || locator[16..] != 1u32.to_le_bytes() {
            return fail("invalid ZIP64 locator");
        }
        directory_end = u64::from_le_bytes(locator[8..16].try_into()?);
        file.seek(SeekFrom::Start(directory_end))?;
        let mut record = [0; 56];
        file.read_exact(&mut record)?;
        let record_size = u64::from_le_bytes(record[4..12].try_into()?);
        if &record[..4] != b"PK\x06\x06"
            || record[16..24] != [0; 8]
            || record[24..32] != record[32..40]
            || !(44..=DIRECTORY_LIMIT).contains(&record_size)
            || directory_end.checked_add(12 + record_size) != Some(locator_pos)
        {
            return fail("invalid ZIP64 directory end");
        }
        count = u64::from_le_bytes(record[32..40].try_into()?);
        size = u64::from_le_bytes(record[40..48].try_into()?);
        offset = u64::from_le_bytes(record[48..56].try_into()?);
    } else if end[4..8] != [0; 4] || word(end, 8) != word(end, 10) {
        return fail("multi-disk ZIP is unsupported");
    }
    if count > max_entries as u64 {
        return fail("too many ZIP entries");
    }
    if size > DIRECTORY_LIMIT || offset.checked_add(size) != Some(directory_end) {
        return fail("invalid or oversized ZIP directory");
    }
    // Check actual record boundaries so an understated directory size or count
    // cannot make the library read additional metadata outside the budget.
    file.seek(SeekFrom::Start(offset))?;
    for _ in 0..count {
        let mut header = [0; HEADER_SIZE];
        file.read_exact(&mut header)?;
        if &header[..4] != b"PK\x01\x02" {
            return fail("invalid ZIP central header");
        }
        let variable = [28, 30, 32]
            .map(|at| u64::from(word(&header, at)))
            .iter()
            .sum::<u64>();
        offset += HEADER_SIZE as u64 + variable;
        if offset > directory_end {
            return fail("ZIP central header exceeds directory");
        }
        file.seek(SeekFrom::Start(offset))?;
    }
    if offset != directory_end {
        return fail("ZIP directory entry count mismatch");
    }
    Ok(())
}

pub(super) fn extract(
    mut file: File,
    dest: &Path,
    max_entries: usize,
    max_bytes: u64,
) -> Result<()> {
    check_directory(&mut file, max_entries)?;
    let config = zip::read::Config {
        archive_offset: zip::read::ArchiveOffset::Known(0),
    };
    let mut archive = zip::ZipArchive::with_config(config, file)?;
    if archive.len() > max_entries {
        return fail("too many ZIP entries");
    }
    archive.validate_header_consistency()?;
    let mut total = 0u64;
    for i in 0..archive.len() {
        let entry = archive.by_index_data(i)?;
        let name = entry.name()?;
        let kind = entry.unix_mode().unwrap_or(0) & 0o170000;
        if entry.enclosed_name().is_none()
            || name.contains(['\\', ':'])
            || name.len() > 4096
            || name.split('/').count() > 128
            || name.chars().any(char::is_control)
            || name
                .trim_end_matches('/')
                .split('/')
                .any(|s| matches!(s, "" | ".."))
            || !matches!(kind, 0 | 0o040000 | 0o100000)
            || entry.encrypted()
            || (entry.is_dir() && entry.size() != 0)
        {
            return fail("unsafe ZIP entry");
        }
        total = total.checked_add(entry.size()).ok_or("ZIP size overflow")?;
        if total > max_bytes {
            return fail("expanded ZIP exceeds size limit");
        }
    }
    fs::create_dir(dest)?;
    for i in 0..archive.len() {
        let mut entry = archive.by_index(i)?;
        let path = dest.join(entry.enclosed_name().ok_or("unsafe ZIP entry")?);
        if entry.is_dir() {
            fs::create_dir_all(path)?;
            continue;
        }
        fs::create_dir_all(path.parent().ok_or("invalid ZIP path")?)?;
        let mut out = File::create_new(&path)?;
        let size = entry.size();
        if io::copy(&mut (&mut entry).take(size + 1), &mut out)? != size {
            return fail("invalid expanded size");
        }
        out.set_permissions(Permissions::from_mode(0o644))?;
    }
    // Set directory permissions explicitly even with a restrictive caller umask.
    public_directories(dest)?;
    Ok(())
}

fn public_directories(path: &Path) -> Result<()> {
    fs::set_permissions(path, Permissions::from_mode(0o755))?;
    for child in fs::read_dir(path)? {
        let child = child?;
        if child.file_type()?.is_dir() {
            public_directories(&child.path())?;
        }
    }
    Ok(())
}
