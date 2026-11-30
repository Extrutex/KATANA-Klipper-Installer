#!/bin/bash
# ==============================================================================
# KATANA MODULE: NEXUS A.Z.M.
# Adaptive Z-Offset & Meshing - industrial first-layer automation
#
# Deploys a single self-contained Klipper macro package:
#   150 C thermal pre-flight -> nozzle scrubbing -> authoritative Z reference
#   -> gantry leveling -> adaptive bed mesh -> computed Z-offset -> adaptive purge
#
# Pure Jinja2/G-Code, no Python extras, no external dependencies.
#
# Return codes of the do_* entry points: 0 = done, 1 = failed or refused
# (nothing unsafe was written), 2 = cancelled by the user.
# ==============================================================================

NEXUS_FILES="nexus_azm.cfg"
NEXUS_CFG_SUBDIR="nexus_azm"
NEXUS_COMPAT_FILE="nexus_kamp_compat.cfg"
NEXUS_MARKER="# --- NEXUS A.Z.M. ---"
NEXUS_INCLUDE_LINE="[include $NEXUS_CFG_SUBDIR/*.cfg]"
# Previous payload files are kept here on reinstall. Outside $NEXUS_CFG_SUBDIR
# and with a .bak suffix, so no [include nexus_azm/*.cfg] can ever load them.
NEXUS_BACKUP_SUBDIR="nexus_azm_backups"
# mkdir-based lock in the config directory: two KATANA instances must never
# edit the same printer.cfg at the same time. Not *.cfg, never loaded.
NEXUS_LOCK_NAME=".katana_nexus.lock"
# Snapshots of printer.cfg taken before KATANA rewrites it.
NEXUS_PCFG_BAK_INSTALL="printer.cfg.bak.nexusazm"
NEXUS_PCFG_BAK_REMOVE="printer.cfg.bak.nexusazm.remove"

NEXUS_LAST_BACKUP_DIR=""
NEXUS_LAST_NEW_FILES=""
NEXUS_LAST_REPLACED_FILES=""
NEXUS_LAST_NEW_BACKUPS=""
NEXUS_LOCK_DIR=""
NEXUS_STOPPED_UNITS=""
NEXUS_TMP_FILES=()

# ------------------------------------------------------------------------------
# Line classification (awk, POSIX - no gawk extensions)
#
# Klipper's include grammar (klippy/configfile.py, _parse_config):
#   - CRLF is normalised to LF,
#   - everything from the first '#' on is dropped,
#   - configparser's SECTCRE "\[(?P<header>.+)\]" is matched at column 0,
#     the header runs up to the LAST ']',
#   - the header must start with "include " (lowercase, one space); the rest,
#     stripped, is a glob relative to the including file's directory.
# An indented "[include ...]" is a continuation line, not an include.
#
# nx_class() returns
#   "marker"  - the line is exactly the NEXUS marker (whitespace/CR tolerant)
#   "managed" - an include KATANA owns: "[include nexus_azm/<x>]" or
#               "[include ./nexus_azm/<x>]" at column 0, nothing after ']'
#               but whitespace/comment, no '..' or '.' components
#   "ref"     - anything else that looks like an include ('[', optional
#               blanks, "include", any case, anywhere on the line) and that
#               may resolve into the NEXUS directory: it names "nexus_azm" as
#               a path component or glob prefix, or it has a glob character
#               in a directory component. KATANA never rewrites such lines.
#   ""        - everything else (comments that mention NEXUS stay).
# ------------------------------------------------------------------------------
# shellcheck disable=SC2016
NEXUS_AWK_LIB='
function nx_trim(s) { sub(/^[ \t]+/, "", s); sub(/[ \t]+$/, "", s); return s }
function nx_managed_spec(spec,    pre) {
    pre = nx_sub "/"
    if (substr(spec, 1, 2) == "./") spec = substr(spec, 3)
    if (substr(spec, 1, length(pre)) != pre) return 0
    spec = substr(spec, length(pre) + 1)
    if (spec == "") return 0
    if (index(spec, " ") || index(spec, "\t") || index(spec, "[") || index(spec, "]")) return 0
    if (("/" spec "/") ~ /\/\.\.?\//) return 0
    return 1
}
function nx_class(raw,    line, p, i, rest, cl, spec, after, s, d, t, c) {
    NX_SPEC = ""
    line = raw
    sub(/\r$/, "", line)
    if (nx_trim(line) == nx_marker) return "marker"
    p = index(line, "#")
    if (p > 0) line = substr(line, 1, p - 1)
    if (substr(line, 1, 9) == "[include ") {
        rest = substr(line, 10)
        cl = 0
        for (i = length(rest); i > 0; i--) {
            if (substr(rest, i, 1) == "]") { cl = i; break }
        }
        if (cl > 0) {
            spec = nx_trim(substr(rest, 1, cl - 1))
            after = substr(rest, cl + 1)
            if (after ~ /^[ \t]*$/ && nx_managed_spec(spec)) { NX_SPEC = spec; return "managed" }
        }
    }
    if (!match(tolower(line), /\[[ \t]*include/)) return ""
    s = substr(line, RSTART + RLENGTH)
    if (index(s, "/")) {
        d = s
        sub(/\/[^\/]*$/, "", d)
        if (index(d, "*") || index(d, "?") || index(d, "[")) return "ref"
    }
    t = s
    while ((p = index(t, nx_sub)) > 0) {
        c = substr(t, p + length(nx_sub), 1)
        if (c == "" || c !~ /[A-Za-z0-9_.-]/) return "ref"
        t = substr(t, p + length(nx_sub))
    }
    return ""
}
'

# Runs PROGRAM (appended to the classification library) on the remaining
# arguments (files, or stdin when there are none).
function _nexus_awk() {
    local prog="$1"
    shift
    awk -v nx_sub="$NEXUS_CFG_SUBDIR" -v nx_marker="$NEXUS_MARKER" "$NEXUS_AWK_LIB$prog" "$@"
}

# Summary of FILE: "<managed before> <managed after> <refs> <markers>
# <autosave line or 0> <ref line numbers, comma separated, or ->".
# "before"/"after" are relative to the first "#*#" (SAVE_CONFIG) line.
function _nexus_survey() {
    # shellcheck disable=SC2016
    _nexus_awk '
        !hdr && /^#\*#/ { hdr = NR }
        {
            c = nx_class($0)
            if (c == "managed") { if (hdr) ma++; else mb++ }
            else if (c == "ref") { rf++; rl = rl (rl == "" ? "" : ",") NR }
            else if (c == "marker") mk++
        }
        END { printf "%d %d %d %d %d %s\n", mb, ma, rf, mk, hdr, (rl == "" ? "-" : rl) }
    ' "$1"
}

# stdin -> stdout without the NEXUS marker and without managed include lines.
# Every other line is copied byte for byte (CR included); an unterminated last
# line gets a newline, so nothing can be glued onto it.
function _nexus_strip_filter() {
    # shellcheck disable=SC2016
    _nexus_awk '{ c = nx_class($0); if (c != "marker" && c != "managed") print }'
}

# Prints "<line>: <text>" for every line of FILE that classifies as CLASS
# (comma separated list, e.g. "managed,ref").
function _nexus_lines_of() {
    # shellcheck disable=SC2016
    # "want" is an operand assignment (set before FILE is read, after BEGIN).
    _nexus_awk '
        !init { n = split(want, w, ","); for (i = 1; i <= n; i++) ok[w[i]] = 1; init = 1 }
        { c = nx_class($0); if (c in ok) { l = $0; sub(/\r$/, "", l); print FNR ": " l } }
    ' "want=$2" "$1"
}

# Prints the spec of every managed include of FILE, one per line.
function _nexus_managed_specs() {
    _nexus_awk '{ if (nx_class($0) == "managed") print NX_SPEC }' "$1"
}

function install_nexus_azm() {
    local ch
    while true; do
        draw_header "NEXUS A.Z.M. (Adaptive Z-Offset & Meshing)"

        local nexus_status="NOT INSTALLED"
        if [ -d "$HOME/printer_data/config/$NEXUS_CFG_SUBDIR" ]; then
            nexus_status="${C_GREEN}INSTALLED${NC}"
        fi

        echo ""
        echo "  Status: [$nexus_status]"
        echo ""
        local compat_status="NOT INSTALLED"
        if [ -f "$HOME/printer_data/config/$NEXUS_CFG_SUBDIR/$NEXUS_COMPAT_FILE" ]; then
            compat_status="${C_GREEN}INSTALLED${NC}"
        fi

        echo "  ${C_NEON}[1]${NC}  Install NEXUS A.Z.M."
        echo "  ${C_NEON}[2]${NC}  Show prerequisites"
        echo "  ${C_NEON}[3]${NC}  KAMP migration layer   [$compat_status]"
        echo "  ${C_RED}[4]${NC}  Remove NEXUS A.Z.M."
        echo ""
        echo "  [B] Back"
        echo ""
        # No terminal or EOF: leave the menu instead of spinning.
        katana_read_menu ch "  >> COMMAND: " "NEXUS A.Z.M." || return 1

        case $ch in
            1) do_install_nexus ;;
            2) do_show_nexus_requirements ;;
            3) do_toggle_kamp_compat ;;
            4) do_remove_nexus ;;
            [bB]) return 0 ;;
            *) log_error "Invalid Selection" ;;
        esac
    done
}

# ------------------------------------------------------------------------------
# Prompts. All input goes through the core/interaction.sh primitives, so the
# module behaves like every other one on the unattended path:
#   _nexus_ask_yn           plain question, default "no" without a human
#   _nexus_ask_destructive  refused without a human unless
#                           KATANA_ALLOW_DESTRUCTIVE names the class
#   _nexus_pause            never blocks, never decides a return value
# EOF on stdin always counts as "no".
# ------------------------------------------------------------------------------
function _nexus_ask_yn() {
    katana_confirm "$1" no
}

# $1 prompt, $2 operation class (see katana_confirm_destructive):
#   overwrite  stopping Klipper so printer.cfg can be rewritten, replacing an
#              edited NEXUS config
#   uninstall  removing NEXUS or its KAMP migration layer
function _nexus_ask_destructive() {
    katana_confirm_destructive "$1" "$2"
}

function _nexus_pause() {
    katana_pause
}

# ------------------------------------------------------------------------------
# Prerequisite report
#
# NEXUS derives every adaptive decision from machine state. Missing prerequisites
# do not crash a print - they silently degrade it to a full-bed mesh and a corner
# purge. Making that visible before installation is cheaper than debugging it
# after the first job.
# ------------------------------------------------------------------------------
function do_show_nexus_requirements() {
    draw_header "NEXUS A.Z.M. - PREREQUISITES"

    local pcfg="$HOME/printer_data/config/printer.cfg"

    echo ""
    if [ ! -s "$pcfg" ]; then
        log_error "printer.cfg missing or empty: $pcfg"
        echo ""
    fi
    echo "  Mandatory in printer.cfg:"
    echo ""
    _nexus_check_section "$pcfg" "exclude_object" "object geometry for adaptive mesh and purge"
    _nexus_check_section "$pcfg" "bed_mesh"       "mesh_min / mesh_max define the probing envelope"
    echo ""
    echo "  Z probe (at least one required):"
    echo ""
    local probe_found=0
    local sect
    for sect in probe bltouch smart_effector scanner probe_eddy_current load_cell_probe; do
        if _nexus_has_section "$pcfg" "$sect"; then
            echo -e "    ${C_GREEN}[ OK ]${NC} [$sect]"
            probe_found=1
        fi
    done
    if [ "$probe_found" -eq 0 ]; then
        echo -e "    ${C_RED}[FAIL]${NC} no Z probe section found"
    fi
    echo ""
    echo "  Recommended:"
    echo ""
    _nexus_check_section "$pcfg" "quad_gantry_level" "auto-detected, skipped if absent" "optional"
    _nexus_check_section "$pcfg" "z_tilt"            "auto-detected, skipped if absent" "optional"
    _nexus_check_section "$pcfg" "save_variables"    "persists NEXUS_AUTOTAP_CALIBRATE across RESTART" "optional"
    echo ""
    echo "  Slicer: object labelling MUST be enabled"
    echo "    OrcaSlicer / Bambu Studio : Others -> Label objects"
    echo "    PrusaSlicer / SuperSlicer : Output options -> Label objects"
    echo ""
    _nexus_pause
    return 0
}

function _nexus_has_section() {
    local pcfg="$1"
    local section="$2"
    [ -f "$pcfg" ] || return 1
    # Matches "[section]" and "[section name]" at the start of a line.
    grep -qE "^\[[[:space:]]*${section}([[:space:]]+[^]]*)?\]" "$pcfg"
}

function _nexus_check_section() {
    local pcfg="$1"
    local section="$2"
    local hint="$3"
    local level="${4:-required}"

    if _nexus_has_section "$pcfg" "$section"; then
        echo -e "    ${C_GREEN}[ OK ]${NC} [$section] - $hint"
    elif [ "$level" = "optional" ]; then
        echo -e "    ${C_YELLOW}[ -- ]${NC} [$section] - $hint"
    else
        echo -e "    ${C_RED}[FAIL]${NC} [$section] MISSING - $hint"
    fi
}

# ------------------------------------------------------------------------------
# Lock, temp files, interrupt cleanup
# ------------------------------------------------------------------------------
function _nexus_register_tmp() {
    NEXUS_TMP_FILES+=("$1")
}

function _nexus_cleanup() {
    local f
    for f in ${NEXUS_TMP_FILES[@]+"${NEXUS_TMP_FILES[@]}"}; do
        rm -f -- "$f"
    done
    NEXUS_TMP_FILES=()
    if [ -n "$NEXUS_LOCK_DIR" ]; then
        rmdir -- "$NEXUS_LOCK_DIR" 2>/dev/null
        NEXUS_LOCK_DIR=""
    fi
}

function _nexus_restore_trap() {
    local saved="$1"
    local sig="$2"
    if [ -n "$saved" ]; then
        eval "$saved"
    else
        trap - "$sig"
    fi
}

# Runs COMMAND... while holding the NEXUS lock of CFG_DIR. Temp files
# registered with _nexus_register_tmp and the lock are removed on return,
# on exit and on INT/TERM/HUP; the caller's traps are restored afterwards.
function _nexus_locked() {
    local cfg_dir="$1"
    shift
    local lock="$cfg_dir/$NEXUS_LOCK_NAME"
    local t_int t_term t_hup t_exit rc=0

    if ! mkdir -- "$lock" 2>/dev/null; then
        if [ -d "$lock" ]; then
            log_error "Another KATANA NEXUS operation holds the lock: $lock"
            echo "  If no other KATANA is running, the lock is stale (crash):"
            echo "    rmdir \"$lock\""
        else
            log_error "Cannot create the lock $lock - is $cfg_dir writable?"
        fi
        return 1
    fi
    NEXUS_LOCK_DIR="$lock"
    NEXUS_TMP_FILES=()

    t_int=$(trap -p INT)
    t_term=$(trap -p TERM)
    t_hup=$(trap -p HUP)
    t_exit=$(trap -p EXIT)
    trap '_nexus_cleanup; exit 130' INT
    trap '_nexus_cleanup; exit 143' TERM
    trap '_nexus_cleanup; exit 129' HUP
    trap '_nexus_cleanup' EXIT

    "$@" || rc=$?

    _nexus_cleanup
    _nexus_restore_trap "$t_int" INT
    _nexus_restore_trap "$t_term" TERM
    _nexus_restore_trap "$t_hup" HUP
    _nexus_restore_trap "$t_exit" EXIT
    return "$rc"
}

# ------------------------------------------------------------------------------
# Klipper must be stopped while printer.cfg is rewritten
#
# The checksum comparison in _nexus_commit_cfg only narrows the window in which
# a concurrent SAVE_CONFIG could be lost; it cannot close it. A stopped Klipper
# can. Only the instance that reads THIS printer.cfg is stopped: on a
# multi-instance host (klipper, klipper-2, klipper@name, ...) the other
# printers keep running. Each active unit's config file is read from the
# positional argument after klippy.py, in ExecStart or in one of its
# EnvironmentFiles (the KLIPPER_ARGS environment-file layout), and compared by
# file identity (-ef), so a symlinked ~/printer_data still matches. A unit
# whose config cannot be determined, or does not exist, might be the one for
# this printer.cfg: Klipper then does NOT count as stopped. The host MCU service (klipper-mcu / klipper_mcu) is not
# Klipper and is ignored.
# ------------------------------------------------------------------------------

# Prints the active Klipper units, one per line. Exit 0 = state known (the
# list may be empty), 1 = cannot be determined (no systemd).
function _nexus_klipper_active_units() {
    command -v systemctl >/dev/null 2>&1 || return 1
    local units
    units=$(systemctl list-units --type=service --state=active --no-legend --plain \
                'klipper.service' 'klipper-*.service' 'klipper@*.service' 2>/dev/null) || return 1
    printf '%s\n' "$units" | awk '$1 != "" && $1 != "klipper-mcu.service" && $1 != "klipper_mcu.service" { print $1 }'
}

# Prints the config file <unit> starts Klipper with. Prints nothing when it
# cannot be determined. Sources: the argv of ExecStart and the values of the
# unit's EnvironmentFiles (KLIPPER_ARGS layout). In each, the config is the
# first positional argument after klippy.py; klippy.py's options that take a
# value (-i -I -a -l -o -d and their long forms) are skipped together with
# their value, flags (-v, --import-test, ...) alone. If the sources disagree,
# nothing is printed.
function _nexus_unit_config() {
    local unit="$1" exec_text envs f cands found="" c line
    exec_text="$(systemctl show -p ExecStart --value "$unit" 2>/dev/null)" || exec_text=""
    envs="$(systemctl show -p EnvironmentFiles --value "$unit" 2>/dev/null)" || envs=""
    # argv[]=... up to the next " ;" of every ExecStart entry
    cands="$(printf '%s\n' "$exec_text" | sed -n 's/.*argv\[\]=\([^;]*\).*/\1/p')"
    for f in $envs; do
        case "$f" in
            /*) [ -r "$f" ] || continue
                while IFS= read -r line || [ -n "$line" ]; do
                    case "$line" in
                        ''|'#'*) continue ;;
                        *=*) line="${line#*=}"; line="${line#\"}"; line="${line%\"}"
                             cands="$cands"$'\n'"$line" ;;
                    esac
                done < "$f" ;;
        esac
    done
    while IFS= read -r line; do
        [ -n "$line" ] || continue
        c="$(_nexus_klippy_config_arg "$line")"
        [ -n "$c" ] || continue
        if [ -n "$found" ] && [ "$found" != "$c" ]; then
            return 0
        fi
        found="$c"
    done <<EOF
$cands
EOF
    [ -n "$found" ] && printf '%s\n' "$found"
    return 0
}

# Prints the first positional argument after klippy.py in a command line
# (word-split on whitespace), or nothing. Follows klippy.py's optparse rules:
#   value options  -i -I -a -l -o -d, --debuginput --input-tty --api-server
#                  --logfile --debugoutput --dictionary
#   flags          -v -h, --import-test --help
#   long options may be abbreviated to an unambiguous prefix (--log), take
#   their value as the next word or after '=', short options may be clustered
#   (-vl FILE, -a/tmp/sock), and '--' ends the options.
# Anything that cannot be parsed with certainty (unknown or ambiguous option,
# a value option at the end) prints nothing, i.e. "unknown".
function _nexus_klippy_config_arg() {
    printf '%s\n' "$1" | awk '
        function fail() { bad = 1 }
        {
            nlong = split("debuginput:v input-tty:v api-server:v logfile:v debugoutput:v dictionary:v import-test:f help:f", L, " ")
            seen = 0; skip = 0; bad = 0; endopts = 0
            for (i = 1; i <= NF && !bad; i++) {
                t = $i
                if (!seen) { if (t ~ /klippy\.py$/) seen = 1; continue }
                if (skip) { skip = 0; continue }
                if (endopts || t !~ /^-/ || t == "-") { print t; exit }
                if (t == "--") { endopts = 1; continue }
                if (t ~ /^--/) {
                    name = substr(t, 3); val = ""
                    eq = index(name, "=")
                    if (eq) { val = substr(name, eq + 1); name = substr(name, 1, eq - 1) }
                    hits = 0; kind = ""
                    for (k = 1; k <= nlong; k++) {
                        split(L[k], P, ":")
                        if (P[1] == name) { hits = 1; kind = P[2]; break }
                        if (index(P[1], name) == 1) { hits++; kind = P[2] }
                    }
                    if (hits != 1) { fail(); break }
                    if (kind == "v" && !eq) skip = 1
                    if (kind == "f" && eq) { fail(); break }
                    continue
                }
                # short option cluster
                for (c = 2; c <= length(t); c++) {
                    ch = substr(t, c, 1)
                    if (ch == "v" || ch == "h") continue
                    if (index("iIalod", ch)) {
                        if (c == length(t)) skip = 1
                        break
                    }
                    fail(); break
                }
            }
            if (!bad && skip) bad = 1
        }
        END { }' | head -n 1
}

# Prints the command line of every running klippy.py process, one per line
# (systemd, Docker containers on this kernel, supervisor, by hand alike).
# Exit 1 when the process list cannot be read.
function _nexus_klippy_processes() {
    local procs
    procs="$(ps -A -o args= 2>/dev/null)" || return 1
    printf '%s\n' "$procs" | awk '/klippy\.py/ && !/awk / { print }'
    return 0
}

# Classifies a config path reported by a unit or process against <pcfg>:
# prints "own", "other" or "unknown". Only an absolute path that is the same
# file (-ef, symlinks resolved) is "own"; only an absolute path to another
# existing regular file is "other"; everything else is "unknown".
function _nexus_classify_cfg() {
    local cfg="$1" pcfg="$2"
    case "$cfg" in
        /*) ;;
        *) printf 'unknown\n'; return 0 ;;
    esac
    if [ "$cfg" -ef "$pcfg" ]; then
        printf 'own\n'
    elif [ -f "$cfg" ]; then
        printf 'other\n'
    else
        printf 'unknown\n'
    fi
}

# After the units are dealt with: any klippy.py process that still runs with
# this printer.cfg, or whose config cannot be shown to be another file, means
# Klipper may be running outside the recognised units (other unit name,
# Docker, supervisor, started by hand). 0 = safe, 1 = refused.
function _nexus_check_klippy_processes() {
    local pcfg="$1" procs line cfg
    local -a own=() unknown=()
    if ! procs="$(_nexus_klippy_processes)"; then
        log_warn "Cannot read the process list to look for klippy.py."
        _nexus_ask_yn "  Is no Klipper process using $pcfg? [y/N]: " && return 0
        log_error "Klipper may still be running for $pcfg - nothing changed."
        return 1
    fi
    while IFS= read -r line; do
        [ -n "$line" ] || continue
        cfg="$(_nexus_klippy_config_arg "$line")"
        case "$(_nexus_classify_cfg "$cfg" "$pcfg")" in
            own)     own+=("$line") ;;
            other)   ;;
            *)       unknown+=("$line") ;;
        esac
    done <<EOF
$procs
EOF
    if [ "${#own[@]}" -gt 0 ]; then
        log_error "A Klipper process outside the recognised units runs with $pcfg - nothing changed:"
        printf '    %s\n' "${own[@]}"
        echo "  Stop it (container, supervisor or by hand), then retry."
        return 1
    fi
    if [ "${#unknown[@]}" -gt 0 ]; then
        log_warn "klippy.py process(es) running whose config could not be determined:"
        printf '    %s\n' "${unknown[@]}"
        if ! _nexus_ask_yn "  Does none of these processes use $pcfg? [y/N]: "; then
            log_error "Klipper may still be running for $pcfg - nothing changed."
            return 1
        fi
    fi
    return 0
}

function _nexus_stop_klipper_units() {
    sudo systemctl stop "$@"
}

# $1 = printer.cfg. 0 = the Klipper instance using it is stopped, 1 = not
# stopped (or unknown and not confirmed). Units first, then every remaining
# klippy.py process. Sets NEXUS_STOPPED_UNITS when KATANA stopped Klipper.
function _nexus_require_klipper_stopped() {
    _nexus_require_klipper_units_stopped "$1" || return 1
    _nexus_check_klippy_processes "$1"
}

function _nexus_require_klipper_units_stopped() {
    local pcfg="$1" units rc=0 u cfg
    local -a list=() others=() unknown=()

    units=$(_nexus_klipper_active_units) || rc=$?
    if [ "$rc" -ne 0 ]; then
        log_warn "Cannot determine whether Klipper is running (no systemd)."
        echo "  printer.cfg must not be rewritten while Klipper runs: a SAVE_CONFIG"
        echo "  in that moment would be lost."
        if _nexus_ask_yn "  Is Klipper stopped on this machine? [y/N]: "; then
            return 0
        fi
        log_error "Stop Klipper first, then retry. Nothing changed."
        return 1
    fi
    while IFS= read -r u; do
        [ -n "$u" ] || continue
        cfg="$(_nexus_unit_config "$u")"
        # Same file (also through symlinks) -> ours. Provably another existing
        # file -> another printer. Anything else (empty, an option, missing,
        # relative) -> unknown, which blocks the edit.
        case "$(_nexus_classify_cfg "$cfg" "$pcfg")" in
            own)   list+=("$u") ;;
            other) others+=("$u") ;;
            *)     unknown+=("$u") ;;
        esac
    done <<EOF
$units
EOF
    [ "${#others[@]}" -gt 0 ] && log_info "Other Klipper instances keep running: ${others[*]}"

    if [ "${#unknown[@]}" -gt 0 ]; then
        # Running, but its config could not be determined (custom unit
        # layout). Stopping it blindly could take another printer down;
        # treating it as "not ours" could lose a SAVE_CONFIG. Ask; unattended
        # this is a refusal.
        log_warn "Klipper unit(s) running whose config could not be determined: ${unknown[*]}"
        echo "  printer.cfg must not be rewritten while its Klipper instance runs."
        if ! _nexus_ask_yn "  Do none of ${unknown[*]} use $pcfg? [y/N]: "; then
            log_error "Klipper may still be running for $pcfg - nothing changed."
            echo "  Stop the instance for $pcfg manually, then retry."
            return 1
        fi
    fi
    [ "${#list[@]}" -eq 0 ] && return 0

    log_warn "Klipper is running: ${list[*]}"
    echo "  printer.cfg must not be rewritten while Klipper runs: a SAVE_CONFIG"
    echo "  in that moment would be lost. A running print would be aborted by"
    echo "  stopping it - check the printer first."
    if ! _nexus_ask_destructive "  Stop ${list[*]} now? [y/N]: " overwrite; then
        log_error "Klipper still running - nothing changed."
        echo "  Stop it manually:  sudo systemctl stop ${list[*]}"
        echo "  then retry."
        return 1
    fi
    if ! _nexus_stop_klipper_units "${list[@]}"; then
        log_error "Stopping ${list[*]} failed - nothing changed."
        return 1
    fi
    rc=0
    units=$(_nexus_klipper_active_units) || rc=$?
    if [ "$rc" -ne 0 ]; then
        log_error "Klipper state unknown after the stop request - nothing changed."
        return 1
    fi
    for u in "${list[@]}"; do
        if printf '%s\n' "$units" | grep -Fxq -- "$u"; then
            log_error "$u is still active after the stop request - nothing changed."
            return 1
        fi
    done
    NEXUS_STOPPED_UNITS="${list[*]}"
    return 0
}

function _nexus_report_stopped() {
    if [ -n "$NEXUS_STOPPED_UNITS" ]; then
        log_warn "KATANA stopped $NEXUS_STOPPED_UNITS. Start it again:"
        echo "    sudo systemctl start $NEXUS_STOPPED_UNITS"
        echo ""
        NEXUS_STOPPED_UNITS=""
    fi
}

# ------------------------------------------------------------------------------
# Preflight checks (read-only)
# ------------------------------------------------------------------------------

# printer.cfg and its directory must allow a safe rewrite.
function _nexus_check_pcfg() {
    local pcfg="$1"
    local cfg_dir
    cfg_dir=$(dirname -- "$pcfg") || return 1
    if [ -L "$pcfg" ]; then
        log_error "printer.cfg is a symlink - KATANA does not rewrite it."
        echo "  Edit the [include $NEXUS_CFG_SUBDIR/...] lines manually, ABOVE any SAVE_CONFIG block."
        return 1
    fi
    if [ ! -e "$pcfg" ]; then
        log_error "printer.cfg not found: $pcfg"
        echo "  Create the printer configuration first."
        return 1
    fi
    if [ ! -f "$pcfg" ]; then
        log_error "printer.cfg is not a regular file: $pcfg"
        return 1
    fi
    if [ ! -s "$pcfg" ]; then
        log_error "printer.cfg is empty: $pcfg"
        echo "  An empty printer.cfg is not a working configuration - nothing to add NEXUS to."
        return 1
    fi
    if [ ! -r "$pcfg" ] || [ ! -w "$pcfg" ]; then
        log_error "printer.cfg is not readable and writable for $(id -un): $pcfg"
        return 1
    fi
    if [ ! -w "$cfg_dir" ]; then
        log_error "Config directory not writable (temp files and backups go there): $cfg_dir"
        return 1
    fi
    return 0
}

# A path KATANA writes into must be a real directory (or not exist yet).
function _nexus_check_dir() {
    local d="$1"
    if [ -L "$d" ]; then
        log_error "Is a symlink - KATANA does not write through it: $d"
        return 1
    fi
    if [ -e "$d" ] && { [ ! -d "$d" ] || [ ! -w "$d" ]; }; then
        log_error "Not a writable directory: $d"
        return 1
    fi
    return 0
}

# Parses the survey of printer.cfg into NEXUS_S_MB/MA/RF/MK (managed includes
# before/after the SAVE_CONFIG header, ambiguous lines, markers) and refuses ambiguous
# include lines. 0 = layout understood, 1 = refused or unreadable.
function _nexus_check_layout() {
    local pcfg="$1"
    local survey rest
    if ! survey=$(_nexus_survey "$pcfg"); then
        log_error "Cannot read printer.cfg."
        return 1
    fi
    read -r NEXUS_S_MB NEXUS_S_MA NEXUS_S_RF NEXUS_S_MK rest <<EOF
$survey
EOF
    if [ "$NEXUS_S_RF" -gt 0 ]; then
        log_error "printer.cfg has include lines KATANA cannot interpret safely:"
        _nexus_lines_of "$pcfg" "ref" | sed 's/^/    line /'
        echo ""
        echo "  KATANA only manages '[include $NEXUS_CFG_SUBDIR/...]' and"
        echo "  '[include ./$NEXUS_CFG_SUBDIR/...]' at the start of a line. Paths through"
        echo "  other directories, absolute paths, globs over directories and indented"
        echo "  or misspelled includes are left to you: fix or remove these lines"
        echo "  manually, then retry. Nothing changed."
        return 1
    fi
    if [ "$NEXUS_S_MB" -gt 0 ] && [ "$NEXUS_S_MA" -gt 0 ]; then
        log_error "printer.cfg includes $NEXUS_CFG_SUBDIR/ above AND below the SAVE_CONFIG block."
        echo "  Klipper ignores all saved calibration while a regular line follows"
        echo "  the SAVE_CONFIG header. Delete the include below the header manually."
        return 1
    fi
    return 0
}

# Files other than printer.cfg that may load something from the NEXUS
# directory. Every regular file below CFG_DIR is scanned, whatever its name
# or extension, nested printer.cfg files included. Not scanned: the NEXUS
# directory, its backup directory, the lock, and - in CFG_DIR itself only -
# printer.cfg, KATANA's own printer.cfg snapshots and Klipper's SAVE_CONFIG
# backups (printer-YYYYMMDD_HHMMSS.cfg). None of these is ever loaded unless
# a scanned file includes it. Symlinks are not followed; a symlink whose
# target mentions the NEXUS directory is reported. Prints the findings.
# 0 = scan complete, 1 = scan failed.
function _nexus_scan_other_refs() {
    local cfg_dir="$1"
    local d8="[0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9]"
    local d6="[0-9][0-9][0-9][0-9][0-9][0-9]"
    local hits links l t
    # shellcheck disable=SC2016
    hits=$(find "$cfg_dir" \
               \( -path "$cfg_dir/$NEXUS_CFG_SUBDIR" -o -path "$cfg_dir/$NEXUS_BACKUP_SUBDIR" \
                  -o -path "$cfg_dir/$NEXUS_LOCK_NAME" \) -prune -o \
               -type f ! -path "$cfg_dir/printer.cfg" \
               ! -path "$cfg_dir/$NEXUS_PCFG_BAK_INSTALL" ! -path "$cfg_dir/$NEXUS_PCFG_BAK_REMOVE" \
               ! -path "$cfg_dir/printer-${d8}_${d6}.cfg" \
               -exec awk -v nx_sub="$NEXUS_CFG_SUBDIR" -v nx_marker="$NEXUS_MARKER" "$NEXUS_AWK_LIB"'
                   { c = nx_class($0)
                     if (c == "managed" || c == "ref") { l = $0; sub(/\r$/, "", l); print FILENAME ":" FNR ": " l } }
               ' {} +) || return 1
    links=$(find "$cfg_dir" \
                \( -path "$cfg_dir/$NEXUS_CFG_SUBDIR" -o -path "$cfg_dir/$NEXUS_BACKUP_SUBDIR" \) -prune -o \
                -type l -print) || return 1
    if [ -n "$hits" ]; then
        printf '%s\n' "$hits"
    fi
    while IFS= read -r l; do
        [ -n "$l" ] || continue
        t=$(readlink -- "$l") || return 1
        case "$t" in
            *"$NEXUS_CFG_SUBDIR"*) printf '%s -> %s (symlink)\n' "$l" "$t" ;;
        esac
    done <<EOF
$links
EOF
    return 0
}

# Refuses when any other config file may reference the NEXUS directory.
function _nexus_check_other_refs() {
    local cfg_dir="$1"
    local refs
    if ! refs=$(_nexus_scan_other_refs "$cfg_dir"); then
        log_error "Cannot scan $cfg_dir for references to $NEXUS_CFG_SUBDIR/."
        return 1
    fi
    if [ -n "$refs" ]; then
        log_error "Other files in the config directory may include $NEXUS_CFG_SUBDIR/:"
        echo ""
        printf '%s\n' "$refs" | sed 's/^/    /'
        echo ""
        echo "  KATANA only rewrites printer.cfg. Remove or fix these references"
        echo "  manually (delete stale copies you do not need), then retry. Nothing changed."
        return 1
    fi
    return 0
}

# Payload version from variable_version in the source file. Must be a plain
# token - it becomes part of a file name.
function _nexus_payload_version() {
    local v
    v=$(awk -F'"' '/^variable_version:/ { print $2; exit }' "$1") || return 1
    [[ "$v" =~ ^[0-9A-Za-z][0-9A-Za-z.+-]*$ ]] || return 1
    printf '%s\n' "$v"
}

# ------------------------------------------------------------------------------
# printer.cfg rewrite primitives
#
# printer.cfg is never edited in place. Every change follows one sequence:
#
#   1. snapshot  - the caller copies printer.cfg to its backup file; that copy
#                  is the single read every later step works from
#   2. stage     - a mktemp file in the SAME directory, created with cp -p so
#                  it carries the mode (and owner where permitted) of printer.cfg
#   3. render    - the new content is written into the staged file only
#   4. verify    - non-empty, SAVE_CONFIG block byte-identical, mode/owner
#                  equal, printer.cfg unchanged since the snapshot
#   5. rename    - mv into place, atomic within one filesystem
#
# Klipper is stopped and the NEXUS lock is held for the whole sequence; the
# checksum in step 4 is a second guard against editors and Moonraker.
# A crash at any step leaves either the old or the new printer.cfg, never a
# truncated one. The rename gives printer.cfg a new inode; nothing in the
# Klipper/Moonraker stack holds printer.cfg open, so this is accepted. Hard
# links to printer.cfg are not carried over (symlinks are refused upfront).
#
# Klipper stores SAVE_CONFIG results (probe z_offset, bed_mesh, input shaper,
# ...) in an autosave block at the end of printer.cfg, starting at the header
# "#*# <---- SAVE_CONFIG ---->". When any regular line follows that header,
# Klipper logs "modifications after header" and ignores the whole block - the
# saved calibration is silently gone. NEXUS lines therefore always go in front
# of the header, and the "#*#" lines themselves are never altered. Older KATANA
# versions appended the include below the block; both renderers drop such
# stray NEXUS lines from the tail, everything else in it is copied verbatim.
# ------------------------------------------------------------------------------

# Prints the line number of the first autosave line ("#*#"), or nothing.
function _nexus_autosave_line() {
    awk '/^#\*#/ { print NR; exit }' "$1"
}

# Prints the SAVE_CONFIG tail of FILE from line N on: verbatim, or - only when
# it carries stray NEXUS lines - with exactly those lines dropped.
function _nexus_clean_tail() {
    local file="$1"
    local n="$2"
    local cnt
    # shellcheck disable=SC2016
    cnt=$(tail -n "+$n" "$file" | _nexus_awk '
        { c = nx_class($0); if (c == "marker" || c == "managed") k++ }
        END { print k + 0 }') || return 1
    if [ "$cnt" -gt 0 ]; then
        tail -n "+$n" "$file" | _nexus_strip_filter
    else
        tail -n "+$n" "$file"
    fi
}

# Mode string (without ACL/xattr marker), numeric owner and group.
# ls instead of stat: stat flags differ between GNU and BSD. The argument is a
# path KATANA built itself; only the leading mode/owner/group fields are parsed,
# which no file name can shift (SC2012).
function _nexus_file_attrs() {
    # shellcheck disable=SC2012
    ls -ldn -- "$1" | awk '{ print substr($1, 1, 10), $3, $4 }'
}

# Reserves a temp file next to TARGET carrying its mode and owner.
# Prints the path. The name does not end in .cfg, so no include glob loads it.
# Runs in a command substitution: the caller registers the path for cleanup.
function _nexus_stage_cfg() {
    local target="$1"
    local dir base tmp
    dir=$(dirname -- "$target") || return 1
    base=$(basename -- "$target") || return 1
    tmp=$(mktemp "$dir/.$base.katana.XXXXXX") || return 1
    if ! cp -p -- "$target" "$tmp"; then
        rm -f -- "$tmp"
        return 1
    fi
    printf '%s\n' "$tmp"
}

# Exactly one managed include, one marker, nothing ambiguous, nothing below
# the SAVE_CONFIG header.
function _nexus_verify_inserted() {
    local s mb ma rf mk rest
    s=$(_nexus_survey "$1") || return 1
    read -r mb ma rf mk rest <<EOF
$s
EOF
    [ "$mb" -eq 1 ] && [ "$ma" -eq 0 ] && [ "$rf" -eq 0 ] && [ "$mk" -eq 1 ]
}

# No managed include, no marker, nothing ambiguous.
function _nexus_verify_stripped() {
    local s mb ma rf mk rest
    s=$(_nexus_survey "$1") || return 1
    read -r mb ma rf mk rest <<EOF
$s
EOF
    [ "$mb" -eq 0 ] && [ "$ma" -eq 0 ] && [ "$rf" -eq 0 ] && [ "$mk" -eq 0 ]
}

# Renders SRC into OUT with exactly one NEXUS include: in front of the
# SAVE_CONFIG header when one exists, appended otherwise. Stale NEXUS lines
# (a lone marker, an include below the header) are dropped first.
function _nexus_render_insert() {
    local src="$1"
    local out="$2"
    local n
    n=$(_nexus_autosave_line "$src") || return 1
    if [ -n "$n" ]; then
        {
            awk -v n="$n" 'NR < n' "$src" | _nexus_strip_filter &&
            printf '\n%s\n%s\n\n' "$NEXUS_MARKER" "$NEXUS_INCLUDE_LINE" &&
            _nexus_clean_tail "$src" "$n"
        } > "$out" || return 1
    else
        {
            _nexus_strip_filter < "$src" &&
            printf '\n%s\n%s\n' "$NEXUS_MARKER" "$NEXUS_INCLUDE_LINE"
        } > "$out" || return 1
    fi
    _nexus_verify_inserted "$out"
}

# Renders SRC into OUT without the NEXUS marker and without managed include
# lines, in front of and below the SAVE_CONFIG header.
function _nexus_render_strip() {
    local src="$1"
    local out="$2"
    local n
    n=$(_nexus_autosave_line "$src") || return 1
    if [ -n "$n" ]; then
        {
            awk -v n="$n" 'NR < n' "$src" | _nexus_strip_filter &&
            _nexus_clean_tail "$src" "$n"
        } > "$out" || return 1
    else
        _nexus_strip_filter < "$src" > "$out" || return 1
    fi
    _nexus_verify_stripped "$out"
}

# Verifies RENDERED against SNAPSHOT and atomically replaces TARGET with it.
# On any failure TARGET is untouched and RENDERED is left for the caller.
function _nexus_commit_cfg() {
    local target="$1"
    local snap="$2"
    local new="$3"
    local n m sum_snap sum_now

    if [ -s "$snap" ] && [ ! -s "$new" ]; then
        log_error "Rendered printer.cfg is empty."
        return 1
    fi
    n=$(_nexus_autosave_line "$snap") || return 1
    if [ -n "$n" ]; then
        m=$(_nexus_autosave_line "$new") || return 1
        # The tail must be byte-identical to the snapshot's, minus stray
        # NEXUS lines an older KATANA appended below the header.
        if [ -z "$m" ] || ! cmp -s <(_nexus_clean_tail "$snap" "$n") <(tail -n "+$m" "$new"); then
            log_error "The SAVE_CONFIG block would change."
            return 1
        fi
    fi
    if [ "$(_nexus_file_attrs "$new")" != "$(_nexus_file_attrs "$target")" ]; then
        log_error "Cannot preserve mode/owner of printer.cfg."
        return 1
    fi
    sum_snap=$(cksum < "$snap") || return 1
    sum_now=$(cksum < "$target") || return 1
    if [ "$sum_snap" != "$sum_now" ]; then
        log_error "printer.cfg changed while KATANA was editing it (SAVE_CONFIG, Moonraker or an editor)."
        return 1
    fi
    if ! mv -f -- "$new" "$target"; then
        log_error "Cannot move the new printer.cfg into place."
        return 1
    fi
}

# Full rewrite: stage, render SNAPSHOT with RENDERER, commit to TARGET.
function _nexus_rewrite_cfg() {
    local target="$1"
    local snap="$2"
    local renderer="$3"
    local tmp

    if ! tmp=$(_nexus_stage_cfg "$target"); then
        log_error "Cannot create a temp file next to $target."
        return 1
    fi
    # Registered here, not in the command substitution (a subshell).
    _nexus_register_tmp "$tmp"
    if ! "$renderer" "$snap" "$tmp"; then
        rm -f -- "$tmp"
        log_error "Rendering the new printer.cfg failed."
        return 1
    fi
    if ! _nexus_commit_cfg "$target" "$snap" "$tmp"; then
        rm -f -- "$tmp"
        return 1
    fi
}

# Copies printer.cfg to SNAPSHOT and verifies the copy.
function _nexus_snapshot_pcfg() {
    local pcfg="$1"
    local snap="$2"
    if [ -L "$snap" ] || { [ -e "$snap" ] && [ ! -f "$snap" ]; }; then
        log_error "Backup path is not a regular file: $snap"
        return 1
    fi
    if ! cp -- "$pcfg" "$snap" || ! cmp -s -- "$pcfg" "$snap"; then
        log_error "Backup of printer.cfg failed: $snap"
        return 1
    fi
}

# ------------------------------------------------------------------------------
# Payload
# ------------------------------------------------------------------------------

# Classifies every payload file: sets NEXUS_PLAN_NEW, NEXUS_PLAN_SAME and
# NEXUS_PLAN_DIFF (space separated). 1 = a source is missing or a destination
# is unusable.
function _nexus_payload_plan() {
    local src_dir="$1"
    local nexus_dir="$2"
    local f dst rc
    NEXUS_PLAN_NEW=""
    NEXUS_PLAN_SAME=""
    NEXUS_PLAN_DIFF=""
    for f in $NEXUS_FILES; do
        dst="$nexus_dir/$f"
        if [ ! -f "$src_dir/$f" ] || [ ! -r "$src_dir/$f" ]; then
            log_error "Missing payload file: $src_dir/$f"
            return 1
        fi
        if [ -L "$dst" ] || { [ -e "$dst" ] && [ ! -f "$dst" ]; }; then
            log_error "Not a regular file: $dst"
            return 1
        fi
        if [ ! -e "$dst" ]; then
            NEXUS_PLAN_NEW="$NEXUS_PLAN_NEW $f"
            continue
        fi
        rc=0
        cmp -s -- "$src_dir/$f" "$dst" || rc=$?
        case "$rc" in
            0) NEXUS_PLAN_SAME="$NEXUS_PLAN_SAME $f" ;;
            1) NEXUS_PLAN_DIFF="$NEXUS_PLAN_DIFF $f" ;;
            *) log_error "Cannot read $dst"; return 1 ;;
        esac
    done
    return 0
}

# Stages SRC as the future content of DST inside DIR (mode: DST's if it
# exists, else the umask default). Prints the staged path; the caller
# registers it for cleanup (this runs in a command substitution).
function _nexus_stage_payload() {
    local src="$1"
    local dst="$2"
    local dir base stage
    dir=$(dirname -- "$dst") || return 1
    base=$(basename -- "$dst") || return 1
    stage=$(mktemp "$dir/.$base.katana.XXXXXX") || return 1
    if [ -f "$dst" ]; then
        if ! cp -p -- "$dst" "$stage" || ! cat -- "$src" > "$stage"; then
            rm -f -- "$stage"
            return 1
        fi
    elif ! chmod "$(printf '%o' $(( 0666 & ~0$(umask) )))" "$stage" || ! cat -- "$src" > "$stage"; then
        rm -f -- "$stage"
        return 1
    fi
    if ! cmp -s -- "$src" "$stage"; then
        rm -f -- "$stage"
        return 1
    fi
    printf '%s\n' "$stage"
}

# Copies FILE into the run's timestamped backup directory below BACKUP_ROOT as
# NAME (created on first use, shared by every backup of one deploy) and
# verifies the copy byte for byte. Sets NEXUS_LAST_BACKUP_DIR; prints nothing.
function _nexus_backup_file() {
    local file="$1"
    local name="$2"
    local backup_root="$3"
    if [ -z "$NEXUS_LAST_BACKUP_DIR" ]; then
        if ! mkdir -p -- "$backup_root" ||
           ! NEXUS_LAST_BACKUP_DIR=$(mktemp -d "$backup_root/$(date '+%Y%m%d-%H%M%S').XXXXXX"); then
            NEXUS_LAST_BACKUP_DIR=""
            log_error "Cannot create a backup directory in $backup_root - nothing deployed."
            return 1
        fi
    fi
    if [ -e "$NEXUS_LAST_BACKUP_DIR/$name" ] || [ -L "$NEXUS_LAST_BACKUP_DIR/$name" ]; then
        log_error "Backup target already exists: $NEXUS_LAST_BACKUP_DIR/$name - nothing deployed."
        return 1
    fi
    if ! cp -p -- "$file" "$NEXUS_LAST_BACKUP_DIR/$name" ||
       ! cmp -s -- "$file" "$NEXUS_LAST_BACKUP_DIR/$name"; then
        log_error "Backup of $file failed - nothing deployed."
        return 1
    fi
    return 0
}

# Deploys the payload according to the plan. REPLACE=yes overwrites files that
# differ (after a verified backup); otherwise the new version is written next
# to the active file as <file>.v<VERSION>.new and the active file stays.
# A .new file from an earlier run is never overwritten silently: the user may
# have merged machine settings into it as the install instructions suggest.
# If it differs from the payload it gets a verified backup first.
# Sets NEXUS_LAST_BACKUP_DIR, NEXUS_LAST_NEW_FILES, NEXUS_LAST_REPLACED_FILES
# and NEXUS_LAST_NEW_BACKUPS (backup paths of overwritten .new files).
function _nexus_deploy_payload() {
    local src_dir="$1"
    local nexus_dir="$2"
    local backup_root="$3"
    local replace="$4"
    local version="$5"
    local f dst stage i rc
    local -a stages=() targets=()

    NEXUS_LAST_BACKUP_DIR=""
    NEXUS_LAST_NEW_FILES=""
    NEXUS_LAST_REPLACED_FILES=""
    NEXUS_LAST_NEW_BACKUPS=""

    if ! mkdir -p -- "$nexus_dir"; then
        log_error "Cannot create $nexus_dir"
        return 1
    fi

    for f in $NEXUS_PLAN_NEW $NEXUS_PLAN_DIFF; do
        dst="$nexus_dir/$f"
        if [ -e "$dst" ] && [ "$replace" != "yes" ]; then
            dst="$nexus_dir/$f.v$version.new"
            if [ -L "$dst" ] || { [ -e "$dst" ] && [ ! -f "$dst" ]; }; then
                log_error "Not a regular file: $dst - nothing deployed."
                return 1
            fi
            if [ -f "$dst" ]; then
                rc=0
                cmp -s -- "$src_dir/$f" "$dst" || rc=$?
                case "$rc" in
                    0) ;;
                    1)
                        _nexus_backup_file "$dst" "$f.v$version.new.bak" "$backup_root" || return 1
                        NEXUS_LAST_NEW_BACKUPS="$NEXUS_LAST_NEW_BACKUPS $NEXUS_LAST_BACKUP_DIR/$f.v$version.new.bak"
                        ;;
                    *) log_error "Cannot read $dst - nothing deployed."; return 1 ;;
                esac
            fi
        elif [ -e "$dst" ]; then
            _nexus_backup_file "$dst" "$f.bak" "$backup_root" || return 1
            NEXUS_LAST_REPLACED_FILES="$NEXUS_LAST_REPLACED_FILES $dst"
        fi
        if ! stage=$(_nexus_stage_payload "$src_dir/$f" "$dst"); then
            log_error "Staging $f failed - nothing deployed."
            return 1
        fi
        _nexus_register_tmp "$stage"
        stages+=("$stage")
        targets+=("$dst")
    done

    i=0
    while [ "$i" -lt "${#stages[@]}" ]; do
        if ! mv -f -- "${stages[$i]}" "${targets[$i]}"; then
            log_error "Cannot move ${targets[$i]} into place."
            return 1
        fi
        case "${targets[$i]}" in
            *.new) NEXUS_LAST_NEW_FILES="$NEXUS_LAST_NEW_FILES ${targets[$i]}" ;;
        esac
        i=$((i + 1))
    done
    return 0
}

# ------------------------------------------------------------------------------
# Install
# ------------------------------------------------------------------------------
function do_install_nexus() {
    local rc=0
    _nexus_install_run || rc=$?
    _nexus_report_stopped
    _nexus_pause
    return "$rc"
}

function _nexus_install_run() {
    draw_header "INSTALL NEXUS A.Z.M."
    echo ""
    echo "  NEXUS A.Z.M. replaces the manual first-layer routine:"
    echo ""
    echo "    Thermal pre-flight  - probing at a fixed 150 C setpoint"
    echo "    Nozzle scrubbing    - before the authoritative Z reference"
    echo "    Dynamic Z-offset    - computed from nozzle, layer, material, temp"
    echo "    Adaptive mesh       - probes the object area, not the whole bed"
    echo "    Adaptive purge      - volumetric line next to the bounding box"
    echo ""

    local cfg_dir="$HOME/printer_data/config"
    if [ ! -d "$cfg_dir" ]; then
        log_error "Config directory not found at $cfg_dir"
        return 1
    fi
    _nexus_locked "$cfg_dir" _nexus_install_locked "$cfg_dir"
}

function _nexus_install_locked() {
    local cfg_dir="$1"
    local nexus_dir="$cfg_dir/$NEXUS_CFG_SUBDIR"
    local pcfg="$cfg_dir/printer.cfg"
    local src_dir="$CONFIGS_DIR/$NEXUS_CFG_SUBDIR"
    local backup_root="$cfg_dir/$NEXUS_BACKUP_SUBDIR"
    local version replace="no" edit_pcfg=0 f

    # --- Preflight: everything is checked before anything is written ------
    _nexus_check_pcfg "$pcfg" || return 1
    _nexus_check_layout "$pcfg" || return 1
    _nexus_check_dir "$nexus_dir" || return 1
    _nexus_check_dir "$backup_root" || return 1
    if ! version=$(_nexus_payload_version "$src_dir/nexus_azm.cfg"); then
        log_error "Payload missing or without a valid variable_version: $src_dir/nexus_azm.cfg"
        return 1
    fi
    _nexus_payload_plan "$src_dir" "$nexus_dir" || return 1
    [ "$NEXUS_S_MB" -eq 0 ] && edit_pcfg=1

    # --- Lifecycle conflict -------------------------------------------------
    # KATANA-FLOW and NEXUS both own the print lifecycle. Running both is not
    # a crash, but the slicer must call exactly one entry point - otherwise the
    # machine homes, heats and purges twice per job.
    if [ -d "$cfg_dir/katana_flow" ]; then
        log_warn "KATANA-FLOW is installed and also owns the print lifecycle."
        echo ""
        echo "  Both can coexist in printer.cfg, but the slicer start G-code"
        echo "  must call exactly ONE of them:"
        echo ""
        echo "    FLOW_START ...        (KATANA-FLOW)"
        echo "    NEXUS_START_PRINT ... (NEXUS A.Z.M.)"
        echo ""
    fi

    # --- Prerequisites ------------------------------------------------------
    local missing=""
    _nexus_has_section "$pcfg" "exclude_object" || missing="$missing [exclude_object]"
    _nexus_has_section "$pcfg" "bed_mesh"       || missing="$missing [bed_mesh]"
    if [ -n "$missing" ]; then
        log_warn "Missing in printer.cfg:$missing"
        echo ""
        echo "  NEXUS installs anyway and falls back to a full-bed mesh and a"
        echo "  corner purge, but the adaptive modules stay inactive until the"
        echo "  sections above exist."
        echo ""
    fi

    if ! _nexus_ask_yn "  Install NEXUS A.Z.M. v$version? [y/N]: "; then
        return 2
    fi

    # --- Klipper must be stopped before printer.cfg is rewritten -----------
    if [ "$edit_pcfg" -eq 1 ]; then
        _nexus_require_klipper_stopped "$pcfg" || return 1
    fi

    # --- An edited config is never replaced silently -----------------------
    if [ -n "$NEXUS_PLAN_DIFF" ]; then
        log_warn "Your installed NEXUS config differs from the v$version payload:"
        for f in $NEXUS_PLAN_DIFF; do
            echo "    $nexus_dir/$f"
        done
        echo ""
        echo "  It may hold machine-specific values in [gcode_macro _NEXUS_AZM_CONF]"
        echo "  (brush position, mesh spacing, offset coefficients, ...)."
        echo "  Default: keep it active and write v$version next to it."
        if _nexus_ask_destructive "  Replace it with v$version instead (a backup is kept)? [y/N]: " overwrite; then
            replace="yes"
        fi
    fi

    if [ "$edit_pcfg" -eq 1 ]; then
        _nexus_snapshot_pcfg "$pcfg" "$cfg_dir/$NEXUS_PCFG_BAK_INSTALL" || {
            echo "  Nothing installed."
            return 1
        }
    fi

    # --- Writes ---------------------------------------------------------------
    log_info "Deploying NEXUS A.Z.M. macros..."
    if ! _nexus_deploy_payload "$src_dir" "$nexus_dir" "$backup_root" "$replace" "$version"; then
        log_error "Deployment failed. The previously installed files are unchanged."
        return 1
    fi
    if [ -n "$NEXUS_LAST_REPLACED_FILES" ]; then
        log_warn "Your previous NEXUS config was replaced by v$version."
        echo "  Backup: $NEXUS_LAST_BACKUP_DIR"
        echo "  Re-apply your machine-specific values in [gcode_macro _NEXUS_AZM_CONF]"
        echo "  from the backup before the next print."
        echo ""
    fi
    if [ -n "$NEXUS_LAST_NEW_FILES" ]; then
        log_warn "Your NEXUS config was kept active - NOT replaced."
        for f in $NEXUS_LAST_NEW_FILES; do
            echo "  New version written next to it: $f"
        done
        for f in $NEXUS_LAST_NEW_BACKUPS; do
            echo "  The previous .new file differed from v$version (edited?) and was"
            echo "  backed up before it was overwritten: $f"
        done
        echo "  Klipper does not load it (the name does not end in .cfg). To update:"
        echo "    1) diff $nexus_dir/nexus_azm.cfg $nexus_dir/nexus_azm.cfg.v$version.new"
        echo "    2) copy your variable_* values of [gcode_macro _NEXUS_AZM_CONF]"
        echo "       into the .new file"
        echo "    3) mv $nexus_dir/nexus_azm.cfg.v$version.new $nexus_dir/nexus_azm.cfg"
        echo "  Or re-run the install and answer 'y' to the replace question."
        echo ""
    fi

    if [ "$edit_pcfg" -eq 1 ]; then
        if [ "$NEXUS_S_MA" -gt 0 ]; then
            log_warn "The NEXUS include sits below the SAVE_CONFIG block (older KATANA)."
            echo "  Klipper ignores all saved calibration in that state. Moving it"
            echo "  in front of the block."
        fi
        if ! _nexus_rewrite_cfg "$pcfg" "$cfg_dir/$NEXUS_PCFG_BAK_INSTALL" _nexus_render_insert; then
            log_error "printer.cfg left unchanged. Macros are deployed; re-run the install to add the include."
            return 1
        fi
        log_info "Include placed in printer.cfg (backup: $NEXUS_PCFG_BAK_INSTALL)"
    else
        log_info "NEXUS A.Z.M. already included in printer.cfg"
    fi

    log_success "NEXUS A.Z.M. installed!"
    echo ""
    echo "  1) RESTART Klipper"
    echo "  2) Validate the installation:    NEXUS_AZM_SELFTEST"
    echo "  3) Adjust [gcode_macro _NEXUS_AZM_CONF] to the machine"
    echo "     (brush position, mesh spacing, offset model coefficients)"
    echo "  4) Arm the commissioning dry run: NEXUS_AZM_DRYRUN ENABLE=1"
    echo "     Start a real sliced job - NEXUS reports the complete plan"
    echo "     (mesh window, offset terms, purge placement) and aborts"
    echo "     without any motion or heating. Disable with ENABLE=0."
    echo "  5) TAP / switch-type [probe] only: measure z_sensor_travel"
    echo "     with NEXUS_AUTOTAP_CALIBRATE (persisted if [save_variables]"
    echo "     exists, otherwise valid for the current session only)."
    echo ""
    echo "  Slicer Start G-Code:"
    echo "    NEXUS_START_PRINT BED=[first_layer_bed_temperature] \\"
    echo "      EXTRUDER=[first_layer_temperature] NOZZLE=[nozzle_diameter] \\"
    echo "      LAYER=[first_layer_height] MATERIAL=[filament_type]"
    echo ""
    echo "  Slicer End G-Code:"
    echo "    NEXUS_END_PRINT"
    echo ""
    return 0
}

# ------------------------------------------------------------------------------
# KAMP migration layer
#
# Forwards LINE_PURGE, VORON_PURGE, SMART_PARK and ADAPTIVE_BED_MESH to their
# NEXUS equivalents so existing slicer profiles keep working during a
# migration. Klipper rejects duplicate macro names, so this must never be
# deployed while KAMP is still included - the check below is not cosmetic, it
# prevents a config that fails to start.
# ------------------------------------------------------------------------------
function do_toggle_kamp_compat() {
    local rc=0
    draw_header "KAMP MIGRATION LAYER"
    local cfg_dir="$HOME/printer_data/config"
    echo ""
    if [ ! -d "$cfg_dir" ]; then
        log_error "Config directory not found at $cfg_dir"
        rc=1
    else
        _nexus_locked "$cfg_dir" _nexus_compat_locked "$cfg_dir" || rc=$?
    fi
    _nexus_pause
    return "$rc"
}

function _nexus_compat_locked() {
    local cfg_dir="$1"
    local nexus_dir="$cfg_dir/$NEXUS_CFG_SUBDIR"
    local pcfg="$cfg_dir/printer.cfg"
    local src="$CONFIGS_DIR/$NEXUS_CFG_SUBDIR/$NEXUS_COMPAT_FILE"
    local dst="$nexus_dir/$NEXUS_COMPAT_FILE"
    local spec explicit="" stage f

    _nexus_check_pcfg "$pcfg" || return 1
    _nexus_check_layout "$pcfg" || return 1
    _nexus_check_dir "$nexus_dir" || return 1

    if [ -f "$dst" ]; then
        echo "  The migration layer is installed."
        echo ""
        # Deleting a file that is included by name (no glob) leaves Klipper
        # unable to start. Only the managed glob include tolerates it.
        if ! spec=$(_nexus_managed_specs "$pcfg"); then
            log_error "Cannot read printer.cfg."
            return 1
        fi
        while IFS= read -r f; do
            case "$f" in
                *'*'*|*'?'*|*'['*) ;;
                *"$NEXUS_COMPAT_FILE"*) explicit="$explicit [include $f]" ;;
            esac
        done <<EOF
$spec
EOF
        if [ -n "$explicit" ]; then
            log_error "printer.cfg includes the migration layer by name:$explicit"
            echo "  Klipper fails to start when that file is missing. Remove the line"
            echo "  manually (the [include $NEXUS_CFG_SUBDIR/*.cfg] glob stays), then retry."
            return 1
        fi
        _nexus_check_other_refs "$cfg_dir" || return 1
        if ! _nexus_ask_destructive "  Remove it? [y/N]: " uninstall; then
            return 2
        fi
        if ! rm -f -- "$dst"; then
            log_error "Cannot remove $dst"
            return 1
        fi
        log_success "Migration layer removed. Slicer profiles must now call NEXUS_START_PRINT."
        return 0
    fi

    if [ ! -d "$nexus_dir" ]; then
        log_error "Install NEXUS A.Z.M. first."
        return 1
    fi

    # KAMP still active -> duplicate macro names -> Klipper refuses to start.
    if grep -qiE "^[[:space:]]*\[include[[:space:]]+.*KAMP" "$pcfg"; then
        log_error "KAMP is still included in printer.cfg."
        echo ""
        echo "  Klipper rejects duplicate macro names. Remove the KAMP include"
        echo "  first, then install this layer."
        echo ""
        return 1
    fi

    echo "  Forwards the KAMP entry points to NEXUS:"
    echo ""
    echo "    LINE_PURGE        -> NEXUS_ADAPTIVE_PURGE PATTERN=line"
    echo "    VORON_PURGE       -> NEXUS_ADAPTIVE_PURGE PATTERN=double"
    echo "    SMART_PARK        -> NEXUS_SMART_PARK"
    echo "    ADAPTIVE_BED_MESH -> NEXUS_ADAPTIVE_MESH"
    echo ""
    echo "  Existing slicer profiles keep working while the machine is"
    echo "  migrated. Remove the layer once they call NEXUS_START_PRINT."
    echo ""

    if [ ! -f "$src" ]; then
        log_error "Missing: $src"
        return 1
    fi
    if ! _nexus_ask_yn "  Install? [y/N]: "; then
        return 2
    fi
    if ! stage=$(_nexus_stage_payload "$src" "$dst"); then
        log_error "Staging $NEXUS_COMPAT_FILE failed - nothing installed."
        return 1
    fi
    _nexus_register_tmp "$stage"
    if ! mv -f -- "$stage" "$dst"; then
        log_error "Copy failed: $src -> $dst"
        return 1
    fi
    log_success "Migration layer installed. RESTART Klipper, then KAMP_MIGRATION_STATUS."
    return 0
}

# ------------------------------------------------------------------------------
# Remove
# ------------------------------------------------------------------------------
function do_remove_nexus() {
    local rc=0
    _nexus_remove_run || rc=$?
    _nexus_report_stopped
    _nexus_pause
    return "$rc"
}

function _nexus_remove_run() {
    draw_header "REMOVE NEXUS A.Z.M."
    echo ""
    log_warn "The slicer start G-code must be switched back before the next job."
    echo ""
    if ! _nexus_ask_destructive "  Remove NEXUS A.Z.M. completely? [y/N]: " uninstall; then
        return 2
    fi

    local cfg_dir="$HOME/printer_data/config"
    if [ ! -d "$cfg_dir" ]; then
        log_error "Config directory not found at $cfg_dir - nothing removed."
        return 1
    fi
    _nexus_locked "$cfg_dir" _nexus_remove_locked "$cfg_dir"
}

function _nexus_remove_locked() {
    local cfg_dir="$1"
    local nexus_dir="$cfg_dir/$NEXUS_CFG_SUBDIR"
    local pcfg="$cfg_dir/printer.cfg"

    # Every include into the NEXUS directory must be gone before the directory
    # is deleted: an include of a missing file leaves Klipper unable to start.
    # KATANA rewrites only the managed lines of printer.cfg; anything it cannot
    # interpret, here or in any other file, aborts the removal.
    _nexus_check_pcfg "$pcfg" || { echo "  Nothing removed."; return 1; }
    _nexus_check_layout "$pcfg" || return 1
    if [ -L "$nexus_dir" ]; then
        log_error "$nexus_dir is a symlink - remove it manually. Nothing removed."
        return 1
    fi
    _nexus_check_other_refs "$cfg_dir" || return 1

    if [ $((NEXUS_S_MB + NEXUS_S_MA + NEXUS_S_MK)) -gt 0 ]; then
        _nexus_require_klipper_stopped "$pcfg" || return 1
        log_info "Cleaning printer.cfg..."
        _nexus_snapshot_pcfg "$pcfg" "$cfg_dir/$NEXUS_PCFG_BAK_REMOVE" || {
            echo "  Nothing removed."
            return 1
        }
        if ! _nexus_rewrite_cfg "$pcfg" "$cfg_dir/$NEXUS_PCFG_BAK_REMOVE" _nexus_render_strip; then
            log_error "printer.cfg left unchanged - nothing removed."
            return 1
        fi
        if ! _nexus_verify_stripped "$pcfg"; then
            log_error "printer.cfg still includes $NEXUS_CFG_SUBDIR/ - macros NOT removed."
            echo "  Restore from $NEXUS_PCFG_BAK_REMOVE if needed."
            return 1
        fi
        log_success "printer.cfg cleaned (backup: $NEXUS_PCFG_BAK_REMOVE)"
    fi

    log_info "Removing config files..."
    if ! rm -rf -- "$nexus_dir"; then
        log_error "Cannot remove $nexus_dir"
        return 1
    fi

    log_success "NEXUS A.Z.M. removed!"
    return 0
}
