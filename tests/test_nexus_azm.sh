#!/usr/bin/env bash
# ==============================================================================
# KATANA - NEXUS A.Z.M. module behaviour tests
# ------------------------------------------------------------------------------
# Runs the real install/remove functions of modules/extras/nexus_azm.sh against
# sample printer.cfg files. Every case runs with HOME pointing at a fresh
# mktemp directory; nothing outside it is read or written, no printer and no
# real ~/printer_data is touched. Menu prompts are answered via stdin.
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
trap 'rm -rf "$ROOT"' EXIT

# shellcheck source=../core/logging.sh
source "$KATANA_ROOT/core/logging.sh" || exit 1
# shellcheck source=../modules/extras/nexus_azm.sh
source "$KATANA_ROOT/modules/extras/nexus_azm.sh" || exit 1
draw_header() { :; }
C_YELLOW=""; C_NEON=""; NC=""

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
include_count() { grep -cE "$NEXUS_INCLUDE_RE" "$1"; }
mode_of() { ls -ld "$1" | cut -c1-10; }
no_leftovers() { [ -z "$(find "$CFG" -name '.*.katana.*' -print)" ]; }

do_install() { printf 'y\n\n' | do_install_nexus > "$HOME/out.log" 2>&1; }
do_remove()  { printf 'y\n\n' | do_remove_nexus  > "$HOME/out.log" 2>&1; }

# ------------------------------------------------------------------------------
echo ""
echo "=== (a) install: SAVE_CONFIG tail stays last and byte-identical ==="
new_sandbox
write_cfg_body
write_autosave_tail
cp "$PCFG" "$ROOT/orig_a"
do_install
check "include added exactly once" '[ "$(include_count "$PCFG")" -eq 1 ]'
inc_line=$(grep -nE "$NEXUS_INCLUDE_RE" "$PCFG" | cut -d: -f1)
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
do_install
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
    echo "  [ include   $CFG/nexus_azm/*.cfg]"
    echo "[include nexus_azm_notes.cfg]"
} >> "$PCFG"
write_autosave_tail
mkdir -p "$CFG/nexus_azm" && cp "$PAYLOAD" "$CFG/nexus_azm/"
cp "$PCFG" "$ROOT/orig_d2"
do_remove
check "explicit/relative/absolute includes removed" '[ "$(include_count "$PCFG")" -eq 0 ]'
check "unrelated include kept" 'grep -qxF "[include nexus_azm_notes.cfg]" "$PCFG"'
check "explicit: exactly 3 lines removed" \
    '[ $(( $(wc -l < "$ROOT/orig_d2") - $(wc -l < "$PCFG") )) -eq 3 ]'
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
# replacement - the window a concurrent SAVE_CONFIG would hit.
eval "_orig_render_strip() $(declare -f _nexus_render_strip | sed 1d)"
eval "_orig_render_insert() $(declare -f _nexus_render_insert | sed 1d)"
_nexus_render_strip() {
    _orig_render_strip "$@" || return 1
    printf '#*# concurrent SAVE_CONFIG write\n' >> "$PCFG"
}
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
check "fixture reproduces the broken layout" '[ "$(_nexus_include_position "$PCFG")" = "after" ]'
do_install
check "install: include moved in front of the header" '[ "$(_nexus_include_position "$PCFG")" = "before" ]'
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
    '[ "$(_nexus_include_position "$PCFG")" = "both" ] && cmp -s "$ROOT/orig_g3" "$PCFG"'

# ------------------------------------------------------------------------------
echo ""
echo "=== RESULT ==="
echo "  passed: $PASS  failed: $FAIL"
[ "$FAIL" -eq 0 ]
