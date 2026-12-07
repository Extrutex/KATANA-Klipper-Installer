# update-service – update runs as their own systemd service

FLUXRAKER runs hardened (`ProtectHome=read-only`, `ProtectSystem=strict`,
`NoNewPrivileges=true`) and stays that way. As a child process of FLUXRAKER,
`update-api` can therefore only read (`contract`, `status`). The writing actions
`refresh`, `upgrade` and `rollback` run in the template unit
`katana-update@.service`; FLUXRAKER starts them through a narrow polkit rule and reads
progress and result from a status directory. Contract on the FLUXRAKER side:
`docs/update-contract.md` in the FLUXRAKER repository.

## Setup

```bash
./katanaos.sh update-service install --dry-run     # shows unit and rule, changes nothing
./katanaos.sh update-service install --yes         # writes both (sudo), daemon-reload
./katanaos.sh update-service check                 # exit 0 = installed
./katanaos.sh update-service uninstall --yes       # removes both again
```

`--user NAME` (`install` only): the user that FLUXRAKER **and** the update service
run as (default: the calling user, under sudo `SUDO_USER`). Not `root`.

| File | Content |
|---|---|
| `/etc/systemd/system/katana-update@.service` | from `configs/templates/services/katana-update@.service.template` |
| `/etc/polkit-1/rules.d/50-katana-update.rules` | from `configs/templates/polkit/katana-update.rules.template` |

`install` refuses (exit 1/2/3):
- without `--yes` (exit 3) – review `--dry-run` first;
- `root`, unknown or invalid user or group names (exit 2);
- systemd older than 236 (`CollectMode`, polkit details `unit`/`verb`);
- polkit missing or older than 0.106 (no JavaScript rules; the old `.pkla` files
  cannot tell units apart by name – better no rule than one that is too broad).
  Raspberry Pi OS bookworm ships polkit 122;
- a KATANA path with characters that are not safe in a unit (only `[A-Za-z0-9_./-]`);
- a KATANA directory or script of the executed chain (`update_service.sh`,
  `update_api.sh`, the sourced `core/integrity.sh` and their directories) that is
  missing, writable by group/others, or owned by anyone other than the `--user`
  or root, and any parent directory up to `/` that is not owned by root or the
  `--user`, or is writable by group/others (root-owned sticky directories such as
  `/tmp` are accepted). `run` repeats this check for the user it runs as before executing
  update-api, because the files can change after installation; a refused run
  still ends with a final `failed` status;
- an existing file with the same name that was not created by KATANA (marker line
  `katana-update-service/1 – installed by`). Foreign files are never replaced or
  removed.

`uninstall` refuses while a run is active, and removes the rule first (then
nobody can start a job any more), then the unit. The "Uninstaller" menu calls it on
a full removal and before deleting the KATANA files.

## Instances

Instance = action, joined to the component with `-`:

| Instance | Invocation |
|---|---|
| `refresh` / `refresh-NAME` | `update-api refresh [-- NAME]` |
| `upgrade` / `upgrade-NAME` | `update-api upgrade [-- NAME]` |
| `rollback-NAME` | `update-api rollback -- NAME` |

NAME as in the contract: `[A-Za-z0-9][A-Za-z0-9_.-]{0,63}`. Checked three times with the
same pattern: by FLUXRAKER when building it, by the polkit rule on start, and by the
runner (`update_service.sh run`) before any step. Anything else – including systemd
escapes like `\x2d`, slashes, `status`, `rollback` without a name – results in exit 2
or is not allowed by polkit. The unit uses `%i` (raw), never `%I`.

## polkit rule

Allows (`YES`) only if **all** of the following hold, otherwise `NOT_HANDLED` (the
remaining rules decide; the default is "password required", i.e. no for FLUXRAKER):
- action `org.freedesktop.systemd1.manage-units`,
- `subject.user` = the configured user,
- verb `start` or `stop` (no `restart`, `enable`, `kill` …),
- unit name matching the pattern above, at most 128 characters.

The unit runs as the **same** user. The rule therefore grants no privileges that user
does not already have in a terminal; it only lifts FLUXRAKER's sandbox for exactly
this purpose.

## Unit

With an absolute executable `KATANA_RUST_BIN` selected during unit installation,
the service records that path in its environment and checks the executable and
its ancestors before use. The binary must be owned by root or the unit user.
Symlinks and group- or world-writable locations are refused, except for
root-owned sticky directories in the path. Install the binary outside `/tmp`
and `/var/tmp`, which the unit hides with `PrivateTmp=yes`. Reinstall the unit to change the
selection. An unset selector uses the Bash update API.

- `Type=exec`, fixed `User=`/`Group=`, `UMask=0077`, `StandardInput=null`,
  `KillMode=control-group`, `TimeoutStopSec=60`, `RuntimeMaxSec=4h`,
  `CollectMode=inactive-or-failed` (no leftover "failed" instances).
- **No** `PartOf`/`BindsTo`: the run restarts klipper/FLUXRAKER at the end and has
  to survive that to write its result.
- Hardening that does not break update-api: `PrivateTmp`, `ProtectKernelTunables`,
  `ProtectKernelModules`, `ProtectControlGroups`, `LockPersonality`, `RestrictRealtime`.
  Deliberately **not** `NoNewPrivileges`/`ProtectSystem`/`ProtectHome`: update-api needs
  `sudo -n systemctl restart …` (unless a separate polkit rule for the restarts
  exists) and configured build steps such as `sudo -n install … /usr/local/bin/fluxraker`
  – just like in a terminal of the same user.

## Status directory (`katana-update-service/1`)

`~/.local/state/katana/update/service/` (or `$KATANA_UPDATE_STATE_DIR/service`), 0700,
owned by the user, not a symlink – otherwise `run` aborts.

- `<instance>.json`, replaced atomically (mktemp + rename; a symlink at that path is
  replaced, never followed), 0600:
  `schema`, `instance`, `action`, `name` (or `null`), `invocation` (32 hex,
  systemd's `INVOCATION_ID`, otherwise self-generated), `state` (`running` | `done` | `failed`),
  `exit_code` (`null` while running), `cancelled`, `started`, `finished` (Unix seconds),
  `log`, `pid`.
- `run.<invocation>.<random>` (mktemp, 0600): stdout+stderr of `upgrade`/`rollback`,
  for `refresh` only stderr. Opened once (fd), never again through the path; a limiter
  passes at most 8 MiB per run ("log truncated") and keeps reading so that
  update-api never blocks on a full pipe. The newest 20 are kept.

The whole path chain up to HOME (or /) is checked: no symlink (except root-owned
system links such as macOS `/var`), owned by this user or root, not writable by
group/others (except root-owned with the sticky bit, like `/tmp`).

`systemctl stop` (deadline in FLUXRAKER): the runner forwards SIGTERM to update-api
and writes `state: failed`, `cancelled: true`. If `run` ends unexpectedly after
`running` was written, an EXIT trap writes `failed`. Only after SIGKILL does
`running` remain; FLUXRAKER detects that through `systemctl show -p ActiveState`.

The runner starts update-api with closed stdin, a fixed `PATH`, `HOME`,
`LANG=C.UTF-8` and `FLUXRAKER_UPDATE_CONTRACT`. It also passes explicit
`KATANA_UPDATE_CONF`, `KATANA_UPDATE_STATE_DIR` and `KATANA_RUST_BIN` settings.

## Security boundary

The polkit rule lets FLUXRAKER's user start exactly the `katana-update@` instances,
and those run as the same user **without** `NoNewPrivileges`. On a stock Raspberry
Pi OS image that user has passwordless `sudo`. In that setup FLUXRAKER's own
`NoNewPrivileges=true` is practically no boundary: whoever controls FLUXRAKER (or
the update configuration and the KATANA checkout) can reach root through an
update run, e.g. via a configured build step or `sudo -n`. The hardening of
FLUXRAKER limits accidents, not a compromised FLUXRAKER. Where that matters,
remove passwordless `sudo` for this user and grant only the needed restarts via a
separate polkit rule (see `UPDATE_API.md`).

## Limits

- `run` is meant for systemd (an instance never runs twice there). Two runs of the
  same instance started by hand at the same time overwrite each other's status file;
  update-api itself still lets only one of them work (lock).

- Untested on real systemd/polkit: the tests (`tests/test_update_service.sh`)
  use fakes for `systemctl`, `sudo`, `pkaction` and write `/etc` into a
  temp directory; the rule is evaluated with node against a mock polkit API.
- With several users (FLUXRAKER running as a different user than KATANA), FLUXRAKER
  cannot read the 0700 directory; the intended setup is one user for both
  (`fluxraker@pi`, KATANA under `/home/pi`).
- Service restarts at the end of update-api still need passwordless `sudo -n` or a
  separate polkit rule for these services (unchanged, see `UPDATE_API.md`).
