use super::{fail, files, valid_name, Api, Result};
use std::collections::BTreeMap;
use std::path::{Path, PathBuf};

pub(super) struct Paths {
    pub home: PathBuf,
    pub root: Option<PathBuf>,
    pub state: PathBuf,
    pub conf: PathBuf,
    pub search: Vec<PathBuf>,
}
impl Paths {
    pub fn environment() -> Result<Self> {
        let home = PathBuf::from(std::env::var_os("HOME").ok_or("HOME is missing")?);
        files::absolute(&home)?;
        let path = |key, default: &str| {
            std::env::var_os(key)
                .map(PathBuf::from)
                .unwrap_or_else(|| home.join(default))
        };
        let conf = path("KATANA_UPDATE_CONF", ".config/katana/update.conf");
        let state = path("KATANA_UPDATE_STATE_DIR", ".local/state/katana/update");
        for p in [&conf, &state] {
            files::absolute(p)?
        }
        let root = std::env::var_os("KATANA_ROOT").map(PathBuf::from);
        if let Some(p) = &root {
            files::absolute(p)?
        }
        let search = std::env::split_paths(&std::env::var_os("PATH").unwrap_or_default()).collect();
        Ok(Self {
            home,
            root,
            state,
            conf,
            search,
        })
    }
}
#[derive(Default)]
pub(super) struct Component {
    pub name: String,
    values: BTreeMap<String, String>,
    explicit: bool,
}
impl Component {
    pub fn get(&self, key: &str) -> &str {
        self.values.get(key).map_or("", String::as_str)
    }
    pub fn path(&self, api: &Api, key: &str) -> Result<PathBuf> {
        let value = self.get(key);
        let p = if value == "~" {
            api.paths.home.clone()
        } else if let Some(tail) = value.strip_prefix("~/") {
            api.paths.home.join(tail.trim_start_matches('/'))
        } else {
            PathBuf::from(value)
        };
        if !p.as_os_str().is_empty() {
            files::absolute(&p)?
        }
        Ok(p)
    }
    pub fn yes(&self, key: &str) -> bool {
        matches!(self.get(key), "yes" | "true" | "on" | "1")
    }
}
pub(super) fn components(api: &Api) -> Result<Vec<Component>> {
    let mut list = Vec::new();
    let mut add = |name: &str, pairs: &[(&str, &str)]| {
        list.push(Component {
            name: name.into(),
            values: pairs
                .iter()
                .map(|(k, v)| (k.to_string(), v.to_string()))
                .collect(),
            explicit: false,
        });
    };
    add(
        "klipper",
        &[
            ("type", "git_repo"),
            ("path", "~/klipper"),
            ("service", "klipper"),
            ("venv", "~/klippy-env"),
            ("requirements", "scripts/klippy-requirements.txt"),
        ],
    );
    add(
        "fluxraker",
        &[
            ("type", "git_repo"),
            ("path", "~/FLUXRAKER"),
            ("needs_build", "yes"),
        ],
    );
    add(
        "horizon",
        &[
            ("type", "web"),
            ("path", "~/horizon"),
            ("releases", "https://github.com/Extrutex/HORIZON/releases"),
            ("asset", "horizon.zip"),
        ],
    );
    add(
        "katana",
        &[
            ("type", "git_repo"),
            (
                "path",
                api.paths
                    .root
                    .as_deref()
                    .and_then(Path::to_str)
                    .unwrap_or(""),
            ),
        ],
    );
    let conf = api.text(&api.paths.conf, 1 << 20)?.unwrap_or_default();
    let mut section: Option<usize> = None;
    for (i, line) in conf.lines().enumerate() {
        let line = line.trim();
        if line.is_empty() || line.starts_with(['#', ';']) {
            continue;
        }
        let warn = |s: &str| eprintln!("update-api: {}:{}: {s}", api.paths.conf.display(), i + 1);
        if let Some(name) = line
            .strip_prefix('[')
            .and_then(|s| s.strip_suffix(']'))
            .filter(|n| !n.contains(']'))
        {
            if !valid_name(name) {
                warn(&format!(
                    "invalid component name '[{name}]' – section ignored"
                ));
                section = None;
                continue;
            }
            let idx = if let Some(idx) = list.iter().position(|c| c.name == name) {
                idx
            } else {
                if list.len() >= 4096 {
                    return fail("too many components in update.conf");
                }
                list.push(Component {
                    name: name.into(),
                    ..Default::default()
                });
                list.len() - 1
            };
            section = Some(idx);
            list[idx].explicit = true;
            continue;
        }
        let Some(idx) = section else {
            warn("entry outside of a section ignored");
            continue;
        };
        let Some((key, value)) = line.split_once('=') else {
            warn("line without '=' ignored");
            continue;
        };
        let key = key.trim_end();
        if matches!(
            key,
            "path"
                | "type"
                | "service"
                | "venv"
                | "requirements"
                | "build"
                | "needs_build"
                | "releases"
                | "asset"
                | "enabled"
        ) {
            list[idx]
                .values
                .insert(key.into(), value.trim_start().replace('\t', " "));
        } else {
            warn(&format!("unknown key '{key}' ignored"))
        }
    }
    let mut reported = Vec::new();
    for c in list {
        if c.values.contains_key("enabled") && !c.yes("enabled") {
            continue;
        }
        let p = c.path(api, "path")?;
        // A standalone binary has no source checkout unless the caller
        // selects one. The bridge always supplies its physical checkout.
        if !c.explicit && p.as_os_str().is_empty() {
            continue;
        }
        if c.get("service").split_whitespace().any(|s| {
            s.len() > 255
                || !s.as_bytes()[0].is_ascii_alphanumeric()
                || !s
                    .bytes()
                    .all(|b| b.is_ascii_alphanumeric() || b"@_.-".contains(&b))
        }) {
            return fail(format!("{}: invalid service name", c.name));
        }
        if c.explicit
            || api.fs.kind(&p)?.is_some()
            || api.fs.kind(&super::old_bundle(&p))?.is_some()
            || (c.get("type") == "web" && api.fs.kind(&api.state(&c, "webswap"))?.is_some())
        {
            reported.push(c)
        }
    }
    Ok(reported)
}
