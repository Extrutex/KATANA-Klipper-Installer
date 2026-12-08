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

## Current milestone — config-check CLI (2026-12-01)

- `katana config-check --printer PATH --moonraker PATH [--json]` is available;
  either path alone is also valid. It only reads explicitly selected files.
- Findings/report serialization are shared with `env-check` in `report.rs`.
- Parser handles INI delimiters, defaults, duplicate detection, inline comments
  and indented multiline macro values. Includes are existence checks only;
  the validator does not assemble a complete Klipper include tree.
- The original Python test classes run unchanged against a Rust CLI adapter.
  Differential tests compare finding names, severity, readiness and exit codes;
  detail prose is not byte-for-byte identical. The Rust CI job requires them.
- Intentional stricter behaviour: non-finite motion limits and include-directory
  read failures are fatal; duplicate path arguments are invocation errors.
  Config-directory names containing glob metacharacters are treated literally.
- `glob` is the first pure Rust build dependency, used only for matching individual
  path components. Includes retain Python's non-recursive `**` behaviour; matching
  a hidden filename requires an explicit leading dot. Section names use an explicit final-`]` grammar shared with the Python
  validator; see the Linux CI compatibility correction below.
- This is the callable validator milestone, not completion of the full step-2
  exit criterion. No real hardware, systemd, nginx or production configs were
  used for this milestone. The integration below retains the Python/Bash paths.

The UI installer port remains after the bridge review. ARM static binary builds
and real-host acceptance are still pending.

### Local verification of this milestone

- `cargo fmt --all -- --check`, Clippy with `-D warnings`, 20 Rust unit tests,
  and the release build pass (locked dependencies; local runs offline).
- Full pytest run with `KATANA_RUST_BIN` set: 165 passed, including 71 Rust CLI
  contract/differential cases. The CI command was also checked from `rust/`.
- `shellcheck -S error` over all shell files passes.
- `tests/test_modules.sh` is not fully green: NEXUS reports
  `TERM during rewrite: printer.cfg unchanged` as a failure, both normally
  and under `bash -u`. The same failure reproduces when running the NEXUS
  suite from an unmodified `git archive` of the starting commit `c44e110`.
  This is an existing failure, not fixed or waived by the Rust milestone.
  The harness also reports the existing guarded `run_can_setup` wiring warning.

## Bash bridge milestone (2026-12-01)

- `KATANA_RUST_BIN` explicitly selects an absolute executable binary. No binary
  discovery, downloads or installs happen when loading modules.
- `katana_check_report` in `core/env_check.sh` routes preflight, config menu and
  Moonraker config validation to Rust, Python, then the existing Bash fallback.
  The bridge still requires Python 3 to decode JSON; the standalone Rust CLI does not.
- `katana_core/bridge_report.py` validates report types, completeness of environment
  checks, verdict/exit-code consistency and dependency package names. Details are
  escaped before terminal rendering. Reports listing fatal findings are never
  retried through a weaker backend.
- Internal bridge results: 0 ready, 1 valid fatal findings, 2 backend unavailable
  (caller may use Bash), 3 failed process with an invalid report (abort). The
  Moonraker helper maps result 3 to a separate validation-error status; the
  installer aborts without renaming or recreating the existing config.
- Config menu returns its actual validation result, including on the basic Bash
  fallback. Dependency installs use argument arrays and refuse password prompts
  during unattended runs; package-install failures abort preflight.
- Bridge coverage uses fake backends, sudo/pip recorders and temporary HOME/configs.
  Real Rust integration tests exercise only `config-check`. The Rust CI job
  requires both the CLI contract and bridge suites.
- Independent review is required before merging the shell/Moonraker changes;
  Python/Bash fallback removal and hardware acceptance remain pending.

### Bridge verification

- Full pytest run with the built Rust CLI selected: 206 passed, including 41
  bridge cases and 71 Rust CLI contract/differential cases.
- Engine/probe suite: 67 passed. Interaction sweep: 147 passed; answered-PTY
  cases require util-linux and remain CI-only on the macOS development host.
- Shell syntax, loader/function-resolution checks and Shellcheck pass. The
  module harness still fails the pre-existing NEXUS TERM case recorded above.
- No production configuration or printer hardware was used. Privileged and
  network operations in bridge/installer tests were replaced with local fakes.

## Review corrections and deterministic TERM test (2026-12-01)

Independent review identified four issues; each correction has regression coverage:

- Numeric separators are accepted in Python-compatible positions (`7_125`,
  `10_000`, `1.2_5e+0_2`). Leading/trailing/doubled separators and separators
  next to exponent markers remain invalid. Non-finite motion limits remain fatal.
- The bridge receives the explicitly requested config scope and requires a syntax
  finding for each requested root. Successful syntax reports must contain the
  applicable section/port/authentication or printer/MCU/kinematics checks; missing
  or duplicated required findings are rejected. Motion-limit findings must pair.
- An include ending in `/` requires a directory, including wildcard matches;
  an ordinary file no longer satisfies a trailing-slash include.
- Missing-package names cannot end in `+` or `-`, preventing APT action suffixes
  from turning an install argument into an unintended package removal or action.

The NEXUS TERM failure above was a test-harness issue: the sandbox denies process
listing, so `pkill -P` could not deliver the signal and its failure was discarded.
The instrumented renderer now starts a child that signals its installer parent
with `kill -TERM "$PPID"`. The test also requires exit 143 and verifies the
renderer does not continue, in addition to checking config bytes and cleanup.
Only the test changes; NEXUS runtime code and motion macros are unchanged. The
fix was developed separately on `fix/nexus-term-harness` and applied to this
working tree for combined verification.

Verification: 234 Python/CLI tests, 20 Rust tests, Clippy and the release build
pass. NEXUS: 173 passed normally and 173 passed under `bash -u`. No printer
hardware or production config was involved.

Independent re-review: all four findings were checked after correction, with no
remaining blocking findings. The reviewer independently reran the 140 Rust CLI/
bridge tests and both NEXUS variants (173 each). The combined module harness now
passes all 8 checks; its existing guarded `run_can_setup` wiring warning remains.
Shellcheck and whitespace checks pass. ARM builds and real-host acceptance remain
open; the changes are local to the task branches.

## Static ARM build milestone (2026-12-01)

- Explicit target settings in the repository `.cargo/config.toml` select bundled
  `rust-lld`, self-contained musl objects and static CRT for aarch64 and armv7
  hard float. Native builds retain their defaults. ARM CI pins Rust 1.99.1.
- Both release binaries build offline on the development host; both ARM unit-test
  executables also link successfully (`cargo test --no-run`). ELF verification
  confirms 64-bit AArch64 and 32-bit EABI5 hard-float ARM with no interpreter or
  shared-library dependency.
- `scripts/verify_rust_binary.py` is the standard-library-only artifact gate;
  27 negative/positive fixtures cover architecture, linkage, truncation and ABI.
- The new ARM CI matrix waits for all six existing checks before building. It
  runs Rust unit tests and release CLI/bridge contracts under QEMU, verifies the
  ELF output, packages the binary, license, manifest and vendored source, then
  rebuilds that source offline before uploading the tar archive and SHA-256.
  Artifact lifetime is 14 days; it does not create releases or deploy anything.
- Both archive packaging paths have been executed locally, and archive checksums,
  binary manifests, executable permissions and vendored licenses verified.
- Native pytest: 261 passed. Formatting and Clippy pass. Workflow YAML parses,
  its upstream gating is checked and every new shell step passes Shellcheck.
- Local QEMU execution is not available. Hosted CI has not been run from this
  local working tree. These remain unverified until the workflow runs; real Pi
  acceptance without an attached printer remains a separate next step.

See `RUST_BINARIES.md` for targets, build commands and artifact contents.

Independent ARM review and re-review found no remaining blocking findings. The
artifact gate was strengthened to require every upstream CI job. Both local
archives were checked independently, then repacked without AppleDouble metadata
and with fresh per-invocation staging to avoid nested source copies on repeated
packaging. Checksums, executable modes, static ELF manifests, portable vendored
source and dependency licenses pass. Both extracted sources also rebuilt offline
from temporary directories outside this repository. QEMU, hosted CI and Pi
acceptance have not been executed locally and remain explicitly pending.

## Hosted ARM validation and section-grammar correction (2026-12-01)

The isolated `ci/rust-arm-validation` branch starts from public main and contains
only the reviewed Rust validators/tests plus its validation workflow. It excludes
the separate installer integration history. The first hosted Linux run exposed
the different ConfigParser section grammar in Python 3.9 and 3.11 for embedded
bracket classes. Both validators now explicitly preserve the final closing
bracket, with regression cases for positive and negated include character classes.
This correction is copied back into the integration worktree as well.

Hosted validation is now complete for the isolated Rust source snapshot at
`8b40ea9ab259ac77b7f0513cf761f0a8b4a85119`:
https://github.com/Extrutex/KATANA-Klipper-Installer/actions/runs/46757077597

- Native Linux: 21 Rust unit tests and 207 Python/CLI/ELF tests passed.
- QEMU aarch64: static ELF verified; 21 Rust tests and 88 release-CLI contracts passed.
- QEMU armv7 hard float: static ELF verified; 21 Rust tests and 88 release-CLI contracts passed.
- Main was not modified; the read-only validation branch is based directly on public main,
  with verified personal author/committer metadata and no installer integration history.
- The parser correction was independently reviewed and copied back here; local integration
  pytest now reports 267 passed, Rust 21 passed, and both local ARM archives were rebuilt.

This proves the isolated Rust validators under Linux and QEMU. The complete Bash
integration CI and real Pi acceptance remain separate; no physical printer was accessed.

## Step 3 milestone — web UI installer (2026-12-05)

The native binary now installs a pinned UI, atomically exchanges an existing
web directory and validates the nginx site before activation. It keeps the old
bundle and vhost through service activation. A failed validation or service
operation restores the web root, previous configuration and link targets.
Rollback failures report the recovery location. The checked-in HORIZON pin
still reports BLOCKED. See [the command contract](RUST_BINARIES.md#web-ui-installation)
for arguments, consent, runtime requirements and exit codes.

The menu and unattended planner select Rust through an absolute
`KATANA_RUST_BIN`. Bash validates the UI, operation, JSON verdict and exit status
before reporting success. Selecting an unusable binary or receiving a failed
result aborts that attempt. Leaving the variable unset selects the existing
Bash installer. Removal and Moonraker registration continue to use Bash.

Local tests use generated ZIP files, temporary filesystems and recording host
adapters. They cover pinned and release-sidecar digests, a blocked or missing
pin, archive limits, traversal and symlink rejection, checkout protection,
overwrite consent, staging and exchange failure, port allocation, Debian
default-site handling, and nginx/service rollback on fresh and existing sites.
The legacy installer has no numeric ZIP size limit. The Bash removal cases
still run in `tests/test_web_ui.sh`.

### Review findings and corrections

The first implementation accepted a successful reload as proof of activation.
The installer now keeps the old bundle and nginx backups until an unprivileged
loopback request to the selected port returns HTTP 200 and the response matches
the SHA-256 of the live `index.html`. The probe bypasses proxies and retries
during worker handoff. A failed probe enters the same rollback as a failed
reload. Recording fixtures cover stale content, a redirect with the correct
body, and a new worker that starts serving on the second request.

The read-only plan now inspects the existing bundle and nginx site for
overwrite requirements before headless installation can start Klipper or
Moonraker. The interactive bridge uses that plan to offer overwrite consent
for a tree containing private files or symlinks. The headless HORIZON plan
prints `BLOCKED: no pinned release` once for the UI step.

Both plan and apply resolve the log destination before checking overlap with
the web root. Provisioning checks the Debian nginx executable even when the
account's PATH omits its directory. Activation upgrades runtime-only systemd
enablement to persistent enablement and restores runtime-only enablement on
rollback. ZIP entry counts and central-directory metadata are bounded before
the archive index is allocated. The native CI job now requires the overwrite
refusal and file-preservation case to pass after building the binary.

### Second review round

- Each activation writes a fresh 128-bit nonce into an exact nginx location.
  After reload, loopback requests must return HTTP 200 for both the expected
  index bytes and the new nonce. A release-binary regression exchanges the
  bundle, serves the new index with the previous worker's nonce, and checks
  that rollback restores the old files and site. A second case accepts a
  worker handoff on retry.
- Replacement checks the existing tree at preflight and again immediately
  before exchange. It checks device IDs without following symlinks. On Linux
  it also decodes mount points from `/proc/self/mountinfo`, including file
  and directory bind mounts on the same filesystem. An unreadable mount
  table blocks replacement. macOS uses the mounted-on paths from `statfs`.
  If a mount appears during activation, cleanup retains the old tree and
  reports its location. Tests use synthetic mount records and device IDs.
- Plan and apply check the final access and error log paths. A symlink or
  non-regular file at either destination blocks the operation before
  provisioning or nginx validation. Both paths also check for an existing
  transaction and report where to inspect its recovery files. Exclusive
  directory creation still protects competing installs after preflight.
- The second round accounted for each server block's implicit listener and
  reserved port 80 for an unresolved include or unreadable main config. The
  third round below corrects both cases. The generated site claims
  `default_server` only when port 80 is available.
- Both the release ZIP and its checksum transfer have a 600-second deadline
  and a low-speed cutoff of 1 KiB/s for 30 seconds. Recording curl tests check
  the arguments, simulate a timeout on each transfer and verify staging cleanup.
- The blocked-pin bridge test puts recording host executables on `PATH`
  and checks that the real backend reaches none of them. Dry-run output
  names the pinned release for deployment and explicitly reports reuse
  when `--keep-installed` will serve the existing files.

### Local verification after the second review

Native formatting, Clippy on all targets with warnings denied, all 47 Rust
tests and the release build passed offline. Shellcheck at error severity
passed for `core/headless.sh`, `modules/ui/install_ui.sh` and
`tests/test_interaction_sweep.sh`.

| Suite | Release binary selected | Binary unset |
|---|---:|---:|
| Five selected pytest files (installer, bridge, config, environment and flash registry) | 165 passed | 134 passed, 31 binary-dependent cases skipped |
| Bash web UI | 25 passed | 25 passed |
| Module integrity | 8 passed | 8 passed |
| Interaction sweep | 151 passed | 147 passed |

Each module run also passed 173 NEXUS cases in normal Bash and 173 under
`bash -u`. The existing guarded `run_can_setup` wiring warning remains.
Python connectivity was blocked locally. The module harness skipped its
optional full pytest invocation. The interaction sweep skipped answered PTY
cases because the local `script` lacks the util-linux interface.

Live release downloads, real Linux bind mounts, Debian provisioning,
nginx/systemd activation and Pi acceptance remain unverified. Hosted CI and
ARM emulation for this installer revision are pending. The earlier hosted ARM
results apply to the validators. The Bash installer remains available pending
independent re-review and real-host acceptance.

### Third review round on `eb6aa3c`

- After a failed activation and successful rollback rename, the installer
  checks the returned payload for mounts before recursive cleanup. If the
  check fails, it keeps the stage and reports its path alongside the activation
  error. A probe fixture simulates a nested mount during both a fresh install
  and a replacement and verifies that the staged contents survive.
- Bundle reuse rejects group- or world-writable files and directories.
  Regression cases cover the web root, the index, an asset directory and a
  nested file. Replacement still requires overwrite consent.
- An include outside the scanned Debian layout blocks automatic port selection.
  Tests put port 81 behind a main-config include and a server-level include.
  Both plan and apply identify the unresolved include before downloading, even
  with overwrite consent. A further case covers an nginx directory whose name
  would expand as a glob in an include path. The CLI has no explicit port override.
- Both access and error logs must have a single hard link. Tests link each log
  to the retained index and verify that plan and apply refuse it.
- A missing nginx directory or main config blocks plan and apply before download.
  A pending Debian package install can supply its own config directory. Tests
  cover the missing paths, a custom directory, an already installed executable
  and a fresh package install. Apply reads the provisioned config again under
  the transaction lock before choosing the live port.
- Reinstallation compares the entire existing template using its own listener
  and probe marker. Removing Mainsail from port 80 leaves an unchanged Fluidd
  site on 81, with or without overwrite consent. If another site takes 81,
  moving Fluidd requires consent.

### Local verification after the third review

The native format check, Clippy on all targets with warnings denied, all 53
Rust tests and the release build passed offline. ShellCheck at error severity
passed on the three shell files changed by `eb6aa3c`. This round changed Rust,
Python fixtures and documentation.

| Suite | Release binary selected | Binary unset |
|---|---:|---:|
| Five selected pytest files (installer, bridge, config, environment and flash registry) | 165 passed | 134 passed, 31 skipped |
| Bash web UI | 25 passed | 25 passed |
| Module integrity | 8 passed | 8 passed |
| Interaction sweep | 151 passed | 147 passed |

Each module run also passed 173 NEXUS cases in normal Bash and 173 under
`bash -u`, and reported the existing guarded `run_can_setup` warning. Python
connectivity probes were blocked locally. The module harness skipped its
optional full pytest invocation. The interaction sweep skipped answered PTY
cases because the local `script` lacks the util-linux interface.

The mount and package regressions use fixtures. Independent re-review of
these corrections, hosted CI, ARM verification for this revision and live
Debian/nginx/systemd and Raspberry Pi acceptance remain pending.

### Fourth review round on `db53cdf`

- Listener inspection handles escaped characters and braced variables in
  ordinary nginx arguments. A fixture combines a CSS location regex, a braced
  variable and a quoted response containing a literal `listen 82;`. Plan
  succeeds and apply selects port 82 after accounting for the real listener on
  81 and a second server's implicit listener on 80.
- The main config determines which supported includes contribute listeners.
  Regression cases toggle each Debian include pattern. An unresolved nested
  include blocks planning when its file is active. Leaving a stale
  `conf.d/legacy.conf` outside the active include patterns allows installation.
- When a Debian nginx package install is pending, preflight accepts a preseeded
  main config that includes the missing package `mime.types`. Apply reads the
  file again under the transaction lock. Package fixtures cover both successful
  installation and a missing MIME file that stops apply before the bundle swap.
- Bundle-reuse fixtures set directories to `0755` and files to `0644`. Each
  writable-entry case first verifies that the complete tree qualifies for
  reuse, then changes one entry and checks that replacement requires consent.

### Local verification after the fourth review

The native format check, Clippy on all targets with warnings denied and the
offline release build passed. All 57 Rust tests passed under both `umask 0022`
and `umask 0002`.

| Suite | Release binary selected | Binary unset |
|---|---:|---:|
| Five selected pytest files (installer, bridge, config, environment and flash registry) | 165 passed | 134 passed, 31 skipped |
| Bash web UI | 25 passed | 25 passed |
| Module integrity | 8 passed | 8 passed |
| Interaction sweep | 151 passed | 147 passed |

Both module runs passed 173 NEXUS cases in normal Bash and 173 under
`bash -u`. Both reported the existing guarded `run_can_setup` warning and
skipped their optional full pytest invocation. The Python connectivity probe
was blocked locally. The interaction sweeps skipped answered PTY cases because
the local `script` lacks the util-linux interface.

## Step 4 milestone — Klipper and Moonraker installer (2026-12-05)

`katana install-klipper` and `katana install-moonraker` port
`do_install_klipper`, `do_install_moonraker`, the unit rendering of
`install_service_from_template` and the Moonraker polkit rules. They are two
subcommands because the callers (menu, Auto-Pilot, instance manager, headless
steps) run and fail them separately and their success criteria differ:
Klipper may not start before an MCU exists, Moonraker must pass a health
check. Arguments, steps, deadlines, consent and rollback are documented in
[the command contract](RUST_BINARIES.md#klipper-and-moonraker-installation).

Bridge: with an absolute `KATANA_RUST_BIN`, both Bash functions call
`katana_rust_core_install`, which validates the JSON verdict and exit status
through `bridge_report.py`; any failure, including a malformed report, is final
for that call. The functions are the confirmed action of their callers, so the
apply call carries `--yes`. In the menu, a plan that only fails for want of
`overwrite` consent leads to a prompt; other refusals are reported without one.
The headless plan and the headless preflight run both read-only plans before
any step starts and report a refusal as `BLOCKED`. Leaving the variable unset
keeps the Bash installer; the Bash module stays in place. The Kalico/RatOS
engine variants and `do_update_klipper`/`do_update_moonraker` are not ported.

### Behaviour differences to the Bash module (intentional)

- A unit or polkit file with different content is replaced only with the
  `overwrite` consent class and keeps a `.katana-bak` copy; a symlinked
  (masked/linked) unit or rule is refused. Bash overwrote both silently.
- Root is refused and `--user` must resolve to the invoking account. Bash
  used `$USER`/`id -un` implicitly.
- As in Bash, Klipper requirements go only into a new virtualenv, so adding
  an instance works offline. Unlike Bash, a virtualenv created by the run is
  removed when its creation or the requirements fail, so no half-provisioned
  virtualenv is left for a later run to reuse.
- Clones are staged and moved into place only when complete; Bash reused any
  existing `~/klipper` directory, including a partial clone. An existing
  checkout must contain the unit's entry point and the requirements file.
- A failed Klipper toolchain install always stops the run; Bash let an
  interactive operator continue. Failures of `daemon-reload`, unit and polkit
  writes are fatal and rolled back; Bash ignored them outside headless runs.
- apt waits for the dpkg lock with `DPkg::Lock::Timeout=60` instead of polling
  `fuser`; a concurrent `apt-get update` holding the lists lock makes the
  update fail, which is reported as a warning.
- `printer.cfg` is written before the unit is activated and never through a
  symlink; the Bash `cat >` followed a dangling symlink.
- Moonraker ports below 1024 are refused (the service runs unprivileged).
- Moonraker must stay active for three consecutive one-second polls; Bash
  accepted the first `active`, which `Type=simple` reports before a crash.
  The success message names `--port` only when the run wrote the config.
- A failed activation puts a regenerated `moonraker.conf` back; Bash kept the
  generated file and left the original at `.broken.<time>`.

### Tests

- Rust: recording fakes for every external program (`id`, apt-get, git,
  virtualenv, pip, sudo tee/chmod/cp/rm/mkdir, systemctl, journalctl). They
  cover the installer command sequence for fresh Klipper and Moonraker
  instances, plan without side effects, idempotent reruns, dependency, clone,
  timeout, incomplete-clone, virtualenv and pip failures, foreign directories,
  account checks, overwrite consent with backup, enable and health-check
  rollback for new and replaced units (including restart of a previously
  running service), incomplete rollback, the lock, unsafe log files, symlinked
  data directories, option parsing and the `moonraker.conf` keep/regenerate/
  unreadable cases. The embedded templates are compared with
  `configs/templates/services/*.template` and the heredocs of the Bash module.
  The real process adapter is tested with `sleep`, `sh` and `cat` only:
  deadline kill, exit status, stdin, captured stdout and log output.
- Release CLI (`tests/test_rust_install_klipper.py`): JSON/exit-code contract,
  usage errors, `--yes` refusal, consent, and complete applies through real
  processes against recording stubs for sudo, apt-get, git, virtualenv, pip,
  systemctl and journalctl in temporary directories, including a failed clone,
  failed pip bootstrap and a failed Moonraker health check with rollback.
- Bridge: exact arguments for both functions and instance parameters, no Bash
  fallback after a selected backend failed or returned an invalid report,
  variant refusal, unset binary keeps Bash, the menu consent flow with the
  real plan, and headless plan/preflight refusal before any step. The
  interaction sweep checks a changed unit is refused unattended before any
  host command. The existing Moonraker protocol-error test now covers both the
  Rust route and the Bash route with the Python validator.

### Review findings and corrections

The first review led to the changes below. The second round identified
additional consent, activation and rollback failures in that revision.

- The health check now requires three consecutive active polls (fixture: a
  service that crashes after two polls).
- Debian's polkitd keeps `/etc/polkit-1/rules.d` readable only by its own
  account. The first revision fell back to `sudo test`/`sudo cat` on permission
  errors (fixture: a mode-000 rules directory with a changed and an identical
  rule). This behaviour of the real package is from review knowledge and is
  not verified on a Pi here.
- The first revision armed rollback before calling `enable` so it could undo
  links left by a failed call. It treated disabled, bad and unknown states
  alike. It also removed polkit directories created by the run and counted
  activating or reloading services as previously running.
- Deadlines of privileged commands are enforced by `timeout(1)` under sudo, so
  the root process is killed rather than only sudo; a timed-out Moonraker
  package install is fatal. The `timeout` wrapper is checked through the
  release-CLI stubs; its kill behaviour as root is not exercised locally.
- Klipper requirements are installed only into a new virtualenv again (Bash
  parity, see above); a regenerated `moonraker.conf` is restored on rollback;
  a cleanup inspection error no longer hides the pip error.

### Local verification after the first step-4 review

The native format check, Clippy on all targets with warnings denied, all 100
Rust tests (under `umask 0022` and `0002`) and the offline release build
passed. ShellCheck at error severity passed on `modules/engine/install_klipper.sh`,
`core/headless.sh` and `tests/test_interaction_sweep.sh`.

| Suite | Release binary selected | Binary unset |
|---|---:|---:|
| Eight selected pytest files (`test_rust_*`, bridge, config, environment, flash registry) | 308 passed | 171 passed, 137 skipped |
| Bash web UI | 25 passed | 25 passed |
| Module integrity | 8 passed | 8 passed |
| Interaction sweep | 155 passed | 147 passed |

Both module runs passed 173 NEXUS cases in normal Bash and under `bash -u`.

Linux: the static `aarch64-unknown-linux-musl` test executable passed all 100
Rust tests in a `debian:bookworm-slim` container as root and as an ordinary
account. The static release binary passed the ELF gate and the 97 release-CLI
and bridge contracts (`test_rust_install_klipper.py`, `test_check_bridge.py`)
in a Debian 12 container as uid 1000 with GNU coreutils.

Not verified: a real `git clone`, PyPI, apt, sudo, systemd or polkit; the
`timeout(1)` kill of a root process; the actual permissions of
`/etc/polkit-1/rules.d` on Raspberry Pi OS; Moonraker actually serving on the
port; hosted CI and QEMU for this revision; and any Raspberry Pi run. The
Bash installer remains the default and the fallback.

### Second step-4 review round

- Apply rechecks every unit and rule against its inspected contents, including
  files it plans to keep. New files are staged in the destination directory
  and published with an exclusive hard link. Rollback takes ownership only
  after publication succeeds. Release fixtures edit a rule during provisioning
  in each of the create, keep and replace cases, and create a competing unit
  at the publication call.
- Private polkit ancestors and files use the same privileged classification
  on permission denial. The installer requires an explicit successful result
  and compares complete file digests. Fixtures cover denied sudo at a private
  leaf and an existing rule below a private intermediate `localauthority`.
- Plan and apply check the resolved log destination against both instance
  configs and protected directories before opening the log. A separate data
  directory log remains usable. Data overlap checks also resolve the checkout,
  virtualenv and each managed data subdirectory. Fixtures exercise symlinked
  checkout and virtualenv targets, config directories and log parents.
- Both commands inspect the effective systemd service. A missing local unit
  that would shadow a loaded service is refused even with overwrite consent.
  Unknown load, enablement or activity blocks installation. Apply snapshots
  service state again after provisioning and before changing instance data.
  Fixtures cover a vendor unit, a failed bus lookup and unrecognised states.
- Rollback restores replacements from the `cp -p` backup. A release fixture
  compares every byte and the mode of a 75 KiB private binary unit after a
  forced enable failure, with ordinary and privileged inspection. A failed activation also undoes persistent enablement
  and restores the previous runtime-only enablement.
- Moonraker stages its complete replacement config before renaming the original
  and records the recovery path immediately after the rename. Regressions
  exercise a service-query timeout and a file-size limit that interrupts
  writing the replacement. A rejected restart now fails activation even when
  the old service still reports active.
- Unprivileged commands have separate process groups. The timeout fixture
  spawns a descendant that ignores SIGTERM and checks that it cannot write
  after the parent exits and the installer reports the timeout.

### Local verification after the second step-4 review

On the original revision (`cac3d62`), all 21 release-CLI regression cases
and all four new Rust regression tests failed. The revised installer passes
those cases and a positive control that writes a separate instance log.

Native formatting, Clippy on all targets with warnings denied, all 104 Rust
tests and the release build passed offline. One intermediate Rust run reported
a transient home-lock refusal in the install-ui port-reuse test. That test and
the full Rust suite passed on rerun. ShellCheck at error severity passed on
the branch's three changed shell files.

| Suite | Release binary selected | Binary unset |
|---|---:|---:|
| Eight selected pytest files | 330 passed | 171 passed, 159 skipped |
| Module integrity | 8 passed | 8 passed |
| Interaction sweep with stdin from `/dev/null` | 155 passed | 147 passed |

Each module run also passed 173 NEXUS cases in normal Bash and 173 under
`bash -u`. Both runs reported the existing guarded `run_can_setup` warning.
Python connectivity probes were blocked locally and the module harness skipped
its optional full pytest invocation. Both sweeps skipped answered PTY cases
because the local `script` lacks the util-linux interface.

This round used a native macOS build, temporary files, local subprocesses and
recording host tools. Independent re-review, Linux/ARM verification of these
changes, live Debian systemd and polkit behavior, and Raspberry Pi acceptance
remain pending.

### Second step-4 review, follow-up on `3af490c`

- SIGINT, SIGTERM and SIGHUP request cancellation. The installer terminates
  the active unprivileged process group and waits for its direct child before
  unwinding and releasing the home lock. Release tests interrupt virtualenv
  with SIGINT and SIGTERM while a descendant ignores TERM and attempts a
  delayed write.
- Apply reserves a missing virtualenv with exclusive directory creation
  immediately before running virtualenv. Failure cleanup checks the reserved
  directory's identity. A fixture creates a directory containing operator
  data during apt and verifies virtualenv never runs there.
- Both package commands distinguish ordinary exit failures from timeouts,
  Unix signals and execution errors. A signal-killed apt update or install
  aborts before cloning, including on Moonraker.
- A loaded systemd unit must resolve to the requested fragment. Apply checks
  on daemon reload and again after enable, which can reload the manager.
  Fixtures switch to a foreign fragment at preflight, after reload and
  during enable. Each case checks that the foreign service never restarts.
- Apply snapshots persistent links to the unit before and after enable, even
  when enable exits with an error. Rollback removes added links that still
  point to the unit. Tests cover a previously static unit and one already
  enabled under another target.
- Both instance configs are staged in their destination directory and
  published exclusively. Regeneration compares the live Moonraker config to
  the inspected bytes immediately before moving it aside. Rollback checks a
  published config's inode and contents before removing it or restoring its
  predecessor. Fixtures cover short writes, a repair during apt, a fresh
  config followed by failed activation and an operator edit during enable.
- Plan and apply reject a log path that resolves to the data directory or a
  required subdirectory. A separate log inside the data directory is valid.
- Moonraker uses one monotonic 15-second deadline. Each sleep and activity
  query uses the remaining budget. A slow systemctl fixture returns active
  on every completed poll and still triggers rollback when time expires.

#### Local verification of the follow-up

All 22 new release-CLI regression cases failed against the original
`3af490c` binary. Native formatting, Clippy on all targets with warnings
denied, and the offline release build passed. Ten consecutive offline Rust
test runs each passed all 104 tests with the test-only spawn guard in place.
With the absolute release binary selected, the eight requested pytest files
passed all 352 cases in 137.82 seconds, including all 22 new regressions.

| Shell suite | Release binary selected | Binary unset |
|---|---:|---:|
| Module integrity | 8 passed | 8 passed |
| Interaction sweep with stdin from `/dev/null` | 155 passed | 147 passed |

Both module runs passed 173 NEXUS cases in normal Bash and 173 under
`bash -u`. They reported the existing guarded `run_can_setup` warning and
skipped their optional full pytest invocation. Both sweeps skipped answered
PTY cases because the local `script` lacks the util-linux interface.
ShellCheck at error severity passed for `core/headless.sh`,
`modules/engine/install_klipper.sh` and `tests/test_interaction_sweep.sh`.

Verification used native macOS processes, temporary files and recording host
tools. Python connectivity probes were blocked locally. Live Debian
provisioning, systemd and polkit behavior, ARM execution for these changes,
independent re-review and Raspberry Pi acceptance remain pending.

### Third step-4 review round on `0426a37`

- A pending signal is delivered after a successful unit or rule publication
  or polkit directory creation has been recorded for rollback. The command
  deadline still applies. Three release fixtures send SIGTERM immediately
  after the filesystem operation and keep the child alive across a poll.
- Config rollback moves the live entry into a private directory on the same
  filesystem before checking its inode and bytes. Both returning an operator
  edit and restoring a backup use exclusive renames. If a second save occupies
  the live path, rollback reports where the displaced entry can be recovered.
  Rust tests insert an editor save at the verification boundary for fresh and
  regenerated configs and check that two successive operator edits survive.
- Enablement tracking compares persistent link paths and targets before and
  after `systemctl enable`, including a partial failure. For helper units it
  matches new links against systemctl's C-locale creation records. Rollback
  preserves pre-existing links and reports incomplete recovery for a
  retargeted link or a new link whose ownership it cannot establish. Release
  fixtures cover an `Also=helper.service` link, failed enable, failed restart
  and a helper link retargeted before rollback.
- Moonraker inspection validates the bytes read from one nonblocking regular
  file descriptor. Regeneration compares at most the inspected length plus
  one byte and checks the entry moved to the backup before publication. A
  release fixture exchanges the invalid config for a FIFO during apt and
  verifies that the installer exits with the FIFO still in place.
- Privileged wrapper statuses 125, 126 and 127 abort package installation
  before clone or pip. The fixture injects timeout's internal failure and
  uses the host timeout executable for a non-executable and an absent command.

#### Local verification of the third step-4 review

All ten new release-CLI cases failed against the `0426a37` release binary.
Both new Rust rollback tests also failed with that revision's rollback logic
and a test callback to place the editor save precisely after verification.

Native formatting, Clippy on all targets with warnings denied and the
offline release build passed. Ten consecutive `cargo test --offline` runs
each passed all 106 tests with the test-only spawn guard in place. ShellCheck
at error severity passed for `core/headless.sh`,
`modules/engine/install_klipper.sh` and `tests/test_interaction_sweep.sh`.

With the absolute release binary selected, the eight requested pytest files
passed all 362 cases in 167.43 seconds, including the ten release regressions.

| Shell suite | Release binary selected | Binary unset |
|---|---:|---:|
| Module integrity | 8 passed | 8 passed |
| Interaction sweep with stdin from `/dev/null` | 155 passed | 147 passed |

Both module runs passed 173 NEXUS cases in normal Bash and 173 under
`bash -u`, reported the existing guarded `run_can_setup` warning and skipped
their optional full pytest invocation. Both sweeps skipped answered PTY
cases because the local `script` lacks the util-linux interface. Python
DNS and outbound connection probes were blocked during verification.

This round used macOS processes, temporary files and recording host tools.
Live Debian systemd and polkit behavior, ARM execution for these changes,
independent re-review and Raspberry Pi acceptance remain pending.

## Step 5 milestone — unattended installation (2026-12-07)

`katana install` uses the Bash entry point's command name and four exit
statuses. The native caller supplies the profile, UI, account, port and paths.
The Bash bridge supplies its established defaults. Both routes use the same
Rust sequence when `KATANA_RUST_BIN` selects an executable. With the variable
unset, `core/headless.sh` continues to run the Bash flow. See the [arguments,
JSON contract and exit codes](RUST_BINARIES.md#unattended-installation).

The read-only plan visits every requested step. Apply holds one home lock
across the UI and core plans, environment checks, dependency provisioning
and all selected component installs. The existing installers reuse that open
file description. The orchestrator checks resolved cross-component paths
before each component call. UI preflight runs first on apply, so a known
UI refusal leaves the core services untouched. A later component failure
preserves the work of earlier successful steps.

Headless apt failures stop provisioning. All apt installs in this flow refuse
package removals. Regenerating an invalid Moonraker config requires the
`overwrite` class. Core and UI subprocesses share deadline and cancellation
handling. Privileged commands use sudo and the target's timeout utility.
Input writes, output readers and unprivileged descendant groups are covered by
the command deadline. The Bash bridge forwards cancellation while waiting for
the native process and renders only validated results for the requested flow.

### Verification before review round 1

A standard-profile Rust fixture runs both core installers and the UI installer
in one temporary prefix with recording host adapters. It checks the resulting
checkouts, configurations, services, web bundle, vhost and Moonraker
registration. Fault injection stops the sequence at each plan, preflight,
package and install boundary. Release contracts compare native and sourced
Bash plan text and exit status, validate JSON, exercise the consent gate,
interrupt descendant processes and reject malformed or incomplete reports.

Independent review identified lost cancellation during optional probing,
unsupervised stdin writes, blocking FIFO reads, cross-component path aliases
and a short-write risk during UI registration. That revision staged the complete config, moved the original into a
recovery directory and published the replacement exclusively. The bridge constructs its messages from the validated findings.
The affected paths received a targeted second inspection.

The native format check, Clippy on all targets with warnings denied, offline
release build and 114 Rust tests passed. Both ARM musl release builds passed
the static ELF gate locally (64-bit AArch64 and 32-bit ARM hard float).
The new release contracts are included in the native and ARM workflow jobs.
No crate was added. The lockfile records the native CLI version 0.2.0.

With the absolute release binary selected, the nine specified pytest files
passed all 393 tests, including 31 unattended CLI and bridge cases. ShellCheck
at error severity passed for both changed shell scripts.

| Shell suite | Rust selected | Bash fallback |
|---|---:|---:|
| Web UI | 25 passed | 25 passed |
| Module integrity | 8 passed | 8 passed |
| Interaction sweep | 159 passed | 147 passed |

Each module run included 173 NEXUS cases in normal Bash and 173 under
`bash -u`. The module harness skipped its optional full pytest invocation
and reported the existing guarded `run_can_setup` warning. Answered PTY
cases require util-linux and were skipped on macOS. The original CLI and
installation-entrypoint suites were not executed locally.

Real apt repositories, git remotes, PyPI, sudo, systemd, nginx service
activation and printer hardware remain outside this verification. Hosted
CI, ARM execution and a disposable Raspberry Pi run remain pending for step 5.

### Step 5 review round 1

| Finding | Correction and regression coverage |
|---|---|
| Web UI reached the wrong Moonraker instance | The UI plan and renderer use the port of the retained server config or the port selected for a new instance. The standard-profile fixture verifies all five HTTP routes and the WebSocket route on a fresh install at 7126 and with a retained config at 7131. |
| A commented update-manager header was registered twice | Registration uses the config parser's section lookup and validates the staged file before publication. The fixture preserves a locally commented section byte for byte and rejects a staged config with an invalid server port. |
| Publication briefly removed the live config | A single atomic exchange puts the staged config at the live path and the original inode at the private recovery path. Tests inspect the live path before and after the operation, verify the backup inode and bytes, and preserve two editor saves racing with publication and recovery. |
| Cancellation could leave an empty nginx transaction directory | Bounded cleanup defers signal delivery. Before activation, cleanup removes the reserved directory only if it is empty. The recording command sends TERM during directory creation and a second install must succeed in the same prefix. |
| Interrupted Bash installs lost rollback diagnostics | The bridge waits for the child's exit status and validates its failure report. A signalling backend supplies a failed step with a recovery path. The test checks the path on stderr, exit 1 and suppression of the completion message, including when a late success arrives. |
| Privileged UI commands discarded stderr | The UI adapter inherits stderr for privileged commands. A rejected nginx configuration emits a fixture filename, line and reason on stderr while stdout remains a valid installer report. |
| The first address could exhaust the connectivity deadline | Each connection attempt gets a share of the remaining host deadline after DNS. A recording connector and simulated clock charge for DNS and a first-address timeout before the second address succeeds. |
| The environment bridge rejected cancellation reports | The decoder accepts one additional fatal cancellation finding alongside all seven required checks. Bash renders the cancellation and skips dependency installation. Additional cases reject a nonfatal cancellation, duplicate finding and missing check. |

#### Local verification of review round 1

All eight findings reproduced with the previous behavior. Four Rust fixtures
failed, including the first-address timeout and the check at the first config
rename. Four release or bridge cases failed, including the cancelled install
that lost its recovery path.

The native format check, strict Clippy check on all targets, 118 Rust tests and
the release build passed offline. ShellCheck at error severity passed on both
shell files changed since the step-5 base.

| Shell suite | Release binary selected | Binary unset |
|---|---:|---:|
| Web UI | 25 passed | 25 passed |
| Module integrity | 8 passed | 8 passed |
| Interaction sweep with closed stdin | 159 passed | 147 passed |

Both module runs included 173 NEXUS cases in each Bash mode and reported the
existing guarded `run_can_setup` warning. The optional full Python suite was
skipped. Both interaction sweeps skipped answered PTY cases on macOS.

The nine selected Python files passed all 400 tests against the final release
binary in 192.01 seconds. An intermediate run used a recording fixture loaded
before it supported the new empty-directory cleanup command. The final run
used the matching fixture and binary throughout. Python host probes used
local fixtures with DNS and outbound connections disabled. Independent
re-review, hosted CI, ARM execution and live service and hardware acceptance
remain pending for this revision.

### Step 5 review round 2

| Finding | Correction and regression coverage |
|---|---|
| A retained Moonraker config could set the UI upstream port in an include | UI planning and apply reject a parsed include section and identify the config and section in the error. A release fixture puts port 7131 in a wildcard include and checks that preview and apply both block the UI. |
| nginx could already own the Moonraker port | Headless preflight checks the configured listeners before reserving the upstream port. This includes the default site and the UI site scheduled for replacement, since both are still active when Moonraker starts. Release cases put port 8080 in each of those sites and in a third enabled site. Apply stops before the first core query. |
| Registering the UI could change access to the config | On Linux, extended attributes on the original or staged inode, including a named POSIX ACL, cause the optional registration to return a warning. On macOS, registration copies ACLs and extended attributes between the open descriptors before exchange. Tests check a user attribute and verify the original inode, config bytes and named ACL on Linux. |
| Repeated cancellation could interrupt nginx rollback | Signal delivery is deferred from the first nginx restore through service restoration. Each command keeps its deadline. A release fixture sends TERM during reload, default-site restoration and service stop. It checks the original default link, removal of the new site and bundle, service disablement and transaction cleanup. |
| Dependency preflight discarded package diagnostics | Both package commands inherit stderr through the noninteractive privilege wrapper. A failing recording executable distinguishes the diagnostic stream from stdout for update and install. |
| Successful preflight hid environment warnings | Native text and the Bash bridge print nonfatal environment detail on stderr. A recorded unsynchronized clock is visible in both paths and installation can still complete with exit 0. |

#### Local verification of review round 2

All six regressions failed with the previous behavior. The native format
check, strict Clippy check on all targets, 121 Rust tests and the release
build passed offline. The test executables also built for both ARM musl
targets. In an isolated AArch64 Linux guest, the named ACL and user
attribute tests both failed against the original registration code and all
six registration tests passed with the correction.

| Shell suite | Release binary selected | Binary unset |
|---|---:|---:|
| Web UI | 25 passed | 25 passed |
| Module integrity | 8 passed | 8 passed |
| Interaction sweep with closed stdin | 159 passed | 147 passed |

Both module runs passed 173 NEXUS cases in each Bash mode and reported the
existing guarded `run_can_setup` warning. The optional full Python suite
was skipped. Both sweeps skipped answered PTY cases on macOS. ShellCheck at
error severity passed on the two shell files changed since the step-5 base.

The nine selected Python files passed all 409 cases against the final release
binary in 201.48 seconds. Tests used temporary install prefixes, recording
commands and local connectivity fixtures. Independent re-review, hosted CI
and acceptance with live services on a Raspberry Pi remain pending.

### Step 5 review round 3

| Finding | Correction and regression coverage |
|---|---|
| A retained bind address could leave every UI proxy route unreachable | UI preflight checks the effective `[server] host`, including inheritance from `[DEFAULT]`. It accepts the default bind, IPv4 and IPv6 wildcard addresses, the standard loopback addresses and `localhost`. Other values block the UI with the config path and address. Release tests cover preview and apply, including an alternate loopback address, a hostname and an empty value. Apply stops before the first core service query. |
| A standalone UI reinstall lost a custom Moonraker port | The installer recovers the upstream and listener ports only when the complete available site matches the generated template. The reinstall fixture retains port 7131 on all six routes with and without overwrite consent. Changing only the WebSocket upstream makes the site require consent and prevents port recovery. |
| Bind mounts could make two distinct checkout or virtualenv paths refer to the same directory | The layout check compares device and inode for existing ancestors of both destinations. At a shared inode it compares the remaining path components, including names that have yet to be created. The identity regression checks overlap in both directions and accepts distinct siblings. |
| A UDP listener on the Moonraker port could block installation | The nginx parser records the transport of each listener. The Moonraker preflight checks TCP listeners in active and retiring sites. A dry-run fixture accepts stream UDP and HTTP/3 QUIC on port 7125 and rejects a configuration that also listens on TCP 7125. |
| The available-site comparison could read an oversized disabled site | The same bounded reader now checks the available site before template comparison. A sparse file one byte over 8 MiB blocks preview with or without overwrite consent. The fixture checks its size and confirms that it stays disabled. |

#### Local verification of review round 3

The original behavior failed all ten negative bind-address cases and the four
Rust regressions. An offline AArch64 Linux guest also ran the original and
corrected release binaries as an unprivileged user with a real bind mount of
`klippy-env` at `moonraker-env`. The original plan accepted all three steps.
The corrected plan rejected all three before querying the recording service
command.

The native format check, strict Clippy check on all targets, 125 Rust tests
and release build passed offline. ShellCheck at error severity passed on the
two shell files changed since the step-5 base.

| Shell suite | Release binary selected | Binary unset |
|---|---:|---:|
| Web UI | 25 passed | 25 passed |
| Module integrity | 8 passed | 8 passed |
| Interaction sweep with closed stdin | 159 passed | 147 passed |

Each module run passed 173 NEXUS cases in both Bash modes and reported the
existing guarded `run_can_setup` warning. The optional full Python suite
was skipped. Both interaction sweeps skipped answered PTY cases on macOS.

With the final release binary selected, all 424 cases in the nine requested
Python files passed in 194.85 seconds. Independent re-review, hosted CI and
acceptance with live services on a Raspberry Pi remain pending.

### Step 5 review round 4

| Finding | Correction and regression coverage |
|---|---|
| A bind mount could put a core log under the web root | UI and core destinations now use the same device, inode and relative-path comparison as checkout pairs. For missing destinations the comparison starts at the nearest existing ancestor. The release fixture gives the UI pins and core log different names for one inode and checks that preview and apply stop before a service query. |
| An IPv6-only Moonraker could receive no proxied requests | The headless renderer uses the verified bind family for all five HTTP routes and the WebSocket route. Numeric IPv4 binds, including the default wildcard, produce `127.0.0.1`. Numeric IPv6 binds produce `[::1]`. A configured `localhost` retains that name. The standard-profile install fixture checks the six emitted URLs. Standalone reinstall also recognizes the previous `localhost` template and both literal forms by comparing the complete site. |
| An nginx listener on a separate address could block Moonraker | Preflight compares TCP addresses at the Moonraker port in active and retiring sites. Wildcards and unresolved addresses still block a same-port TCP bind. Release tests cover disjoint addresses, matching addresses, mapped IPv4 and wildcard conflicts. A recorded install also completes with a LAN listener on the IPv4 loopback backend's port. |
| Changing the upstream port could move the UI from port 81 to 80 | The existing managed listener is the first allocation candidate. Replacing the upstream still requires overwrite consent. The reinstall fixture frees port 80, checks that refusal preserves the old site, then authorizes the move from backend port 7125 to 7131 and verifies both UI listeners stay on 81. |

#### Local verification of review round 4

Each finding reproduced on `834d0c8`. Both file-alias cases and both
disjoint-bind cases failed against the original native release. In the
recorded installs, the old site used `localhost` for the IPv6-only backend
and the authorized port change moved the UI to 80.

An offline AArch64 Linux guest bind-mounted the web root at a second
directory and selected a missing `install.log` below that alias. The
original release accepted the plan and queried both core services. The
corrected release blocked all three preview steps and stopped apply at UI
preflight. The service recorder stayed empty and the log stayed absent.

Native formatting, strict Clippy on all targets, all 126 Rust tests and the
release build passed offline. The nine selected Python files passed all 435
cases against the absolute release binary. ShellCheck at error severity
passed for both shell files changed since the step-5 base.

| Shell suite | Release binary selected | Binary unset |
|---|---:|---:|
| Web UI | 25 passed | 25 passed |
| Module integrity | 8 passed | 8 passed |
| Interaction sweep with closed stdin | 159 passed | 147 passed |

Both module runs passed 173 NEXUS cases in each Bash mode, reported the
existing guarded `run_can_setup` warning and skipped the optional full
Python suite. Both interaction sweeps skipped answered PTY cases on macOS.
Hosted CI and acceptance with live services on a Raspberry Pi remain pending.

### Step 5 review round 5

| Finding | Correction and regression coverage |
|---|---|
| A bind mount could expose an instance below the web root as a separate core destination | Before replacing the bundle, the installer compares each web tree entry's device and inode with the nearest existing ancestor of each protected destination, including the destination itself. It repeats the check before exchange and before recursive cleanup. The release test covers a second name for a nested core log. A directory fixture covers a missing destination below an alias and permits reuse of the existing bundle. |
| A signal to the foreground process group could interrupt a privileged change before rollback recorded it | Unattended privileged children now run in separate process groups. The installer forwards cancellation through its existing wait loop and defers delivery while recording a mutation or rolling it back. Two release cases send TERM to the entire installer group after transaction directory creation and after site publication. They check cleanup, a successful retry after directory creation, and byte-for-byte restoration of the previous disabled site after publication. |
| Unattended package configuration could prompt | The Bash and Rust install paths set `DEBIAN_FRONTEND=noninteractive` inside the privileged command on every apt update and install. They pass `-o Dpkg::Options::=--force-confdef -o Dpkg::Options::=--force-confold` so dpkg takes the default conffile action and keeps the local file when it needs an explicit choice. Recording commands verify both operations and the privilege boundary. |
| A disabled site with a non-UTF-8 comment could block an authorized replacement | The template comparison reads at most 8 MiB plus one overflow byte from a regular file. Invalid UTF-8 makes the site unmanaged and requires overwrite consent. Active listener inspection still requires decodable text. The regression checks refusal, authorized preview, byte-for-byte restoration after failed validation and successful replacement. |

#### Local verification of review round 5

All four findings reproduced on `7b4dded`. An isolated AArch64 Linux guest
with networking disabled bind-mounted `home/mainsail/instance` at the selected
data directory on the same filesystem. The original binary approved preview.
The corrected binary blocked preview and apply, named both paths, and
preserved the instance file. Apply stopped before the first service query.

The native format check, strict lint check on all targets, 128 Rust tests and
offline release build passed. All 439 selected Python cases passed against
the absolute release binary. The four changed shell files passed static
analysis at error severity.

| Shell suite | Release binary selected | Binary unset |
|---|---:|---:|
| Web UI | 25 passed | 25 passed |
| Module integrity | 8 passed | 8 passed |
| Interaction sweep with closed stdin | 159 passed | 147 passed |

Both module runs passed 173 NEXUS cases in each Bash mode and reported the
existing guarded `run_can_setup` warning. The optional full Python suite was
skipped. Both interaction sweeps skipped answered PTY cases on macOS.
Hosted CI and acceptance with live services on a Raspberry Pi remain pending.

### Real Raspberry Pi run (2026-12-07)

On a Raspberry Pi 4 running Debian 13 (trixie), arm64, the standard profile
with Mainsail and the Rust binary selected completed both a fresh install and
an idempotent rerun. Mainsail v2.19.0 and Moonraker v0.11.0 were installed.
Klipper, Moonraker and nginx were active.

Local regression tests cover four follow-up fixes.

- Both unattended plans check noninteractive sudo before inspecting components.
  The probe ignores cached credentials. Rust runs `true` through the same
  privileged `timeout` wrapper as the install. A refusal names the privilege
  requirement and exits 1.
- The Bash summary clears the screen only on a terminal. Redirected output is
  plain text, and `NO_COLOR` suppresses summary colours on a terminal.
- After web UI registration, the original Moonraker config moves to
  `<data-dir>/backup/katana/web-registration-<id>/moonraker.conf`.
  An unsafe destination or failed move leaves the original at its reported path.
  The data and config directories may be group-writable only for the user's
  own primary group (Debian's default umask 0002); any other group, world write
  access or a foreign owner is unsafe. The second Raspberry Pi run found that
  the first version refused every default Debian layout.
- After the nginx activation probe, the installer checks that the available
  site still matches the published probe before replacing it. After the final
  reload, both `/index.html` and the former nonce URL must serve the expected
  index over loopback within five attempts. Failure triggers rollback. If the
  site changed, rollback preserves the edit and reports the recovery directory.
  An unchanged rerun produces a byte-identical site.

### Steps 4 and 5 — Moonraker trusted clients

Both install paths trust loopback and confirmed private on-link prefixes on
the IPv4 default interface. The route supplies the prefix length. Static IPv6
device routes qualify even when the scope field is absent. An off-link,
source-specific or policy route for the same prefix or any subnet excludes
the whole candidate. Local-table host entries for local delivery are exempt.
Public prefixes appear in the preview and require an override. The Bash bridges
require this policy before a native install can start. The fallback preview
blocks unusable config destinations and checks existing configs read-only.
See [Moonraker trusted clients](RUST_BINARIES.md#moonraker-trusted-clients)
for the native option, Bash override and JSON fields.

## Step 6a — Update API

The opt-in `katana update-api` implements `fluxraker-update/1`. Its five
verbs share the Bash configuration, status records, PID lock and rollback
points. The bridge provides the checkout root and replaces itself with the
selected executable so service cancellation reaches the updater. The service
runner, unit installation and polkit setup remain Bash for step 6b.

- `status` reads local Git and release state. `refresh` returns the status
  object and exits 1 if a fetch fails. The configured upgrade and rollback
  actions collect restarts and submit them together after component work.
- Git checks the working tree, its upstream and the stored rollback point.
  An unfinished upgrade keeps its original recovery point. A failed build
  triggers restoration and still returns failure. Rollback preserves local
  patches and refuses to discard obstructing files.
- Web upgrades verify the checksum and extract into a private directory
  through open descriptors. A journal records the identity of each bundle
  before rotation. Both backends can recover a Rust rotation. An ambiguous
  identity leaves the journal and bundles available for inspection. When
  an older rollback generation already exists, Rust reports its retained path.
- With Debian-style group write permissions, the Linux updater checks the
  user-private group and access ACL before trusting a path. Host commands have
  deadlines. Update children run in separate process groups. A monitor can
  terminate the active group after the caller receives SIGKILL. A service
  restart through sudo requests fresh noninteractive authorization for the
  exact systemctl command.

### Local verification

The offline native unit suite passed all 137 tests with the normal mask and
all 137 with `umask 0002`. The targeted Python suites passed 486 cases,
including 38 in the new update API contract suite. Bash suites exercised
the API, service, web UI, module loading and interaction sweep both with the
release binary and with the selector unset. The headless shell suite ran with
stdin closed. Native and aarch64-musl Clippy, formatting and shell checks passed.
Both locked ARM release builds passed offline. ELF inspection confirmed a
statically linked 64-bit AArch64 binary and a statically linked 32-bit ARM binary.

| Shell suite | Rust selected | Bash default |
|---|---:|---:|
| Update API | 144 | 143 |
| Update service | 114 | 113 |
| Web UI | 25 | 25 |
| Module integrity | 8 | 8 |
| Interaction sweep | 159 | 147 |

The additional Rust assertions check the exact passwordless restart command
and the binary selection recorded in the service unit. The separate headless
suite passed 52 cases. The interaction harness skips answered PTY cases on macOS.

The wire tests compare parsed status objects, invocation diagnostics and exit
codes with Bash. Fixtures include real local Git repositories, recording host
commands, failed downloads, a replaced staging directory and an interruption
at each web rotation boundary. The release CLI tests also kill the caller's
process group and check that its child cannot continue writing.

Hosted CI passed 8/8 on the base revision `257677c`. The branch adds the new
contract tests to the native job and both ARM QEMU jobs. Hosted results for
these changes, real remote downloads, real systemd/polkit/sudo authorization
and a Raspberry Pi run are pending. The local permission-mask run took place
on macOS. Debian user-private group handling still needs host acceptance.

### Step 6a review round 1 on `feadaab`

| Finding | Change and regression coverage |
|---|---|
| Default HORIZON disappeared during rotation | Both backends discover HORIZON from its pending journal and attempt recovery during bulk upgrade. Tests omit the HORIZON config section and cover the interval when neither bundle is at its usual path. |
| A trailing slash put the rollback copy inside the web root | The last directory name determines the sibling `.old` path. The release fixture upgrades and rolls back a path with trailing slashes. |
| A later probe error bypassed queued restarts | Bulk upgrade reports the component error, continues with the remaining components and submits accumulated restarts. The fixtures break a checkout symlink or Git index between two successful upgrades and check the recorded restart arguments. |
| Rollback recovery accepted a substituted bundle | New Bash and Rust journals record both device/inode pairs before the first rename. Recovery checks live, old and held bundles against the recorded layout before moving a bundle or clearing the journal. Tests substitute managed-looking copies and compare all remaining identities. |
| Bash repeated a completed native rollback | Both readers recognize the final layout, including an older native journal that records only the target identity. The fixtures cover all three renames and interrupted journal cleanup. With a legacy path-only journal and no held bundle, both readers preserve the indistinguishable initial/final layout for inspection. |
| A refused fast-forward left an unfinished upgrade | A Git checkout dry run catches obstructions before replacing a prior rollback point. After a merge refusal, both backends check HEAD, branch, tracked files, Git locks and the checkout dry run before marking the point restored. Tests retry with the other backend and cover partially written tracked and newly created files. |
| Commit display text could prevent status output | Both backends replace invalid UTF-8 in display fields and omit the list when the raw log exceeds 1 MiB. Status and post-fetch refresh tests check the count, replacement characters and truncation after decoding. |
| The unit could select an executable hidden by `PrivateTmp` | Installation rejects selectors below `/tmp` and `/var/tmp` before writing the unit or polkit rule. Tests check the diagnostic and both destinations. |

The baseline checks used the release binary and Bash module from `feadaab`.
Of 57 focused Python cases, 38 failed on that revision. The other cases
cover interruption states it already recovered correctly. The shell fixtures
also reproduced the nested rollback directory and the missing `PrivateTmp`
diagnostic. These checks use local repositories, bundle directories and
recording service commands.

The native Rust suite passed all 138 tests with the normal mask and with
`umask 0002`. Formatting, offline native and aarch64-musl Clippy, the offline
release build and ShellCheck at error severity passed. Locked ARM release
builds also passed ELF verification for static AArch64 and ARMv7 linkage.
The headless shell suite passed 52 checks. Local interaction coverage on
macOS excludes answered Linux PTY cases. Hosted CI, QEMU execution and
Raspberry Pi acceptance are pending for this revision.

The requested Python selection passed all 533 cases, including all 85 update
API cases. With Bash / Rust selected, the shell suites passed 143 / 144
update API checks, 120 / 121 update service checks, 25 / 25 web UI checks,
8 / 8 module checks and 147 / 159 interaction checks.

One concurrent service-suite run missed the cancellation flag and log line.
The runner publishes its running status before installing its signal trap.
Both isolated service-suite reruns passed. Cancellation during that startup
interval remains a service-runner risk for step 6b.

### Step 6a review round 2 on `185520c`

| Finding | Change and regression coverage |
|---|---|
| A locked Git ref displaced the previous rollback point | Both updaters secure the ref before publishing the atomic `started` record. A failed record write restores the previous ref or removes a newly created one, conditional on its value. Tests lock the ref and interrupt state-file writes, check HEAD and both rollback targets, then retry with the other backend. |
| A damaged checkout hid healthy components | Status keeps readable Git fields and lists the failed probe in the component's warnings. A targeted refresh returns the full status object. Tests check its exit code for both the healthy and damaged targets. |
| Recovery could change a refused upgrade layout | Both journal readers check live, old, held and retained identities before the first rename. Tests replace either copy of the previous rollback bundle and compare every slot and the journal after refusal. |
| Recovery omitted the service restart after publication | Both readers distinguish a published upgrade from a rotation that was undone. An already-current release recovered after publication queues its configured restart. Tests exercise all five layouts and count restart requests across a second invocation. |
| Repeated separators after a tilde selected a root path | A configured `~///name` stays under HOME. Both backends upgrade the same private checkout. |
| A verified archive could publish an unmanaged bundle | Staging applies the managed-directory check before rotation. Rust checks the open payload directory. Tests supply valid checksums with either a top-level `.git` file or directory and verify both installed directory identities. |
| Local nested repositories blocked unrelated rollbacks | Hard-reset preservation checks path collisions against the target tree. A normal rollback uses Git's `--keep` protection and backs up colliding ignored files that Git can overwrite. Tests cover unrelated and obstructing nested repositories and check the contents of the ignored-file backup. |
| The installer checked binary access as the wrong user | A cross-user install checks executable access in the unit user's credentials before writing either destination. The recorded access probe exercises the root-install path and covers failure before unit and rule publication. |
| An escaped mirror URL selected different paths for the tag and assets | Both tag readers decode the local URL path once. The fixture puts a different tag at the literal encoded path and verifies that the release from the intended mirror becomes live. |

On `185520c`, 26 of the 38 added Python cases and all three new service
assertions failed. The complete targeted Python selection passed 571 tests
after the fixes, including 123 update API contract cases. The native Rust suite
passed all 138 tests with the normal mask and again with `umask 0002`.
Formatting, native and aarch64-musl Clippy, the offline release build and
ShellCheck at error severity passed. The locked offline AArch64 and ARMv7
release builds passed static ELF verification.

| Shell suite | Bash default | Rust selected |
|---|---:|---:|
| Update API | 143 | 144 |
| Update service | 123 | 124 |
| Web UI | 25 | 25 |
| Module integrity | 8 | 8 |
| Interaction sweep | 147 | 159 |

The separate headless suite passed 52 checks. Verification ran on macOS with
local repositories, file mirrors and recording service commands. The
interaction suite skipped answered Linux PTY cases. Hosted CI, QEMU execution
and Raspberry Pi acceptance with real unit-user credentials, systemd and
polkit are pending for this revision.

### Hosted CI on `7869efa`: state lock after a killed run

The first hosted Linux run failed 14 cases of the Rust update API fixture
suite with "another update run is active – busy". The group monitor inherits
the state-directory lock and holds it while it terminates a killed run's
child group (SIGTERM, up to 200 ms, then SIGKILL); a run started immediately
afterwards found the lock held. macOS did not show the window. The native
lock now retries for up to three seconds, honouring cancellation, before it
reports busy. Reproduced in a Debian bookworm container on arm64: 26 failures
with no grace period, 144/144 with it (repeated); the update-service suite
passed there with Bash and Rust backends. Unit tests cover release within
the grace period and a lock held past it.

### Hosted CI and Raspberry Pi run on `52d1ae7` (2026-12-08)

Hosted CI passed 8/8 on `52d1ae7` (native Linux and QEMU ARM). On a Raspberry
Pi 4 (Debian 13 trixie, arm64, no MCU) the CI aarch64 binary, selected through
`KATANA_RUST_BIN` and the Bash bridge, ran `contract`, `status`,
`refresh -- klipper` (three commits behind), `upgrade -- klipper` (fast-forward,
real `systemctl` restart via sudo), `rollback -- klipper` (exact previous HEAD,
restart) and a final `upgrade`; every call exited 0 and the checkout stayed
clean. The state directory was created 0700 with a 0600 rollback record.

Not covered by that run: web components (HORIZON), FLUXRAKER builds, the update
service unit, polkit and interrupted runs on hardware.

### Independent review on `52d1ae7` — open points

No P1. The Rust backend stays opt-in until these are resolved:

- P2: every path level is opened without following symlinks, so a symlinked
  parent such as `/home -> /mnt/ssd/home` makes the Rust backend fail where
  Bash works; the error does not name the path.
- P2: the Rust backend applies fixed time limits (build 1800 s, pip 600 s,
  git 60 s except fetch) that Bash does not; a long build can leave a
  component in `rolling_back`. Limits must become configurable and documented.
- P3: rollback refuses `ls-files` output above 8 MiB; superseded web bundles
  are kept indefinitely; group SIGKILL after reaping; Bash bundle-id fallback
  on GNU `stat -f`; silent `return 1` paths in Bash recovery; Bash lock ignores
  the native monitor's grace window; a config error aborts the whole native
  status; native rollback refuses a moved HEAD (safer, to be documented);
  `Environment=` appended at the end of the service unit.
