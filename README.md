<div align="center">
<img width="1065" height="967" alt="KATANAOS" src="https://github.com/user-attachments/assets/b0349cc9-87d3-4dc7-b240-b1a6e9dfb27d" />

  <h1>KATANAOS v2.6 — Klipper installation and management CLI</h1>

  <a href="https://www.gnu.org/licenses/gpl-3.0">
    <img src="https://img.shields.io/badge/License-GPLv3-blueviolet.svg" alt="License">
  </a>
  <img src="https://img.shields.io/badge/Platform-Debian%20%7C%20Raspberry%20Pi%20OS-ff00bf.svg" alt="Platform">
  <img src="https://img.shields.io/badge/Language-Bash%20%2B%20Python-00ffff.svg" alt="Language">
</div>

<hr/>

KATANAOS installs and maintains a Klipper printer host from one terminal tool:
Klipper, Moonraker, a web interface behind nginx, MCU firmware (including
Katapult and CAN), extras, updates and diagnostics. It runs as an interactive
menu or fully unattended for provisioning several machines.

## Contents

- [What it does](#what-it-does)
- [Quick start](#quick-start)
- [Unattended install](#unattended-install)
- [Supported setups](#supported-setups)
- [Safety model](#safety-model)
- [Testing status](#testing-status)
- [Troubleshooting](#troubleshooting)
- [Contributing](#contributing)
- [License](#license)

## What it does

Main menu:

```
[1]  QUICK START     Full install wizard
[2]  FORGE           Build & flash firmware
[3]  EXTRAS          Install extensions
[4]  UPDATE          Update all components
[5]  DIAGNOSE        Service / logs / repair
[6]  SETTINGS        Profile / theme / network
[X]  Exit
```

**Quick start** — installs Klipper, Moonraker, one web interface and the nginx
site, systemd services and PolicyKit rules in one pass, each step checked
before the next one starts.

**Web interfaces** — Mainsail, Fluidd or HORIZON. Every interface is installed
at a fixed version and verified against a SHA-256 before it is extracted
(`configs/ui_versions.conf`, the only place versions and checksums are kept).
A missing version or checksum aborts the installation. HORIZON has no
published release yet, so selecting it stops with that reason before anything
is downloaded. On a fresh Debian / Raspberry Pi OS host the unmodified nginx
`default` site is disabled so the first interface gets port 80; a modified
`default` is only disabled after an explicit confirmation. If nginx rejects the
new configuration, KATANA restores the previous nginx state.

**FORGE (MCU firmware)**

```
[1]  Katapult (Bootloader)      (STEP 1: flash bootloader)
[2]  Build Klipper Firmware     (STEP 2: build & flash firmware)
[3]  Saved Boards Manager       (saved configs)
[4]  Linux Host MCU             (Raspberry Pi as MCU)
[5]  CAN Bus Setup              (network & interface)
[6]  MCU Scanner                (show all CAN/USB devices)
[C]  Clear Workflow State       (reset)
```

Three-phase build & flash (preparation, configure & build, flash & verify),
saved board configurations for later rebuilds, an MCU scanner that prints the
`canbus_uuid` / `serial` lines for `printer.cfg`, and a post-flash check that
looks for the MCU again. Boards come from the HATCH registry
(`~/.config/katana/registry/`); KATANA keeps no board list of its own.

**Extras** (install and remove):

| Category | Tools |
|---|---|
| Web UI | Mainsail, Fluidd, HORIZON |
| Vision | Crowsnest, KlipperScreen |
| Probes | Smart Probe, Cartographer, Beacon, BTT Eddy, Bed Distance Sensor |
| Multi-material / toolchanger | Happy Hare, StealthChanger, MADMAX |
| Tuning / macros | KATANA Flow, NEXUS A.Z.M., ShakeTune, OctoPrint |
| System | Log2Ram, backup, restore |
| Security | firewall, SSH, PolicyKit |

**Settings** — install profile (`minimal`, `standard`), engine switch between
Klipper, Kalico and RatOS (the existing checkout is kept, nothing is deleted;
every MCU then needs firmware built from the new engine — KATANA says so and
never flashes on its own), instance manager, uninstaller.

**Update API** — `./katanaos.sh update-api contract|status|refresh|upgrade|rollback [-- NAME]`
speaks the `fluxraker-update/1` contract for Klipper/Kalico, FLUXRAKER, HORIZON
and KATANA itself; `upgrade` records the previous state and `rollback -- NAME`
restores it. `./katanaos.sh update-service install --yes` installs a
`katana-update@.service` unit and a narrow polkit rule so FLUXRAKER can start
update runs. Details: [`docs/UPDATE_API.md`](docs/UPDATE_API.md),
[`docs/UPDATE_SERVICE.md`](docs/UPDATE_SERVICE.md).

## Quick start

On the printer host, as the normal user that will run Klipper (not root):

```bash
sudo apt-get update
sudo apt-get install -y git

cd ~
git clone https://github.com/Extrutex/KATANA-Klipper-Installer.git
cd KATANA-Klipper-Installer
./katanaos.sh
```

Start it again later with `cd ~/KATANA-Klipper-Installer && ./katanaos.sh`.
`./katanaos.sh --help` lists all commands.

Recommended order for a new machine:

1. `[1] QUICK START` — Klipper, Moonraker, web interface
2. `[2] FORGE → [4] Linux Host MCU` — if the Raspberry Pi itself is an MCU
3. `[2] FORGE → [1] Katapult` — bootloader on the board
4. `[2] FORGE → [2] Build Klipper Firmware` — build, flash, copy the MCU line
   shown by the scanner into `printer.cfg`

Later firmware updates: `[2] FORGE → [3] Saved Boards Manager`.

## Unattended install

```bash
./katanaos.sh install --profile standard --dry-run            # print the plan, change nothing
./katanaos.sh install --profile standard --ui mainsail --yes
./katanaos.sh install --profile minimal --ui none --yes       # Klipper + Moonraker only
```

| Flag | Values | Default |
|---|---|---|
| `--profile` | `minimal` (Klipper + Moonraker) · `standard` (+ web UI) | `standard` |
| `--ui` | `mainsail` · `fluidd` · `horizon` · `none` | `mainsail` |
| `--yes`, `-y` | required for an actual install | — |
| `--dry-run` | print the plan, change nothing; checks the web UI source offline | — |

Exit codes: `0` success · `1` a step failed (named on stderr) · `2` invalid
invocation (unknown flag, missing value, removed profile `power`) · `3`
`--yes` missing. An unknown flag aborts instead of being ignored.

`--dry-run` also runs the offline part of the web UI source check (pinned
version, checksum, mirror variables). A step that is certain to fail is shown
as `BLOCKED: <reason>` — for example `3. horizon   BLOCKED: no pinned release` —
and the dry run exits with `1`. A real run performs the same check before it
installs anything, so it never stops halfway for a reason known up front.

Unattended runs never ask: plain questions take their documented default,
menus end, and destructive steps are refused unless
`KATANA_ALLOW_DESTRUCTIVE` names their class (see [Safety model](#safety-model)).

Installing a web UI from an internal mirror: set `KATANA_<UI>_URL`
(`https://` or `file://`) **and** `KATANA_<UI>_SHA256`, e.g.
`KATANA_MAINSAIL_URL` / `KATANA_MAINSAIL_SHA256`. A URL without its checksum is
refused (a checksum from the same mirror proves nothing), and a mirror cannot
install an interface that has no released version in `configs/ui_versions.conf`.

## Rust core (migration in progress)

The Rust CLI exposes the read-only `env-check` and `config-check` commands and
the installers `install-ui`, `install-klipper` and `install-moonraker`. Set
`KATANA_RUST_BIN` to an absolute executable path to use Rust for the Bash
preflight, config validator menu, Moonraker config check, web UI install and
the Klipper/Moonraker install steps; leaving it unset keeps the Bash and Python
paths. Update and firmware operations have not moved to Rust yet. The
installers are tested with fakes and stubs only; real Raspberry Pi acceptance
is pending ([command contracts](docs/RUST_BINARIES.md)).

```bash
cargo build --manifest-path rust/Cargo.toml --locked
export KATANA_RUST_BIN="$PWD/rust/target/debug/katana"
rust/target/debug/katana config-check --printer /path/to/printer.cfg --moonraker /path/to/moonraker.conf --json
```

`config-check` requires at least one explicit path. It returns `0` for no fatal
findings, `1` for fatal findings/read errors, and `2` for invalid arguments.
JSON has the same `ready`, `fatal_checks` and `checks` structure as the Python
validator. Without `--json`, the last line is `VALID` or `FATAL: …`.

This is a structural check, not a Klipper configuration load or an authentication
audit. Include targets are checked for existence, not parsed recursively;
sections supplied only by an include still appear missing in the root file.
Duplicate sections/options are errors. An unmatched wildcard include is a warning.
Motion limits must be finite and positive. No files are modified and no printer
commands, package installs or network requests are made by `config-check`.
The pure Rust `glob` library is linked into the binary for wildcard matching;
it adds no installed runtime dependency. See the [migration plan](docs/RUST_CORE_MIGRATION.md).

The transitional Bash bridge still needs Python 3 to validate and render JSON.
It checks report structure, the requested config scope, readiness and exit
status before acting. Rust is never
searched for on `PATH`. Leaving the variable unset keeps Python as the default.
An unusable configured binary, an execution error, or an invalid success report
falls back to Python with a warning; if no reporting backend is usable, the
existing basic Bash checks apply. A valid fatal report stops the
operation. Exit `1` with an invalid report also stops it, and does not authorize
regenerating an existing Moonraker config. Missing dependencies are installed
through Bash with passwordless `sudo -n`, or a password prompt only in an
interactive session.

Static Linux ARM binaries are built for `aarch64-unknown-linux-musl` and
`armv7-unknown-linux-musleabihf`. The ARM CI matrix includes QEMU contract tests,
ELF/static-linkage checks and checksummed archives with offline-rebuildable source.
See [ARM binaries and build instructions](docs/RUST_BINARIES.md) for target
selection, artifact verification and remaining Pi acceptance.

## Supported setups

- **OS:** Debian-based systems — Raspberry Pi OS Lite (Bookworm/Bullseye),
  Debian. Other distributions get a warning from the environment check.
- **Hardware:** Raspberry Pi 3/4/5/Zero 2, other single-board computers or a
  generic Linux host.
- **User:** a normal user with `sudo` rights; `sudo` is used for packages,
  services, nginx and system configuration.
- **Tools:** `bash`, `git`, `curl` or `wget`, `unzip`. `python3` (standard
  library only) enables the Python core for environment and config checks;
  without it the Bash fallback is used.
- **Multiple instances:** the instance manager creates additional
  `printer_data` instances; NEXUS stops only the Klipper unit that reads the
  `printer.cfg` it edits.
- **Update service** (`update-service install`): needs systemd ≥ 236 and
  polkit ≥ 0.106 with JavaScript rules — Raspberry Pi OS / Debian Bookworm or
  Trixie. On Bullseye (polkit 0.105) the installation is refused; the
  interactive menu and `update-api` work there.

## Safety model

- **Destructive steps need explicit consent.** Flashing, deleting, overwriting
  `printer.cfg`, engine switches, uninstalling, restoring backups and
  auto-restart changes go through one confirmation gate. `--yes` is consent to
  the requested installation only. Unattended, each class must be named:
  `KATANA_ALLOW_DESTRUCTIVE=flash,uninstall` (classes: `flash`, `delete`,
  `overwrite`, `uninstall`, `reinstall`, `restore`, `repair`, `reset`). There is
  no value that means "all".
- **No silent success.** Network downloads check their exit code, archives are
  verified (SHA-256, CRC, no absolute paths, `..` or symlinks) before
  extraction, and a failed step reports failure — also in the uninstall paths.
- **`printer.cfg` is protected.** The config wizard writes a timestamped backup
  before replacing a file and stops if the backup fails. NEXUS edits keep the
  `SAVE_CONFIG` block intact and require the owning Klipper instance to be
  stopped.
- **Only own files are removed.** HORIZON is only replaced or removed when the
  directory is a managed bundle; a developer checkout at `~/horizon` is left
  alone. Foreign systemd units or polkit rules with the same name are never
  overwritten.
- **Update service.** The unit runs as the normal user; the executed scripts
  and every parent directory must not be writable by others. On hosts with
  passwordless `sudo` (the Raspberry Pi OS default) an update run can reach
  root — see `docs/UPDATE_SERVICE.md`.

## Testing status

| Area | Status |
|---|---|
| Unattended install (`install --yes`) | Real run with stdin closed in a temporary prefix; sudo/systemd/apt stubbed. A CI job additionally runs it as root with real nginx in a Debian container. |
| Web UI install, nginx handling, uninstall | Behaviour tests with local fixtures and a stubbed nginx/dpkg (`tests/test_web_ui.sh`). |
| Destructive paths (flash, CAN, uninstall, restore) | Interaction sweep: every entry point terminates without a terminal and refuses without consent; flash tools are recording stubs. |
| **Katapult, CAN bus** | **Built, stub-tested, hardware acceptance pending.** Proven: nothing is flashed without consent and failures are not reported as success. Not proven: firmware arriving on a real board, a real CAN bus coming up. |
| Engine switch Klipper ↔ Kalico ↔ RatOS | Stub-tested (`tests/test_engine_and_probes.sh`); not accepted on a real host. |
| NEXUS A.Z.M. install/remove | Behaviour tests on sample `printer.cfg` files (`tests/test_nexus_azm.sh`). |
| Update API / update service | Contract tests with local git and release fixtures; systemd and polkit are fakes. |
| Rust `env-check` / `config-check` | Rust unit tests, Python CLI/bridge contracts, negative ELF artifact tests. ARM CI adds QEMU execution; local ARM cross-builds/static verification pass. Real host acceptance pending. |
| Rust `install-klipper` / `install-moonraker` | Rust tests with recording fakes for git, pip, apt, sudo and systemd; release-CLI and Bash-bridge contracts against stub tools in temporary directories. **No real host, systemd, network or Pi run yet.** |
| Linux host MCU, diagnostics | Load and syntax checks only. |

Run the suites as a normal user. External commands are stubbed and
everything is written below temporary directories. Exception:
`tests/test_headless_install.sh` run as root passes `sudo` through and writes
the real `/etc/nginx`; it refuses to run as root unless
`KATANA_TEST_ROOT_OK=1` is set, which only the disposable CI container does.

```bash
python3 -m pytest -q
bash tests/test_modules.sh
bash tests/test_headless_install.sh < /dev/null
bash tests/test_interaction_sweep.sh < /dev/null
bash tests/test_web_ui.sh < /dev/null
bash tests/test_engine_and_probes.sh < /dev/null
bash tests/test_update_api.sh
bash tests/test_update_service.sh
bash tests/test_nexus_azm.sh
find . -name '*.sh' -not -path './.git/*' -print0 | xargs -0 shellcheck -S error
```

The same set runs in CI (`.github/workflows/ci.yml`). The Rust job additionally runs:

```bash
cargo fmt --manifest-path rust/Cargo.toml --all -- --check
cargo clippy --manifest-path rust/Cargo.toml --all-targets --locked -- -D warnings
cargo test --manifest-path rust/Cargo.toml --locked
cargo build --manifest-path rust/Cargo.toml --locked
KATANA_RUST_BIN="$PWD/rust/target/debug/katana" python3 -m pytest -q tests/test_rust_config_check.py tests/test_check_bridge.py tests/test_rust_install_ui.py tests/test_rust_install_klipper.py
```

The Rust CLI contract tests skip in a Python-only run unless `KATANA_RUST_BIN`
is set. CI builds the binary and requires those cases to run.

## Troubleshooting

- **Log file:** `katana.log` in the KATANA directory.
- **"has Windows line endings (CRLF)":** the checkout was converted. Run the
  `sed` command printed by the error, or re-clone after
  `git config --global core.autocrlf false`.
- **"HATCH is not available":** firmware/board functions need HATCH. KATANA
  looks for `hatch/hatch.sh`, then `$KATANA_HATCH_REPO_DIR/hatch.sh`, then
  `~/.local/share/katana/hatch/hatch.sh`.
- **Web interface on port 81 instead of 80:** another site or a
  `conf.d/*.conf` already listens on port 80, or a modified nginx `default`
  site was kept. Check with `sudo nginx -T | grep listen`.
- **"no released version pinned" for HORIZON:** expected until a HORIZON
  release with `horizon.zip` and `horizon.zip.sha256` is published and entered
  in `configs/ui_versions.conf`.
- **Unattended run exits with 1 and "REFUSED":** a destructive step needs
  `KATANA_ALLOW_DESTRUCTIVE=<class>`; the message names the class.
- **Klipper does not start after an engine switch:** rebuild and flash every
  MCU with firmware from the new engine (`[2] FORGE → [2]`), then check
  `journalctl -u klipper`.

## Contributing

- Work on a branch, one topic per pull request; `main` stays green.
- Every prompt goes through the `katana_*` helpers in `core/interaction.sh`
  (`katana_confirm`, `katana_read_value`, `katana_read_menu`,
  `katana_confirm_destructive`), never a bare `read`. New destructive paths
  need a case in `tests/test_interaction_sweep.sh`.
- A new module goes into the loader list in `katanaos.sh` and into
  `OPT_MODULES` in `tests/test_modules.sh`.
- Check the exit code of every network call; a failure must never be reported
  as success.
- Run the test suites and `shellcheck -S error` (see
  [Testing status](#testing-status)) before opening a pull request.
- User-facing output, comments and documentation are in English.

## License

KATANAOS is free software under the GNU General Public License v3
([`LICENSE.txt`](LICENSE.txt)).

Created by **Extrutex**.
[![Buy Me A Coffee](https://img.shields.io/badge/Buy%20Me%20A%20Coffee-support-yellow.svg)](https://Ko-fi.com/3dw_sebastianwindt)
