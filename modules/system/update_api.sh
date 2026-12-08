#!/usr/bin/env bash
# ==============================================================================
# KATANA update-api – machine interface for the fluxraker-update/1 contract
# ------------------------------------------------------------------------------
# Callers (FLUXRAKER [update_manager], scripts, humans):
#
#   katanaos.sh update-api contract              first line: fluxraker-update/1
#   katanaos.sh update-api status                JSON {"version_info": {…}}, no network access
#   katanaos.sh update-api refresh [-- NAME]     like status, after syncing with the source
#   katanaos.sh update-api upgrade [-- NAME]     progress line by line; without NAME: everything
#   katanaos.sh update-api rollback -- NAME      restore the state before the last upgrade
#
# Exit codes: 0 ok · 1 a step failed or busy · 2 bad invocation.
# stdout carries only the contract output (status/refresh: pure JSON), everything
# else goes to stderr. Description, configuration and limits: docs/UPDATE_API.md.
#
# This file is executed, not sourced by the menu loader.
# ==============================================================================
# errexit only covers top-level statements: every upgrade/rollback function
# runs under `|| rc=1`, where Bash disables -e for the whole call. Each step
# that changes state therefore checks its own exit status.
set -euo pipefail

readonly UA_CONTRACT="fluxraker-update/1"
UA_SELF_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
UA_KATANA_ROOT="$(cd "$UA_SELF_DIR/../.." && pwd -P)"
if [[ "${BASH_SOURCE[0]}" == "$0" && -n "${KATANA_RUST_BIN:-}" ]]; then
    if [[ "$KATANA_RUST_BIN" != /* || ! -f "$KATANA_RUST_BIN" || ! -x "$KATANA_RUST_BIN" ]]; then
        printf 'update-api: KATANA_RUST_BIN must name an absolute executable file\n' >&2
        exit 1
    fi
    export KATANA_ROOT="$UA_KATANA_ROOT"
    exec "$KATANA_RUST_BIN" update-api "$@"
fi
# Checksum and archive checks are shared with the web UI installer
# (modules/ui/install_ui.sh); one implementation, see core/integrity.sh.
# shellcheck source=../../core/integrity.sh
if ! source "$UA_KATANA_ROOT/core/integrity.sh"; then
    printf 'update-api: cannot load %s\n' "$UA_KATANA_ROOT/core/integrity.sh" >&2
    exit 1
fi
UA_CONF="${KATANA_UPDATE_CONF:-$HOME/.config/katana/update.conf}"
UA_STATE_DIR="${KATANA_UPDATE_STATE_DIR:-$HOME/.local/state/katana/update}"
# Without stdin (FLUXRAKER), git must never prompt for credentials.
export GIT_TERMINAL_PROMPT=0
export GIT_SSH_COMMAND="${GIT_SSH_COMMAND:-ssh -o BatchMode=yes}"
UA_MAX_COMMITS=30
readonly UA_MAX_JSON=1000000      # contract: at most 1 MiB
readonly UA_TAB=$'\t'
readonly UA_KEYS=" type path service venv requirements build needs_build releases asset enabled "

# Runtime state
_UA_CFG=""            # lines: name<TAB>key<TAB>value (last entry wins)
_UA_NAMES=""          # components in order, space-separated
_UA_EXPLICIT=" "      # components named in update.conf
_UA_RESTART=""        # services to restart when done
_UA_LOCK_HELD=0
_UA_STAGE=""          # staging directory of a running web upgrade
UA_W_RECOVERED=""     # result of ua_web_recover: finished | published | ""

# ------------------------------------------------------------------------------
# Output
# ------------------------------------------------------------------------------
ua_say()  { printf '%s\n' "$*"; }
ua_err()  { printf 'update-api: %s\n' "$*" >&2; }
ua_usage() {
    cat >&2 <<'EOF'
Usage: katanaos.sh update-api <subcommand> [-- NAME]

  contract              print the contract identifier (fluxraker-update/1)
  status                state of all components as JSON (no network access)
  refresh [-- NAME]     sync with the source, then print the state as JSON
  upgrade [-- NAME]     update (without NAME: all), saving a rollback point first
  rollback -- NAME      restore the state before the last upgrade

Exit codes: 0 ok | 1 a step failed or busy | 2 bad invocation
Configuration: ~/.config/katana/update.conf (see docs/UPDATE_API.md)
EOF
}

# ------------------------------------------------------------------------------
# JSON
# ------------------------------------------------------------------------------
# Prints $1 as a JSON string (including the quotes).
ua_json_str() {
    local s="$1"
    s="${s//\\/\\\\}"
    s="${s//\"/\\\"}"
    s="${s//$'\t'/\\t}"
    s="${s//$'\r'/\\r}"
    s="${s//$'\n'/\\n}"
    case "$s" in
        *[[:cntrl:]]*) s="$(printf '%s' "$s" | LC_ALL=C tr -d '\000-\037\177')" ;;
    esac
    printf '"%s"' "$s"
}

ua_json_bool() { if [[ "$1" == "1" ]]; then printf 'true'; else printf 'false'; fi; }

# Lines of $1 as a JSON list of strings.
ua_json_lines() {
    local out="" line first=1
    while IFS= read -r line; do
        [[ -z "$line" ]] && continue
        if (( first )); then first=0; else out+=","; fi
        out+="$(ua_json_str "$line")"
    done <<<"$1"
    printf '[%s]' "$out"
}

# ------------------------------------------------------------------------------
# Configuration
# ------------------------------------------------------------------------------
ua_valid_name() {
    local n="$1"
    (( ${#n} >= 1 && ${#n} <= 64 )) || return 1
    [[ "$n" =~ ^[A-Za-z0-9][A-Za-z0-9_.-]*$ ]]
}

ua_cfg_set() {
    local name="$1" key="$2" value="$3"
    value="${value//$'\t'/ }"
    _UA_CFG+="${name}${UA_TAB}${key}${UA_TAB}${value}"$'\n'
    case " $_UA_NAMES " in
        *" $name "*) ;;
        *) _UA_NAMES="${_UA_NAMES:+$_UA_NAMES }$name" ;;
    esac
}

ua_cfg_get() {
    local name="$1" key="$2" def="${3-}" line val="" found=0
    local prefix="${name}${UA_TAB}${key}${UA_TAB}"
    while IFS= read -r line; do
        if [[ "$line" == "$prefix"* ]]; then
            val="${line#"$prefix"}"
            found=1
        fi
    done <<<"$_UA_CFG"
    if (( found )); then printf '%s' "$val"; else printf '%s' "$def"; fi
}

ua_expand_path() {
    local p="$1"
    # The tilde is literal on purpose: it comes from update.conf.
    # shellcheck disable=SC2088
    case "$p" in
        "~")   p="$HOME" ;;
        "~/"*) p="$HOME/${p#"~/"}" ;;
    esac
    printf '%s' "$p"
}

ua_is_yes() { case "$1" in yes|true|on|1) return 0 ;; *) return 1 ;; esac; }

ua_load_defaults() {
    ua_cfg_set klipper type git_repo
    ua_cfg_set klipper path "$HOME/klipper"
    ua_cfg_set klipper service klipper
    ua_cfg_set klipper venv "$HOME/klippy-env"
    ua_cfg_set klipper requirements scripts/klippy-requirements.txt

    # FLUXRAKER runs as a binary (/usr/local/bin/fluxraker). A source update
    # without a build and install step would report a version that is not running.
    ua_cfg_set fluxraker type git_repo
    ua_cfg_set fluxraker path "$HOME/FLUXRAKER"
    ua_cfg_set fluxraker needs_build yes

    ua_cfg_set horizon type web
    ua_cfg_set horizon path "$HOME/horizon"
    ua_cfg_set horizon releases "https://github.com/Extrutex/HORIZON/releases"
    ua_cfg_set horizon asset horizon.zip

    ua_cfg_set katana type git_repo
    ua_cfg_set katana path "$UA_KATANA_ROOT"
}

# Reads update.conf (INI-style, never sourced).
ua_load_conf() {
    [[ -f "$UA_CONF" ]] || return 0
    local line section="" key value n=0
    while IFS= read -r line || [[ -n "$line" ]]; do
        n=$((n + 1))
        line="${line%$'\r'}"
        line="${line#"${line%%[![:space:]]*}"}"
        line="${line%"${line##*[![:space:]]}"}"
        [[ -z "$line" || "$line" == \#* || "$line" == \;* ]] && continue
        if [[ "$line" =~ ^\[([^]]*)\]$ ]]; then
            section="${BASH_REMATCH[1]}"
            if ! ua_valid_name "$section"; then
                ua_err "$UA_CONF:$n: invalid component name '[$section]' – section ignored"
                section=""
                continue
            fi
            _UA_EXPLICIT+="$section "
            case " $_UA_NAMES " in
                *" $section "*) ;;
                *) _UA_NAMES="${_UA_NAMES:+$_UA_NAMES }$section" ;;
            esac
            continue
        fi
        [[ -n "$section" ]] || { ua_err "$UA_CONF:$n: entry outside of a section ignored"; continue; }
        if [[ "$line" != *=* ]]; then
            ua_err "$UA_CONF:$n: line without '=' ignored"
            continue
        fi
        key="${line%%=*}"; value="${line#*=}"
        key="${key%"${key##*[![:space:]]}"}"
        value="${value#"${value%%[![:space:]]*}"}"
        case "$UA_KEYS" in
            *" $key "*) ua_cfg_set "$section" "$key" "$value" ;;
            *) ua_err "$UA_CONF:$n: unknown key '$key' ignored" ;;
        esac
    done <"$UA_CONF"
}

# Reported components: named in update.conf (enabled != no), or a default
# component whose directory exists.
ua_components() {
    local name path out=""
    for name in $_UA_NAMES; do
        if ! ua_is_yes "$(ua_cfg_get "$name" enabled yes)"; then
            continue
        fi
        case "$_UA_EXPLICIT" in
            *" $name "*) out+="$name " ; continue ;;
        esac
        path="$(ua_expand_path "$(ua_cfg_get "$name" path)")"
        if [[ -n "$path" && ( -e "$path" || -L "$path" || -e "${path}.old" ) ]] ||
           [[ "$(ua_type "$name")" == web && -f "$(ua_state_file "$name" webswap)" ]]; then
            out+="$name "
        fi
    done
    printf '%s' "${out% }"
}

ua_known() {
    case " $(ua_components) " in *" $1 "*) return 0 ;; *) return 1 ;; esac
}

# ------------------------------------------------------------------------------
# State (rollback points, lock)
# ------------------------------------------------------------------------------
ua_state_file() { printf '%s/%s.%s' "$UA_STATE_DIR" "$1" "$2"; }

# Writes stdin atomically to $1.
ua_write_atomic() {
    local dst="$1" tmp
    mkdir -p "$(dirname "$dst")" || return 1
    tmp="$(mktemp "${dst}.tmp.XXXXXX")" || return 1
    if cat >"$tmp" && [[ ! -d "$dst" ]] && mv -f "$tmp" "$dst"; then
        return 0
    fi
    rm -f "$tmp"
    return 1
}

# Reads key=value from a state file.
ua_state_get() {
    local file="$1" key="$2" line
    [[ -f "$file" ]] || return 0
    while IFS= read -r line; do
        if [[ "$line" == "$key="* ]]; then
            printf '%s' "${line#"$key="}"
        fi
    done <"$file"
}

# Lock: symbolic link "lock" -> PID. ln -s creates link and PID in one atomic
# step, so there is no moment without a PID. A stale lock (process dead, e.g.
# after SIGKILL) is only removed while holding a second mutex "lock.reclaim",
# and only if it still carries the same dead PID.
ua_pid_alive() { [[ "$1" =~ ^[0-9]+$ ]] && kill -0 "$1" 2>/dev/null; }

ua_lock() {
    local lock="$UA_STATE_DIR/lock" reclaim="$UA_STATE_DIR/lock.reclaim" pid rpid attempt
    if ! mkdir -p "$UA_STATE_DIR" 2>/dev/null; then
        ua_err "cannot create state directory $UA_STATE_DIR (read-only?)"
        return 1
    fi
    for attempt in 1 2; do
        if ln -s "$$" "$lock" 2>/dev/null; then
            _UA_LOCK_HELD=1
            return 0
        fi
        pid="$(readlink "$lock" 2>/dev/null || true)"
        if [[ -z "$pid" ]]; then
            ua_err "lock $lock is not a link created by update-api – check and remove it by hand"
            return 1
        fi
        if ua_pid_alive "$pid"; then
            ua_err "another update run is active (PID $pid) – busy"
            return 1
        fi
        (( attempt == 1 )) || break
        if ! ln -s "$$" "$reclaim" 2>/dev/null; then
            rpid="$(readlink "$reclaim" 2>/dev/null || true)"
            if ua_pid_alive "$rpid"; then
                ua_err "another run is reclaiming a stale lock right now – busy"
                return 1
            fi
            # Dead reclaimer: remove only after one minute (no race with a
            # reclaimer that has only just created it).
            if [[ -n "$(find "$reclaim" -mmin +1 2>/dev/null || true)" && "$(readlink "$reclaim" 2>/dev/null || true)" == "$rpid" ]]; then
                rm -f "$reclaim"
                ua_err "stale reclaim mutex (PID ${rpid:-?}) removed – please run again"
            else
                ua_err "reclaim mutex $reclaim left by a finished run – try again in a minute"
            fi
            return 1
        fi
        if [[ "$(readlink "$lock" 2>/dev/null || true)" == "$pid" ]]; then
            rm -f "$lock"
            ua_err "stale lock (PID $pid) removed"
        fi
        rm -f "$reclaim"
    done
    ua_err "could not acquire lock $lock"
    return 1
}

ua_cleanup() {
    if [[ -n "$_UA_STAGE" && -d "$_UA_STAGE" ]]; then
        rm -rf "$_UA_STAGE"
    fi
    if (( _UA_LOCK_HELD )); then
        if [[ "$(readlink "$UA_STATE_DIR/lock" 2>/dev/null || true)" == "$$" ]]; then
            rm -f "$UA_STATE_DIR/lock"
        fi
        _UA_LOCK_HELD=0
    fi
}

# ------------------------------------------------------------------------------
# git components
# ------------------------------------------------------------------------------
# Read-only git calls without optional writes (no index refresh).
ua_git() { git --no-optional-locks -C "$UA_G_PATH" "$@"; }

# Strips credentials from a URL (https://user:token@host/… → https://host/…).
ua_clean_url() {
    local url="$1"
    if [[ "$url" =~ ^([A-Za-z][A-Za-z0-9+.-]*://)[^/@]*@(.*)$ ]]; then
        url="${BASH_REMATCH[1]}${BASH_REMATCH[2]}"
    fi
    printf '%s' "$url"
}

# Sets UA_G_* for component $1 (read-only).
ua_git_probe() {
    local name="$1" top changes
    UA_G_PATH="$(ua_expand_path "$(ua_cfg_get "$name" path)")"
    UA_G_PROBE_ERROR=0; UA_G_VALID=0; UA_G_CORRUPT=0; UA_G_DETACHED=0; UA_G_DIRTY=0
    UA_G_HEAD=""; UA_G_BRANCH="?"; UA_G_UPSTREAM=""; UA_G_REMOTE="?"; UA_G_REMOTE_HASH=""
    UA_G_URL="?"; UA_G_BEHIND=0; UA_G_AHEAD=0; UA_G_WARN=""; UA_G_REASON=""

    if [[ -z "$UA_G_PATH" || ! -d "$UA_G_PATH" ]]; then
        [[ ! -L "$UA_G_PATH" ]] || UA_G_PROBE_ERROR=1
        UA_G_REASON="directory ${UA_G_PATH:-?} is missing"
        UA_G_WARN+="$UA_G_REASON"$'\n'
        return 0
    fi
    top="$(ua_git rev-parse --show-toplevel 2>/dev/null || true)"
    if [[ -z "$top" || "$(cd "$top" && pwd -P)" != "$(cd "$UA_G_PATH" && pwd -P)" ]]; then
        UA_G_REASON="$UA_G_PATH is not a git repository"
        UA_G_WARN+="$UA_G_REASON"$'\n'
        return 0
    fi
    if ! UA_G_HEAD="$(ua_git rev-parse -q --verify 'HEAD^{commit}' 2>/dev/null)"; then
        UA_G_HEAD=""
        UA_G_CORRUPT=1
        UA_G_REASON="HEAD is not readable (repository corrupt?)"
        UA_G_WARN+="$UA_G_REASON"$'\n'
        return 0
    fi
    if UA_G_BRANCH="$(ua_git symbolic-ref -q --short HEAD 2>/dev/null)"; then
        UA_G_REMOTE="$(ua_git config --get "branch.${UA_G_BRANCH}.remote" 2>/dev/null || true)"
        [[ -n "$UA_G_REMOTE" ]] || UA_G_REMOTE="?"
        UA_G_UPSTREAM="$(ua_git rev-parse -q --abbrev-ref --symbolic-full-name '@{upstream}' 2>/dev/null || true)"
    else
        UA_G_BRANCH="?"
        UA_G_DETACHED=1
        UA_G_WARN+="No branch checked out (detached HEAD)"$'\n'
    fi
    if [[ "$UA_G_REMOTE" != "?" ]]; then
        UA_G_URL="$(ua_clean_url "$(ua_git config --get "remote.${UA_G_REMOTE}.url" 2>/dev/null || true)")"
        [[ -n "$UA_G_URL" ]] || UA_G_URL="?"
    fi
    if [[ -n "$UA_G_UPSTREAM" ]]; then
        UA_G_REMOTE_HASH="$(ua_git rev-parse -q --verify '@{upstream}^{commit}' 2>/dev/null || true)"
    fi
    if [[ -n "$UA_G_REMOTE_HASH" ]]; then
        UA_G_BEHIND="$(ua_git rev-list --count "HEAD..${UA_G_REMOTE_HASH}" 2>/dev/null || echo 0)"
        UA_G_AHEAD="$(ua_git rev-list --count "${UA_G_REMOTE_HASH}..HEAD" 2>/dev/null || echo 0)"
        if (( UA_G_AHEAD > 0 )); then
            UA_G_WARN+="${UA_G_AHEAD} local commits that do not exist upstream – fast-forward not possible"$'\n'
        fi
    elif (( ! UA_G_DETACHED )); then
        UA_G_WARN+="Branch ${UA_G_BRANCH} has no upstream branch"$'\n'
    fi
    if ! changes="$(ua_git status --porcelain --untracked-files=no 2>/dev/null)"; then
        UA_G_PROBE_ERROR=1
        UA_G_REASON="cannot inspect tracked files in $UA_G_PATH"
        UA_G_WARN+="$UA_G_REASON"$'\n'
        return 0
    fi
    if [[ -n "$changes" ]]; then
        UA_G_DIRTY=1
        UA_G_WARN+="Local changes to tracked files"$'\n'
    fi
    if [[ -e "$(ua_git rev-parse --git-path index.lock 2>/dev/null || echo /nonexistent)" ]]; then
        UA_G_WARN+="git lock index.lock present (interrupted run?)"$'\n'
    fi
    if ua_is_yes "$(ua_cfg_get "$name" needs_build no)" && [[ -z "$(ua_cfg_get "$name" build)" ]]; then
        UA_G_REASON="no build step configured (build = … in update.conf) – upgrade blocked"
        UA_G_WARN+="$UA_G_REASON"$'\n'
        return 0
    fi
    if (( UA_G_DETACHED )) || [[ -z "$UA_G_REMOTE_HASH" ]]; then
        UA_G_REASON="no branch with an upstream checked out"
        return 0
    fi
    UA_G_VALID=1
}

ua_git_describe() {
    local rev="$1"
    [[ -n "$rev" ]] || { printf '?'; return 0; }
    ua_git describe --always --tags --long "$rev" 2>/dev/null || printf '%s' "${rev:0:8}"
}

ua_engine_of() {
    local real url="$2"
    real="$(cd "$1" 2>/dev/null && pwd -P || true)"
    case "$(basename "$real")$url" in
        *[Kk]alico*) printf 'kalico' ;;
        *[Rr]at[Oo][Ss]*) printf 'ratos' ;;
        *) printf 'klipper' ;;
    esac
}

ua_git_json() {
    local name="$1" owner="?" repo="?" stripped version rversion rbversion rb
    local commits="[]" out dirty_suffix=""
    ua_git_probe "$name"
    if [[ "$UA_G_URL" != "?" ]]; then
        stripped="${UA_G_URL%/}"; stripped="${stripped%.git}"
        repo="${stripped##*/}"; stripped="${stripped%/*}"
        owner="${stripped##*[/:]}"
    fi
    version="?"; rversion="?"; rbversion="?"
    if [[ -n "$UA_G_HEAD" ]]; then
        version="$(ua_git_describe "$UA_G_HEAD")"
        rversion="$version"
        rbversion="$version"
    fi
    if [[ -n "$UA_G_REMOTE_HASH" ]]; then
        rversion="$(ua_git_describe "$UA_G_REMOTE_HASH")"
    fi
    rb="$(ua_state_get "$(ua_state_file "$name" rollback)" commit)"
    if [[ -n "$rb" && -n "$UA_G_HEAD" ]] && ua_git cat-file -e "${rb}^{commit}" 2>/dev/null; then
        rbversion="$(ua_git_describe "$rb")"
    fi
    if [[ -n "$UA_G_REMOTE_HASH" && "$UA_G_BEHIND" -gt 0 && "$UA_MAX_COMMITS" -gt 0 ]]; then
        # Decode display text before truncating by characters. Drain oversized
        # logs so git can finish, retaining only the count for this component.
        commits="$(ua_git log -n "$UA_MAX_COMMITS" --format='%H%x00%an%x00%ct%x00%s' "HEAD..${UA_G_REMOTE_HASH}" |
            perl -MEncode=decode -MJSON::PP=encode_json -e '
                my $n = read STDIN, my $log, 1048577;
                defined $n or die $!;
                my @commits;
                if ($n > 1048576) {
                    1 while read STDIN, my $discard, 65536;
                } else {
                    for my $line (split /\n/, decode("UTF-8", $log)) {
                        my ($sha, $author, $date, $subject) = split /\0/, $line, 4;
                        push @commits, {sha => $sha, author => substr($author, 0, 100),
                            date => $date, subject => substr($subject, 0, 200), message => "", tag => undef};
                    }
                }
                print encode_json(\@commits);
            ')" || commits='[]'
    fi
    if (( UA_G_DIRTY )); then dirty_suffix="-dirty"; fi
    out="{\"configured_type\":\"git_repo\",\"detected_type\":\"git_repo\",\"channel\":\"dev\""
    out+=",\"debug_enabled\":false,\"is_valid\":$(ua_json_bool "$UA_G_VALID")"
    out+=",\"corrupt\":$(ua_json_bool "$UA_G_CORRUPT"),\"is_dirty\":$(ua_json_bool "$UA_G_DIRTY")"
    out+=",\"detached\":$(ua_json_bool "$UA_G_DETACHED"),\"pristine\":$(ua_json_bool "$(( ! UA_G_DIRTY ))")"
    out+=",\"version\":$(ua_json_str "$version"),\"full_version_string\":$(ua_json_str "$version$dirty_suffix")"
    out+=",\"remote_version\":$(ua_json_str "$rversion"),\"rollback_version\":$(ua_json_str "$rbversion")"
    out+=",\"current_hash\":$(ua_json_str "${UA_G_HEAD:-?}"),\"remote_hash\":$(ua_json_str "${UA_G_REMOTE_HASH:-?}")"
    out+=",\"commits_behind_count\":${UA_G_BEHIND},\"commits_behind\":${commits}"
    out+=",\"branch\":$(ua_json_str "$UA_G_BRANCH"),\"remote_alias\":$(ua_json_str "$UA_G_REMOTE")"
    out+=",\"owner\":$(ua_json_str "$owner"),\"repo_name\":$(ua_json_str "$repo")"
    out+=",\"remote_url\":$(ua_json_str "$UA_G_URL"),\"recovery_url\":$(ua_json_str "$UA_G_URL")"
    out+=",\"git_messages\":[],\"info_tags\":[],\"anomalies\":[]"
    out+=",\"warnings\":$(ua_json_lines "$UA_G_WARN$(ua_state_get "$(ua_state_file "$name" status)" last_error)")"
    if [[ "$name" == "klipper" && -n "$UA_G_HEAD" ]]; then
        out+=",\"engine\":$(ua_json_str "$(ua_engine_of "$UA_G_PATH" "$UA_G_URL")")"
    fi
    out+="}"
    printf '%s' "$out"
}

ua_set_last_error() {
    local name="$1" msg="$2"
    if [[ -z "$msg" ]]; then
        rm -f "$(ua_state_file "$name" status)" 2>/dev/null || true
    else
        printf 'last_error=%s\n' "$msg" | ua_write_atomic "$(ua_state_file "$name" status)" || true
    fi
}

ua_git_refresh() {
    local name="$1" err
    ua_git_probe "$name"
    if (( UA_G_PROBE_ERROR )); then
        ua_err "$name: $UA_G_REASON"
        return 1
    fi
    if [[ "$UA_G_REMOTE" == "?" ]]; then
        ua_err "$name: no remote configured – skipped"
        return 0
    fi
    if ! err="$(git -C "$UA_G_PATH" fetch --prune --quiet "$UA_G_REMOTE" 2>&1)"; then
        err="${err//$'\n'/ }"
        ua_err "$name: fetch from $UA_G_REMOTE failed: ${err:0:300}"
        ua_set_last_error "$name" "fetch failed: ${err:0:300}"
        return 1
    fi
    ua_set_last_error "$name" ""
}

# Checks whether the component is writable.
ua_writable() {
    local path="$1"
    if [[ ! -w "$path" ]]; then
        ua_say "ERROR: $path is not writable (is the caller running with ProtectHome=read-only or as another user?)"
        return 1
    fi
    return 0
}

# Follow-up steps after moving from commit $2 to $3 (dependencies, build).
ua_git_post() {
    local name="$1" from="$2" to="$3" venv req build
    venv="$(ua_expand_path "$(ua_cfg_get "$name" venv)")"
    req="$(ua_cfg_get "$name" requirements)"
    build="$(ua_cfg_get "$name" build)"
    if [[ -n "$req" && "$from" != "$to" ]] && ! git -C "$UA_G_PATH" diff --quiet "$from" "$to" -- "$req" 2>/dev/null; then
        if [[ -z "$venv" || ! -x "$venv/bin/pip" ]]; then
            ua_say "ERROR: $name: $req changed, but ${venv:-no virtualenv}/bin/pip is missing"
            return 1
        fi
        ua_say "$name: updating Python dependencies ($req)"
        if ! "$venv/bin/pip" install --disable-pip-version-check -q -r "$UA_G_PATH/$req" 2>&1; then
            ua_say "ERROR: $name: pip install -r $req failed"
            return 1
        fi
    fi
    if [[ -n "$build" ]]; then
        ua_say "$name: build step: $build"
        if ! (cd "$UA_G_PATH" && bash -c "$build") 2>&1; then
            ua_say "ERROR: $name: build step failed"
            return 1
        fi
    fi
    return 0
}

ua_queue_restart() {
    local svc
    for svc in $(ua_cfg_get "$1" service); do
        case " $_UA_RESTART " in
            *" $svc "*) ;;
            *) _UA_RESTART="${_UA_RESTART:+$_UA_RESTART }$svc" ;;
        esac
    done
}

ua_git_save_rollback() {
    local name="$1" phase="$2" to="$3"
    printf 'type=git_repo\ncommit=%s\nto=%s\nbranch=%s\nphase=%s\ntime=%s\n' \
        "$UA_G_HEAD" "$to" "$UA_G_BRANCH" "$phase" "$(date +%s)" \
        | ua_write_atomic "$(ua_state_file "$name" rollback)"
}

ua_git_set_phase() {
    local file line out=""
    file="$(ua_state_file "$1" rollback)"
    while IFS= read -r line; do
        case "$line" in
            phase=*) out+="phase=$2"$'\n' ;;
            *) out+="$line"$'\n' ;;
        esac
    done <"$file"
    printf '%s' "$out" | ua_write_atomic "$file"
}

ua_git_upgrade() {
    local name="$1" old new phase gitdir changes rc
    ua_git_probe "$name"
    if (( ! UA_G_VALID )); then
        ua_say "ERROR: $name: ${UA_G_REASON:-invalid}"
        return 1
    fi
    ua_writable "$UA_G_PATH" || return 1
    ua_writable "$(git -C "$UA_G_PATH" rev-parse --absolute-git-dir)" || return 1
    if (( UA_G_DIRTY )); then
        ua_say "ERROR: $name: local changes in $UA_G_PATH – upgrade refused (save or discard them first)"
        return 1
    fi
    phase="$(ua_state_get "$(ua_state_file "$name" rollback)" phase)" || return 1
    if [[ "$phase" == started || "$phase" == rolling_back ]]; then
        ua_say "ERROR: $name: unfinished rollback point – run rollback first"
        return 1
    fi
    ua_say "$name: fetching from $UA_G_REMOTE"
    ua_git_refresh "$name" || { ua_say "ERROR: $name: fetch failed"; return 1; }
    ua_git_probe "$name"
    if (( ! UA_G_VALID || UA_G_DIRTY )); then
        ua_say "ERROR: $name: changed locally during the fetch – upgrade refused"
        return 1
    fi
    old="$UA_G_HEAD"; new="$UA_G_REMOTE_HASH"
    if [[ "$old" == "$new" ]]; then
        ua_say "$name: already up to date ($(ua_git_describe "$old"))"
        return 0
    fi
    if ! git -C "$UA_G_PATH" merge-base --is-ancestor "$old" "$new"; then
        ua_say "ERROR: $name: local commits that do not exist upstream – no fast-forward, upgrade refused"
        return 1
    fi
    # Check for obstructing paths before replacing the previous rollback point.
    local checkout_check=(read-tree --dry-run -u -m "$old" "$new")
    if ! ua_git "${checkout_check[@]}" 2>&1; then
        ua_say "ERROR: $name: git merge --ff-only refused by checkout preflight"
        return 1
    fi
    local ref=refs/katana/rollback prior
    prior="$(ua_git rev-parse -q --verify "$ref")" || [[ $? == 1 ]] || return 1
    if ! ua_git update-ref -m "katana update-api: rollback point" "$ref" "$old" "$prior"; then
        ua_say "ERROR: $name: cannot update $ref – upgrade aborted"
        return 1
    fi
    if ! ua_git_save_rollback "$name" started "$new"; then
        if [[ -n "$prior" ]]; then
            ua_git update-ref "$ref" "$prior" "$old" || ua_err "cannot restore $ref"
        else
            ua_git update-ref -d "$ref" "$old" || ua_err "cannot remove new $ref"
        fi
        ua_say "ERROR: $name: cannot save rollback point – upgrade aborted"
        return 1
    fi
    ua_say "$name: rollback point saved: $(ua_git_describe "$old")"
    ua_say "$name: $(ua_git_describe "$old") → $(ua_git_describe "$new") (${UA_G_BEHIND} Commits)"
    rc=0
    git -C "$UA_G_PATH" merge --ff-only --no-overwrite-ignore --quiet "$new" 2>&1 || rc=$?
    if (( rc != 0 )); then
        ua_say "ERROR: $name: git merge --ff-only failed"
        if [[ "$rc" == 1 || "$rc" == 128 ]] &&
           [[ "$(ua_git rev-parse HEAD)" == "$old" && "$(ua_git symbolic-ref --short HEAD)" == "$UA_G_BRANCH" ]] &&
           gitdir="$(ua_git rev-parse --absolute-git-dir)" &&
           [[ ! -e "$gitdir/index.lock" && ! -L "$gitdir/index.lock" && ! -e "$gitdir/MERGE_HEAD" && ! -L "$gitdir/MERGE_HEAD" ]] &&
           changes="$(ua_git status --porcelain --untracked-files=no)" && [[ -z "$changes" ]] &&
           ua_git "${checkout_check[@]}" 2>&1; then
            ua_git_set_phase "$name" restored || return 1
        fi
        return 1
    fi
    if ! ua_git_post "$name" "$old" "$new"; then
        ua_say "$name: follow-up step failed – restoring $(ua_git_describe "$old")"
        if ua_git_restore "$name" "$old" "$new"; then
            ua_say "$name: previous state restored"
        else
            ua_say "ERROR: $name: restore failed – by hand: katanaos.sh update-api rollback -- $name"
        fi
        return 1
    fi
    ua_git_set_phase "$name" "done" || true
    ua_queue_restart "$name"
    ua_say "$name: updated to $(ua_git_describe "$new")"
    return 0
}

# Resets the checkout to $2 (after a failed upgrade from $2 to $3).
ua_git_restore() {
    local name="$1" target="$2" from="$3" saved
    if ! saved="$(ua_git_preserve "$name" "$target")"; then
        ua_say "ERROR: $name: cannot save uncommitted changes – not reset"
        return 1
    fi
    [[ -z "$saved" ]] || ua_say "$name: uncommitted changes saved in $saved"
    if ! git -C "$UA_G_PATH" reset --hard --no-recurse-submodules --quiet "$target" 2>&1; then
        return 1
    fi
    ua_git_post "$name" "$from" "$target" || return 1
    ua_git_set_phase "$name" restored || true
    return 0
}

# Before a hard reset to $2, saves everything it would overwrite: staged
# changes (staged.patch), unstaged ones (worktree.patch) and untracked files at
# paths that are tracked in the target (untracked/).
# Prints the backup directory (empty: nothing to save), exit 1 on error.
ua_git_preserve() (
    local name="$1" target="$2" mode="${3:-hard}" dir collide changes f dest
    local others=(--others)
    [[ "$mode" != keep ]] || others+=(--ignored --exclude-standard)
    collide="$(mktemp "$UA_STATE_DIR/.collisions.XXXXXX")" || return 1
    trap 'rm -f "$collide"' EXIT
    # Match exact paths and both kinds of file/directory conflict. Keep Git's
    # NUL delimiters throughout, including for nested repositories (name/).
    ua_git ls-tree -r --name-only -z "$target" | perl -0 -e '
        my (%file, %dir);
        while (<STDIN>) {
            chomp;
            $file{$_} = 1;
            $dir{$_} = 1 while s{/[^/]+\z}{};
        }
        my $repo = shift;
        open my $others, "-|", "git", "-C", $repo, "ls-files", "-z", @ARGV or die $!;
        while (<$others>) {
            chomp;
            my $nested = s{/\z}{};
            my $path = $_;
            my $risk = $dir{$_} || $file{$_};
            $risk ||= $file{$_} while s{/[^/]+\z}{};
            next unless $risk;
            die "nested untracked repository at $path – reset refused\n" if $nested;
            print "$path\0";
        }
        close $others or die "cannot enumerate untracked files\n";
    ' -- "$UA_G_PATH" "${others[@]}" >"$collide" || return 1
    changes=""
    [[ "$mode" == keep ]] || changes="$(ua_git status --porcelain --untracked-files=no)" || return 1
    if [[ -z "$changes" && ! -s "$collide" ]]; then
        return 0
    fi
    dir="$(mktemp -d "$UA_STATE_DIR/$name.preserved-XXXXXXXX")" || return 1
    if [[ "$mode" == hard ]]; then
        ua_git diff --binary --cached >"$dir/staged.patch" || return 1
        ua_git diff --binary >"$dir/worktree.patch" || return 1
    fi
    while IFS= read -r -d '' f; do
        [[ -f "$UA_G_PATH/$f" || -L "$UA_G_PATH/$f" ]] || return 1
        dest="$dir/untracked/$f"
        mkdir -p "${dest%/*}" || return 1
        cp -pP "$UA_G_PATH/$f" "$dest" || return 1
    done <"$collide"
    printf '%s' "$dir"
)

# A leftover index.lock is only moved aside (never deleted), and only if it is
# older than two minutes and no git process is running on the machine (a commit
# waiting in the editor holds the lock for a long time).
ua_git_unlock_index() {
    local name="$1" lockf old
    lockf="$(git -C "$UA_G_PATH" rev-parse --absolute-git-dir)/index.lock"
    [[ -e "$lockf" ]] || return 0
    old="$(find "$lockf" -mmin +2 2>/dev/null || true)"
    if [[ -z "$old" ]]; then
        ua_say "ERROR: $name: git lock $lockf is younger than 2 minutes – is a git operation still running? Try again later"
        return 1
    fi
    if ! command -v pgrep >/dev/null 2>&1; then
        ua_say "ERROR: $name: git lock $lockf present and pgrep is missing – make sure no git is running, then remove it by hand"
        return 1
    fi
    local probe=0
    pgrep -x git >/dev/null 2>&1 || probe=$?
    case "$probe" in
        0) ua_say "ERROR: $name: git lock $lockf present and a git process is running – try again later"; return 1 ;;
        1) ;;
        *) ua_say "ERROR: $name: pgrep could not check for a running git – try again later"; return 1 ;;
    esac
    mv "$lockf" "$(ua_state_file "$name" "index.lock.$(date +%Y%m%d-%H%M%S)")" || return 1
    ua_say "$name: moved leftover git lock index.lock aside"
}

ua_git_rollback() {
    local name="$1" file target branch phase head from to patch mode
    file="$(ua_state_file "$name" rollback)"
    target="$(ua_state_get "$file" commit)"
    to="$(ua_state_get "$file" to)"
    branch="$(ua_state_get "$file" branch)"
    phase="$(ua_state_get "$file" phase)"
    if [[ -z "$target" ]]; then
        ua_say "ERROR: $name: no rollback point saved (no upgrade through update-api yet)"
        return 1
    fi
    ua_git_probe "$name"
    if (( UA_G_PROBE_ERROR )) || [[ -z "$UA_G_HEAD" ]]; then
        ua_say "ERROR: $name: ${UA_G_REASON:-repository not readable}"
        return 1
    fi
    ua_writable "$UA_G_PATH" || return 1
    ua_writable "$(git -C "$UA_G_PATH" rev-parse --absolute-git-dir)" || return 1
    if ! git -C "$UA_G_PATH" cat-file -e "${target}^{commit}" 2>/dev/null; then
        ua_say "ERROR: $name: rollback commit $target no longer exists in the repository"
        return 1
    fi
    if [[ "$UA_G_BRANCH" != "$branch" ]]; then
        ua_say "ERROR: $name: rollback point belongs to branch '$branch', but '$UA_G_BRANCH' is checked out – refused"
        return 1
    fi
    head="$UA_G_HEAD"
    # A rollback is only done once it has run completely – HEAD alone is not
    # enough (an interruption can leave HEAD in place with files half swapped).
    if [[ "$head" == "$target" && ( "$phase" == "rolled_back" || "$phase" == "restored" ) ]] && (( ! UA_G_DIRTY )); then
        ua_say "$name: already at the rollback state $(ua_git_describe "$target")"
        # This re-runs an interrupted or failed service restart.
        ua_queue_restart "$name"
        return 0
    fi
    # Follow-up steps are computed against the state being rolled back from.
    from="$head"
    if [[ "$head" == "$target" && -n "$to" ]] && git -C "$UA_G_PATH" cat-file -e "${to}^{commit}" 2>/dev/null; then
        from="$to"
    fi
    if [[ "$phase" == "started" || "$phase" == "rolling_back" ]]; then
        # Interrupted run (timeout, SIGKILL): hard reset. Uncommitted changes
        # are saved as a patch first, nothing is lost.
        ua_say "$name: last run was interrupted – fully restoring $(ua_git_describe "$target")"
        ua_git_unlock_index "$name" || return 1
        mode=hard
    else
        if (( UA_G_DIRTY )); then
            ua_say "ERROR: $name: local changes in $UA_G_PATH – rollback refused"
            return 1
        fi
        ua_say "$name: $(ua_git_describe "$head") → $(ua_git_describe "$target") (rollback)"
        mode=keep
    fi
    if ! patch="$(ua_git_preserve "$name" "$target" "$mode")"; then
        ua_say "ERROR: $name: cannot save uncommitted changes – rollback refused"
        return 1
    fi
    [[ -z "$patch" ]] || ua_say "$name: uncommitted changes saved in $patch"
    ua_git_set_phase "$name" rolling_back || { ua_say "ERROR: $name: state not writable"; return 1; }
    if ! git -C "$UA_G_PATH" reset "--$mode" --no-recurse-submodules --quiet "$target" 2>&1; then
        ua_say "ERROR: $name: git reset --$mode failed"
        return 1
    fi
    if ! ua_git_post "$name" "$from" "$target"; then
        ua_say "ERROR: $name: follow-up step after the rollback failed – code is at $(ua_git_describe "$target"), running rollback again repeats the follow-up steps"
        return 1
    fi
    ua_queue_restart "$name"
    ua_git_set_phase "$name" rolled_back || true
    ua_say "$name: rollback complete ($(ua_git_describe "$target"))"
    return 0
}

# ------------------------------------------------------------------------------
# web components (static bundle like HORIZON: DIR + DIR.old)
# ------------------------------------------------------------------------------
ua_web_version_of() {
    local v=""
    if [[ -f "$1/.version" ]]; then
        IFS= read -r v <"$1/.version" || true
        v="${v%$'\r'}"
    fi
    if [[ -z "$v" || ${#v} -gt 64 || "$v" == *[!0-9A-Za-z.+-]* ]]; then
        v="?"
    fi
    printf '%s' "$v"
}


ua_web_probe() {
    local name="$1"
    UA_W_PATH="$(ua_expand_path "$(ua_cfg_get "$name" path)")"
    while [[ "$UA_W_PATH" == */ || "$UA_W_PATH" == */. ]]; do
        UA_W_PATH="${UA_W_PATH%/*}"
    done
    UA_W_OLD="${UA_W_PATH}.old"
    UA_W_BASE="$(ua_cfg_get "$name" releases)"
    UA_W_BASE="${UA_W_BASE%/}"
    UA_W_ASSET="$(ua_cfg_get "$name" asset)"
    UA_W_VALID=0; UA_W_WARN=""; UA_W_REASON=""
    UA_W_VERSION="?"; UA_W_ROLLBACK="?"
    UA_W_REMOTE="$(ua_state_get "$(ua_state_file "$name" remote)" version)"
    [[ -n "$UA_W_REMOTE" ]] || UA_W_REMOTE="?"
    if [[ -z "$UA_W_PATH" || "$UA_W_PATH" == "$HOME" || "$UA_W_PATH" == "/" ]]; then
        UA_W_REASON="path not allowed: '${UA_W_PATH}'"
    elif [[ -L "$UA_W_PATH" ]]; then
        UA_W_REASON="$UA_W_PATH is a symbolic link – not managed"
    elif [[ ! -e "$UA_W_PATH" ]]; then
        UA_W_REASON="$UA_W_PATH is missing"
        if katana_web_bundle_managed "$UA_W_OLD"; then
            UA_W_REASON+=" (previous state is in $UA_W_OLD – rollback restores it)"
        fi
    elif ! katana_web_bundle_managed "$UA_W_PATH"; then
        UA_W_REASON="$UA_W_PATH is not a managed bundle (index.html + .version missing)"
    fi
    case "$UA_W_BASE" in
        https://*|file://*) ;;
        *) UA_W_REASON="${UA_W_REASON:-releases must start with https:// or file://}" ;;
    esac
    if [[ -z "$UA_W_ASSET" || "$UA_W_ASSET" == */* ]]; then
        UA_W_REASON="${UA_W_REASON:-asset is missing or contains '/'}"
    fi
    if [[ -e "$UA_W_PATH" ]]; then
        UA_W_VERSION="$(ua_web_version_of "$UA_W_PATH")"
    fi
    if [[ -f "$(ua_state_file "$name" webswap)" ]]; then
        UA_W_WARN+="Rollback swap was interrupted – rollback cleans up"$'\n'
    fi
    UA_W_ROLLBACK="$UA_W_VERSION"
    if katana_web_bundle_managed "$UA_W_OLD"; then
        UA_W_ROLLBACK="$(ua_web_version_of "$UA_W_OLD")"
    fi
    if [[ -n "$UA_W_REASON" ]]; then
        UA_W_WARN+="$UA_W_REASON"$'\n'
        return 0
    fi
    UA_W_VALID=1
}

ua_web_json() {
    local name="$1" owner="?" repo="?" s out
    ua_web_probe "$name"
    if [[ "$UA_W_BASE" =~ ^https://github\.com/([^/]+)/([^/]+)/releases$ ]]; then
        owner="${BASH_REMATCH[1]}"; repo="${BASH_REMATCH[2]}"
    fi
    s="$(ua_state_get "$(ua_state_file "$name" status)" last_error)"
    out="{\"configured_type\":\"web\",\"channel\":\"stable\",\"is_valid\":$(ua_json_bool "$UA_W_VALID")"
    out+=",\"version\":$(ua_json_str "$UA_W_VERSION"),\"remote_version\":$(ua_json_str "$UA_W_REMOTE")"
    out+=",\"rollback_version\":$(ua_json_str "$UA_W_ROLLBACK")"
    out+=",\"owner\":$(ua_json_str "$owner"),\"repo_name\":$(ua_json_str "$repo")"
    out+=",\"last_error\":$(ua_json_str "$s"),\"info_tags\":[],\"anomalies\":[]"
    out+=",\"warnings\":$(ua_json_lines "$UA_W_WARN$s")}"
    printf '%s' "$out"
}

ua_web_latest() {
    local base="$1" final tag file
    case "$base" in
        file://*)
            # Local mirror: <dir>/LATEST contains the tag.
            file="$(perl -e '
                my $p = shift;
                die "invalid local mirror URL\n" if $p !~ m{^/} || $p =~ /[?#]|%(?![0-9a-f]{2})/i;
                $p =~ s/%([0-9a-f]{2})/chr(hex($1))/eig;
                die "invalid local mirror path\n" if $p =~ m{[\0\n]|(?:^|/)\.\.(?:/|$)};
                print "$p/LATEST";
            ' -- "${base#file://}")" || return 1
            [[ -f "$file" ]] || { ua_err "$file is missing"; return 1; }
            IFS= read -r tag <"$file" || true
            ;;
        *)
            command -v curl >/dev/null 2>&1 || { ua_err "curl is missing"; return 1; }
            if ! final="$(curl -fsSL --proto '=https' --proto-redir '=https' --connect-timeout 20 --max-time 60 \
                    -o /dev/null -w '%{url_effective}' "$base/latest")"; then
                ua_err "cannot retrieve the latest version from $base"
                return 1
            fi
            tag="${final##*/}"
            ;;
    esac
    tag="${tag%$'\r'}"
    if [[ ! "$tag" =~ ^v?[0-9][0-9A-Za-z.+-]*$ ]]; then
        ua_err "unusable version tag '$tag' from $base"
        return 1
    fi
    printf '%s' "$tag"
}

ua_web_refresh() {
    local name="$1" tag
    ua_web_probe "$name"
    case "$UA_W_BASE" in
        https://*|file://*) ;;
        *) ua_err "$name: invalid releases – skipped"; return 0 ;;
    esac
    if ! tag="$(ua_web_latest "$UA_W_BASE")"; then
        ua_set_last_error "$name" "fetch from $UA_W_BASE failed"
        return 1
    fi
    printf 'version=%s\ntime=%s\n' "$tag" "$(date +%s)" | ua_write_atomic "$(ua_state_file "$name" remote)" || return 1
    ua_set_last_error "$name" ""
}

ua_fetch() {
    local url="$1" dst="$2"
    command -v curl >/dev/null 2>&1 || { ua_say "ERROR: curl is missing"; return 1; }
    curl -fsSL --proto '=https,file' --proto-redir '=https' --connect-timeout 20 --max-time 600 \
        -o "$dst" "$url"
}

ua_web_upgrade() {
    local name="$1" tag url zip sum expected payload parent trash
    UA_W_RECOVERED=""
    ua_web_probe "$name"
    if [[ -f "$(ua_state_file "$name" webswap)" && -n "$UA_W_PATH" && "$UA_W_PATH" != / && "$UA_W_PATH" != "$HOME" ]]; then
        ua_web_recover "$name" || return 1
    fi
    if (( ! UA_W_VALID )); then
        ua_say "ERROR: $name: ${UA_W_REASON:-invalid}"
        return 1
    fi
    command -v unzip >/dev/null 2>&1 || { ua_say "ERROR: $name: unzip is missing"; return 1; }
    parent="$(dirname "$UA_W_PATH")"
    ua_writable "$parent" || return 1
    if [[ -e "$UA_W_OLD" ]] && ! katana_web_bundle_managed "$UA_W_OLD"; then
        ua_say "ERROR: $name: $UA_W_OLD exists but is not a managed bundle – refused"
        return 1
    fi
    if [[ -n "$_UA_STAGE" && -d "$_UA_STAGE" ]]; then
        rm -rf "$_UA_STAGE" || { ua_say "ERROR: $name: cannot remove $_UA_STAGE"; return 1; }
    fi
    _UA_STAGE=""
    # Another stage may contain the only copy of recovery data.
    ua_say "$name: fetching from $UA_W_BASE"
    ua_web_refresh "$name" || { ua_say "ERROR: $name: fetch failed"; return 1; }
    tag="$(ua_state_get "$(ua_state_file "$name" remote)" version)"
    if [[ "$tag" == "$UA_W_VERSION" ]]; then
        [[ "$UA_W_RECOVERED" != published ]] || ua_queue_restart "$name"
        ua_say "$name: already up to date ($tag)"
        return 0
    fi
    _UA_STAGE="$(mktemp -d "$parent/.$(basename "$UA_W_PATH").katana-stage.XXXXXX")" || return 1
    zip="$_UA_STAGE/$UA_W_ASSET"; sum="$_UA_STAGE/$UA_W_ASSET.sha256"; payload="$_UA_STAGE/payload"
    url="$UA_W_BASE/download/$tag/$UA_W_ASSET"
    ua_say "$name: downloading $url"
    if ! ua_fetch "$url" "$zip" || [[ ! -s "$zip" ]]; then
        ua_say "ERROR: $name: download failed"
        return 1
    fi
    if ! ua_fetch "$url.sha256" "$sum"; then
        ua_say "ERROR: $name: cannot retrieve checksum $url.sha256 – an unverified bundle is not installed"
        return 1
    fi
    expected="$(katana_sha256_from_sumfile "$sum")" || expected=""
    if ! katana_sha256_verify "$zip" "$expected"; then
        ua_say "ERROR: $name: SHA-256 mismatch (expected ${expected:-?}, got ${KATANA_SHA256_ACTUAL:-?})"
        return 1
    fi
    if ! unzip -tqq "$zip" >/dev/null 2>&1 || ! katana_zip_safe "$zip"; then
        ua_say "ERROR: $name: archive corrupt or containing disallowed paths"
        return 1
    fi
    mkdir -p "$payload" || { ua_say "ERROR: $name: cannot create $payload"; return 1; }
    if ! unzip -qq "$zip" -d "$payload" || ! katana_tree_plain "$payload" || [[ ! -f "$payload/index.html" ]]; then
        ua_say "ERROR: $name: extraction failed, disallowed entries or index.html missing"
        return 1
    fi
    if [[ ! -f "$payload/.version" ]]; then
        printf '%s\n' "$tag" >"$payload/.version" || { ua_say "ERROR: $name: cannot write .version"; return 1; }
    fi
    if ! rm -f "$payload/.horizon-install" \
            || ! printf 'managed by KATANA update-api\n' >"$payload/.horizon-install"; then
        ua_say "ERROR: $name: cannot write the bundle marker"
        return 1
    fi
    if ! katana_web_bundle_managed "$payload"; then
        ua_say "ERROR: $name: staged release is not a managed web bundle"
        return 1
    fi
    ua_say "$name: $UA_W_VERSION → $tag"
    trash=""
    if [[ -e "$UA_W_OLD" ]]; then
        trash="$_UA_STAGE/previous-old"
        mv "$UA_W_OLD" "$trash" || { ua_say "ERROR: $name: cannot move $UA_W_OLD"; return 1; }
    fi
    if ! mv "$UA_W_PATH" "$UA_W_OLD"; then
        if [[ -n "$trash" ]] && ! mv "$trash" "$UA_W_OLD"; then
            ua_say "ERROR: $name: swap failed and $UA_W_OLD could not be restored from $trash"
            _UA_STAGE=""   # keep the staging directory: it holds the only copy
            return 1
        fi
        ua_say "ERROR: $name: swap failed, nothing changed"
        return 1
    fi
    if ! mv "$payload" "$UA_W_PATH"; then
        if ! mv "$UA_W_OLD" "$UA_W_PATH"; then
            ua_say "ERROR: $name: swap failed and $UA_W_PATH could not be restored – rollback: katanaos.sh update-api rollback -- $name"
            _UA_STAGE=""   # keep the staging directory: previous-old may be in it
            return 1
        fi
        if [[ -n "$trash" ]] && ! mv "$trash" "$UA_W_OLD"; then
            ua_say "ERROR: $name: swap failed; $UA_W_PATH restored, previous $UA_W_OLD left in $trash"
            _UA_STAGE=""   # keep the staging directory: it holds the only copy
            return 1
        fi
        ua_say "ERROR: $name: swap failed, previous state restored"
        return 1
    fi
    rm -rf "$_UA_STAGE"; _UA_STAGE=""
    ua_queue_restart "$name"
    ua_say "$name: updated to $tag (previous state in $UA_W_OLD)"
    return 0
}

# The native updater journals a third generation when a rollback bundle
# already exists. Identifiers are device-inode pairs from the open directories.
ua_bundle_id() {
    local path="$1"
    if [[ -L "$path" ]]; then return 1; fi
    if [[ ! -e "$path" ]]; then return 0; fi
    [[ -d "$path" ]] || return 1
    stat -c '%d-%i' "$path" 2>/dev/null || stat -f '%d-%i' "$path"
}

ua_web_recover_upgrade() {
    local name="$1" journal="$2" swap="$3" before after previous live old held saved
    [[ -d "$swap" && ! -L "$swap" ]] || return 1
    before="$(ua_state_get "$journal" before)" || return 1
    after="$(ua_state_get "$journal" after)" || return 1
    previous="$(ua_state_get "$journal" previous)" || return 1
    [[ "$before" =~ ^[0-9]+-[0-9]+$ && "$after" =~ ^[0-9]+-[0-9]+$ && "$before" != "$after" ]] || return 1
    [[ -z "$previous" || ( "$previous" =~ ^[0-9]+-[0-9]+$ && "$previous" != "$before" && "$previous" != "$after" ) ]] || return 1
    live="$(ua_bundle_id "$UA_W_PATH")" || return 1
    old="$(ua_bundle_id "$UA_W_OLD")" || return 1
    held="$(ua_bundle_id "$swap/bundle")" || return 1
    saved="$(ua_bundle_id "$swap/previous")" || return 1
    if [[ "$live" == "$after" ]]; then
        [[ "$saved" == "$previous" ]] || return 1
        if [[ -z "$old" && "$held" == "$before" ]]; then
            mv "$swap/bundle" "$UA_W_OLD" || return 1
        elif [[ "$old" != "$before" || -n "$held" ]]; then return 1
        fi
        UA_W_RECOVERED=published
    else
        [[ ( -z "$live" && "$held" == "$before" ) || ( "$live" == "$before" && -z "$held" ) ]] || return 1
        [[ ( -z "$saved" && "$old" == "$previous" ) || ( "$saved" == "$previous" && -z "$old" ) ]] || return 1
        if [[ -n "$held" ]]; then
            mv "$swap/bundle" "$UA_W_PATH" || return 1
        fi
        if [[ -n "$saved" ]]; then
            mv "$swap/previous" "$UA_W_OLD" || return 1
        fi
        UA_W_RECOVERED=finished
        ua_say "$name: undid interrupted upgrade"
    fi
    rm -f "$journal" || return 1
    if [[ ! -e "$swap/previous" ]]; then rmdir "$swap" || return 1; fi
    ua_web_probe "$name"
}

# A rollback swap writes a journal first (<name>.webswap). If it is interrupted,
# the next run derives an unambiguous state from the journal and the directory
# layout: finish the swap or undo it.
ua_web_recover() {
    local name="$1" quiet="${2:-}" journal swap bundle
    UA_W_RECOVERED=""
    journal="$(ua_state_file "$name" webswap)"
    [[ -f "$journal" ]] || return 0
    swap="$(ua_state_get "$journal" swap)"
    local suffix="${swap##*.katana-swap.}"
    if [[ ! "$suffix" =~ ^[a-zA-Z0-9-]+$ || -L "$swap" ||
          "$swap" != "$(dirname "$UA_W_PATH")/.$(basename "$UA_W_PATH").katana-swap.$suffix" ]]; then
        ua_say "ERROR: $name: journal $journal names a foreign path – check by hand"
        return 1
    fi
    if [[ "$(ua_state_get "$journal" operation)" == upgrade ]]; then
        ua_web_recover_upgrade "$name" "$journal" "$swap"
        return $?
    fi
    bundle="$swap/bundle"
    local before after live old held path
    before="$(ua_state_get "$journal" before)" || return 1
    after="$(ua_state_get "$journal" after)" || return 1
    if grep -q '^before=' "$journal"; then
        [[ "$before" =~ ^[0-9]+-[0-9]+$ && -n "$after" && "$before" != "$after" ]] || return 1
    fi
    if grep -q '^after=' "$journal"; then
        [[ "$after" =~ ^[0-9]+-[0-9]+$ ]] || return 1
    fi
    live="$(ua_bundle_id "$UA_W_PATH")" || return 1
    old="$(ua_bundle_id "$UA_W_OLD")" || return 1
    held="$(ua_bundle_id "$bundle")" || return 1
    for path in "$UA_W_PATH" "$UA_W_OLD" "$bundle"; do
        [[ ! -e "$path" ]] || katana_web_bundle_managed "$path" || return 1
    done
    # Without a held bundle or a recorded target, the initial and final
    # layouts of a legacy swap are indistinguishable.
    if [[ -z "$after" && -z "$held" ]]; then
        ua_say "ERROR: $name: ambiguous path-only rollback journal – check by hand"
        return 1
    fi
    after="${after:-${old:-$live}}"
    if [[ -z "$before" ]]; then
        if [[ -n "$held" ]]; then before="$held"
        elif [[ "$live" == "$after" ]]; then before="$old"
        else before="$live"
        fi
    fi
    if [[ -z "$before" || -z "$after" || "$before" == "$after" ]]; then
        ua_say "ERROR: $name: missing or conflicting rollback identities – check by hand"
        return 1
    fi
    if [[ "$live" == "$before" && "$old" == "$after" && -z "$held" ]]; then
        : # Journal written before the first rename.
    elif [[ -z "$live" && "$old" == "$after" && "$held" == "$before" ]]; then
        mv "$bundle" "$UA_W_PATH" || return 1
        [[ -n "$quiet" ]] || ua_say "$name: undid interrupted rollback"
    elif [[ "$live" == "$after" && -z "$old" && "$held" == "$before" ]]; then
        mv "$bundle" "$UA_W_OLD" || return 1
        UA_W_RECOVERED=finished
        [[ -n "$quiet" ]] || ua_say "$name: completed interrupted rollback"
    elif [[ "$live" == "$after" && "$old" == "$before" && -z "$held" ]]; then
        UA_W_RECOVERED=finished
    else
        ua_say "ERROR: $name: ambiguous rollback layout – check by hand"
        return 1
    fi
    if [[ -e "$swap" ]]; then rmdir "$swap" || return 1; fi
    rm -f "$journal" || return 1
    ua_web_probe "$name"
}

ua_web_rollback() {
    local name="$1" swap parent from_v to_v before after
    ua_web_probe "$name"
    parent="$(dirname "$UA_W_PATH")"
    ua_writable "$parent" || return 1
    ua_web_recover "$name" || return 1
    if [[ "$UA_W_RECOVERED" == "finished" ]]; then
        # The interrupted rollback is now complete – no second swap.
        ua_say "$name: rollback complete ($(ua_web_version_of "$UA_W_PATH"))"
        ua_queue_restart "$name"
        return 0
    fi
    if ! katana_web_bundle_managed "$UA_W_OLD"; then
        ua_say "ERROR: $name: no previous state ($UA_W_OLD is missing)"
        return 1
    fi
    if [[ -L "$UA_W_PATH" ]] || { [[ -e "$UA_W_PATH" ]] && ! katana_web_bundle_managed "$UA_W_PATH"; }; then
        ua_say "ERROR: $name: $UA_W_PATH is not a managed bundle – refused"
        return 1
    fi
    if [[ ! -e "$UA_W_PATH" ]]; then
        # An upgrade swap was interrupted between the two renames.
        mv "$UA_W_OLD" "$UA_W_PATH" || return 1
        ua_say "$name: undid interrupted swap ($(ua_web_version_of "$UA_W_PATH"))"
        ua_queue_restart "$name"
        return 0
    fi
    before="$(ua_bundle_id "$UA_W_PATH")" && [[ -n "$before" ]] || return 1
    after="$(ua_bundle_id "$UA_W_OLD")" && [[ -n "$after" ]] || return 1
    swap="$(mktemp -d "$parent/.$(basename "$UA_W_PATH").katana-swap.XXXXXX")" || return 1
    if ! printf 'swap=%s\nbefore=%s\nafter=%s\n' "$swap" "$before" "$after" | ua_write_atomic "$(ua_state_file "$name" webswap)"; then
        rmdir "$swap"
        ua_say "ERROR: $name: journal not writable – nothing changed"
        return 1
    fi
    from_v="$UA_W_VERSION"; to_v="$UA_W_ROLLBACK"
    ua_say "$name: $from_v → $to_v (rollback)"
    mv "$UA_W_PATH" "$swap/bundle" || { ua_web_recover "$name" quiet; return 1; }
    if ! mv "$UA_W_OLD" "$UA_W_PATH"; then
        ua_web_recover "$name" quiet || true
        ua_say "ERROR: $name: rollback failed, nothing changed"
        return 1
    fi
    ua_web_recover "$name" quiet || return 1
    ua_queue_restart "$name"
    ua_say "$name: rollback complete ($to_v, the replaced state $from_v is in $UA_W_OLD)"
    return 0
}

# ------------------------------------------------------------------------------
# Dispatch by type
# ------------------------------------------------------------------------------
ua_type() { ua_cfg_get "$1" type; }

ua_entry_json() {
    case "$(ua_type "$1")" in
        git_repo) ua_git_json "$1" ;;
        web)      ua_web_json "$1" ;;
        *) printf '{"configured_type":%s,"is_valid":false,"warnings":[%s]}' \
               "$(ua_json_str "$(ua_type "$1")")" "$(ua_json_str "unknown type")" ;;
    esac
}

ua_status_build() {
    local name out="" first=1
    for name in $(ua_components); do
        if (( first )); then first=0; else out+=","; fi
        out+="$(ua_json_str "$name"):$(ua_entry_json "$name")"
    done
    printf '{"version_info":{%s}}' "$out"
}

ua_status_json() {
    local out
    out="$(ua_status_build)"
    if (( $(printf '%s' "$out" | wc -c) > UA_MAX_JSON )); then
        # Too large for the contract: retry without commit lists (the count stays).
        UA_MAX_COMMITS=0
        out="$(ua_status_build)"
        if (( $(printf '%s' "$out" | wc -c) > UA_MAX_JSON )); then
            ua_err "status output larger than 1 MiB – too many components in update.conf?"
            return 1
        fi
    fi
    printf '%s\n' "$out"
}

# Sets UA_SKIP_REASON if the component cannot be upgraded.
ua_valid_for_upgrade() {
    UA_SKIP_REASON=""
    case "$(ua_type "$1")" in
        git_repo)
            ua_git_probe "$1"
            # Let the component report a failed probe as an upgrade error.
            (( UA_G_VALID || UA_G_PROBE_ERROR )) && return 0
            UA_SKIP_REASON="${UA_G_REASON:-invalid}"
            ;;
        web)
            ua_web_probe "$1"
            (( UA_W_VALID )) && return 0
            [[ -f "$(ua_state_file "$1" webswap)" ]] && return 0
            UA_SKIP_REASON="${UA_W_REASON:-invalid}"
            ;;
        *) UA_SKIP_REASON="unknown type" ;;
    esac
    return 1
}

# A single systemctl call queues all restarts before any of them takes effect:
# restarting klipper takes FLUXRAKER down with it (PartOf), and with it this
# process. That is why this is the last step, without waiting (--no-block).
ua_restart_services() {
    local svcs
    [[ -n "$_UA_RESTART" ]] || return 0
    if ! command -v systemctl >/dev/null 2>&1; then
        ua_say "NOTE: no systemctl – restart these services by hand: $_UA_RESTART"
        return 0
    fi
    local svc first="" last=""
    # klipper (takes FLUXRAKER with it via PartOf) and FLUXRAKER itself last:
    # systemctl queues the jobs in order.
    for svc in $_UA_RESTART; do
        case "$svc" in
            klipper|klipper.service|fluxraker|fluxraker@*) last+="$svc " ;;
            *) first+="$svc " ;;
        esac
    done
    # shellcheck disable=SC2206  # service names are space-separated
    svcs=($first $last)
    ua_say "restarting services (without waiting): $_UA_RESTART"
    if systemctl --no-ask-password --no-block restart "${svcs[@]}" 2>/dev/null; then
        return 0
    fi
    if command -v sudo >/dev/null 2>&1 && sudo -n systemctl --no-block restart "${svcs[@]}" 2>/dev/null; then
        return 0
    fi
    ua_say "ERROR: could not restart services (polkit rule or passwordless sudo missing) – by hand: sudo systemctl restart $_UA_RESTART"
    return 1
}

# ------------------------------------------------------------------------------
# Subcommands
# ------------------------------------------------------------------------------
ua_cmd_refresh() {
    local only="$1" name rc=0
    ua_lock || return 1
    for name in $(ua_components); do
        [[ -z "$only" || "$name" == "$only" ]] || continue
        case "$(ua_type "$name")" in
            git_repo) ua_git_refresh "$name" || rc=1 ;;
            web)      ua_web_refresh "$name" || rc=1 ;;
        esac
    done
    ua_status_json
    return "$rc"
}

ua_cmd_upgrade() {
    local only="$1" name list="" rc=0 done_any=0
    ua_lock || return 1
    if [[ -n "$only" ]]; then
        list="$only"
    else
        # KATANA last: it updates the very files this run was started from.
        for name in $(ua_components); do
            [[ "$name" == "katana" ]] || list+="$name "
        done
        if ua_known katana; then list+="katana"; fi
    fi
    for name in $list; do
        if [[ -z "$only" ]] && ! ua_valid_for_upgrade "$name"; then
            ua_say "$name: skipped ($UA_SKIP_REASON)"
            continue
        fi
        done_any=1
        case "$(ua_type "$name")" in
            git_repo) ua_git_upgrade "$name" || rc=1 ;;
            web)      ua_web_upgrade "$name" || rc=1 ;;
            *) ua_say "ERROR: $name: unknown type"; rc=1 ;;
        esac
    done
    (( done_any )) || ua_say "no upgradable component found"
    ua_restart_services || rc=1
    if (( rc == 0 )); then
        ua_say "upgrade: done"
    else
        ua_say "upgrade: finished with errors – rollback per component: katanaos.sh update-api rollback -- NAME"
    fi
    return "$rc"
}

ua_cmd_rollback() {
    local name="$1" rc=0
    ua_lock || return 1
    case "$(ua_type "$name")" in
        git_repo) ua_git_rollback "$name" || rc=1 ;;
        web)      ua_web_rollback "$name" || rc=1 ;;
        *) ua_say "ERROR: $name: unknown type"; rc=1 ;;
    esac
    ua_restart_services || rc=1
    if (( rc == 0 )); then ua_say "rollback: done"; else ua_say "rollback: failed"; fi
    return "$rc"
}

ua_main() {
    local sub="${1:-}" name=""
    if [[ $# -eq 0 ]]; then
        ua_usage
        return 2
    fi
    shift
    case "$sub" in
        help|-h|--help) ua_usage; return 0 ;;
        contract|status|refresh|upgrade|rollback) ;;
        *) ua_err "unknown subcommand '$sub'"; ua_usage; return 2 ;;
    esac
    if [[ $# -gt 0 ]]; then
        if [[ "$1" != "--" || $# -ne 2 ]]; then
            ua_err "usage: $sub [-- NAME] (the name goes after --)"
            return 2
        fi
        name="$2"
        if ! ua_valid_name "$name"; then
            ua_err "invalid component name '$name'"
            return 2
        fi
    fi
    case "$sub" in
        contract|status)
            if [[ -n "$name" ]]; then ua_err "$sub takes no name"; return 2; fi
            ;;
        rollback)
            if [[ -z "$name" ]]; then ua_err "rollback needs a name: rollback -- NAME"; return 2; fi
            ;;
    esac
    if [[ "$sub" == "contract" ]]; then
        printf '%s\n' "$UA_CONTRACT"
        return 0
    fi

    ua_load_defaults
    ua_load_conf
    if [[ -n "$name" ]] && ! ua_known "$name"; then
        ua_err "unknown component '$name' (known: $(ua_components))"
        return 2
    fi

    trap ua_cleanup EXIT
    trap 'ua_cleanup; exit 130' INT
    trap 'ua_cleanup; exit 143' TERM
    case "$sub" in
        status)   ua_status_json ;;
        refresh)  ua_cmd_refresh "$name" ;;
        upgrade)  ua_cmd_upgrade "$name" ;;
        rollback) ua_cmd_rollback "$name" ;;
    esac
}

# The whole file is read before ua_main runs – so an upgrade of KATANA itself
# cannot hit the running process in the middle of the script text.
if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
    { ua_main "$@"; exit $?; }
fi
