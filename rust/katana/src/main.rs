//! KATANA Rust core. Wird Modul für Modul aus den Bash-Modulen herausgelöst
//! (Plan: docs/RUST_CORE_MIGRATION.md). Exit-Codes: 0 ok · 1 Befund/Fehler · 2 falscher Aufruf.

mod config_check;
mod env_check;
mod headless;
mod install_klipper;
mod install_path;
mod install_ui;
mod json;
mod report;
mod system;
mod update_api;

use std::process::ExitCode;

// A child being spawned can keep a fixture's flock alive after the installer
// closes its descriptor. Fixtures share this guard, and spawn takes it exclusively.
#[cfg(test)]
static INSTALL_FD_GUARD: std::sync::RwLock<()> = std::sync::RwLock::new(());

const USAGE: &str = "usage: katana <command> [--json]\n\ncommands:\n  env-check   host preflight check (reports only, installs nothing)\n  config-check --printer PATH | --moonraker PATH [--json]\n              validate explicit config files (read-only)\n  install --profile {minimal|standard} --ui {mainsail|fluidd|horizon|none} [--dry-run] [--json] [--yes]\n              see katana install --help for required paths and exit codes\n  install-ui --ui {mainsail|fluidd|horizon} --versions-file PATH --home DIR --nginx-dir DIR --nginx-log-dir DIR [--dry-run] [--json] [--yes]\n  install-klipper --home DIR --data-dir DIR --service NAME --user NAME --systemd-dir DIR --log-file PATH [--dry-run] [--json] [--yes]\n  install-moonraker --home DIR --data-dir DIR --service NAME --user NAME --port N [--trusted-clients CIDR[,CIDR...]] --systemd-dir DIR --polkit-dir DIR --log-file PATH [--dry-run] [--json] [--yes]\n  update-api <contract|status|refresh|upgrade|rollback> [-- NAME]\n  version     print the version\n";

fn main() -> ExitCode {
    let Ok(args) = std::env::args_os()
        .skip(1)
        .map(|a| a.into_string())
        .collect::<Result<Vec<_>, _>>()
    else {
        return usage_error("command arguments must be valid UTF-8");
    };
    if matches!(
        args.first().map(String::as_str),
        Some("env-check" | "install-ui" | "update-api")
    ) {
        if let Err(e) = system::handle_cancellation() {
            eprintln!("cannot register signal handlers: {e}");
            return ExitCode::from(1);
        }
    }
    match args.first().map(String::as_str) {
        Some("version") | Some("--version") if args.len() == 1 => {
            println!("katana {}", env!("CARGO_PKG_VERSION"));
            ExitCode::SUCCESS
        }
        Some("update-api") => update_api::command(&args[1..]),
        Some("install") => headless::command(&args[1..]),
        Some("--help" | "-h") if args.len() == 1 => {
            print!("{USAGE}\n{}", headless::HELP);
            ExitCode::SUCCESS
        }
        Some("env-check") => match parse_flags(&args[1..]) {
            Ok(json) => {
                let mut report = env_check::run_all();
                if system::interrupted() {
                    report.checks.push(report::Check::new(
                        "cancelled",
                        false,
                        true,
                        "environment check cancelled".into(),
                    ));
                }
                if json {
                    println!("{}", report.to_json().render());
                } else {
                    print!("{}", report.render_text());
                }
                if report.ready() {
                    ExitCode::SUCCESS
                } else {
                    ExitCode::from(1)
                }
            }
            Err(msg) => usage_error(&msg),
        },
        Some("config-check") => match config_check::Options::parse(&args[1..]) {
            Ok(options) => {
                let report = config_check::run(&options);
                if options.json {
                    println!("{}", report.to_json().render());
                } else {
                    print!("{}", report.render_text_with_summary("VALID"));
                }
                if report.ready() {
                    ExitCode::SUCCESS
                } else {
                    ExitCode::from(1)
                }
            }
            Err(msg) => usage_error(&msg),
        },
        Some("install-ui") => match install_ui::Options::parse(&args[1..]) {
            Ok(options) => {
                let report = install_ui::run(&options);
                if options.json {
                    println!("{}", report.to_json().render());
                } else {
                    print!(
                        "{}",
                        report.render_text_with_summary(if options.dry_run {
                            "PLANNED"
                        } else {
                            "INSTALLED"
                        })
                    );
                }
                ExitCode::from(u8::from(!report.ready()))
            }
            Err(msg) => usage_error(&msg),
        },
        Some(command @ ("install-klipper" | "install-moonraker")) => {
            let component = if command == "install-klipper" {
                install_klipper::Component::Klipper
            } else {
                install_klipper::Component::Moonraker
            };
            match install_klipper::Options::parse(component, &args[1..]) {
                Ok(options) => {
                    let report = install_klipper::run_command(&options);
                    if options.json {
                        println!("{}", report.to_json().render());
                    } else {
                        print!(
                            "{}",
                            report.render_text_with_summary(if options.dry_run {
                                "PLANNED"
                            } else {
                                "INSTALLED"
                            })
                        );
                    }
                    ExitCode::from(u8::from(!report.ready()))
                }
                Err(msg) => usage_error(&msg),
            }
        }
        Some(other) => usage_error(&format!("unknown command: {other}")),
        None => usage_error("no command given"),
    }
}

fn parse_flags(flags: &[String]) -> Result<bool, String> {
    let mut json = false;
    for f in flags {
        match f.as_str() {
            "--json" => json = true,
            other => return Err(format!("unknown option: {other}")),
        }
    }
    Ok(json)
}

fn usage_error(msg: &str) -> ExitCode {
    eprintln!("katana: {msg}\n\n{USAGE}");
    ExitCode::from(2)
}
