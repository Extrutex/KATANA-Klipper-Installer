//! Unattended installation. Build the complete offline plan before provisioning.
use crate::install_klipper::{self as core, Component};
use crate::install_path::resolved_destination;
use crate::report::{Check, Report};
use crate::system::{self, Cmd, Host, System};
use crate::{env_check, install_ui, json::Json};
use std::path::{Path, PathBuf};
use std::process::ExitCode;
use std::time::Duration;

pub const HELP: &str = "\
Usage: katana install --profile minimal|standard --ui mainsail|fluidd|horizon|none
       --home DIR --data-dir DIR --user NAME --port N --systemd-dir DIR
       --polkit-dir DIR --log-file PATH [--trusted-clients CIDR[,CIDR...]] [--dry-run] [--yes] [--json]
       For a selected UI: --versions-file PATH --nginx-dir DIR --nginx-log-dir DIR
Exit codes: 0 complete or plan ready, 1 blocked or failed, 2 usage, 3 missing --yes.
";

struct Options {
    profile: String,
    ui: String,
    klipper: core::Options,
    moonraker: core::Options,
    web: Option<install_ui::Options>,
    dry_run: bool,
    yes: bool,
    json: bool,
}

impl Options {
    fn parse(args: &[String]) -> Result<Self, String> {
        // Delegate value and path validation to the same parsers as individual installs.
        let mut common = Vec::new();
        let mut moon = Vec::new();
        let mut web = Vec::new();
        let mut profile = None;
        let mut ui = None;
        let mut seen = std::collections::BTreeSet::new();
        let mut iter = args.iter();
        while let Some(input) = iter.next() {
            let flag = if input == "-y" {
                "--yes"
            } else {
                input.as_str()
            };
            if !seen.insert(flag) {
                return Err(format!("duplicate option: {flag}"));
            }
            let target = match flag {
                "--dry-run" | "--yes" | "--json" | "--require-private-on-link" => continue,
                "--home" | "--data-dir" | "--user" | "--systemd-dir" | "--log-file" => &mut common,
                "--port" | "--polkit-dir" | "--trusted-clients" => &mut moon,
                "--versions-file" | "--nginx-dir" | "--nginx-log-dir" | "--ui" | "--profile" => {
                    &mut web
                }
                _ => return Err(format!("unknown option: {flag}")),
            };
            let value = iter
                .next()
                .filter(|v| !v.starts_with("--") && !v.is_empty())
                .ok_or_else(|| format!("{flag} requires a value"))?;
            match flag {
                "--profile" => {
                    match value.as_str() {
                        "minimal" | "standard" => (),
                        "power" => return Err("Profile 'power' was removed: it was identical to 'standard'. Use --profile standard.".into()),
                        _ => return Err(format!("unknown profile '{value}' (minimal|standard).")),
                    }
                    profile = Some(value.clone());
                    continue;
                }
                "--ui" => {
                    if !matches!(value.as_str(), "none" | "mainsail" | "fluidd" | "horizon") {
                        return Err(format!(
                            "unknown UI '{value}' (mainsail|fluidd|horizon|none)."
                        ));
                    }
                    ui = Some(value.clone());
                    continue;
                }
                _ => (),
            }
            target.extend([flag.to_owned(), value.clone()]);
            if flag == "--home" {
                web.extend([flag.to_owned(), value.clone()]);
            }
        }
        let profile = profile.ok_or("--profile is required")?;
        let ui = ui.ok_or("--ui is required")?;
        let web = if profile == "standard" && ui != "none" {
            web.extend([
                "--ui".into(),
                ui.clone(),
                "--keep-installed".into(),
                "--provision-nginx".into(),
                "--yes".into(),
            ]);
            let mut options = install_ui::Options::parse(&web)?;
            options.unattended = true;
            Some(options)
        } else {
            if seen
                .iter()
                .any(|f| matches!(*f, "--versions-file" | "--nginx-dir" | "--nginx-log-dir"))
            {
                return Err("UI paths require a selected UI step".into());
            }
            None
        };
        common.push("--yes".into());
        moon.extend(common.clone());
        moon.extend(["--service".into(), "moonraker".into()]);
        common.extend(["--service".into(), "klipper".into()]);
        let mut klipper = core::Options::parse(Component::Klipper, &common)?;
        let mut moonraker = core::Options::parse(Component::Moonraker, &moon)?;
        klipper.unattended = true;
        moonraker.unattended = true;
        Ok(Self {
            profile,
            ui,
            klipper,
            moonraker,
            web,
            dry_run: seen.contains("--dry-run"),
            yes: seen.contains("--yes"),
            json: seen.contains("--json"),
        })
    }

    fn steps(&self) -> Vec<Step> {
        let mut steps = vec![Step::Klipper, Step::Moonraker];
        if self.web.is_some() {
            steps.push(Step::Ui);
        }
        steps
    }

    fn label(&self, step: Step) -> &str {
        match step {
            Step::Klipper => "klipper",
            Step::Moonraker => "moonraker",
            Step::Ui => &self.ui,
        }
    }

    fn ui_description(&self) -> &str {
        if self.profile == "minimal" {
            "none (profile minimal has no UI)"
        } else if self.ui == "none" {
            "none (--ui none)"
        } else {
            &self.ui
        }
    }
}

#[derive(Clone, Copy, PartialEq, Debug)]
enum Step {
    Klipper,
    Moonraker,
    Ui,
}

trait Backend {
    fn check_sudo(&self) -> Result<(), String>;
    fn begin(&self, o: &Options) -> Result<(), String>;
    fn step(&self, options: &Options, step: Step, plan: bool) -> Result<Check, String>;
    fn environment(&self) -> Report;
    fn install_missing(&self, packages: &[&str]) -> Result<(), String>;
}

#[derive(Default)]
struct Native {
    home: std::cell::RefCell<Option<std::rc::Rc<std::fs::File>>>,
}

pub(crate) fn paths_overlap(a: &Path, b: &Path) -> std::io::Result<bool> {
    use std::fs;
    use std::io::{ErrorKind, Result};
    use std::os::unix::fs::MetadataExt;

    if a.starts_with(b) || b.starts_with(a) {
        return Ok(true);
    }
    // At a shared inode, the remaining components are relative to the same
    // directory even across bind mounts or when the destination is missing.
    fn ancestors(path: &Path) -> Result<Vec<(fs::Metadata, &Path)>> {
        let mut existing = Vec::new();
        for parent in path.ancestors() {
            match fs::metadata(parent) {
                Ok(meta) => existing.push((meta, path.strip_prefix(parent).unwrap())),
                Err(e) if e.kind() == ErrorKind::NotFound => continue,
                Err(e) => return Err(e),
            }
        }
        Ok(existing)
    }
    let left = ancestors(a)?;
    for (right, suffix) in ancestors(b)? {
        if left.iter().any(|(meta, tail)| {
            (meta.dev(), meta.ino()) == (right.dev(), right.ino())
                && (suffix.starts_with(tail) || tail.starts_with(suffix))
        }) {
            return Ok(true);
        }
    }
    Ok(false)
}

// Each installer checks its own paths. Also check paths shared between steps
// before planning or applying any one of them.
fn check_layout(o: &Options) -> Result<Vec<PathBuf>, String> {
    let mut core_destinations = Vec::new();
    let resolve = |p: &std::path::Path| resolved_destination(p).map_err(|e| e.to_string());
    let klipper = o
        .klipper
        .checkout_paths()
        .into_iter()
        .map(|p| resolve(&p))
        .collect::<Result<Vec<_>, _>>()?;
    for path in o.moonraker.checkout_paths() {
        let moon = resolve(&path)?;
        for path in &klipper {
            if paths_overlap(path, &moon).map_err(|e| e.to_string())? {
                return Err("Klipper and Moonraker checkout or virtualenv paths overlap".into());
            }
        }
    }
    if let Some(options) = &o.web {
        let ui_paths = options
            .destinations()
            .iter()
            .map(|p| resolve(p))
            .collect::<Result<Vec<_>, _>>()?;
        let configs = [o.klipper.config_target(), o.moonraker.config_target()]
            .into_iter()
            .collect::<Result<Vec<_>, _>>()
            .map_err(|e| e.to_string())?;
        for path in o
            .klipper
            .destinations()
            .chain(o.moonraker.destinations())
            .chain(configs)
        {
            let core = resolve(&path)?;
            for ui in &ui_paths {
                if paths_overlap(ui, &core).map_err(|e| e.to_string())? {
                    return Err(format!(
                        "UI destination {} overlaps {}",
                        ui.display(),
                        path.display()
                    ));
                }
            }
            core_destinations.push(path);
        }
    }
    Ok(core_destinations)
}

impl Native {
    fn run_component(
        &self,
        o: &Options,
        step: Step,
        plan: bool,
        core_install: impl FnOnce(&core::Options) -> Report,
        ui_install: impl FnOnce(&install_ui::Options) -> Report,
    ) -> Result<Check, String> {
        let core_destinations = check_layout(o)?;
        let report = match step {
            Step::Ui => {
                let mut options = o.web.clone().ok_or("missing selected UI")?;
                options.held_home = self.home.borrow().clone();
                options.dry_run = plan;
                options.core_destinations = core_destinations;
                options.moonraker = Some(o.moonraker.ui_endpoint(plan).map_err(|e| e.to_string())?);
                ui_install(&options)
            }
            Step::Klipper | Step::Moonraker => {
                let mut options = if step == Step::Klipper {
                    o.klipper.clone()
                } else {
                    o.moonraker.clone()
                };
                options.held_home = self.home.borrow().clone();
                options.dry_run = plan;
                core_install(&options)
            }
        };
        let mut checks = report.checks.into_iter();
        let check = checks
            .next()
            .filter(|c| c.name == check_name(o, step, plan) && c.ok != c.fatal);
        match (check, checks.next()) {
            (Some(mut c), None) if c.ok && !c.fatal => {
                if step == Step::Ui
                    && !plan
                    && matches!(o.ui.as_str(), "mainsail" | "fluidd")
                    && !system::interrupted()
                {
                    let detail = o.moonraker.register_web_ui(&o.ui).unwrap_or_else(|e| {
                        format!(
                            "warning: could not register with the Moonraker update manager: {e}"
                        )
                    });
                    c.detail.push_str(&format!("; {detail}"));
                }
                Ok(c)
            }
            (Some(c), None) if c.detail == "BLOCKED: no released version pinned" => {
                Err("no pinned release".into())
            }
            (Some(c), None) => Err(c.detail),
            _ => Err("incomplete installer result".into()),
        }
    }
}

impl Backend for Native {
    fn check_sudo(&self) -> Result<(), String> {
        let host = Host::new(true);
        if host.euid() != 0 {
            let probe = Cmd::sudo_probe(Duration::from_secs(5));
            system::run(&host, probe).map_err(|e| {
                if system::interrupted() {
                    return e.to_string();
                }
                "passwordless sudo is required for an unattended install (sudo -n refused)"
                    .to_owned()
            })?;
        }
        Ok(())
    }

    fn begin(&self, o: &Options) -> Result<(), String> {
        self.home
            .replace(Some(o.klipper.lock_home().map_err(|e| e.to_string())?));
        Ok(())
    }

    fn step(&self, o: &Options, step: Step, plan: bool) -> Result<Check, String> {
        self.run_component(o, step, plan, core::run_command, install_ui::run)
    }

    fn environment(&self) -> Report {
        env_check::run_all()
    }

    fn install_missing(&self, packages: &[&str]) -> Result<(), String> {
        let host = Host::new(true);
        for command in dependency_commands(packages) {
            system::run(&host, command)
                .map_err(|e| format!("Dependency installation failed: {e}"))?;
        }
        Ok(())
    }
}

fn dependency_commands(packages: &[&str]) -> [Cmd; 2] {
    let apt = |verb, seconds| {
        Cmd::sudo("apt-get", Duration::from_secs(seconds))
            .inherit_stderr()
            .args([
                "-o",
                "DPkg::Lock::Timeout=60",
                "-o",
                "APT::Update::Error-Mode=any",
                verb,
            ])
    };
    [
        apt("update", 600),
        apt("install", 1800)
            .args(["-y", "--no-remove"])
            .args(packages.iter().copied()),
    ]
}

fn preflight(backend: &dyn Backend) -> Result<String, String> {
    let report = backend.environment();
    if system::interrupted() {
        return Err("installation cancelled".into());
    }
    let findings = report
        .checks
        .iter()
        .filter(|c| !c.ok)
        .map(|c| format!("{}: {}", c.name, c.detail))
        .collect::<Vec<_>>()
        .join("; ");
    for required in [
        "not_root",
        "os",
        "disk_space",
        "connectivity",
        "time_sync",
        "binaries",
        "apt_packages",
    ] {
        let mut matching = report.checks.iter().filter(|check| check.name == required);
        let check = matching
            .next()
            .ok_or_else(|| format!("missing environment finding: {required}"))?;
        if matching.next().is_some()
            || (check.ok && check.fatal)
            || (matches!(required, "not_root" | "disk_space" | "connectivity")
                && !check.ok
                && !check.fatal)
        {
            return Err(format!("invalid environment finding: {required}"));
        }
        let allowed = match required {
            "binaries" => env_check::REQUIRED_BINARIES,
            "apt_packages" => env_check::REQUIRED_APT_PACKAGES,
            _ => continue,
        };
        let missing = check.missing.as_ref().ok_or("missing dependency list")?;
        if check.ok != missing.is_empty()
            || missing.iter().any(|name| !allowed.contains(&name.as_str()))
        {
            return Err(format!("invalid dependency finding: {required}"));
        }
    }
    if !report.ready() {
        return Err(findings);
    }
    let missing: Vec<_> = report
        .checks
        .iter()
        .filter(|c| matches!(c.name, "binaries" | "apt_packages"))
        .flat_map(|c| c.missing.iter().flatten().map(String::as_str))
        .collect();
    if !missing.is_empty() {
        backend.install_missing(&missing)?;
    }
    Ok(if findings.is_empty() {
        "ready".into()
    } else {
        findings
    })
}

struct Outcome {
    code: u8,
    report: Report,
    stdout: Vec<String>,
    stderr: Vec<String>,
}

impl Outcome {
    fn record(&mut self, name: &'static str, result: Result<String, String>) -> bool {
        self.record_step(
            name,
            result.map(|detail| Check::new(name, true, false, detail)),
        )
    }

    fn record_step(&mut self, name: &'static str, result: Result<Check, String>) -> bool {
        let ok = result.is_ok();
        self.report
            .checks
            .push(result.unwrap_or_else(|e| Check::new(name, false, true, e)));
        if !ok {
            self.code = 1;
        }
        ok
    }
}

fn check_name(o: &Options, step: Step, plan: bool) -> &'static str {
    match (o.label(step), plan) {
        ("klipper", true) => "plan_klipper",
        ("klipper", false) => "install_klipper",
        ("moonraker", true) => "plan_moonraker",
        ("moonraker", false) => "install_moonraker",
        ("mainsail", true) => "plan_mainsail",
        ("mainsail", false) => "install_mainsail",
        ("fluidd", true) => "plan_fluidd",
        ("fluidd", false) => "install_fluidd",
        ("horizon", true) => "plan_horizon",
        ("horizon", false) => "install_horizon",
        _ => unreachable!("validated component"),
    }
}

fn execute(o: &Options, backend: &dyn Backend) -> Outcome {
    let mut out = Outcome {
        code: 0,
        report: Report { checks: vec![] },
        stdout: vec![],
        stderr: vec![],
    };
    if !o.yes && !o.dry_run {
        let message = "KATANA: refusing to install unattended without --yes.";
        out.record("confirmation", Err(message.into()));
        out.code = 3;
        out.stderr.extend([
            message.into(),
            format!(
                "        Preview the plan first: katanaos.sh install --profile {} --dry-run",
                o.profile
            ),
        ]);
        return out;
    }
    if !o.dry_run {
        if let Err(e) = backend.begin(o) {
            out.stderr.push(e.clone());
            out.record("lock", Err(e));
            return out;
        }
    }
    let steps = o.steps();
    let mut plans = steps.clone();
    if o.dry_run {
        out.stdout.extend([
            "KATANA headless plan".into(),
            format!("  profile: {}", o.profile),
            format!("  ui:      {}", o.ui_description()),
            "  steps:".into(),
        ]);
    } else if o.web.is_some() {
        plans.rotate_right(1);
    }
    let run_step = |step, plan| {
        if system::interrupted() {
            return Err("installation cancelled".into());
        }
        let detail = backend.step(o, step, plan)?;
        if system::interrupted() {
            return Err("installation cancelled".into());
        }
        Ok(detail)
    };
    let privilege = backend.check_sudo();
    for (index, step) in plans.into_iter().enumerate() {
        let result = privilege.clone().and_then(|()| run_step(step, true));
        let label = o.label(step);
        if o.dry_run {
            let reason = result
                .as_ref()
                .err()
                .map(|e| format!("   BLOCKED: {e}"))
                .unwrap_or_default();
            out.stdout
                .push(format!("    {}. {label}{reason}", index + 1));
            if let (Step::Moonraker, Ok(check)) = (step, &result) {
                let trust = check
                    .trust
                    .as_ref()
                    .map_or_else(|| crate::report::KEPT_TRUST.into(), |t| t.summary());
                out.stdout.push(format!("       {trust}"));
            }
        } else if let Err(e) = &result {
            out.stderr.push(format!(
                "KATANA: step '{label}' is BLOCKED: {e} — nothing installed."
            ));
        }
        if !out.record_step(check_name(o, step, true), result) && !o.dry_run {
            return out;
        }
    }
    if o.dry_run {
        if out.code != 0 {
            out.stdout
                .push("  result:  BLOCKED — this run would fail; fix the step above first".into());
        }
        return out;
    }
    let result = preflight(backend);
    match &result {
        Ok(detail) if detail != "ready" => out
            .stderr
            .push(format!("KATANA: warning: {}", detail.escape_debug())),
        Err(e) => out
            .stderr
            .extend([e.clone(), "KATANA: environment check failed.".into()]),
        _ => (),
    }
    if !out.record("environment", result) {
        return out;
    }
    out.stdout.push(format!(
        "KATANA headless install — profile {}, ui {}",
        o.profile, o.ui
    ));
    for step in steps {
        let label = o.label(step);
        out.stdout.push(format!("── {label} ──"));
        let result = run_step(step, false);
        if let Err(e) = &result {
            out.stderr.extend([
                format!("KATANA: step '{label}' aborted — {e}"),
                format!("KATANA: step '{label}' failed."),
            ]);
        }
        if let Ok(check) = &result {
            out.stdout.push(check.detail.clone());
        }
        if !out.record_step(check_name(o, step, false), result) {
            return out;
        }
    }
    out.stdout.push("KATANA headless install complete.".into());
    out
}

pub fn command(args: &[String]) -> ExitCode {
    if args.iter().any(|v| matches!(v.as_str(), "--help" | "-h")) {
        print!("{HELP}");
        return ExitCode::SUCCESS;
    }
    let o = match Options::parse(args) {
        Ok(o) => o,
        Err(e) => return crate::usage_error(&e),
    };
    if let Err(e) = system::handle_cancellation() {
        eprintln!("cannot register signal handlers: {e}");
        return ExitCode::from(1);
    }
    let out = execute(&o, &Native::default());
    if o.json {
        let Json::Obj(mut fields) = out.report.to_json() else {
            unreachable!()
        };
        fields.extend([
            ("profile", Json::str(o.profile)),
            ("ui", Json::str(o.ui)),
            (
                "operation",
                Json::str(if o.dry_run { "plan" } else { "install" }),
            ),
        ]);
        println!("{}", Json::Obj(fields).render());
    } else {
        for line in out.stdout {
            println!("{line}");
        }
        for line in out.stderr {
            eprintln!("{line}");
        }
    }
    ExitCode::from(out.code)
}

#[cfg(test)]
mod tests;
