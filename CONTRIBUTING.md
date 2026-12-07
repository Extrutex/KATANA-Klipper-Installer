# Contributing to KATANA

Thank you for considering a contribution. KATANA changes printer hosts, so the
bar is correctness and predictable behaviour rather than feature count.

## Workflow

- Open an issue first for larger changes, so scope can be agreed before work
  starts.
- Work on a branch, one topic per pull request. `main` stays green.
- Use [Conventional Commits](https://www.conventionalcommits.org/) for commit
  messages (`fix(install-ui): …`, `docs: …`, `test(nexus): …`).
- Describe in the pull request what was tested and how, and what was not.

## Rules for code

- **Prompts.** Every prompt goes through the helpers in
  [`core/interaction.sh`](core/interaction.sh) (`katana_confirm`,
  `katana_read_value`, `katana_read_menu`, `katana_confirm_destructive`),
  never a bare `read`. Unattended runs must never block on input.
- **Destructive steps.** Anything that flashes, deletes, overwrites, uninstalls,
  restores or resets goes through `katana_confirm_destructive` with one of the
  existing consent classes (see the comment above that function). A new
  destructive path needs a case in
  [`tests/test_interaction_sweep.sh`](tests/test_interaction_sweep.sh).
- **Network calls.** Check the exit status of every download. A failure must
  never be reported as success. Downloaded artifacts are verified against a
  pinned SHA-256 before use.
- **Pinned versions.** Web UI versions and checksums live only in
  [`configs/ui_versions.conf`](configs/ui_versions.conf). Change version and
  checksum together.
- **Board data.** Board and firmware definitions belong to the HATCH registry.
  Do not add board lists to KATANA.
- **New modules.** Add the module to the loader list in
  [`katanaos.sh`](katanaos.sh) and to `OPT_MODULES` in
  [`tests/test_modules.sh`](tests/test_modules.sh).
- **Python** in `katana_core/` uses the standard library only.
- **Rust** must pass `cargo fmt`, Clippy with `-D warnings` and the tests. New
  dependencies need a reason in the pull request; they must be pure Rust and
  must not add runtime dependencies on the target host.
- **No placeholders.** Unfinished functionality fails visibly with a clear
  message instead of pretending to work.
- **Hardware.** Tests never send commands to a physical printer or board.
  Flash, CAN and service tools are replaced by recording stubs.

## Before opening a pull request

Run the suites listed in [Tests and CI](README.md#tests-and-ci), at least:

```bash
python3 -m pytest -q
bash tests/test_modules.sh
bash tests/test_interaction_sweep.sh < /dev/null
find . -name '*.sh' -not -path './.git/*' -print0 | xargs -0 shellcheck -S error
```

plus the suites for the area you changed, and the Rust checks if you touched
`rust/`. CI runs the complete set on every pull request.

If a change affects what has been verified, update the
[Verification status](README.md#verification-status) table honestly. Do not
mark anything as accepted on hardware unless it was run on real hardware.

## Documentation

User-facing output, comments and documentation are in English. Keep
statements specific and checkable against the code or CI.

## License

By contributing you agree that your contribution is licensed under the
GNU General Public License v3 ([`LICENSE.txt`](LICENSE.txt)).
