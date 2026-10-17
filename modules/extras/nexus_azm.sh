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
# ==============================================================================

NEXUS_FILES="nexus_azm.cfg"
NEXUS_CFG_SUBDIR="nexus_azm"
NEXUS_COMPAT_FILE="nexus_kamp_compat.cfg"
NEXUS_MARKER="# --- NEXUS A.Z.M. ---"
# Previous payload files are kept here on reinstall. Outside $NEXUS_CFG_SUBDIR
# and with a .bak suffix, so no [include nexus_azm/*.cfg] can ever load them.
NEXUS_BACKUP_SUBDIR="nexus_azm_backups"

# An active include that resolves into the NEXUS directory: wildcard or explicit
# file, relative ("nexus_azm/", "./nexus_azm/") or absolute path, whitespace
# tolerant, optional trailing comment. Klipper strips "#..." before it parses a
# section header, so a '#' before the closing ']' means the line is no include.
NEXUS_INCLUDE_RE="^[[:space:]]*\[[[:space:]]*include[[:space:]]+([^]#]*/)?${NEXUS_CFG_SUBDIR}/[^]#]*\]"

function install_nexus_azm() {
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
        read -r -p "  >> COMMAND: " ch

        case $ch in
            1) do_install_nexus ;;
            2) do_show_nexus_requirements ;;
            3) do_toggle_kamp_compat ;;
            4) do_remove_nexus ;;
            [bB]) return ;;
            *) log_error "Invalid Selection" ;;
        esac
    done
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
    read -r -p "  Press Enter..."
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
# printer.cfg rewrite primitives
#
# printer.cfg is never edited in place. Every change follows one sequence:
#
#   1. snapshot  - the caller copies printer.cfg to its backup file; that copy
#                  is the single read every later step works from
#   2. stage     - a temp file in the SAME directory, created with cp -p so it
#                  carries the mode (and owner where permitted) of printer.cfg
#   3. render    - the new content is written into the staged file only
#   4. verify    - non-empty, SAVE_CONFIG block byte-identical, mode/owner
#                  equal, printer.cfg unchanged since the snapshot
#   5. rename    - mv into place, atomic within one filesystem
#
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

# stdin -> stdout without the NEXUS marker and without any active include into
# the NEXUS directory. Comments that merely mention NEXUS stay.
# grep -v exits 1 when every line was filtered out; only >1 is an error.
function _nexus_strip_filter() {
    grep -vF -- "$NEXUS_MARKER" | grep -vE -- "$NEXUS_INCLUDE_RE"
    local -a pst=("${PIPESTATUS[@]}")
    [ "${pst[0]}" -le 1 ] && [ "${pst[1]}" -le 1 ]
}

# Does FILE contain a NEXUS marker or include line? 0 = yes, 1 = no, 2 = error.
function _nexus_has_lines() {
    local rc=0
    grep -qE -- "$NEXUS_INCLUDE_RE" "$1" || rc=$?
    [ "$rc" -eq 0 ] && return 0
    [ "$rc" -eq 1 ] || return 2
    rc=0
    grep -qF -- "$NEXUS_MARKER" "$1" || rc=$?
    return "$rc"
}

# Where are the active NEXUS includes of FILE relative to its SAVE_CONFIG
# header? Prints none | before | after | both.
function _nexus_include_position() {
    local n lines rc=0
    n=$(_nexus_autosave_line "$1") || return 1
    lines=$(grep -nE -- "$NEXUS_INCLUDE_RE" "$1") || rc=$?
    [ "$rc" -le 1 ] || return 1
    printf '%s\n' "$lines" | awk -F: -v n="${n:-0}" '
        $1 == "" { next }
        { if (n > 0 && $1 + 0 > n + 0) a = 1; else b = 1 }
        END { print (a && b) ? "both" : (a ? "after" : (b ? "before" : "none")) }'
}

# Prints the SAVE_CONFIG tail of FILE from line N on: verbatim, or - only when
# it carries stray NEXUS lines - with exactly those lines dropped.
function _nexus_clean_tail() {
    local file="$1"
    local n="$2"
    local rc=0
    grep -qE -- "$NEXUS_INCLUDE_RE" < <(tail -n "+$n" "$file") || rc=$?
    if [ "$rc" -eq 1 ]; then
        rc=0
        grep -qF -- "$NEXUS_MARKER" < <(tail -n "+$n" "$file") || rc=$?
    fi
    case "$rc" in
        0) tail -n "+$n" "$file" | _nexus_strip_filter ;;
        1) tail -n "+$n" "$file" ;;
        *) return 1 ;;
    esac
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
            printf '\n%s\n%s\n\n' "$NEXUS_MARKER" "[include $NEXUS_CFG_SUBDIR/*.cfg]" &&
            _nexus_clean_tail "$src" "$n"
        } > "$out" || return 1
    else
        # grep in the filter terminates an unterminated last line, so the
        # include can never be glued onto it.
        {
            _nexus_strip_filter < "$src" &&
            printf '\n%s\n%s\n' "$NEXUS_MARKER" "[include $NEXUS_CFG_SUBDIR/*.cfg]"
        } > "$out" || return 1
    fi
    [ "$(grep -cE -- "$NEXUS_INCLUDE_RE" "$out")" -eq 1 ]
}

# Renders SRC into OUT without the NEXUS marker and without any active include
# into the NEXUS directory, in front of and below the SAVE_CONFIG header.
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
    ! grep -qE -- "$NEXUS_INCLUDE_RE" "$out"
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

# Deploys the payload. An existing file that differs from the payload is
# backed up first; every new file is staged next to its destination, verified
# and renamed into place. Sets NEXUS_LAST_BACKUP_DIR when a backup was made.
function _nexus_deploy_payload() {
    local src_dir="$1"
    local nexus_dir="$2"
    local backup_root="$3"
    local f dst stage
    local -a staged=()

    NEXUS_LAST_BACKUP_DIR=""

    # Validate every source before anything on the printer is touched.
    for f in $NEXUS_FILES; do
        if [ ! -f "$src_dir/$f" ]; then
            log_error "Missing: $src_dir/$f"
            return 1
        fi
        if [ -e "$nexus_dir/$f" ] && [ ! -f "$nexus_dir/$f" ]; then
            log_error "Not a regular file: $nexus_dir/$f"
            return 1
        fi
    done

    for f in $NEXUS_FILES; do
        dst="$nexus_dir/$f"
        if [ -f "$dst" ] && cmp -s "$src_dir/$f" "$dst"; then
            continue
        fi
        if [ -f "$dst" ]; then
            if [ -z "$NEXUS_LAST_BACKUP_DIR" ]; then
                if ! mkdir -p "$backup_root" ||
                   ! NEXUS_LAST_BACKUP_DIR=$(mktemp -d "$backup_root/$(date '+%Y%m%d-%H%M%S').XXXXXX"); then
                    NEXUS_LAST_BACKUP_DIR=""
                    log_error "Cannot create a backup directory in $backup_root"
                    _nexus_discard_staged "$nexus_dir" "${staged[@]}"
                    return 1
                fi
            fi
            if ! cp -p -- "$dst" "$NEXUS_LAST_BACKUP_DIR/$f.bak" ||
               ! cmp -s "$dst" "$NEXUS_LAST_BACKUP_DIR/$f.bak"; then
                log_error "Backup of $dst failed - nothing deployed."
                _nexus_discard_staged "$nexus_dir" "${staged[@]}"
                return 1
            fi
        fi
        stage="$nexus_dir/.$f.katana.$$"
        # An existing file keeps its mode: copy it first, then replace content.
        local staged_ok=1
        if [ -f "$dst" ]; then
            { cp -p -- "$dst" "$stage" && cat -- "$src_dir/$f" > "$stage"; } || staged_ok=0
        else
            cp -- "$src_dir/$f" "$stage" || staged_ok=0
        fi
        if [ "$staged_ok" -eq 0 ] || ! cmp -s "$src_dir/$f" "$stage"; then
            rm -f -- "$stage"
            log_error "Staging $f failed - nothing deployed."
            _nexus_discard_staged "$nexus_dir" "${staged[@]}"
            return 1
        fi
        staged+=("$f")
    done

    for f in "${staged[@]}"; do
        if ! mv -f -- "$nexus_dir/.$f.katana.$$" "$nexus_dir/$f"; then
            log_error "Cannot move $f into place."
            _nexus_discard_staged "$nexus_dir" "${staged[@]}"
            return 1
        fi
    done
}

function _nexus_discard_staged() {
    local nexus_dir="$1"
    shift
    local f
    for f in "$@"; do
        rm -f -- "$nexus_dir/.$f.katana.$$"
    done
}

# ------------------------------------------------------------------------------
# Install
# ------------------------------------------------------------------------------
function do_install_nexus() {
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
    local nexus_dir="$cfg_dir/$NEXUS_CFG_SUBDIR"
    local pcfg="$cfg_dir/printer.cfg"
    local src_dir="$CONFIGS_DIR/$NEXUS_CFG_SUBDIR"

    if [ ! -d "$cfg_dir" ]; then
        log_error "Config directory not found at $cfg_dir"
        read -r -p "  Press Enter..."
        return
    fi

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

    read -r -p "  Install? [y/N]: " yn
    if [[ ! "$yn" =~ ^[yY]$ ]]; then return; fi

    if [ -L "$pcfg" ]; then
        log_error "printer.cfg is a symlink - KATANA does not rewrite it. Nothing installed."
        echo "  Add manually, ABOVE any SAVE_CONFIG block: [include $NEXUS_CFG_SUBDIR/*.cfg]"
        read -r -p "  Press Enter..."
        return
    fi

    if ! mkdir -p "$nexus_dir"; then
        log_error "Cannot create $nexus_dir"
        read -r -p "  Press Enter..."
        return
    fi

    log_info "Deploying NEXUS A.Z.M. macros..."
    if ! _nexus_deploy_payload "$src_dir" "$nexus_dir" "$cfg_dir/$NEXUS_BACKUP_SUBDIR"; then
        log_error "Deployment failed. The previously installed files are unchanged."
        read -r -p "  Press Enter..."
        return
    fi
    if [ -n "$NEXUS_LAST_BACKUP_DIR" ]; then
        log_warn "Your previous NEXUS config was replaced by the new payload."
        echo "  Backup: $NEXUS_LAST_BACKUP_DIR"
        echo "  Machine-specific values in [gcode_macro _NEXUS_AZM_CONF] (brush"
        echo "  position, mesh spacing, offset coefficients, ...) are NOT carried"
        echo "  over - re-apply them from the backup before the next print."
        echo ""
    fi

    if [ -f "$pcfg" ]; then
        # Only an actual include line counts. A comment that merely mentions
        # the directory must not suppress the include.
        local inc_pos
        if ! inc_pos=$(_nexus_include_position "$pcfg"); then
            log_error "Cannot read printer.cfg - printer.cfg left unchanged."
            read -r -p "  Press Enter..."
            return
        fi
        if [ "$inc_pos" = "after" ]; then
            log_warn "The NEXUS include sits below the SAVE_CONFIG block (older KATANA)."
            echo "  Klipper ignores all saved calibration in that state. Moving it"
            echo "  in front of the block."
        fi
        if [ "$inc_pos" = "before" ]; then
            log_warn "NEXUS A.Z.M. already included in printer.cfg"
        elif [ "$inc_pos" = "both" ]; then
            log_error "printer.cfg includes $NEXUS_CFG_SUBDIR/ above AND below the SAVE_CONFIG block."
            echo "  Klipper ignores all saved calibration while a regular line follows"
            echo "  the SAVE_CONFIG header. Delete the include below the header manually."
            read -r -p "  Press Enter..."
            return
        elif ! cp "$pcfg" "$pcfg.bak.nexusazm"; then
            log_error "Backup of printer.cfg failed - printer.cfg left unchanged."
            echo "  Add manually, ABOVE any SAVE_CONFIG block: [include $NEXUS_CFG_SUBDIR/*.cfg]"
            read -r -p "  Press Enter..."
            return
        elif ! _nexus_rewrite_cfg "$pcfg" "$pcfg.bak.nexusazm" _nexus_render_insert; then
            log_error "printer.cfg left unchanged. Macros are deployed; re-run the install to add the include."
            read -r -p "  Press Enter..."
            return
        else
            log_info "Include placed in printer.cfg (backup: printer.cfg.bak.nexusazm)"
        fi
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
    read -r -p "  Press Enter..."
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
    draw_header "KAMP MIGRATION LAYER"

    local cfg_dir="$HOME/printer_data/config"
    local nexus_dir="$cfg_dir/$NEXUS_CFG_SUBDIR"
    local pcfg="$cfg_dir/printer.cfg"
    local src="$CONFIGS_DIR/$NEXUS_CFG_SUBDIR/$NEXUS_COMPAT_FILE"
    local dst="$nexus_dir/$NEXUS_COMPAT_FILE"

    echo ""
    if [ -f "$dst" ]; then
        echo "  The migration layer is installed."
        echo ""
        read -r -p "  Remove it? [y/N]: " yn
        if [[ "$yn" =~ ^[yY]$ ]]; then
            if rm -f "$dst"; then
                log_success "Migration layer removed. Slicer profiles must now call NEXUS_START_PRINT."
            else
                log_error "Cannot remove $dst"
            fi
        fi
        read -r -p "  Press Enter..."
        return
    fi

    if [ ! -d "$nexus_dir" ]; then
        log_error "Install NEXUS A.Z.M. first."
        read -r -p "  Press Enter..."
        return
    fi

    # KAMP still active -> duplicate macro names -> Klipper refuses to start.
    if [ -f "$pcfg" ] && grep -qiE "^[[:space:]]*\[include[[:space:]]+.*KAMP" "$pcfg"; then
        log_error "KAMP is still included in printer.cfg."
        echo ""
        echo "  Klipper rejects duplicate macro names. Remove the KAMP include"
        echo "  first, then install this layer."
        echo ""
        read -r -p "  Press Enter..."
        return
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
    read -r -p "  Install? [y/N]: " yn
    if [[ ! "$yn" =~ ^[yY]$ ]]; then return; fi

    if [ ! -f "$src" ]; then
        log_error "Missing: $src"
        read -r -p "  Press Enter..."
        return
    fi

    if ! cp "$src" "$dst"; then
        log_error "Copy failed: $src -> $dst"
        read -r -p "  Press Enter..."
        return
    fi
    log_success "Migration layer installed. RESTART Klipper, then KAMP_MIGRATION_STATUS."
    read -r -p "  Press Enter..."
}

# ------------------------------------------------------------------------------
# Remove
# ------------------------------------------------------------------------------
function do_remove_nexus() {
    draw_header "REMOVE NEXUS A.Z.M."
    echo ""
    log_warn "The slicer start G-code must be switched back before the next job."
    echo ""
    read -r -p "  Remove NEXUS A.Z.M. completely? [y/N]: " yn

    if [[ ! "$yn" =~ ^[yY]$ ]]; then return; fi

    local cfg_dir="$HOME/printer_data/config"
    local nexus_dir="$cfg_dir/$NEXUS_CFG_SUBDIR"
    local pcfg="$cfg_dir/printer.cfg"

    if [ ! -d "$cfg_dir" ]; then
        log_error "Config directory not found at $cfg_dir - nothing removed."
        read -r -p "  Press Enter..."
        return
    fi

    # Every active include into the NEXUS directory is removed before the
    # directory is deleted: an include pointing at a missing file or an empty
    # glob target leaves Klipper unable to start. KATANA only rewrites
    # printer.cfg; a reference in any other config file aborts the removal.
    if [ -L "$pcfg" ]; then
        log_error "printer.cfg is a symlink - KATANA does not rewrite it. Nothing removed."
        echo "  Remove every [include $NEXUS_CFG_SUBDIR/...] line manually, then retry."
        read -r -p "  Press Enter..."
        return
    fi

    # Klipper's own SAVE_CONFIG backups (printer-YYYYMMDD_HHMMSS.cfg) are never
    # loaded and therefore do not block the removal.
    # grep exits 1 when nothing matches; only >1 is an error.
    local others
    local scan_rc=0
    others=$(grep -rlE --include='*.cfg' \
                --exclude='printer.cfg' --exclude='printer-[0-9]*_[0-9]*.cfg' \
                --exclude-dir="$NEXUS_CFG_SUBDIR" --exclude-dir="$NEXUS_BACKUP_SUBDIR" \
                -- "$NEXUS_INCLUDE_RE" "$cfg_dir") || scan_rc=$?
    if [ "$scan_rc" -gt 1 ]; then
        log_error "Cannot scan $cfg_dir for NEXUS includes - nothing removed."
        read -r -p "  Press Enter..."
        return
    fi
    if [ -n "$others" ]; then
        log_error "Other config files include $NEXUS_CFG_SUBDIR/ - nothing removed."
        echo ""
        printf '%s\n' "$others" | while IFS= read -r f; do
            echo "    $f"
            grep -nE -- "$NEXUS_INCLUDE_RE" "$f" | sed 's/^/        line /'
        done
        echo ""
        echo "  Remove these include lines manually, then retry."
        read -r -p "  Press Enter..."
        return
    fi

    local has_lines=1
    if [ -f "$pcfg" ]; then
        has_lines=0
        _nexus_has_lines "$pcfg" || has_lines=$?
    fi
    if [ "$has_lines" -gt 1 ]; then
        log_error "Cannot read printer.cfg - nothing removed."
        read -r -p "  Press Enter..."
        return
    fi
    if [ "$has_lines" -eq 0 ]; then
        log_info "Cleaning printer.cfg..."
        if ! cp "$pcfg" "$pcfg.bak.nexusazm.remove"; then
            log_error "Backup of printer.cfg failed - nothing removed."
            read -r -p "  Press Enter..."
            return
        fi
        # Only the marker and include lines into the NEXUS directory are
        # removed. Comments that mention the module stay.
        if ! _nexus_rewrite_cfg "$pcfg" "$pcfg.bak.nexusazm.remove" _nexus_render_strip; then
            log_error "printer.cfg left unchanged - nothing removed."
            read -r -p "  Press Enter..."
            return
        fi
        if grep -qE -- "$NEXUS_INCLUDE_RE" "$pcfg"; then
            log_error "printer.cfg still includes $NEXUS_CFG_SUBDIR/ - macros NOT removed."
            echo "  Restore from printer.cfg.bak.nexusazm.remove if needed."
            read -r -p "  Press Enter..."
            return
        fi
        log_success "printer.cfg cleaned (backup: printer.cfg.bak.nexusazm.remove)"
    fi

    log_info "Removing config files..."
    if ! rm -rf "$nexus_dir"; then
        log_error "Cannot remove $nexus_dir"
        read -r -p "  Press Enter..."
        return
    fi

    log_success "NEXUS A.Z.M. removed!"
    read -r -p "  Press Enter..."
}
