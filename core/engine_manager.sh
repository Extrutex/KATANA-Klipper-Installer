#!/bin/bash

# --- Engine Manager ---
# Handles switching between Klipper and Kalico using Symlinks.

function run_engine_manager() {
    draw_header "ENGINE MANAGER"
    echo -e "  Current Engine: $(get_current_engine)"
    echo ""
    echo "  1) Switch to KLIPPER (Standard)"
    echo "  2) Switch to KALICO (High-Performance)"
    echo "  3) Switch to RatOS (Klipper Fork)"
    echo "  B) Back"
    katana_read_menu ech "  >> " "ENGINE MANAGER" || return
    
    case $ech in
        1) switch_core_router "klipper" ;;
        2) switch_core_router "kalico" ;;
        3) switch_core_router "ratos" ;;
        [bB]) return ;;
    esac
}

function switch_core_router() {
    local target="$1"
    switch_core "$target"
}


# ------------------------------------------------------------------------------
# Engine layout
#
# Every engine owns two directories below $HOME:
#
#     <engine>_repo   the source checkout   (klipper_repo, kalico_repo, ratos_repo)
#     <engine>_env    its Python virtualenv (klipper_env,  kalico_env,  ratos_env)
#
# The active engine is reached through the two symlinks the klipper systemd unit
# uses (configs/templates/services/klipper.service.template):
#
#     ~/klipper    -> <engine>_repo
#     ~/klippy-env -> <engine>_env
#
# The installers (modules/engine/install_klipper.sh) and switch_core below use
# these helpers, so both sides agree on one set of paths. A plain installation
# has real directories at ~/klipper and ~/klippy-env instead; switch_core adopts
# them as klipper_repo/klipper_env (a rename, never a deletion) on first switch.
# ------------------------------------------------------------------------------
KATANA_ENGINES="klipper kalico ratos"

function katana_engine_known() {
    local candidate="$1" engine
    for engine in $KATANA_ENGINES; do
        [[ "$candidate" == "$engine" ]] && return 0
    done
    return 1
}

function katana_engine_repo() { printf '%s/%s_repo\n' "$HOME" "$1"; }
function katana_engine_env()  { printf '%s/%s_env\n'  "$HOME" "$1"; }

# A usable engine: a Klipper-style checkout and a virtualenv with an interpreter.
function katana_engine_installed() {
    local repo env
    repo="$(katana_engine_repo "$1")"
    env="$(katana_engine_env "$1")"
    [[ -f "$repo/klippy/klippy.py" && -x "$env/bin/python" ]]
}

# Classifies a path for the switch: link | absent | dir | other.
function _engine_path_kind() {
    local path="$1"
    if [[ -L "$path" ]]; then
        echo "link"
    elif [[ ! -e "$path" ]]; then
        echo "absent"
    elif [[ -d "$path" ]]; then
        echo "dir"
    else
        echo "other"
    fi
}

function get_current_engine() {
    local kind target engine
    kind="$(_engine_path_kind "$HOME/klipper")"
    case "$kind" in
        link)
            target="$(readlink "$HOME/klipper")"
            for engine in $KATANA_ENGINES; do
                if [[ "$target" == "$(katana_engine_repo "$engine")" ]]; then
                    case "$engine" in
                        kalico)  echo "${C_GREEN}KALICO${C_RESET}" ;;
                        ratos)   echo "${C_GREEN}RatOS${C_RESET}" ;;
                        klipper) echo "${C_CYAN}KLIPPER${C_RESET}" ;;
                    esac
                    return 0
                fi
            done
            echo "${C_WARN}UNKNOWN ($target)${C_RESET}"
            ;;
        dir)
            echo "${C_CYAN}KLIPPER${C_RESET} (plain checkout, not yet managed by the engine switch)"
            ;;
        *)
            echo "${C_RED}NOT INSTALLED${C_RESET}"
            ;;
    esac
}

# Restores a rename done by switch_core when a later step fails.
function _engine_undo_move() {
    local from="$1" to="$2"
    if [[ -e "$from" && ! -e "$to" ]]; then
        mv "$from" "$to" || log_error "Could not move $from back to $to — restore it by hand."
    fi
}

# Klipper, Kalico and RatOS each speak the MCU protocol of their own source
# tree: after a switch the host refuses an MCU that runs firmware built from
# another engine. KATANA never flashes on its own here - it says so, before the
# confirmation and again after the switch.
function _engine_firmware_notice() {
    local target="$1"
    log_warn "MCU firmware: after switching to '$target', every MCU (mainboard, toolhead, CAN boards)"
    log_warn "must run firmware built from the '$target' source tree. KATANA does not flash"
    log_warn "automatically. Rebuild and flash each board: FORGE -> Build & Flash."
}

function switch_core() {
    local target="$1"
    local target_repo target_env klipper_kind env_kind adopt=0
    local link_repo="$HOME/klipper" link_env="$HOME/klippy-env"

    if ! katana_engine_known "$target"; then
        log_error "Unknown engine: $target (known: $KATANA_ENGINES)"
        return 1
    fi
    target_repo="$(katana_engine_repo "$target")"
    target_env="$(katana_engine_env "$target")"
    log_info "Initiating switch to: $target"

    klipper_kind="$(_engine_path_kind "$link_repo")"
    env_kind="$(_engine_path_kind "$link_env")"

    # A plain installation (real ~/klipper and ~/klippy-env) becomes the
    # "klipper" engine by renaming, so switching back later finds it again.
    if [[ "$klipper_kind" == "dir" || "$env_kind" == "dir" ]]; then
        if [[ "$klipper_kind" != "dir" || "$env_kind" != "dir" ]]; then
            log_error "~/klipper is '$klipper_kind' and ~/klippy-env is '$env_kind'. Only both real directories (a plain install) or both symlinks can be switched — nothing changed."
            katana_pause "  Press Enter..."
            return 1
        fi
        if [[ -e "$(katana_engine_repo klipper)" || -e "$(katana_engine_env klipper)" ]]; then
            log_error "~/klipper is a real directory, but $(katana_engine_repo klipper) or $(katana_engine_env klipper) already exists. Which one is the real Klipper is ambiguous — resolve it by hand. Nothing changed."
            katana_pause "  Press Enter..."
            return 1
        fi
        adopt=1
    elif [[ "$klipper_kind" == "other" || "$env_kind" == "other" ]]; then
        log_error "~/klipper or ~/klippy-env exists but is neither a directory nor a symlink — nothing changed."
        katana_pause "  Press Enter..."
        return 1
    fi

    # The target must be complete before anything is stopped. After adoption the
    # plain checkout IS the klipper engine, so it is checked at its current path.
    if [[ "$adopt" -eq 1 && "$target" == "klipper" ]]; then
        log_info "~/klipper is already the active plain Klipper checkout — nothing to switch."
        katana_pause "  Press Enter..."
        return 0
    fi
    if ! katana_engine_installed "$target"; then
        log_error "Engine '$target' is not installed ($target_repo with klippy/klippy.py and $target_env/bin/python required). Install it first from the Core Engine Installer."
        katana_pause "  Press Enter..."
        return 1
    fi
    if [[ "$klipper_kind" == "link" && "$env_kind" == "link" \
          && "$(readlink "$link_repo")" == "$target_repo" \
          && "$(readlink "$link_env")" == "$target_env" ]]; then
        log_info "Engine '$target' is already active."
        katana_pause "  Press Enter..."
        return 0
    fi

    local plan="~/klipper -> $target_repo, ~/klippy-env -> $target_env"
    if [[ "$adopt" -eq 1 ]]; then
        plan="move ~/klipper -> $(katana_engine_repo klipper) and ~/klippy-env -> $(katana_engine_env klipper) (nothing is deleted), then $plan"
    fi
    _engine_firmware_notice "$target"
    if ! katana_confirm_destructive \
        "  Switch engine to '$target'? Klipper stops; $plan. [y/N]: " \
        overwrite; then
        log_info "Engine switch cancelled — nothing changed."
        return 1
    fi

    if ! exec_silent "Stopping Klipper Service" "sudo systemctl stop klipper"; then
        log_error "Klipper did not stop — the engine is left as it was."
        katana_pause "  Press Enter..."
        return 1
    fi

    if [[ "$adopt" -eq 1 ]]; then
        if ! mv "$link_repo" "$(katana_engine_repo klipper)"; then
            log_error "Could not move ~/klipper to $(katana_engine_repo klipper) — nothing changed."
            exec_silent "Restarting Klipper Service" "sudo systemctl start klipper" || true
            katana_pause "  Press Enter..."
            return 1
        fi
        if ! mv "$link_env" "$(katana_engine_env klipper)"; then
            log_error "Could not move ~/klippy-env to $(katana_engine_env klipper) — undoing the first move."
            _engine_undo_move "$(katana_engine_repo klipper)" "$link_repo"
            exec_silent "Restarting Klipper Service" "sudo systemctl start klipper" || true
            katana_pause "  Press Enter..."
            return 1
        fi
        # The adopted virtualenv keeps working through the symlink: its own
        # bin/python finds pyvenv.cfg next to it. Scripts inside it (pip) still
        # carry the old ~/klippy-env shebang, so run them via
        # klipper_env/bin/python -m pip when this engine is not the active one.
        log_info "Plain Klipper install adopted as engine 'klipper'."
    fi

    # Only symlinks or nothing are left at both paths here, so `ln -sfn`
    # replaces a link and never touches a directory.
    if ! ln -sfn "$target_repo" "$link_repo" || ! ln -sfn "$target_env" "$link_env"; then
        log_error "Could not point ~/klipper and ~/klippy-env at '$target'. Check both links by hand before starting Klipper."
        katana_pause "  Press Enter..."
        return 1
    fi
    log_success "Symlinks redirected to $target."

    if ! exec_silent "Restarting Klipper Service" "sudo systemctl start klipper"; then
        log_error "The links point at '$target', but Klipper did not start. Check: journalctl -u klipper"
        _engine_firmware_notice "$target"
        katana_pause "  Press Enter..."
        return 1
    fi

    log_success "Successfully switched to $target."
    _engine_firmware_notice "$target"
    katana_pause "  Press Enter..."
    return 0
}
