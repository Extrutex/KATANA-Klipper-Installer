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
