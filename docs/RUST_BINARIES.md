# KATANA Rust ARM binaries

These artifacts contain the read-only Rust CLI, currently `version`, `env-check`
and `config-check`. They do not replace the complete Bash installer. They are
build artifacts; real Raspberry Pi acceptance is still pending.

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
