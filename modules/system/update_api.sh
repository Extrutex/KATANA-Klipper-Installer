#!/usr/bin/env bash
# ==============================================================================
# KATANA update-api – Maschinenschnittstelle nach Vertrag fluxraker-update/1
# ------------------------------------------------------------------------------
# Aufruf (FLUXRAKER [update_manager], Skripte, Menschen):
#
#   katanaos.sh update-api contract              erste Zeile: fluxraker-update/1
#   katanaos.sh update-api status                JSON {"version_info": {…}}, ohne Netzabruf
#   katanaos.sh update-api refresh [-- NAME]     wie status, nach Abgleich mit der Quelle
#   katanaos.sh update-api upgrade [-- NAME]     Fortschritt zeilenweise; ohne NAME alles
#   katanaos.sh update-api rollback -- NAME      Stand vor dem letzten upgrade herstellen
#
# Exit-Codes: 0 ok · 1 Schritt fehlgeschlagen oder belegt · 2 Aufruf falsch.
# stdout trägt nur die Vertragsausgabe (status/refresh: reines JSON), alles andere
# geht nach stderr. Beschreibung, Konfiguration und Grenzen: docs/UPDATE_API.md.
#
# Diese Datei wird ausgeführt, nicht vom Menü-Lader eingebunden.
# ==============================================================================
set -euo pipefail

readonly UA_CONTRACT="fluxraker-update/1"
UA_SELF_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
UA_KATANA_ROOT="$(cd "$UA_SELF_DIR/../.." && pwd -P)"
UA_CONF="${KATANA_UPDATE_CONF:-$HOME/.config/katana/update.conf}"
UA_STATE_DIR="${KATANA_UPDATE_STATE_DIR:-$HOME/.local/state/katana/update}"
# Ohne stdin (FLUXRAKER) darf git nie nach Zugangsdaten fragen.
export GIT_TERMINAL_PROMPT=0
export GIT_SSH_COMMAND="${GIT_SSH_COMMAND:-ssh -o BatchMode=yes}"
UA_MAX_COMMITS=30
readonly UA_MAX_JSON=1000000      # Vertrag: höchstens 1 MiB
readonly UA_TAB=$'\t'
readonly UA_KEYS=" type path service venv requirements build needs_build releases asset enabled "

# Laufzeitzustand
_UA_CFG=""            # Zeilen: name<TAB>key<TAB>value (letzter Eintrag gewinnt)
_UA_NAMES=""          # Komponenten in Reihenfolge, durch Leerzeichen getrennt
_UA_EXPLICIT=" "      # in update.conf genannte Komponenten
_UA_RESTART=""        # nach Abschluss neu zu startende Dienste
_UA_LOCK_HELD=0
_UA_STAGE=""          # Arbeitsverzeichnis eines laufenden web-Upgrades
UA_W_RECOVERED=""     # Ergebnis von ua_web_recover: finished | ""

# ------------------------------------------------------------------------------
# Ausgabe
# ------------------------------------------------------------------------------
ua_say()  { printf '%s\n' "$*"; }
ua_err()  { printf 'update-api: %s\n' "$*" >&2; }
ua_usage() {
    cat >&2 <<'EOF'
Aufruf: katanaos.sh update-api <unterbefehl> [-- NAME]

  contract              Vertragskennung ausgeben (fluxraker-update/1)
  status                Stand aller Komponenten als JSON (ohne Netzabruf)
  refresh [-- NAME]     mit der Quelle abgleichen, dann Stand als JSON
  upgrade [-- NAME]     aktualisieren (ohne NAME: alle), vorher Rückweg sichern
  rollback -- NAME      Stand vor dem letzten upgrade wiederherstellen

Exit-Codes: 0 ok | 1 Schritt fehlgeschlagen oder belegt | 2 Aufruf falsch
Konfiguration: ~/.config/katana/update.conf (siehe docs/UPDATE_API.md)
EOF
}

# ------------------------------------------------------------------------------
# JSON
# ------------------------------------------------------------------------------
# Gibt $1 als JSON-Zeichenkette (mit Anführungszeichen) aus.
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

# Zeilen von $1 als JSON-Liste von Zeichenketten.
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
# Konfiguration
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
    # Die Tilde ist hier bewusst wörtlich: sie kommt aus update.conf.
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

    # FLUXRAKER läuft als Binary (/usr/local/bin/fluxraker). Ein Quelltext-Update
    # ohne Bau- und Installationsschritt würde eine Version melden, die nicht läuft.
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

# Liest update.conf (INI-artig, wird nie per source ausgeführt).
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
                ua_err "$UA_CONF:$n: ungültiger Komponentenname '[$section]' – Abschnitt ignoriert"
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
        [[ -n "$section" ]] || { ua_err "$UA_CONF:$n: Eintrag außerhalb eines Abschnitts ignoriert"; continue; }
        if [[ "$line" != *=* ]]; then
            ua_err "$UA_CONF:$n: Zeile ohne '=' ignoriert"
            continue
        fi
        key="${line%%=*}"; value="${line#*=}"
        key="${key%"${key##*[![:space:]]}"}"
        value="${value#"${value%%[![:space:]]*}"}"
        case "$UA_KEYS" in
            *" $key "*) ua_cfg_set "$section" "$key" "$value" ;;
            *) ua_err "$UA_CONF:$n: unbekannter Schlüssel '$key' ignoriert" ;;
        esac
    done <"$UA_CONF"
}

# Komponenten, die gemeldet werden: in update.conf genannt (enabled != no) oder
# Standardkomponente, deren Verzeichnis existiert.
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
        if [[ -n "$path" && ( -e "$path" || -e "${path}.old" ) ]]; then
            out+="$name "
        fi
    done
    printf '%s' "${out% }"
}

ua_known() {
    case " $(ua_components) " in *" $1 "*) return 0 ;; *) return 1 ;; esac
}

# ------------------------------------------------------------------------------
# Zustand (Rückweg-Punkte, Sperre)
# ------------------------------------------------------------------------------
ua_state_file() { printf '%s/%s.%s' "$UA_STATE_DIR" "$1" "$2"; }

# Schreibt stdin atomar nach $1.
ua_write_atomic() {
    local dst="$1" tmp
    mkdir -p "$(dirname "$dst")" || return 1
    tmp="$(mktemp "${dst}.tmp.XXXXXX")" || return 1
    if cat >"$tmp" && mv -f "$tmp" "$dst"; then
        return 0
    fi
    rm -f "$tmp"
    return 1
}

# Liest key=value aus einer Zustandsdatei.
ua_state_get() {
    local file="$1" key="$2" line
    [[ -f "$file" ]] || return 0
    while IFS= read -r line; do
        if [[ "$line" == "$key="* ]]; then
            printf '%s' "${line#"$key="}"
        fi
    done <"$file"
}

# Sperre: symbolischer Link "lock" -> PID. ln -s legt Link und PID in einem
# atomaren Schritt an, es gibt keinen Moment ohne PID. Eine verwaiste Sperre
# (Prozess tot, z. B. nach SIGKILL) wird nur unter einem zweiten Mutex
# "lock.reclaim" entfernt, und nur, wenn sie noch dieselbe tote PID trägt.
ua_pid_alive() { [[ "$1" =~ ^[0-9]+$ ]] && kill -0 "$1" 2>/dev/null; }

ua_lock() {
    local lock="$UA_STATE_DIR/lock" reclaim="$UA_STATE_DIR/lock.reclaim" pid rpid attempt
    if ! mkdir -p "$UA_STATE_DIR" 2>/dev/null; then
        ua_err "Zustandsverzeichnis $UA_STATE_DIR nicht anlegbar (schreibgeschützt?)"
        return 1
    fi
    for attempt in 1 2; do
        if ln -s "$$" "$lock" 2>/dev/null; then
            _UA_LOCK_HELD=1
            return 0
        fi
        pid="$(readlink "$lock" 2>/dev/null || true)"
        if [[ -z "$pid" ]]; then
            ua_err "Sperre $lock ist kein Link von update-api – von Hand prüfen und entfernen"
            return 1
        fi
        if ua_pid_alive "$pid"; then
            ua_err "ein anderer Update-Lauf ist aktiv (PID $pid) – belegt"
            return 1
        fi
        (( attempt == 1 )) || break
        if ! ln -s "$$" "$reclaim" 2>/dev/null; then
            rpid="$(readlink "$reclaim" 2>/dev/null || true)"
            if ua_pid_alive "$rpid"; then
                ua_err "ein anderer Lauf räumt gerade eine verwaiste Sperre auf – belegt"
                return 1
            fi
            # Toter Aufräumer: erst nach einer Minute entfernen (kein Wettlauf
            # mit einem Aufräumer, der gerade erst angelegt hat).
            if [[ -n "$(find "$reclaim" -mmin +1 2>/dev/null || true)" && "$(readlink "$reclaim" 2>/dev/null || true)" == "$rpid" ]]; then
                rm -f "$reclaim"
                ua_err "verwaister Aufräum-Mutex (PID ${rpid:-?}) entfernt – bitte erneut aufrufen"
            else
                ua_err "Aufräum-Mutex $reclaim eines beendeten Laufs – in einer Minute erneut versuchen"
            fi
            return 1
        fi
        if [[ "$(readlink "$lock" 2>/dev/null || true)" == "$pid" ]]; then
            rm -f "$lock"
            ua_err "verwaiste Sperre (PID $pid) entfernt"
        fi
        rm -f "$reclaim"
    done
    ua_err "Sperre $lock nicht erhältlich"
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
# git-Komponenten
# ------------------------------------------------------------------------------
# Lesende git-Aufrufe ohne optionale Schreibzugriffe (kein index-Refresh).
ua_git() { git --no-optional-locks -C "$UA_G_PATH" "$@"; }

# Entfernt Zugangsdaten aus einer URL (https://user:token@host/… → https://host/…).
ua_clean_url() {
    local url="$1"
    if [[ "$url" =~ ^([A-Za-z][A-Za-z0-9+.-]*://)[^/@]*@(.*)$ ]]; then
        url="${BASH_REMATCH[1]}${BASH_REMATCH[2]}"
    fi
    printf '%s' "$url"
}

# Setzt UA_G_* für Komponente $1 (nur lesend).
ua_git_probe() {
    local name="$1" top
    UA_G_PATH="$(ua_expand_path "$(ua_cfg_get "$name" path)")"
    UA_G_VALID=0; UA_G_CORRUPT=0; UA_G_DETACHED=0; UA_G_DIRTY=0
    UA_G_HEAD=""; UA_G_BRANCH="?"; UA_G_UPSTREAM=""; UA_G_REMOTE="?"; UA_G_REMOTE_HASH=""
    UA_G_URL="?"; UA_G_BEHIND=0; UA_G_AHEAD=0; UA_G_WARN=""; UA_G_REASON=""

    if [[ -z "$UA_G_PATH" || ! -d "$UA_G_PATH" ]]; then
        UA_G_REASON="Verzeichnis ${UA_G_PATH:-?} fehlt"
        UA_G_WARN+="$UA_G_REASON"$'\n'
        return 0
    fi
    top="$(ua_git rev-parse --show-toplevel 2>/dev/null || true)"
    if [[ -z "$top" || "$(cd "$top" && pwd -P)" != "$(cd "$UA_G_PATH" && pwd -P)" ]]; then
        UA_G_REASON="$UA_G_PATH ist kein git-Repository"
        UA_G_WARN+="$UA_G_REASON"$'\n'
        return 0
    fi
    if ! UA_G_HEAD="$(ua_git rev-parse -q --verify 'HEAD^{commit}' 2>/dev/null)"; then
        UA_G_HEAD=""
        UA_G_CORRUPT=1
        UA_G_REASON="HEAD nicht lesbar (Repository beschädigt?)"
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
        UA_G_WARN+="Kein Branch ausgecheckt (detached HEAD)"$'\n'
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
            UA_G_WARN+="${UA_G_AHEAD} lokale Commits, die es entfernt nicht gibt – kein Fast-Forward möglich"$'\n'
        fi
    elif (( ! UA_G_DETACHED )); then
        UA_G_WARN+="Branch ${UA_G_BRANCH} hat keinen Upstream-Branch"$'\n'
    fi
    if [[ -n "$(ua_git status --porcelain --untracked-files=no 2>/dev/null || true)" ]]; then
        UA_G_DIRTY=1
        UA_G_WARN+="Lokale Änderungen an versionierten Dateien"$'\n'
    fi
    if [[ -e "$(ua_git rev-parse --git-path index.lock 2>/dev/null || echo /nonexistent)" ]]; then
        UA_G_WARN+="git-Sperre index.lock vorhanden (abgebrochener Lauf?)"$'\n'
    fi
    if ua_is_yes "$(ua_cfg_get "$name" needs_build no)" && [[ -z "$(ua_cfg_get "$name" build)" ]]; then
        UA_G_REASON="kein Bauschritt konfiguriert (build = … in update.conf) – Upgrade gesperrt"
        UA_G_WARN+="$UA_G_REASON"$'\n'
        return 0
    fi
    if (( UA_G_DETACHED )) || [[ -z "$UA_G_REMOTE_HASH" ]]; then
        UA_G_REASON="kein Branch mit Upstream ausgecheckt"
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
    local commits="" sha author date subject first=1 out dirty_suffix=""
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
        while IFS=$'\x1f' read -r sha author date subject; do
            [[ -n "$sha" ]] || continue
            if (( first )); then first=0; else commits+=","; fi
            commits+="{\"sha\":$(ua_json_str "$sha"),\"author\":$(ua_json_str "${author:0:100}"),\"date\":$(ua_json_str "$date"),\"subject\":$(ua_json_str "${subject:0:200}"),\"message\":\"\",\"tag\":null}"
        done < <(ua_git log -n "$UA_MAX_COMMITS" --format='%H%x1f%an%x1f%ct%x1f%s' "HEAD..${UA_G_REMOTE_HASH}" 2>/dev/null || true)
    fi
    if (( UA_G_DIRTY )); then dirty_suffix="-dirty"; fi
    out="{\"configured_type\":\"git_repo\",\"detected_type\":\"git_repo\",\"channel\":\"dev\""
    out+=",\"debug_enabled\":false,\"is_valid\":$(ua_json_bool "$UA_G_VALID")"
    out+=",\"corrupt\":$(ua_json_bool "$UA_G_CORRUPT"),\"is_dirty\":$(ua_json_bool "$UA_G_DIRTY")"
    out+=",\"detached\":$(ua_json_bool "$UA_G_DETACHED"),\"pristine\":$(ua_json_bool "$(( ! UA_G_DIRTY ))")"
    out+=",\"version\":$(ua_json_str "$version"),\"full_version_string\":$(ua_json_str "$version$dirty_suffix")"
    out+=",\"remote_version\":$(ua_json_str "$rversion"),\"rollback_version\":$(ua_json_str "$rbversion")"
    out+=",\"current_hash\":$(ua_json_str "${UA_G_HEAD:-?}"),\"remote_hash\":$(ua_json_str "${UA_G_REMOTE_HASH:-?}")"
    out+=",\"commits_behind_count\":${UA_G_BEHIND},\"commits_behind\":[${commits}]"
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
    if [[ "$UA_G_REMOTE" == "?" ]]; then
        ua_err "$name: kein Remote konfiguriert – übersprungen"
        return 0
    fi
    if ! err="$(git -C "$UA_G_PATH" fetch --prune --quiet "$UA_G_REMOTE" 2>&1)"; then
        err="${err//$'\n'/ }"
        ua_err "$name: Abgleich mit $UA_G_REMOTE fehlgeschlagen: ${err:0:300}"
        ua_set_last_error "$name" "Abgleich fehlgeschlagen: ${err:0:300}"
        return 1
    fi
    ua_set_last_error "$name" ""
}

# Prüft, ob die Komponente beschrieben werden kann.
ua_writable() {
    local path="$1"
    if [[ ! -w "$path" ]]; then
        ua_say "FEHLER: $path ist nicht beschreibbar (läuft der Aufrufer mit ProtectHome=read-only oder als anderer Benutzer?)"
        return 1
    fi
    return 0
}

# Folgeschritte nach einem Wechsel von Commit $2 auf $3 (Abhängigkeiten, Bau).
ua_git_post() {
    local name="$1" from="$2" to="$3" venv req build
    venv="$(ua_expand_path "$(ua_cfg_get "$name" venv)")"
    req="$(ua_cfg_get "$name" requirements)"
    build="$(ua_cfg_get "$name" build)"
    if [[ -n "$req" && "$from" != "$to" ]] && ! git -C "$UA_G_PATH" diff --quiet "$from" "$to" -- "$req" 2>/dev/null; then
        if [[ -z "$venv" || ! -x "$venv/bin/pip" ]]; then
            ua_say "FEHLER: $name: $req hat sich geändert, aber ${venv:-kein virtualenv}/bin/pip fehlt"
            return 1
        fi
        ua_say "$name: Python-Abhängigkeiten aktualisieren ($req)"
        if ! "$venv/bin/pip" install --disable-pip-version-check -q -r "$UA_G_PATH/$req" 2>&1; then
            ua_say "FEHLER: $name: pip install -r $req fehlgeschlagen"
            return 1
        fi
    fi
    if [[ -n "$build" ]]; then
        ua_say "$name: Bauschritt: $build"
        if ! (cd "$UA_G_PATH" && bash -c "$build") 2>&1; then
            ua_say "FEHLER: $name: Bauschritt fehlgeschlagen"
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
    local name="$1" old new
    ua_git_probe "$name"
    if (( ! UA_G_VALID )); then
        ua_say "FEHLER: $name: ${UA_G_REASON:-ungültig}"
        return 1
    fi
    ua_writable "$UA_G_PATH" || return 1
    ua_writable "$(git -C "$UA_G_PATH" rev-parse --absolute-git-dir)" || return 1
    if (( UA_G_DIRTY )); then
        ua_say "FEHLER: $name: lokale Änderungen in $UA_G_PATH – Upgrade verweigert (erst sichern oder verwerfen)"
        return 1
    fi
    ua_say "$name: Abgleich mit $UA_G_REMOTE"
    ua_git_refresh "$name" || { ua_say "FEHLER: $name: Abgleich fehlgeschlagen"; return 1; }
    ua_git_probe "$name"
    if (( UA_G_DIRTY )); then
        ua_say "FEHLER: $name: während des Abgleichs lokal geändert – Upgrade verweigert"
        return 1
    fi
    old="$UA_G_HEAD"; new="$UA_G_REMOTE_HASH"
    if [[ "$old" == "$new" ]]; then
        ua_say "$name: bereits aktuell ($(ua_git_describe "$old"))"
        return 0
    fi
    if ! git -C "$UA_G_PATH" merge-base --is-ancestor "$old" "$new"; then
        ua_say "FEHLER: $name: lokale Commits, die es entfernt nicht gibt – kein Fast-Forward, Upgrade verweigert"
        return 1
    fi
    if ! ua_git_save_rollback "$name" started "$new"; then
        ua_say "FEHLER: $name: Rückweg-Punkt nicht speicherbar – Upgrade abgebrochen"
        return 1
    fi
    git -C "$UA_G_PATH" update-ref -m "katana update-api: Rückweg" refs/katana/rollback "$old" || true
    ua_say "$name: Rückweg gesichert: $(ua_git_describe "$old")"
    ua_say "$name: $(ua_git_describe "$old") → $(ua_git_describe "$new") (${UA_G_BEHIND} Commits)"
    if ! git -C "$UA_G_PATH" merge --ff-only --quiet "$new" 2>&1; then
        ua_say "FEHLER: $name: git merge --ff-only fehlgeschlagen"
        ua_git_restore "$name" "$old" "$new" || true
        return 1
    fi
    if ! ua_git_post "$name" "$old" "$new"; then
        ua_say "$name: Folgeschritt fehlgeschlagen – stelle $(ua_git_describe "$old") wieder her"
        if ua_git_restore "$name" "$old" "$new"; then
            ua_say "$name: vorheriger Stand wiederhergestellt"
        else
            ua_say "FEHLER: $name: Wiederherstellung fehlgeschlagen – von Hand: katanaos.sh update-api rollback -- $name"
        fi
        return 1
    fi
    ua_git_set_phase "$name" "done" || true
    ua_queue_restart "$name"
    ua_say "$name: aktualisiert auf $(ua_git_describe "$new")"
    return 0
}

# Setzt den Checkout auf $2 zurück (nach fehlgeschlagenem Upgrade von $2 auf $3).
ua_git_restore() {
    local name="$1" target="$2" from="$3" saved
    if ! saved="$(ua_git_preserve "$name" "$target")"; then
        ua_say "FEHLER: $name: offene Änderungen nicht sicherbar – nicht zurückgesetzt"
        return 1
    fi
    [[ -z "$saved" ]] || ua_say "$name: offene Änderungen gesichert in $saved"
    if ! git -C "$UA_G_PATH" reset --hard --quiet "$target" 2>&1; then
        return 1
    fi
    ua_git_post "$name" "$from" "$target" || return 1
    ua_git_set_phase "$name" restored || true
    return 0
}

# Sichert vor einem harten Zurücksetzen auf $2 alles, was es überschreiben würde:
# gestagte Änderungen (staged.patch), ungestagte (worktree.patch) und
# unversionierte Dateien an Pfaden, die im Ziel versioniert sind (untracked/).
# Gibt das Sicherungsverzeichnis aus (leer: nichts zu sichern), Exit 1 bei Fehler.
ua_git_preserve() {
    local name="$1" target="$2" dir collide f
    collide="$(LC_ALL=C comm -12 \
        <(git -C "$UA_G_PATH" ls-files --others 2>/dev/null | LC_ALL=C sort) \
        <(git -C "$UA_G_PATH" ls-tree -r --name-only "$target" 2>/dev/null | LC_ALL=C sort))" || return 1
    if [[ -z "$(git -C "$UA_G_PATH" status --porcelain --untracked-files=no 2>/dev/null || true)" && -z "$collide" ]]; then
        return 0
    fi
    dir="$(ua_state_file "$name" "offen-$(date +%Y%m%d-%H%M%S)")"
    mkdir -p "$dir" || return 1
    git -C "$UA_G_PATH" diff --binary --cached >"$dir/staged.patch" 2>/dev/null || return 1
    git -C "$UA_G_PATH" diff --binary >"$dir/worktree.patch" 2>/dev/null || return 1
    if [[ -n "$collide" ]]; then
        while IFS= read -r f; do
            [[ -n "$f" ]] || continue
            mkdir -p "$dir/untracked/$(dirname "$f")" || return 1
            cp -pP "$UA_G_PATH/$f" "$dir/untracked/$f" || return 1
        done <<<"$collide"
    fi
    printf '%s' "$dir"
}

# Eine zurückgebliebene index.lock wird nur beiseitegelegt (nie gelöscht) und
# nur, wenn sie älter als zwei Minuten ist und auf dem Rechner kein git-Prozess
# läuft (ein Commit im Editor hält die Sperre lange).
ua_git_unlock_index() {
    local name="$1" lockf old
    lockf="$(git -C "$UA_G_PATH" rev-parse --absolute-git-dir)/index.lock"
    [[ -e "$lockf" ]] || return 0
    old="$(find "$lockf" -mmin +2 2>/dev/null || true)"
    if [[ -z "$old" ]]; then
        ua_say "FEHLER: $name: git-Sperre $lockf ist jünger als 2 Minuten – läuft noch eine git-Operation? Später erneut versuchen"
        return 1
    fi
    if ! command -v pgrep >/dev/null 2>&1; then
        ua_say "FEHLER: $name: git-Sperre $lockf vorhanden und pgrep fehlt – prüfen, dass kein git läuft, dann von Hand entfernen"
        return 1
    fi
    if pgrep -x git >/dev/null 2>&1; then
        ua_say "FEHLER: $name: git-Sperre $lockf vorhanden und ein git-Prozess läuft – später erneut versuchen"
        return 1
    fi
    mv "$lockf" "$(ua_state_file "$name" "index.lock.$(date +%Y%m%d-%H%M%S)")" || return 1
    ua_say "$name: zurückgebliebene git-Sperre index.lock beiseitegelegt"
}

ua_git_rollback() {
    local name="$1" file target branch phase head from to patch
    file="$(ua_state_file "$name" rollback)"
    target="$(ua_state_get "$file" commit)"
    to="$(ua_state_get "$file" to)"
    branch="$(ua_state_get "$file" branch)"
    phase="$(ua_state_get "$file" phase)"
    if [[ -z "$target" ]]; then
        ua_say "FEHLER: $name: kein Rückweg gespeichert (noch kein Upgrade über update-api)"
        return 1
    fi
    ua_git_probe "$name"
    if [[ -z "$UA_G_HEAD" ]]; then
        ua_say "FEHLER: $name: ${UA_G_REASON:-Repository nicht lesbar}"
        return 1
    fi
    ua_writable "$UA_G_PATH" || return 1
    ua_writable "$(git -C "$UA_G_PATH" rev-parse --absolute-git-dir)" || return 1
    if ! git -C "$UA_G_PATH" cat-file -e "${target}^{commit}" 2>/dev/null; then
        ua_say "FEHLER: $name: Rückweg-Commit $target ist im Repository nicht mehr vorhanden"
        return 1
    fi
    if [[ "$UA_G_BRANCH" != "$branch" ]]; then
        ua_say "FEHLER: $name: Rückweg gilt für Branch '$branch', ausgecheckt ist '$UA_G_BRANCH' – verweigert"
        return 1
    fi
    head="$UA_G_HEAD"
    # Fertig ist der Rückweg nur, wenn er vollständig gelaufen ist – HEAD allein
    # reicht nicht (ein Abbruch kann HEAD stehen lassen und Dateien halb tauschen).
    if [[ "$head" == "$target" && ( "$phase" == "rolled_back" || "$phase" == "restored" ) ]] && (( ! UA_G_DIRTY )); then
        ua_say "$name: steht bereits auf dem Rückweg-Stand $(ua_git_describe "$target")"
        # Ein abgebrochener oder gescheiterter Neustart wird so nachgeholt.
        ua_queue_restart "$name"
        return 0
    fi
    # Folgeschritte gegen den Stand rechnen, von dem zurückgegangen wird.
    from="$head"
    if [[ "$head" == "$target" && -n "$to" ]] && git -C "$UA_G_PATH" cat-file -e "${to}^{commit}" 2>/dev/null; then
        from="$to"
    fi
    ua_git_set_phase "$name" rolling_back || { ua_say "FEHLER: $name: Zustand nicht schreibbar"; return 1; }
    if [[ "$phase" == "started" || "$phase" == "rolling_back" ]]; then
        # Abgebrochener Lauf (Zeitlimit, SIGKILL): hart zurücksetzen. Offene
        # Änderungen werden vorher als Patch gesichert, nichts geht verloren.
        ua_say "$name: letzter Lauf wurde abgebrochen – stelle $(ua_git_describe "$target") vollständig her"
        ua_git_unlock_index "$name" || return 1
        if ! patch="$(ua_git_preserve "$name" "$target")"; then
            ua_say "FEHLER: $name: offene Änderungen nicht sicherbar – Rückweg verweigert"
            return 1
        fi
        [[ -z "$patch" ]] || ua_say "$name: offene Änderungen gesichert in $patch"
        if ! git -C "$UA_G_PATH" reset --hard --quiet "$target" 2>&1; then
            ua_say "FEHLER: $name: git reset fehlgeschlagen"
            return 1
        fi
    else
        if (( UA_G_DIRTY )); then
            ua_say "FEHLER: $name: lokale Änderungen in $UA_G_PATH – Rückweg verweigert"
            return 1
        fi
        ua_say "$name: $(ua_git_describe "$head") → $(ua_git_describe "$target") (Rückweg)"
        if ! git -C "$UA_G_PATH" reset --keep --quiet "$target" 2>&1; then
            ua_say "FEHLER: $name: git reset --keep fehlgeschlagen"
            return 1
        fi
    fi
    if ! ua_git_post "$name" "$from" "$target"; then
        ua_say "FEHLER: $name: Folgeschritt nach dem Rückweg fehlgeschlagen – Code steht auf $(ua_git_describe "$target"), erneuter rollback wiederholt die Folgeschritte"
        return 1
    fi
    ua_queue_restart "$name"
    ua_git_set_phase "$name" rolled_back || true
    ua_say "$name: Rückweg abgeschlossen ($(ua_git_describe "$target"))"
    return 0
}

# ------------------------------------------------------------------------------
# web-Komponenten (statisches Bündel wie HORIZON: DIR + DIR.old)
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

# Erkennt ein verwaltetes Bündel (Marker oder index.html + .version) – nur so
# ein Verzeichnis wird ersetzt oder entfernt.
ua_web_managed() {
    [[ -d "$1" && ! -L "$1" ]] || return 1
    [[ -f "$1/.horizon-install" ]] && return 0
    [[ -f "$1/index.html" && -f "$1/.version" ]]
}

ua_web_probe() {
    local name="$1"
    UA_W_PATH="$(ua_expand_path "$(ua_cfg_get "$name" path)")"
    UA_W_PATH="${UA_W_PATH%/}"
    UA_W_OLD="${UA_W_PATH}.old"
    UA_W_BASE="$(ua_cfg_get "$name" releases)"
    UA_W_BASE="${UA_W_BASE%/}"
    UA_W_ASSET="$(ua_cfg_get "$name" asset)"
    UA_W_VALID=0; UA_W_WARN=""; UA_W_REASON=""
    UA_W_VERSION="?"; UA_W_ROLLBACK="?"
    UA_W_REMOTE="$(ua_state_get "$(ua_state_file "$name" remote)" version)"
    [[ -n "$UA_W_REMOTE" ]] || UA_W_REMOTE="?"
    if [[ -z "$UA_W_PATH" || "$UA_W_PATH" == "$HOME" || "$UA_W_PATH" == "/" ]]; then
        UA_W_REASON="unzulässiger Pfad '${UA_W_PATH}'"
    elif [[ -L "$UA_W_PATH" ]]; then
        UA_W_REASON="$UA_W_PATH ist ein symbolischer Link – wird nicht verwaltet"
    elif [[ ! -e "$UA_W_PATH" ]]; then
        UA_W_REASON="$UA_W_PATH fehlt"
        if ua_web_managed "$UA_W_OLD"; then
            UA_W_REASON+=" (vorheriger Stand liegt in $UA_W_OLD – rollback stellt ihn her)"
        fi
    elif ! ua_web_managed "$UA_W_PATH"; then
        UA_W_REASON="$UA_W_PATH ist kein verwaltetes Bündel (index.html + .version fehlen)"
    fi
    case "$UA_W_BASE" in
        https://*|file://*) ;;
        *) UA_W_REASON="${UA_W_REASON:-releases muss mit https:// oder file:// beginnen}" ;;
    esac
    if [[ -z "$UA_W_ASSET" || "$UA_W_ASSET" == */* ]]; then
        UA_W_REASON="${UA_W_REASON:-asset fehlt oder enthält '/'}"
    fi
    if [[ -e "$UA_W_PATH" ]]; then
        UA_W_VERSION="$(ua_web_version_of "$UA_W_PATH")"
    fi
    if [[ -f "$(ua_state_file "$name" webswap)" ]]; then
        UA_W_WARN+="Rückweg-Tausch wurde abgebrochen – rollback räumt auf"$'\n'
    fi
    UA_W_ROLLBACK="$UA_W_VERSION"
    if ua_web_managed "$UA_W_OLD"; then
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
            # Lokaler Spiegel: <dir>/LATEST enthält den Tag.
            file="${base#file://}/LATEST"
            [[ -f "$file" ]] || { ua_err "$file fehlt"; return 1; }
            IFS= read -r tag <"$file" || true
            ;;
        *)
            command -v curl >/dev/null 2>&1 || { ua_err "curl fehlt"; return 1; }
            if ! final="$(curl -fsSL --proto '=https' --proto-redir '=https' --connect-timeout 20 --max-time 60 \
                    -o /dev/null -w '%{url_effective}' "$base/latest")"; then
                ua_err "neueste Version von $base nicht abrufbar"
                return 1
            fi
            tag="${final##*/}"
            ;;
    esac
    tag="${tag%$'\r'}"
    if [[ ! "$tag" =~ ^v?[0-9][0-9A-Za-z.+-]*$ ]]; then
        ua_err "unbrauchbarer Versions-Tag '$tag' aus $base"
        return 1
    fi
    printf '%s' "$tag"
}

ua_web_refresh() {
    local name="$1" tag
    ua_web_probe "$name"
    case "$UA_W_BASE" in
        https://*|file://*) ;;
        *) ua_err "$name: releases ungültig – übersprungen"; return 0 ;;
    esac
    if ! tag="$(ua_web_latest "$UA_W_BASE")"; then
        ua_set_last_error "$name" "Abgleich mit $UA_W_BASE fehlgeschlagen"
        return 1
    fi
    printf 'version=%s\ntime=%s\n' "$tag" "$(date +%s)" | ua_write_atomic "$(ua_state_file "$name" remote)" || return 1
    ua_set_last_error "$name" ""
}

ua_fetch() {
    local url="$1" dst="$2"
    command -v curl >/dev/null 2>&1 || { ua_say "FEHLER: curl fehlt"; return 1; }
    curl -fsSL --proto '=https,file' --proto-redir '=https' --connect-timeout 20 --max-time 600 \
        -o "$dst" "$url"
}

ua_sha256() {
    if command -v sha256sum >/dev/null 2>&1; then
        sha256sum "$1" | cut -d' ' -f1
    else
        shasum -a 256 "$1" | cut -d' ' -f1
    fi
}

# Weist Archive mit absoluten Pfaden, '..', symbolischen Links oder
# Sonderdateien zurück (nur reguläre Dateien und Verzeichnisse).
ua_zip_safe() {
    local entry
    while IFS= read -r entry; do
        case "$entry" in
            /*|..|../*|*/../*|*/..) return 1 ;;
        esac
    done < <(unzip -Z1 "$1" 2>/dev/null)
    # Langformat: erstes Zeichen der Rechte ist der Typ (- Datei, d Verzeichnis).
    while IFS= read -r entry; do
        case "$entry" in
            -*|d*) ;;
            [a-z][r-][w-][x-]*) return 1 ;;
        esac
    done < <(unzip -Z "$1" 2>/dev/null)
    return 0
}

# Nach dem Entpacken: nur reguläre Dateien und Verzeichnisse.
ua_tree_plain() {
    [[ -z "$(find "$1" \( ! -type f ! -type d \) -print 2>/dev/null | head -n 1)" ]]
}

ua_web_upgrade() {
    local name="$1" tag url zip sum expected actual payload parent stale trash
    ua_web_probe "$name"
    if (( ! UA_W_VALID )); then
        ua_say "FEHLER: $name: ${UA_W_REASON:-ungültig}"
        return 1
    fi
    command -v unzip >/dev/null 2>&1 || { ua_say "FEHLER: $name: unzip fehlt"; return 1; }
    parent="$(dirname "$UA_W_PATH")"
    ua_writable "$parent" || return 1
    ua_web_recover "$name" || return 1
    if [[ -e "$UA_W_OLD" ]] && ! ua_web_managed "$UA_W_OLD"; then
        ua_say "FEHLER: $name: $UA_W_OLD existiert, ist aber kein verwaltetes Bündel – verweigert"
        return 1
    fi
    if [[ -n "$_UA_STAGE" && -d "$_UA_STAGE" ]]; then rm -rf "$_UA_STAGE"; fi
    _UA_STAGE=""
    for stale in "$parent"/."$(basename "$UA_W_PATH")".katana-stage.*; do
        [[ -d "$stale" ]] && rm -rf "$stale"
    done
    ua_say "$name: Abgleich mit $UA_W_BASE"
    ua_web_refresh "$name" || { ua_say "FEHLER: $name: Abgleich fehlgeschlagen"; return 1; }
    tag="$(ua_state_get "$(ua_state_file "$name" remote)" version)"
    if [[ "$tag" == "$UA_W_VERSION" ]]; then
        ua_say "$name: bereits aktuell ($tag)"
        return 0
    fi
    _UA_STAGE="$(mktemp -d "$parent/.$(basename "$UA_W_PATH").katana-stage.XXXXXX")" || return 1
    zip="$_UA_STAGE/$UA_W_ASSET"; sum="$_UA_STAGE/$UA_W_ASSET.sha256"; payload="$_UA_STAGE/payload"
    url="$UA_W_BASE/download/$tag/$UA_W_ASSET"
    ua_say "$name: lade $url"
    if ! ua_fetch "$url" "$zip" || [[ ! -s "$zip" ]]; then
        ua_say "FEHLER: $name: Download fehlgeschlagen"
        return 1
    fi
    if ! ua_fetch "$url.sha256" "$sum"; then
        ua_say "FEHLER: $name: Prüfsumme $url.sha256 nicht abrufbar – unverifiziertes Bündel wird nicht installiert"
        return 1
    fi
    expected="$(head -n 1 "$sum" | cut -d' ' -f1 | tr 'A-F' 'a-f')"
    actual="$(ua_sha256 "$zip")"
    if [[ ! "$expected" =~ ^[0-9a-f]{64}$ || "$expected" != "$actual" ]]; then
        ua_say "FEHLER: $name: SHA-256 stimmt nicht (erwartet ${expected:-?}, erhalten $actual)"
        return 1
    fi
    if ! unzip -tqq "$zip" >/dev/null 2>&1 || ! ua_zip_safe "$zip"; then
        ua_say "FEHLER: $name: Archiv beschädigt oder mit unzulässigen Pfaden"
        return 1
    fi
    mkdir -p "$payload"
    if ! unzip -qq "$zip" -d "$payload" || ! ua_tree_plain "$payload" || [[ ! -f "$payload/index.html" ]]; then
        ua_say "FEHLER: $name: Entpacken fehlgeschlagen, unzulässige Einträge oder index.html fehlt"
        return 1
    fi
    if [[ ! -f "$payload/.version" ]]; then
        printf '%s\n' "$tag" >"$payload/.version"
    fi
    rm -f "$payload/.horizon-install"
    printf 'managed by KATANA update-api\n' >"$payload/.horizon-install"
    ua_say "$name: $UA_W_VERSION → $tag"
    trash=""
    if [[ -e "$UA_W_OLD" ]]; then
        trash="$_UA_STAGE/previous-old"
        mv "$UA_W_OLD" "$trash" || { ua_say "FEHLER: $name: $UA_W_OLD nicht verschiebbar"; return 1; }
    fi
    if ! mv "$UA_W_PATH" "$UA_W_OLD"; then
        [[ -n "$trash" ]] && mv "$trash" "$UA_W_OLD"
        ua_say "FEHLER: $name: Austausch fehlgeschlagen, nichts verändert"
        return 1
    fi
    if ! mv "$payload" "$UA_W_PATH"; then
        mv "$UA_W_OLD" "$UA_W_PATH" || true
        [[ -n "$trash" ]] && mv "$trash" "$UA_W_OLD"
        ua_say "FEHLER: $name: Austausch fehlgeschlagen, vorheriger Stand wiederhergestellt"
        return 1
    fi
    rm -rf "$_UA_STAGE"; _UA_STAGE=""
    ua_queue_restart "$name"
    ua_say "$name: aktualisiert auf $tag (vorheriger Stand in $UA_W_OLD)"
    return 0
}

# Ein Rückweg-Tausch schreibt vorher ein Journal (<name>.webswap). Bricht er ab,
# stellt der nächste Lauf aus Journal und Verzeichnislage einen eindeutigen
# Zustand her: Tausch vollenden oder zurücknehmen.
ua_web_recover() {
    local name="$1" quiet="${2:-}" journal swap bundle
    UA_W_RECOVERED=""
    journal="$(ua_state_file "$name" webswap)"
    [[ -f "$journal" ]] || return 0
    swap="$(ua_state_get "$journal" swap)"
    case "$swap" in
        "$(dirname "$UA_W_PATH")/.$(basename "$UA_W_PATH").katana-swap."*) ;;
        *) ua_say "FEHLER: $name: Journal $journal nennt einen fremden Pfad – von Hand prüfen"; return 1 ;;
    esac
    bundle="$swap/bundle"
    if [[ -d "$bundle" && ! -L "$bundle" ]]; then
        if [[ -e "$UA_W_PATH" && ! -e "$UA_W_OLD" ]]; then
            mv "$bundle" "$UA_W_OLD" || return 1
            UA_W_RECOVERED="finished"
            [[ -n "$quiet" ]] || ua_say "$name: abgebrochenen Rückweg vollendet"
        elif [[ ! -e "$UA_W_PATH" ]]; then
            mv "$bundle" "$UA_W_PATH" || return 1
            [[ -n "$quiet" ]] || ua_say "$name: abgebrochenen Rückweg zurückgenommen"
        else
            ua_say "FEHLER: $name: $bundle, $UA_W_PATH und $UA_W_OLD existieren – Lage uneindeutig, von Hand prüfen"
            return 1
        fi
    fi
    rmdir "$swap" 2>/dev/null || true
    rm -f "$journal"
    ua_web_probe "$name"
}

ua_web_rollback() {
    local name="$1" swap parent from_v to_v
    ua_web_probe "$name"
    parent="$(dirname "$UA_W_PATH")"
    ua_writable "$parent" || return 1
    ua_web_recover "$name" || return 1
    if [[ "$UA_W_RECOVERED" == "finished" ]]; then
        # Der abgebrochene Rückweg ist jetzt vollständig – kein zweiter Tausch.
        ua_say "$name: Rückweg abgeschlossen ($(ua_web_version_of "$UA_W_PATH"))"
        ua_queue_restart "$name"
        return 0
    fi
    if ! ua_web_managed "$UA_W_OLD"; then
        ua_say "FEHLER: $name: kein vorheriger Stand ($UA_W_OLD fehlt)"
        return 1
    fi
    if [[ -L "$UA_W_PATH" ]] || { [[ -e "$UA_W_PATH" ]] && ! ua_web_managed "$UA_W_PATH"; }; then
        ua_say "FEHLER: $name: $UA_W_PATH ist kein verwaltetes Bündel – verweigert"
        return 1
    fi
    if [[ ! -e "$UA_W_PATH" ]]; then
        # Austausch eines Upgrades wurde zwischen den beiden Umbenennungen abgebrochen.
        mv "$UA_W_OLD" "$UA_W_PATH" || return 1
        ua_say "$name: unterbrochenen Austausch zurückgenommen ($(ua_web_version_of "$UA_W_PATH"))"
        ua_queue_restart "$name"
        return 0
    fi
    swap="$(mktemp -d "$parent/.$(basename "$UA_W_PATH").katana-swap.XXXXXX")" || return 1
    if ! printf 'swap=%s\n' "$swap" | ua_write_atomic "$(ua_state_file "$name" webswap)"; then
        rmdir "$swap"
        ua_say "FEHLER: $name: Journal nicht schreibbar – nichts verändert"
        return 1
    fi
    from_v="$UA_W_VERSION"; to_v="$UA_W_ROLLBACK"
    ua_say "$name: $from_v → $to_v (Rückweg)"
    mv "$UA_W_PATH" "$swap/bundle" || { ua_web_recover "$name" quiet; return 1; }
    if ! mv "$UA_W_OLD" "$UA_W_PATH"; then
        ua_web_recover "$name" quiet || true
        ua_say "FEHLER: $name: Rückweg fehlgeschlagen, nichts verändert"
        return 1
    fi
    ua_web_recover "$name" quiet || return 1
    ua_queue_restart "$name"
    ua_say "$name: Rückweg abgeschlossen ($to_v, der ersetzte Stand $from_v liegt in $UA_W_OLD)"
    return 0
}

# ------------------------------------------------------------------------------
# Dispatcher je Typ
# ------------------------------------------------------------------------------
ua_type() { ua_cfg_get "$1" type; }

ua_entry_json() {
    case "$(ua_type "$1")" in
        git_repo) ua_git_json "$1" ;;
        web)      ua_web_json "$1" ;;
        *) printf '{"configured_type":%s,"is_valid":false,"warnings":[%s]}' \
               "$(ua_json_str "$(ua_type "$1")")" "$(ua_json_str "unbekannter Typ")" ;;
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
        # Zu groß für den Vertrag: ohne Commit-Listen erneut (Anzahl bleibt).
        UA_MAX_COMMITS=0
        out="$(ua_status_build)"
        if (( $(printf '%s' "$out" | wc -c) > UA_MAX_JSON )); then
            ua_err "Statusausgabe größer als 1 MiB – zu viele Komponenten in update.conf?"
            return 1
        fi
    fi
    printf '%s\n' "$out"
}

# Setzt UA_SKIP_REASON, wenn die Komponente nicht aktualisierbar ist.
ua_valid_for_upgrade() {
    UA_SKIP_REASON=""
    case "$(ua_type "$1")" in
        git_repo)
            ua_git_probe "$1"
            (( UA_G_VALID )) && return 0
            UA_SKIP_REASON="${UA_G_REASON:-ungültig}"
            ;;
        web)
            ua_web_probe "$1"
            (( UA_W_VALID )) && return 0
            UA_SKIP_REASON="${UA_W_REASON:-ungültig}"
            ;;
        *) UA_SKIP_REASON="unbekannter Typ" ;;
    esac
    return 1
}

# Ein einziger systemctl-Aufruf reiht alle Neustarts ein, bevor einer davon
# greift: ein Neustart von klipper zieht FLUXRAKER mit (PartOf) und damit
# diesen Prozess. Deshalb ist das der letzte Schritt, ohne Warten (--no-block).
ua_restart_services() {
    local svcs
    [[ -n "$_UA_RESTART" ]] || return 0
    if ! command -v systemctl >/dev/null 2>&1; then
        ua_say "HINWEIS: kein systemctl – Dienste von Hand neu starten: $_UA_RESTART"
        return 0
    fi
    local svc first="" last=""
    # klipper (zieht FLUXRAKER per PartOf mit) und FLUXRAKER selbst zuletzt:
    # systemctl reiht die Aufträge nacheinander ein.
    for svc in $_UA_RESTART; do
        case "$svc" in
            klipper|klipper.service|fluxraker|fluxraker@*) last+="$svc " ;;
            *) first+="$svc " ;;
        esac
    done
    # shellcheck disable=SC2206  # Dienstnamen sind durch Leerzeichen getrennt
    svcs=($first $last)
    ua_say "Dienste neu starten (ohne Warten): $_UA_RESTART"
    if systemctl --no-ask-password --no-block restart "${svcs[@]}" 2>/dev/null; then
        return 0
    fi
    if command -v sudo >/dev/null 2>&1 && sudo -n systemctl --no-block restart "${svcs[@]}" 2>/dev/null; then
        return 0
    fi
    ua_say "FEHLER: Dienste nicht neu startbar (polkit-Regel oder sudo ohne Passwort fehlt) – von Hand: sudo systemctl restart $_UA_RESTART"
    return 1
}

# ------------------------------------------------------------------------------
# Unterbefehle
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
        # KATANA zuletzt: es aktualisiert die Dateien, aus denen dieser Lauf stammt.
        for name in $(ua_components); do
            [[ "$name" == "katana" ]] || list+="$name "
        done
        if ua_known katana; then list+="katana"; fi
    fi
    for name in $list; do
        if [[ -z "$only" ]] && ! ua_valid_for_upgrade "$name"; then
            ua_say "$name: übersprungen ($UA_SKIP_REASON)"
            continue
        fi
        done_any=1
        case "$(ua_type "$name")" in
            git_repo) ua_git_upgrade "$name" || rc=1 ;;
            web)      ua_web_upgrade "$name" || rc=1 ;;
            *) ua_say "FEHLER: $name: unbekannter Typ"; rc=1 ;;
        esac
    done
    (( done_any )) || ua_say "keine aktualisierbare Komponente gefunden"
    ua_restart_services || rc=1
    if (( rc == 0 )); then
        ua_say "upgrade: fertig"
    else
        ua_say "upgrade: mit Fehlern beendet – Rückweg je Komponente: katanaos.sh update-api rollback -- NAME"
    fi
    return "$rc"
}

ua_cmd_rollback() {
    local name="$1" rc=0
    ua_lock || return 1
    case "$(ua_type "$name")" in
        git_repo) ua_git_rollback "$name" || rc=1 ;;
        web)      ua_web_rollback "$name" || rc=1 ;;
        *) ua_say "FEHLER: $name: unbekannter Typ"; rc=1 ;;
    esac
    ua_restart_services || rc=1
    if (( rc == 0 )); then ua_say "rollback: fertig"; else ua_say "rollback: fehlgeschlagen"; fi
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
        *) ua_err "unbekannter Unterbefehl '$sub'"; ua_usage; return 2 ;;
    esac
    if [[ $# -gt 0 ]]; then
        if [[ "$1" != "--" || $# -ne 2 ]]; then
            ua_err "Aufruf: $sub [-- NAME] (der Name steht hinter --)"
            return 2
        fi
        name="$2"
        if ! ua_valid_name "$name"; then
            ua_err "ungültiger Komponentenname '$name'"
            return 2
        fi
    fi
    case "$sub" in
        contract|status)
            if [[ -n "$name" ]]; then ua_err "$sub nimmt keinen Namen"; return 2; fi
            ;;
        rollback)
            if [[ -z "$name" ]]; then ua_err "rollback braucht einen Namen: rollback -- NAME"; return 2; fi
            ;;
    esac
    if [[ "$sub" == "contract" ]]; then
        printf '%s\n' "$UA_CONTRACT"
        return 0
    fi

    ua_load_defaults
    ua_load_conf
    if [[ -n "$name" ]] && ! ua_known "$name"; then
        ua_err "unbekannte Komponente '$name' (bekannt: $(ua_components))"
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

# Die ganze Datei ist gelesen, bevor ua_main läuft – ein Upgrade von KATANA
# selbst kann den laufenden Prozess deshalb nicht mitten im Text treffen.
if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
    { ua_main "$@"; exit $?; }
fi
