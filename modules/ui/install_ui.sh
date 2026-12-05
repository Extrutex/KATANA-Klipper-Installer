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
        log_error "Version file missing: $file"
        return 1
    fi
    while IFS= read -r line || [ -n "$line" ]; do
        line="${line%$'\r'}"
        case "$line" in ''|'#'*) continue ;; esac
        extra=""
        read -r ui repo asset version sha extra <<<"$line"
        [ "$ui" = "$want" ] || continue
        if [ "$found" -eq 1 ]; then
            log_error "$want: more than one entry in $file – ambiguous."
            return 1
        fi
        found=1
        if [ -n "$extra" ] || [ -z "$sha" ]; then
            log_error "$want: entry in $file does not have exactly 5 columns."
            return 1
        fi
        if [[ ! "$repo" =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]]; then
            log_error "$want: invalid repo '$repo' in $file."
            return 1
        fi
        if [[ ! "$asset" =~ ^[A-Za-z0-9_.-]+\.zip$ ]]; then
            log_error "$want: invalid asset '$asset' in $file."
            return 1
        fi
        if [ "$version" != "-" ] && [[ ! "$version" =~ ^v?[0-9][0-9A-Za-z.+-]*$ ]]; then
            log_error "$want: invalid version '$version' in $file."
            return 1
        fi
        if [ "$sha" != "-" ] && [ "$sha" != "release" ] && ! katana_sha256_valid "$sha"; then
            log_error "$want: invalid checksum '$sha' in $file (64 hex digits, 'release' or '-')."
            return 1
        fi
        KATANA_UI_REPO="$repo"
        KATANA_UI_ASSET="$asset"
        KATANA_UI_VERSION="$version"
        KATANA_UI_SHA256="$sha"
    done < "$file"
    if [ "$found" -eq 0 ]; then
        log_error "$want: no entry in $file."
        return 1
    fi
    return 0
}

# Resolves where <ui> is downloaded from and how it is verified.
# Sets KATANA_UI_URL and KATANA_UI_EXPECTED, where KATANA_UI_EXPECTED is either
# a 64-hex checksum or "release" (read it from "$KATANA_UI_URL.sha256" of the
# pinned GitHub release).
#
# A UI without a released version ("-") is never installed, not even from a
# mirror: the pin is the release decision, a mirror only changes the source.
#
# Mirror override, for shops behind a proxy or on an isolated line:
#   KATANA_<UI>_URL     replaces the GitHub URL (https:// or file://)
#   KATANA_<UI>_SHA256  mandatory with a URL override. A checksum fetched from
#                       the same mirror would prove nothing, so neither the
#                       mirror's .sha256 nor an implicit fallback is accepted.
# Either variable on its own is refused.
function katana_web_ui_source() {
    local ui_type="$1" upper url_var sha_var url_override sha_override
    case "$ui_type" in
        mainsail|fluidd|horizon) ;;
        *) log_error "Unknown web UI '$ui_type'."; return 1 ;;
    esac
    katana_ui_pin "$ui_type" || return 1

    if [ "$KATANA_UI_VERSION" = "-" ]; then
        log_error "$ui_type: no released version pinned in $(katana_ui_versions_file)."
        if [ "$ui_type" = "horizon" ]; then
            log_error "HORIZON has no published release with $KATANA_UI_ASSET and $KATANA_UI_ASSET.sha256 yet."
            log_error "Publish the release first, then enter its tag in the version file."
        fi
        return 1
    fi

    upper="$(printf '%s' "$ui_type" | tr '[:lower:]' '[:upper:]')"
    url_var="KATANA_${upper}_URL"
    sha_var="KATANA_${upper}_SHA256"
    url_override="${!url_var:-}"
    sha_override="${!sha_var:-}"

    if [ -n "$sha_override" ] && [ -z "$url_override" ]; then
        log_error "$sha_var is set without $url_var – a checksum is only replaced together with its source."
        return 1
    fi

    if [ -n "$url_override" ]; then
        case "$url_override" in
            https://*|file://*) ;;
            *) log_error "$url_var must start with https:// or file://."; return 1 ;;
        esac
        if [ -z "$sha_override" ]; then
            log_error "$url_var is set without $sha_var – a mirror needs its checksum from a source other than the mirror."
            return 1
        fi
        sha_override="$(printf '%s' "$sha_override" | tr 'A-F' 'a-f')"
        if ! katana_sha256_valid "$sha_override"; then
            log_error "$sha_var is not a valid SHA-256 (64 hex digits)."
            return 1
        fi
        KATANA_UI_URL="$url_override"
        KATANA_UI_EXPECTED="$sha_override"
        return 0
    fi

    if [ "$KATANA_UI_SHA256" = "-" ]; then
        log_error "$ui_type: no checksum pinned in $(katana_ui_versions_file) – nothing is installed unverified."
        return 1
    fi
    KATANA_UI_URL="https://github.com/$KATANA_UI_REPO/releases/download/$KATANA_UI_VERSION/$KATANA_UI_ASSET"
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
            *) log_error "wget can only fetch https:// URLs: $url"; return 1 ;;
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
# long-lived interactive shell. errexit does NOT protect this block: it runs
# under `|| return 1`, where Bash disables -e for everything inside. Every step
# therefore checks its own exit status.
function install_web_ui_bundle() {
    local ui_type="$1"
    local install_dir="$2"

    if ! katana_web_ui_source "$ui_type"; then
        log_error "$ui_type: source or checksum not settled – aborted, nothing changed."
        return 1
    fi
    local url="$KATANA_UI_URL" expected_pin="$KATANA_UI_EXPECTED"
    local version="$KATANA_UI_VERSION"

    # An existing HORIZON directory is only replaced when it is a managed
    # bundle; a developer checkout at ~/horizon is never moved or deleted.
    if [ "$ui_type" = "horizon" ] && { [ -L "$install_dir" ] || [ -e "$install_dir" ]; } \
            && ! katana_web_bundle_managed "$install_dir"; then
        log_error "horizon: $install_dir exists but is not a managed HORIZON bundle – refused, nothing changed."
        return 1
    fi

    log_info "Deploying $ui_type from $url"

    (
        set -uo pipefail

        parent_dir="$(dirname "$install_dir")" || exit 1
        if ! mkdir -p "$parent_dir"; then
            log_error "$ui_type: cannot create $parent_dir."
            exit 1
        fi

        if ! staging="$(mktemp -d "$parent_dir/.katana-${ui_type}.XXXXXX")" || [ -z "$staging" ]; then
            log_error "$ui_type: cannot create a staging directory in $parent_dir."
            exit 1
        fi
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
                log_error "$ui_type: cannot retrieve checksum $url.sha256 – nothing is installed unverified."
                exit 1
            fi
            if ! expected="$(katana_sha256_from_sumfile "$staging/bundle.zip.sha256")"; then
                log_error "$ui_type: $url.sha256 holds no valid SHA-256."
                exit 1
            fi
        fi
        if ! katana_sha256_verify "$archive" "$expected"; then
            log_error "$ui_type: SHA-256 mismatch (expected $expected, got ${KATANA_SHA256_ACTUAL:-?}) – aborted before extraction."
            exit 1
        fi

        # Integrity before extraction: unzip -t reads the central directory and
        # CRCs every member, which is what catches a truncated transfer.
        if ! unzip -tqq "$archive" >>"${LOG_FILE:-/dev/null}" 2>&1; then
            log_error "$ui_type: archive is corrupt (failed unzip -t) — download incomplete or not a ZIP."
            exit 1
        fi
        if ! katana_zip_safe "$archive"; then
            log_error "$ui_type: archive contains absolute paths, '..', symlinks or special files – refused."
            exit 1
        fi

        if ! unzip -q "$archive" -d "$staging/payload" >>"${LOG_FILE:-/dev/null}" 2>&1; then
            log_error "$ui_type: extraction failed — check free disk space and permissions on $parent_dir."
            exit 1
        fi
        if ! katana_tree_plain "$staging/payload"; then
            log_error "$ui_type: extracted tree contains symlinks or special files – refused."
            exit 1
        fi

        if [ ! -f "$staging/payload/index.html" ]; then
            log_error "$ui_type: archive contains no index.html — this is not a $ui_type web bundle."
            exit 1
        fi

        # HORIZON bundles are managed by the update-api afterwards; it only
        # ever replaces a directory that katana_web_bundle_managed accepts.
        if [ "$ui_type" = "horizon" ]; then
            if [ ! -f "$staging/payload/.version" ]; then
                if ! printf '%s\n' "$version" > "$staging/payload/.version"; then
                    log_error "horizon: cannot write .version into the bundle."
                    exit 1
                fi
            fi
            if ! printf 'managed by KATANA install_ui\n' > "$staging/payload/.horizon-install"; then
                log_error "horizon: cannot write the bundle marker."
                exit 1
            fi
        fi

        # Swap. The previous install is kept aside until the new tree is in
        # place, so a failure here never leaves the host without a UI.
        previous=""
        if [ -L "$install_dir" ] || [ -e "$install_dir" ]; then
            previous="${install_dir}.replaced.$(date +%s).$$"
            if ! mv "$install_dir" "$previous"; then
                log_error "$ui_type: cannot move the current installation aside – nothing changed."
                exit 1
            fi
        fi

        # Without this check a target that still exists would turn the rename
        # below into "move the new bundle INTO the old directory".
        if [ -L "$install_dir" ] || [ -e "$install_dir" ]; then
            log_error "$ui_type: $install_dir still exists after moving it aside – aborted."
            exit 1
        fi

        if ! mv "$staging/payload" "$install_dir"; then
            log_error "$ui_type: could not move the new bundle into $install_dir."
            if [ -n "$previous" ]; then
                if mv "$previous" "$install_dir"; then
                    log_warn "$ui_type: restored the previous installation."
                else
                    log_error "$ui_type: previous installation left at $previous – restore it by hand."
                fi
            fi
            exit 1
        fi

        if [ -n "$previous" ] && ! rm -rf "$previous"; then
            log_warn "$ui_type: new bundle is active, but $previous could not be removed."
        fi

        exit 0
    ) || return 1

    log_success "$ui_type bundle deployed to $install_dir"
    return 0
}

# True when <ui> is already installed and its install step skips the download:
# ~/<ui> holds index.html; for HORIZON it must also be a managed bundle
# (katana_web_bundle_managed), so a developer checkout never counts.
function katana_web_ui_installed() {
    local ui="$1" dir="$HOME/$1"
    [ -d "$dir" ] && [ ! -L "$dir" ] && [ -f "$dir/index.html" ] || return 1
    if [ "$ui" = "horizon" ]; then
        katana_web_bundle_managed "$dir" || return 1
    fi
    return 0
}

# The caller selects the binary explicitly. Once a mutating backend starts,
# every failure is final for this invocation, including a malformed report.
function katana_rust_web_ui() {
    local ui="$1" mode="$2" bin="${KATANA_RUST_BIN:-}" decoder="$KATANA_ROOT/katana_core/bridge_report.py"
    local dir pins command=install-ui report detail rc=0 allow="${KATANA_ALLOW_DESTRUCTIVE:-}"
    local upper url_var sha_var mirror expected
    if [[ "$bin" != /* || ! -f "$bin" || ! -x "$bin" || ! -f "$decoder" ]] || ! command -v python3 >/dev/null; then
        echo "Rust UI install requires an absolute executable KATANA_RUST_BIN and the Python report decoder." >&2
        return 1
    fi
    dir="$(katana_nginx_dir)" && pins="$(katana_ui_versions_file)" || return 1
    local args=(install-ui --ui "$ui" --versions-file "$pins" --home "$HOME" --nginx-dir "$dir" --nginx-log-dir "${KATANA_NGINX_LOG_DIR:-/var/log/nginx}" --keep-installed --provision-nginx --json)
    upper="$(printf '%s' "$ui" | tr '[:lower:]' '[:upper:]')"
    url_var="KATANA_${upper}_URL"
    sha_var="KATANA_${upper}_SHA256"
    mirror="${!url_var:-}"
    expected="${!sha_var:-}"
    if [[ -n "$mirror" || -n "$expected" ]]; then
        katana_ui_pin "$ui" || return 1
        expected="$(printf '%s' "$expected" | tr 'A-F' 'a-f')"
        if [[ -z "$mirror" || "$expected" != "$KATANA_UI_SHA256" ]] || ! katana_sha256_valid "$expected"; then
            echo "Rust UI mirrors require a URL and the exact SHA-256 from the version file." >&2
            return 1
        fi
        args+=(--mirror-url "$mirror")
    fi
    if [[ "$mode" == "--dry-run" ]]; then
        command=plan-ui
        args+=(--dry-run)
    elif katana_is_interactive; then
        args+=(--yes)  # The operator selected Install in the menu.
        allow=""
        local reason required=0 prompt=0
        if ! reason="$(KATANA_ALLOW_DESTRUCTIVE="" katana_rust_web_ui "$ui" --dry-run)"; then
            # Only offer overwrite if that consent makes the backend's plan viable.
            if ! KATANA_ALLOW_DESTRUCTIVE=overwrite katana_rust_web_ui "$ui" --dry-run >/dev/null; then
                printf '%s\n' "$reason" >&2
                return 1
            fi
            required=1
            prompt=1
        elif [[ -L "$dir/sites-enabled/default" ]] && ! katana_nginx_default_unmodified "$dir/sites-enabled/default"; then
            prompt=1
        fi
        if [[ "$prompt" == 1 ]]; then
            if katana_confirm_destructive "  Allow replacement of existing $ui files and disabling a modified nginx default? [y/N]: " overwrite; then
                allow=overwrite
            elif [[ "$required" == 1 ]]; then
                printf '%s\n' "$reason" >&2
                return 1
            fi
        fi
    elif [[ "$mode" == "--yes" ]]; then
        args+=(--yes)
    fi
    report=$(KATANA_ALLOW_DESTRUCTIVE="$allow" "$bin" "${args[@]}") || rc=$?
    if [[ "$rc" -gt 1 ]] || ! detail=$(printf '%s' "$report" | python3 "$decoder" --command "$command" --scope "$ui" --status "$rc"); then
        echo "Invalid Rust UI installer result (exit $rc)." >&2
        return 1
    fi
    printf '%s\n' "$detail"
    return "$rc"
}

function katana_install_ui_site() {
    local ui="$1"
    if [[ -n "${KATANA_RUST_BIN:-}" ]]; then
        katana_rust_web_ui "$ui" "${2:-}"
        return $?
    fi
    if katana_web_ui_installed "$ui"; then
        local name
        case "$ui" in
            mainsail) name="Mainsail" ;;
            fluidd)   name="Fluidd" ;;
            horizon)  name="HORIZON" ;;
            *)        name="$ui" ;;
        esac
        log_warn "$name already exists at $HOME/$ui — skipping download."
    else
        install_web_ui_bundle "$ui" "$HOME/$ui" || return 1
    fi
    setup_nginx "$ui"
}

function do_install_mainsail() {
    log_info "Installing Mainsail..."
    katana_install_ui_site mainsail "${1:-}" || return 1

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

    katana_install_ui_site fluidd "${1:-}" || return 1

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

    katana_install_ui_site horizon "${1:-}" || return 1

    log_success "HORIZON Installed. Updates: ./katanaos.sh update-api upgrade -- horizon"
    katana_pause
}



# nginx configuration root. /etc/nginx on every supported host; the variable
# exists for test prefixes and for images that relocate nginx.
function katana_nginx_dir() {
    printf '%s\n' "${KATANA_NGINX_DIR:-/etc/nginx}"
}

# Removes the vhost of <site> (enabled link and available file).
function katana_remove_nginx_site() {
    local site="$1" dir
    dir="$(katana_nginx_dir)"
    if ! sudo rm -f "$dir/sites-enabled/$site" "$dir/sites-available/$site"; then
        log_error "Cannot remove nginx site '$site' in $dir."
        return 1
    fi
    return 0
}

function katana_restart_nginx() {
    if ! command -v nginx >/dev/null 2>&1 && [ ! -x /usr/sbin/nginx ]; then
        log_info "nginx is not installed – no restart needed."
        return 0
    fi
    if ! sudo systemctl restart nginx; then
        log_error "nginx restart failed – check: sudo nginx -t"
        return 1
    fi
    return 0
}

# Removes ~/horizon and ~/horizon.old, but only managed bundles (the same
# rule the update-api applies, katana_web_bundle_managed in core/integrity.sh),
# plus the update-api state and staging/swap leftovers of HORIZON. A developer
# checkout at ~/horizon is never deleted. Returns 1 if anything was refused or
# could not be removed.
function katana_remove_horizon_bundle() {
    local rc=0 d state
    for d in "$HOME/horizon" "$HOME/horizon.old"; do
        [ -L "$d" ] || [ -e "$d" ] || continue
        if katana_web_bundle_managed "$d"; then
            rm -rf "$d" || { log_error "Cannot remove $d."; rc=1; }
        else
            log_error "$d is not a managed HORIZON bundle (no .horizon-install, no index.html + .version) – left untouched."
            rc=1
        fi
    done
    for d in "$HOME"/.horizon.katana-stage.* "$HOME"/.horizon.katana-swap.*; do
        [ -d "$d" ] && [ ! -L "$d" ] || continue
        rm -rf "$d" || { log_error "Cannot remove $d."; rc=1; }
    done
    state="${KATANA_UPDATE_STATE_DIR:-$HOME/.local/state/katana/update}"
    for d in remote rollback status webswap; do
        rm -f "$state/horizon.$d" || { log_error "Cannot remove $state/horizon.$d."; rc=1; }
    done
    return "$rc"
}

# Removes one web UI: files and nginx vhost. No restart, no message on
# success; returns 1 on any failure so the caller does not report success.
function katana_uninstall_web_ui() {
    local ui="$1" rc=0
    case "$ui" in
        mainsail|fluidd)
            rm -rf "${HOME:?}/$ui" || { log_error "Cannot remove $HOME/$ui."; rc=1; } ;;
        horizon)
            katana_remove_horizon_bundle || rc=1 ;;
        *)
            log_error "Unknown web UI '$ui'."; return 1 ;;
    esac
    katana_remove_nginx_site "$ui" || rc=1
    return "$rc"
}

# _katana_uninstall_ui_menu <title> <prompt> <ui...>
function _katana_uninstall_ui_menu() {
    local title="$1" prompt="$2" rc=0 ui
    shift 2
    draw_header "UNINSTALL $title"
    echo ""
    # Destructive and never implied by --yes. It refuses out loud, like every
    # other uninstall path, so an unattended caller learns why nothing was
    # removed.
    if ! katana_confirm_destructive "$prompt" uninstall; then return 1; fi

    for ui in "$@"; do
        log_info "Removing $ui..."
        katana_uninstall_web_ui "$ui" || rc=1
    done
    katana_restart_nginx || rc=1
    if [ "$rc" -ne 0 ]; then
        log_error "$title: uninstall incomplete – see the messages above."
        katana_pause
        return 1
    fi
    draw_success "$title uninstalled."
    katana_pause
}

function uninstall_mainsail() {
    _katana_uninstall_ui_menu "MAINSAIL" "  Uninstall Mainsail? [y/N]: " mainsail
}

function uninstall_fluidd() {
    _katana_uninstall_ui_menu "FLUIDD" "  Uninstall Fluidd? [y/N]: " fluidd
}

function uninstall_horizon() {
    _katana_uninstall_ui_menu "HORIZON" "  Uninstall HORIZON? [y/N]: " horizon
}

function uninstall_all_ui() {
    _katana_uninstall_ui_menu "ALL UIs" "  Uninstall ALL web interfaces? [y/N]: " mainsail fluidd horizon
}

function do_remove_ui() {
    # Same checked path as the uninstall menu: files and vhosts of both UIs,
    # one nginx restart, an error instead of a success message on any failure.
    _katana_uninstall_ui_menu "MAINSAIL + FLUIDD" "  Remove Mainsail and Fluidd? [y/N]: " mainsail fluidd
}

# Ports that nginx already listens on, one per line, sorted: every enabled
# site in <nginx_dir>/sites-enabled/ (except the names given as further
# arguments) and every <nginx_dir>/conf.d/*.conf, which nginx.conf includes as
# well. Comments are stripped; `listen 80`, `listen [::]:80`,
# `listen 0.0.0.0:8080 ssl` all count, unix sockets do not.
function katana_nginx_used_ports() {
    local nginx_dir="$1" f name ex skip
    shift
    {
        for f in "$nginx_dir"/sites-enabled/*; do
            [ -e "$f" ] || continue
            name="$(basename "$f")"
            skip=0
            for ex in "$@"; do
                [ "$name" = "$ex" ] && skip=1
            done
            [ "$skip" -eq 1 ] && continue
            sed -e 's/#.*//' "$f"
        done
        for f in "$nginx_dir"/conf.d/*.conf; do
            [ -e "$f" ] || continue
            sed -e 's/#.*//' "$f"
        done
    } | awk '
        $1 == "listen" {
            v = $2; sub(/;$/, "", v)
            n = split(v, part, ":")
            if (part[n] ~ /^[0-9]+$/) print part[n]
        }' | sort -un
}

# Puts nginx back into the state setup_nginx found it in: removes the new
# sites-enabled/<ui> link (or restores the previous one), restores
# sites-available/<ui> from its backup or removes it when there was none,
# re-enables 'default' if it was disabled, and runs `nginx -t` again.
#   _katana_nginx_rollback <cfg_file> <had_cfg 0|1> <enabled_link>
#                          <previous link target or ""> <default_link>
#                          <default target or "">
# Returns 0 when the original state is back and nginx accepts it.
function _katana_nginx_rollback() {
    local cfg_file="$1" had_cfg="$2" link="$3" prev_link="$4" default_link="$5" default_target="$6" rc=0
    if [ -n "$prev_link" ]; then
        sudo ln -sfn "$prev_link" "$link" || { log_error "Cannot restore $link -> $prev_link."; rc=1; }
    else
        sudo rm -f "$link" || { log_error "Cannot remove $link."; rc=1; }
    fi
    if [ "$had_cfg" = "1" ]; then
        sudo cp "$cfg_file.bak" "$cfg_file" || { log_error "Cannot restore $cfg_file from $cfg_file.bak."; rc=1; }
    else
        sudo rm -f "$cfg_file" || { log_error "Cannot remove $cfg_file."; rc=1; }
    fi
    if [ -n "$default_target" ] && [ ! -e "$default_link" ] && [ ! -L "$default_link" ]; then
        sudo ln -s "$default_target" "$default_link" || { log_error "Cannot re-enable nginx site 'default'."; rc=1; }
    fi
    if [ "$rc" -eq 0 ] && sudo nginx -t >/dev/null 2>&1; then
        log_warn "nginx configuration restored to its previous state."
        return 0
    fi
    log_error "nginx could not be restored to a passing configuration – check: sudo nginx -t"
    return 1
}

# True when <file> (the enabled 'default' site) is byte-identical to the
# sites-available/default that Debian's nginx-common package installed, i.e.
# its md5 matches the conffile record in the dpkg database. Without dpkg or
# without a record the answer is "modified" – unknown content is not ours to
# disable silently.
function katana_nginx_default_unmodified() {
    local file="$1" want got
    command -v dpkg-query >/dev/null 2>&1 || return 1
    command -v md5sum >/dev/null 2>&1 || return 1
    want="$(dpkg-query -W -f='${Conffiles}\n' nginx-common 2>/dev/null \
        | awk '$1 == "/etc/nginx/sites-available/default" { print $2 }')"
    [ -n "$want" ] || return 1
    got="$(md5sum < "$file" 2>/dev/null)" || return 1
    got="${got%% *}"
    [ "$got" = "$want" ]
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
    
    local nginx_dir avail_dir enabled_dir
    nginx_dir="$(katana_nginx_dir)"
    avail_dir="$nginx_dir/sites-available"
    enabled_dir="$nginx_dir/sites-enabled"

    # Debian's own site. On a fresh Pi OS Lite sites-enabled/default holds
    # port 80 with default_server; left alone, the first UI landed on port 81
    # and port 80 kept showing "Welcome to nginx". It is disabled (the link
    # only, the file stays) when it is still the unmodified package file;
    # a modified one is somebody's configuration and is only disabled after an
    # explicit yes.
    local disable_default=0 default_link="$enabled_dir/default"
    if [ -L "$default_link" ]; then
        if katana_nginx_default_unmodified "$default_link"; then
            disable_default=1
            log_info "nginx site 'default' is the unmodified Debian page – it will be disabled."
        elif katana_confirm_destructive "  nginx site 'default' was modified and may hold port 80. Disable it (link only, the file stays)? [y/N]: " overwrite; then
            disable_default=1
        else
            log_warn "nginx site 'default' stays enabled; $ui_type takes the next free port."
        fi
    elif [ -e "$default_link" ]; then
        log_warn "$default_link is a regular file, not a link – left alone; $ui_type takes the next free port."
    fi

    # Port: the lowest port from 80 up that no OTHER enabled site and no
    # conf.d/*.conf listens on.
    # This vhost itself is excluded, so a reinstall keeps its port instead of
    # wandering 80 -> 81; so is 'default' when it is about to be disabled.
    local -a exclude=("$ui_type")
    [ "$disable_default" -eq 1 ] && exclude+=("default")
    local used_ports port=80 default_flag=""
    used_ports="$(katana_nginx_used_ports "$nginx_dir" "${exclude[@]}")"
    while printf '%s\n' "$used_ports" | grep -qx "$port"; do
        port=$((port + 1))
    done
    [ "$port" = "80" ] && default_flag="default_server"

    log_info "Using port: $port"

    local cfg_file="$avail_dir/$ui_type"
    local root_dir="$HOME/$ui_type"

    if ! sudo mkdir -p "$avail_dir" "$enabled_dir"; then
        log_error "Cannot create $avail_dir / $enabled_dir."
        return 1
    fi

    # State before any change, for the rollback.
    local had_cfg=0 link="$enabled_dir/$ui_type" prev_link="" default_target=""
    if [ -L "$link" ]; then
        prev_link="$(readlink "$link")"
    elif [ -e "$link" ]; then
        log_error "$link is not a link – refusing to replace it."
        return 1
    fi
    if [ -f "$cfg_file" ]; then
        had_cfg=1
        if ! sudo cp "$cfg_file" "$cfg_file.bak"; then
            log_error "Cannot back up $cfg_file – nothing changed."
            return 1
        fi
    fi

    # Create nginx config with determined port
    if ! sudo tee "$cfg_file" > /dev/null <<EOF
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
    then
        log_error "Cannot write $cfg_file."
        _katana_nginx_rollback "$cfg_file" "$had_cfg" "$link" "$prev_link" "$default_link" ""
        return 1
    fi
    
    # Fix permissions for Nginx - CRITICAL FOR 403 REDIRECT LOOP
    log_info "Fixing permissions for $root_dir..."
    # 1. Ensure the user home dir is traversing for others (o+x)
    # 2. Ensure the UI folder is readable/executable for everyone
    # $USER is not exported by every login/cron/systemd context; id -un always is.
    local run_user="${USER:-$(id -un)}"
    if ! sudo chmod o+x "$HOME" \
            || ! sudo chown -R "$run_user":"$run_user" "$root_dir" \
            || ! sudo chmod -R 755 "$root_dir"; then
        log_error "Cannot set permissions on $HOME / $root_dir – nginx would answer 403."
        _katana_nginx_rollback "$cfg_file" "$had_cfg" "$link" "$prev_link" "$default_link" ""
        return 1
    fi
    
    # Enable site (replaces an older link of the same name)
    if ! sudo ln -sfn "$cfg_file" "$link"; then
        log_error "Cannot enable $cfg_file."
        _katana_nginx_rollback "$cfg_file" "$had_cfg" "$link" "$prev_link" "$default_link" ""
        return 1
    fi

    if [ "$disable_default" -eq 1 ]; then
        default_target="$(readlink "$default_link")"
        if ! sudo rm -f "$default_link"; then
            log_error "Cannot disable nginx site 'default'."
            _katana_nginx_rollback "$cfg_file" "$had_cfg" "$link" "$prev_link" "$default_link" "$default_target"
            return 1
        fi
    fi

    # Test and restart
    if sudo nginx -t; then
        if ! sudo systemctl enable nginx || ! sudo systemctl start nginx \
                || ! sudo systemctl reload nginx; then
            # e.g. the port is held by another service: nginx -t cannot see
            # that. Put the previous configuration back and try to bring
            # nginx up with it again.
            log_error "nginx accepted the config but could not be started/reloaded – $ui_type is NOT being served."
            if _katana_nginx_rollback "$cfg_file" "$had_cfg" "$link" "$prev_link" "$default_link" "$default_target"; then
                sudo systemctl reload nginx >/dev/null 2>&1 || sudo systemctl start nginx >/dev/null 2>&1 \
                    || log_warn "nginx is not running with the restored configuration either – check: journalctl -u nginx"
            fi
            return 1
        fi
        log_success "Nginx configured for $ui_type on port $port"
        return 0
    fi

    # A broken vhost means the UI is not reachable. Reporting that as success
    # was the second half of the same bug as the placeholder installer: the
    # caller's last command was the `head` of the diagnostic output, so
    # setup_nginx returned 0 on a failed config test.
    log_error "Nginx config test failed — $ui_type is NOT being served."
    sudo nginx -t 2>&1 | head -20
    _katana_nginx_rollback "$cfg_file" "$had_cfg" "$link" "$prev_link" "$default_link" "$default_target"
    return 1
}
