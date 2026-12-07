use super::{
    fail,
    host::{Admin, Enablement},
    kind, Options, Result,
};
use crate::install_klipper::MoonrakerEndpoint;
use md5::{Digest, Md5};
use std::collections::BTreeSet;
use std::fs;
use std::io::Read;
use std::net::IpAddr;
use std::os::unix::fs::OpenOptionsExt;
use std::path::{Path, PathBuf};

pub struct Plan {
    pub port: u16,
    pub kept_default: bool,
    cfg: PathBuf,
    link: PathBuf,
    default: PathBuf,
    probe_config: String,
    final_config: String,
    old_cfg: bool,
    old_link: bool,
    nonce: String,
    write_link: bool,
    disable_default: bool,
}

const SITE_LIMIT: u64 = 8 << 20;

fn read_site(path: &Path) -> std::io::Result<String> {
    crate::install_path::read_text(path, SITE_LIMIT)
}

// Only replace or roll back the plain site file this transaction published.
fn verify_published_site(path: &Path, expected: &str) -> Result<()> {
    let file = fs::OpenOptions::new()
        .read(true)
        .custom_flags(libc::O_NOFOLLOW | libc::O_NONBLOCK)
        .open(path)
        .map_err(|e| format!("cannot verify published site {}: {e}", path.display()))?;
    if file.metadata()?.is_file() {
        let mut bytes = Vec::new();
        file.take(expected.len() as u64 + 1)
            .read_to_end(&mut bytes)?;
        if bytes == expected.as_bytes() {
            return Ok(());
        }
    }
    fail(format!(
        "nginx site changed during activation: {}",
        path.display()
    ))
}

#[derive(Clone, Copy, Eq, Ord, PartialEq, PartialOrd)]
struct Listener {
    // An unresolved name, like a wildcard, cannot prove a disjoint bind.
    address: Option<IpAddr>,
    port: u16,
    transport: Transport,
}

impl Listener {
    fn parse(addr: &str, transport: Transport) -> Result<Self> {
        let (host, port) = if addr.ends_with(']') {
            (addr, "80")
        } else if let Some(pair) = addr.rsplit_once(':') {
            pair
        } else if addr.contains(['$', '\\'])
            || addr.bytes().all(|b| b.is_ascii_digit() || b == b'-')
        {
            ("*", addr)
        } else {
            (addr, "80")
        };
        let host = host
            .strip_prefix('[')
            .and_then(|s| s.strip_suffix(']'))
            .unwrap_or(host);
        Ok(Self {
            address: host.parse::<IpAddr>().ok().map(|ip| ip.to_canonical()),
            port: port
                .parse()
                .map_err(|_| format!("cannot select a port: unsupported nginx listener {addr}"))?,
            transport,
        })
    }

    fn conflicts(self, moonraker: MoonrakerEndpoint) -> bool {
        self.transport == Transport::Tcp
            && self.port == moonraker.port
            && match (self.address, moonraker.bind) {
                (Some(a), Some(b)) => a.is_unspecified() || b.is_unspecified() || a == b,
                _ => true,
            }
    }
}

fn unresolved_include<T>(pattern: &str) -> Result<T> {
    fail(format!(
        "cannot select a port: unresolved nginx include '{pattern}'; inspect its listeners before retrying"
    ))
}

#[derive(Clone, Copy, Eq, Ord, PartialEq, PartialOrd)]
enum Transport {
    Tcp,
    Udp,
}

// Track each server separately: an explicit listener in one block says
// nothing about the default port of its neighbour.
fn used_ports(
    text: &str,
    used: &mut BTreeSet<Listener>,
    mut include: impl FnMut(&str) -> Result<()>,
) -> Result<()> {
    let mut blocks = Vec::new();
    let mut words = Vec::new();
    let mut word = String::new();
    let mut quote = None;
    let mut chars = text.chars().peekable();
    while let Some(c) = chars.next() {
        if c == '\\' {
            let escaped = chars
                .next()
                .ok_or("cannot select a port: trailing nginx escape")?;
            // nginx consumes an escaped delimiter as part of this word. It
            // retains the backslash for escapes such as a regex's literal dot.
            match escaped {
                '"' | '\'' | '\\' => word.push(escaped),
                't' => word.push('\t'),
                'r' => word.push('\r'),
                'n' => word.push('\n'),
                _ => {
                    word.push('\\');
                    word.push(escaped);
                }
            }
            continue;
        }
        if let Some(q) = quote {
            if c == q {
                quote = None;
                words.push(std::mem::take(&mut word));
            } else {
                word.push(c);
            }
            continue;
        }
        match c {
            '"' | '\'' if word.is_empty() => quote = Some(c),
            '#' if word.is_empty() => {
                chars.by_ref().take_while(|&c| c != '\n').for_each(drop);
            }
            // In an unquoted word, ${ opens a variable and } is literal.
            '$' if chars.next_if_eq(&'{').is_some() => word.push_str("${"),
            '}' if !word.is_empty() => word.push(c),
            ' ' | '\t' | '\r' | '\n' | ';' | '{' | '}' => {
                if !word.is_empty() {
                    words.push(std::mem::take(&mut word));
                }
                let directive = words.first().map(String::as_str);
                match c {
                    '{' => blocks.push((directive == Some("server")).then_some(false)),
                    '}' => {
                        if !words.is_empty() {
                            return fail("cannot select a port: incomplete nginx directive");
                        }
                        if blocks
                            .pop()
                            .ok_or("cannot select a port: unmatched nginx brace")?
                            == Some(false)
                        {
                            used.insert(Listener::parse("80", Transport::Tcp)?);
                        }
                    }
                    ';' if directive == Some("listen") => {
                        if let Some(Some(listens)) = blocks.last_mut() {
                            *listens = true;
                        }
                        let addr = words
                            .get(1)
                            .ok_or("cannot select a port: missing listen address")?;
                        if !addr.starts_with("unix:") {
                            let transport = if words[2..]
                                .iter()
                                .any(|arg| matches!(arg.as_str(), "udp" | "quic"))
                            {
                                Transport::Udp
                            } else {
                                Transport::Tcp
                            };
                            used.insert(Listener::parse(addr, transport)?);
                        }
                    }
                    ';' if directive == Some("include") => match &words[..] {
                        [_, pattern] => include(pattern)?,
                        _ => return unresolved_include(&words[1..].join(" ")),
                    },
                    ';' => {}
                    _ => continue,
                }
                words.clear();
            }
            _ => word.push(c),
        }
    }
    if quote.is_some() || !blocks.is_empty() || !words.is_empty() || !word.is_empty() {
        return fail("cannot select a port: incomplete nginx configuration");
    }
    Ok(())
}

const PROBE_PREFIX: &str = "    location = /.katana-install { return 200 ";

fn render_site(
    o: &Options,
    port: u16,
    (host, moonraker_port): (&str, u16),
    nonce: Option<&str>,
) -> String {
    let listener = if port == 80 {
        "80 default_server".to_owned()
    } else {
        port.to_string()
    };
    format!(
        include_str!("site.conf"),
        ui = o.ui,
        moonraker_host = host,
        moonraker_port = moonraker_port,
        listener = listener,
        root = o.web().display(),
        logs = o.logs.display(),
        probe_location =
            nonce.map_or_else(String::new, |n| format!("{PROBE_PREFIX}\"{n}\"; }}\n\n"))
    )
}

// Only trust the listener and proxy target after the complete template matches.
fn managed_site<'a>(o: &Options, site: &'a str) -> Option<(u16, (&'a str, u16))> {
    let listener = site
        .lines()
        .find_map(|line| line.strip_prefix("    listen "))?;
    let port = listener
        .strip_suffix(';')?
        .split_whitespace()
        .next()?
        .parse()
        .ok()?;
    let nonce = site.lines().find_map(|line| {
        let value = line
            .strip_prefix(PROBE_PREFIX)?
            .strip_prefix('"')?
            .strip_suffix("\"; }")?;
        (value.len() == 32 && value.bytes().all(|b| b.is_ascii_hexdigit())).then_some(value)
    });
    let upstream = site.lines().find_map(|line| {
        let (host, port) = line
            .strip_prefix("        proxy_pass http://")?
            .strip_suffix(';')?
            .rsplit_once(':')?;
        let port = port.parse::<u16>().ok()?;
        (port != 0 && matches!(host, "localhost" | "127.0.0.1" | "[::1]")).then_some((host, port))
    })?;
    (port >= 80 && site == render_site(o, port, upstream, nonce)).then_some((port, upstream))
}

impl Plan {
    pub fn read(
        o: &Options,
        admin: &dyn Admin,
        overwrite: bool,
        provisioning: bool,
    ) -> Result<Self> {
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
                    read_site(&default)
                        .is_ok_and(|bytes| format!("{:x}", Md5::digest(bytes.as_bytes())) == want)
                }));
        let mut used = BTreeSet::new();
        // These listeners go away during UI activation, after Moonraker starts.
        let mut retiring = BTreeSet::new();
        let pending_package = provisioning && o.nginx == admin.nginx_package_dir();
        let package_config = |name| -> Result<String> {
            let path = o.nginx.join(name);
            match read_site(&path) {
                Ok(text) => Ok(text),
                Err(e)
                    if e.kind() == std::io::ErrorKind::NotFound
                        && pending_package
                        && kind(&path)?.is_none() =>
                {
                    Ok(String::new())
                }
                Err(e) => fail(format!(
                    "cannot select a port: cannot read nginx configuration {}: {e}",
                    path.display()
                )),
            }
        };
        let mut includes = BTreeSet::new();
        used_ports(&package_config("nginx.conf")?, &mut used, |pattern| {
            includes.insert(pattern.to_owned());
            Ok(())
        })?;
        let conf = o.nginx.join("conf.d");
        let modules = o.nginx.join("modules-enabled");
        let include_dirs = [(&enabled, "*"), (&conf, "*.conf"), (&modules, "*.conf")];
        for pattern in includes {
            let path = o.nginx.join(&pattern);
            // nginx applies globbing to the full path, including the prefix.
            if o.nginx.to_string_lossy().contains(['*', '?', '[']) {
                return unresolved_include(&pattern);
            }
            if path == o.nginx.join("mime.types") {
                used_ports(
                    &package_config("mime.types")?,
                    &mut used,
                    unresolved_include,
                )?;
                continue;
            }
            let Some((dir, _)) = include_dirs
                .iter()
                .find(|(dir, glob)| path == dir.join(glob))
            else {
                return unresolved_include(&pattern);
            };
            let sites = *dir == &enabled;
            if kind(dir)?.is_none() {
                continue;
            }
            for item in fs::read_dir(dir)? {
                let item = item?;
                let name = item.file_name();
                let name = name.to_string_lossy();
                if name.starts_with('.') || (!sites && !name.ends_with(".conf")) {
                    continue;
                }
                let replaced = sites && (name == o.ui || (disable_default && name == "default"));
                if replaced && !o.unattended {
                    continue;
                }
                let path = item.path();
                let text = read_site(&path).map_err(|e| {
                    format!(
                        "cannot select a port: cannot inspect nginx include {}: {e}",
                        path.display()
                    )
                })?;
                let listeners = if replaced { &mut retiring } else { &mut used };
                used_ports(&text, listeners, unresolved_include)?;
            }
        }
        let existing = old_cfg
            .map(|_| crate::install_path::read_bytes(&cfg, SITE_LIMIT))
            .transpose()?;
        let managed = existing
            .as_deref()
            .and_then(|bytes| std::str::from_utf8(bytes).ok())
            .and_then(|site| managed_site(o, site));
        let upstream = if o.unattended {
            let moonraker = o.moonraker.ok_or("missing verified Moonraker endpoint")?;
            if used
                .iter()
                .chain(&retiring)
                .any(|listener| listener.conflicts(moonraker))
            {
                return fail(format!(
                    "nginx already listens on Moonraker port {}",
                    moonraker.port
                ));
            }
            (moonraker.proxy_host(), moonraker.port)
        } else {
            managed
                .map(|(_, upstream)| upstream)
                .unwrap_or(("localhost", 7125))
        };
        // Keep UI port allocation conservative across both transports.
        let mut used: BTreeSet<u16> = used.into_iter().map(|listener| listener.port).collect();
        used.insert(upstream.1);
        let managed_port = managed.map(|(port, _)| port);
        let port = managed_port
            .filter(|p| !used.contains(p))
            .or_else(|| (80..=u16::MAX).find(|p| !used.contains(p)))
            .ok_or("no available port")?;
        let changed_site = old_cfg.is_some() && managed != Some((port, upstream));
        let mut random = [0; 16];
        fs::File::open("/dev/urandom")?.read_exact(&mut random)?;
        let nonce = format!("{:032x}", u128::from_be_bytes(random));
        let probe_config = render_site(o, port, upstream, Some(&nonce));
        let final_config = render_site(o, port, upstream, None);
        let write_link = old_link.is_none() || {
            let target = fs::read_link(&link)?;
            target != cfg && target != Path::new("../sites-available").join(&o.ui)
        };
        if !overwrite && (changed_site || (write_link && old_link.is_some())) {
            return fail(
                "replacing the existing nginx site requires KATANA_ALLOW_DESTRUCTIVE=overwrite",
            );
        }
        if crate::system::interrupted() {
            return fail("installation cancelled");
        }
        Ok(Self {
            port,
            kept_default: default_link && !disable_default,
            cfg,
            link,
            default,
            probe_config,
            final_config,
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
        let mut published = None;
        let (mut link_changed, mut disabled) = (false, false);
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
            let publish = |config: &str, previous: Option<&str>| -> Result<()> {
                let new = tx.join("new-site");
                admin.run("tee", &[&new], Some(config.as_bytes()))?;
                cmd("chmod", &["0644".as_ref(), &new])?;
                if let Some(expected) = previous {
                    verify_published_site(&self.cfg, expected)?;
                }
                move_to(&new, &self.cfg)
            };
            publish(&self.probe_config, None)?;
            published = Some(self.probe_config.as_str());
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
            admin.verify_site(self.port, index, Some(&self.nonce))?;
            publish(&self.final_config, published)?;
            published = Some(self.final_config.as_str());
            validate()?;
            service("reload")?;
            admin.verify_site(self.port, index, None)
        })();
        if let Err(cause) = apply {
            return crate::system::defer_cancellation(|| {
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
                if let Some(expected) = published {
                    restore(verify_published_site(&self.cfg, expected).and_then(|()| {
                        if self.old_cfg {
                            move_to(&tx.join("old-site"), &self.cfg)
                        } else {
                            remove(&self.cfg)
                        }
                    }));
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
                fail(format!(
                    "{cause}; nginx configuration restored to its previous state"
                ))
            });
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
