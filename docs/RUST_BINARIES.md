# KATANA Rust ARM binaries

The previously validated ARM artifacts contain `version`, `env-check` and
`config-check`. The current source also builds `install-ui`, `install-klipper`,
`install-moonraker`, the unattended `install` command and `update-api`. Both step-6a ARM
release binaries passed local static ELF verification. Hosted execution of
the update API contracts and step-6a Raspberry Pi acceptance are pending.

| Target | Linux userspace | Binary ABI |
|---|---|---|
| `aarch64-unknown-linux-musl` | 64-bit ARM | ARMv8-A, static musl |
| `armv7-unknown-linux-musleabihf` | 32-bit ARM | ARMv7, EABI5 hard float, static musl |

Select the architecture explicitly. These builds do not cover the original
ARMv6 Raspberry Pi/Zero; no architecture is auto-detected or installed.

## Verify and use

Each target artifact has an archive and a separate `.tar.gz.sha256` checksum.
Put both files in the same directory and verify before extracting, for example:

```bash
sha256sum -c katana-aarch64-unknown-linux-musl.tar.gz.sha256
tar -xzf katana-aarch64-unknown-linux-musl.tar.gz
cd katana-aarch64-unknown-linux-musl
./katana --version
./katana config-check --printer /path/to/sandbox/printer.cfg --json
```

A successful structural check returns 0, fatal findings return 1, and invalid
arguments return 2. Includes are checked for existence, not expanded into a
complete Klipper configuration. `env-check` reports on the host and probes the
network; use `config-check` for offline file checks. Static linkage removes the
need for installed shared libraries. It does not remove external tools used by
the host preflight, or the Python decoder currently used by the Bash bridge.

## Unattended installation

`katana install` takes the same actions as the unattended Bash command, using
the Rust component installers in one process. Run as the service account.
For example, to inspect a standard Mainsail installation on a Debian host:

```bash
./katana install --profile standard --ui mainsail \
  --user "$(id -un)" --home "$HOME" --data-dir "$HOME/printer_data" \
  --systemd-dir /etc/systemd/system --polkit-dir /etc/polkit-1 --port 7125 \
  --log-file "$HOME/katana.log" --versions-file "$KATANA_ROOT/configs/ui_versions.conf" \
  --nginx-dir /etc/nginx --nginx-log-dir /var/log/nginx --dry-run --json
```

All paths must be absolute. Supply the profile and UI explicitly. Both profiles
install the services `klipper` and `moonraker` in that order. The `standard`
profile also installs the selected UI, unless `--ui none` is set. The
`minimal` profile omits the UI. Omit the three UI-specific paths when there
is no UI step. The optional Moonraker `--trusted-clients` argument and the
per-step trust fields are described under [Moonraker trusted clients](#moonraker-trusted-clients).
Replacing `--dry-run` with `--yes` applies the plan.

| Exit | Meaning | Output with `--json` |
|---:|---|---|
| 0 | All selected steps are ready (plan) or completed (apply) | Report on stdout |
| 1 | Blocked plan, failed preflight, cancellation or failed step | Failed report on stdout once the runner is initialized |
| 2 | Invalid invocation, including an omitted required path | Diagnostic on stderr |
| 3 | Apply requested without `--yes` | Failed `confirmation` finding on stdout |

The JSON object contains `profile`, the requested `ui`, `operation`
(`plan` or `install`), `ready`, `fatal_checks` and ordered `checks`.
A dry run prints every `plan_<step>` result. Before inspecting any component,
plan and apply check `sudo -n true` once for a non-root caller. Refusal blocks
the plan with exit 1 and reports that passwordless sudo is required for an
unattended install. The plan can then query systemd and inspect
private polkit files with passwordless sudo. It performs no connectivity
probe, package installation or deployment. The text plan names each blocked
step and its reason.

Apply takes the shared home-directory lock and checks the UI first when
selected, then both core steps. A blocked plan ends the run before environment
provisioning. The in-process `env-check` supplies host findings and missing
dependencies. A fatal finding stops the run. Missing packages are installed
with noninteractive sudo and bounded apt commands. Failed index transfers
and package commands are fatal on this path. Successful preflight adds the
`environment` finding, followed by `install_<step>` findings through the
last attempted component. The component installers repeat their destination
checks during apply. Completed components and installed packages survive a
later failure. Each component retains its own rollback boundary.

Unattended apt updates and installs use `DEBIAN_FRONTEND=noninteractive`
inside the privileged command in both Bash and Rust. The dpkg options
`--force-confdef` and `--force-confold` select the default conffile action
and keep the locally installed file when there is no default.

`--yes` authorizes installation. Replacing a changed unit, polkit file, UI
bundle or nginx site, or regenerating an invalid Moonraker config, requires
the separate `overwrite` class. Optional mirror variables
`KATANA_<UI>_URL` and `KATANA_<UI>_SHA256` must be supplied together and
match the pinned digest. A missing HORIZON release blocks deployment. This
flow can reuse a managed, publicly readable HORIZON tree with a regular
`index.html` if it passes the existing bundle checks.

Mainsail and Fluidd are registered in the selected instance's Moonraker
configuration after UI activation. An existing section is kept. When a new
section is published, the original inode is moved to
`<data-dir>/backup/katana/web-registration-<id>/moonraker.conf` on the same
filesystem. New backup directories use mode 0700. The data and config
directories may be group-writable only for the user's own primary group, as
Debian's default umask 0002 creates them. If the destination is unsafe,
already occupied or unavailable, the original stays in its private staging
directory under `config/`. The text output and the JSON UI finding's `detail`
give the recovery path in either case. Optional registration failures also
appear in that detail. Core command output goes to the explicit
install log. Progress diagnostics go to stderr.

The Bash entry point supplies its documented profile, UI and instance
defaults. An absolute executable `KATANA_RUST_BIN` selects this command.
The bridge validates the request, process status and complete step sequence
before rendering a result. A selected backend failure ends that invocation.
Leaving the variable unset keeps the Bash implementation.

## Web UI installation

Run the binary as the account that owns the web files. A read-only plan needs
the repository's version file and absolute web, nginx and log directory paths.

```bash
./katana install-ui --ui mainsail --versions-file "$KATANA_ROOT/configs/ui_versions.conf" \
  --home "$HOME" --nginx-dir /etc/nginx --nginx-log-dir /var/log/nginx --dry-run --json
```

- `--ui` accepts `mainsail`, `fluidd` or `horizon`. The web root is the named
  UI directly below `--home`. Supply the nginx directory actually used by the
  service and its existing log directory. The bridge passes the Debian log path
  `/var/log/nginx` or the explicit `KATANA_NGINX_LOG_DIR` override. The installer
  grants home-directory traversal for the nginx worker. Validation uses `nginx -t -c <nginx-dir>/nginx.conf`.
  After reload, bounded loopback requests on the selected port must return
  HTTP 200, the expected `index.html` digest and the activation nonce served
  by the new nginx configuration.
  Once the probe succeeds, the installer publishes the site without
  `/.katana-install`, runs `nginx -t` again and reloads nginx. A failure at
  any of these stages uses the same rollback as a failed probe. An unchanged
  rerun leaves the final site byte-identical.
- `--dry-run` checks the pin, inspects the destinations and checks overwrite
  consent for both the bundle and the nginx site. It requires no network,
  sudo or running service. To apply, replace `--dry-run` with `--yes`. Replacing
  an existing bundle or changed site additionally requires the exact
  `overwrite` token in `KATANA_ALLOW_DESTRUCTIVE` (comma or whitespace separated).
  An existing transaction blocks the plan and reports its recovery path.
  A server with no explicit listener reserves port 80. The installer scans
  `nginx.conf` and the standard Debian includes (`mime.types`, `modules-enabled/*.conf`,
  `conf.d/*.conf` and `sites-enabled/*`). An unresolved include blocks port
  selection and the error names the include. Individual nginx configuration files
  are limited to 8 MiB. A matching managed site keeps
  its current port if available. A modified or
  unverifiable default site keeps its port unless overwrite is
  granted. A package-identical Debian default can be disabled by removing its
  enabled link. The available file stays in place.
- Existing access and error logs must be regular files with a single hard link.
- `--keep-installed` reuses a readable, plain installed bundle only when every
  directory and file has group and world write permission disabled. The menu and
  unattended bridge pass this flag and `--provision-nginx`, which permits apt
  to install a missing nginx package. Direct invocation expects nginx to be
  provisioned unless this option is supplied. A missing `nginx.conf` blocks the
  plan unless a pending package install can supply it in `/etc/nginx`.
  Menu-based Moonraker registration for Mainsail and Fluidd runs in Bash.
  The unattended command handles registration for its explicit data directory.
- Pins use the five columns documented in `configs/ui_versions.conf`. A
  version file is limited to 1 MiB. A
  `release` digest comes from the same pinned release's `<asset>.sha256`.
  `--mirror-url` accepts HTTPS or file URLs only with a literal hash in the
  pin file. The bridge checks that the accompanying mirror environment digest
  matches this hash. A missing pin blocks standalone `install-ui`, including reuse of a
  previous HORIZON bundle. The unattended reuse rule is described above.
- Curl is the sole external download tool. SHA-256, CRC verification and ZIP
  extraction run in the binary. Each transfer has a 600-second deadline and
  aborts after 30 seconds below 1 KiB/s. The installer caps the download at 128 MiB,
  the checksum file at 4 KiB, the central directory at 8 MiB and the archive
  at 16,384 entries and 512 MiB of expanded data. ZIP directory counts and
  record boundaries are checked before the in-memory index is built. Staging and live web files share a filesystem supporting
  atomic directory exchange. A mounted file or directory in the old tree
  blocks replacement. After rollback, a mount or inspection failure in the
  returned payload preserves the staging directory and reports its recovery path.
  The privileged adapter uses sudo, Debian file
  utilities, nginx and systemctl. It uses noninteractive sudo in unattended runs.
- Exit 0 means the plan or install succeeded. Exit 1 carries a fatal finding,
  including consent refusals and blocked pins. Exit 2 reports invalid arguments
  on stderr. JSON on exits 0 and 1 uses the shared `ready`, `fatal_checks` and
  `checks` fields, with a single `plan_<ui>` or `install_<ui>` result.

The nginx transaction directory `.katana-install-ui` reserves port selection
across installers. A failed rollback or interruption can leave recovery files
there or in a reported staging directory beside the web root. Inspect them and
the live configuration before retrying. Package provisioning is a separate
host change and survives a later activation failure.

## Klipper and Moonraker installation

Two subcommands mirror the two Bash steps `do_install_klipper` and
`do_install_moonraker`. They stay separate because callers run, report and
fail them separately: Klipper is expected not to start before an MCU is
attached, while Moonraker must pass a health check. Run as the account that
will own the services; root is refused.

```bash
./katana install-klipper --home "$HOME" --data-dir "$HOME/printer_data" --service klipper \
  --user "$(id -un)" --systemd-dir /etc/systemd/system --log-file "$HOME/katana.log" --dry-run --json
./katana install-moonraker --home "$HOME" --data-dir "$HOME/printer_data" --service moonraker \
  --user "$(id -un)" --port 7125 --systemd-dir /etc/systemd/system --polkit-dir /etc/polkit-1 \
  --log-file "$HOME/katana.log" --dry-run --json
```

- Every path, the unit name, the account and the Moonraker port are required;
  nothing is derived from the environment. `--user` must resolve (`id -u`) to
  the invoking account and `--home` must be owned by it. Paths, unit names and
  the account are restricted to characters that need no quoting in unit files
  (letters, digits, `._+@-`, `/`); the log path only has to be absolute. The
  checkout and virtualenv are `<home>/klipper` + `<home>/klippy-env` and
  `<home>/moonraker` + `<home>/moonraker-env`, as in the Bash module. The data
  directory and its managed subdirectories must remain outside both resolved
  trees. The log may be a separate file in the data directory. Both commands
  reject a log that resolves to a required instance directory, to either
  instance config or inside a managed checkout, virtualenv, systemd or polkit
  directory.
- `--dry-run` reads the account with `id` and the effective service state with
  `systemctl show`. Where ordinary file inspection gets permission denied, a
  privileged probe classifies the entry and `sha256sum` reads private files.
  Unknown file or service state blocks the plan. Creating a local unit that
  would shadow a loaded service is refused, including with overwrite consent.
  For a loaded service, its `FragmentPath` must resolve to the requested unit.
  The plan reports whether the checkout is cloned or reused, whether the
  virtualenv is created, what happens to
  `printer.cfg`/`moonraker.conf` and whether the unit and polkit files are
  created, kept or replaced. A directory that is not a complete checkout, a
  virtualenv without `bin/python`, a data subdirectory that is a file, or a
  unit/rule that is a symlink (masked or linked) is refused even with consent.
- Applying needs `--yes`. A unit or polkit file whose content differs from the
  rendered one additionally needs the `overwrite` token in
  `KATANA_ALLOW_DESTRUCTIVE`; the previous file is copied to
  `<file>.katana-bak` before it is replaced. Apply rechecks each destination
  after provisioning. It keeps identical files and publishes new files with
  an exclusive hard link from a completed temporary file.
- Steps: `apt-get update` (an ordinary nonzero exit is a warning) and `apt-get install`, both
  with apt's `DPkg::Lock::Timeout=60` (a failed Klipper toolchain install is
  fatal, missing Moonraker packages are a warning, as in Bash); `git clone`
  into a staging directory below `--home`, moved into place only when the
  entry point and requirements file exist; `virtualenv -p python3` after
  exclusive creation of a missing virtualenv directory; `pip install -r` (Klipper: only into a new
  virtualenv, as in Bash; Moonraker: on every run, after upgrading pip,
  setuptools and wheel); the data directories; a default
  `printer.cfg` only when no entry exists (never through a symlink) or a
  `moonraker.conf`; then unit and polkit files, `daemon-reload`, `enable` and
  `restart`. An existing `moonraker.conf` is checked with the built-in
  validator: a valid file is kept byte for byte, an invalid one is renamed to
  `moonraker.conf.broken.<unix time>` and regenerated, an unreadable one stops
  the run unchanged. Immediately before renaming an invalid config, apply checks
  that its bytes still match the inspected file. Systemd must report the
  installed fragment after `daemon-reload` and again after `enable`.
- Deadlines: apt update 600 s, apt install 1800 s, git clone 900 s (and
  aborts below 1000 B/s for 60 s, no credential prompt), virtualenv 300 s,
  pip 3600 s (60 s socket timeout, no input), systemctl 120 s. Privileged
  commands run as `sudo -- timeout -k 10 <deadline> <program>`, so the root
  process itself is terminated; the binary's own deadline is 30 s longer.
  On cancellation or timeout the installer sends SIGTERM to the unprivileged process group.
  It sends SIGKILL to remaining group members when the leader exits or after
  ten seconds. Read-only health queries can be killed immediately at their deadline.
  A timeout or signal during either package command is fatal.
- Rollback: a failed clone leaves nothing at the final path. A virtualenv
  created by the run is removed when it or the requirements fail; an existing
  one is left as found. Before changing instance data, apply snapshots the
  service state. It stages a regenerated Moonraker config before moving the
  original and tracks its backup from that rename onward. A failed system file
  write, daemon reload, enable, Moonraker restart or health check triggers
  rollback. Moonraker must stay active for three consecutive one-second polls
  within 15 seconds after a successful restart. An expired health check includes
  the last 15 journal lines in the report.
  Rollback stops a newly started service, removes persistent links added by
  enable and preserves earlier persistent and runtime links. It locates the
  persistent systemd configuration tree with `systemd-path system-configuration`. It restores
  replaced units and rules with `cp -p` from their backups, removes new
  system files and empty polkit directories it created, and restores the
  original regenerated config. New instance configs are published from complete
  temporary files. Rollback removes a new config only if its inode and bytes
  still match the published file. It reloads systemd after system file changes
  and restarts a previously running service when needed. A complete clone
  and an installed virtualenv are kept.
  If rollback itself fails, the report says so and names the `.katana-bak`
  copies.
- Output of apt, git and pip and one progress line per step go to
  `--log-file` (opened without following symlinks, mode 0600); progress lines
  also go to stderr. Privileged commands run as `sudo -- <program>` with fixed
  arguments (wrapped in `timeout`), `sudo -n` in unattended runs. One run per home at a time: the
  command takes the same lock as `install-ui`.
- Exit 0 means the plan or install succeeded, exit 1 carries a single fatal
  `plan_<component>` or `install_<component>` result (including consent
  refusals), exit 2 reports invalid arguments on stderr without JSON.

The Bash functions select this backend only with an absolute `KATANA_RUST_BIN`
(`katana_rust_core_install` in `modules/engine/install_klipper.sh`); the
Kalico/RatOS variants and the update functions stay in Bash. Destinations come
from `KATANA_SYSTEMD_DIR` and `KATANA_POLKIT_DIR`, defaulting to
`/etc/systemd/system` and `/etc/polkit-1`.

### Moonraker trusted clients

For a new config, `install-moonraker` and `install` query
`ip -j -4 route show default`. All default routes must identify the same
interface. For each eligible address on that interface, the installer selects
the most specific direct route in the main table that contains the address,
uses that interface and has no `from` selector. This route supplies the prefix
length, including for addresses configured with `noprefixroute`.
IPv6 device routes can use any
protocol label, including `static`, and can omit the scope. Every next hop
must lead directly to the selected link. Link-local, temporary and deprecated
addresses are excluded.

Automatic trust requires the entire prefix to fit in an RFC 1918 IPv4 range or
the IPv6 unique-local range (`fc00::/7`). The installer checks
`ip -j -4 route show table all` or `ip -j -6 route show table all` across
interfaces. A route for the same prefix or any subnet excludes the entire
candidate if it uses an indirect hop, another interface, a source selector or
a non-main table. Local-table host routes of type `local`, `broadcast` or
`anycast` are exempt when they have no indirect hop. The warning identifies
the candidate, the conflicting route and the reason. The preview
lists confirmed public prefixes with override instructions. If no eligible
private prefix remains or discovery fails, the list contains only `127.0.0.1`
and `::1`.

`--trusted-clients <CIDR[,CIDR...]>` replaces discovery. Use numeric network
addresses with explicit nonzero prefix lengths and no host bits. Use
`--trusted-clients 127.0.0.1/32,::1/128` for explicit localhost-only trust.
Set `KATANA_TRUSTED_CLIENTS` to the same value for the Bash fallback or
either Bash bridge. The native CLI takes the command-line option directly.
Existing valid configs keep their current trust list, including when an
override is supplied. The usual backup and regeneration rules for invalid
configs still apply.

The text preview names the trusted clients. In JSON, the successful
`plan_moonraker` or `install_moonraker` check includes a `trusted_clients`
array for a generated config, or `trust_preserved: true` for a reused config.
The optional `trust_warning` explains excluded prefixes or a fallback
to localhost. Both Bash bridges pass `--require-private-on-link` to native
commands that install Moonraker. Older binaries reject this flag before apply.

## Update API

The standalone command `katana update-api` implements `fluxraker-update/1`.
For a read-only check, run `katana update-api contract` or
`katana update-api status`. Set `KATANA_ROOT` to an absolute checkout to
include KATANA itself in a standalone status report. The Bash bridge supplies
the checkout and uses the binary only when explicitly selected. The Bash
update service can persist that selection during unit installation. See the
[API contract](UPDATE_API.md) and [service setup](UPDATE_SERVICE.md).

## Artifact contents

The archive contains:

- `katana`: executable binary, with its executable bit preserved by tar.
- `BINARY.json`: target, ELF class, size and SHA-256 of the verified binary.
- `BUILDINFO.txt`: source commit, source-tree state and compiler/Cargo versions.
- `LICENSE.txt` and `source/`: license, Rust workspace, cross-linker settings and
  vendored dependencies, including their license files. No target build outputs
  are included in `source/`.

## Build from the repository

Rust 1.99.1 is the pinned ARM CI compiler. Install that toolchain and the target
standard libraries with rustup before an offline build. From the repository root:

```bash
rustup toolchain install 1.99.1 --profile minimal
rustup target add --toolchain 1.99.1 aarch64-unknown-linux-musl armv7-unknown-linux-musleabihf
cargo +1.99.1 build --manifest-path rust/Cargo.toml --release --locked --target aarch64-unknown-linux-musl
cargo +1.99.1 build --manifest-path rust/Cargo.toml --release --locked --target armv7-unknown-linux-musleabihf
python3 scripts/verify_rust_binary.py --target aarch64-unknown-linux-musl rust/target/aarch64-unknown-linux-musl/release/katana
```

Run Cargo from the repository root or `rust/`: Cargo must see the repository's
`.cargo/config.toml`. It selects the bundled `rust-lld` and self-contained musl
objects for these two explicit targets; native builds keep their defaults.

To rebuild an extracted artifact, first install the Rust toolchain/target, then
run from its `source/` directory:

```bash
cargo +1.99.1 build --offline --locked --release --manifest-path rust/Cargo.toml --target aarch64-unknown-linux-musl
```

Use the armv7 target instead for the 32-bit artifact. The vendored-source config
is portable and points at the archive's `source/vendor/` directory.

## CI gate and remaining acceptance

The ARM matrix waits for all native Rust, Python/module, headless/container,
interaction and shellcheck jobs, including the negative ELF-gate tests. Each target builds a
release binary, verifies ELF architecture and static linkage, runs Rust tests
under QEMU, and runs the CLI/bridge contracts on the release binary under QEMU.
Packaging then rebuilds the included source offline before uploading the archive
and checksum. Uploads are CI artifacts with 14-day retention, not automatic
GitHub Releases or installations. The workflow can also be started manually.

The ELF gate rejects wrong architecture/class/endianness, incorrect ARM
hard-float ABI, dynamic interpreters, shared-library dependencies and truncated
headers/tables. Emulation is not acceptance of service integration or hardware.
A separate Pi with no printer attached remains the next acceptance step.

References: [Rust linker options](https://doc.rust-lang.org/rustc/codegen-options/index.html#link-self-contained),
[Rust aarch64 musl target](https://doc.rust-lang.org/rustc/platform-support/aarch64-unknown-linux-musl.html),
[GitHub artifact action](https://github.com/actions/upload-artifact).
