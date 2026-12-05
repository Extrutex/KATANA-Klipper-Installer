#!/usr/bin/env bash
# ==============================================================================
# KATANA - NEXUS A.Z.M. module behaviour tests
# ------------------------------------------------------------------------------
# Runs the real install/remove functions of modules/extras/nexus_azm.sh against
# sample printer.cfg files. Every case runs with HOME pointing at a fresh
# mktemp directory; nothing outside it is read or written, no printer and no
# real ~/printer_data is touched. Menu prompts are answered via stdin.
# Klipper's service state is stubbed (_nexus_klipper_active_units), sudo and
# systemctl are never called. The suite is nounset-clean: test_modules.sh runs
# it a second time under "bash -u".
#
# Exit 0 = all green, exit 1 = at least one failure.
# ==============================================================================

# Assertions are passed to check() as single-quoted strings and eval'd at check
# time, so SC2016 (no expansion in single quotes) and SC2034 (variables used
# only inside those strings) are false positives here. ls is used on fixed,
# test-controlled names only (SC2012).
# shellcheck disable=SC2016,SC2034,SC2012
# shellcheck source-path=SCRIPTDIR

set -o pipefail

KATANA_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)" || exit 1
export CONFIGS_DIR="$KATANA_ROOT/configs"
PAYLOAD="$CONFIGS_DIR/nexus_azm/nexus_azm.cfg"
REAL_HOME="$HOME"

PASS=0
FAIL=0
pass() { echo "  [PASS] $1"; PASS=$((PASS + 1)); }
fail() { echo "  [FAIL] $1"; FAIL=$((FAIL + 1)); }
check() { if eval "$2"; then pass "$1"; else fail "$1"; fi; }

ROOT=$(mktemp -d "${TMPDIR:-/tmp}/katana_nexus_test.XXXXXX") || exit 1
# NEXUS restores EXIT traps inside the piped installer. Only the parent owns ROOT.
trap 'if (( BASH_SUBSHELL == 0 )); then rm -rf "$ROOT"; fi' EXIT

# shellcheck source=../core/logging.sh
source "$KATANA_ROOT/core/logging.sh" || exit 1
# shellcheck source=../core/interaction.sh
source "$KATANA_ROOT/core/interaction.sh" || exit 1
# The cases below play the operator by piping answers into stdin. The prompt
# primitives only read when a human is present (a TTY), so that presence is
# asserted here explicitly. The unattended behaviour of the same functions is
# covered by tests/test_interaction_sweep.sh.
katana_is_interactive() { true; }
# shellcheck source=../modules/extras/nexus_azm.sh
source "$KATANA_ROOT/modules/extras/nexus_azm.sh" || exit 1
draw_header() { :; }
C_YELLOW=""; C_NEON=""; NC=""

# Klipper service stubs. STUB_KLIPPER_UNITS lists the "active" units;
# STUB_KLIPPER_UNKNOWN=1 simulates a host without systemd.
STUB_KLIPPER_UNITS=""
STUB_KLIPPER_UNKNOWN=0
_nexus_klipper_active_units() {
    [ "$STUB_KLIPPER_UNKNOWN" -eq 1 ] && return 1
    [ -n "$STUB_KLIPPER_UNITS" ] && printf '%s\n' "$STUB_KLIPPER_UNITS"
    return 0
}
# Running klippy.py processes (ps is never called for real): one command
# line per line in STUB_KLIPPY_PROCS.
STUB_KLIPPY_PROCS=""
_nexus_klippy_processes() { [ -n "$STUB_KLIPPY_PROCS" ] && printf '%s\n' "$STUB_KLIPPY_PROCS"; return 0; }
# STUB_KLIPPER_OWNER names the unit that runs this sandbox's printer.cfg;
# units listed in STUB_KLIPPER_UNKNOWN_CFG have no determinable config; every
# other unit runs another printer's config.
STUB_KLIPPER_OWNER="klipper.service"
STUB_KLIPPER_UNKNOWN_CFG=""
_nexus_unit_config() {
    case " $STUB_KLIPPER_UNKNOWN_CFG " in *" $1 "*) return 0 ;; esac
    if [ "$1" = "$STUB_KLIPPER_OWNER" ]; then
        printf '%s\n' "$HOME/printer_data/config/printer.cfg"
    else
        # Another printer's config: an existing, different file.
        mkdir -p "$ROOT/other/$1" && : > "$ROOT/other/$1/printer.cfg"
        printf '%s\n' "$ROOT/other/$1/printer.cfg"
    fi
}
# Stopping removes exactly the named units from the active list.
_nexus_stop_klipper_units() {
    local u
    printf '%s\n' "$*" >> "$HOME/stopped.log"
    for u in "$@"; do
        STUB_KLIPPER_UNITS="$(printf '%s\n' "$STUB_KLIPPER_UNITS" | grep -Fxv -- "$u" || true)"
    done
    return 0
}

[ -f "$PAYLOAD" ] || { echo "payload missing: $PAYLOAD"; exit 1; }

# Fresh sandbox per case: fake HOME, config dir, log file.
new_sandbox() {
    HOME=$(mktemp -d "$ROOT/home.XXXXXX") || exit 1
    case "$HOME" in "$ROOT"/*) ;; *) echo "sandbox escape: $HOME"; exit 1 ;; esac
    [ "$HOME" != "$REAL_HOME" ] || exit 1
    export HOME
    LOG_FILE="$HOME/katana.log"
    CFG="$HOME/printer_data/config"
    PCFG="$CFG/printer.cfg"
    mkdir -p "$CFG" || exit 1
}

write_cfg_body() {
    cat > "$PCFG" <<'EOF'
[mcu]
serial: /dev/serial/by-id/usb-Klipper_stm32-if00

[printer]
kinematics: corexy

[exclude_object]

[bed_mesh]
mesh_min: 10, 10
mesh_max: 290, 290

[probe]
pin: EBB:gpio6
# notes about nexus_azm/ tuning stay untouched
#[include nexus_azm/*.cfg]
EOF
}

write_autosave_tail() {
    cat >> "$PCFG" <<'EOF'

#*# <---------------------- SAVE_CONFIG ---------------------->
#*# DO NOT EDIT THIS BLOCK OR BELOW. The contents are auto-generated.
#*#
#*# [probe]
#*# z_offset = -0.725
#*#
#*# [bed_mesh default]
#*# version = 1
#*# points =
#*# 	0.012500, -0.002500
#*# 	0.007500, 0.000000
EOF
}

# Tail of FILE from its first "#*#" line.
autosave_tail() { tail -n "+$(_nexus_autosave_line "$1")" "$1"; }
include_count() { _nexus_survey "$1" | awk '{ print $1 + $2 }'; }
ref_count() { _nexus_survey "$1" | awk '{ print $3 }'; }
include_position() {
    _nexus_survey "$1" | awk '{ print ($1 && $2) ? "both" : ($2 ? "after" : ($1 ? "before" : "none")) }'
}
mode_of() { ls -ld "$1" | cut -c1-10; }
no_leftovers() { [ -z "$(find "$CFG" -name '.*.katana.*' -print)" ] && [ ! -e "$CFG/$NEXUS_LOCK_NAME" ]; }

# Answers default to "y" for the first prompt and Enter for the rest; RC holds
# the exit status of the last call.
RC=0
do_install() { RC=0; printf '%b' "${1-y\n\n}" | do_install_nexus > "$HOME/out.log" 2>&1 || RC=$?; }
do_remove()  { RC=0; printf '%b' "${1-y\n\n}" | do_remove_nexus  > "$HOME/out.log" 2>&1 || RC=$?; }
do_compat()  { RC=0; printf '%b' "${1-y\n\n}" | do_toggle_kamp_compat > "$HOME/out.log" 2>&1 || RC=$?; }

# ------------------------------------------------------------------------------
echo ""
echo "=== (a) install: SAVE_CONFIG tail stays last and byte-identical ==="
new_sandbox
write_cfg_body
write_autosave_tail
cp "$PCFG" "$ROOT/orig_a"
do_install
check "include added exactly once" '[ "$(include_count "$PCFG")" -eq 1 ]'
inc_line=$(_nexus_lines_of "$PCFG" managed | cut -d: -f1)
save_line=$(_nexus_autosave_line "$PCFG")
check "include sits before the SAVE_CONFIG header" '[ "$inc_line" -lt "$save_line" ]'
check "SAVE_CONFIG tail byte-identical (incl. z_offset)" \
    'cmp -s <(autosave_tail "$ROOT/orig_a") <(autosave_tail "$PCFG")'
check "no regular line after the header" \
    '[ -z "$(tail -n "+$save_line" "$PCFG" | grep -v "^#\*#")" ]'
check "content before the insertion unchanged" \
    'cmp -s <(head -n "$((inc_line - 3))" "$ROOT/orig_a") <(head -n "$((inc_line - 3))" "$PCFG")'
check "payload deployed byte-identical" 'cmp -s "$PAYLOAD" "$CFG/nexus_azm/nexus_azm.cfg"'
check "backup of printer.cfg equals the original" 'cmp -s "$ROOT/orig_a" "$PCFG.bak.nexusazm"'
check "no temp files left" 'no_leftovers'

# ------------------------------------------------------------------------------
echo ""
echo "=== (b) install: no tail -> appended ==="
new_sandbox
write_cfg_body
cp "$PCFG" "$ROOT/orig_b"
do_install
check "original content is an unchanged prefix" \
    'cmp -s "$ROOT/orig_b" <(head -n "$(wc -l < "$ROOT/orig_b")" "$PCFG")'
check "last line is the include" '[ "$(tail -n 1 "$PCFG")" = "[include nexus_azm/*.cfg]" ]'
check "marker precedes the include" '[ "$(tail -n 2 "$PCFG" | head -n 1)" = "$NEXUS_MARKER" ]'

new_sandbox
printf '[printer]\nkinematics: corexy' > "$PCFG"
do_install
check "unterminated last line is not glued to the include" \
    '[ "$(sed -n 2p "$PCFG")" = "kinematics: corexy" ] && [ "$(include_count "$PCFG")" -eq 1 ]'

# ------------------------------------------------------------------------------
echo ""
echo "=== (c) reinstall keeps a backup of the user's config ==="
new_sandbox
write_cfg_body
write_autosave_tail
do_install
printf '\n# machine-specific: brush_x = 123\n' >> "$CFG/nexus_azm/nexus_azm.cfg"
cp "$CFG/nexus_azm/nexus_azm.cfg" "$ROOT/edited_c"
chmod 640 "$CFG/nexus_azm/nexus_azm.cfg"
cp "$PCFG" "$ROOT/pcfg_c"
do_install 'y\ny\n\n'
bak=$(find "$CFG/$NEXUS_BACKUP_SUBDIR" -name 'nexus_azm.cfg.bak' 2>/dev/null | head -n 1)
check "backup of the edited file exists" '[ -n "$bak" ] && cmp -s "$ROOT/edited_c" "$bak"'
check "backup is outside nexus_azm/ and not *.cfg" \
    '[ "$(cd "$CFG" && ls nexus_azm/*.cfg)" = "nexus_azm/nexus_azm.cfg" ]'
check "active file is the fresh payload" 'cmp -s "$PAYLOAD" "$CFG/nexus_azm/nexus_azm.cfg"'
check "active file keeps its mode" '[ "$(mode_of "$CFG/nexus_azm/nexus_azm.cfg")" = "-rw-r-----" ]'
check "user told about the backup" 'grep -q "Backup: $CFG/$NEXUS_BACKUP_SUBDIR" "$HOME/out.log"'
check "printer.cfg untouched on reinstall" 'cmp -s "$ROOT/pcfg_c" "$PCFG"'
check "no staging files left" 'no_leftovers'
do_install
check "identical reinstall creates no second backup" \
    '[ "$(find "$CFG/$NEXUS_BACKUP_SUBDIR" -name "*.bak" | wc -l | tr -d " ")" -eq 1 ]'

new_sandbox
write_cfg_body
do_install
printf '# edited\n' >> "$CFG/nexus_azm/nexus_azm.cfg"
cp "$CFG/nexus_azm/nexus_azm.cfg" "$ROOT/edited_c2"
saved_dir="$CONFIGS_DIR"
CONFIGS_DIR="$ROOT/no_such_payload"
do_install
CONFIGS_DIR="$saved_dir"
check "missing payload: active file untouched" 'cmp -s "$ROOT/edited_c2" "$CFG/nexus_azm/nexus_azm.cfg"'

# ------------------------------------------------------------------------------
echo ""
echo "=== (d) removal: wildcard and explicit includes ==="
new_sandbox
write_cfg_body
write_autosave_tail
do_install
cp "$PCFG" "$ROOT/orig_d1"
do_remove
check "wildcard: include removed" '[ "$(include_count "$PCFG")" -eq 0 ]'
check "wildcard: marker removed" '! grep -qF "$NEXUS_MARKER" "$PCFG"'
check "wildcard: tail byte-identical" 'cmp -s <(autosave_tail "$ROOT/orig_d1") <(autosave_tail "$PCFG")'
check "wildcard: user comments kept" \
    'grep -qx "# notes about nexus_azm/ tuning stay untouched" "$PCFG" && grep -qxF "#[include nexus_azm/*.cfg]" "$PCFG"'
check "wildcard: directory removed" '[ ! -d "$CFG/nexus_azm" ]'
check "wildcard: no temp files left" 'no_leftovers'

new_sandbox
write_cfg_body
{
    echo "[include nexus_azm/nexus_azm.cfg]"
    echo "[include  ./nexus_azm/nexus_kamp_compat.cfg ]  # migration"
    echo "[include nexus_azm_notes.cfg]"
} >> "$PCFG"
write_autosave_tail
mkdir -p "$CFG/nexus_azm" && cp "$PAYLOAD" "$CFG/nexus_azm/"
cp "$PCFG" "$ROOT/orig_d2"
do_remove
check "explicit/relative includes removed" '[ "$(include_count "$PCFG")" -eq 0 ]'
check "unrelated include kept" 'grep -qxF "[include nexus_azm_notes.cfg]" "$PCFG"'
check "explicit: exactly 2 lines removed" \
    '[ $(( $(wc -l < "$ROOT/orig_d2") - $(wc -l < "$PCFG") )) -eq 2 ]'
check "explicit: tail byte-identical" 'cmp -s <(autosave_tail "$ROOT/orig_d2") <(autosave_tail "$PCFG")'
check "explicit: directory removed" '[ ! -d "$CFG/nexus_azm" ]'

new_sandbox
write_cfg_body
do_install
printf '[include nexus_azm/nexus_azm.cfg]\n' > "$CFG/macros.cfg"
printf '[include nexus_azm/*.cfg]\n' > "$CFG/printer-20261017_120000.cfg"
cp "$PCFG" "$ROOT/orig_d3"
do_remove
check "reference in another file: removal aborted" '[ -d "$CFG/nexus_azm" ]'
check "reference in another file: printer.cfg unchanged" 'cmp -s "$ROOT/orig_d3" "$PCFG"'
check "reference in another file: reported" 'grep -q "macros.cfg" "$HOME/out.log"'
check "Klipper SAVE_CONFIG backup does not block" '! grep -q "printer-20261017_120000.cfg" "$HOME/out.log"'
rm -f "$CFG/macros.cfg"
do_remove
check "after manual cleanup: removal succeeds" '[ ! -d "$CFG/nexus_azm" ] && [ "$(include_count "$PCFG")" -eq 0 ]'

# ------------------------------------------------------------------------------
echo ""
echo "=== (e) concurrent change between read and replace ==="
new_sandbox
write_cfg_body
write_autosave_tail
do_install
cp "$PCFG" "$ROOT/orig_e"

# Wrap the renderers so printer.cfg changes after it was read and before the
# replacement - the window a concurrent SAVE_CONFIG would hit. The module calls
# renderers by name (indirectly), hence SC2329.
eval "_orig_render_strip() $(declare -f _nexus_render_strip | sed 1d)"
eval "_orig_render_insert() $(declare -f _nexus_render_insert | sed 1d)"
_nexus_render_strip() {
    _orig_render_strip "$@" || return 1
    printf '#*# concurrent SAVE_CONFIG write\n' >> "$PCFG"
}
# shellcheck disable=SC2329
_nexus_render_insert() {
    _orig_render_insert "$@" || return 1
    printf '#*# concurrent SAVE_CONFIG write\n' >> "$PCFG"
}

do_remove
check "remove: aborted, directory kept" '[ -d "$CFG/nexus_azm" ]'
check "remove: file = original + concurrent write" \
    'cmp -s <(cat "$ROOT/orig_e"; printf "#*# concurrent SAVE_CONFIG write\n") "$PCFG"'
check "remove: reported" 'grep -q "changed while KATANA was editing" "$HOME/out.log"'
check "remove: no temp files left" 'no_leftovers'

new_sandbox
write_cfg_body
cp "$PCFG" "$ROOT/orig_e2"
do_install
check "install: printer.cfg = original + concurrent write" \
    'cmp -s <(cat "$ROOT/orig_e2"; printf "#*# concurrent SAVE_CONFIG write\n") "$PCFG"'
check "install: no include written" '[ "$(include_count "$PCFG")" -eq 0 ]'
check "install: no temp files left" 'no_leftovers'

eval "_nexus_render_strip() $(declare -f _orig_render_strip | sed 1d)"
eval "_nexus_render_insert() $(declare -f _orig_render_insert | sed 1d)"

# ------------------------------------------------------------------------------
echo ""
echo "=== (f) printer.cfg mode is preserved, symlinks are refused ==="
new_sandbox
write_cfg_body
write_autosave_tail
chmod 640 "$PCFG"
ino_before=$(ls -i "$PCFG" | awk '{print $1}')
do_install
check "install keeps mode 640" '[ "$(mode_of "$PCFG")" = "-rw-r-----" ]'
check "install replaced the file atomically (new inode)" \
    '[ "$(ls -i "$PCFG" | awk "{print \$1}")" != "$ino_before" ]'
chmod 600 "$PCFG"
do_remove
check "remove keeps mode 600" '[ "$(mode_of "$PCFG")" = "-rw-------" ]'

new_sandbox
write_cfg_body
mv "$PCFG" "$CFG/real.cfg" && ln -s real.cfg "$PCFG"
cp "$CFG/real.cfg" "$ROOT/orig_f"
do_install
check "symlinked printer.cfg: install refused" '[ -L "$PCFG" ] && cmp -s "$ROOT/orig_f" "$CFG/real.cfg" && [ ! -d "$CFG/nexus_azm" ]'

# ------------------------------------------------------------------------------
echo ""
echo "=== (g) legacy layout: include appended below SAVE_CONFIG by older KATANA ==="
write_legacy() {
    write_cfg_body
    write_autosave_tail
    printf '\n%s\n[include nexus_azm/*.cfg]\n' "$NEXUS_MARKER" >> "$PCFG"
    mkdir -p "$CFG/nexus_azm" && cp "$PAYLOAD" "$CFG/nexus_azm/"
}
autosave_data() { grep '^#\*#' "$1"; }
regular_after_header() { tail -n "+$(_nexus_autosave_line "$1")" "$1" | grep -v '^#\*#' | grep -v '^[[:space:]]*$'; }

new_sandbox
write_legacy
cp "$PCFG" "$ROOT/orig_g"
check "fixture reproduces the broken layout" '[ "$(include_position "$PCFG")" = "after" ]'
do_install
check "install: include moved in front of the header" '[ "$(include_position "$PCFG")" = "before" ]'
check "install: exactly one include and one marker" \
    '[ "$(include_count "$PCFG")" -eq 1 ] && [ "$(grep -cF "$NEXUS_MARKER" "$PCFG")" -eq 1 ]'
check "install: autosave data identical" 'cmp -s <(autosave_data "$ROOT/orig_g") <(autosave_data "$PCFG")'
check "install: no regular line after the header" '[ -z "$(regular_after_header "$PCFG")" ]'
check "install: repair reported" 'grep -q "below the SAVE_CONFIG block" "$HOME/out.log"'

new_sandbox
write_legacy
cp "$PCFG" "$ROOT/orig_g2"
do_remove
check "remove: include below the header removed" '[ "$(include_count "$PCFG")" -eq 0 ] && ! grep -qF "$NEXUS_MARKER" "$PCFG"'
check "remove: autosave data identical" 'cmp -s <(autosave_data "$ROOT/orig_g2") <(autosave_data "$PCFG")'
check "remove: no regular line after the header" '[ -z "$(regular_after_header "$PCFG")" ]'
check "remove: directory removed" '[ ! -d "$CFG/nexus_azm" ]'

new_sandbox
write_legacy
awk -v n="$(_nexus_autosave_line "$PCFG")" 'NR == n { print "[include nexus_azm/nexus_azm.cfg]" } { print }' "$PCFG" > "$ROOT/both_g" &&
    cat "$ROOT/both_g" > "$PCFG"
cp "$PCFG" "$ROOT/orig_g3"
do_install
check "include above AND below: install refuses, file unchanged" \
    '[ "$(include_position "$PCFG")" = "both" ] && cmp -s "$ROOT/orig_g3" "$PCFG"'

# ------------------------------------------------------------------------------
echo ""
echo "=== (h) reinstall over an edited config: kept active, new version beside it ==="
VERSION=$(_nexus_payload_version "$PAYLOAD")
new_sandbox
write_cfg_body
write_autosave_tail
do_install
printf '\n# machine-specific: brush_x = 123\n' >> "$CFG/nexus_azm/nexus_azm.cfg"
cp "$CFG/nexus_azm/nexus_azm.cfg" "$ROOT/edited_h"
cp "$PCFG" "$ROOT/pcfg_h"
do_install
check "default: edited file stays active" 'cmp -s "$ROOT/edited_h" "$CFG/nexus_azm/nexus_azm.cfg"'
check "default: payload written as nexus_azm.cfg.v$VERSION.new" \
    'cmp -s "$PAYLOAD" "$CFG/nexus_azm/nexus_azm.cfg.v$VERSION.new"'
check "default: .new is not matched by the *.cfg include" \
    '[ "$(cd "$CFG" && ls nexus_azm/*.cfg)" = "nexus_azm/nexus_azm.cfg" ]'
check "default: no backup needed, none made" '[ ! -d "$CFG/$NEXUS_BACKUP_SUBDIR" ]'
check "default: merge instructions shown" \
    'grep -q "kept active - NOT replaced" "$HOME/out.log" && grep -q "_NEXUS_AZM_CONF" "$HOME/out.log"'
check "default: printer.cfg untouched, exit 0" 'cmp -s "$ROOT/pcfg_h" "$PCFG" && [ "$RC" -eq 0 ]'
check "default: no temp files or lock left" 'no_leftovers'
do_install 'y\nn\n\n'
check "explicit 'n': still kept" 'cmp -s "$ROOT/edited_h" "$CFG/nexus_azm/nexus_azm.cfg"'
do_install 'y\ny\n\n'
check "explicit 'y': replaced, timestamped backup kept" \
    'cmp -s "$PAYLOAD" "$CFG/nexus_azm/nexus_azm.cfg" && cmp -s "$ROOT/edited_h" "$(find "$CFG/$NEXUS_BACKUP_SUBDIR" -name nexus_azm.cfg.bak | head -n 1)"'

# ------------------------------------------------------------------------------
echo ""
echo "=== (h2) reinstall over an edited .new file: backed up, never silently overwritten ==="
new_sandbox
write_cfg_body
write_autosave_tail
do_install
printf '\n# machine-specific: brush_x = 123\n' >> "$CFG/nexus_azm/nexus_azm.cfg"
NEWF="$CFG/nexus_azm/nexus_azm.cfg.v$VERSION.new"
do_install
check "setup: first reinstall wrote the .new file, no backup yet" \
    'cmp -s "$PAYLOAD" "$NEWF" && [ ! -d "$CFG/$NEXUS_BACKUP_SUBDIR" ]'
# The user follows the printed instructions and merges settings into .new.
printf '\n# merged by hand: brush_x = 123\n' >> "$NEWF"
cp "$NEWF" "$ROOT/merged_h2"
cp "$CFG/nexus_azm/nexus_azm.cfg" "$ROOT/active_h2"
do_install
check "edited .new: install ok (exit 0)" '[ "$RC" -eq 0 ]'
check "edited .new: exactly one verified backup of the merged file" \
    '[ "$(find "$CFG/$NEXUS_BACKUP_SUBDIR" -type f | wc -l | tr -d " ")" -eq 1 ] &&
     cmp -s "$ROOT/merged_h2" "$(find "$CFG/$NEXUS_BACKUP_SUBDIR" -name "nexus_azm.cfg.v$VERSION.new.bak")"'
check "edited .new: backup sits in a timestamped directory" \
    '[ -n "$(find "$CFG/$NEXUS_BACKUP_SUBDIR" -mindepth 1 -maxdepth 1 -type d -name "[0-9]*-[0-9]*.*")" ]'
check "edited .new: payload written to .new afterwards" 'cmp -s "$PAYLOAD" "$NEWF"'
check "edited .new: active config untouched" 'cmp -s "$ROOT/active_h2" "$CFG/nexus_azm/nexus_azm.cfg"'
check "edited .new: backup path reported, no 'replaced' claim" \
    'grep -q "backed up before it was overwritten" "$HOME/out.log" &&
     grep -qF "nexus_azm.cfg.v$VERSION.new.bak" "$HOME/out.log" &&
     ! grep -q "previous NEXUS config was replaced" "$HOME/out.log"'
check "edited .new: no temp files or lock left" 'no_leftovers'
do_install
check "unchanged .new on the next run: no second backup" \
    '[ "$RC" -eq 0 ] && [ "$(find "$CFG/$NEXUS_BACKUP_SUBDIR" -type f | wc -l | tr -d " ")" -eq 1 ] &&
     ! grep -q "backed up before it was overwritten" "$HOME/out.log"'
printf '\n# merged again\n' >> "$NEWF"
cp "$NEWF" "$ROOT/merged_h2b"
# A copy that fails mid-backup (disk full, I/O error): cp is stubbed for the
# .new backup only, so the verify-after-copy path is exercised. Invoked by
# _nexus_backup_file, which shellcheck cannot see from here (SC2329).
# shellcheck disable=SC2329
cp() {
    case "${*: -1}" in
        *.new.bak) command cp "$@" && printf 'truncated\n' > "${*: -1}" ;;
        *) command cp "$@" ;;
    esac
}
do_install
unset -f cp
check "backup unverifiable: refused (exit 1), edited .new kept" \
    '[ "$RC" -eq 1 ] && cmp -s "$ROOT/merged_h2b" "$NEWF" && grep -q "Backup of $NEWF failed - nothing deployed" "$HOME/out.log"'
check "backup unverifiable: active config untouched" 'cmp -s "$ROOT/active_h2" "$CFG/nexus_azm/nexus_azm.cfg"'
check "backup unverifiable: no temp files or lock left" 'no_leftovers'

# ------------------------------------------------------------------------------
echo ""
echo "=== (i) preflight runs before anything is written ==="
new_sandbox
do_install
check "missing printer.cfg: install refused (exit 1)" \
    '[ "$RC" -eq 1 ] && grep -q "printer.cfg not found" "$HOME/out.log"'
check "missing printer.cfg: nothing deployed" '[ ! -e "$CFG/nexus_azm" ] && [ ! -e "$PCFG" ]'
mkdir -p "$CFG/nexus_azm" && cp "$PAYLOAD" "$CFG/nexus_azm/"
do_remove
check "missing printer.cfg: removal refused, directory kept" '[ "$RC" -eq 1 ] && [ -d "$CFG/nexus_azm" ]'

new_sandbox
: > "$PCFG"
do_install
check "empty printer.cfg: install refused" \
    '[ "$RC" -eq 1 ] && grep -q "printer.cfg is empty" "$HOME/out.log" && [ ! -e "$CFG/nexus_azm" ] && [ ! -s "$PCFG" ]'

new_sandbox
write_cfg_body
printf 'not a directory\n' > "$CFG/$NEXUS_BACKUP_SUBDIR"
cp "$PCFG" "$ROOT/orig_i"
do_install
check "unusable backup path: refused before deploy" \
    '[ "$RC" -eq 1 ] && [ ! -e "$CFG/nexus_azm" ] && cmp -s "$ROOT/orig_i" "$PCFG"'

new_sandbox
write_cfg_body
echo "[include archive/nexus_azm/*.cfg]" >> "$PCFG"
cp "$PCFG" "$ROOT/orig_i2"
do_install
check "ambiguous include: install refused before deploy" \
    '[ "$RC" -eq 1 ] && [ ! -e "$CFG/nexus_azm" ] && cmp -s "$ROOT/orig_i2" "$PCFG" && grep -q "cannot interpret safely" "$HOME/out.log"'
check "ambiguous include: offending line listed" \
    'grep -qF "line 17: [include archive/nexus_azm/*.cfg]" "$HOME/out.log"'

new_sandbox
write_cfg_body
do_install 'n\n\n'
check "answer 'n': cancelled (exit 2), nothing written" \
    '[ "$RC" -eq 2 ] && [ ! -e "$CFG/nexus_azm" ] && [ ! -e "$PCFG.bak.nexusazm" ]'

# ------------------------------------------------------------------------------
echo ""
echo "=== (j) Klipper must be stopped before printer.cfg is rewritten ==="
new_sandbox
write_cfg_body
cp "$PCFG" "$ROOT/orig_j"
STUB_KLIPPER_UNITS="klipper.service"
do_install
check "active Klipper, stop declined: install refused" \
    '[ "$RC" -eq 1 ] && grep -q "Klipper is running: klipper.service" "$HOME/out.log"'
check "active Klipper: nothing deployed, printer.cfg unchanged" \
    '[ ! -e "$CFG/nexus_azm" ] && cmp -s "$ROOT/orig_j" "$PCFG" && [ ! -e "$HOME/stopped.log" ]'
check "active Klipper: manual stop command shown" 'grep -q "sudo systemctl stop klipper.service" "$HOME/out.log"'
STUB_KLIPPER_UNITS="klipper.service"
do_install 'y\ny\n\n'
check "stop accepted: Klipper stopped, then installed" \
    '[ "$RC" -eq 0 ] && grep -qx "klipper.service" "$HOME/stopped.log" && [ "$(include_count "$PCFG")" -eq 1 ]'
check "stop accepted: restart command shown" 'grep -q "sudo systemctl start klipper.service" "$HOME/out.log"'
cp "$PCFG" "$ROOT/orig_j2"
STUB_KLIPPER_UNITS="klipper.service"
do_remove
check "active Klipper: removal refused, directory kept" \
    '[ "$RC" -eq 1 ] && [ -d "$CFG/nexus_azm" ] && cmp -s "$ROOT/orig_j2" "$PCFG"'
STUB_KLIPPER_UNITS=""
STUB_KLIPPER_UNKNOWN=1
do_remove
check "no systemd, not confirmed: removal refused" \
    '[ "$RC" -eq 1 ] && [ -d "$CFG/nexus_azm" ] && grep -q "Cannot determine whether Klipper" "$HOME/out.log"'
do_remove 'y\ny\n\n'
check "no systemd, confirmed stopped: removal done" \
    '[ "$RC" -eq 0 ] && [ ! -d "$CFG/nexus_azm" ] && [ "$(include_count "$PCFG")" -eq 0 ]'
STUB_KLIPPER_UNKNOWN=0

new_sandbox
write_cfg_body
do_install
cp "$PCFG" "$ROOT/orig_j3"
printf '# edited\n' >> "$CFG/nexus_azm/nexus_azm.cfg"
STUB_KLIPPER_UNITS="klipper.service"
do_install
check "include already present: no printer.cfg edit, Klipper may run" \
    '[ "$RC" -eq 0 ] && [ ! -e "$HOME/stopped.log" ] && cmp -s "$ROOT/orig_j3" "$PCFG"'
STUB_KLIPPER_UNITS=""

# Two instances: only the one that reads this printer.cfg is stopped.
new_sandbox
write_cfg_body
STUB_KLIPPER_UNITS="$(printf 'klipper.service\nklipper-2.service')"
STUB_KLIPPER_OWNER="klipper-2.service"
do_install 'y\ny\n\n'
check "two instances: only the owning unit is stopped" \
    '[ "$RC" -eq 0 ] && [ "$(cat "$HOME/stopped.log")" = "klipper-2.service" ] && grep -q "sudo systemctl start klipper-2.service" "$HOME/out.log"'
check "two instances: the other instance is named as still running" \
    'grep -q "Other Klipper instances keep running: klipper.service" "$HOME/out.log"'

# Other instances only (each with its own config): Klipper for THIS
# printer.cfg is not running, nothing is stopped, install proceeds.
new_sandbox
write_cfg_body
STUB_KLIPPER_UNITS="$(printf 'klipper-2.service\nklipper@voron.service')"
STUB_KLIPPER_OWNER="none"
do_install 'y\n\n'
check "only other instances run: nothing stopped, installed" \
    '[ "$RC" -eq 0 ] && [ ! -e "$HOME/stopped.log" ] && [ "$(include_count "$PCFG")" -eq 1 ]'

# A running unit whose config cannot be determined: Klipper does not count
# as stopped; declined (here: EOF after the install answer) = refusal.
new_sandbox
write_cfg_body
cp "$PCFG" "$ROOT/orig_j4"
STUB_KLIPPER_UNITS="$(printf 'klipper@custom.service\nklipper-2.service')"
STUB_KLIPPER_OWNER="none"
STUB_KLIPPER_UNKNOWN_CFG="klipper@custom.service"
do_install 'y\n'
check "undeterminable unit: nothing stopped, install refused" \
    '[ "$RC" -eq 1 ] && [ ! -e "$HOME/stopped.log" ] && cmp -s "$ROOT/orig_j4" "$PCFG" && grep -q "config could not be determined: klipper@custom.service" "$HOME/out.log"'
# Same, but the operator confirms none of them uses this printer.cfg.
do_install 'y\ny\n\n'
check "undeterminable unit, operator confirms: installed, nothing stopped" \
    '[ "$RC" -eq 0 ] && [ ! -e "$HOME/stopped.log" ] && [ "$(include_count "$PCFG")" -eq 1 ]'
# Template unit owning this printer.cfg is stopped like any other.
new_sandbox
write_cfg_body
STUB_KLIPPER_UNITS="$(printf 'klipper@voron.service\nklipper-2.service')"
STUB_KLIPPER_OWNER="klipper@voron.service"
STUB_KLIPPER_UNKNOWN_CFG=""
do_install 'y\ny\n\n'
check "template unit klipper@voron owns printer.cfg: only it is stopped" \
    '[ "$RC" -eq 0 ] && [ "$(cat "$HOME/stopped.log")" = "klipper@voron.service" ]'
STUB_KLIPPER_UNITS=""
STUB_KLIPPER_OWNER="klipper.service"
STUB_KLIPPER_UNKNOWN_CFG=""

# The real detection (the cases above stub it). classify <execstart> <pcfg>
# runs the real _nexus_unit_config and _nexus_require_klipper_stopped for one
# active unit klipper.service, declines any stop, and prints the output.
classify() {
    (
        source "$KATANA_ROOT/modules/extras/nexus_azm.sh" || exit 2
        CLASSIFY_EXEC="$1"
        systemctl() {
            case "$*" in
                "show -p ExecStart --value klipper.service") printf '%s\n' "$CLASSIFY_EXEC" ;;
                "show -p EnvironmentFiles --value klipper.service") printf '%s\n' "${CLASSIFY_ENV:-}" ;;
                *) printf '\n' ;;
            esac
        }
        _nexus_klipper_active_units() { printf 'klipper.service\n'; }
        _nexus_klippy_processes() { return 0; }
        _nexus_stop_klipper_units() { printf 'STOPPED %s\n' "$*"; }
        printf 'n\nn\n' | _nexus_require_klipper_stopped "$2" 2>&1
        echo "RC=$?"
    )
}
x_exec() { printf '{ path=/h/env/bin/python ; argv[]=/h/env/bin/python %s ; ignore_errors=no ; start_time=[n/a] }' "$*"; }
CL="$ROOT/classify"; mkdir -p "$CL/real_pd/config" "$CL/home" "$CL/other_pd/config"
: > "$CL/real_pd/config/printer.cfg"; : > "$CL/other_pd/config/printer.cfg"
ln -s "$CL/real_pd" "$CL/home/printer_data"
CL_PCFG="$CL/home/printer_data/config/printer.cfg"

out="$(classify "$(x_exec "/h/klipper/klippy/klippy.py $CL_PCFG -l /tmp/klippy.log")" "$CL_PCFG")"
check "real detection: plain ExecStart -> owner (asks to stop it)" \
    'printf "%s" "$out" | grep -q "Klipper is running: klipper.service" && printf "%s" "$out" | grep -q "RC=1"'
out="$(classify "$(x_exec "/h/klipper/klippy/klippy.py -a /tmp/klippy_uds -I /tmp/printer $CL_PCFG -l /tmp/klippy.log")" "$CL_PCFG")"
check "real detection: options with values before the config -> owner" \
    'printf "%s" "$out" | grep -q "Klipper is running: klipper.service"'
out="$(classify "$(x_exec "/h/klipper/klippy/klippy.py $CL/real_pd/config/printer.cfg -a /tmp/klippy_uds")" "$CL_PCFG")"
check "real detection: unit names the physical path behind a symlinked printer_data -> owner" \
    'printf "%s" "$out" | grep -q "Klipper is running: klipper.service"'
out="$(classify "$(x_exec "/h/klipper/klippy/klippy.py $CL/other_pd/config/printer.cfg -l /tmp/klippy.log")" "$CL_PCFG")"
check "real detection: an existing other printer.cfg -> other instance, nothing to stop" \
    'printf "%s" "$out" | grep -q "Other Klipper instances keep running: klipper.service" && printf "%s" "$out" | grep -q "RC=0" && ! printf "%s" "$out" | grep -q STOPPED'
out="$(classify "$(x_exec "/h/klipper/klippy/klippy.py -a")" "$CL_PCFG")"
check "real detection: no positional config -> unknown, refused" \
    'printf "%s" "$out" | grep -q "config could not be determined" && printf "%s" "$out" | grep -q "RC=1"'
out="$(classify "$(x_exec "/h/klipper/klippy/klippy.py /nonexistent/printer.cfg")" "$CL_PCFG")"
check "real detection: config that does not exist -> unknown, refused" \
    'printf "%s" "$out" | grep -q "config could not be determined" && printf "%s" "$out" | grep -q "RC=1"'
printf 'KLIPPER_ARGS="/h/klipper/klippy/klippy.py -I /tmp/printer %s -a /tmp/klippy_uds"\n' "$CL_PCFG" > "$CL/klipper.env"
out="$(CLASSIFY_ENV="$CL/klipper.env (ignore_errors=no)" classify "$(x_exec '$KLIPPER_ARGS')" "$CL_PCFG")"
check "real detection: KLIPPER_ARGS environment file -> owner" \
    'printf "%s" "$out" | grep -q "Klipper is running: klipper.service"'
out="$(classify "$(x_exec "/usr/bin/custom-klipper-wrapper")" "$CL_PCFG")"
check "real detection: no klippy.py at all -> unknown, refused" \
    'printf "%s" "$out" | grep -q "config could not be determined" && printf "%s" "$out" | grep -q "RC=1"'

# klippy.py processes outside the recognised units (other unit name, Docker,
# supervisor, by hand). No systemd unit is active in these cases.
new_sandbox
write_cfg_body
cp "$PCFG" "$ROOT/orig_p1"
STUB_KLIPPY_PROCS="/home/pi/klippy-env/bin/python /home/pi/klipper/klippy/klippy.py $PCFG -l /tmp/klippy.log"
do_install 'y\n\n'
check "process with this printer.cfg but no unit: refused, nothing changed" \
    '[ "$RC" -eq 1 ] && cmp -s "$ROOT/orig_p1" "$PCFG" && grep -q "outside the recognised units runs with" "$HOME/out.log"'
mkdir -p "$ROOT/foreign" && : > "$ROOT/foreign/printer.cfg"
STUB_KLIPPY_PROCS="python /opt/klipper/klippy/klippy.py -a /tmp/uds2 $ROOT/foreign/printer.cfg"
do_install 'y\n\n'
check "process with a provably different config: allowed, installed" \
    '[ "$RC" -eq 0 ] && [ "$(include_count "$PCFG")" -eq 1 ]'
new_sandbox
write_cfg_body
cp "$PCFG" "$ROOT/orig_p2"
STUB_KLIPPY_PROCS="python /klipper/klippy/klippy.py /opt/printer_data/config/printer.cfg"
do_install 'y\n'
check "process with an undeterminable config (e.g. container path): refused unattended" \
    '[ "$RC" -eq 1 ] && cmp -s "$ROOT/orig_p2" "$PCFG" && grep -q "config could not be determined" "$HOME/out.log"'
do_install 'y\ny\n\n'
check "process with an undeterminable config, operator confirms: installed" \
    '[ "$RC" -eq 0 ] && [ "$(include_count "$PCFG")" -eq 1 ]'
STUB_KLIPPY_PROCS=""

# The real process listing, with ps stubbed.
procs_out="$( ( source "$KATANA_ROOT/modules/extras/nexus_azm.sh"
    ps() { printf '%s\n' "/usr/sbin/sshd -D" "python /k/klippy/klippy.py /p/printer.cfg" "bash"; }
    _nexus_klippy_processes ) )"
check "process listing: only klippy.py command lines" '[ "$procs_out" = "python /k/klippy/klippy.py /p/printer.cfg" ]'

# Option parser: optparse prefixes, clusters, '=' values, and what is unknown.
cfg_arg() { ( source "$KATANA_ROOT/modules/extras/nexus_azm.sh"; _nexus_klippy_config_arg "$1" ); }
check "parser: abbreviated long option --log FILE" '[ "$(cfg_arg "py klippy.py --log /tmp/l /a/p.cfg")" = "/a/p.cfg" ]'
check "parser: long option with =value" '[ "$(cfg_arg "py klippy.py --api-server=/tmp/s /a/p.cfg")" = "/a/p.cfg" ]'
check "parser: clustered short options -vl FILE" '[ "$(cfg_arg "py klippy.py -vl /tmp/l /a/p.cfg")" = "/a/p.cfg" ]'
check "parser: attached short value -a/tmp/sock" '[ "$(cfg_arg "py klippy.py -a/tmp/s /a/p.cfg")" = "/a/p.cfg" ]'
check "parser: ambiguous prefix --d -> unknown" '[ -z "$(cfg_arg "py klippy.py --d x /a/p.cfg")" ]'
check "parser: unknown long option -> unknown" '[ -z "$(cfg_arg "py klippy.py --rotate-log-at-restart /a/p.cfg")" ]'
check "parser: unknown short option -> unknown" '[ -z "$(cfg_arg "py klippy.py -x /a/p.cfg")" ]'
check "parser: value option at the end with no positional -> unknown" '[ -z "$(cfg_arg "py klippy.py -l")" ]'

# Relative config paths are never resolved against KATANA's working directory.
cls() { ( source "$KATANA_ROOT/modules/extras/nexus_azm.sh"; cd "$1" && _nexus_classify_cfg "$2" "$3" ); }
mkdir -p "$ROOT/rel/config" && : > "$ROOT/rel/config/printer.cfg"
check "relative config path -> unknown even if it resolves from the cwd" \
    '[ "$(cls "$ROOT/rel" config/printer.cfg "$ROOT/rel/config/printer.cfg")" = "unknown" ]'
check "absolute same file -> own" '[ "$(cls "$ROOT" "$ROOT/rel/config/printer.cfg" "$ROOT/rel/config/printer.cfg")" = "own" ]'

# ------------------------------------------------------------------------------
echo ""
echo "=== (k) installer lock and interrupt cleanup ==="
new_sandbox
write_cfg_body
LOCK="${CFG:?}/${NEXUS_LOCK_NAME:?}"
mkdir "$LOCK"
do_install
check "held lock: install refused" \
    '[ "$RC" -eq 1 ] && grep -q "holds the lock" "$HOME/out.log" && [ ! -e "$CFG/nexus_azm" ]'
check "held lock: foreign lock left in place" '[ -d "$LOCK" ]'
rmdir "$LOCK"
do_install
check "lock released after a normal run" '[ "$RC" -eq 0 ] && [ ! -e "$LOCK" ]'

new_sandbox
write_cfg_body
cp "$PCFG" "$ROOT/orig_k2"
eval "_orig_render_insert2() $(declare -f _nexus_render_insert | sed 1d)"
_nexus_render_insert() {
    _orig_render_insert2 "$@" || return 1
    : > "$HOME/rendering"
    # Signal the installer shell directly from its foreground child. Unlike
    # pkill -P, this requires no process-list access and no guessed process tree.
    # Bash runs the installed TERM trap after the child returns.
    sh -c 'kill -TERM "$PPID"' || return 1
    : > "$HOME/continued-after-term"
}
term_rc=0
( printf 'y\n\n' | do_install_nexus > "$HOME/out.log" 2>&1 ) || term_rc=$?
eval "_nexus_render_insert() $(declare -f _orig_render_insert2 | sed 1d)"
check "TERM during rewrite: exits with signal status" '[ "$term_rc" -eq 143 ]'
check "TERM during rewrite: renderer did not continue" '[ ! -e "$HOME/continued-after-term" ]'
check "TERM during rewrite: reached the rewrite" '[ -e "$HOME/rendering" ]'
check "TERM during rewrite: printer.cfg unchanged" 'cmp -s "$ROOT/orig_k2" "$PCFG"'
check "TERM during rewrite: staging files and lock removed" 'no_leftovers'

# ------------------------------------------------------------------------------
echo ""
echo "=== (l) removal: references outside printer.cfg block the removal ==="
blocked_case() {
    cp "$PCFG" "$ROOT/orig_l"
    do_remove
    check "$1: removal refused" '[ "$RC" -eq 1 ] && [ -f "$CFG/nexus_azm/nexus_azm.cfg" ]'
    check "$1: printer.cfg unchanged" 'cmp -s "$ROOT/orig_l" "$PCFG"'
}
new_sandbox; write_cfg_body; do_install
mkdir -p "$CFG/machines/voron"
printf '[include ../../nexus_azm/*.cfg]\n' > "$CFG/machines/voron/printer.cfg"
blocked_case "nested printer.cfg"
check "nested printer.cfg: reported with line" 'grep -q "machines/voron/printer.cfg:1:" "$HOME/out.log"'

new_sandbox; write_cfg_body; do_install
printf '[include nexus_azm/nexus_azm.cfg]\n' > "$CFG/macros.conf"
blocked_case "other extension (.conf)"

new_sandbox; write_cfg_body; do_install
ln -s nexus_azm/nexus_azm.cfg "$CFG/nexus_link.cfg"
blocked_case "symlink into nexus_azm/"
check "symlink: reported" 'grep -q "nexus_link.cfg -> nexus_azm/nexus_azm.cfg (symlink)" "$HOME/out.log"'

new_sandbox; write_cfg_body; do_install
printf '  [include nexus_azm/*.cfg]\n' > "$CFG/extra.cfg"
blocked_case "indented include in another file (broad match)"

new_sandbox; write_cfg_body; do_install
printf '# [include nexus_azm/*.cfg] - disabled\nfoo: 1 # nexus_azm/\n' > "$CFG/notes.cfg"
do_remove
check "commented include in another file does not block" '[ "$RC" -eq 0 ] && [ ! -d "$CFG/nexus_azm" ]'

# ------------------------------------------------------------------------------
echo ""
echo "=== (m) only Klipper's include grammar at column 0 is managed ==="
ambiguous_case() {
    new_sandbox
    write_cfg_body
    do_install
    printf '%s\n' "$2" >> "$PCFG"
    cp "$PCFG" "$ROOT/orig_m"
    do_remove
    check "$1: removal refused, file and directory unchanged" \
        '[ "$RC" -eq 1 ] && cmp -s "$ROOT/orig_m" "$PCFG" && [ -d "$CFG/nexus_azm" ]'
}
ambiguous_case "archive/nexus_azm/" "[include archive/nexus_azm/*.cfg]"
ambiguous_case "../ path" "[include ../config/nexus_azm/nexus_azm.cfg]"
ambiguous_case "directory glob" "[include */*.cfg]"
ambiguous_case "absolute path" "[include /home/pi/printer_data/config/nexus_azm/*.cfg]"
ambiguous_case "indented include" "  [include nexus_azm/*.cfg]"
ambiguous_case "blank inside the bracket" "[ include nexus_azm/*.cfg]"
ambiguous_case "dot-dot inside nexus_azm/" "[include nexus_azm/../macros.cfg]"
ambiguous_case "trailing text after ]" "[include nexus_azm/*.cfg] extra"

new_sandbox
printf '[printer]\n  [include nexus_azm/*.cfg]\n' > "$PCFG"
check "indented line is not counted as an include" \
    '[ "$(include_count "$PCFG")" -eq 0 ] && [ "$(ref_count "$PCFG")" -eq 1 ]'
printf '[include nexus_azm_notes.cfg]\n[include nexus_azm/*.cfg]  # comment\n[include ./nexus_azm/nexus_azm.cfg]\n' > "$PCFG"
check "managed: plain, commented and ./ forms; sibling file is no reference" \
    '[ "$(include_count "$PCFG")" -eq 2 ] && [ "$(ref_count "$PCFG")" -eq 0 ]'

# ------------------------------------------------------------------------------
echo ""
echo "=== (n) marker removal: exact marker lines only ==="
new_sandbox
write_cfg_body
{
    echo "[gcode_macro NOTE]"
    echo "gcode: RESPOND MSG=\"$NEXUS_MARKER\""
    echo "description: $NEXUS_MARKER inside a value"
} >> "$PCFG"
do_install
printf '   %s  \r\n' "$NEXUS_MARKER" >> "$PCFG"
do_remove
check "marker inside a value line preserved" \
    'grep -qxF "gcode: RESPOND MSG=\"$NEXUS_MARKER\"" "$PCFG" && grep -qxF "description: $NEXUS_MARKER inside a value" "$PCFG"'
check "exact marker lines (whitespace, CRLF) removed" \
    '[ "$(grep -c "^[[:space:]]*# --- NEXUS A.Z.M. ---[[:space:]]*$" "$PCFG")" -eq 0 ]'
check "removal done" '[ "$RC" -eq 0 ] && [ ! -d "$CFG/nexus_azm" ]'

# ------------------------------------------------------------------------------
echo ""
echo "=== (o) KAMP migration layer removal checks references ==="
new_sandbox
write_cfg_body
do_install
do_compat 'y\n\n'
check "compat: installed" \
    '[ "$RC" -eq 0 ] && cmp -s "$CONFIGS_DIR/nexus_azm/$NEXUS_COMPAT_FILE" "$CFG/nexus_azm/$NEXUS_COMPAT_FILE"'
printf '[include nexus_azm/nexus_kamp_compat.cfg]\n' > "$ROOT/compat_line"
awk -v line="$(cat "$ROOT/compat_line")" '{ print } $0 == "[include nexus_azm/*.cfg]" { print line }' "$PCFG" > "$ROOT/pcfg_o" &&
    cat "$ROOT/pcfg_o" > "$PCFG"
do_compat 'y\n\n'
check "compat: included by name -> removal refused" \
    '[ "$RC" -eq 1 ] && [ -f "$CFG/nexus_azm/$NEXUS_COMPAT_FILE" ] && grep -q "includes the migration layer by name" "$HOME/out.log"'
grep -vxF "[include nexus_azm/nexus_kamp_compat.cfg]" "$PCFG" > "$ROOT/pcfg_o" && cat "$ROOT/pcfg_o" > "$PCFG"
printf '[include nexus_azm/nexus_kamp_compat.cfg]\n' > "$CFG/slicer_compat.cfg"
do_compat 'y\n\n'
check "compat: referenced by another file -> removal refused" \
    '[ "$RC" -eq 1 ] && [ -f "$CFG/nexus_azm/$NEXUS_COMPAT_FILE" ] && grep -q "slicer_compat.cfg" "$HOME/out.log"'
mv "$CFG/slicer_compat.cfg" "$ROOT/slicer_compat.cfg.moved"
do_compat 'y\n\n'
check "compat: only the glob include -> removed" '[ "$RC" -eq 0 ] && [ ! -e "$CFG/nexus_azm/$NEXUS_COMPAT_FILE" ]'
check "compat: no temp files or lock left" 'no_leftovers'

# ------------------------------------------------------------------------------
echo ""
echo "=== (p) prompts and EOF ==="
new_sandbox
write_cfg_body
RC=0
install_nexus_azm < /dev/null > "$HOME/out.log" 2>&1 &
menu_pid=$!
menu_done=0
for _ in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20; do
    if ! kill -0 "$menu_pid" 2>/dev/null; then menu_done=1; break; fi
    sleep 0.25
done
[ "$menu_done" -eq 1 ] || kill "$menu_pid" 2>/dev/null
wait "$menu_pid" 2>/dev/null || RC=$?
check "EOF in the menu: menu exits (status 1)" '[ "$menu_done" -eq 1 ] && [ "$RC" -eq 1 ]'
do_install ''
check "EOF at the install prompt: cancelled (exit 2), nothing written" '[ "$RC" -eq 2 ] && [ ! -e "$CFG/nexus_azm" ]'
do_install 'y'
check "unterminated 'y' then EOF counts as no" '[ "$RC" -eq 2 ] && [ ! -e "$CFG/nexus_azm" ]'
do_remove ''
check "EOF at the remove prompt: cancelled (exit 2)" '[ "$RC" -eq 2 ]'
RC=0
printf 'b\n' | install_nexus_azm > "$HOME/out.log" 2>&1 || RC=$?
check "menu [B]: status 0" '[ "$RC" -eq 0 ]'

# ------------------------------------------------------------------------------
echo ""
echo "=== (q) CRLF printer.cfg ==="
new_sandbox
write_cfg_body
write_autosave_tail
awk '{ printf "%s\r\n", $0 }' "$PCFG" > "$ROOT/crlf" && cat "$ROOT/crlf" > "$PCFG"
cp "$PCFG" "$ROOT/orig_q"
do_install
check "CRLF: install ok, include before the header" '[ "$RC" -eq 0 ] && [ "$(include_position "$PCFG")" = "before" ]'
check "CRLF: tail byte-identical (CR kept)" 'cmp -s <(autosave_tail "$ROOT/orig_q") <(autosave_tail "$PCFG")'
check "CRLF: body lines keep their CR" 'cmp -s <(head -n 5 "$ROOT/orig_q") <(head -n 5 "$PCFG")'
# NEXUS lines with CR (file saved by a Windows editor) are recognised too.
awk '{ if ($0 == "[include nexus_azm/*.cfg]" || $0 == "# --- NEXUS A.Z.M. ---") printf "%s\r\n", $0; else print }' \
    "$PCFG" > "$ROOT/crlf2" && cat "$ROOT/crlf2" > "$PCFG"
do_remove
check "CRLF: NEXUS lines with CR removed" \
    '[ "$RC" -eq 0 ] && [ "$(include_count "$PCFG")" -eq 0 ] && ! grep -qF "$NEXUS_MARKER" "$PCFG"'
check "CRLF: every original line byte-identical after the round trip" \
    'cmp -s "$ROOT/orig_q" <(grep -v "^$" "$PCFG")'

# ------------------------------------------------------------------------------
echo ""
echo "=== RESULT ==="
echo "  passed: $PASS  failed: $FAIL"
[ "$FAIL" -eq 0 ]
