# KATANA Rust core — migration plan

> Decision 2026-12-01: KATANA moves from Bash to a single Rust binary, module by module.
> This supersedes `PYTHON_CORE_STRATEGY.md` (phases 0–3 stay as the working reference for behaviour).
> Goal: a Klipper host installer that is better than a collection of shell scripts — one static binary,
> no Python or shell dependencies on the target Pi, typed errors, tests per module, JSON output everywhere.

## Principles

1. **Strangler, not big bang.** `katanaos.sh` stays the entry point until the binary covers a module with
   equivalent tested behaviour. The shell module is removed only then.
2. **Contract:** every ported module is a subcommand (`katana <module> … --json`). Exit codes are documented.
3. **One static binary** for aarch64 and armv7 (Raspberry Pi 3/4/5/Zero 2), built in CI; no runtime deps.
4. **Safety model is a product feature:** destructive steps (flash, delete, uninstall, restore, engine switch)
   go through one consent gate; unattended runs name the classes (`KATANA_ALLOW_DESTRUCTIVE=…`).
5. **Parity tests first:** each module gets the Bash suite's observable cases as Rust tests before the shell
   code is removed. Hardware paths stay marked "built, hardware acceptance pending" until run on a real host.
6. Hardware safety: no commands to physical printers from tests; flash/CAN use recording fakes.

## Order (by risk and value; sizes = Bash lines today)

| # | Module | Bash lines | Why this position |
|---|---|---|---|
| 0 | Cargo workspace, CI (build, clippy, test), `katana --version`, JSON/exit-code skeleton | – | foundation |
| 1 | `env_check` (host, dependencies) | 287 | already ported in Python (reference), small, no side effects |
| 2 | config parser/validator (`printer.cfg`, `moonraker.conf`) | (Python ref.) | basis for NEXUS, engine switch, checks |
| 3 | `install_ui` (Mainsail/Fluidd/HORIZON, SHA-256, nginx rollback) | 889 | the most visible install step; first real Pi test |
| 4 | `install_klipper` (Klipper, Moonraker, systemd, polkit) | 528 | core of the install path |
| 5 | headless / unattended flow | 383 | provisioning several machines |
| 6 | update API + update service | 1935 | large, contract-tested already |
| 7 | engine switch, instance manager, backup/restore, uninstaller | ~865 | consent-gated, mid risk |
| 8 | flash engine, MCU builder, CAN manager, Katapult | ~1660 | last: only provable on real hardware |
| 9 | extras (NEXUS A.Z.M., probes, timelapse, …) | ~3500 | after the config parser is stable |
| 10 | UI renderer + menus (TUI) | ~1270 | last, once everything else is callable |

## Exit criterion for each step

Rust tests green, `shellcheck`/CI green for what remains, the matching Bash module deleted in the same
branch, README testing-status table updated honestly.

## Open decisions (Sebastian)

- Real-hardware acceptance order: disposable Pi first (no printer attached), then one real machine without flashing.
- Name and licence of the crate layout (GPLv3 stays, as the repo today).
