#!/bin/bash
# modules/ui/install_ui.sh


function install_ui_stack() {
    while true; do
        draw_header "🌐 WEB INTERFACE MANAGER"
        echo ""
        echo "  [1] Install Mainsail"
        echo "  [2] Install Fluidd"
        echo "  [3] Install HORIZON"
        echo ""
        echo "  --- Uninstall / Reinstall ---"
        echo "  [4] Uninstall Mainsail"
        echo "  [5] Uninstall Fluidd"
        echo "  [6] Uninstall HORIZON"
        echo "  [7] Uninstall ALL UIs"
        echo ""
        echo "  [B] Back"
        echo ""
        katana_read_menu ch "  >> COMMAND: " "WEB UI" || return
        
        case $ch in
            1) do_install_mainsail ;;
            2) do_install_fluidd ;;
            3) do_install_horizon ;;
            4) uninstall_mainsail ;;
            5) uninstall_fluidd ;;
            6) uninstall_horizon ;;
            7) uninstall_all_ui ;;
            [bB]) return ;;
            *) log_error "Invalid Selection" ;;
        esac
    done
}

# ==============================================================================
# WEB UI BUNDLE DEPLOYMENT
# ------------------------------------------------------------------------------
# Mainsail, Fluidd and HORIZON are all shipped as a release ZIP of a static
# site. The previous implementation ("Simplified placeholder logic as real
# logic was lost") checked no exit code at all: wget, unzip and rm could each
# fail and the function still logged success. A 404, a truncated download or a
# full disk produced an empty $HOME/mainsail, a green log line and an nginx
# vhost serving nothing — the failure surfaced days later as a blank browser
# tab.
#
# Versions are pinned. Downloading releases/latest meant two hosts provisioned
# a day apart ran different UIs, and nothing verified what arrived. Every UI
# now has exactly one version and one SHA-256 in configs/ui_versions.conf, the
# archive is verified before it is extracted, and a missing version or
# checksum aborts the installation instead of installing something unverified.
# ==============================================================================

# Path of the pin file. KATANA_ROOT is set in every context that loads this
# module (katanaos.sh, the test harnesses).
function katana_ui_versions_file() {
    printf '%s\n' "${KATANA_ROOT:?KATANA_ROOT not set}/configs/ui_versions.conf"
}

# Reads the pin of <ui> from configs/ui_versions.conf. The file is parsed line
# by line and every field is validated — it is never sourced.
# Sets KATANA_UI_REPO, KATANA_UI_ASSET, KATANA_UI_VERSION, KATANA_UI_SHA256
# ("-" stands for "not set"). Returns 1 with a message when the entry is
# missing or malformed.
function katana_ui_pin() {
    local want="$1" file line ui repo asset version sha extra found=0
    file="$(katana_ui_versions_file)" || return 1
    if [ ! -f "$file" ]; then
        log_error "Versionsdatei fehlt: $file"
        return 1
    fi
    while IFS= read -r line || [ -n "$line" ]; do
        line="${line%$'\r'}"
        case "$line" in ''|'#'*) continue ;; esac
        extra=""
        read -r ui repo asset version sha extra <<<"$line"
        [ "$ui" = "$want" ] || continue
        if [ "$found" -eq 1 ]; then
            log_error "$want: mehr als ein Eintrag in $file – nicht eindeutig."
            return 1
        fi
        found=1
        if [ -n "$extra" ] || [ -z "$sha" ]; then
            log_error "$want: Eintrag in $file hat nicht genau 5 Spalten."
            return 1
        fi
        if [[ ! "$repo" =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]]; then
            log_error "$want: ungültiges Repo '$repo' in $file."
            return 1
        fi
        if [[ ! "$asset" =~ ^[A-Za-z0-9_.-]+\.zip$ ]]; then
            log_error "$want: ungültiges Asset '$asset' in $file."
            return 1
        fi
        if [ "$version" != "-" ] && [[ ! "$version" =~ ^v?[0-9][0-9A-Za-z.+-]*$ ]]; then
            log_error "$want: ungültige Version '$version' in $file."
            return 1
        fi
        if [ "$sha" != "-" ] && [ "$sha" != "release" ] && ! katana_sha256_valid "$sha"; then
            log_error "$want: ungültige Prüfsumme '$sha' in $file (64 Hex-Zeichen, 'release' oder '-')."
            return 1
        fi
        KATANA_UI_REPO="$repo"
        KATANA_UI_ASSET="$asset"
        KATANA_UI_VERSION="$version"
        KATANA_UI_SHA256="$sha"
    done < "$file"
    if [ "$found" -eq 0 ]; then
        log_error "$want: kein Eintrag in $file."
        return 1
    fi
    return 0
}

# Resolves where <ui> is downloaded from and how it is verified.
# Sets KATANA_UI_URL and KATANA_UI_EXPECTED, where KATANA_UI_EXPECTED is either
# a 64-hex checksum or "release" (read it from "$KATANA_UI_URL.sha256").
#
# Mirror override, for shops behind a proxy or on an isolated line:
#   KATANA_<UI>_URL     replaces the GitHub URL (https:// or file://)
#   KATANA_<UI>_SHA256  checksum for that URL; without it the pinned checksum
#                       applies, i.e. the mirror must serve the pinned file
# A checksum override without a URL override is refused: it would silently
# accept a different file from the official source.
function katana_web_ui_source() {
    local ui_type="$1" upper url_var sha_var url_override sha_override
    case "$ui_type" in
        mainsail|fluidd|horizon) ;;
        *) log_error "Unbekannte Weboberfläche '$ui_type'."; return 1 ;;
    esac
    katana_ui_pin "$ui_type" || return 1

    upper="$(printf '%s' "$ui_type" | tr '[:lower:]' '[:upper:]')"
    url_var="KATANA_${upper}_URL"
    sha_var="KATANA_${upper}_SHA256"
    url_override="${!url_var:-}"
    sha_override="${!sha_var:-}"

    if [ -n "$sha_override" ] && [ -z "$url_override" ]; then
        log_error "$sha_var ist gesetzt, $url_var nicht – eine Prüfsumme ersetzt man nur zusammen mit der Quelle."
        return 1
    fi

    if [ -n "$url_override" ]; then
        case "$url_override" in
            https://*|file://*) ;;
            *) log_error "$url_var muss mit https:// oder file:// beginnen."; return 1 ;;
        esac
        KATANA_UI_URL="$url_override"
        if [ -n "$sha_override" ]; then
            sha_override="$(printf '%s' "$sha_override" | tr 'A-F' 'a-f')"
            if ! katana_sha256_valid "$sha_override"; then
                log_error "$sha_var ist keine gültige SHA-256 (64 Hex-Zeichen)."
                return 1
            fi
            KATANA_UI_EXPECTED="$sha_override"
            return 0
        fi
    else
        if [ "$KATANA_UI_VERSION" = "-" ]; then
            log_error "$ui_type: keine feste Version freigegeben ($(katana_ui_versions_file))."
            if [ "$ui_type" = "horizon" ]; then
                log_error "HORIZON hat noch kein veröffentlichtes Release mit $KATANA_UI_ASSET und $KATANA_UI_ASSET.sha256."
                log_error "Erst das Release veröffentlichen, dann den Tag in der Versionsdatei eintragen."
            fi
            return 1
        fi
        KATANA_UI_URL="https://github.com/$KATANA_UI_REPO/releases/download/$KATANA_UI_VERSION/$KATANA_UI_ASSET"
    fi

    if [ "$KATANA_UI_SHA256" = "-" ]; then
        log_error "$ui_type: keine Prüfsumme eingetragen ($(katana_ui_versions_file)) – ungeprüft wird nichts installiert."
        return 1
    fi
    KATANA_UI_EXPECTED="$KATANA_UI_SHA256"
    return 0
}

# Downloads <url> to <dest>. curl and wget are both accepted because the target
# images differ; a missing downloader is an error, not a silent skip.
function katana_fetch_url() {
    local url="$1" dest="$2"

    if command -v curl >/dev/null 2>&1; then
        # --fail: an HTTP 404 must not be written to disk as a 9-byte "file"
        # and then fail confusingly in unzip. -L follows the release redirect,
        # but only to https (same policy as the update-api).
        curl -fsSL --proto '=https,file' --proto-redir '=https' --retry 2 \
            --connect-timeout 20 -o "$dest" "$url"
        return $?
    fi

    if command -v wget >/dev/null 2>&1; then
        case "$url" in
            https://*) ;;
            *) log_error "wget kann nur https:// laden: $url"; return 1 ;;
        esac
        wget -q --tries=3 --timeout=20 -O "$dest" "$url"
        return $?
    fi

    log_error "Neither curl nor wget is available — cannot download $url"
    return 1
}

# Installs a web UI release bundle into $install_dir.
#
# Order of operations, and why:
#   1. stage in a directory NEXT TO the target, not in /tmp — the final step is
#      then a rename on the same filesystem, i.e. atomic. A /tmp staging area
#      turns the last step into a cross-device copy that can fail halfway and
#      leave exactly the broken half-install this function exists to prevent.
#   2. download with a checked exit code
#   3. verify the SHA-256 (pinned, or from <asset>.sha256 of the same release)
#      before anything reads the archive's content
#   4. `unzip -t` and a path check (no absolute paths, '..', symlinks), so a
#      truncated, corrupted or hostile archive is named as such instead of
#      producing a partial tree
#   5. extract, then verify index.html actually exists — a ZIP that unpacks
#      cleanly but is not a web bundle is still a failed install
#   6. swap into place, keeping the previous version until the new one is in
#
# The body runs in a subshell so `trap ... EXIT` cleans the staging directory on
# every exit path including failure, without installing an EXIT trap into the
# long-lived interactive shell. The subshell also confines `set -euo pipefail`
# to this block: any unchecked command failure aborts the deployment instead of
# falling through to a success message.
function install_web_ui_bundle() {
    local ui_type="$1"
    local install_dir="$2"

    if ! katana_web_ui_source "$ui_type"; then
        log_error "$ui_type: Quelle oder Prüfsumme nicht festgelegt – Abbruch, nichts verändert."
        return 1
    fi
    local url="$KATANA_UI_URL" expected_pin="$KATANA_UI_EXPECTED"
    local version="$KATANA_UI_VERSION"

    log_info "Deploying $ui_type from $url"

    (
        set -euo pipefail

        parent_dir="$(dirname "$install_dir")"
        mkdir -p "$parent_dir"

        staging="$(mktemp -d "$parent_dir/.katana-${ui_type}.XXXXXX")"
        trap 'rm -rf "$staging"' EXIT

        archive="$staging/bundle.zip"

        if ! katana_fetch_url "$url" "$archive"; then
            log_error "$ui_type: download failed ($url) — check network, proxy or release URL."
            exit 1
        fi

        if [ ! -s "$archive" ]; then
            log_error "$ui_type: downloaded archive is empty ($url)."
            exit 1
        fi

        expected="$expected_pin"
        if [ "$expected" = "release" ]; then
            if ! katana_fetch_url "$url.sha256" "$staging/bundle.zip.sha256"; then
                log_error "$ui_type: Prüfsumme $url.sha256 nicht abrufbar – ungeprüft wird nichts installiert."
                exit 1
            fi
            if ! expected="$(katana_sha256_from_sumfile "$staging/bundle.zip.sha256")"; then
                log_error "$ui_type: $url.sha256 enthält keine gültige SHA-256."
                exit 1
            fi
        fi
        if ! katana_sha256_verify "$archive" "$expected"; then
            log_error "$ui_type: SHA-256 stimmt nicht (erwartet $expected, erhalten ${KATANA_SHA256_ACTUAL:-?}) – Abbruch vor dem Entpacken."
            exit 1
        fi

        # Integrity before extraction: unzip -t reads the central directory and
        # CRCs every member, which is what catches a truncated transfer.
        if ! unzip -tqq "$archive" >>"${LOG_FILE:-/dev/null}" 2>&1; then
            log_error "$ui_type: archive is corrupt (failed unzip -t) — download incomplete or not a ZIP."
            exit 1
        fi
        if ! katana_zip_safe "$archive"; then
            log_error "$ui_type: Archiv enthält absolute Pfade, '..', Symlinks oder Sonderdateien – abgelehnt."
            exit 1
        fi

        if ! unzip -q "$archive" -d "$staging/payload" >>"${LOG_FILE:-/dev/null}" 2>&1; then
            log_error "$ui_type: extraction failed — check free disk space and permissions on $parent_dir."
            exit 1
        fi
        if ! katana_tree_plain "$staging/payload"; then
            log_error "$ui_type: entpackter Baum enthält Symlinks oder Sonderdateien – abgelehnt."
            exit 1
        fi

        if [ ! -f "$staging/payload/index.html" ]; then
            log_error "$ui_type: archive contains no index.html — this is not a $ui_type web bundle."
            exit 1
        fi

        # HORIZON bundles are managed by the update-api afterwards; it only
        # ever replaces a directory carrying the marker or a .version file
        # (ua_web_managed in modules/system/update_api.sh).
        if [ "$ui_type" = "horizon" ]; then
            if [ ! -f "$staging/payload/.version" ] && [ "$version" != "-" ]; then
                printf '%s\n' "$version" > "$staging/payload/.version"
            fi
            printf 'managed by KATANA install_ui\n' > "$staging/payload/.horizon-install"
        fi

        # Swap. The previous install is kept aside until the new tree is in
        # place, so a failure here never leaves the host without a UI.
        previous=""
        if [ -e "$install_dir" ]; then
            previous="${install_dir}.replaced.$(date +%s)"
            mv "$install_dir" "$previous"
        fi

        if ! mv "$staging/payload" "$install_dir"; then
            log_error "$ui_type: could not move the new bundle into $install_dir."
            if [ -n "$previous" ]; then
                mv "$previous" "$install_dir"
                log_warn "$ui_type: restored the previous installation."
            fi
            exit 1
        fi

        if [ -n "$previous" ]; then
            rm -rf "$previous"
        fi

        exit 0
    ) || return 1

    log_success "$ui_type bundle deployed to $install_dir"
    return 0
}

function do_install_mainsail() {
    log_info "Installing Mainsail..."

    local install_dir="$HOME/mainsail"
    if [ -d "$install_dir" ] && [ -f "$install_dir/index.html" ]; then
        log_warn "Mainsail already exists at $install_dir — skipping download."
    elif ! install_web_ui_bundle "mainsail" "$install_dir"; then
        log_error "Mainsail installation aborted."
        return 1
    fi

    # Configure Nginx
    if ! setup_nginx "mainsail"; then
        log_error "Mainsail: nginx configuration failed."
        return 1
    fi

    # Add to Moonraker Update Manager. Optional: a missing update manager is a
    # degraded install, not a failed one — the UI itself is already serving.
    if source "$KATANA_ROOT/modules/system/moonraker_update_manager.sh" 2>/dev/null; then
        add_update_manager_entry "Mainsail" "web" "$HOME/mainsail" "" "" "stable" "mainsail-crew/mainsail" \
            || log_warn "Mainsail: could not register with the Moonraker update manager."
    fi

    log_success "Mainsail Installed."
    katana_pause
}

function do_install_fluidd() {
    log_info "Installing Fluidd..."

    local install_dir="$HOME/fluidd"
    if [ -d "$install_dir" ] && [ -f "$install_dir/index.html" ]; then
        log_warn "Fluidd already exists at $install_dir — skipping download."
    elif ! install_web_ui_bundle "fluidd" "$install_dir"; then
        log_error "Fluidd installation aborted."
        return 1
    fi

    # Configure Nginx
    if ! setup_nginx "fluidd"; then
        log_error "Fluidd: nginx configuration failed."
        return 1
    fi

    # Add to Moonraker Update Manager (see do_install_mainsail).
    if source "$KATANA_ROOT/modules/system/moonraker_update_manager.sh" 2>/dev/null; then
        add_update_manager_entry "Fluidd" "web" "$HOME/fluidd" "" "" "stable" "fluidd-core/fluidd" \
            || log_warn "Fluidd: could not register with the Moonraker update manager."
    fi

    log_success "Fluidd Installed."
    katana_pause
}

# HORIZON: same pipeline as Mainsail/Fluidd (pinned version, SHA-256 from the
# release's horizon.zip.sha256, KATANA's nginx vhost). No Moonraker update
# manager entry: HORIZON releases carry no release_info.json for Moonraker's
# web updater. Updates go through `katanaos.sh update-api upgrade -- horizon`
# (docs/UPDATE_API.md), which verifies the same checksum file.
function do_install_horizon() {
    log_info "Installing HORIZON..."

    local install_dir="$HOME/horizon"
    if [ -d "$install_dir" ] && [ -f "$install_dir/index.html" ]; then
        log_warn "HORIZON already exists at $install_dir — skipping download."
    elif ! install_web_ui_bundle "horizon" "$install_dir"; then
        log_error "HORIZON installation aborted."
        return 1
    fi

    if ! setup_nginx "horizon"; then
        log_error "HORIZON: nginx configuration failed."
        return 1
    fi

    log_success "HORIZON Installed. Updates: ./katanaos.sh update-api upgrade -- horizon"
    katana_pause
}



function uninstall_mainsail() {
    draw_header "UNINSTALL MAINSAIL"
    echo ""
    # Destructive and never implied by --yes. Phase 0 gave this a defaulted
    # "no"; it now refuses out loud, like every other uninstall path, so an
    # unattended caller learns why nothing was removed.
    if ! katana_confirm_destructive "  Uninstall Mainsail? [y/N]: " uninstall; then return 1; fi
    
    log_info "Removing Mainsail..."
    rm -rf "$HOME/mainsail"
    sudo rm -f /etc/nginx/sites-enabled/mainsail /etc/nginx/sites-available/mainsail
    sudo systemctl restart nginx
    draw_success "Mainsail uninstalled."
    katana_pause
}

function uninstall_fluidd() {
    draw_header "UNINSTALL FLUIDD"
    echo ""
    # Same rule as uninstall_mainsail.
    if ! katana_confirm_destructive "  Uninstall Fluidd? [y/N]: " uninstall; then return 1; fi
    
    log_info "Removing Fluidd..."
    rm -rf "$HOME/fluidd"
    sudo rm -f /etc/nginx/sites-enabled/fluidd /etc/nginx/sites-available/fluidd
    sudo systemctl restart nginx
    draw_success "Fluidd uninstalled."
    katana_pause
}

function uninstall_horizon() {
    draw_header "UNINSTALL HORIZON"
    echo ""
    # Same rule as uninstall_mainsail.
    if ! katana_confirm_destructive "  Uninstall HORIZON? [y/N]: " uninstall; then return 1; fi

    log_info "Removing HORIZON..."
    rm -rf "$HOME/horizon"
    sudo rm -f /etc/nginx/sites-enabled/horizon /etc/nginx/sites-available/horizon
    sudo systemctl restart nginx
    draw_success "HORIZON uninstalled."
    katana_pause
}

function uninstall_all_ui() {
    draw_header "UNINSTALL ALL UIs"
    echo ""
    # Same rule as uninstall_mainsail.
    if ! katana_confirm_destructive "  Uninstall ALL web interfaces? [y/N]: " uninstall; then return 1; fi
    
    log_info "Removing all UIs..."
    rm -rf "$HOME/mainsail" "$HOME/fluidd" "$HOME/horizon"
    sudo rm -f /etc/nginx/sites-enabled/mainsail /etc/nginx/sites-available/mainsail
    sudo rm -f /etc/nginx/sites-enabled/fluidd /etc/nginx/sites-available/fluidd
    sudo rm -f /etc/nginx/sites-enabled/horizon /etc/nginx/sites-available/horizon
    sudo systemctl restart nginx
    draw_success "All UIs uninstalled."
    katana_pause
}

function do_remove_ui() {
    # Had no confirmation at all, while the three functions above it did —
    # and it deletes the same directories they do.
    if ! katana_confirm_destructive "  Mainsail und Fluidd entfernen? [y/N]: " uninstall; then return 1; fi
    log_info "Removing UI..."
    rm -rf "$HOME/mainsail" "$HOME/fluidd"
    log_success "UI Removed."
    katana_pause
}

function setup_nginx() {
    local ui_type="$1" # mainsail, fluidd or horizon
    case "$ui_type" in
        mainsail|fluidd|horizon) ;;
        *) log_error "setup_nginx: unknown web UI '$ui_type'."; return 1 ;;
    esac
    log_info "Configuring Nginx for $ui_type..."
    
    # Check if nginx is installed
    if ! command -v nginx &> /dev/null; then
        if declare -f wait_for_apt_lock > /dev/null 2>&1; then wait_for_apt_lock; fi
        if sudo -n true 2>/dev/null; then
            sudo apt-get install -y nginx
        else
            echo "  [!] Sudo required to install nginx."
            sudo apt-get install -y nginx
        fi
    fi
    
    # Determine port - first UI gets 80, second gets 81
    local port=80
    local default_flag="default_server"
    
    # Check if another UI is already using port 80
    local other
    for other in mainsail fluidd horizon; do
        if [ "$other" != "$ui_type" ] && [ -f "/etc/nginx/sites-available/$other" ]; then
            port=81
            default_flag=""
            break
        fi
    done
    
    # Check nginx ports already configured
    local existing_ports=$(grep -r "listen" /etc/nginx/sites-enabled/ 2>/dev/null | grep -oP '\d+' | sort -u || true)
    while echo "$existing_ports" | grep -q "^${port}$"; do
        port=$((port + 1))
    done
    
    log_info "Using port: $port"
    
    local cfg_file="/etc/nginx/sites-available/$ui_type"
    local root_dir="$HOME/$ui_type"
    
    # Backup existing config if exists
    if [ -f "$cfg_file" ]; then
        sudo cp "$cfg_file" "$cfg_file.bak"
    fi
    
    # Remove old symlink if exists
    sudo rm -f "/etc/nginx/sites-enabled/$ui_type"
    
    # Create nginx config with determined port
    sudo tee "$cfg_file" > /dev/null <<EOF
server {
    listen $port $default_flag;
    listen [::]:$port $default_flag;
    
    server_name _;
    
    access_log /var/log/nginx/${ui_type}_access.log;
    error_log /var/log/nginx/${ui_type}_error.log;

    client_max_body_size 100M;

    location / {
        root $root_dir;
        index index.html index.htm;
        try_files \$uri \$uri/ /index.html;
    }

    location /api {
        proxy_pass http://localhost:7125;
        proxy_set_header Host \$http_host;
        proxy_set_header X-Real-IP \$remote_addr;
        proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto \$scheme;
    }

    location /access {
        proxy_pass http://localhost:7125;
        proxy_set_header Host \$http_host;
        proxy_set_header X-Real-IP \$remote_addr;
        proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto \$scheme;
    }

    location /server {
        proxy_pass http://localhost:7125;
        proxy_set_header Host \$http_host;
        proxy_set_header X-Real-IP \$remote_addr;
        proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto \$scheme;
    }

    location /websocket {
        proxy_pass http://localhost:7125/websocket;
        proxy_http_version 1.1;
        proxy_set_header Upgrade \$http_upgrade;
        proxy_set_header Connection "upgrade";
        proxy_set_header Host \$http_host;
        proxy_set_header X-Real-IP \$remote_addr;
        proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto \$scheme;
        proxy_read_timeout 86400;
    }

    location /printer {
        proxy_pass http://localhost:7125;
        proxy_set_header Host \$http_host;
        proxy_set_header X-Real-IP \$remote_addr;
        proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto \$scheme;
    }

    location /machine {
        proxy_pass http://localhost:7125;
        proxy_set_header Host \$http_host;
        proxy_set_header X-Real-IP \$remote_addr;
        proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto \$scheme;
    }
}
EOF
    
    # Fix permissions for Nginx - CRITICAL FOR 403 REDIRECT LOOP
    log_info "Fixing permissions for $root_dir..."
    # 1. Ensure the user home dir is traversing for others (o+x)
    sudo chmod o+x "$HOME"
    
    # 2. Ensure the UI folder is readable/executable for everyone
    # $USER is not exported by every login/cron/systemd context; id -un always is.
    local run_user="${USER:-$(id -un)}"
    sudo chown -R "$run_user":"$run_user" "$root_dir"
    sudo chmod -R 755 "$root_dir"
    
    # Enable site
    sudo ln -sf "$cfg_file" /etc/nginx/sites-enabled/
    
    # Disable default if exists and this is first UI
    if [ "$port" = "80" ] && [ -L /etc/nginx/sites-enabled/default ]; then
        sudo rm -f /etc/nginx/sites-enabled/default
    fi
    
    # Test and restart
    if sudo nginx -t; then
        sudo systemctl enable nginx
        sudo systemctl start nginx
        sudo systemctl reload nginx
        log_success "Nginx configured for $ui_type on port $port"
        return 0
    fi

    # A broken vhost means the UI is not reachable. Reporting that as success
    # was the second half of the same bug as the placeholder installer: the
    # caller's last command was the `head` of the diagnostic output, so
    # setup_nginx returned 0 on a failed config test.
    log_error "Nginx config test failed — $ui_type is NOT being served."
    sudo nginx -t 2>&1 | head -20
    return 1
}
