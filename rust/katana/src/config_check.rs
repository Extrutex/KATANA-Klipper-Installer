//! Read-only config validation. Python's config_check remains the behavioural reference.
//! Includes are checked for existence, not expanded or interpreted as machine commands.

use crate::report::{Check, Report};
use std::collections::BTreeMap;
use std::path::{Path, PathBuf};

#[derive(Default)]
pub struct Options {
    pub moonraker: Option<PathBuf>,
    pub printer: Option<PathBuf>,
    pub json: bool,
}

impl Options {
    pub fn parse(args: &[String]) -> Result<Self, String> {
        let mut options = Self::default();
        let mut args = args.iter();
        while let Some(arg) = args.next() {
            match arg.as_str() {
                "--json" => options.json = true,
                "--printer" | "--moonraker" => {
                    let value = args
                        .next()
                        .filter(|v| !v.starts_with("--") && !v.is_empty())
                        .ok_or_else(|| format!("{arg} requires a path"))?;
                    let dest = if arg == "--printer" {
                        &mut options.printer
                    } else {
                        &mut options.moonraker
                    };
                    if dest.is_some() {
                        return Err(format!("{arg} specified more than once"));
                    }
                    *dest = Some(PathBuf::from(value));
                }
                _ => return Err(format!("unknown option: {arg}")),
            }
        }
        if options.printer.is_none() && options.moonraker.is_none() {
            return Err("at least one of --moonraker/--printer is required".into());
        }
        Ok(options)
    }
}

struct Section {
    name: String,
    values: BTreeMap<String, String>,
}

pub(crate) struct Config {
    sections: Vec<Section>,
}

impl Config {
    fn section(&self, name: &str) -> Option<&Section> {
        self.sections.iter().find(|s| s.name == name)
    }

    pub(crate) fn has_section(&self, name: &str) -> bool {
        self.section(name).is_some()
    }

    pub(crate) fn include_section(&self) -> Option<&str> {
        self.sections
            .iter()
            .map(|section| section.name.as_str())
            .find(|name| {
                name.split_whitespace()
                    .next()
                    .is_some_and(|word| word.eq_ignore_ascii_case("include"))
            })
    }

    pub(crate) fn server_port(&self) -> Result<u16, String> {
        let server = self.section("server").ok_or("[server] section missing")?;
        // An explicitly empty port is invalid. Only an absent port has a default.
        let raw = server
            .values
            .get("port")
            .or_else(|| self.section("DEFAULT")?.values.get("port"))
            .map_or("7125", |s| s.trim());
        match number_literal(raw).and_then(|value| value.parse::<i64>().ok()) {
            Some(port @ 1..=65535) => Ok(port as u16),
            Some(port) => Err(format!("port {port} out of range 1-65535")),
            None => Err(format!("port is not a number: {raw:?}")),
        }
    }

    fn get(&self, section: &str, key: &str) -> &str {
        self.section(section)
            .and_then(|s| s.values.get(key))
            .or_else(|| self.section("DEFAULT").and_then(|s| s.values.get(key)))
            .map(|s| s.trim())
            .unwrap_or("")
    }

    fn count(&self) -> usize {
        self.sections.iter().filter(|s| s.name != "DEFAULT").count()
    }
}

/// INI subset used by ConfigParser: case-sensitive sections, case-insensitive options,
/// colon/equal delimiters, indentation-based continuations, literal percent/Jinja text.
pub(crate) fn parse(text: &str) -> Result<Config, String> {
    let mut config = Config {
        sections: Vec::new(),
    };
    let mut current: Option<usize> = None;
    let mut previous: Option<String> = None;
    let mut previous_indent = 0;
    for (index, line) in text.lines().enumerate() {
        let number = index + 1;
        let line = line.trim_end();
        // A # is an inline comment only at column zero or after whitespace.
        let mut end = line.len();
        let mut whitespace = true;
        for (i, c) in line.char_indices() {
            if c == '#' && whitespace {
                end = i;
                break;
            }
            whitespace = c.is_whitespace();
        }
        let value = line[..end].trim();
        if value.starts_with(';') || value.is_empty() {
            // ConfigParser keeps blank lines inside a multiline value; comments do not
            // change its indentation or terminate the preceding option.
            if value.is_empty() && line.trim().is_empty() {
                if let (Some(section), Some(key)) = (current, previous.as_ref()) {
                    config.sections[section]
                        .values
                        .get_mut(key)
                        .unwrap()
                        .push('\n');
                }
            }
            continue;
        }
        let indent = line.chars().take_while(|c| c.is_whitespace()).count();
        if let (Some(section), Some(key)) = (current, previous.as_ref()) {
            if indent > previous_indent {
                let content = config.sections[section].values.get_mut(key).unwrap();
                content.push('\n');
                content.push_str(value);
                continue;
            }
        }
        if value.starts_with('[') {
            let close = value
                .rfind(']')
                .ok_or_else(|| format!("syntax error: invalid section (line {number})"))?;
            let name = &value[1..close];
            if name.is_empty() {
                return Err(format!("syntax error: empty section (line {number})"));
            }
            if let Some(existing) = config.sections.iter().position(|s| s.name == name) {
                if name != "DEFAULT" {
                    return Err(format!("duplicate section [{name}] (line {number})"));
                }
                current = Some(existing);
            } else {
                config.sections.push(Section {
                    name: name.into(),
                    values: BTreeMap::new(),
                });
                current = Some(config.sections.len() - 1);
            }
            previous = None;
            continue;
        }
        let section = current
            .ok_or_else(|| format!("syntax error: option outside section (line {number})"))?;
        let delimiter = value
            .find(['=', ':'])
            .ok_or_else(|| format!("syntax error: expected option delimiter (line {number})"))?;
        let key = value[..delimiter].trim().to_lowercase();
        if key.is_empty() {
            return Err(format!("syntax error: empty option (line {number})"));
        }
        let section = &mut config.sections[section];
        if section.values.contains_key(&key) {
            return Err(format!(
                "duplicate option '{key}' in [{}] (line {number})",
                section.name
            ));
        }
        section
            .values
            .insert(key.clone(), value[delimiter + 1..].trim().into());
        previous = Some(key);
        previous_indent = indent;
    }
    Ok(config)
}

fn load(path: &Path, name: &'static str) -> Result<Config, Check> {
    let data = std::fs::read(path).map_err(|error| {
        Check::new(
            name,
            false,
            true,
            format!("cannot read {}: {error}", path.display()),
        )
    })?;
    parse_bytes(&data, name)
}

fn parse_bytes(data: &[u8], name: &'static str) -> Result<Config, Check> {
    parse(&String::from_utf8_lossy(data)).map_err(|error| Check::new(name, false, true, error))
}

fn syntax(name: &'static str, config: &Config) -> Check {
    Check::new(
        name,
        true,
        false,
        format!("parsed OK ({} sections)", config.count()),
    )
}

// Python's int/float accept digit separators only between decimal digits.
// Keep invalid forms such as 7__125, _7, 7_, 1_e3 and 1e_3 invalid.
fn number_literal(raw: &str) -> Option<String> {
    let bytes = raw.as_bytes();
    for (index, byte) in bytes.iter().enumerate() {
        if *byte == b'_'
            && (index == 0
                || index + 1 == bytes.len()
                || !bytes[index - 1].is_ascii_digit()
                || !bytes[index + 1].is_ascii_digit())
        {
            return None;
        }
    }
    Some(raw.replace('_', ""))
}

pub(crate) fn moonraker_snapshot(data: &[u8]) -> Report {
    Report {
        checks: moonraker(parse_bytes(data, "moonraker_syntax")),
    }
}

fn moonraker(parsed: Result<Config, Check>) -> Vec<Check> {
    let config = match parsed {
        Ok(c) => c,
        Err(c) => return vec![c],
    };
    let mut checks = vec![syntax("moonraker_syntax", &config)];
    if config.section("server").is_none() {
        checks.push(Check::new(
            "server_section",
            false,
            true,
            "[server] section missing".into(),
        ));
        return checks;
    }
    checks.push(Check::new(
        "server_section",
        true,
        false,
        "[server] present".into(),
    ));
    let port = config.server_port();
    let ok = port.is_ok();
    let detail = port.map(|p| format!("port = {p}")).unwrap_or_else(|e| e);
    checks.push(Check::new("server_port", ok, !ok, detail));
    let uds = config.get("server", "klippy_uds_address");
    if !uds.is_empty() {
        let parent = Path::new(uds)
            .parent()
            .filter(|p| !p.as_os_str().is_empty())
            .unwrap_or(Path::new("/"));
        let ok = parent.is_dir();
        let detail = if ok {
            format!("uds dir exists: {}", parent.display())
        } else {
            format!(
                "uds directory missing: {} (klipper not provisioned yet?)",
                parent.display()
            )
        };
        checks.push(Check::new("klippy_uds", ok, false, detail));
    }
    let auth = config.section("authorization").is_some();
    checks.push(Check::new(
        "authorization",
        auth,
        false,
        if auth {
            "[authorization] configured"
        } else {
            "no [authorization] section; authentication must be reviewed separately"
        }
        .into(),
    ));
    checks
}

const KINEMATICS: &[&str] = &[
    "cartesian",
    "corexy",
    "corexz",
    "hybrid_corexy",
    "hybrid_corexz",
    "generic_cartesian",
    "delta",
    "deltesian",
    "rotary_delta",
    "polar",
    "winch",
    "none",
];

fn printer_section(config: &Config) -> Vec<Check> {
    if config.section("printer").is_none() {
        return vec![Check::new(
            "printer_section",
            false,
            true,
            "[printer] section missing".into(),
        )];
    }
    let mut checks = vec![Check::new(
        "printer_section",
        true,
        false,
        "[printer] present".into(),
    )];
    let kin = config.get("printer", "kinematics");
    if kin.is_empty() {
        checks.push(Check::new(
            "kinematics",
            false,
            true,
            "kinematics not set".into(),
        ));
        return checks;
    }
    let known = KINEMATICS.contains(&kin);
    checks.push(Check::new(
        "kinematics",
        known,
        false,
        if known {
            format!("kinematics = {kin}")
        } else {
            format!("unknown kinematics {kin:?} (typo?)")
        },
    ));
    if kin != "none" {
        for option in ["max_velocity", "max_accel"] {
            let raw = config.get("printer", option);
            let (ok, detail) = match number_literal(raw).and_then(|value| value.parse::<f64>().ok())
            {
                Some(value) if value.is_finite() && value > 0.0 => {
                    (true, format!("{option} = {value}"))
                }
                Some(value) => (
                    false,
                    format!("{option} must be finite and positive, got {value}"),
                ),
                None => (false, format!("{option} missing or not a number: {raw:?}")),
            };
            checks.push(Check::new(option, ok, !ok, detail));
        }
    }
    checks
}

/// Python's non-recursive glob treats repeated stars as one and an unclosed
/// bracket as a literal. Normalize only outside character classes.
fn glob_component(value: &str) -> String {
    let chars: Vec<_> = value.chars().collect();
    let mut out = String::new();
    let mut i = 0;
    while i < chars.len() {
        match chars[i] {
            '*' => {
                out.push('*');
                while i < chars.len() && chars[i] == '*' {
                    i += 1;
                }
            }
            '[' => {
                let mut end = i + 1;
                if chars.get(end) == Some(&'!') {
                    end += 1;
                }
                if chars.get(end) == Some(&']') {
                    end += 1;
                }
                while end < chars.len() && chars[end] != ']' {
                    end += 1;
                }
                if end == chars.len() {
                    out.push_str("[[]");
                    i += 1;
                } else {
                    out.extend(&chars[i..=end]);
                    i = end + 1;
                }
            }
            c => {
                out.push(c);
                i += 1;
            }
        }
    }
    out
}

// ENOTDIR is 20 on the supported Linux hosts and the macOS development host.
// ErrorKind::NotADirectory would require Rust 1.83; the workspace MSRV is 1.80.
fn missing_path(error: &std::io::Error) -> bool {
    const ENOTDIR: i32 = 20;
    error.kind() == std::io::ErrorKind::NotFound || error.raw_os_error() == Some(ENOTDIR)
}

/// Expand one path component at a time: ** has no recursive meaning. The
/// config directory is always literal, including names with glob metacharacters.
/// Read errors are reported rather than silently turned into an empty glob.
fn include_count(base: &Path, target: &str) -> Result<usize, String> {
    let mut paths = vec![if Path::new(target).is_absolute() {
        PathBuf::from("/")
    } else {
        base.to_owned()
    }];
    for component in target.split('/').filter(|s| !s.is_empty()) {
        let mut next = Vec::new();
        if component.contains(['*', '?', '[']) {
            let pattern =
                glob::Pattern::new(&glob_component(component)).map_err(|e| e.to_string())?;
            for parent in paths {
                let entries = match std::fs::read_dir(&parent) {
                    Ok(entries) => entries,
                    Err(error) if missing_path(&error) => continue,
                    Err(error) => return Err(format!("{}: {error}", parent.display())),
                };
                for entry in entries {
                    let entry = entry.map_err(|e| e.to_string())?;
                    let name = entry.file_name();
                    let Some(name) = name.to_str() else { continue };
                    if name.starts_with('.') && !component.starts_with('.') {
                        continue;
                    }
                    if pattern.matches(name) {
                        next.push(entry.path());
                    }
                }
            }
        } else {
            for parent in paths {
                let path = parent.join(component);
                match std::fs::symlink_metadata(&path) {
                    Ok(_) => next.push(path),
                    Err(error) if missing_path(&error) => {}
                    Err(error) => return Err(format!("{}: {error}", path.display())),
                }
            }
        }
        paths = next;
    }
    if target.ends_with('/') {
        paths.retain(|path| path.is_dir());
    }
    Ok(paths.len())
}

fn includes(config: &Config, base: &Path) -> Vec<Check> {
    config
        .sections
        .iter()
        .filter_map(|s| s.name.strip_prefix("include "))
        .map(|target| {
            let target = target.trim();
            match include_count(base, target) {
                Ok(count) if count > 0 => Check::new(
                    "include",
                    true,
                    false,
                    format!("[include {target}] -> {count} file(s)"),
                ),
                Ok(_) if target.contains(['*', '?', '[']) => Check::new(
                    "include",
                    false,
                    false,
                    format!("[include {target}] matches nothing (wildcard, allowed)"),
                ),
                Ok(_) => Check::new(
                    "include",
                    false,
                    true,
                    format!("[include {target}] file not found"),
                ),
                Err(error) => Check::new(
                    "include",
                    false,
                    true,
                    format!("[include {target}] cannot resolve pattern: {error}"),
                ),
            }
        })
        .collect()
}

fn printer(path: &Path) -> Vec<Check> {
    let config = match load(path, "printer_syntax") {
        Ok(c) => c,
        Err(c) => return vec![c],
    };
    let mut checks = vec![syntax("printer_syntax", &config)];
    let absolute = if path.is_absolute() {
        path.to_owned()
    } else {
        match std::env::current_dir() {
            Ok(base) => base.join(path),
            Err(error) => {
                checks.push(Check::new(
                    "include",
                    false,
                    true,
                    format!("cannot resolve config directory: {error}"),
                ));
                return checks;
            }
        }
    };
    checks.extend(includes(
        &config,
        absolute.parent().unwrap_or(Path::new("/")),
    ));
    checks.extend(printer_section(&config));
    let mcus: Vec<_> = config
        .sections
        .iter()
        .filter(|s| s.name == "mcu" || s.name.starts_with("mcu "))
        .collect();
    if mcus.is_empty() {
        checks.push(Check::new("mcu", false, true, "no [mcu] section".into()));
    }
    for mcu in mcus {
        let serial = config.get(&mcu.name, "serial");
        let canbus = config.get(&mcu.name, "canbus_uuid");
        let (ok, detail) = if serial.is_empty() && canbus.is_empty() {
            (
                false,
                format!("[{}] has neither serial nor canbus_uuid", mcu.name),
            )
        } else if !serial.is_empty()
            && ["change-me", "changeme", "<", "xxx"]
                .iter()
                .any(|m| serial.to_lowercase().contains(m))
        {
            (
                false,
                format!("[{}] serial is a placeholder: {serial}", mcu.name),
            )
        } else {
            let via = if serial.is_empty() {
                format!("canbus {canbus}")
            } else {
                format!("serial {serial}")
            };
            (true, format!("[{}] via {via}", mcu.name))
        };
        checks.push(Check::new("mcu", ok, false, detail));
    }
    if !config
        .sections
        .iter()
        .any(|s| s.name.starts_with("stepper_"))
    {
        checks.push(Check::new(
            "steppers",
            false,
            false,
            "no [stepper_*] sections (ok only for none-kinematics or includes)".into(),
        ));
    }
    checks
}

pub fn run(options: &Options) -> Report {
    let mut checks = Vec::new();
    if let Some(path) = &options.moonraker {
        checks.extend(moonraker(load(path, "moonraker_syntax")));
    }
    if let Some(path) = &options.printer {
        checks.extend(printer(path));
    }
    Report { checks }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn multiline_jinja_comments_and_defaults() {
        let config = parse("[DEFAULT]\nmax_accel: 3000\n[printer]\nkinematics: corexy # note\nMAX_VELOCITY = 300\n[gcode_macro START]\ngcode:\n    {% set x = 50 %}\n\n    M117 {x} # message\n    G28 ; home\n").unwrap();
        assert_eq!(config.count(), 2);
        assert_eq!(config.get("printer", "max_accel"), "3000");
        assert_eq!(
            config.get("gcode_macro START", "gcode"),
            "{% set x = 50 %}\n\nM117 {x}\nG28 ; home"
        );
        assert!(printer_section(&config).iter().all(|c| c.ok));
    }

    #[test]
    fn section_names_preserve_include_character_classes() {
        let config =
            parse("[include conf.d/[ab].cfg] # bracket class\n[include conf.d/[!b].cfg]\n")
                .unwrap();
        assert!(config.section("include conf.d/[ab].cfg").is_some());
        assert!(config.section("include conf.d/[!b].cfg").is_some());
    }

    #[test]
    fn duplicate_sections_options_and_invalid_syntax_fail() {
        for text in [
            "[mcu]\n[mcu]\n",
            "[mcu]\nserial:x\nSERIAL:y\n",
            "serial:x\n",
            "[mcu]\nbroken\n",
            "[]\n",
            "[mcu\n",
            "[mcu]\n:x\n",
        ] {
            assert!(parse(text).is_err(), "accepted {text:?}");
        }
    }

    #[test]
    fn limits_must_be_finite_positive_and_present() {
        for limit in ["0", "-1", "NaN", "inf", "-inf", "1e999", "", "fast"] {
            let config = parse(&format!(
                "[printer]\nkinematics: corexy\nmax_velocity: {limit}\nmax_accel: 1\n"
            ))
            .unwrap();
            assert!(printer_section(&config)
                .iter()
                .any(|c| c.name == "max_velocity" && c.fatal));
        }
        let config = parse("[printer]\nkinematics: none\n").unwrap();
        assert!(!printer_section(&config).iter().any(|c| c.fatal));
    }

    #[test]
    fn cli_requires_explicit_unambiguous_paths() {
        for args in [
            vec![],
            vec!["--json"],
            vec!["--printer"],
            vec!["--printer", "--json"],
            vec!["--printer", "a", "--printer", "b"],
            vec!["--unknown"],
        ] {
            assert!(
                Options::parse(&args.iter().map(|s| s.to_string()).collect::<Vec<_>>()).is_err()
            );
        }
    }
}
