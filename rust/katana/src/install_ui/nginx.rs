use super::{
    fail,
    host::{Admin, Enablement},
    kind, Options, Result,
};
use md5::{Digest, Md5};
use std::collections::BTreeSet;
use std::fs;
use std::io::Read;
use std::path::{Path, PathBuf};

pub struct Plan {
    pub port: u16,
    pub kept_default: bool,
    cfg: PathBuf,
    link: PathBuf,
    default: PathBuf,
    config: String,
    old_cfg: bool,
    old_link: bool,
    nonce: String,
    write_link: bool,
    disable_default: bool,
}

fn read_site(path: &Path) -> std::io::Result<String> {
    if !fs::metadata(path)?.is_file() {
        return Err(std::io::Error::other(format!(
            "expected a regular nginx config at {}",
            path.display()
        )));
    }
    fs::read_to_string(path)
}

// Track each server separately: an explicit listener in one block says
// nothing about the default port of its neighbour. Unresolved includes or
// syntax outside this inspection reserve 80 rather than claiming its default.
fn used_ports(text: &str, used: &mut BTreeSet<u16>, scanned_includes: &[PathBuf], nginx: &Path) {
    let mut blocks = Vec::new();
    let mut words = Vec::new();
    let mut word = String::new();
    let mut quote = None;
    let mut chars = text.chars();
    while let Some(c) = chars.next() {
        if c == '\\' {
            // Escapes can alter token boundaries or spell directive names.
            used.insert(80);
            word.extend(chars.next());
            continue;
        }
        if let Some(q) = quote {
            if c == q {
                quote = None;
            } else {
                word.push(c);
            }
            continue;
        }
        match c {
            '"' | '\'' => quote = Some(c),
            '#' if word.is_empty() => {
                chars.by_ref().take_while(|&c| c != '\n').for_each(drop);
            }
            c if c.is_ascii_whitespace() || matches!(c, ';' | '{' | '}') => {
                if c == '{' && word.ends_with('$') {
                    // Braced variable expansion is outside this block grammar.
                    used.insert(80);
                }
                if !word.is_empty() {
                    words.push(std::mem::take(&mut word));
                }
                let directive = words.first().map(String::as_str);
                match c {
                    '{' => blocks.push((directive == Some("server")).then_some(false)),
                    '}' => {
                        if !words.is_empty() || matches!(blocks.pop(), Some(Some(false)) | None) {
                            used.insert(80);
                        }
                    }
                    ';' if directive == Some("listen") => {
                        if let Some(Some(listens)) = blocks.last_mut() {
                            *listens = true;
                        }
                        let addr = words.get(1).map_or("", String::as_str);
                        if !addr.starts_with("unix:") {
                            used.insert(
                                addr.rsplit(':')
                                    .next()
                                    .and_then(|p| p.parse().ok())
                                    .unwrap_or(80),
                            );
                        }
                    }
                    ';' if directive == Some("include") => {
                        if words.len() != 2 || !scanned_includes.contains(&nginx.join(&words[1])) {
                            used.insert(80);
                        }
                    }
                    ';' => {}
                    _ => continue,
                }
                words.clear();
            }
            _ => word.push(c),
        }
    }
    if quote.is_some() || !blocks.is_empty() || !words.is_empty() || !word.is_empty() {
        used.insert(80);
    }
}

impl Plan {
    pub fn read(o: &Options, admin: &dyn Admin, overwrite: bool) -> Result<Self> {
        let available = o.nginx.join("sites-available");
        let enabled = o.nginx.join("sites-enabled");
        for path in [&available, &enabled] {
            if kind(path)?.is_some_and(|t| !t.is_dir()) {
                return fail(format!("expected a plain directory: {}", path.display()));
            }
        }
        let cfg = available.join(&o.ui);
        let link = enabled.join(&o.ui);
        let default = enabled.join("default");
        let old_cfg = kind(&cfg)?;
        let old_link = kind(&link)?;
        if old_cfg.is_some_and(|t| !t.is_file()) || old_link.is_some_and(|t| !t.is_symlink()) {
            return fail("expected a regular available site and an enabled symlink");
        }
        let default_link = kind(&default)?.is_some_and(|t| t.is_symlink());
        let disable_default = default_link
            && (overwrite
                || admin.default_digest().is_some_and(|want| {
                    fs::read(&default)
                        .is_ok_and(|bytes| format!("{:x}", Md5::digest(bytes)) == want)
                }));
        let mut used = BTreeSet::new();
        let conf = o.nginx.join("conf.d");
        let modules = o.nginx.join("modules-enabled");
        let mime = o.nginx.join("mime.types");
        let mut scanned_includes = vec![
            enabled.join("*"),
            conf.join("*.conf"),
            modules.join("*.conf"),
        ];
        if let Ok(text) = read_site(&mime) {
            used_ports(&text, &mut used, &[], &o.nginx);
            scanned_includes.push(mime);
        }
        match read_site(&o.nginx.join("nginx.conf")) {
            Ok(text) => used_ports(&text, &mut used, &scanned_includes, &o.nginx),
            Err(_) => {
                used.insert(80);
            }
        }
        for (dir, sites) in [(&enabled, true), (&conf, false), (&modules, false)] {
            if kind(dir)?.is_none() {
                continue;
            }
            for item in fs::read_dir(dir)? {
                let item = item?;
                let name = item.file_name();
                let name = name.to_string_lossy();
                if name.starts_with('.')
                    || (sites && (name == o.ui || (disable_default && name == "default")))
                    || (!sites && !name.ends_with(".conf"))
                {
                    continue;
                }
                match read_site(&item.path()) {
                    Ok(text) => used_ports(&text, &mut used, &[], &o.nginx),
                    Err(e)
                        if e.kind() == std::io::ErrorKind::NotFound
                            && item.file_type()?.is_symlink() =>
                    {
                        used.insert(80);
                    }
                    Err(e) => return Err(e.into()),
                }
            }
        }
        let port = (80..=u16::MAX)
            .find(|p| !used.contains(p))
            .ok_or("no available port")?;
        let listener = if port == 80 {
            "80 default_server".to_owned()
        } else {
            port.to_string()
        };
        const PROBE_PREFIX: &str = "    location = /.katana-install { return 200 ";
        let render = |nonce: Option<&str>| {
            format!(
                include_str!("site.conf"),
                ui = o.ui,
                listener = listener,
                root = o.web().display(),
                logs = o.logs.display(),
                probe_location =
                    nonce.map_or_else(String::new, |n| format!("{PROBE_PREFIX}\"{n}\"; }}\n\n"))
            )
        };
        // Consent covers changes to the site. Rotating our own probe marker
        // is safe only when every byte of the previous template matches.
        let mut changed_site = false;
        if old_cfg.is_some() {
            let previous = fs::read(&cfg)?;
            let previous_nonce = std::str::from_utf8(&previous).ok().and_then(|cfg| {
                cfg.lines().find_map(|line| {
                    let value = line
                        .strip_prefix(PROBE_PREFIX)?
                        .strip_prefix('"')?
                        .strip_suffix("\"; }")?;
                    (value.len() == 32 && value.bytes().all(|b| b.is_ascii_hexdigit()))
                        .then_some(value)
                })
            });
            changed_site = previous != render(previous_nonce).as_bytes();
        }
        let mut random = [0; 16];
        fs::File::open("/dev/urandom")?.read_exact(&mut random)?;
        let nonce = format!("{:032x}", u128::from_be_bytes(random));
        let config = render(Some(&nonce));
        let write_link = old_link.is_none() || {
            let target = fs::read_link(&link)?;
            target != cfg && target != Path::new("../sites-available").join(&o.ui)
        };
        if !overwrite && (changed_site || (write_link && old_link.is_some())) {
            return fail(
                "replacing the existing nginx site requires KATANA_ALLOW_DESTRUCTIVE=overwrite",
            );
        }
        Ok(Self {
            port,
            kept_default: default_link && !disable_default,
            cfg,
            link,
            default,
            config,
            old_cfg: old_cfg.is_some(),
            old_link: old_link.is_some(),
            nonce,
            write_link,
            disable_default,
        })
    }

    // The transaction directory is root-owned. A backup (including
    // mode, ownership and symlink spelling) survives until activation succeeds.
    pub fn activate(&self, admin: &dyn Admin, tx: &Path, nginx: &Path, index: &Path) -> Result<()> {
        let cmd = |program, args: &[&Path]| admin.run(program, args, None);
        let save = |src: &Path, name: &str| {
            cmd("cp", &["-a".as_ref(), "--".as_ref(), src, &tx.join(name)])
        };
        let move_to =
            |src: &Path, dst: &Path| cmd("mv", &["-Tf".as_ref(), "--".as_ref(), src, dst]);
        let remove = |path: &Path| cmd("rm", &["-f".as_ref(), "--".as_ref(), path]);
        let validate = || {
            cmd(
                "nginx",
                &["-t".as_ref(), "-c".as_ref(), &nginx.join("nginx.conf")],
            )
        };
        let service = |verb: &str| cmd("systemctl", &[verb.as_ref(), "nginx".as_ref()]);
        let state = admin.service_state()?;
        let (mut cfg_changed, mut link_changed, mut disabled) = (false, false, false);
        let (mut enabling, mut starting, mut reloading) = (false, false, false);
        let mut created_dirs = Vec::new();
        let apply = (|| -> Result<()> {
            for site_dir in ["sites-available", "sites-enabled"] {
                let path = nginx.join(site_dir);
                if kind(&path)?.is_none() {
                    cmd(
                        "mkdir",
                        &["-m".as_ref(), "0755".as_ref(), "--".as_ref(), &path],
                    )?;
                    created_dirs.push(path);
                }
            }
            if self.old_cfg {
                save(&self.cfg, "old-site")?;
            }
            let new = tx.join("new-site");
            admin.run("tee", &[&new], Some(self.config.as_bytes()))?;
            cmd("chmod", &["0644".as_ref(), &new])?;
            move_to(&new, &self.cfg)?;
            cfg_changed = true;
            if self.write_link {
                if self.old_link {
                    save(&self.link, "old-link")?;
                }
                let new = tx.join("new-link");
                cmd("ln", &["-s".as_ref(), "--".as_ref(), &self.cfg, &new])?;
                move_to(&new, &self.link)?;
                link_changed = true;
            }
            if self.disable_default {
                move_to(&self.default, &tx.join("default"))?;
                disabled = true;
            }
            validate()?;
            if state.enablement != Enablement::PersistentOrImplicit {
                enabling = true;
                service("enable")?;
            }
            if !state.active {
                starting = true;
                service("start")?;
            }
            reloading = true;
            service("reload")?;
            admin.verify_site(self.port, index, &self.nonce)
        })();
        if let Err(cause) = apply {
            let mut errors = Vec::new();
            let mut restore = |res: Result<()>| {
                if let Err(e) = res {
                    errors.push(e.to_string());
                }
            };
            if disabled {
                restore(move_to(&tx.join("default"), &self.default));
            }
            if link_changed {
                restore(if self.old_link {
                    move_to(&tx.join("old-link"), &self.link)
                } else {
                    remove(&self.link)
                });
            }
            if cfg_changed {
                restore(if self.old_cfg {
                    move_to(&tx.join("old-site"), &self.cfg)
                } else {
                    remove(&self.cfg)
                });
            }
            for dir in created_dirs.iter().rev() {
                restore(cmd("rmdir", &["--".as_ref(), dir]));
            }
            let valid = validate();
            if state.active && reloading && valid.is_ok() {
                restore(service("reload"));
            }
            restore(valid);
            if starting {
                restore(service("stop"));
            }
            if enabling {
                restore(service("disable"));
                if state.enablement == Enablement::Runtime {
                    restore(cmd(
                        "systemctl",
                        &["--runtime".as_ref(), "enable".as_ref(), "nginx".as_ref()],
                    ));
                }
            }
            if !errors.is_empty() {
                return Err(Box::new(RollbackFailure(format!(
                    "{cause}; rollback failed: {}; backups at {}",
                    errors.join(", "),
                    tx.display()
                ))));
            }
            return fail(format!(
                "{cause}; nginx configuration restored to its previous state"
            ));
        }
        Ok(())
    }
}

#[derive(Debug)]
pub struct RollbackFailure(pub(super) String);
impl std::fmt::Display for RollbackFailure {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        self.0.fmt(f)
    }
}
impl std::error::Error for RollbackFailure {}
