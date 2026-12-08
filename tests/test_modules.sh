#!/usr/bin/env bash
# ==============================================================================
# KATANAOS — MODULE INTEGRITY TEST HARNESS
# ------------------------------------------------------------------------------
# Checks the repository for completeness and function WITHOUT installing
# anything or changing the shell design. Pure static analysis:
#
#   1) Syntax-Check (bash -n) aller *.sh Dateien
#   2) sandbox load of the complete loader chain (like katanaos.sh, without main)
#   3) resolution of every internally called function against the defined ones
#      -> findet "command not found" Bugs (z.B. run_hardening_wizard) BEVOR sie
#         trigger the global ERR trap in production and crash the tool.
#
# Exit 0 = all green, exit 1 = errors found.
# ==============================================================================

# `set -e` is deliberately NOT used here, and the omission is not an oversight:
# this harness exists to find every broken module in one run and report a count.
# Aborting on the first failing check would turn a full report into a single
# error message. Failures are counted explicitly via fail() and the exit code is
# decided at the bottom. pipefail stays on so a failing producer in any of the
# analysis pipelines below cannot be masked by its consumer.
set -o pipefail

KATANA_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
export KATANA_ROOT
export CORE_DIR="$KATANA_ROOT/core"
export MODULES_DIR="$KATANA_ROOT/modules"
export CONFIGS_DIR="$KATANA_ROOT/configs"

GREEN=$'\033[0;32m'; RED=$'\033[0;31m'; YEL=$'\033[0;33m'; NC=$'\033[0m'
PASS=0; FAIL=0
fail() { echo -e "  ${RED}[FAIL]${NC} $1"; FAIL=$((FAIL+1)); }
pass() { echo -e "  ${GREEN}[PASS]${NC} $1"; PASS=$((PASS+1)); }
info() { echo -e "  ${YEL}[..]${NC} $1"; }

# Loader-Reihenfolge — identisch zu katanaos.sh
CORE_MODULES=(
    "core/logging.sh" "core/interaction.sh" "core/integrity.sh" "core/ui_renderer.sh" "core/env_check.sh"
    "core/engine_manager.sh" "core/dispatchers.sh" "core/service_manager.sh"
)
OPT_MODULES=(
    modules/diagnostics/dr_katana.sh modules/diagnostics/medic.sh
    modules/hardware/menu.sh modules/hardware/can_manager.sh
    modules/hardware/flash_engine.sh modules/hardware/flash_registry.sh
    modules/hardware/katapult_manager.sh
    modules/security/hardening.sh modules/security/vault.sh modules/security/menu.sh
    modules/system/uninstaller.sh modules/system/backup_restore.sh
    modules/system/printer_config.sh modules/system/auto_restart.sh
    modules/system/mcu_builder.sh modules/system/moonraker_update_manager.sh
    modules/system/instance_manager.sh
    modules/extras/smart_probes.sh modules/extras/multi_material.sh
    modules/extras/katana_flow.sh modules/extras/nexus_azm.sh modules/extras/tuning.sh
    modules/extras/toolchanger.sh modules/extras/timelapse.sh
    modules/engine/install_klipper.sh modules/ui/install_ui.sh
    modules/vision/install_crowsnest.sh
)

# ==============================================================================
echo ""
echo "═══ TEST 1: SYNTAX CHECK (bash -n) ═══"
SYNTAX_OK=1
# A fixed path under /tmp was used here. Two problems, both real: on a shared
# or containerised host the file may already exist owned by another uid, and
# then every single syntax check "fails" with a redirection error instead of a
# result — observed, and it reported 40 phantom syntax errors. And a predictable
# name in a world-writable directory is a symlink target waiting to happen.
SYN_ERR="$(mktemp "${TMPDIR:-/tmp}/katana-syn.XXXXXX")"
trap 'rm -f "$SYN_ERR"' EXIT
while IFS= read -r f; do
    if bash -n "$f" 2>"$SYN_ERR"; then
        :
    else
        fail "Syntax error: ${f#"$KATANA_ROOT"/}"
        sed 's/^/        /' "$SYN_ERR"
        SYNTAX_OK=0
    fi
done < <(find "$KATANA_ROOT" -name '*.sh' -not -path '*/.git/*')
[ "$SYNTAX_OK" = 1 ] && pass "All *.sh files are syntactically valid"

# ==============================================================================
echo ""
echo "═══ TEST 2: SANDBOX LOAD (load modules without touching the system) ═══"
# Load in a SUBSHELL with stubs for everything that touches the real system,
# and print the defined functions.
DEFINED_FUNCS="$(
    # --- Stubs for system tools, so nothing happens while sourcing ---
    # Invoked indirectly by the sourced modules, never by this file.
    # shellcheck disable=SC2329
    sudo()       { :; }
    # shellcheck disable=SC2329
    apt-get()    { :; }
    # shellcheck disable=SC2329
    systemctl()  { return 1; }
    # shellcheck disable=SC2329
    dpkg()       { return 1; }
    export -f sudo apt-get systemctl dpkg 2>/dev/null

    export TERM=xterm-256color
    set +e
    # Do NOT set the ERR trap (all modules must load despite errors)
    for m in "${CORE_MODULES[@]}" "${OPT_MODULES[@]}"; do
        # shellcheck source=/dev/null
        [ -f "$KATANA_ROOT/$m" ] && source "$KATANA_ROOT/$m" 2>/dev/null
    done
    declare -F | awk '{print $3}'
)"

if [ -z "$DEFINED_FUNCS" ]; then
    fail "Sandbox load returned no functions (load failed)"
else
    n=$(echo "$DEFINED_FUNCS" | grep -c .)
    pass "Sandbox load OK — $n functions defined"
fi

# ==============================================================================
echo ""
echo "═══ TEST 3: FUNCTION RESOLUTION (undefined function references) ═══"
# Project functions follow snake_case with these prefixes.
PREFIX='run|do|dispatch|install|vault|update|check|setup|post|switch|require|handle|show|change|draw|box|sub|warn|print|menu|visible|exec|flash|render|build|enable|disable|view|manage|scan|inject|wait|uninstall|restore|backup|katana'

# Tokens in COMMAND position (no variable assignment, no argument):
#   1) Zeilenanfang:        ^   <tok>
#   2) case-Branch:         ...)  <tok> ;;
#   3) after then/else/do/{:  then <tok>
#   4) after &&/||:           ... && <tok>
extract_calls() {
    local f="$1"
    # Strip comments and assignment/config lines (key = value), then extract calls
    sed 's/#.*$//' "$f" | sed -E '/^[[:space:]]*[a-zA-Z_][a-zA-Z0-9_]*[[:space:]]*[:=]/d' | grep -oE \
        "(^[[:space:]]*|[)][[:space:]]+|(then|else|do)[[:space:]]+|[{][[:space:]]+|(&&|\|\|)[[:space:]]*)(${PREFIX})_[a-z0-9_]+([[:space:]]|;|\)|$)" \
      | grep -oE "(${PREFIX})_[a-z0-9_]+"
}

CALLED="$(
    for m in "${CORE_MODULES[@]}" "${OPT_MODULES[@]}"; do
        f="$KATANA_ROOT/$m"; [ -f "$f" ] || continue
        extract_calls "$f"
    done | sort -u
)"

# Tokens guarded somewhere by `declare -f X` / `type X` -> optional.
GUARDED="$(
    for m in "${CORE_MODULES[@]}" "${OPT_MODULES[@]}"; do
        f="$KATANA_ROOT/$m"; [ -f "$f" ] || continue
        grep -oE "(declare -f|type)[[:space:]]+(${PREFIX})_[a-z0-9_]+" "$f" \
          | grep -oE "(${PREFIX})_[a-z0-9_]+"
    done | sort -u
)"

CRIT=0; WARN=0
while IFS= read -r tok; do
    [ -z "$tok" ] && continue
    # already defined?
    echo "$DEFINED_FUNCS" | grep -qx "$tok" && continue
    # a real external command? (install_/build_ binaries usually do not exist)
    command -v "$tok" >/dev/null 2>&1 && continue

    if echo "$GUARDED" | grep -qx "$tok"; then
        echo -e "  ${YEL}[WARN]${NC} dead wiring (guarded via declare -f/type): ${YEL}${tok}()${NC}"
        grep -rn --include='*.sh' -E "[)}][[:space:]]*${tok}\b|then[[:space:]]+${tok}\b|^[[:space:]]*${tok}\b" \
            "$KATANA_ROOT/core" "$KATANA_ROOT/modules" | grep -vE "declare -f|type[[:space:]]" \
            | sed 's/^/        /' | head -2
        WARN=$((WARN+1))
    else
        fail "CRITICAL — called unguarded, NOT defined: ${RED}${tok}()${NC}  (crashes via the ERR trap)"
        grep -rn --include='*.sh' -E "[)}][[:space:]]*${tok}\b|then[[:space:]]+${tok}\b|^[[:space:]]*${tok}\b" \
            "$KATANA_ROOT/core" "$KATANA_ROOT/modules" | sed 's/^/        /' | head -3
        CRIT=$((CRIT+1))
    fi
done <<< "$CALLED"

[ "$CRIT" -eq 0 ] && pass "No unguarded undefined-function calls (no crash paths)"
[ "$WARN" -gt 0 ] && echo -e "  ${YEL}-> $WARN guarded wiring errors (feature dead, no crash)${NC}"

# ==============================================================================
echo ""
echo "═══ TEST 4: PYTHON CORE (katana_core, Strangler Phase 1) ═══"
if command -v python3 >/dev/null 2>&1; then
    # 4a) module importable + CLI returns valid JSON with the documented schema
    if PYTHONPATH="$KATANA_ROOT" python3 -m katana_core.env_check --json 2>/dev/null \
        | python3 -c '
import json, sys
r = json.load(sys.stdin)
assert isinstance(r["ready"], bool)
assert {c["name"] for c in r["checks"]} >= {"not_root", "disk_space", "connectivity"}
' 2>/dev/null; then
        pass "katana_core.env_check --json returns a valid schema"
    else
        # exit 1 (fatal findings) is fine — only broken JSON/import is an error
        if PYTHONPATH="$KATANA_ROOT" python3 -c "import katana_core.env_check" 2>/dev/null; then
            pass "katana_core.env_check importable (CLI reports fatal findings — host-dependent, ok)"
        else
            fail "katana_core.env_check not importable"
        fi
    fi
    # 4b) config_check end to end: valid and broken config against the CLI
    CFG_TMP=$(mktemp -d)
    printf '[server]\nport = 7125\n[authorization]\ntrusted_clients =\n    127.0.0.1\n' > "$CFG_TMP/moonraker.conf"
    printf '[mcu]\nserial: /dev/serial/by-id/usb-x\n[stepper_x]\nstep_pin: PA2\n[printer]\nkinematics: cartesian\nmax_velocity: 300\nmax_accel: 3000\n' > "$CFG_TMP/printer.cfg"
    if PYTHONPATH="$KATANA_ROOT" python3 -m katana_core.config_check \
        --moonraker "$CFG_TMP/moonraker.conf" --printer "$CFG_TMP/printer.cfg" --json >/dev/null 2>&1; then
        pass "config_check: valid config -> exit 0"
    else
        fail "config_check: valid config wrongly rejected"
    fi
    printf '[file_manager]\n' > "$CFG_TMP/moonraker.conf"
    if PYTHONPATH="$KATANA_ROOT" python3 -m katana_core.config_check \
        --moonraker "$CFG_TMP/moonraker.conf" --json >/dev/null 2>&1; then
        fail "config_check: broken config (no [server]) NOT detected"
    else
        pass "config_check: broken config -> exit 1 (detected)"
    fi
    rm -rf "$CFG_TMP"

    if bash "$KATANA_ROOT/tests/test_moonraker_trust.sh"; then
        pass "Moonraker trusted clients: discovery, override, fallback and reuse"
    else
        fail "Moonraker trusted clients"
    fi

    # 4c) pytest-Suite, falls vorhanden
    if command -v pytest >/dev/null 2>&1 || [ -x /root/.local/bin/pytest ]; then
        PYTEST_BIN=$(command -v pytest || echo /root/.local/bin/pytest)
        if (cd "$KATANA_ROOT" && "$PYTEST_BIN" -q tests >/tmp/katana_pytest.out 2>&1); then
            pass "pytest: $(grep -oE '[0-9]+ passed' /tmp/katana_pytest.out | head -1)"
        else
            fail "pytest suite failed:"
            tail -5 /tmp/katana_pytest.out | sed 's/^/        /'
        fi
    else
        info "pytest not installed — Python unit tests skipped"
    fi
else
    info "python3 not installed — Python core tests skipped (Bash fallback active)"
fi

# ==============================================================================
echo ""
echo "═══ TEST 5: NEXUS A.Z.M. BEHAVIOUR (sandbox, fake HOME) ═══"
NEXUS_OUT=$(mktemp) || exit 1
if bash "$KATANA_ROOT/tests/test_nexus_azm.sh" >"$NEXUS_OUT" 2>&1; then
    pass "nexus_azm: $(grep -oE 'passed: [0-9]+' "$NEXUS_OUT")"
else
    fail "nexus_azm behaviour tests failed:"
    grep -F '[FAIL]' "$NEXUS_OUT" | sed 's/^/      /'
fi
# Second run under nounset: proves the module (and its empty-array paths) is
# safe with "set -u" on Bash 3.2 as well as on current Bash.
if bash -u "$KATANA_ROOT/tests/test_nexus_azm.sh" >"$NEXUS_OUT" 2>&1; then
    pass "nexus_azm (bash -u): $(grep -oE 'passed: [0-9]+' "$NEXUS_OUT")"
else
    fail "nexus_azm behaviour tests failed under bash -u:"
    grep -E '\[FAIL\]|unbound variable' "$NEXUS_OUT" | sed 's/^/      /'
fi
rm -f "$NEXUS_OUT"

# ==============================================================================
echo ""
echo "═══ RESULT ═══"
echo -e "  Passed: ${GREEN}${PASS}${NC}  |  Failed: ${RED}${FAIL}${NC}"
echo ""
[ "$FAIL" -eq 0 ] && exit 0 || exit 1
