#!/bin/bash
# ==============================================================================
# KATANA MODULE: TUNING & SYSTEM TOOLS
# Implementations for: ShakeTune, Log2Ram
# ==============================================================================

if [ -z "$KATANA_ROOT" ]; then
    KATANA_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
    source "$KATANA_ROOT/core/logging.sh"
    source "$KATANA_ROOT/modules/system/moonraker_update_manager.sh"
fi

# ============================================================
# 1. SHAKETUNE (Single Source of Truth)
# ============================================================
function install_shaketune() {
    draw_header "INSTALL K-SHAKETUNE"
    echo "  Vibration analysis & Input Shaper visualization."
    echo ""
    echo "  [!] REQUIRED: matplotlib, numpy, scipy"
    echo "  [!] This might take a while on a Pi Zero/3."
    echo ""
    
    local install_dir="$HOME/klippain_shaketune"
    
    if [ -d "$install_dir" ]; then
        log_warn "ShakeTune already exists."
        if ! katana_confirm_destructive "  Reinstall? [y/N]: " reinstall; then return 1; fi
        rm -rf "$install_dir"
    fi
    
    log_info "Cloning Klippain ShakeTune..."
    git clone https://github.com/Frix-x/klippain-shaketune.git "$install_dir" || {
        log_error "Clone failed."
        return 1
    }
    
    log_info "Running Install Script..."
    if [ -f "$install_dir/install.sh" ]; then
        bash "$install_dir/install.sh"
    else
        log_error "install.sh not found."
        return 1
    fi
    
    if declare -f add_update_manager_entry > /dev/null; then
        add_update_manager_entry "ShakeTune" "git_repo" "$install_dir" "https://github.com/Frix-x/klippain-shaketune.git" "klipper"
    fi
    
    log_success "ShakeTune installed."
    echo "  [!] ACTION REQUIRED: add a [shaketune] section to printer.cfg; it needs a"
    echo "      working accelerometer and a [resonance_tester] section (upstream README)."
    katana_pause "  Press Enter..."
}

function remove_shaketune() {
    draw_header "REMOVE SHAKETUNE"
    echo ""
    
    local install_dir="$HOME/klippain_shaketune"
    local venv_dir="$HOME/klippain_shaketune-env"
    
    if [ ! -d "$install_dir" ]; then
        log_warn "ShakeTune is not installed."
        katana_pause "  Press Enter..."
        return
    fi
    
    if ! katana_confirm_destructive "  Remove ShakeTune completely? [y/N]: " uninstall; then return 1; fi
    
    log_info "Removing ShakeTune..."
    rm -rf "$install_dir" "$venv_dir"
    rm -f "$HOME/klipper/klippy/extras/shaketune.py"
    
    log_success "ShakeTune removed!"
    katana_pause "  Press Enter..."
}

# ============================================================
# 2. LOG2RAM
# ============================================================
function install_log2ram() {
    draw_header "INSTALL LOG2RAM"
    echo "  Extends SD card life by writing logs to RAM first."
    echo ""
    
    if dpkg -s log2ram >/dev/null 2>&1; then
        log_warn "Log2Ram is already installed."
        if ! katana_confirm_destructive "  Reinstall? [y/N]: " reinstall; then return 1; fi
    fi
    
    log_info "Adding Repository..."
    echo "deb [signed-by=/usr/share/keyrings/azlux-archive-keyring.gpg] http://packages.azlux.fr/debian/ bookworm main" | sudo tee /etc/apt/sources.list.d/azlux.list
    sudo wget -O /usr/share/keyrings/azlux-archive-keyring.gpg https://azlux.fr/repo.gpg
    
    log_info "Installing Log2Ram..."
    sudo apt-get update
    sudo apt-get install -y log2ram || {
        log_error "Failed to install log2ram"
        return 1
    }
    
    log_success "Log2Ram installed."
    echo "  [!] A reboot is required to activate."
    katana_pause "  Press Enter..."
}

function remove_log2ram() {
    draw_header "REMOVE LOG2RAM"
    
    if ! dpkg -s log2ram >/dev/null 2>&1; then
        log_warn "Log2Ram is not installed."
        katana_pause "  Press Enter..."
        return
    fi
    
    if ! katana_confirm_destructive "  Remove Log2Ram? [y/N]: " uninstall; then return 1; fi
    
    log_info "Removing Log2Ram..."
    sudo apt-get remove -y log2ram
    log_success "Log2Ram removed."
    katana_pause "  Press Enter..."
}

# ============================================================
# 3. OCTOPRINT
# ============================================================
function run_octoprint_install() {
    draw_header "INSTALL OCTOPRINT"
    echo "  OctoPrint — alternative web interface (runs alongside Moonraker)."
    echo ""
    if ! katana_confirm "  Install OctoPrint? [y/N]: " no; then return; fi

    if [ -d "$HOME/OctoPrint" ]; then
        log_warn "OctoPrint is already installed."
        katana_pause "  Press Enter..."
        return
    fi

    log_info "Installing system dependencies..."
    sudo apt-get update -qq
    sudo apt-get install -y python3-pip python3-dev python3-setuptools \
        python3-virtualenv git libyaml-dev build-essential || {
        log_error "Dependency install failed."
        return 1
    }

    log_info "Creating OctoPrint virtualenv..."
    virtualenv -p python3 "$HOME/OctoPrint" || { log_error "virtualenv failed."; return 1; }

    log_info "Installing OctoPrint (this can take a while)..."
    "$HOME/OctoPrint/bin/pip" install --upgrade pip wheel >/dev/null 2>&1
    if ! "$HOME/OctoPrint/bin/pip" install OctoPrint; then
        log_error "OctoPrint pip install failed."
        return 1
    fi

    log_info "Creating systemd service..."
    sudo tee /etc/systemd/system/octoprint.service > /dev/null <<EOF
[Unit]
Description=OctoPrint
After=network-online.target
Wants=network-online.target

[Service]
Type=exec
User=$USER
ExecStart=$HOME/OctoPrint/bin/octoprint serve

[Install]
WantedBy=multi-user.target
EOF

    sudo systemctl daemon-reload
    sudo systemctl enable octoprint
    sudo systemctl start octoprint

    log_success "OctoPrint installed and started."
    echo "  [i] Access at http://<printer-ip>:5000"
    katana_pause "  Press Enter..."
}

# ============================================================
# 4. TUNING MENU
# ============================================================
function run_tuning_menu() {
    while true; do
        draw_header "TUNING & SYSTEM TOOLS"
        
        local st="NOT INSTALLED"
        if [ -d "$HOME/klippain_shaketune" ]; then st="${C_GREEN}INSTALLED${NC}"; fi
        
        local l2r="NOT INSTALLED"
        if dpkg -s log2ram >/dev/null 2>&1; then l2r="${C_GREEN}INSTALLED${NC}"; fi
        
        echo ""
        echo "  --- Install ---"
        echo "  ${C_NEON}[1]${NC}  ShakeTune (Input Shaper) [$st]"
        echo "  ${C_NEON}[2]${NC}  Log2Ram (SD Saver)       [$l2r]"
        echo ""
        echo "  --- Remove ---"
        echo "  ${C_RED}[3]${NC}  Remove ShakeTune"
        echo "  ${C_RED}[4]${NC}  Remove Log2Ram"
        echo ""
        echo "  [B] Back"
        echo ""
        katana_read_menu ch "  >> COMMAND: " "TUNING" || return
        
        case $ch in
            1) install_shaketune ;;
            2) install_log2ram ;;
            3) remove_shaketune ;;
            4) remove_log2ram ;;
            b|B) return ;;
            *) log_error "Invalid Selection" ;;
        esac
    done
}
