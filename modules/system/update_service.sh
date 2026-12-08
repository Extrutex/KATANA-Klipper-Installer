#!/usr/bin/env bash
# ==============================================================================
# KATANA update-service – update-api as its own systemd service
# ------------------------------------------------------------------------------
# FLUXRAKER runs hardened (ProtectHome=read-only, NoNewPrivileges) and must not
# write anything itself. refresh/upgrade/rollback therefore run in the template
# unit katana-update@.service; FLUXRAKER starts them through a narrow polkit
# rule and reads progress and result from the status directory.
#
#   katanaos.sh update-service install [--user NAME] [--yes] [--dry-run]
#   katanaos.sh update-service uninstall [--yes] [--dry-run]
#   katanaos.sh update-service check
#   update_service.sh run INSTANCE         (the unit's ExecStart only)
#
# Instance: refresh | upgrade | refresh-NAME | upgrade-NAME | rollback-NAME
# NAME as in the fluxraker-update/1 contract: [A-Za-z0-9][A-Za-z0-9_.-]{0,63}.
#
# Exit codes: 0 ok · 1 a step failed · 2 bad invocation · 3 --yes missing.
# For "run" the exit code is that of update-api (or 2 for a bad instance).
# Description, status format and limits: docs/UPDATE_SERVICE.md.
#
# This file is executed, not sourced by the menu loader.
# ==============================================================================
set -euo pipefail

readonly US_SCHEMA="katana-update-service/1"
readonly US_MARKER="katana-update-service/1 – installed by"
readonly US_UNIT_NAME="katana-update@.service"
readonly US_RULES_NAME="50-katana-update.rules"
readonly US_KEEP_LOGS=20
# At most this much log per run (the rest is discarded, the run continues).
readonly US_MAX_LOG_BYTES=$((8 * 1024 * 1024))
readonly US_INSTANCE_RE='^((refresh|upgrade)(-[A-Za-z0-9][A-Za-z0-9_.-]{0,63})?|rollback-[A-Za-z0-9][A-Za-z0-9_.-]{0,63})$'

US_SELF_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
US_KATANA_ROOT="$(cd "$US_SELF_DIR/../.." && pwd -P)"
US_STATE_BASE="${KATANA_UPDATE_STATE_DIR:-${HOME:-/nonexistent}/.local/state/katana/update}"
US_DIR="$US_STATE_BASE/service"
# Tests only: prefix in front of /etc (e.g. a temp directory).
US_ROOT="${KATANA_UPDATE_SERVICE_ROOT:-}"
US_UNIT_PATH="$US_ROOT/etc/systemd/system/$US_UNIT_NAME"
US_RULES_PATH="$US_ROOT/etc/polkit-1/rules.d/$US_RULES_NAME"

us_say() { printf '%s\n' "$*"; }
us_err() { printf 'update-service: %s\n' "$*" >&2; }
us_usage() {
    cat >&2 <<'EOF'
Usage: katanaos.sh update-service <subcommand>

  install [--user NAME] [--yes] [--dry-run]
                 install the unit katana-update@.service and the polkit rule.
                 NAME = user that FLUXRAKER and the update service run as
                 (default: the calling user).
  uninstall [--yes] [--dry-run]
                 remove both again (only files created by KATANA)
  check          check whether both are installed (exit 0) or not (exit 1)

Exit codes: 0 ok | 1 a step failed | 2 bad invocation | 3 --yes missing
EOF
}

# ------------------------------------------------------------------------------
# Instance name
# ------------------------------------------------------------------------------
US_ACTION=""
US_NAME=""
# Splits $1 into US_ACTION/US_NAME. Anything outside the pattern is invalid –
# including systemd escapes like "\x2d", slashes or spaces.
us_parse_instance() {
    local inst="$1"
    (( ${#inst} <= 73 )) || return 1
    [[ "$inst" =~ $US_INSTANCE_RE ]] || return 1
    US_ACTION="${inst%%-*}"
    if [[ "$inst" == *-* ]]; then
        US_NAME="${inst#*-}"
    else
        US_NAME=""
    fi
    return 0
}

# ------------------------------------------------------------------------------
# Status directory
# ------------------------------------------------------------------------------
# Checks one directory of the chain: no symlink, owned by this user or root,
# not writable by group/others – unless root-owned with the sticky bit (like
# /tmp). That way nobody else can swap out any part of the path.
# Numeric UID of the owner (for links: of the link itself). stat differs between
# GNU and BSD, ls -ldn is the same everywhere; the paths are our own.
us_owner() {
    # shellcheck disable=SC2012
    ls -ldn "$1" | awk '{print $3}'
}

us_dir_safe() {
    local d="$1" owner
    if [[ -L "$d" ]]; then
        # Only root-owned links of system paths (macOS: /var -> private/var),
        # never for the status and state directories themselves.
        if [[ "$d" != "$US_DIR" && "$d" != "$US_STATE_BASE" && "$(us_owner "$d")" == "0" ]]; then
            return 0
        fi
        us_err "$d is a symbolic link – aborted"
        return 1
    fi
    [[ -e "$d" ]] || return 0
    if [[ ! -d "$d" ]]; then
        us_err "$d is not a directory – aborted"
        return 1
    fi
    owner="$(us_owner "$d")"
    if [[ "$owner" != "$(id -u)" && "$owner" != "0" ]]; then
        us_err "$d belongs to another user – aborted"
        return 1
    fi
    if [[ -n "$(find "$d" -maxdepth 0 \( -perm -0020 -o -perm -0002 \) 2>/dev/null)" ]]; then
        if [[ "$owner" != "0" || -z "$(find "$d" -maxdepth 0 -perm -1000 2>/dev/null)" ]]; then
            us_err "$d is writable by group/others – aborted"
            return 1
        fi
    fi
}

# Creates $US_DIR (0700, own ownership, no symlink). FLUXRAKER checks the same
# when reading; a foreign or redirected directory is never used.
us_prepare_dir() {
    local d
    (umask 077 && mkdir -p "$US_DIR") || { us_err "cannot create $US_DIR"; return 1; }
    # Check the whole chain up to HOME (or /), not just the last element.
    d="$US_DIR"
    while [[ -n "$d" && "$d" != "/" && "$d" != "$HOME" ]]; do
        us_dir_safe "$d" || return 1
        d="${d%/*}"
    done
    if [[ ! -O "$US_DIR" ]]; then
        us_err "$US_DIR does not belong to this user – aborted"
        return 1
    fi
    chmod 0700 "$US_DIR"
}

# Writes stdin atomically to $US_DIR/$1 (mktemp + rename: a symlink at that
# path is replaced, never followed).
us_write_atomic() {
    local dst="$US_DIR/$1" tmp
    tmp="$(mktemp "$US_DIR/.tmp.XXXXXX")" || return 1
    if cat >"$tmp" && chmod 0600 "$tmp" && mv -f "$tmp" "$dst"; then
        return 0
    fi
    rm -f "$tmp"
    return 1
}

us_new_id() {
    local id=""
    if [[ -r /proc/sys/kernel/random/uuid ]]; then
        id="$(tr -d '-' </proc/sys/kernel/random/uuid)"
    fi
    if [[ ! "$id" =~ ^[0-9a-f]{32}$ ]]; then
        id="$(od -An -N16 -tx1 /dev/urandom | tr -d ' \n')"
    fi
    printf '%s' "$id"
}

# us_status_json STATE EXIT_CODE FINISHED CANCELLED
us_status_json() {
    local name_json="null"
    [[ -n "$US_NAME" ]] && name_json="\"$US_NAME\""
    printf '{"schema":"%s","instance":"%s","action":"%s","name":%s,"invocation":"%s","state":"%s","exit_code":%s,"cancelled":%s,"started":%s,"finished":%s,"log":"%s","pid":%s}\n' \
        "$US_SCHEMA" "$US_INSTANCE" "$US_ACTION" "$name_json" "$US_INV" "$1" "$2" "$4" \
        "$US_STARTED" "$3" "$US_LOG_NAME" "$$"
}

# Removes old logs; the newest US_KEEP_LOGS are kept.
us_prune_logs() {
    local f n=0
    # Names are generated by us (run.<32 hex>.<6 chars>), without spaces.
    # shellcheck disable=SC2012
    ls -1t "$US_DIR" 2>/dev/null | while IFS= read -r f; do
        [[ "$f" =~ ^run\.[0-9a-f]{32}\.[A-Za-z0-9]+$ ]] || continue
        n=$((n + 1))
        if (( n > US_KEEP_LOGS )); then
            rm -f "$US_DIR/$f"
        fi
    done
}

# ------------------------------------------------------------------------------
# run – the unit's ExecStart
# ------------------------------------------------------------------------------
US_INSTANCE=""
US_INV=""
US_STARTED=0
US_LOG_NAME=""
_US_CHILD=""
_US_CANCELLED=0
_US_FINAL=0     # 1 once the final status has been written

# If "run" ends unexpectedly (an error under set -e or similar) after "running"
# was written, no "running" is left behind forever.
us_on_exit() {
    local rc=$?
    if [[ -n "$US_INV" && "$_US_FINAL" != "1" ]]; then
        (( rc != 0 )) || rc=1
        us_status_json failed "$rc" "$(date +%s)" false | us_write_atomic "$US_INSTANCE.json" || true
    fi
}

us_on_signal() {
    _US_CANCELLED=1
    if [[ -n "$_US_CHILD" ]]; then
        kill -TERM "$_US_CHILD" 2>/dev/null || true
    fi
}

us_run() {
    if [[ $# -ne 1 ]]; then
        us_err "usage: run INSTANCE"
        return 2
    fi
    US_INSTANCE="$1"
    if ! us_parse_instance "$US_INSTANCE"; then
        us_err "invalid instance '$(printf '%s' "$US_INSTANCE" | LC_ALL=C tr -cd 'A-Za-z0-9_.@\\-' | cut -c1-80)' – allowed: refresh|upgrade[-NAME], rollback-NAME"
        return 2
    fi
    if [[ -z "${HOME:-}" || ! -d "$HOME" ]]; then
        us_err "HOME is missing – the unit sets it through User="
        return 1
    fi
    us_prepare_dir || return 1

    US_INV="${INVOCATION_ID:-}"
    [[ "$US_INV" =~ ^[0-9a-f]{32}$ ]] || US_INV="$(us_new_id)"
    US_STARTED="$(date +%s)"
    local log
    log="$(umask 077 && mktemp "$US_DIR/run.$US_INV.XXXXXX")" || { us_err "cannot create log"; return 1; }
    US_LOG_NAME="${log##*/}"
    us_status_json running null null false | us_write_atomic "$US_INSTANCE.json" \
        || { us_err "status not writable"; return 1; }
    trap us_on_exit EXIT
    us_say "katana-update: $US_INSTANCE started (log $log)"
    # After the status is set up, so a refusal still ends with a final status.
    if ! us_check_code_paths "$(id -u)" >>"$log" 2>&1; then
        us_err "code path check failed – see $log"
        return 1
    fi

    # As in the contract: empty environment except PATH/HOME/LANG, no stdin.
    local -a envv=(PATH="${PATH:-/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin}"
                   HOME="$HOME" LANG=C.UTF-8 FLUXRAKER_UPDATE_CONTRACT=fluxraker-update/1)
    [[ -n "${KATANA_UPDATE_CONF:-}" ]] && envv+=(KATANA_UPDATE_CONF="$KATANA_UPDATE_CONF")
    [[ -n "${KATANA_UPDATE_STATE_DIR:-}" ]] && envv+=(KATANA_UPDATE_STATE_DIR="$KATANA_UPDATE_STATE_DIR")
    [[ -n "${KATANA_RUST_BIN:-}" ]] && envv+=(KATANA_RUST_BIN="$KATANA_RUST_BIN")
    local -a args=("$US_ACTION")
    [[ -n "$US_NAME" ]] && args+=(-- "$US_NAME")

    # The log is opened exactly once (fd 3, just created by mktemp) and never
    # again through its path; a limiter (fd 4) passes at most US_MAX_LOG_BYTES
    # and keeps reading after that, so update-api never blocks on a full pipe
    # or dies from SIGPIPE.
    exec 3>>"$log"
    # Open a private FIFO once at each end. This also supplies a waitable
    # limiter PID on Bash versions which do not set $! for process substitution.
    local pipe_dir
    pipe_dir="$(mktemp -d "$US_DIR/.limiter.XXXXXX")" || return 1
    if ! mkfifo -m 600 "$pipe_dir/output"; then
        rmdir "$pipe_dir"
        return 1
    fi
    LC_ALL=C awk -v max="$US_MAX_LOG_BYTES" '
        { n += length($0) + 1
          if (n <= max) { print; fflush() }
          else if (!cut) { print "katana-update: log truncated (more than " max " bytes)"; fflush(); cut = 1 } }' <"$pipe_dir/output" >&3 &
    local limiter=$!
    exec 4>"$pipe_dir/output"
    rm -f "$pipe_dir/output" && rmdir "$pipe_dir" || return 1

    trap us_on_signal TERM INT HUP
    if [[ "$US_ACTION" == "refresh" ]]; then
        # refresh writes the state as JSON to stdout; the caller reads it
        # afterwards with "status". Only the messages belong in the log.
        env -i "${envv[@]}" bash "$US_SELF_DIR/update_api.sh" "${args[@]}" \
            </dev/null >/dev/null 2>&4 &
    else
        env -i "${envv[@]}" bash "$US_SELF_DIR/update_api.sh" "${args[@]}" \
            </dev/null >&4 2>&4 &
    fi
    _US_CHILD=$!
    local rc=0
    while :; do
        rc=0
        wait "$_US_CHILD" || rc=$?
        # wait returns >128 on a trapped signal while the child may still be
        # running – only stop once it has really exited.
        if kill -0 "$_US_CHILD" 2>/dev/null; then
            continue
        fi
        break
    done
    _US_CHILD=""
    trap - TERM INT HUP
    # Close the limiter and wait for its last lines, at most 10 s.
    # After a cancellation, grandchildren
    # (without systemd) may still hold the pipe open: then wait only briefly
    # and terminate the limiter.
    exec 4>&-
    local t0=$SECONDS grace=10
    (( _US_CANCELLED )) && grace=2
    while kill -0 "$limiter" 2>/dev/null && (( SECONDS - t0 < grace )); do
        sleep 0.1
    done
    kill "$limiter" 2>/dev/null || true

    local state="done" cancelled=false
    (( rc == 0 )) || state="failed"
    if (( _US_CANCELLED )); then
        state="failed"
        cancelled=true
        printf 'katana-update: cancelled (service stopped)\n' >&3
    fi
    exec 3>&-
    if us_status_json "$state" "$rc" "$(date +%s)" "$cancelled" | us_write_atomic "$US_INSTANCE.json"; then
        _US_FINAL=1
    else
        us_err "final status not writable"
    fi
    us_prune_logs || true
    us_say "katana-update: $US_INSTANCE finished, exit $rc"
    return "$rc"
}

# ------------------------------------------------------------------------------
# install / uninstall / check
# ------------------------------------------------------------------------------
us_as_root() {
    if [[ "$(id -u)" == "0" ]]; then
        "$@"
    elif [[ -t 0 ]]; then
        sudo "$@"
    else
        sudo -n "$@"
    fi
}

US_USER=""
US_GROUP=""
US_YES=0
US_DRY=0

us_parse_opts() {
    local allow_user="$1"
    shift
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --user)
                if [[ "$allow_user" != "1" || $# -lt 2 ]]; then
                    us_err "--user needs a name (install only)"
                    return 2
                fi
                US_USER="$2"
                shift 2
                ;;
            --yes|-y) US_YES=1; shift ;;
            --dry-run) US_DRY=1; shift ;;
            *) us_err "unknown option '$1'"; us_usage; return 2 ;;
        esac
    done
}

# Checks tools and versions. polkit < 0.106 has no JavaScript rules; the old
# .pkla files cannot tell units apart by name – better no rule at all than one
# that is too broad.
us_check_platform() {
    local v
    if ! command -v systemctl >/dev/null 2>&1; then
        us_err "no systemctl – the update service needs systemd"
        return 1
    fi
    v="$(systemctl --version 2>/dev/null | head -n 1 | awk '{print $2}')"
    if [[ ! "$v" =~ ^[0-9]+$ ]] || (( v < 236 )); then
        us_err "systemd ${v:-?} is too old (required: 236 for CollectMode and the polkit details unit/verb)"
        return 1
    fi
    if ! command -v pkaction >/dev/null 2>&1; then
        us_err "polkit is missing (pkaction not found) – sudo apt install polkitd pkexec"
        return 1
    fi
    v="$(pkaction --version 2>/dev/null | awk '{print $NF}')"
    local major="${v%%.*}" minor="${v#*.}"
    minor="${minor%%.*}"
    if [[ ! "$major" =~ ^[0-9]+$ ]]; then
        us_err "cannot read polkit version '$v'"
        return 1
    fi
    if (( major == 0 )) && [[ "$minor" =~ ^[0-9]+$ ]] && (( minor < 106 )); then
        us_err "polkit $v does not support JavaScript rules (required: 0.106 or newer, e.g. Debian bookworm)"
        return 1
    fi
}

# Values that end up in the unit and the rule must be harmless: no spaces,
# no quotes, no % (systemd specifiers).
us_check_values() {
    if [[ ! "$US_USER" =~ ^[a-z_][a-z0-9_-]{0,31}$ ]]; then
        us_err "invalid user name '$US_USER'"
        return 2
    fi
    if [[ "$US_USER" == "root" ]]; then
        us_err "not as root: the update service runs as FLUXRAKER's user"
        return 2
    fi
    if ! id -u "$US_USER" >/dev/null 2>&1; then
        us_err "user '$US_USER' does not exist"
        return 2
    fi
    US_GROUP="$(id -gn "$US_USER")"
    if [[ ! "$US_GROUP" =~ ^[a-z_][a-z0-9_-]{0,31}$ ]]; then
        us_err "invalid group name '$US_GROUP'"
        return 2
    fi
    if [[ ! "$US_KATANA_ROOT" =~ ^/[A-Za-z0-9_./-]+$ || "$US_KATANA_ROOT" == *..* ]]; then
        us_err "KATANA path '$US_KATANA_ROOT' contains characters that are not safe in a unit"
        return 1
    fi
    # PrivateTmp mounts hide these host paths from the installed unit.
    if [[ "${KATANA_RUST_BIN:-}" =~ ^/+(\./+)*(var/+(\./+)*)?tmp/ ]]; then
        us_err "PrivateTmp hides $KATANA_RUST_BIN – install the binary at a stable path visible inside the unit"
        return 1
    fi
    us_check_code_paths "$(id -u "$US_USER")" || return 1
}

# The unit executes update_service.sh, update_api.sh and the sourced
# core/integrity.sh from the KATANA checkout. Every path of that chain must
# exist, belong to the unit user (uid $1) or root, and must not be writable by
# group/others - otherwise someone else could change what the unit runs.
# Checked at install time (for the --user the unit will run as) and again by
# `run` (for the user actually running it), because the files can change in
# between.
us_check_code_paths() {
    local uid="$1" p owner
    if [[ -n "${KATANA_RUST_BIN:-}" ]]; then
        p="$KATANA_RUST_BIN"
        if [[ ! "$p" =~ ^/[a-zA-Z0-9_./-]+$ || "$p" == */../* || -L "$p" || ! -f "$p" ]]; then
            us_err "KATANA_RUST_BIN must name an absolute regular executable"
            return 1
        fi
        while [[ "$p" != "/" ]]; do
            owner="$(us_owner "$p")" || return 1
            if [[ -L "$p" ]]; then
                us_err "$p is a symbolic link – unsafe update binary path"
                return 1
            fi
            if [[ "$owner" != 0 && "$owner" != "$uid" ]]; then
                us_err "$p belongs to uid $owner, not to the unit user (uid $uid) or root"
                return 1
            fi
            local writable
            writable="$(find "$p" -maxdepth 0 \( -perm -0020 -o -perm -0002 \) -print)" || return 1
            if [[ -n "$writable" && ! ( -d "$p" && -k "$p" && "$owner" == 0 ) ]]; then
                us_err "update binary path is writable by group/others: $p"
                return 1
            fi
            p="$(dirname "$p")" || return 1
        done
        local caller check=(/bin/test -x "$KATANA_RUST_BIN")
        caller="$(id -u)" || return 1
        if [[ "$caller" != "$uid" ]]; then
            if [[ "$caller" == 0 ]]; then
                check=(runuser -u "$US_USER" -- "${check[@]}")
            else
                check=(sudo -n -k -u "$US_USER" -- "${check[@]}")
            fi
        fi
        # The kernel checks execute permission and ancestor traversal using
        # the unit user's credentials, including supplementary groups and ACLs.
        if ! "${check[@]}"; then
            us_err "unit user (uid $uid) cannot execute $KATANA_RUST_BIN"
            return 1
        fi
    fi
    for p in "$US_KATANA_ROOT" "$US_KATANA_ROOT/modules" "$US_KATANA_ROOT/modules/system" \
             "$US_SELF_DIR/update_service.sh" "$US_SELF_DIR/update_api.sh" \
             "$US_KATANA_ROOT/core" "$US_KATANA_ROOT/core/integrity.sh"; do
        # A symlink would make the checks below describe the link target
        # while whoever owns the link decides what the unit runs.
        if [[ -L "$p" ]]; then
            us_err "$p is a symbolic link – the unit only runs regular files of the checkout; replace it with the real file"
            return 1
        fi
        if [[ ! -e "$p" ]]; then
            us_err "$p is missing"
            return 1
        fi
        owner="$(us_owner "$p")"
        if [[ "$owner" != "$uid" && "$owner" != "0" ]]; then
            us_err "$p belongs to uid $owner, not to the unit user (uid $uid) or root – fix it first: chown"
            return 1
        fi
        if [[ -n "$(find "$p" -maxdepth 0 -perm -0002 2>/dev/null)" || -n "$(find "$p" -maxdepth 0 -perm -0020 2>/dev/null)" ]]; then
            us_err "$p is writable by group/others – fix it first: chmod go-w $p"
            return 1
        fi
    done
    # The parents up to /: whoever can write to one of them can swap the
    # whole checkout underneath the unit. Allowed are directories owned by
    # root or the unit user that are not writable by group/others - or
    # root-owned with the sticky bit (like /tmp), where nobody can rename or
    # remove another user's entry. US_KATANA_ROOT is a physical path (pwd -P),
    # so the chain contains no symlinks.
    p="$US_KATANA_ROOT"
    while [[ "$p" != "/" ]]; do
        p="$(dirname "$p")"
        owner="$(us_owner "$p")"
        if [[ "$owner" != "$uid" && "$owner" != "0" ]]; then
            us_err "parent directory $p belongs to uid $owner, not to the unit user (uid $uid) or root"
            return 1
        fi
        if [[ -n "$(find "$p" -maxdepth 0 \( -perm -0020 -o -perm -0002 \) 2>/dev/null)" ]]; then
            if [[ "$owner" != "0" || -z "$(find "$p" -maxdepth 0 -perm -1000 2>/dev/null)" ]]; then
                us_err "parent directory $p is writable by group/others – fix it first: chmod go-w $p"
                return 1
            fi
        fi
    done
}

us_render() {
    local tpl="$1" out
    out="$(cat "$tpl")" || return 1
    out="${out//\{\{USER\}\}/$US_USER}"
    out="${out//\{\{GROUP\}\}/$US_GROUP}"
    out="${out//\{\{KATANA_ROOT\}\}/$US_KATANA_ROOT}"
    printf '%s\n' "$out"
}

# Is the file ours? Foreign files with the same name are never replaced or
# removed.
us_ours() {
    [[ -f "$1" && ! -L "$1" ]] && grep -qF "$US_MARKER" "$1"
}

US_TPL_UNIT=""
US_TPL_RULES=""
us_templates() {
    US_TPL_UNIT="$US_KATANA_ROOT/configs/templates/services/katana-update@.service.template"
    US_TPL_RULES="$US_KATANA_ROOT/configs/templates/polkit/katana-update.rules.template"
    if [[ ! -f "$US_TPL_UNIT" || ! -f "$US_TPL_RULES" ]]; then
        us_err "templates missing under $US_KATANA_ROOT/configs/templates"
        return 1
    fi
}

us_install_file() {
    local content="$1" dst="$2" tmp
    if [[ -e "$dst" || -L "$dst" ]] && ! us_ours "$dst"; then
        us_err "$dst already exists and was not created by KATANA – not overwritten"
        return 1
    fi
    tmp="$(mktemp "${TMPDIR:-/tmp}/katana-update-service.XXXXXX")" || return 1
    printf '%s' "$content" >"$tmp"
    if ! us_as_root mkdir -p "${dst%/*}" || ! us_as_root install -m 0644 "$tmp" "$dst"; then
        rm -f "$tmp"
        us_err "$dst not writable"
        return 1
    fi
    rm -f "$tmp"
    us_say "written: $dst"
}

us_install() {
    us_parse_opts 1 "$@" || return 2
    [[ -n "$US_USER" ]] || US_USER="${SUDO_USER:-${USER:-$(id -un)}}"
    local rc=0
    us_check_values || { rc=$?; return "$rc"; }
    us_templates || return 1
    us_check_platform || return 1
    local unit rules
    unit="$(us_render "$US_TPL_UNIT")" || return 1
    if [[ -n "${KATANA_RUST_BIN:-}" ]]; then
        unit+=$'\n'"Environment=KATANA_RUST_BIN=$KATANA_RUST_BIN"
    fi
    rules="$(us_render "$US_TPL_RULES")" || return 1
    if (( US_DRY )); then
        us_say "Plan (nothing is changed):"
        us_say "  $US_UNIT_PATH   (template unit, User=$US_USER)"
        us_say "  $US_RULES_PATH   (polkit: only $US_USER, only start/stop of katana-update@…)"
        us_say "  systemctl daemon-reload"
        us_say "--- $US_UNIT_PATH"
        printf '%s\n' "$unit"
        us_say "--- $US_RULES_PATH"
        printf '%s\n' "$rules"
        return 0
    fi
    if (( ! US_YES )); then
        us_err "installs a systemd unit and a polkit rule – review with --dry-run first, then run with --yes"
        return 3
    fi
    us_install_file "$unit" "$US_UNIT_PATH" || return 1
    us_install_file "$rules" "$US_RULES_PATH" || return 1
    if ! us_as_root systemctl daemon-reload; then
        us_err "systemctl daemon-reload failed"
        return 1
    fi
    us_say "Update service installed for user $US_USER."
    us_say "FLUXRAKER: [update_manager] mode = \"service\" (default), see docs/UPDATE_SERVICE.md"
}

us_active_jobs() {
    systemctl list-units --no-legend --plain --state=activating,active,deactivating \
        'katana-update@*.service' 2>/dev/null | awk 'NF {print $1}'
}

us_uninstall() {
    us_parse_opts 0 "$@" || return 2
    local f found=0
    for f in "$US_UNIT_PATH" "$US_RULES_PATH"; do
        if [[ -e "$f" || -L "$f" ]]; then
            if ! us_ours "$f"; then
                us_err "$f was not created by KATANA – kept"
                return 1
            fi
            found=1
        fi
    done
    if (( ! found )); then
        us_say "Update service is not installed – nothing to do."
        return 0
    fi
    local active=""
    if command -v systemctl >/dev/null 2>&1; then
        active="$(us_active_jobs || true)"
    fi
    if (( US_DRY )); then
        us_say "Plan (nothing is changed):"
        [[ -e "$US_UNIT_PATH" ]] && us_say "  remove: $US_UNIT_PATH"
        [[ -e "$US_RULES_PATH" ]] && us_say "  remove: $US_RULES_PATH"
        us_say "  systemctl daemon-reload"
        [[ -n "$active" ]] && us_say "  ABORT while a run is active: $active"
        return 0
    fi
    if [[ -n "$active" ]]; then
        us_err "an update run is active ($active) – wait for it to finish, then try again"
        return 1
    fi
    if (( ! US_YES )); then
        us_err "removes the systemd unit and the polkit rule – review with --dry-run first, then run with --yes"
        return 3
    fi
    # The rule first (then nobody can start a job any more), then the unit.
    for f in "$US_RULES_PATH" "$US_UNIT_PATH"; do
        if [[ -e "$f" ]]; then
            us_as_root rm -f "$f" || { us_err "cannot remove $f"; return 1; }
            us_say "removed: $f"
        fi
    done
    if command -v systemctl >/dev/null 2>&1; then
        us_as_root systemctl daemon-reload || { us_err "systemctl daemon-reload failed"; return 1; }
    fi
    us_say "Update service removed. FLUXRAKER can now only read the state."
}

us_check() {
    if [[ $# -gt 0 ]]; then
        us_err "check takes no options"
        return 2
    fi
    local ok=1
    if us_ours "$US_UNIT_PATH"; then
        us_say "Unit:   $US_UNIT_PATH (by KATANA)"
        if ! grep -qF "update_service.sh run %i" "$US_UNIT_PATH" \
           || ! grep -qF "$US_KATANA_ROOT/modules/system/" "$US_UNIT_PATH"; then
            us_say "        points to a different KATANA directory – reinstall: katanaos.sh update-service install --yes"
            ok=0
        fi
    else
        us_say "Unit:   missing ($US_UNIT_PATH)"
        ok=0
    fi
    if us_ours "$US_RULES_PATH"; then
        us_say "polkit: $US_RULES_PATH (by KATANA)"
    else
        us_say "polkit: missing ($US_RULES_PATH)"
        ok=0
    fi
    us_say "Status: $US_DIR"
    (( ok )) || return 1
}

us_main() {
    local sub="${1:-}"
    if [[ $# -eq 0 ]]; then
        us_usage
        return 2
    fi
    shift
    case "$sub" in
        run)       us_run "$@" ;;
        install)   us_install "$@" ;;
        uninstall) us_uninstall "$@" ;;
        check)     us_check "$@" ;;
        help|-h|--help) us_usage; return 0 ;;
        *) us_err "unknown subcommand '$sub'"; us_usage; return 2 ;;
    esac
}

# The whole file is read before us_main runs – so an upgrade of KATANA itself
# (in the middle of "run") cannot hit the running process in the script text.
if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
    { us_main "$@"; exit $?; }
fi
