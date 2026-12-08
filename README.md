<div align="center">
<img width="480" alt="KATANAOS" src="https://github.com/user-attachments/assets/b0349cc9-87d3-4dc7-b240-b1a6e9dfb27d" />

  <h1>KATANA</h1>
  <p><strong>Installer and maintenance tool for Klipper printer hosts</strong></p>

  <a href="https://www.gnu.org/licenses/gpl-3.0">
    <img src="https://img.shields.io/badge/License-GPLv3-blueviolet.svg" alt="License: GPLv3">
  </a>
  <img src="https://img.shields.io/badge/Platform-Debian%20%7C%20Raspberry%20Pi%20OS-ff00bf.svg" alt="Platform: Debian, Raspberry Pi OS">
  <img src="https://img.shields.io/badge/Language-Bash%20%C2%B7%20Python%20%C2%B7%20Rust-00ffff.svg" alt="Language: Bash, Python, Rust">

  <p>Maintained by Sebastian Windt · 3D-Windt (<a href="https://3d-windt.de">https://3d-windt.de</a>)</p>
</div>

<hr/>

KATANA (entry point `katanaos.sh`, version v2.6) sets up and maintains a
Klipper printer host from one terminal tool: Klipper, Moonraker, a web
interface behind nginx, MCU firmware including Katapult and CAN bus, optional
extensions, updates and diagnostics. It runs as an interactive menu, or
unattended with documented exit codes for provisioning several machines from
a script.

It is written for people who build and run Klipper machines and want an
install path they can audit: pinned and checksummed downloads, rollback on
failure, no destructive step without explicit consent, and an honest record of
what has and has not been verified.

## Contents

- [Quick start](#quick-start)
- [What it installs](#what-it-installs)
- [Unattended installation](#unattended-installation)
- [Safety model](#safety-model)
- [Architecture](#architecture)
- [Rust migration status](#rust-migration-status)
- [Update API and update service](#update-api-and-update-service)
- [Supported setups](#supported-setups)
- [Tests and CI](#tests-and-ci)
- [Verification status](#verification-status)
- [Troubleshooting](#troubleshooting)
- [Security](#security)
- [Contributing](#contributing)
- [License](#license)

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

`./katanaos.sh --help` lists all commands, `./katanaos.sh --version` prints the
version. The log is written to `katana.log` in the repository directory.

Recommended order for a new machine:

1. `[1] QUICK START` – Klipper, Moonraker, web interface
2. `[2] FORGE → [4] Linux Host MCU` – only if the host itself acts as an MCU
3. `[2] FORGE → [1] Katapult` – bootloader on the board
4. `[2] FORGE → [2] Build Klipper Firmware` – build, flash, then copy the MCU
   line shown by the scanner into `printer.cfg`

Later firmware rebuilds: `[2] FORGE → [3] Saved Boards Manager`.

## What it installs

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

**Quick start.** Klipper, Moonraker, one web interface with its nginx site,
systemd services and PolicyKit rules in one pass. Each step is checked before
the next one starts.

**Web interfaces.** Mainsail, Fluidd or HORIZON, each at a pinned version
verified against a SHA-256 before extraction. Versions and checksums are kept
in one place, [`configs/ui_versions.conf`](configs/ui_versions.conf); a missing
version or checksum aborts the installation. HORIZON has no published release
yet, so selecting it stops with that reason before anything is downloaded.

**FORGE (MCU firmware).** Katapult bootloader, a three-phase Klipper firmware
build and flash (prepare, configure and build, flash and verify), saved board
configurations for later rebuilds, Linux host MCU, CAN interface setup, and an
MCU scanner that prints the `canbus_uuid` / `serial` lines for `printer.cfg`.
After flashing, KATANA looks for the MCU again. Board definitions come from the
HATCH registry (`~/.config/katana/registry/`); KATANA keeps no board list of its
own.

**Extras** (install and remove):

| Category | Components |
|---|---|
| Web UI | Mainsail, Fluidd, HORIZON |
| Vision | Crowsnest, KlipperScreen |
| Probes | Smart Probe, Cartographer, Beacon, BTT Eddy, Bed Distance Sensor |
| Multi-material / toolchanger | Happy Hare, StealthChanger, MADMAX |
| Tuning / macros | KATANA Flow, NEXUS A.Z.M., ShakeTune, OctoPrint |
| System | Log2Ram, backup, restore |
| Security | firewall, SSH, PolicyKit |

**Settings.** Install profile (`minimal`, `standard`), instance manager for
additional `printer_data` instances, uninstaller, and an engine switch between
Klipper, Kalico and RatOS. The engine switch keeps the existing checkout; every
MCU then needs firmware built from the new engine. KATANA states this and never
flashes on its own.

## Unattended installation

The standalone Rust command is `katana install`. It accepts explicit instance
paths and offers the same four exit codes. See the [native CLI contract](docs/RUST_BINARIES.md#unattended-installation).

```bash
./katanaos.sh install --profile standard --dry-run            # print the plan, change nothing
./katanaos.sh install --profile standard --ui mainsail --yes
./katanaos.sh install --profile minimal --ui none --yes       # Klipper + Moonraker only
```

| Flag | Values | Default |
|---|---|---|
| `--profile` | `minimal` (Klipper + Moonraker) · `standard` (+ web UI) | `standard` |
| `--ui` | `mainsail` · `fluidd` · `horizon` · `none` | `mainsail` |
| `--yes`, `-y` | required for an actual installation | – |
| `--dry-run` | print the plan, change nothing | – |

| Exit code | Meaning |
|---|---|
| `0` | success |
| `1` | a step failed (named on stderr); with `--dry-run`: a step is `BLOCKED` |
| `2` | invalid invocation: unknown flag, missing value, removed profile `power` |
| `3` | `--yes` missing |

An unknown flag aborts instead of being ignored.

`--dry-run` also performs the offline part of the web UI source check (pinned
version, checksum, mirror variables). A step that is certain to fail is shown
as `BLOCKED: <reason>`, for example `horizon   BLOCKED: no pinned release`. A
real run performs the same check before it installs anything, so it does not
stop halfway for a reason that was known up front.

Unattended runs never wait for input: plain questions take their documented
default, menus end, and destructive steps are refused unless
`KATANA_ALLOW_DESTRUCTIVE` names their class (see [Safety model](#safety-model)).

**Internal mirror.** Set `KATANA_<UI>_URL` (`https://` or `file://`) **and**
`KATANA_<UI>_SHA256`, for example `KATANA_MAINSAIL_URL` and
`KATANA_MAINSAIL_SHA256`. A URL without its checksum is refused, because a
checksum served by the same mirror proves nothing. A mirror cannot install an
interface that has no pinned version in `configs/ui_versions.conf`.

## Safety model

**Pinned, checksummed downloads.** Web UI archives are checked against the
SHA-256 pinned in `configs/ui_versions.conf` (or, for HORIZON's scheme, the
`<asset>.sha256` of the same pinned release). Before extraction the archive is
tested (CRC) and its entries are checked: no absolute paths, no `..`, no
symbolic links. Network downloads check their exit status; a failed download is
never reported as success.

**Rollback.** If nginx rejects a new site configuration, KATANA restores the
previous nginx state. The Rust web UI installer (see
[Rust migration status](#rust-migration-status)) additionally keeps the previous
bundle and site until a loopback request to the new site returns the expected
`index.html` and a per-activation nonce, and rolls back otherwise. `update-api
upgrade` records the previous state of each component; `rollback -- NAME`
restores it, and a failed follow-up step (pip, build) triggers an automatic
rollback.

**Consent for destructive steps.** Flashing, deleting, overwriting
`printer.cfg`, engine switches, uninstalling, restoring backups and changes to
auto-restart drop-ins all pass through one confirmation gate
(`katana_confirm_destructive` in [`core/interaction.sh`](core/interaction.sh)).
`--yes` is consent to the requested installation only. Unattended, each class
must be named explicitly:

```bash
KATANA_ALLOW_DESTRUCTIVE=flash,uninstall ./katanaos.sh ...
```

| Class | Covers |
|---|---|
| `flash` | firmware build and flash, Katapult, DFU and CAN flashing, stopping Klipper for a flash |
| `delete` | a saved board, a printer instance |
| `overwrite` | replacing existing files with generated content (`printer.cfg`, CAN UUID, `can0` interface, engine switch directories, an existing web UI bundle or site) |
| `uninstall` | every removal path |
| `reinstall` | installing over an existing checkout of an extension |
| `restore` | restoring a backup or snapshot over live data |
| `repair` | the Dr. KATANA auto-healer |
| `reset` | writing or removing auto-restart drop-ins under `/etc/systemd` |

There is no value meaning "all". Tokens are matched exactly, so `flashing` does
not authorise `flash`.

**`printer.cfg` is protected.** The config wizard writes a timestamped backup
before replacing a file and stops if the backup fails. NEXUS edits keep the
`SAVE_CONFIG` block intact and require the owning Klipper instance to be
stopped.

**Only its own files are removed.** HORIZON is only replaced or removed when
the directory is a managed bundle. Foreign systemd units or polkit rules with
the same name are never overwritten. On a fresh Debian host the unmodified
nginx `default` site is disabled so the first interface gets port 80; a
modified `default` site is only disabled after explicit confirmation.

## Architecture

| Path | Role |
|---|---|
| [`katanaos.sh`](katanaos.sh) | Entry point: argument parsing, module loader, interactive menu, unattended flow |
| [`core/`](core) | Logging, prompts and consent gate, UI renderer, environment check bridge, unattended planner, service and engine management |
| [`modules/`](modules) | Feature modules: Klipper install, web UI, firmware and CAN, extras, system (backup, instances, update API, uninstaller), security, diagnostics |
| [`katana_core/`](katana_core) | Python standard-library modules: environment check, config validator, flash registry metadata, bridge report validation |
| [`rust/`](rust) | Rust binary `katana`, the target of the ongoing migration |
| [`configs/`](configs) | Pinned UI versions, templates for services, polkit rules and macros |
| [`tests/`](tests) | Bash behaviour suites and pytest suites (see [Tests and CI](#tests-and-ci)) |

Board and firmware data come from HATCH. KATANA looks for `hatch/hatch.sh`,
then `$KATANA_HATCH_REPO_DIR/hatch.sh`, then
`~/.local/share/katana/hatch/hatch.sh`. Without HATCH, firmware and board
functions are unavailable and say so.

Python and Rust modules are command-line programs that return JSON; the Bash
side calls them and validates the result. There is no shared state.

## Rust migration status

KATANA is moving from Bash to a single static Rust binary, one module at a
time. `katanaos.sh` stays the entry point; a Bash module is removed only once
the Rust replacement covers its tested behaviour. The plan and its exit
criteria are in [`docs/RUST_CORE_MIGRATION.md`](docs/RUST_CORE_MIGRATION.md).

The Rust binary is **opt-in**. It is used only when `KATANA_RUST_BIN` names an
absolute path to an executable; it is never searched for on `PATH`, downloaded
or installed by KATANA. With the variable unset, the existing Python and Bash
paths are used.

| Module | Implementation today | Used by default | Automated tests (CI) | Real host / hardware |
|---|---|---|---|---|
| Environment check | Rust `env-check`, Python, Bash fallback | Python | Rust unit tests, CLI and bridge contracts, native and ARM under QEMU | pending |
| Config check (`printer.cfg`, `moonraker.conf`) | Rust `config-check`, Python, Bash fallback | Python | as above, plus differential tests against the Python validator | pending |
| Web UI install | Rust `install-ui`, Bash | Bash | Rust installer contracts native and under QEMU; Bash suite `test_web_ui.sh` | pending: live download, nginx/systemd activation, Raspberry Pi |
| Web UI removal, menu-based Moonraker registration | Bash | Bash | `test_web_ui.sh` | pending |
| Klipper + Moonraker install | Rust `install-klipper` / `install-moonraker`, Bash | Bash | Rust installer tests with recording fakes for git, pip, apt, sudo and systemd, native and under QEMU; release-CLI and Bash-bridge contracts | pending: live systemd/polkit, network, Raspberry Pi |
| Unattended flow | Rust `install`, Bash | Bash | Native plan, preflight, JSON and exit codes, process cancellation, full installation with recording host adapters | Raspberry Pi 4 on Debian 13, fresh install and repeat run with the standard Mainsail profile |
| Update API | Rust `update-api`, Bash | Bash | Local wire comparison, cross-backend web recovery at each rename, refused Git merges, queued restarts, cancellation and Bash service binary selection. Native and ARM contract jobs include step 6a. | Hosted step-6a results and Raspberry Pi acceptance pending |
| Update service | Bash | Bash | Unit rendering, polkit rules and service runner tested with recording commands | Real systemd and polkit pending |
| Engine switch, instances, backup/restore, uninstaller | Bash | Bash | interaction sweep; engine switch behaviour tests with stubs | pending |
| Firmware build/flash, Katapult, CAN | Bash, Python flash registry | Bash | interaction sweep with recording stubs; flash registry pytest | **hardware acceptance pending** |
| Extras (NEXUS A.Z.M., probes, others) | Bash | Bash | NEXUS behaviour tests; probe installers with stubs; others syntax and load checks only | pending |
| Menus / terminal UI | Bash | Bash | module integrity harness | – |

Using the Rust binary from a source build:

```bash
cargo build --manifest-path rust/Cargo.toml --locked
export KATANA_RUST_BIN="$PWD/rust/target/debug/katana"
"$KATANA_RUST_BIN" config-check --printer /path/to/printer.cfg --moonraker /path/to/moonraker.conf --json
```

`config-check` is a structural check, not a Klipper configuration load:
include targets are checked for existence, not expanded. It reads only the
files given, changes nothing and makes no network requests. Exit codes: `0` no
fatal findings, `1` fatal findings or read errors, `2` invalid arguments.

If a configured binary is unusable or returns an invalid report, the
environment and config checks fall back to Python with a warning; a valid fatal
report stops the operation. For `install-ui`, `install-klipper` and
`install-moonraker`, an unusable binary or a failed result aborts the attempt
instead of falling back. The Bash bridge still needs
`python3` to validate the JSON; the standalone binary does not.

Static binaries are built in CI for `aarch64-unknown-linux-musl` and
`armv7-unknown-linux-musleabihf` and published as CI artifacts (14-day
retention), not as releases. ARMv6 boards are not covered. Targets, artifact
verification and the installer contracts:
[`docs/RUST_BINARIES.md`](docs/RUST_BINARIES.md).

## Update API and update service

`./katanaos.sh update-api contract|status|refresh|upgrade|rollback [-- NAME]`
implements the `fluxraker-update/1` contract for Klipper (or Kalico/RatOS),
FLUXRAKER, HORIZON and KATANA itself. `status` is read-only and offline;
`upgrade` saves a rollback point first; `rollback -- NAME` restores it.
Concurrent runs are excluded by a lock.

`./katanaos.sh update-service install --yes` installs a
`katana-update@.service` template unit and a narrowly scoped polkit rule so
that a hardened API service can start update runs. Read the security boundary
in the documentation before enabling it on hosts with passwordless `sudo`.

Details: [`docs/UPDATE_API.md`](docs/UPDATE_API.md),
[`docs/UPDATE_SERVICE.md`](docs/UPDATE_SERVICE.md).

## Supported setups

- **OS:** Debian-based systems – Raspberry Pi OS Lite (Bookworm, Bullseye) and
  Debian. Other distributions get a warning from the environment check.
- **Hardware:** Raspberry Pi 3/4/5/Zero 2, other single-board computers, or a
  generic Linux host.
- **User:** a normal user with `sudo` rights; `sudo` is used for packages,
  services, nginx and system configuration.
- **Tools:** `bash`, `git`, `curl` or `wget`, `unzip`. `python3` (standard
  library only) enables the Python environment and config checks; without it
  the Bash fallback is used.
- **Multiple instances:** the instance manager creates additional
  `printer_data` instances; NEXUS stops only the Klipper unit that reads the
  `printer.cfg` it edits.
- **Update service:** needs systemd ≥ 236 and polkit ≥ 0.106 with JavaScript
  rules (Raspberry Pi OS / Debian Bookworm or Trixie). On Bullseye (polkit
  0.105) the installation is refused; the menu and `update-api` still work.

## Tests and CI

CI runs on every pull request and on pushes to `main`
([`.github/workflows/ci.yml`](.github/workflows/ci.yml)):

| Job | What it runs |
|---|---|
| `tests` | full pytest suite; module integrity harness; update API contract tests; update service tests; NEXUS A.Z.M. behaviour tests (also under `bash -u`); web UI module tests |
| `headless-install` | unattended install with stdin closed, external commands stubbed |
| `headless-install-container` | the same as root in a `debian:bookworm-slim` container with real nginx (`nginx -t` really runs; systemd stays stubbed) |
| `interaction-sweep` | every interactive and destructive entry point without a terminal and with an unattended PTY; engine switch and probe installer behaviour |
| `shellcheck` | all shell files at error severity |
| `rust-core` | `cargo fmt --check`, Clippy with `-D warnings`, `cargo test --locked`, build; Rust CLI, bridge and installer contract tests; interaction sweep with the Rust binary selected |
| `rust-arm` | after all jobs above: static release builds for aarch64 and armv7, ELF architecture and static-linkage check, Rust tests and CLI contracts under QEMU, packaging with vendored source rebuilt offline, archive plus SHA-256 as CI artifact |

Run the suites locally as a normal user. External commands are stubbed and
everything is written below temporary directories:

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

Rust (from the repository root):

```bash
cargo fmt --manifest-path rust/Cargo.toml --all -- --check
cargo clippy --manifest-path rust/Cargo.toml --all-targets --locked -- -D warnings
cargo test --manifest-path rust/Cargo.toml --locked
cargo build --manifest-path rust/Cargo.toml --locked
KATANA_RUST_BIN="$PWD/rust/target/debug/katana" python3 -m pytest -q \
  tests/test_rust_config_check.py tests/test_check_bridge.py tests/test_rust_install_ui.py \
  tests/test_rust_install_klipper.py tests/test_rust_update_api.py
```

The Rust contract tests are skipped in a Python-only run unless
`KATANA_RUST_BIN` is set; CI builds the binary and runs them.

Exception to "temporary directories only": `tests/test_headless_install.sh`
run as root passes `sudo` through and writes the real `/etc/nginx`. It refuses
to run as root unless `KATANA_TEST_ROOT_OK=1` is set, which only the disposable
CI container does.

## Verification status

What the automated tests prove, and what they do not.

| Area | Proven by automated tests | Not yet proven |
|---|---|---|
| Unattended install | runs to completion with stdin closed; plan, exit codes, refusal without `--yes`; real nginx configuration in a container | services actually starting under systemd on a real host |
| Web UI install, nginx handling, removal | checksum enforcement, archive checks, port selection, rollback on nginx failure, removal only of managed bundles (local fixtures, stubbed nginx/dpkg) | live release download and activation on a real host |
| Destructive paths (flash, CAN, uninstall, restore) | every entry point terminates without a terminal and refuses without consent; flash tools are recording stubs | – |
| **Katapult, CAN bus, firmware flash** | nothing is flashed without consent; failures are not reported as success | **firmware arriving on a real board; a real CAN bus coming up** |
| Engine switch Klipper ↔ Kalico ↔ RatOS | cloned repositories, moved directories, `printer.cfg` untouched (stubs) | switch on a real host |
| NEXUS A.Z.M. install/remove | behaviour on sample `printer.cfg` files, including interruption | – |
| Update API / update service | Both backends exercised through the Bash bridge. Local fixtures cover partial Git status, rollback-point write failures, web recovery and service restarts at each recorded rename, and executable access as the unit user. | Hosted step-6a QEMU run, live downloads, real systemd/polkit and Raspberry Pi acceptance |
| Rust `env-check`, `config-check`, `install-ui`, `install-klipper`, `install-moonraker` | unit and contract tests, natively and for aarch64/armv7 under QEMU; static ELF verification | Raspberry Pi acceptance |
| Linux host MCU, diagnostics | syntax and load checks | behaviour |

Hardware acceptance is open. The next step is a Raspberry Pi with no printer
attached. This table is updated when acceptance runs have taken place, not
before.

## Troubleshooting

- **Log file:** `katana.log` in the KATANA directory.
- **"has Windows line endings (CRLF)":** the checkout was converted. Run the
  `sed` command printed by the error, or re-clone after
  `git config --global core.autocrlf false`.
- **"HATCH is not available":** firmware and board functions need HATCH; see
  the lookup order under [Architecture](#architecture).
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

## Security

Moonraker allows clients in `[authorization] trusted_clients` to connect without
authentication. A new KATANA config always trusts `127.0.0.1` and `::1`. It also
trusts directly connected subnets on the IPv4 default interface when the whole
route prefix lies in `10.0.0.0/8`, `172.16.0.0/12`, `192.168.0.0/16` or
`fc00::/7`. If a route for the same subnet or part of it uses a gateway,
another interface, a source selector or a policy table, KATANA omits the
whole subnet. Host routes for local delivery in the local table are exempt.
The preview names the conflicting route and lists public prefixes that need
an explicit override.
If discovery finds no eligible private subnet, only localhost is trusted.

Use `--dry-run` to see the list. To choose the networks explicitly, pass, for
example, `--trusted-clients 192.0.2.0/24,2001:db8::/64` to `katana install` or
`katana install-moonraker`. For the Bash installer and its Rust bridge, set
`KATANA_TRUSTED_CLIENTS` to the same comma-separated CIDRs. Loopback is always
included. Both paths reject `/0`. Existing installations keep their trust list
when the installer reuses `moonraker.conf`. To change that list, edit
`trusted_clients` in the file's `[authorization]` section.

Please do not report vulnerabilities in public issues. See
[`SECURITY.md`](SECURITY.md) for scope and how to report.

## Contributing

Pull requests are welcome. Rules for prompts, consent, network calls and tests
are in [`CONTRIBUTING.md`](CONTRIBUTING.md).

## License

KATANA is free software under the GNU General Public License v3
([`LICENSE.txt`](LICENSE.txt)).

Maintained by Sebastian Windt · 3D-Windt (https://3d-windt.de)

[![Buy Me A Coffee](https://img.shields.io/badge/Buy%20Me%20A%20Coffee-support-yellow.svg)](https://Ko-fi.com/3dw_sebastianwindt)
