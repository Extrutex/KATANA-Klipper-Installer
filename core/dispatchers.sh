#!/bin/bash
# --- KATANA DISPATCHERS ---

# 1. AUTO-PILOT
function run_autopilot() {
    draw_header "FULL INSTALLATION"
    echo ""
    echo "  This will install everything needed to run Klipper:"
    echo ""
    echo "  ${C_GREEN}✓${NC} Klipper        3D Printer Firmware"
    echo "  ${C_GREEN}✓${NC} Moonraker      API Server"
    echo "  ${C_GREEN}✓${NC} Web UI         Browser Interface"
    echo "  ${C_GREEN}✓${NC} Nginx          Web Server"
    echo "  ${C_GREEN}✓${NC} printer_data   Config & Logs Directory"
    echo ""
    
    # UI Selection
    echo "  ─── Web UI ───"
    echo ""
    echo "  ${C_NEON}[1]${NC}  Mainsail   (Recommended)"
    echo "  ${C_NEON}[2]${NC}  Fluidd"
    echo "  ${C_NEON}[3]${NC}  HORIZON    (only with a pinned release, configs/ui_versions.conf)"
    echo ""
    
    # One of the few value prompts with a default that is already documented
    # in the code below it: the `1|""` arm has always meant "Mainsail unless
    # told otherwise", and the menu marks it Recommended. So the default is
    # named here rather than arrived at by an empty read.
    local ui_choice="1"
    katana_read_value ui_choice "  >> Select UI [1/2/3]: " "1" || true

    case "$ui_choice" in
        1|"") ui_choice="mainsail" ;;
        2) ui_choice="fluidd" ;;
        3) ui_choice="horizon" ;;
        *) ui_choice="mainsail" ;;
    esac
    
    echo ""
    echo "  ─────────────────────────────────"
    echo "  Installing: Klipper + Moonraker + ${ui_choice^}"
    echo "  ─────────────────────────────────"
    echo ""
    if ! katana_confirm "  Start Installation? [y/N] " no; then return 0; fi

    echo ""

    # Each step's return value is checked before the next one starts. Previously
    # the three calls were fired and ignored, so "INSTALLATION COMPLETE" was
    # printed even when Klipper had failed — the interactive twin of the
    # headless bug this branch fixes.

    # STEP 1: KLIPPER
    log_info "═══ STEP 1/3: KLIPPER ═══"
    if ! declare -f do_install_klipper > /dev/null; then
        log_error "Klipper install function not found!"
        return 1
    fi
    if ! do_install_klipper "Standard"; then
        log_error "Klipper installation failed — aborting before Moonraker."
        katana_pause
        return 1
    fi

    # STEP 2: MOONRAKER
    echo ""
    log_info "═══ STEP 2/3: MOONRAKER ═══"
    if ! declare -f do_install_moonraker > /dev/null; then
        log_error "Moonraker install function not found!"
        return 1
    fi
    if ! do_install_moonraker; then
        log_error "Moonraker installation failed — aborting before the web UI."
        katana_pause
        return 1
    fi

    # STEP 3: WEB UI
    echo ""
    log_info "═══ STEP 3/3: ${ui_choice^^} ═══"
    local ui_function="do_install_mainsail"
    [ "$ui_choice" = "fluidd" ] && ui_function="do_install_fluidd"
    [ "$ui_choice" = "horizon" ] && ui_function="do_install_horizon"
    if ! declare -f "$ui_function" > /dev/null; then
        log_error "${ui_choice^} install function not found!"
        return 1
    fi
    if ! "$ui_function"; then
        log_error "${ui_choice^} installation failed."
        katana_pause
        return 1
    fi

    echo ""
    log_success "═══ INSTALLATION COMPLETE ═══"
    echo ""
    post_install_verify
    katana_pause
}

# POST-INSTALL VERIFICATION
function post_install_verify() {
    # The summary and its nested banner share the logging palette.
    if [[ ! -t 1 || -n "${NO_COLOR:-}" ]]; then
        local C_PURPLE='' C_NEON='' C_GREEN='' C_RED='' C_GREY='' C_YELLOW='' NC=''
    fi
    draw_header "INSTALLATION SUMMARY"
    echo ""
    
    # Klipper
    if [ -d "$HOME/klipper" ]; then
        echo -e "  ${C_GREEN}✓${NC} Klipper          INSTALLED  ($HOME/klipper)"
    else
        echo -e "  ${C_RED}✗${NC} Klipper          NOT FOUND"
    fi
    
    # Klippy Env
    if [ -d "$HOME/klippy-env" ]; then
        echo -e "  ${C_GREEN}✓${NC} Klippy Env       INSTALLED"
    else
        echo -e "  ${C_RED}✗${NC} Klippy Env       NOT FOUND"
    fi
    
    # Moonraker
    if [ -d "$HOME/moonraker" ]; then
        echo -e "  ${C_GREEN}✓${NC} Moonraker        INSTALLED  ($HOME/moonraker)"
    else
        echo -e "  ${C_RED}✗${NC} Moonraker        NOT FOUND"
    fi
    
    # Moonraker Env
    if [ -d "$HOME/moonraker-env" ]; then
        echo -e "  ${C_GREEN}✓${NC} Moonraker Env    INSTALLED"
    else
        echo -e "  ${C_RED}✗${NC} Moonraker Env    NOT FOUND"
    fi
    
    # Web UI
    if [ -d "$HOME/mainsail" ]; then
        echo -e "  ${C_GREEN}✓${NC} Mainsail         INSTALLED"
    elif [ -d "$HOME/fluidd" ]; then
        echo -e "  ${C_GREEN}✓${NC} Fluidd           INSTALLED"
    elif [ -d "$HOME/horizon" ]; then
        echo -e "  ${C_GREEN}✓${NC} HORIZON          INSTALLED"
    else
        echo -e "  ${C_YELLOW}○${NC} Web UI           NOT INSTALLED"
    fi
    
    # Printer Data
    if [ -d "$HOME/printer_data" ]; then
        echo -e "  ${C_GREEN}✓${NC} Printer Data     READY  ($HOME/printer_data)"
    else
        echo -e "  ${C_RED}✗${NC} Printer Data     MISSING"
    fi
    
    echo ""
    echo "  ─── Services ───"
    echo ""
    
    # Service Status
    if systemctl is-active --quiet klipper 2>/dev/null; then
        echo -e "  ${C_GREEN}●${NC} klipper.service  RUNNING"
    elif systemctl is-enabled --quiet klipper 2>/dev/null; then
        echo -e "  ${C_YELLOW}●${NC} klipper.service  INSTALLED (not running - needs printer.cfg)"
    else
        echo -e "  ${C_RED}○${NC} klipper.service  NOT FOUND"
    fi
    
    if systemctl is-active --quiet moonraker 2>/dev/null; then
        echo -e "  ${C_GREEN}●${NC} moonraker        RUNNING"
    elif systemctl is-enabled --quiet moonraker 2>/dev/null; then
        echo -e "  ${C_YELLOW}●${NC} moonraker        INSTALLED (not running)"
    else
        echo -e "  ${C_RED}○${NC} moonraker        NOT FOUND"
    fi
    
    if systemctl is-active --quiet nginx 2>/dev/null; then
        echo -e "  ${C_GREEN}●${NC} nginx            RUNNING"
    else
        echo -e "  ${C_GREY}○${NC} nginx            NOT RUNNING"
    fi
    
    echo ""
    echo "  ─── Next Steps ───"
    echo ""
    echo "  ${C_NEON}1.${NC} Go to ${C_GREEN}[2] FORGE${NC} → Build & Flash firmware for your MCU"
    echo "  ${C_NEON}2.${NC} Create/edit printer.cfg with your MCU serial"
    echo "  ${C_NEON}3.${NC} Klipper will go ONLINE once MCU is connected"
    echo ""
}

# 2. CORE INSTALLER
function run_installer_menu() {
    if [ -f "$MODULES_DIR/engine/install_klipper.sh" ]; then
        source "$MODULES_DIR/engine/install_klipper.sh"
        install_core_stack
    else
        log_error "Module missing: engine/install_klipper.sh"
    fi
}

# 3. UI INSTALLER
function run_ui_installer() {
    if [ -f "$MODULES_DIR/ui/install_ui.sh" ]; then
        source "$MODULES_DIR/ui/install_ui.sh"
        install_ui_stack
    else
        log_error "Module missing: ui/install_ui.sh"
    fi
}

# 4. HMI & VISION (Renamed from KATANA-FLOW)
function run_vision_stack() {
    if [ -f "$MODULES_DIR/vision/install_crowsnest.sh" ]; then
        source "$MODULES_DIR/vision/install_crowsnest.sh"
        install_vision_stack
    else
        log_error "Module missing: vision/install_crowsnest.sh"
    fi
}

# 5. THE FORGE
function run_forge() {
    if [ -f "$MODULES_DIR/hardware/flash_engine.sh" ]; then
        source "$MODULES_DIR/hardware/flash_engine.sh"
        run_hal_flasher
    else
        log_error "Module missing: hardware/flash_registry.sh"
    fi
}

# 8. KATANA FLOW (Smart Purge)
function run_katana_flow() {
    if [ -f "$MODULES_DIR/extras/katana_flow.sh" ]; then
        source "$MODULES_DIR/extras/katana_flow.sh"
        install_katana_flow
    else
         log_error "Module missing: extras/katana_flow.sh"
    fi
}

# 8b. NEXUS A.Z.M. (Adaptive Z-Offset & Meshing)
function run_nexus_azm() {
    if [ -f "$MODULES_DIR/extras/nexus_azm.sh" ]; then
        source "$MODULES_DIR/extras/nexus_azm.sh"
        install_nexus_azm
    else
         log_error "Module missing: extras/nexus_azm.sh"
    fi
}

# 9. SECURITY & BACKUP → Handled by security/menu.sh (run_security_menu)

# 11. SMART PROBES
function run_smart_probes() {
    if [ -f "$MODULES_DIR/extras/smart_probes.sh" ]; then
        source "$MODULES_DIR/extras/smart_probes.sh"
        run_smartprobe_menu
    else
        log_error "Module missing: extras/smart_probes.sh"
    fi
}

# 12. MULTI-MATERIAL
function run_multi_material() {
    if [ -f "$MODULES_DIR/extras/multi_material.sh" ]; then
        source "$MODULES_DIR/extras/multi_material.sh"
        run_multimaterial_menu
    else
        log_error "Module missing: extras/multi_material.sh"
    fi
}

# 13. TUNING & SYSTEM
function run_tuning_tools() {
    if [ -f "$MODULES_DIR/extras/tuning.sh" ]; then
        source "$MODULES_DIR/extras/tuning.sh"
        run_tuning_menu
    else
        log_error "Module missing: extras/tuning.sh"
    fi
}
# 10. INSTANCE MANAGER
function run_instance_manager_dispatcher() {
    if [ -f "$MODULES_DIR/system/instance_manager.sh" ]; then
        source "$MODULES_DIR/system/instance_manager.sh"
        run_instance_manager
    else
        log_error "Module missing: system/instance_manager.sh"
    fi
}
# 14. UPDATE DISPATCHER
function dispatch_update_menu() {
    while true; do
        draw_header "UPDATE MANAGER"
        echo "  ${C_GREEN}[1]${NC}  Update All              Klipper + Moonraker + all Extras"
        echo "  ${C_NEON}[2]${NC}  Klipper Only           Firmware"
        echo "  ${C_NEON}[3]${NC}  Moonraker Only         API Server"
        echo "  ${C_NEON}[4]${NC}  UI Only                Mainsail / Fluidd"
        echo "  ${C_NEON}[5]${NC}  Extras Only            All installed extensions"
        echo "  ${C_NEON}[6]${NC}  Check Only             Just check, don't install"
        echo ""
        echo "  [B] Back"
        echo ""
        
        local choice
        katana_read_menu choice "  >> COMMAND: " "UPDATE MANAGER" || return

        case "$choice" in
            1) 
               update_klipper_only
               update_moonraker_only
               update_extras_only
               ;;
            2) update_klipper_only ;;
            3) update_moonraker_only ;;
            4) update_ui_only ;;
            5) update_extras_only ;;
            6) check_updates_only ;;
            [bB]) return ;;
            *) log_error "Invalid Selection" ; sleep 1 ;;
        esac
    done
}

function update_klipper_only() {
    draw_header "UPDATE - KLIPPER"
    if [[ ! -d "$HOME/klipper" ]]; then
        log_error "Klipper directory not found"
        sleep 2
        return 1
    fi
    cd "$HOME/klipper" || return 1
    
    log_info "Pulling latest Klipper changes..."
    if ! git pull; then
        log_error "Git pull failed. Please check your config."
        katana_pause "  Press Enter..."
        return 1
    fi
    
    make clean
    make olddefconfig
    log_info "Building Klipper Firmware..."
    make -j"$(nproc)"
    
    # An MCU flash hidden inside a menu entry called "Klipper Only — Firmware".
    # Nothing on the way here said a board would be written to: the operator
    # picked "update", and the update reflashed whatever MCU answered on USB,
    # mid-print if one was running. The flash is now a separate decision from
    # the update, and declining it still leaves the host updated.
    if ! katana_confirm_destructive \
        "  Flash the built firmware to the MCU now? [y/N]: " flash; then
        log_info "Klipper updated and built. Firmware NOT flashed."
        log_info "Flash later via FORGE -> Build & Flash."
        katana_pause "  Press Enter..."
        return 0
    fi

    log_info "Attempting to flash (assuming USB/default make flash)..."
    sudo make flash || log_warn "Automated flash failed or not applicable."

    katana_pause "  Press Enter..."
}

function update_moonraker_only() {
    draw_header "UPDATE - MOONRAKER"
    if [[ ! -d "$HOME/moonraker" ]]; then
        log_error "Moonraker directory not found"
        sleep 2
        return 1
    fi
    cd "$HOME/moonraker" || return 1
    
    log_info "Pulling latest Moonraker changes..."
    if ! git pull; then
        log_error "Git pull failed."
        katana_pause "  Press Enter..."
        return 1
    fi
    
    ./scripts/install.sh
    sudo systemctl restart moonraker
    log_success "Moonraker updated and restarted."
    katana_pause "  Press Enter..."
}

function update_ui_only() {
    draw_header "UPDATE - WEB UI"
    echo "  Select UI:"
    echo "  [1] Mainsail"
    echo "  [2] Fluidd"
    local ch
    katana_read_menu ch "  >> " "UPDATE - WEB UI" || return
    case "$ch" in
        1) cd "$HOME/mainsail" && git pull ;;
        2) cd "$HOME/fluidd" && git pull ;;
        *) return ;;
    esac
    log_success "UI Updated."
    katana_pause "  Press Enter..."
}

function update_extras_only() {
    draw_header "UPDATE - EXTRAS"
    log_info "Checking installed extras for updates..."

    local dirs=("$HOME/crowsnest" "$HOME/KlipperScreen" "$HOME/happy_hare" "$HOME/Cartographer" "$HOME/beacon" "$HOME/Eddy")
    for d in "${dirs[@]}"; do
        if [[ -d "$d/.git" ]]; then
            local name
            name=$(basename "$d")
            echo -ne "  [..] Updating $name..."
            if git -C "$d" pull --quiet 2>/dev/null; then
                echo -e "\r${C_GREEN}  [OK] $name updated${NC}    "
            else
                echo -e "\r${C_YELLOW}  [--] $name: no changes or error${NC}    "
            fi
        fi
    done

    log_success "Extras update check complete."
    katana_pause "  Press Enter..."
}

function check_updates_only() {
    draw_header "CHECK FOR UPDATES"
    log_info "Checking for available updates (no changes will be made)..."
    echo ""

    local dirs=("$HOME/klipper" "$HOME/moonraker" "$HOME/crowsnest" "$HOME/KlipperScreen")
    for d in "${dirs[@]}"; do
        if [[ -d "$d/.git" ]]; then
            local name
            name=$(basename "$d")
            git -C "$d" fetch --quiet 2>/dev/null
            local local_sha
            local_sha=$(git -C "$d" rev-parse HEAD 2>/dev/null)
            local remote_sha
            remote_sha=$(git -C "$d" rev-parse @{u} 2>/dev/null)
            if [[ "$local_sha" == "$remote_sha" ]]; then
                echo -e "  ${C_GREEN}●${NC} $name: up to date"
            else
                echo -e "  ${C_YELLOW}●${NC} $name: UPDATE AVAILABLE"
            fi
        fi
    done

    echo ""
    katana_pause "  Press Enter..."
}

# 15. DIAGNOSE DISPATCHER
function dispatch_diagnose_menu() {
    while true; do
        draw_header "DIAGNOSE"

        echo "  ${C_GREEN}[1]${NC}  Service Status        Check all services"
        echo "  ${C_NEON}[2]${NC}  Logs                  Klipper / Moonraker"
        echo "  ${C_NEON}[3]${NC}  Repair"
        echo "        |- Restart Klipper"
        echo "        |- Restart Moonraker"
        echo "        |- Configure Auto-Restart"
        echo "        '- Validate printer.cfg"
        echo "  ${C_NEON}[4]${NC}  Emergency"
        echo "        |- Full Reinstall"
        echo "        '- Complete Uninstall"
        echo ""
        echo "  [B] Back"
        echo ""
        
        local choice
        katana_read_menu choice "  >> COMMAND: " "DIAGNOSE" || return

        case "$choice" in
            1) check_all_services ;;
            2) show_logs_menu ;;
            3) run_repair_menu ;;
            4) run_emergency_menu ;;
            [bB]) return ;;
            *) log_error "Invalid Selection" ; sleep 1 ;;
        esac
    done
}

function check_all_services() {
    draw_header "SERVICE STATUS"
    systemctl status klipper --no-pager || true
    systemctl status moonraker --no-pager || true
    katana_pause "  Press Enter..."
}

function show_logs_menu() {
    while true; do
        draw_header "LOGS"
        echo "  [1] Klipper Logs"
        echo "  [2] Moonraker Logs"
        echo "  [3] Dmesg (USB)"
        echo "  [B] Back"
        
        local ch
        katana_read_menu ch "  >> " "LOGS" || return
        case "$ch" in
            1) sudo journalctl -u klipper -n 50 ;;
            2) sudo journalctl -u moonraker -n 50 ;;
            3) dmesg | tail -n 30 ;;
            [bB]) return ;;
            *) log_error "Invalid Selection" ; sleep 1 ; continue ;;
        esac
        katana_pause "  Press Enter..."
    done
}

function run_repair_menu() {
    while true; do
        draw_header "REPAIR"
        echo "  [1] Restart Klipper"
        echo "  [2] Restart Moonraker"
        echo "  [3] Configure Auto-Restart"
        echo "  [4] Validate printer.cfg / moonraker.conf"
        echo "  [B] Back"

        local ch
        katana_read_menu ch "  >> " "REPAIR" || return
        case "$ch" in
            1) sudo systemctl restart klipper ;;
            2) sudo systemctl restart moonraker ;;
            4) run_config_validator ;;
            3)
                if declare -f run_service_manager_menu > /dev/null; then
                    run_service_manager_menu
                else
                    log_error "Auto-restart module not loaded"
                    sleep 2
                fi
                ;;
            [bB]) return ;;
            *) log_error "Invalid Selection" ; sleep 1 ;;
        esac
    done
}

# Config validation via explicit Rust backend, Python fallback, then basic Bash checks.
function run_config_validator() {
    draw_header "CONFIG VALIDATOR"
    local pcfg="$HOME/printer_data/config/printer.cfg"
    local mconf="$HOME/printer_data/config/moonraker.conf"

    local args=()
    [ -f "$pcfg" ] && args+=(--printer "$pcfg")
    [ -f "$mconf" ] && args+=(--moonraker "$mconf")
    if [ ${#args[@]} -eq 0 ]; then
        log_error "No configs found in ~/printer_data/config."
        katana_pause "  Press Enter..."
        return 1
    fi

    local report rc=0
    report=$(katana_check_report config-check "${args[@]}") || rc=$?

    if [ "$rc" -eq 2 ]; then
        rc=0
        log_warn "Check core not available — basic checks only."
        if [ -f "$pcfg" ] && grep -q "\[printer\]" "$pcfg"; then
            log_success "printer.cfg: [printer] section found"
        else
            log_error "printer.cfg: missing or no [printer] section"
            rc=1
        fi
        if [ -f "$mconf" ] && grep -q "\[server\]" "$mconf"; then
            log_success "moonraker.conf: [server] section found"
        else
            log_error "moonraker.conf: missing or no [server] section"
            rc=1
        fi
        katana_pause "  Press Enter..."
        return "$rc"
    fi

    if [ -z "$report" ]; then
        log_error "Validator failed to run. Check $LOG_FILE."
        katana_pause "  Press Enter..."
        return 1
    fi

    # Render verdicts in the existing log style
    printf '%s' "$report" | python3 -c '
import json, sys
for c in json.load(sys.stdin)["checks"]:
    state = "ok" if c["ok"] else ("fatal" if c["fatal"] else "warn")
    print("%s\t%s: %s" % (state, c["name"], c["detail"]))' | \
    while IFS=$'\t' read -r state line; do
        case "$state" in
            ok)    log_success "$line" ;;
            fatal) log_error   "$line" ;;
            *)     log_warn    "$line" ;;
        esac
    done || true

    echo ""
    if [ "$rc" -eq 0 ]; then
        log_success "Configuration is valid."
    else
        log_error "Fatal config problems found. Fix them before starting Klipper."
    fi
    katana_pause "  Press Enter..."
    return "$rc"
}

function run_emergency_menu() {
    while true; do
        draw_header "EMERGENCY"
        echo "  [1] Complete reinstall"
        echo "  [2] Complete uninstall"
        echo "  [B] Back"
        
        local ch
        katana_read_menu ch "  >> " "NOTFALL" || return
        case "$ch" in
            1) run_autopilot ;;
            2) 
                if declare -f run_uninstaller > /dev/null; then
                    run_uninstaller
                else
                    log_error "Uninstaller module not loaded"
                    sleep 2
                fi
                ;;
            [bB]) return ;;
            *) log_error "Invalid Selection" ; sleep 1 ;;
        esac
    done
}

# 16. SETTINGS DISPATCHER
function dispatch_settings_menu() {
    while true; do
        draw_header "SETTINGS"

        echo "  ${C_GREEN}[1]${NC}  Profile                (minimal / standard)"
        echo "  ${C_NEON}[2]${NC}  Terminal               (Colors / Theme)"
        echo "  ${C_NEON}[3]${NC}  Instance Manager       (Add/Remove Instances)"
        echo "  ${C_NEON}[4]${NC}  CAN-Bus                (Network Config)"
        echo "  ${C_NEON}[5]${NC}  Engine Switch          (Klipper / Kalico / RatOS)"
        echo "  ${C_NEON}[6]${NC}  Uninstall              (Remove Everything)"
        echo "  ${C_NEON}[7]${NC}  Info                   (Version / Credits)"
        echo ""
        echo "  [B] Back"
        echo ""
        
        local choice
        katana_read_menu choice "  >> COMMAND: " "SETTINGS" || return

        case "$choice" in
            1) change_profile ;;
            2) change_theme ;;
            3) run_instance_manager_dispatcher ;;
            4) 
                if declare -f setup_can_network > /dev/null; then
                    setup_can_network
                else
                    log_error "CAN network module not loaded."
                    sleep 2
                fi
                ;;
            5) 
                if declare -f run_engine_manager > /dev/null; then
                    run_engine_manager
                else
                    log_error "Engine manager module not loaded"
                    sleep 2
                fi
                ;;
            6) 
                if declare -f run_uninstaller > /dev/null; then
                    run_uninstaller
                else
                    log_error "Uninstaller module not loaded"
                    sleep 2
                fi
                ;;
            7) show_info ;;
            [bB]) return ;;
            *) log_error "Invalid Selection" ; sleep 1 ;;
        esac
    done
}

function change_profile() {
    draw_header "CHANGE PROFILE"
    echo "  Current: $INSTALL_PROFILE"
    echo "  [1] minimal   - Only Klipper + Moonraker"
    echo "  [2] standard  - Core + Mainsail (default)"
    local ch
    katana_read_menu ch "  >> " "CHANGE PROFILE" || return
    case "$ch" in
        1) INSTALL_PROFILE="minimal" ;;
        2) INSTALL_PROFILE="standard" ;;
        *) log_error "Cancelled." ; sleep 1 ; return ;;
    esac
    log_success "Profile Changed to $INSTALL_PROFILE"
    katana_pause "  Press Enter..."
}

function change_theme() {
    draw_header "THEME"
    echo "  Theme switching coming soon..."
    katana_pause "  Press Enter..."
}

function show_info() {
    draw_header "KATANAOS INFO"
    echo "  Building modern deployments."
    echo "  Profile: $INSTALL_PROFILE"
    katana_pause "  Press Enter..."
}
