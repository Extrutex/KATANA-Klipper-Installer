# KATANA Rust ARM binaries

The previously validated ARM artifacts contain `version`, `env-check` and
`config-check`. The current source also builds `install-ui`, the first command
that changes a host. ARM artifact validation of this revision and real Raspberry
Pi acceptance are pending.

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
  A failed probe triggers rollback while the backups are still available.
- `--dry-run` checks the pin, inspects the destinations and checks overwrite
  consent for both the bundle and the nginx site. It requires no network,
  sudo or running service. To apply, replace `--dry-run` with `--yes`. Replacing
  an existing bundle or changed site additionally requires the exact
  `overwrite` token in `KATANA_ALLOW_DESTRUCTIVE` (comma or whitespace separated).
  An existing transaction blocks the plan and reports its recovery path.
  A server with no explicit listener reserves port 80. The installer scans
  `nginx.conf` and the standard Debian includes (`mime.types`, `modules-enabled/*.conf`,
  `conf.d/*.conf` and `sites-enabled/*`). An unresolved include blocks port
  selection and the error names the include. A matching managed site keeps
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
  Optional Moonraker registration
  for Mainsail and Fluidd runs in the calling Bash module.
- Pins use the five columns documented in `configs/ui_versions.conf`. A
  `release` digest comes from the same pinned release's `<asset>.sha256`.
  `--mirror-url` accepts HTTPS or file URLs only with a literal hash in the
  pin file. The bridge checks that the accompanying mirror environment digest
  matches this hash. A missing pin blocks installation, including reuse of a
  previous HORIZON bundle.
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
