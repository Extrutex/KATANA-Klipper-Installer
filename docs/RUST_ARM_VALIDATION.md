# Isolated Rust ARM validation

This branch starts from the public `main` and contains the read-only Rust CLI,
static ARM target settings, ELF verification and their contract tests. It provides
an isolated Linux/QEMU acceptance run for `env-check` and `config-check` without
bringing the separate installer integration history into this branch.

The native CI job runs Rust formatting, Clippy, unit tests and the Python suite,
including the Rust CLI contracts and negative ELF fixtures. After it passes, the
ARM matrix builds static musl releases for `aarch64-unknown-linux-musl` and
`armv7-unknown-linux-musleabihf`, verifies the ELF architecture and static linkage,
then runs Rust unit tests and the release CLI contracts under QEMU.

Rust 1.99.1 is selected explicitly. Run Cargo from this repository or `rust/` so
it sees `.cargo/config.toml`. Local commands:

```bash
cargo build --manifest-path rust/Cargo.toml --release --locked
KATANA_RUST_BIN="$PWD/rust/target/release/katana" python3 -m pytest -q
cargo build --manifest-path rust/Cargo.toml --release --locked --target aarch64-unknown-linux-musl
python3 scripts/verify_rust_binary.py --target aarch64-unknown-linux-musl rust/target/aarch64-unknown-linux-musl/release/katana
```

Cross-building requires the matching rustup target standard library. ARM execution
requires a Linux host with `qemu-user`; CI supplies this in a fresh hosted runner.
These checks install no printer software and execute no physical-printer command.
The workflow creates no releases or deployment artifacts. Real Pi acceptance and
the complete Bash integration CI remain separate checks.

The section grammar is explicit in both validators: section names end at the
final closing bracket. This preserves character classes such as `[ab]` and `[!b]`
in include targets on both Python 3.9 and modern Python. The native Linux run
covers this compatibility case before the ARM jobs are allowed to start.
