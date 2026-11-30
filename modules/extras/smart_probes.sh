#!/bin/bash
# ==============================================================================
# KATANA MODULE: SMART PROBES
# Implementations for: Beacon, Cartographer, BTT Eddy, Bed Distance Sensor
# ==============================================================================

if [ -z "$KATANA_ROOT" ]; then
    KATANA_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
    source "$KATANA_ROOT/core/logging.sh"
    source "$KATANA_ROOT/modules/system/moonraker_update_manager.sh"
fi

# Upstream sources, kept in one place so a moved repository is fixed once.
# github.com/beacon3d/BeaconKlipper, which KATANA used to clone, no longer exists.
KATANA_BEACON_ORIGIN="https://github.com/beacon3d/beacon_klipper.git"
KATANA_CARTOGRAPHER_ORIGIN="https://github.com/Cartographer3D/cartographer3d-plugin.git"
KATANA_BDSENSOR_ORIGIN="https://github.com/markniu/Bed_Distance_sensor.git"

# ============================================================
# 0. SHARED HELPERS
# ============================================================

# Clones <origin> into <dir>, or fast-forwards an existing checkout there.
# Never deletes: an existing directory that is not a git checkout is refused.
function katana_extra_checkout() {
    local label="$1" origin="$2" dir="$3"
    if [[ -d "$dir/.git" ]]; then
        log_info "Updating existing $label checkout (fast-forward only)..."
        if ! git -C "$dir" pull --ff-only; then
            log_error "Could not update $dir (local changes or diverged history?)."
            return 1
        fi
        return 0
    fi
    if [[ -e "$dir" ]]; then
        log_error "$dir exists but is not a git checkout — refusing to touch it."
        return 1
    fi
    log_info "Cloning $label from $origin ..."
    if ! git clone "$origin" "$dir"; then
        log_error "Could not clone $origin."
        return 1
    fi
    return 0
}

# The probe integrations link Python modules into the active Klipper checkout and
# install packages into its virtualenv; both must exist.
function katana_require_klipper_tree() {
    if [[ ! -d "$HOME/klipper/klippy/extras" ]]; then
        log_error "No Klipper checkout at ~/klipper (klippy/extras missing). Install Klipper first."
        return 1
    fi
    if [[ ! -x "$HOME/klippy-env/bin/python" ]]; then
        log_error "No Klipper virtualenv at ~/klippy-env. Install Klipper first."
        return 1
    fi
    return 0
}

# Removes <link> only if it is a symlink pointing into <dir>. Anything else at
# that path belongs to someone else and is left alone.
# Upstream scripts link with `pwd -P`, so <dir> is compared both as given and
# with symlinks in its path resolved.
function katana_remove_link_into() {
    local link="$1" dir="$2" target physical=""
    if [[ ! -L "$link" ]]; then
        [[ -e "$link" ]] && log_warn "$link is not a symlink into $dir — left in place."
        return 0
    fi
    target="$(readlink "$link")"
    [[ -d "$dir" ]] && physical="$(cd "$dir" && pwd -P)"
    if [[ "$target" == "$dir"/* || ( -n "$physical" && "$target" == "$physical"/* ) ]]; then
        rm -f "$link" || { log_error "Could not remove $link"; return 1; }
    else
        log_warn "$link points to $target, not into $dir — left in place."
    fi
    return 0
}

# Drops every line of <file> that matches the extended regex <pattern>.
# Rewrites in place (cat >) so owner and mode of a tracked file are kept.
function katana_drop_lines() {
    local file="$1" pattern="$2" tmp rc=0
    [[ -f "$file" ]] || return 0
    tmp="$(mktemp "${TMPDIR:-/tmp}/katana-drop.XXXXXX")" || return 1
    grep -vE -- "$pattern" "$file" > "$tmp" || rc=$?
    # grep exits 1 when every line was dropped; only 2 is an error.
    if [[ "$rc" -gt 1 ]]; then
        rm -f "$tmp"
        log_error "Could not filter $file"
        return 1
    fi
    if ! cat "$tmp" > "$file"; then
        rm -f "$tmp"
        log_error "Could not rewrite $file"
        return 1
    fi
    rm -f "$tmp"
    return 0
}

# Every Klipper-style checkout an integration may have been linked into: the
# active ~/klipper and each engine checkout kept by the Engine Manager
# (core/engine_manager.sh). Printed once per physical directory.
function katana_engine_checkouts() {
    local seen=" " dir physical engine
    local candidates=("$HOME/klipper")
    if declare -f katana_engine_repo > /dev/null; then
        for engine in $KATANA_ENGINES; do
            candidates+=("$(katana_engine_repo "$engine")")
        done
    fi
    for dir in "${candidates[@]}"; do
        [[ -d "$dir/klippy" ]] || continue
        physical="$(cd "$dir" && pwd -P)" || continue
        [[ "$seen" == *" $physical "* ]] && continue
        seen="$seen$physical "
        printf '%s\n' "$dir"
    done
}

# Prints a warning when moonraker.conf already has [update_manager <name>]
# with a different origin; add_update_manager_entry never rewrites an
# existing section, and moonraker.conf is not edited behind the operator's back.
function katana_warn_stale_update_entry() {
    local name="$1" origin="$2" path="$3"
    local conf="$HOME/printer_data/config/moonraker.conf" section
    [[ -f "$conf" ]] || return 0
    section="$(awk -v hdr="[update_manager $name]" '
        $0 == hdr { on = 1; next }
        on && /^\[/ { exit }
        on { print }' "$conf")"
    [[ -n "$section" ]] || return 0
    if ! grep -qxF "origin: $origin" <<< "$section" || ! grep -qxF "path: $path" <<< "$section"; then
        log_warn "moonraker.conf: [update_manager $name] points at an older installation."
        echo "  [!] Set in that section:  path: $path"
        echo "                            origin: $origin"
        echo "      then restart Moonraker. KATANA does not rewrite existing sections."
    fi
    return 0
}

# ============================================================
# 1. BEACON 3D
# ============================================================
function install_beacon() {
    draw_header "INSTALL BEACON 3D"
    echo "  Eddy current surface scanner. Klipper module: beacon3d/beacon_klipper."
    echo ""
    echo "  [!] Beacon's own install script also UPDATES THE FIRMWARE of every"
    echo "      connected Beacon (update_firmware.py update all)."
    echo ""

    local install_dir="$HOME/beacon_klipper"

    if ! katana_require_klipper_tree; then
        katana_pause "  Press Enter..."
        return 1
    fi
    if ! katana_confirm_destructive \
        "  Install Beacon and update the firmware of a connected Beacon? [y/N]: " flash; then
        log_info "Beacon installation cancelled — nothing changed."
        return 1
    fi

    if ! katana_extra_checkout "Beacon" "$KATANA_BEACON_ORIGIN" "$install_dir"; then
        katana_pause "  Press Enter..."
        return 1
    fi
    if [[ ! -f "$install_dir/install.sh" ]]; then
        log_error "install.sh not found in $install_dir — upstream layout changed, nothing installed."
        katana_pause "  Press Enter..."
        return 1
    fi

    log_info "Running Beacon install script..."
    if ! bash "$install_dir/install.sh"; then
        log_error "Beacon install script failed."
        katana_pause "  Press Enter..."
        return 1
    fi

    if declare -f register_beacon_updates > /dev/null; then
        register_beacon_updates
    fi
    katana_warn_stale_update_entry "Beacon" "$KATANA_BEACON_ORIGIN" "$install_dir"
    if [[ -d "$HOME/beacon" && ! -L "$HOME/beacon" ]]; then
        log_warn "~/beacon is left over from an older KATANA and is no longer used."
    fi

    log_success "Beacon installed."
    echo ""
    echo "  [!] ACTION REQUIRED: add a [beacon] section to printer.cfg (https://docs.beacon3d.com/)."
    katana_pause "  Press Enter..."
    return 0
}

function remove_beacon() {
    draw_header "REMOVE BEACON 3D"
    local install_dir="$HOME/beacon_klipper" legacy_dir="$HOME/beacon"

    if [[ ! -d "$install_dir" && ! -d "$legacy_dir" ]]; then
        log_warn "Beacon is not installed."
        katana_pause "  Press Enter..."
        return 0
    fi

    if ! katana_confirm_destructive "  Remove Beacon completely? [y/N]: " uninstall; then return 1; fi

    log_info "Removing Beacon..."
    local dir kdir checkouts
    checkouts="$(katana_engine_checkouts)"
    for dir in "$install_dir" "$legacy_dir"; do
        [[ -d "$dir" ]] || continue
        while IFS= read -r kdir; do
            [[ -n "$kdir" ]] || continue
            katana_remove_link_into "$kdir/klippy/extras/beacon.py" "$dir" || return 1
        done <<< "$checkouts"
        if ! rm -rf "$dir"; then
            log_error "Could not remove $dir"
            return 1
        fi
    done
    while IFS= read -r kdir; do
        [[ -n "$kdir" ]] || continue
        katana_drop_lines "$kdir/.git/info/exclude" '^klippy/extras/beacon\.py$' || return 1
    done <<< "$checkouts"

    log_success "Beacon removed."
    echo "  [!] Klipper will not start while printer.cfg still has a [beacon] section — remove it."
    echo "  [!] Remove [update_manager Beacon] from moonraker.conf if present."
    katana_pause "  Press Enter..."
    return 0
}

# ============================================================
# 2. CARTOGRAPHER
# ============================================================

# Files the retired cartographer-klipper / scanner releases linked into Klipper.
function _cartographer_legacy_present() {
    local d f
    [[ -d "$HOME/cartographer-klipper" ]] && return 0
    for d in "$HOME/klipper/klippy/extras" "$HOME/klipper/klippy/plugins"; do
        for f in scanner.py idm.py; do
            [[ -e "$d/$f" || -L "$d/$f" ]] && return 0
        done
    done
    return 1
}

function install_cartographer() {
    draw_header "INSTALL CARTOGRAPHER"
    echo "  Eddy current scanning probe. Official plugin: Cartographer3D/cartographer3d-plugin"
    echo "  (installs the cartographer3d-plugin package from PyPI into ~/klippy-env)."
    echo ""

    local install_dir="$HOME/cartographer3d-plugin"

    if ! katana_require_klipper_tree; then
        katana_pause "  Press Enter..."
        return 1
    fi

    local legacy=0
    if _cartographer_legacy_present; then
        legacy=1
        log_warn "An older Cartographer installation was found (cartographer-klipper / scanner.py / idm.py)."
        if ! katana_confirm_destructive \
            "  The plugin installer removes the old module files from ~/klipper. Continue? [y/N]: " reinstall; then
            log_info "Cartographer installation cancelled — nothing changed."
            return 1
        fi
    fi

    if ! katana_extra_checkout "Cartographer" "$KATANA_CARTOGRAPHER_ORIGIN" "$install_dir"; then
        katana_pause "  Press Enter..."
        return 1
    fi
    if [[ ! -f "$install_dir/scripts/install.sh" ]]; then
        log_error "scripts/install.sh not found in $install_dir — upstream layout changed, nothing installed."
        katana_pause "  Press Enter..."
        return 1
    fi

    log_info "Running Cartographer install script..."
    if ! bash "$install_dir/scripts/install.sh" --klipper "$HOME/klipper" --klippy-env "$HOME/klippy-env"; then
        log_error "Cartographer install script failed."
        katana_pause "  Press Enter..."
        return 1
    fi

    log_success "Cartographer installed."
    if [[ "$legacy" -eq 1 && -d "$HOME/cartographer-klipper" ]]; then
        echo "  [!] ~/cartographer-klipper is no longer used; the plugin installer already removed"
        echo "      its module files from ~/klipper. Delete the folder by hand (not with"
        echo "      'Remove Cartographer', which uninstalls the new plugin as well) and drop its"
        echo "      [update_manager] entry from moonraker.conf."
    fi
    echo "  [!] Updates: run this installer again (it upgrades the PyPI package)."
    echo "  [!] ACTION REQUIRED: configure the probe (https://docs.cartographer3d.com/)."
    katana_pause "  Press Enter..."
    return 0
}

function remove_cartographer() {
    draw_header "REMOVE CARTOGRAPHER"
    local install_dir="$HOME/cartographer3d-plugin" legacy_dir="$HOME/cartographer-klipper"

    if [[ ! -d "$install_dir" && ! -d "$legacy_dir" ]]; then
        log_warn "Cartographer is not installed."
        katana_pause "  Press Enter..."
        return 0
    fi

    if ! katana_confirm_destructive "  Remove Cartographer completely? [y/N]: " uninstall; then return 1; fi

    log_info "Removing Cartographer..."
    if [[ -f "$install_dir/scripts/install.sh" ]]; then
        if katana_require_klipper_tree; then
            if ! bash "$install_dir/scripts/install.sh" --uninstall --klipper "$HOME/klipper" --klippy-env "$HOME/klippy-env"; then
                log_error "The Cartographer uninstaller failed — $install_dir is kept so it can be retried."
                katana_pause "  Press Enter..."
                return 1
            fi
        else
            log_warn "Klipper tree missing — skipping the package uninstall, removing the checkout only."
        fi
    fi
    local dir f
    for dir in "$install_dir" "$legacy_dir"; do
        [[ -d "$dir" ]] || continue
        for f in scanner.py idm.py cartographer.py; do
            katana_remove_link_into "$HOME/klipper/klippy/extras/$f" "$dir" || return 1
        done
        if ! rm -rf "$dir"; then
            log_error "Could not remove $dir"
            return 1
        fi
    done

    log_success "Cartographer removed."
    echo "  [!] Remove the Cartographer sections from printer.cfg — Klipper will not start with them."
    katana_pause "  Press Enter..."
    return 0
}

# ============================================================
# 3. BTT EDDY
# ============================================================
function install_btt_eddy() {
    draw_header "INSTALL BTT EDDY"
    echo "  BigTreeTech's Eddy Current Probe."
    echo ""
    echo "  NOTE: BTT Eddy is supported in mainline Klipper."
    echo "  We install the official BTT Repo for examples/macros."
    echo ""
    
    if ! katana_confirm "  Install/Update BTT Eddy Resources? [y/N]: " no; then return; fi
    
    local repo_dir="$HOME/Eddy"
    local config_dir="$HOME/printer_data/config/btt_eddy"
    
    if [ -d "$repo_dir" ]; then
        log_info "Updating existing BTT Eddy repo..."
        git -C "$repo_dir" pull || log_warn "Git pull failed."
    else
        log_info "Cloning BTT Eddy..."
        git clone https://github.com/bigtreetech/Eddy.git "$repo_dir" || {
            log_error "Failed to clone BTT Eddy repo."
            return 1
        }
    fi
    
    log_info "Copying configuration templates..."
    mkdir -p "$config_dir"
    
    if [ -d "$repo_dir/Configs" ]; then
        cp -r "$repo_dir/Configs/"* "$config_dir/"
        log_success "Configs copied to $config_dir"
    elif [ -d "$repo_dir/klipper_config" ]; then
        cp -r "$repo_dir/klipper_config/"* "$config_dir/"
        log_success "Configs copied to $config_dir"
    else
        log_warn "Could not find config folder in repo."
    fi
    
    if declare -f add_update_manager_entry > /dev/null; then
        add_update_manager_entry "BTT_Eddy" "git_repo" "$repo_dir" "https://github.com/bigtreetech/Eddy.git" "klipper"
    fi
    
    echo ""
    echo "  [!] ACTION REQUIRED: Include the relevant .cfg in printer.cfg"
    katana_pause "  Press Enter..."
}

function remove_btt_eddy() {
    draw_header "REMOVE BTT EDDY"
    local repo_dir="$HOME/Eddy"
    local config_dir="$HOME/printer_data/config/btt_eddy"
    
    if [ ! -d "$repo_dir" ] && [ ! -d "$config_dir" ]; then
        log_warn "BTT Eddy is not installed."
        katana_pause "  Press Enter..."
        return
    fi
    
    if ! katana_confirm_destructive "  Remove BTT Eddy completely? [y/N]: " uninstall; then return 1; fi
    
    log_info "Removing BTT Eddy..."
    rm -rf "$repo_dir" "$config_dir"
    log_success "BTT Eddy removed."
    echo "  [!] Remove BTT Eddy sections from printer.cfg manually."
    katana_pause "  Press Enter..."
}


# ============================================================
# 4. BED DISTANCE SENSOR (markniu/Bed_Distance_sensor)
# ============================================================
# Two parts: a Klippy module (BDsensor.py) and MCU firmware source (BD_sensor.c)
# that upstream's install_BDsensor.sh links into ~/klipper and adds to
# src/Makefile. The sensor works only after the MCU firmware of the board it is
# wired to has been rebuilt and flashed. KATANA does neither of those here and
# never edits printer.cfg for it.

function _bdsensor_makefile_pattern() { printf '%s' '^src-y \+= BD_sensor\.c[[:space:]]*$'; }

function install_bed_distance_sensor() {
    draw_header "BED DISTANCE SENSOR"
    echo ""
    echo "  Reference: https://github.com/markniu/Bed_Distance_sensor"
    echo ""
    echo "  Eddy current bed distance sensor. Installs the Klippy module and the MCU"
    echo "  firmware source into ~/klipper (one line is added to ~/klipper/src/Makefile)."
    echo "  printer.cfg is NOT changed, and no firmware is built or flashed here."
    echo ""

    local repo_dir="$HOME/Bed_Distance_sensor"
    local kdir="$HOME/klipper"

    if ! katana_require_klipper_tree; then
        katana_pause "  Press Enter..."
        return 1
    fi
    if [[ ! -f "$kdir/src/Makefile" ]]; then
        log_error "$kdir/src/Makefile not found — the firmware part cannot be installed."
        katana_pause "  Press Enter..."
        return 1
    fi
    if ! katana_confirm "  Install the Bed Distance Sensor integration into ~/klipper? [y/N]: " no; then
        log_info "Bed Distance Sensor installation cancelled — nothing changed."
        return 1
    fi

    if ! katana_extra_checkout "Bed Distance Sensor" "$KATANA_BDSENSOR_ORIGIN" "$repo_dir"; then
        katana_pause "  Press Enter..."
        return 1
    fi
    local installer="$repo_dir/klipper/install_BDsensor.sh"
    if [[ ! -f "$installer" ]]; then
        log_error "klipper/install_BDsensor.sh not found in $repo_dir — upstream layout changed, nothing installed."
        katana_pause "  Press Enter..."
        return 1
    fi

    # Upstream's script does not report failures through its exit code, so the
    # result is verified on disk instead of trusted.
    log_info "Running upstream install_BDsensor.sh ..."
    bash "$installer" "$HOME" || true
    if [[ ! -L "$kdir/klippy/extras/BDsensor.py" || ! -L "$kdir/src/BD_sensor.c" ]] \
        || ! grep -qE "$(_bdsensor_makefile_pattern)" "$kdir/src/Makefile"; then
        log_error "The upstream installer did not complete (BDsensor.py, BD_sensor.c or the src/Makefile line is missing)."
        katana_pause "  Press Enter..."
        return 1
    fi

    local pcfg="$HOME/printer_data/config/printer.cfg"
    if [[ -f "$pcfg" ]] && grep -qF "[include bed_distance_sensor/*.cfg]" "$pcfg"; then
        log_warn "printer.cfg contains '[include bed_distance_sensor/*.cfg]' from an older KATANA. It includes nothing — remove it by hand."
    fi

    log_success "Bed Distance Sensor integration installed into ~/klipper."
    echo ""
    echo "  [!] NEXT STEPS (the sensor does not work before these):"
    echo "      1. Rebuild and flash the MCU firmware of the board the sensor is wired to;"
    echo "         every Klipper firmware build now compiles BD_sensor.c."
    echo "      2. Add a [BDsensor] section to printer.cfg:"
    echo "         https://github.com/markniu/Bed_Distance_sensor/wiki/Installing-for-Klipper"
    echo "      3. Moonraker will list the Klipper checkout as modified (src/Makefile)."
    echo "      Updates: run this installer again."
    katana_pause "  Press Enter..."
    return 0
}

function remove_bed_distance_sensor() {
    draw_header "REMOVE BED DISTANCE SENSOR"
    local repo_dir="$HOME/Bed_Distance_sensor"
    local kdir="$HOME/klipper"

    if [[ ! -d "$repo_dir" && ! -L "$kdir/klippy/extras/BDsensor.py" && ! -L "$kdir/src/BD_sensor.c" ]]; then
        log_warn "Bed Distance Sensor is not installed."
        katana_pause "  Press Enter..."
        return 0
    fi

    if ! katana_confirm_destructive "  Remove the Bed Distance Sensor integration from ~/klipper? [y/N]: " uninstall; then
        return 1
    fi

    # Clean every engine checkout, not only the active one: a checkout kept by
    # the Engine Manager would otherwise keep the src/Makefile line and dangling
    # links, and its next firmware build would fail after a switch back.
    local checkout
    while IFS= read -r checkout; do
        [[ -n "$checkout" ]] || continue
        katana_remove_link_into "$checkout/klippy/extras/BDsensor.py" "$repo_dir" || return 1
        katana_remove_link_into "$checkout/src/BD_sensor.c" "$repo_dir" || return 1
        katana_remove_link_into "$checkout/make_with_bdsensor.sh" "$repo_dir" || return 1
        katana_drop_lines "$checkout/src/Makefile" "$(_bdsensor_makefile_pattern)" || return 1
        katana_drop_lines "$checkout/.git/info/exclude" '^(klippy/extras/BDsensor\.py|src/BD_sensor\.c)$' || return 1
    done <<< "$(katana_engine_checkouts)"
    if [[ -d "$repo_dir" ]] && ! rm -rf "$repo_dir"; then
        log_error "Could not remove $repo_dir"
        return 1
    fi
    # Created empty by an older KATANA; removed only if still empty.
    rmdir "$HOME/printer_data/config/bed_distance_sensor" 2>/dev/null || true

    log_success "Bed Distance Sensor removed from ~/klipper."
    echo "  [!] Rebuild and flash the MCU firmware without BD_sensor.c, and remove the"
    echo "      [BDsensor] section (and any old '[include bed_distance_sensor/*.cfg]') from printer.cfg."
    katana_pause "  Press Enter..."
    return 0
}

# ============================================================
# 5. SMART PROBE MENU
# ============================================================
function run_smartprobe_menu() {
    while true; do
        draw_header "SMART PROBES"
        
        local beacon="NOT INSTALLED"
        if [ -d "$HOME/beacon_klipper" ]; then beacon="${C_GREEN}INSTALLED${NC}"; fi
        
        local carto="NOT INSTALLED"
        if [ -d "$HOME/cartographer3d-plugin" ]; then carto="${C_GREEN}INSTALLED${NC}";
        elif [ -d "$HOME/cartographer-klipper" ]; then carto="${C_WARN}LEGACY${NC}"; fi
        
        local eddy="NOT INSTALLED"
        if [ -d "$HOME/Eddy" ]; then eddy="${C_GREEN}INSTALLED${NC}"; fi
        
        echo ""
        echo "  --- Install ---"
        echo "  ${C_NEON}[1]${NC}  Beacon 3D              [$beacon]"
        echo "  ${C_NEON}[2]${NC}  Cartographer           [$carto]"
        echo "  ${C_NEON}[3]${NC}  BTT Eddy               [$eddy]"
        echo ""
        echo "  --- Remove ---"
        echo "  ${C_RED}[4]${NC}  Remove Beacon"
        echo "  ${C_RED}[5]${NC}  Remove Cartographer"
        echo "  ${C_RED}[6]${NC}  Remove BTT Eddy"
        echo ""
        echo "  [B] Back"
        echo ""
        katana_read_menu ch "  >> COMMAND: " "SMART PROBES" || return
        
        case $ch in
            1) install_beacon ;;
            2) install_cartographer ;;
            3) install_btt_eddy ;;
            4) remove_beacon ;;
            5) remove_cartographer ;;
            6) remove_btt_eddy ;;
            b|B) return ;;
            *) log_error "Invalid Selection" ;;
        esac
    done
}
