#!/bin/bash

# Wait for any running apt/dpkg process to finish before we use apt
function wait_for_apt_lock() {
    local max_wait=60
    local waited=0
    while fuser /var/lib/dpkg/lock-frontend >/dev/null 2>&1 || fuser /var/lib/apt/lists/lock >/dev/null 2>&1; do
        if [ $waited -eq 0 ]; then
            log_info "Waiting for other apt process to finish..."
        fi
        sleep 2
        waited=$((waited + 2))
        if [ $waited -ge $max_wait ]; then
            log_warn "apt lock still held after ${max_wait}s. Proceeding anyway."
            break
        fi
    done
}

function install_core_stack() {
    while true; do
        draw_header "CORE ENGINE INSTALLER"
        echo "  [1] Install Klipper (Standard)"
        echo "  [2] Install Moonraker"
        echo "  [3] Install Kalico (High-Performance)"
        echo "  [4] Install RatOS (Klipper Fork)"
        echo "  [5] Build Firmware    (MCU Builder)"
        echo ""
        echo "  [B] Back"
        katana_read_menu ch "  >> " "CORE STACK" || return

        case $ch in
            1) do_install_klipper "Standard" ;;
            2) do_install_moonraker ;;
            3) do_install_kalico ;;
            4) do_install_ratos ;;
            5) run_quick_build_menu ;;
            [bB]) return ;;
        esac
    done
}

# Installs an alternative engine into its own <engine>_repo / <engine>_env pair
# (layout and helpers: core/engine_manager.sh). It never writes to the active
# ~/klipper or ~/klippy-env, so a running Klipper is unaffected until the
# operator switches with the Engine Manager.
function install_engine_variant() {
    local engine="$1" label="$2" origin="$3"
    local repo env

    if ! katana_engine_known "$engine"; then
        log_error "Unknown engine: $engine"
        return 1
    fi
    repo="$(katana_engine_repo "$engine")"
    env="$(katana_engine_env "$engine")"
    log_info "Installing $label into $repo ..."

    if [[ -d "$repo/.git" ]]; then
        log_info "$label checkout already exists. Updating (fast-forward only)..."
        if ! exec_silent "Updating $label" "git -C $(printf '%q' "$repo") pull --ff-only"; then
            log_error "Could not update $repo (local changes or diverged history?). Nothing else was changed."
            katana_pause "  Press Enter..."
            return 1
        fi
    elif [[ -e "$repo" ]]; then
        log_error "$repo exists but is not a git checkout — refusing to touch it."
        katana_pause "  Press Enter..."
        return 1
    else
        if ! exec_silent "Cloning $label" "git clone $(printf '%q' "$origin") $(printf '%q' "$repo")"; then
            log_error "Could not clone $origin."
            katana_pause "  Press Enter..."
            return 1
        fi
    fi

    if [[ ! -f "$repo/klippy/klippy.py" || ! -f "$repo/scripts/klippy-requirements.txt" ]]; then
        log_error "$repo does not look like a Klipper-compatible checkout (klippy/klippy.py or scripts/klippy-requirements.txt missing)."
        katana_pause "  Press Enter..."
        return 1
    fi

    if [[ ! -x "$env/bin/python" ]]; then
        if [[ -e "$env" ]]; then
            log_error "$env exists but has no bin/python — refusing to touch it."
            katana_pause "  Press Enter..."
            return 1
        fi
        if ! exec_silent "Creating VirtualEnv" "virtualenv -p python3 $(printf '%q' "$env")"; then
            log_error "Could not create the virtualenv $env."
            katana_pause "  Press Enter..."
            return 1
        fi
    fi
    if ! exec_silent "Installing Dependencies" \
        "$(printf '%q' "$env/bin/python") -m pip install -r $(printf '%q' "$repo/scripts/klippy-requirements.txt")"; then
        log_error "Installing the Python requirements into $env failed."
        katana_pause "  Press Enter..."
        return 1
    fi

    log_success "$label installed ($repo, $env). Use the Engine Manager to switch to it."
    katana_pause "  Press Enter..."
    return 0
}

function do_install_ratos() {
    install_engine_variant ratos "RatOS (Klipper fork)" "https://github.com/Rat-OS/klipper.git"
}

function do_install_kalico() {
    # Older KATANA releases cloned Kalico to ~/kalico and installed its
    # requirements into the active ~/klippy-env; the Engine Manager never found
    # that checkout. It is left untouched rather than moved, because an update
    # manager entry or a manual setup may point at it.
    if [[ -d "$HOME/kalico/.git" && ! -L "$HOME/kalico" ]]; then
        log_warn "Found an older Kalico checkout at ~/kalico. It is left as it is; the engine switch uses $(katana_engine_repo kalico). Remove ~/kalico yourself once you no longer need it."
    fi
    install_engine_variant kalico "Kalico" "https://github.com/KalicoCrew/kalico.git"
}

# System destinations for the Rust core installer. Overridable for tests,
# like KATANA_NGINX_DIR for the web UI installer.
function katana_systemd_dir() {
    printf '%s\n' "${KATANA_SYSTEMD_DIR:-/etc/systemd/system}"
}
function katana_polkit_dir() {
    printf '%s\n' "${KATANA_POLKIT_DIR:-/etc/polkit-1}"
}

# Rust backend for do_install_klipper / do_install_moonraker, selected only by
# an absolute KATANA_RUST_BIN. Once a mutating run starts, every failure is
# final for this invocation, including a malformed report: there is no retry
# through the Bash installer. do_install_* is the confirmed action itself (menu
# choice, Auto-Pilot, instance manager, headless --yes), so the apply call
# carries --yes; replacing a changed unit or polkit rule additionally needs the
# 'overwrite' consent class.
# Usage: katana_rust_core_install <klipper|moonraker> <--dry-run|--apply> <data_dir> <service> [port]
function katana_rust_core_install() {
    local component="$1" mode="$2" data_dir="$3" service="$4" port="${5:-}"
    local bin="${KATANA_RUST_BIN:-}" decoder="$KATANA_ROOT/katana_core/bridge_report.py"
    local command="install-$component" report detail rc=0 allow="${KATANA_ALLOW_DESTRUCTIVE:-}" user reason
    case "$component" in klipper|moonraker) ;; *) echo "Unknown core component: $component" >&2; return 1 ;; esac
    if [[ "$bin" != /* || ! -f "$bin" || ! -x "$bin" || ! -f "$decoder" ]] || ! command -v python3 >/dev/null; then
        echo "Rust $component install requires an absolute executable KATANA_RUST_BIN and the Python report decoder." >&2
        return 1
    fi
    user="$(id -un)" || return 1
    local args=("install-$component" --home "$HOME" --data-dir "$data_dir" --service "$service" --user "$user"
        --systemd-dir "$(katana_systemd_dir)" --log-file "${LOG_FILE:-/dev/null}" --json)
    if [[ "$component" == moonraker ]]; then
        args+=(--require-private-on-link --port "$port" --polkit-dir "$(katana_polkit_dir)")
        if [[ ${KATANA_TRUSTED_CLIENTS+x} ]]; then args+=(--trusted-clients "$KATANA_TRUSTED_CLIENTS"); fi
    fi
    if [[ "$mode" == "--dry-run" ]]; then
        command="plan-$component"
        args+=(--dry-run)
    elif [[ "$mode" == "--apply" ]]; then
        args+=(--yes)
        if katana_is_interactive; then
            allow=""
            if ! reason="$(KATANA_ALLOW_DESTRUCTIVE="" katana_rust_core_install "$component" --dry-run "$data_dir" "$service" "$port")"; then
                # Offer consent only when it makes the backend's plan viable.
                if ! KATANA_ALLOW_DESTRUCTIVE=overwrite katana_rust_core_install "$component" --dry-run "$data_dir" "$service" "$port" >/dev/null; then
                    printf '%s\n' "$reason" >&2
                    return 1
                fi
                if ! katana_confirm_destructive "  Replace the existing $component unit or polkit rules (a .katana-bak copy is kept)? [y/N]: " overwrite; then
                    printf '%s\n' "$reason" >&2
                    return 1
                fi
                allow=overwrite
            fi
        fi
    else
        echo "katana_rust_core_install: mode must be --dry-run or --apply" >&2
        return 1
    fi
    report=$(KATANA_ALLOW_DESTRUCTIVE="$allow" "$bin" "${args[@]}") || rc=$?
    if [[ "$rc" -gt 1 ]] || ! detail=$(printf '%s' "$report" | python3 "$decoder" --command "$command" --status "$rc"); then
        echo "Invalid Rust $component installer result (exit $rc)." >&2
        return 1
    fi
    printf '%s\n' "$detail"
    return "$rc"
}

function do_install_klipper() {
    local variant="${1:-Standard}"
    local data_dir="${2:-$HOME/printer_data}"
    local service_name="${3:-klipper}"
    
    log_info "Installing Klipper ($variant) into $data_dir..."
    if [[ -n "${KATANA_RUST_BIN:-}" ]]; then
        if [[ "$variant" != "Standard" ]]; then
            log_error "The Rust installer only provides the Standard Klipper variant."
            return 1
        fi
        if katana_rust_core_install klipper --apply "$data_dir" "$service_name"; then
            return 0
        fi
        log_error "Klipper installation failed."
        return 1
    fi
    
    # 0. System Dependencies
    log_info "Installing Klipper System Dependencies (sudo required)..."
    local k_deps=("virtualenv" "python3-dev" "libffi-dev" "build-essential" "libncurses-dev" "libusb-dev" "avrdude" "gcc-avr" "binutils-avr" "avr-libc" "stm32flash" "libnewlib-arm-none-eabi" "gcc-arm-none-eabi" "binutils-arm-none-eabi" "libusb-1.0-0-dev")
    
    wait_for_apt_lock
    katana_apt_get update -qq || return 1
    wait_for_apt_lock
    if katana_apt_get install -y "${k_deps[@]}"; then
        log_success "System dependencies installed."
    else
        log_error "Failed to install some dependencies. Check your internet connection."
        # Unattended, this is a hard stop: --yes authorises the installation, it
        # does not authorise continuing without a toolchain. Continuing here is
        # how a fleet host ends up with Klipper that cannot build firmware while
        # the installer exits 0.
        if ! katana_confirm "  Continue anyway? [y/N]: " no; then
            log_error "Aborting: required build dependencies are missing."
            return 1
        fi
    fi
    
    # 1. Repo & Env (Shared across instances)
    local repo_dir="$HOME/klipper"
    if [ ! -d "$repo_dir" ]; then
        exec_silent "Cloning Klipper" "git clone https://github.com/Klipper3d/klipper.git $repo_dir"
    fi

    local env_dir="$HOME/klippy-env"
    if [ ! -d "$env_dir" ]; then
        exec_silent "Creating VirtualEnv" "virtualenv -p python3 $env_dir"
        exec_silent "Installing Dependencies" "$env_dir/bin/pip install -r $repo_dir/scripts/klippy-requirements.txt"
    fi

    # 2. Instance Directories
    mkdir -p "$data_dir/config" "$data_dir/logs" "$data_dir/comms" "$data_dir/gcodes"

    # 3. Service File (Dynamic)
    if ! command -v install_service_from_template &> /dev/null; then
        log_error "Service Manager missing! Klipper service NOT installed."
        return 1
    fi
    if ! install_service_from_template "klipper" "$service_name" "$data_dir"; then
        log_error "Could not install the $service_name systemd unit."
        return 1
    fi

    # Deliberately tolerated: on a freshly imaged host there is no valid
    # printer.cfg and usually no MCU attached yet, so klipper is EXPECTED to
    # fail its first start — it goes online once the MCU is flashed and wired.
    # Treating this as a step failure would make every unattended provisioning
    # run fail on hardware that is not yet connected. The unit is installed and
    # enabled at this point, which is what this step is responsible for.
    sudo systemctl restart "$service_name" || \
        log_warn "$service_name did not start yet (expected until printer.cfg and MCU are in place)."

    # 4. Default Config (First time only)
    local config_file="$data_dir/config/printer.cfg"
    if [ ! -f "$config_file" ]; then
        log_info "Creating default printer.cfg..."
        cat > "$config_file" <<EOF
[stepper_x]
step_pin: PA2
dir_pin: !PA1
enable_pin: !PA3
microsteps: 16
rotation_distance: 40
full_steps_per_rotation: 200

[stepper_y]
step_pin: PA4
dir_pin: !PA5
enable_pin: !PA6
microsteps: 16
rotation_distance: 40
full_steps_per_rotation: 200

[stepper_z]
step_pin: PC14
dir_pin: !PC15
enable_pin: !PC13
microsteps: 16
rotation_distance: 8
full_steps_per_rotation: 200

[extruder]
step_pin: PA7
dir_pin: !PA8
enable_pin: !PA9
microsteps: 16
rotation_distance: 33.5
full_steps_per_rotation: 200

[heater_bed]
heater_pin: PC1

[fan]
pin: PC0

[mcu]
serial: /dev/serial/by-id/change-me

[printer]
kinematics: cartesian
max_velocity: 300
max_accel: 3000
max_z_velocity: 5
max_z_accel: 100
EOF
    fi

    log_success "Klipper instance '$service_name' ready."
}

# Print a validated list in config or preview format. An explicit override
# must be validated even if a previous config will be retained.
function katana_moonraker_trust() {
    local mode="$1" helper="${KATANA_ROOT}/katana_core/trusted_clients.py"
    if command -v python3 >/dev/null && [[ -r "$helper" ]]; then
        python3 -B "$helper" "$mode" ${KATANA_TRUSTED_CLIENTS+"$KATANA_TRUSTED_CLIENTS"}
    elif [[ ${KATANA_TRUSTED_CLIENTS+x} ]]; then
        echo "Cannot validate KATANA_TRUSTED_CLIENTS without the Python network parser." >&2
        return 2
    else
        local warning="localhost only (network parser unavailable). Edit [authorization] trusted_clients or set --trusted-clients (KATANA_TRUSTED_CLIENTS in Bash)."
        case "$mode" in
            plan) printf 'Trusted clients: 127.0.0.1, ::1. Warning: %s\n' "$warning" ;;
            config) printf 'Warning: %s\n' "$warning" >&2; printf '    %s\n' 127.0.0.1 ::1 ;;
            validate) return 0 ;;
        esac
    fi
}

function do_install_moonraker() {
    local data_dir="${1:-$HOME/printer_data}"
    local service_name="${2:-moonraker}"
    local port="${3:-7125}"
    
    log_info "Installing Moonraker into $data_dir (Port: $port)..."
    if [[ -n "${KATANA_RUST_BIN:-}" ]]; then
        if katana_rust_core_install moonraker --apply "$data_dir" "$service_name" "$port"; then
            return 0
        fi
        log_error "Moonraker installation failed."
        return 1
    fi
    
    if [[ ${KATANA_TRUSTED_CLIENTS+x} ]]; then katana_moonraker_trust validate || return 2; fi

    # 1. System Dependencies
    log_info "Installing system dependencies..."
    wait_for_apt_lock
    katana_apt_get update -qq || return 1
    wait_for_apt_lock
    if ! katana_apt_get install -y python3-virtualenv python3-dev liblmdb-dev \
        libopenjp2-7 libsodium-dev zlib1g-dev libjpeg-dev packagekit \
        python3-wheel python3-setuptools >>"${LOG_FILE:-/dev/null}" 2>&1; then
        if ! katana_is_interactive; then
            log_error "Moonraker system packages failed. Check ${LOG_FILE:-the log}."
            return 1
        fi
        log_warn "Some Moonraker system packages were unavailable — see ${LOG_FILE:-the log}."
    fi

    # 2. Clone Repo
    local repo_dir="$HOME/moonraker"
    if [ ! -d "$repo_dir" ]; then
        exec_silent "Cloning Moonraker" "git clone https://github.com/Arksine/moonraker.git $repo_dir"
    fi

    # 3. VirtualEnv + Requirements
    local env_dir="$HOME/moonraker-env"
    if [ ! -d "$env_dir" ]; then
        exec_silent "Creating VirtualEnv" "virtualenv -p python3 $env_dir"
    fi
    log_info "Installing Moonraker Python packages..."
    if ! "$env_dir/bin/pip" install --upgrade pip setuptools wheel >>"${LOG_FILE:-/dev/null}" 2>&1; then
        log_error "Could not bootstrap pip/setuptools/wheel in $env_dir — the virtualenv is unusable."
        return 1
    fi
    # Previously `pip install ... | tail -3`: the pipeline's exit status was
    # tail's, so every dependency failure was reported as success and Moonraker
    # was installed without its dependencies. The full output goes to the log,
    # the tail stays on screen, and the status is now pip's.
    if ! "$env_dir/bin/pip" install -r "$repo_dir/scripts/moonraker-requirements.txt" \
            >>"${LOG_FILE:-/dev/null}" 2>&1; then
        log_error "Moonraker dependency installation failed — last lines:"
        tail -n 10 "${LOG_FILE:-/dev/null}" 2>/dev/null || true
        return 1
    fi

    # 4. Instance Directories
    mkdir -p "$data_dir/config" "$data_dir/logs" "$data_dir/comms" "$data_dir/gcodes" "$data_dir/systemd"

    # 5. Instance Config (moonraker.conf) — regenerate if broken
    # Read-only Rust/Python validation, with basic Bash fallback when unavailable.
    local moonraker_conf="$data_dir/config/moonraker.conf" conf_rc=0 trusted_clients
    if [ -f "$moonraker_conf" ]; then
        katana_moonraker_conf_valid "$moonraker_conf" || conf_rc=$?
        case "$conf_rc" in
            0) ;;
            1)
                log_warn "Existing moonraker.conf is broken. Regenerating..."
                trusted_clients="$(katana_moonraker_trust config)" || return 1
                if ! mv "$moonraker_conf" "${moonraker_conf}.broken.$(date +%s)"; then
                    log_error "Could not preserve the broken Moonraker config. Aborting."
                    return 1
                fi
                ;;
            *)
                log_error "Could not validate moonraker.conf. Leaving it unchanged."
                return 1
                ;;
        esac
    fi
    if [ ! -f "$moonraker_conf" ]; then
        if [[ "$conf_rc" == 0 ]]; then trusted_clients="$(katana_moonraker_trust config)" || return 1; fi
        if [[ -e "$moonraker_conf" || -L "$moonraker_conf" ]] || ! (set -C; cat > "$moonraker_conf" <<EOF
[server]
host = 0.0.0.0
port = $port
klippy_uds_address = $data_dir/comms/klippy.sock

[authorization]
trusted_clients =
$trusted_clients
cors_domains =
    *://localhost
    *://localhost:*
    *://*.local
    *://*.local:*

[file_manager]
enable_object_processing = True

[octoprint_compat]

[history]

[update_manager]
enable_auto_refresh = True
EOF
        ); then
            log_error "Could not create $moonraker_conf."
            return 1
        fi
        log_success "moonraker.conf created."
    fi

    # 6. Service File (uses our template with direct Python path)
    if ! command -v install_service_from_template &> /dev/null; then
        log_error "Service Manager missing!"
        return 1
    fi
    if ! install_service_from_template "moonraker" "$service_name" "$data_dir"; then
        log_error "Could not install the $service_name systemd unit."
        return 1
    fi
    
    # 7. PolKit Permissions
    local current_user
    current_user=$(whoami)
    log_info "Setting up PolicyKit rules..."
    
    sudo mkdir -p /etc/polkit-1/rules.d
    sudo tee /etc/polkit-1/rules.d/moonraker.rules > /dev/null << POLRULES
// PolicyKit rules for Moonraker
polkit.addRule(function(action, subject) {
    if ((action.id == "org.freedesktop.systemd1.manage-units" ||
         action.id == "org.freedesktop.login1.power-off" ||
         action.id == "org.freedesktop.login1.power-off-multiple-sessions" ||
         action.id == "org.freedesktop.login1.reboot" ||
         action.id == "org.freedesktop.login1.reboot-multiple-sessions" ||
         action.id == "org.freedesktop.packagekit.system-sources-refresh" ||
         action.id == "org.freedesktop.packagekit.package-install" ||
         action.id == "org.freedesktop.packagekit.system-update") &&
        subject.user == "$current_user") {
        return polkit.Result.YES;
    }
});
POLRULES

    sudo mkdir -p /etc/polkit-1/localauthority/50-local.d
    sudo tee /etc/polkit-1/localauthority/50-local.d/moonraker.pkla > /dev/null << POLLIT
[Allow Moonraker All]
Identity=unix-user:$current_user
Action=org.freedesktop.systemd1.manage-units;org.freedesktop.login1.reboot;org.freedesktop.login1.reboot-multiple-sessions;org.freedesktop.login1.power-off;org.freedesktop.login1.power-off-multiple-sessions;org.freedesktop.packagekit.system-sources-refresh;org.freedesktop.packagekit.package-install;org.freedesktop.packagekit.system-update
ResultActive=yes
POLLIT

    log_success "PolicyKit rules installed."

    # 8. Start Service
    sudo systemctl daemon-reload
    # Tolerated: `enable` is idempotent and already done by the template
    # installer; a non-zero here (unit already enabled, no-op link) must not
    # abort the run.
    # shellcheck disable=SC2024 # the log is the invoking user's file; only the command needs root
    sudo systemctl enable "$service_name" >>"${LOG_FILE:-/dev/null}" 2>&1 || true
    # Tolerated at this line only so the health check below can produce a
    # readable diagnosis instead of a bare exit code.
    sudo systemctl restart "$service_name" || true

    # Unlike klipper, Moonraker does not need an MCU or a printer.cfg to run.
    # If it is not up after the grace period the install did not succeed, and
    # saying so is the entire point of an unattended installer: a warning here
    # used to let the step return 0 with no API server on the host.
    local waited=0
    while [ "$waited" -lt 15 ]; do
        if systemctl is-active --quiet "$service_name" 2>/dev/null; then
            log_success "Moonraker is RUNNING on port $port."
            return 0
        fi
        sleep 1
        waited=$((waited + 1))
    done

    log_error "Moonraker did not come up within 15s. Last log lines:"
    sudo journalctl -u "$service_name" -n 15 --no-pager 2>/dev/null || true
    return 1
}

function update_core_stack() {
    draw_header "UPDATE KLIPPER & MOONRAKER"
    echo "  1) Update Klipper"
    echo "  2) Update Moonraker"
    echo "  3) Update Both"
    echo "  B) Back"
    katana_read_menu ch "  >> " "CORE STACK UPDATE" || return

    case $ch in
        1) do_update_klipper ;;
        2) do_update_moonraker ;;
        3) do_update_klipper && do_update_moonraker ;;
        [bB]) return ;;
    esac
}

function do_update_klipper() {
    local klipper_dir="$HOME/klipper"
    
    if [ ! -d "$klipper_dir" ]; then
        log_error "Klipper not installed. Install it first."
        katana_pause
        return 1
    fi

    log_info "Updating Klipper..."
    
    cd "$klipper_dir" || { log_error "Klipper directory not found"; return 1; }
    
    # Auto-detect default branch (master or main)
    local branch=$(git symbolic-ref refs/remotes/origin/HEAD 2>/dev/null | sed 's@^refs/remotes/origin/@@')
    if [ -z "$branch" ]; then
        # Fallback: check which branch exists
        if git rev-parse --verify origin/master &>/dev/null; then
            branch="master"
        else
            branch="main"
        fi
    fi
    
    # Check for updates
    local current_sha=$(git rev-parse HEAD)
    git fetch origin
    local latest_sha=$(git rev-parse "origin/$branch" 2>/dev/null)
    
    if [ "$current_sha" == "$latest_sha" ]; then
        log_success "Klipper is already up to date."
    else
        log_info "Updating from $(git rev-parse --short HEAD) to $(git rev-parse --short "origin/$branch")..."
        git pull origin "$branch"
        
        # Rebuild
        log_info "Rebuilding Klipper..."
        make clean
        make -j"$(nproc)"
        
        # Restart service
        sudo systemctl restart klipper
        sleep 2
        
        if systemctl is-active --quiet klipper; then
            log_success "Klipper updated and restarted."
        else
            log_error "Klipper failed to start after update!"
        fi
    fi
    
    katana_pause
}

function do_update_moonraker() {
    local moonraker_dir="$HOME/moonraker"
    
    if [ ! -d "$moonraker_dir" ]; then
        log_error "Moonraker not installed. Install it first."
        katana_pause
        return 1
    fi

    log_info "Updating Moonraker..."
    
    cd "$moonraker_dir" || { log_error "Moonraker directory not found"; return 1; }
    
    # Auto-detect default branch
    local branch=$(git symbolic-ref refs/remotes/origin/HEAD 2>/dev/null | sed 's@^refs/remotes/origin/@@')
    if [ -z "$branch" ]; then
        if git rev-parse --verify origin/master &>/dev/null; then
            branch="master"
        else
            branch="main"
        fi
    fi
    
    # Check for updates
    local current_sha=$(git rev-parse HEAD)
    git fetch origin
    local latest_sha=$(git rev-parse "origin/$branch" 2>/dev/null)
    
    if [ "$current_sha" == "$latest_sha" ]; then
        log_success "Moonraker is already up to date."
    else
        log_info "Updating from $(git rev-parse --short HEAD) to $(git rev-parse --short "origin/$branch")..."
        git pull origin "$branch"
        
        # Install requirements
        log_info "Installing dependencies..."
        "$HOME/moonraker-env/bin/pip" install -r scripts/moonraker-requirements.txt --upgrade
        
        # Restart service
        sudo systemctl restart moonraker
        sleep 2
        
        if systemctl is-active --quiet moonraker; then
            log_success "Moonraker updated and restarted."
        else
            log_error "Moonraker failed to start after update!"
        fi
    fi
    
    katana_pause
}
