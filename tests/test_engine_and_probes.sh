#!/usr/bin/env bash
# ==============================================================================
# KATANA — ENGINE SWITCH AND PROBE INSTALLER BEHAVIOUR TEST
# ------------------------------------------------------------------------------
# tests/test_interaction_sweep.sh proves that these entry points REFUSE when
# nobody is there to confirm. This file proves what they DO when the operator
# has confirmed: which repository is cloned, which directories are created,
# moved or removed, and that nothing outside the stated scope is touched.
#
# Every external command is a local stub inside a throwaway $HOME:
#   git          `clone` builds a small fixture tree for the known upstream URLs
#                and fails like GitHub ("Repository not found") for any other;
#                `pull` succeeds. Nothing goes to the network.
#   sudo         runs its arguments, so `sudo systemctl ...` reaches the stub
#   systemctl    records the call; FIXTURE_SYSTEMCTL_FAIL=<verb> makes it fail
#   virtualenv   creates <dir>/bin/python, a stub that records `-m pip` calls
#   dfu-util, make, picotool, apt-get, curl, wget   record and fail
#
# The fixture install scripts reproduce the documented on-disk effect of the
# upstream scripts (links into ~/klipper, a src/Makefile line, exclude entries);
# they are written here and contain no upstream code.
#
# NOT covered: real upstream repositories and scripts, a real virtualenv or pip,
# a running Klipper/systemd, and firmware builds or flashes.
# ==============================================================================

set -uo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

GREEN=$'\033[0;32m'; RED=$'\033[0;31m'; NC=$'\033[0m'
PASS=0; FAIL=0
pass() { echo "  ${GREEN}[PASS]${NC} $1"; PASS=$((PASS+1)); }
fail() { echo "  ${RED}[FAIL]${NC} $1"; FAIL=$((FAIL+1)); }
check() { local label="$1"; shift; if "$@"; then pass "$label"; else fail "$label"; return 1; fi; }

WORKROOT="$(mktemp -d "${TMPDIR:-/tmp}/katana-engine-probe-test.XXXXXX")"
trap 'rm -rf "$WORKROOT"' EXIT

# ------------------------------------------------------------------------------
# Stubs (shared by all cases; they write to $FIXTURE_LOG of the current case)
# ------------------------------------------------------------------------------
STUBS="$WORKROOT/stubs"
mkdir -p "$STUBS"

cat > "$STUBS/git" <<'STUB'
#!/usr/bin/env bash
printf 'git %s\n' "$*" >> "$FIXTURE_LOG"
if [[ "${1:-}" == "-C" && "${3:-}" == "pull" ]]; then
    [[ -n "${FIXTURE_GIT_PULL_FAIL:-}" ]] && exit 1
    exit 0
fi
[[ "${1:-}" == "clone" ]] || exit 0
url="$2"; dest="$3"
[[ -n "${FIXTURE_GIT_CLONE_FAIL:-}" ]] && { echo "fatal: unable to access '$url'" >&2; exit 128; }
mkdir_tree() { mkdir -p "$dest/.git" "$@"; }
case "$url" in
    https://github.com/KalicoCrew/kalico.git|https://github.com/Rat-OS/klipper.git)
        mkdir_tree "$dest/klippy" "$dest/scripts"
        : > "$dest/klippy/klippy.py"
        echo "fixture-req" > "$dest/scripts/klippy-requirements.txt"
        ;;
    https://github.com/beacon3d/beacon_klipper.git)
        mkdir_tree
        : > "$dest/beacon.py"
        cat > "$dest/install.sh" <<'FIX'
#!/usr/bin/env bash
d="$(cd "$(dirname "$0")" && pwd -P)"
echo "beacon-install" >> "$FIXTURE_LOG"
ln -sfn "$d/beacon.py" "$HOME/klipper/klippy/extras/beacon.py"
echo "klippy/extras/beacon.py" >> "$HOME/klipper/.git/info/exclude"
echo "beacon-firmware-update" >> "$FIXTURE_LOG"
FIX
        ;;
    https://github.com/Cartographer3D/cartographer3d-plugin.git)
        mkdir_tree "$dest/scripts"
        cat > "$dest/scripts/install.sh" <<'FIX'
#!/usr/bin/env bash
echo "carto-install $*" >> "$FIXTURE_LOG"
k="$HOME/klipper"
rm -f "$k/klippy/extras/scanner.py" "$k/klippy/extras/idm.py"
if [[ " $* " == *" --uninstall "* ]]; then
    rm -f "$k/klippy/extras/cartographer.py"
else
    echo "from cartographer.extra import *" > "$k/klippy/extras/cartographer.py"
fi
FIX
        ;;
    https://github.com/markniu/Bed_Distance_sensor.git)
        mkdir_tree "$dest/klipper"
        : > "$dest/klipper/BDsensor.py"; : > "$dest/klipper/BD_sensor.c"; : > "$dest/klipper/make_with_bdsensor.sh"
        cat > "$dest/klipper/install_BDsensor.sh" <<'FIX'
#!/usr/bin/env bash
echo "bds-install $*" >> "$FIXTURE_LOG"
[[ -n "${FIXTURE_BDS_BROKEN:-}" ]] && exit 0
d="$(cd "$(dirname "$0")" && pwd -P)"; k="$1/klipper"
ln -sfn "$d/BDsensor.py" "$k/klippy/extras/BDsensor.py"
ln -sfn "$d/BD_sensor.c" "$k/src/BD_sensor.c"
ln -sfn "$d/make_with_bdsensor.sh" "$k/make_with_bdsensor.sh"
grep -q "BD_sensor.c" "$k/src/Makefile" || echo "src-y += BD_sensor.c  " >> "$k/src/Makefile"
printf 'klippy/extras/BDsensor.py\nsrc/BD_sensor.c\n' >> "$k/.git/info/exclude"
FIX
        ;;
    *)
        echo "remote: Repository not found." >&2
        echo "fatal: repository '$url' not found" >&2
        exit 128
        ;;
esac
exit 0
STUB

cat > "$STUBS/sudo" <<'STUB'
#!/usr/bin/env bash
exec "$@"
STUB

cat > "$STUBS/systemctl" <<'STUB'
#!/usr/bin/env bash
printf 'systemctl %s\n' "$*" >> "$FIXTURE_LOG"
[[ -n "${FIXTURE_SYSTEMCTL_FAIL:-}" && "${1:-}" == "$FIXTURE_SYSTEMCTL_FAIL" ]] && exit 1
exit 0
STUB

# A virtualenv whose interpreter records pip calls instead of running them.
cat > "$STUBS/virtualenv" <<'STUB'
#!/usr/bin/env bash
printf 'virtualenv %s\n' "$*" >> "$FIXTURE_LOG"
dir="${!#}"
mkdir -p "$dir/bin"
cat > "$dir/bin/python" <<'PY'
#!/usr/bin/env bash
printf 'python %s %s\n' "$0" "$*" >> "$FIXTURE_LOG"
exit 0
PY
chmod +x "$dir/bin/python"
STUB

for cmd in dfu-util make picotool apt-get curl wget; do
    printf '#!/usr/bin/env bash\nprintf "%s %%s\\n" "$*" >> "$FIXTURE_LOG"\nexit 87\n' "$cmd" > "$STUBS/$cmd"
done
chmod +x "$STUBS"/*

# ------------------------------------------------------------------------------
# Runner: loads the module chain like tests/interaction_probe_harness.sh and
# calls one function. PROBE_CONFIRM_YES=1 stands for an operator answering "y"
# to katana_confirm (non-destructive questions); destructive gates are opened
# per operation through KATANA_ALLOW_DESTRUCTIVE, exactly as in production.
# ------------------------------------------------------------------------------
RUNNER="$WORKROOT/runner.sh"
cat > "$RUNNER" <<'RUN'
#!/usr/bin/env bash
set -uo pipefail
export KATANA_ROOT="$REPO_ROOT" CORE_DIR="$REPO_ROOT/core" MODULES_DIR="$REPO_ROOT/modules"
export CONFIGS_DIR="$REPO_ROOT/configs" KATANA_VERSION="test" INSTALL_PROFILE="standard"
export LOG_FILE="$HOME/katana.log"
for m in core/logging.sh core/interaction.sh core/integrity.sh core/ui_renderer.sh core/env_check.sh \
         core/engine_manager.sh core/dispatchers.sh core/headless.sh core/service_manager.sh; do
    # shellcheck disable=SC1090
    source "$REPO_ROOT/$m" || { echo "RUNNER load-error $m"; exit 90; }
done
for m in "$REPO_ROOT"/modules/*/*.sh; do
    # shellcheck disable=SC1090
    source "$m" 2>/dev/null || true
done
if [[ "${PROBE_CONFIRM_YES:-0}" == "1" ]]; then
    katana_confirm() { return 0; }
fi
fn="$1"; shift
rc=0
"$fn" "$@" || rc=$?
echo "RC=$rc"
RUN

# new_home <name>  -> sets H (the case's $HOME) and LOG (its call log)
new_home() {
    H="$WORKROOT/$1/home"
    LOG="$WORKROOT/$1/calls.log"
    mkdir -p "$H/printer_data/config"
    : > "$LOG"
}

# A plain Klipper installation: real ~/klipper (git checkout) and ~/klippy-env.
seed_plain_klipper() {
    mkdir -p "$H/klipper/.git/info" "$H/klipper/klippy/extras" "$H/klipper/src" "$H/klippy-env/bin"
    : > "$H/klipper/klippy/klippy.py"
    : > "$H/klipper/.git/info/exclude"
    echo "keep: local klipper change" > "$H/klipper/MARKER"
    echo "keep: env" > "$H/klippy-env/MARKER"
    printf 'src-y += sched.c\nsrc-y += command.c\n' > "$H/klipper/src/Makefile"
    printf '#!/usr/bin/env bash\nprintf "python %%s %%s\\n" "$0" "$*" >> "$FIXTURE_LOG"\n' > "$H/klippy-env/bin/python"
    chmod +x "$H/klippy-env/bin/python"
}

# run <fn> [args...]  -> sets RC and OUT; env vars ALLOW / YES / FIXTURE_* pass through
run() {
    OUT="$WORKROOT/out.$RANDOM.txt"
    env -i PATH="$STUBS:/usr/bin:/bin:/usr/sbin:/sbin" TERM=dumb HOME="$H" \
        REPO_ROOT="$REPO_ROOT" FIXTURE_LOG="$LOG" \
        KATANA_NONINTERACTIVE=1 KATANA_ALLOW_DESTRUCTIVE="${ALLOW:-}" \
        PROBE_CONFIRM_YES="${YES:-0}" \
        FIXTURE_GIT_CLONE_FAIL="${FIXTURE_GIT_CLONE_FAIL:-}" \
        FIXTURE_GIT_PULL_FAIL="${FIXTURE_GIT_PULL_FAIL:-}" \
        FIXTURE_SYSTEMCTL_FAIL="${FIXTURE_SYSTEMCTL_FAIL:-}" \
        FIXTURE_BDS_BROKEN="${FIXTURE_BDS_BROKEN:-}" \
        bash "$RUNNER" "$@" > "$OUT" 2>&1 < /dev/null
    RC="$(sed -n 's/^RC=\([0-9]*\)$/\1/p' "$OUT" | tail -1)"
    [[ -n "$RC" ]] || RC=99
}
show_out() { sed 's/^/        /' "$OUT" | tail -12; }
log_has()  { grep -qF -- "$1" "$LOG"; }
log_lacks() { ! grep -qF -- "$1" "$LOG"; }
link_is()  { [[ -L "$1" && "$(readlink "$1")" == "$2" ]]; }

echo ""
echo "═══ ENGINE INSTALL (Kalico / RatOS) ═══"

new_home kalico-fresh; seed_plain_klipper
run do_install_kalico
check "kalico install: returns 0" test "$RC" -eq 0 || show_out
check "kalico install: clones KalicoCrew/kalico into ~/kalico_repo" \
    log_has "git clone https://github.com/KalicoCrew/kalico.git $H/kalico_repo"
check "kalico install: creates its own ~/kalico_env" test -x "$H/kalico_env/bin/python"
check "kalico install: pip runs in kalico_env with kalico's requirements" \
    log_has "python $H/kalico_env/bin/python -m pip install -r $H/kalico_repo/scripts/klippy-requirements.txt"
check "kalico install: the active ~/klippy-env is never used" log_lacks "$H/klippy-env/bin/python"
check "kalico install: ~/klipper stays the real plain checkout" test -d "$H/klipper" -a ! -L "$H/klipper"
check "kalico install: the result is what switch_core accepts as installed" \
    test -f "$H/kalico_repo/klippy/klippy.py" -a -x "$H/kalico_env/bin/python"

new_home kalico-update; seed_plain_klipper
mkdir -p "$H/kalico_repo/.git" "$H/kalico_repo/klippy" "$H/kalico_repo/scripts"
: > "$H/kalico_repo/klippy/klippy.py"; : > "$H/kalico_repo/scripts/klippy-requirements.txt"
run do_install_kalico
check "kalico re-run: fast-forwards the existing checkout instead of re-cloning" \
    log_has "git -C $H/kalico_repo pull --ff-only"
check "kalico re-run: no clone" log_lacks "git clone"

new_home kalico-clone-fails; seed_plain_klipper
FIXTURE_GIT_CLONE_FAIL=1 run do_install_kalico
check "kalico clone failure: non-zero status" test "$RC" -ne 0
check "kalico clone failure: no virtualenv created" test ! -e "$H/kalico_env"
check "kalico clone failure: no success message" bash -c "! grep -q 'installed (' '$OUT'"

new_home kalico-legacy; seed_plain_klipper
mkdir -p "$H/kalico/.git"; echo "old" > "$H/kalico/MARKER"
run do_install_kalico
check "legacy ~/kalico: left untouched" test -f "$H/kalico/MARKER"
check "legacy ~/kalico: operator is told about it" grep -q "older Kalico checkout at ~/kalico" "$OUT"

new_home ratos; seed_plain_klipper
run do_install_ratos
check "ratos install: clones into ~/ratos_repo with its own ~/ratos_env" \
    test -f "$H/ratos_repo/klippy/klippy.py" -a -x "$H/ratos_env/bin/python"

echo ""
echo "═══ ENGINE SWITCH ═══"

new_home switch; seed_plain_klipper
run do_install_kalico
: > "$LOG"
ALLOW=overwrite run switch_core kalico
check "switch to kalico: returns 0" test "$RC" -eq 0 || show_out
check "switch to kalico: MCU firmware rebuild/flash notice shown, no flash run" \
    bash -c "grep -q \"must run firmware built from the 'kalico' source tree\" '$OUT' && ! grep -qE 'make flash|flashtool|dfu-util' '$LOG'"
check "switch to kalico: ~/klipper -> kalico_repo" link_is "$H/klipper" "$H/kalico_repo"
check "switch to kalico: ~/klippy-env -> kalico_env" link_is "$H/klippy-env" "$H/kalico_env"
check "switch to kalico: plain checkout adopted as klipper_repo, content intact" \
    grep -q "local klipper change" "$H/klipper_repo/MARKER"
check "switch to kalico: plain env adopted as klipper_env, content intact" test -f "$H/klipper_env/MARKER"
check "switch to kalico: stop happens before start" \
    bash -c "grep -n systemctl '$LOG' | tr '\n' ' ' | grep -q 'stop klipper.*start klipper'"
: > "$LOG"
ALLOW=overwrite run switch_core klipper
check "switch back to klipper: returns 0" test "$RC" -eq 0 || show_out
check "switch back to klipper: ~/klipper -> klipper_repo" link_is "$H/klipper" "$H/klipper_repo"
check "switch back to klipper: local change still reachable through ~/klipper" \
    grep -q "local klipper change" "$H/klipper/MARKER"
: > "$LOG"
ALLOW=overwrite run switch_core klipper
check "switch to the active engine: returns 0 without restarting Klipper" \
    bash -c "[ '$RC' -eq 0 ] && ! grep -q systemctl '$LOG'"

new_home switch-refused; seed_plain_klipper
run do_install_kalico; : > "$LOG"
run switch_core kalico
check "unattended switch without allow-list: refused" test "$RC" -ne 0
check "unattended switch without allow-list: refused at the confirmation gate" grep -q "REFUSED: 'overwrite'" "$OUT"
check "unattended switch without allow-list: nothing moved" test -d "$H/klipper" -a ! -L "$H/klipper" -a ! -e "$H/klipper_repo"
check "unattended switch without allow-list: Klipper not stopped" log_lacks "systemctl"

new_home switch-ambiguous; seed_plain_klipper
run do_install_kalico; mkdir -p "$H/klipper_repo"; : > "$LOG"
ALLOW=overwrite run switch_core kalico
check "ambiguous layout (real ~/klipper AND ~/klipper_repo): refused" test "$RC" -ne 0
check "ambiguous layout: nothing changed, Klipper not stopped" \
    bash -c "[ -d '$H/klipper' ] && [ ! -L '$H/klipper' ] && ! grep -q systemctl '$LOG'"

new_home switch-missing; seed_plain_klipper
ALLOW=overwrite run switch_core kalico
check "switch to an engine that is not installed: refused before any prompt" \
    bash -c "[ '$RC' -ne 0 ] && grep -q 'is not installed' '$OUT' && ! grep -q systemctl '$LOG'"

new_home switch-unknown; seed_plain_klipper
ALLOW=overwrite run switch_core marlin
check "unknown engine name: refused" test "$RC" -ne 0

new_home switch-stop-fails; seed_plain_klipper
run do_install_kalico; : > "$LOG"
FIXTURE_SYSTEMCTL_FAIL=stop ALLOW=overwrite run switch_core kalico
check "Klipper does not stop: refused, links unchanged" \
    bash -c "[ '$RC' -ne 0 ] && [ -d '$H/klipper' ] && [ ! -L '$H/klipper' ] && [ ! -e '$H/klipper_repo' ]"

echo ""
echo "═══ BEACON ═══"

new_home beacon; seed_plain_klipper
ALLOW=flash run install_beacon
check "beacon: returns 0" test "$RC" -eq 0 || show_out
check "beacon: clones beacon3d/beacon_klipper into ~/beacon_klipper" \
    log_has "git clone https://github.com/beacon3d/beacon_klipper.git $H/beacon_klipper"
check "beacon: runs the upstream install script" log_has "beacon-install"
check "beacon: update manager entry points at the live repository" \
    grep -q "origin: https://github.com/beacon3d/beacon_klipper.git" "$H/printer_data/config/moonraker.conf"
: > "$LOG"
ALLOW=uninstall run remove_beacon
check "beacon remove: returns 0" test "$RC" -eq 0 || show_out
check "beacon remove: link and checkout gone" test ! -e "$H/klipper/klippy/extras/beacon.py" -a ! -L "$H/klipper/klippy/extras/beacon.py" -a ! -e "$H/beacon_klipper"
check "beacon remove: exclude entry dropped" bash -c "! grep -q beacon.py '$H/klipper/.git/info/exclude'"
check "beacon remove: the Klipper checkout itself is intact" test -f "$H/klipper/MARKER"

new_home beacon-stale-entry; seed_plain_klipper
printf '[server]\nhost: 0.0.0.0\n\n[update_manager Beacon]\ntype: git_repo\npath: ~/beacon\norigin: https://github.com/beacon3d/BeaconKlipper.git\n' \
    > "$H/printer_data/config/moonraker.conf"
cp "$H/printer_data/config/moonraker.conf" "$WORKROOT/moonraker.orig"
ALLOW=flash run install_beacon
check "beacon over an old [update_manager Beacon]: operator told exactly what to change" \
    bash -c "[ '$RC' -eq 0 ] && grep -q 'points at an older installation' '$OUT' && grep -q 'origin: https://github.com/beacon3d/beacon_klipper.git' '$OUT'"
check "beacon over an old [update_manager Beacon]: moonraker.conf not rewritten" \
    cmp -s "$H/printer_data/config/moonraker.conf" "$WORKROOT/moonraker.orig"

new_home beacon-gate; seed_plain_klipper
run install_beacon
check "beacon without 'flash' allowed: refused before cloning (installer updates probe firmware)" \
    bash -c "[ '$RC' -ne 0 ] && ! grep -q 'git clone' '$LOG'"

check "no module still references the removed BeaconKlipper repository" \
    bash -c "! grep -rq 'beacon3d/BeaconKlipper.git' '$REPO_ROOT/modules' '$REPO_ROOT/core'"

echo ""
echo "═══ CARTOGRAPHER ═══"

new_home carto; seed_plain_klipper
run install_cartographer
check "cartographer: returns 0" test "$RC" -eq 0 || show_out
check "cartographer: clones the official plugin repository" \
    log_has "git clone https://github.com/Cartographer3D/cartographer3d-plugin.git $H/cartographer3d-plugin"
check "cartographer: runs scripts/install.sh against ~/klipper and ~/klippy-env" \
    log_has "carto-install --klipper $H/klipper --klippy-env $H/klippy-env"
: > "$LOG"
ALLOW=uninstall run remove_cartographer
check "cartographer remove: runs the plugin uninstaller and removes the checkout" \
    bash -c "[ '$RC' -eq 0 ] && grep -qF 'carto-install --uninstall' '$LOG' && [ ! -e '$H/cartographer3d-plugin' ]"

new_home carto-legacy; seed_plain_klipper
mkdir -p "$H/cartographer-klipper/.git"; : > "$H/cartographer-klipper/scanner.py"
ln -s "$H/cartographer-klipper/scanner.py" "$H/klipper/klippy/extras/scanner.py"
run install_cartographer
check "cartographer over a legacy install, not allowed: refused before cloning" \
    bash -c "[ '$RC' -ne 0 ] && ! grep -q 'git clone' '$LOG'"
ALLOW=reinstall run install_cartographer
check "cartographer over a legacy install, allowed: installs and points at the old checkout" \
    bash -c "[ '$RC' -eq 0 ] && grep -q 'cartographer-klipper is no longer used' '$OUT'"

echo ""
echo "═══ BED DISTANCE SENSOR ═══"

new_home bds; seed_plain_klipper
printf '[printer]\nkinematics: corexy\n' > "$H/printer_data/config/printer.cfg"
cp "$H/printer_data/config/printer.cfg" "$WORKROOT/bds-printer.cfg.orig"
cp "$H/klipper/src/Makefile" "$WORKROOT/bds-Makefile.orig"
YES=1 run install_bed_distance_sensor
check "bdsensor: returns 0" test "$RC" -eq 0 || show_out
check "bdsensor: Klippy module linked" test -L "$H/klipper/klippy/extras/BDsensor.py"
check "bdsensor: firmware source linked and added to src/Makefile" \
    bash -c "[ -L '$H/klipper/src/BD_sensor.c' ] && grep -q '^src-y += BD_sensor.c' '$H/klipper/src/Makefile'"
check "bdsensor: printer.cfg is byte-identical" cmp -s "$H/printer_data/config/printer.cfg" "$WORKROOT/bds-printer.cfg.orig"
check "bdsensor: no printer.cfg backup written" bash -c "! ls '$H/printer_data/config/' | grep -q 'printer.cfg.'"
check "bdsensor: operator is told to rebuild and flash the MCU firmware" grep -q "Rebuild and flash the MCU firmware" "$OUT"
: > "$LOG"
ALLOW=uninstall run remove_bed_distance_sensor
check "bdsensor remove: returns 0" test "$RC" -eq 0 || show_out
check "bdsensor remove: links gone, src/Makefile back to its original content" \
    bash -c "[ ! -L '$H/klipper/klippy/extras/BDsensor.py' ] && [ ! -L '$H/klipper/src/BD_sensor.c' ] && cmp -s '$H/klipper/src/Makefile' '$WORKROOT/bds-Makefile.orig'"
check "bdsensor remove: printer.cfg still byte-identical" cmp -s "$H/printer_data/config/printer.cfg" "$WORKROOT/bds-printer.cfg.orig"

new_home bds-inactive-engine; seed_plain_klipper
cp "$H/klipper/src/Makefile" "$WORKROOT/bds-inactive-Makefile.orig"
YES=1 run install_bed_distance_sensor
run do_install_kalico
ALLOW=overwrite run switch_core kalico
ALLOW=uninstall run remove_bed_distance_sensor
check "bdsensor removed while Kalico is active: the kept klipper_repo is cleaned too" \
    bash -c "[ '$RC' -eq 0 ] && [ ! -L '$H/klipper_repo/src/BD_sensor.c' ] && [ ! -L '$H/klipper_repo/klippy/extras/BDsensor.py' ] && cmp -s '$H/klipper_repo/src/Makefile' '$WORKROOT/bds-inactive-Makefile.orig'"

new_home bds-broken; seed_plain_klipper
printf '[printer]\nkinematics: corexy\n' > "$H/printer_data/config/printer.cfg"
FIXTURE_BDS_BROKEN=1 YES=1 run install_bed_distance_sensor
check "bdsensor, upstream script does nothing but exits 0: reported as failure" \
    bash -c "[ '$RC' -ne 0 ] && grep -q 'did not complete' '$OUT'"

new_home bds-declined; seed_plain_klipper
printf '[printer]\nkinematics: corexy\n' > "$H/printer_data/config/printer.cfg"
cp "$H/printer_data/config/printer.cfg" "$WORKROOT/bds2.orig"
run install_bed_distance_sensor
check "bdsensor declined (unattended default 'no'): non-zero, nothing cloned, printer.cfg untouched" \
    bash -c "[ '$RC' -ne 0 ] && ! grep -q 'git clone' '$LOG' && cmp -s '$H/printer_data/config/printer.cfg' '$WORKROOT/bds2.orig'"

new_home bds-legacy-include; seed_plain_klipper
printf '[printer]\nkinematics: corexy\n\n# --- Bed Distance Sensor ---\n[include bed_distance_sensor/*.cfg]\n' > "$H/printer_data/config/printer.cfg"
cp "$H/printer_data/config/printer.cfg" "$WORKROOT/bds3.orig"
YES=1 run install_bed_distance_sensor
check "bdsensor with the include an older KATANA added: warned, printer.cfg still untouched" \
    bash -c "grep -q 'from an older KATANA' '$OUT' && cmp -s '$H/printer_data/config/printer.cfg' '$WORKROOT/bds3.orig'"

echo ""
echo "═══ SHAKE&TUNE HINT ═══"
check "shaketune hint names the [shaketune] section instead of AXES_MAP_CALIBRATION" \
    bash -c "grep -q '\[shaketune\] section' '$REPO_ROOT/modules/extras/tuning.sh' && ! grep -q \"Initialize with 'AXES_MAP_CALIBRATION'\" '$REPO_ROOT/modules/extras/tuning.sh'"

echo ""
echo "  Bestanden: ${GREEN}${PASS}${NC}  |  Fehlgeschlagen: ${RED}${FAIL}${NC}"
[ "$FAIL" -eq 0 ]
