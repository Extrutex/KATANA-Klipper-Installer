# update-api – update interface for `fluxraker-update/1`

KATANA is the source of truth for updates on the printer host. FLUXRAKER (or any
other program) calls `katanaos.sh update-api …` for this and passes the answers on
in Moonraker's shape (`machine.update.*`). The contract itself lives in the
FLUXRAKER repository under `docs/update-contract.md`.

```toml
# fluxraker.toml
[update_manager]
command = "/home/pi/KATANA-Klipper-Installer/katanaos.sh"
args = ["update-api"]
```

The bridge uses Bash by default. An absolute executable `KATANA_RUST_BIN`
selects `katana update-api`; an unusable explicit selection is an error. For
a direct binary invocation, set `KATANA_ROOT` to the absolute source checkout
or set `path` in the `[katana]` section to include KATANA itself. The bridge
supplies its checkout automatically.

## Invocations

| Invocation | stdout | Exit code |
|---|---|---|
| `update-api contract` | first line exactly `fluxraker-update/1` | 0 |
| `update-api status` | JSON `{"version_info": {…}}`, no network access, read-only | 0 |
| `update-api refresh [-- NAME]` | like `status`, after `git fetch` or a lookup of the latest release | 0, 1 if a sync fails |
| `update-api upgrade [-- NAME]` | progress line by line; without NAME all valid components | 0 = ok |
| `update-api rollback -- NAME` | progress line by line; state before the last `upgrade` | 0 = ok |

Exit codes: `0` ok · `1` a step failed or another run is active ·
`2` bad invocation (unknown subcommand, name without `--`, disallowed or
unknown name, `rollback` without a name). A name consists only of
`[A-Za-z0-9_.-]`, starts with an alphanumeric character and has at most 64 characters.
Messages for humans go to stderr; `katanaos.sh update` is an alias.

`refresh`, `upgrade` and `rollback` take a lock: the symbolic link
`~/.local/state/katana/update/lock`, whose target is the PID (`ln -s` creates both
atomically). A lock whose process is no longer alive (e.g. after SIGKILL from a
timeout) is removed by the next run while holding a second mutex `lock.reclaim` –
only if it still carries the same dead PID. A dead reclaim mutex is removed after
one minute. A run only ever cleans up its own lock.

## Components

Without configuration, `status` reports installed components. A pending web
swap journal also keeps HORIZON discoverable while its directories are moving.

| Name | Type | Location | after a change |
|---|---|---|---|
| `klipper` | `git_repo` | `~/klipper` (also a symlink to `kalico_repo`/`ratos_repo`; field `engine`) | `pip install -r scripts/klippy-requirements.txt` in `~/klippy-env` if the file changed; service `klipper` |
| `fluxraker` | `git_repo` | `~/FLUXRAKER` | upgrade blocked until `build` is set (see below) |
| `horizon` | `web` | `~/horizon` (+ `~/horizon.old`) | – (nginx serves the directory directly) |
| `katana` | `git_repo` | the repository `katanaos.sh` runs from | – |

`upgrade` without a name works in this order, KATANA always last.
Invalid components (no repository, no upstream, no build step) are skipped with a
reason; local changes or a missing fast-forward, on the other hand, are an
error (exit 1).

### git_repo

- **status** only reads (`git --no-optional-locks`) and also works on
  read-only repositories. Fields as in Moonraker: `version`,
  `remote_version`, `rollback_version`, `current_hash`, `remote_hash`,
  `commits_behind_count`, `commits_behind` (at most 30), `is_valid`, `is_dirty`,
  `corrupt`, `detached`, `branch`, `remote_alias`, `owner`, `repo_name`,
  `remote_url` (credentials stripped), `warnings`, `anomalies`.
- **upgrade**: refuses on local changes to tracked files and on local commits
  without a fast-forward. Saves the rollback point before any change
  (`~/.local/state/katana/update/<name>.rollback` and `refs/katana/rollback` in the
  repository), then `git fetch` and `git merge --ff-only`. If a follow-up step
  (pip, `build`) fails afterwards, the previous commit is restored automatically
  and rebuilt; exit 1. A dry-run checkout detects obstructing paths before
  replacing the previous rollback point. A refused merge with the original HEAD, branch and clean
  tracked files closes the rollback point as `restored` when no merge or index
  lock remains and the checkout dry run still succeeds. Move the obstruction aside and retry. A partial merge keeps the
  point in `started` for explicit rollback.
- **rollback**: `git reset --keep` to the saved commit, then the same
  follow-up steps (computed against the state of the last upgrade), then phase
  `rolled_back`. "Already done" only applies in this phase with a clean
  working tree, not merely when HEAD matches.
- **interrupted run** (phase `started` or `rolling_back`, e.g. a FLUXRAKER
  timeout) and the automatic rollback after a failed follow-up step: before every
  hard reset, whatever it would overwrite is saved to
  `~/.local/state/katana/update/<name>.preserved-<time>/` (`staged.patch`,
  `worktree.patch`, `untracked/` for untracked files at paths that the
  target state tracks). All follow-up steps then run again. A leftover
  `index.lock` is only moved aside (never deleted), and only if it is older than
  two minutes and no git process is running (`pgrep`; without `pgrep` the run
  refuses).
- Running `rollback` again on a rollback that is already done triggers the
  service restart once more (catches up on an interrupted restart).

### web (HORIZON bundle)

Same layout as HORIZON's `scripts/install.sh`: active bundle in `DIR`,
previous one in `DIR.old`, version in `DIR/.version`.

- **refresh** determines the latest release from the redirect of
  `<releases>/latest` (https only). For a local mirror, `releases =
  file:///path` is allowed; the tag is then read from `<path>/LATEST`.
- **upgrade** downloads `<releases>/download/<tag>/<asset>` and `<asset>.sha256`,
  checks SHA-256, `unzip -t` and the entries (no absolute paths, no `..`, only
  regular files and directories – no symbolic links), extracts next to
  `DIR`, checks the extracted tree again and swaps with two renames.
  Without a matching checksum nothing is installed.
- **rollback** swaps `DIR` and `DIR.old` through an exclusive temp directory
  and a journal (`<name>.webswap`); an interrupted swap is finished or undone on
  the next `rollback`/`upgrade`; a completed rollback counts as done (no second
  swap). Both writers record the identities of the two bundle directories.
  Recovery verifies each occupied slot before finishing the swap. If an older
  journal records only the swap path and the held bundle is gone, the initial
  and final layouts look identical. Both backends keep the journal and request
  manual inspection. After an upgrade interrupted between the two renames,
  rollback restores `DIR` from `DIR.old`. Only a directory recognisable as a bundle (`.horizon-install`
  or `index.html` + `.version`) is ever replaced or removed, never a symlink.

## Configuration `~/.config/katana/update.conf`

INI-style, only read, never executed. A section extends or overrides the
defaults of the component with the same name; new sections add components
(they are always reported, even if the directory is missing).

```ini
[fluxraker]
path = ~/FLUXRAKER
# runs in the repository after every change (including rollback), via bash -c
build = cargo build --release --locked && sudo -n install -m 0755 target/release/fluxraker /usr/local/bin/fluxraker
service = fluxraker@pi

[horizon]
releases = https://github.com/Extrutex/HORIZON/releases

[crowsnest]
type = git_repo
path = ~/crowsnest
service = crowsnest

[katana]
enabled = no
```

Keys: `type` (`git_repo` | `web`), `path`, `service` (services, separated by
spaces), `venv` and `requirements` (git_repo), `build`, `needs_build` (`yes`
blocks the upgrade without `build`), `releases` and `asset` (web), `enabled`
(`no` hides the component). For tests: `KATANA_UPDATE_CONF`,
`KATANA_UPDATE_STATE_DIR`.

## Restarting services

After all components, as the last step, all services in **one** call and
without waiting: `systemctl --no-ask-password --no-block restart <services…>` (polkit),
otherwise passwordless `sudo -n systemctl --no-block restart <services…>`.
The Rust backend adds `-k` to ignore cached credentials. `klipper` and
`fluxraker*` go to the end of the list because systemctl queues the jobs in
order. If neither works: exit 1 with the command to run by hand. Without
`systemctl` (no systemd) only a note.

Why without waiting: `fluxraker@.service` has `PartOf=klipper.service`. Restarting
Klipper restarts FLUXRAKER. In the update service (`katana-update@…`) this process
runs in its own group and survives that; as a child process of FLUXRAKER
(development) it would be terminated along with it. That is why everything else is
done before.

Rust retains an existing older rollback bundle when publishing a new web
release and prints the retained path. Check available disk space when keeping
several releases. If a recorded directory has been replaced, recovery stops
and keeps the journal and directories for inspection.

## Limits (state of this branch)

- **FLUXRAKER's service hardening** (`ProtectHome=read-only`, `ProtectSystem=strict`,
  `NoNewPrivileges=true`) stays. As a child process of FLUXRAKER, update-api can only
  do `status`; `refresh`, `upgrade` and `rollback` therefore run in their own service
  `katana-update@.service` (`katanaos.sh update-service install`, docs/UPDATE_SERVICE.md).
  By hand in a terminal everything works as before.
- **MCU firmware** is not built or flashed after a Klipper update
  (destructive, stays in the "Forge" menu). If Klipper then reports a version
  mismatch, the firmware has to be rebuilt there.
- **FLUXRAKER** is installed as a binary (`/usr/local/bin/fluxraker`, cross-built).
  Without `build`, update-api reports the source state but does not update it.
- `pip install -r` needs network access; a failure there triggers the automatic rollback.
- `status` stays below 1 MiB: subject at most 200, author 100 characters, at most
  30 commits per component; should it still be larger, the commit lists are dropped
  (the count stays); if it is still too large, exit 1. Both backends replace invalid
  UTF-8 in commit display text. A raw commit log larger than 1 MiB yields an
  empty list for that component and preserves its count.
- The restarts are not queued atomically: if FLUXRAKER ends in the middle of the
  systemctl call, later restarts are missing; running `rollback` again or a
  restart by hand catches up on them. An independent job (`systemd-run`) would
  need privileges the caller does not have.
