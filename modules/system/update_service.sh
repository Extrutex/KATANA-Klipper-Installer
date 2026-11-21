#!/usr/bin/env bash
# ==============================================================================
# KATANA update-service – update-api als eigener systemd-Dienst
# ------------------------------------------------------------------------------
# FLUXRAKER läuft gehärtet (ProtectHome=read-only, NoNewPrivileges) und darf
# selbst nichts schreiben. refresh/upgrade/rollback laufen deshalb in der
# Vorlage katana-update@.service; FLUXRAKER startet sie über eine enge
# polkit-Regel und liest Fortschritt und Ergebnis aus dem Statusverzeichnis.
#
#   katanaos.sh update-service install [--user NAME] [--yes] [--dry-run]
#   katanaos.sh update-service uninstall [--yes] [--dry-run]
#   katanaos.sh update-service check
#   update_service.sh run INSTANZ          (nur ExecStart der Unit)
#
# Instanz: refresh | upgrade | refresh-NAME | upgrade-NAME | rollback-NAME
# NAME wie im Vertrag fluxraker-update/1: [A-Za-z0-9][A-Za-z0-9_.-]{0,63}.
#
# Exit-Codes: 0 ok · 1 Schritt fehlgeschlagen · 2 Aufruf falsch · 3 --yes fehlt.
# Bei "run" ist der Exit-Code der von update-api (bzw. 2 bei falscher Instanz).
# Beschreibung, Statusformat und Grenzen: docs/UPDATE_SERVICE.md.
#
# Diese Datei wird ausgeführt, nicht vom Menü-Lader eingebunden.
# ==============================================================================
set -euo pipefail

readonly US_SCHEMA="katana-update-service/1"
readonly US_MARKER="katana-update-service/1 – installed by"
readonly US_UNIT_NAME="katana-update@.service"
readonly US_RULES_NAME="50-katana-update.rules"
readonly US_KEEP_LOGS=20
# Höchstens so viel Protokoll je Lauf (Rest wird verworfen, der Lauf geht weiter).
readonly US_MAX_LOG_BYTES=$((8 * 1024 * 1024))
readonly US_INSTANCE_RE='^((refresh|upgrade)(-[A-Za-z0-9][A-Za-z0-9_.-]{0,63})?|rollback-[A-Za-z0-9][A-Za-z0-9_.-]{0,63})$'

US_SELF_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
US_KATANA_ROOT="$(cd "$US_SELF_DIR/../.." && pwd -P)"
US_STATE_BASE="${KATANA_UPDATE_STATE_DIR:-${HOME:-/nonexistent}/.local/state/katana/update}"
US_DIR="$US_STATE_BASE/service"
# Nur für Tests: Präfix vor /etc (z. B. ein Temp-Verzeichnis).
US_ROOT="${KATANA_UPDATE_SERVICE_ROOT:-}"
US_UNIT_PATH="$US_ROOT/etc/systemd/system/$US_UNIT_NAME"
US_RULES_PATH="$US_ROOT/etc/polkit-1/rules.d/$US_RULES_NAME"

us_say() { printf '%s\n' "$*"; }
us_err() { printf 'update-service: %s\n' "$*" >&2; }
us_usage() {
    cat >&2 <<'EOF'
Aufruf: katanaos.sh update-service <unterbefehl>

  install [--user NAME] [--yes] [--dry-run]
                 Unit katana-update@.service und polkit-Regel einrichten.
                 NAME = Benutzer, unter dem FLUXRAKER und der Update-Dienst laufen
                 (Vorgabe: der aufrufende Benutzer).
  uninstall [--yes] [--dry-run]
                 beides wieder entfernen (nur von KATANA angelegte Dateien)
  check          prüfen, ob beides eingerichtet ist (Exit 0) oder nicht (Exit 1)

Exit-Codes: 0 ok | 1 Schritt fehlgeschlagen | 2 Aufruf falsch | 3 --yes fehlt
EOF
}

# ------------------------------------------------------------------------------
# Instanzname
# ------------------------------------------------------------------------------
US_ACTION=""
US_NAME=""
# Zerlegt $1 in US_ACTION/US_NAME. Alles außerhalb des Musters ist ungültig –
# auch systemd-Escapes wie "\x2d", Schrägstriche oder Leerzeichen.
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
# Statusverzeichnis
# ------------------------------------------------------------------------------
# Prüft ein Verzeichnis der Kette: kein Symlink, Besitz dieser Benutzer oder
# root, nicht für Gruppe/andere beschreibbar – außer root-eigen mit Sticky-Bit
# (wie /tmp). So kann niemand sonst einen Teil des Pfads austauschen.
# Numerische UID des Besitzers (bei Links: des Links selbst). stat ist zwischen
# GNU und BSD verschieden, ls -ldn ist überall gleich; die Pfade sind unsere.
us_owner() {
    # shellcheck disable=SC2012
    ls -ldn "$1" | awk '{print $3}'
}

us_dir_safe() {
    local d="$1" owner
    if [[ -L "$d" ]]; then
        # Nur root-eigene Links der Systempfade (macOS: /var -> private/var),
        # nie für Status- und Zustandsverzeichnis selbst.
        if [[ "$d" != "$US_DIR" && "$d" != "$US_STATE_BASE" && "$(us_owner "$d")" == "0" ]]; then
            return 0
        fi
        us_err "$d ist ein symbolischer Link – abgebrochen"
        return 1
    fi
    [[ -e "$d" ]] || return 0
    if [[ ! -d "$d" ]]; then
        us_err "$d ist kein Verzeichnis – abgebrochen"
        return 1
    fi
    owner="$(us_owner "$d")"
    if [[ "$owner" != "$(id -u)" && "$owner" != "0" ]]; then
        us_err "$d gehört einem anderen Benutzer – abgebrochen"
        return 1
    fi
    if [[ -n "$(find "$d" -maxdepth 0 \( -perm -0020 -o -perm -0002 \) 2>/dev/null)" ]]; then
        if [[ "$owner" != "0" || -z "$(find "$d" -maxdepth 0 -perm -1000 2>/dev/null)" ]]; then
            us_err "$d ist für Gruppe/andere beschreibbar – abgebrochen"
            return 1
        fi
    fi
}

# Legt $US_DIR (0700, eigener Besitz, kein Symlink) an. FLUXRAKER prüft dasselbe
# beim Lesen; ein fremdes oder umgebogenes Verzeichnis wird nie benutzt.
us_prepare_dir() {
    local d
    (umask 077 && mkdir -p "$US_DIR") || { us_err "$US_DIR nicht anlegbar"; return 1; }
    # Die ganze Kette bis HOME (bzw. /) prüfen, nicht nur das letzte Glied.
    d="$US_DIR"
    while [[ -n "$d" && "$d" != "/" && "$d" != "$HOME" ]]; do
        us_dir_safe "$d" || return 1
        d="${d%/*}"
    done
    if [[ ! -O "$US_DIR" ]]; then
        us_err "$US_DIR gehört nicht diesem Benutzer – abgebrochen"
        return 1
    fi
    chmod 0700 "$US_DIR"
}

# Schreibt stdin atomar nach $US_DIR/$1 (mktemp + rename: ein dort liegender
# Symlink wird ersetzt, nie verfolgt).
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

# Entfernt alte Protokolle; die neuesten US_KEEP_LOGS bleiben.
us_prune_logs() {
    local f n=0
    # Namen sind von uns erzeugt (run.<32 hex>.<6 Zeichen>), ohne Leerzeichen.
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
# run – ExecStart der Unit
# ------------------------------------------------------------------------------
US_INSTANCE=""
US_INV=""
US_STARTED=0
US_LOG_NAME=""
_US_CHILD=""
_US_CANCELLED=0
_US_FINAL=0     # 1, sobald der Endstatus geschrieben ist

# Endet "run" unerwartet (Fehler unter set -e o. Ä.), nachdem "running"
# geschrieben ist, bleibt kein ewiges "running" stehen.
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
        us_err "Aufruf: run INSTANZ"
        return 2
    fi
    US_INSTANCE="$1"
    if ! us_parse_instance "$US_INSTANCE"; then
        us_err "ungültige Instanz '$(printf '%s' "$US_INSTANCE" | LC_ALL=C tr -cd 'A-Za-z0-9_.@\\-' | cut -c1-80)' – erlaubt: refresh|upgrade[-NAME], rollback-NAME"
        return 2
    fi
    if [[ -z "${HOME:-}" || ! -d "$HOME" ]]; then
        us_err "HOME fehlt – die Unit setzt es über User="
        return 1
    fi
    us_prepare_dir || return 1

    US_INV="${INVOCATION_ID:-}"
    [[ "$US_INV" =~ ^[0-9a-f]{32}$ ]] || US_INV="$(us_new_id)"
    US_STARTED="$(date +%s)"
    local log
    log="$(umask 077 && mktemp "$US_DIR/run.$US_INV.XXXXXX")" || { us_err "Protokoll nicht anlegbar"; return 1; }
    US_LOG_NAME="${log##*/}"
    us_status_json running null null false | us_write_atomic "$US_INSTANCE.json" \
        || { us_err "Status nicht schreibbar"; return 1; }
    trap us_on_exit EXIT
    us_say "katana-update: $US_INSTANCE gestartet (Protokoll $log)"

    # Wie der Vertrag: leere Umgebung bis auf PATH/HOME/LANG, kein stdin.
    local -a envv=(PATH="${PATH:-/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin}"
                   HOME="$HOME" LANG=C.UTF-8 FLUXRAKER_UPDATE_CONTRACT=fluxraker-update/1)
    [[ -n "${KATANA_UPDATE_CONF:-}" ]] && envv+=(KATANA_UPDATE_CONF="$KATANA_UPDATE_CONF")
    [[ -n "${KATANA_UPDATE_STATE_DIR:-}" ]] && envv+=(KATANA_UPDATE_STATE_DIR="$KATANA_UPDATE_STATE_DIR")
    local -a args=("$US_ACTION")
    [[ -n "$US_NAME" ]] && args+=(-- "$US_NAME")

    # Das Protokoll wird genau einmal geöffnet (fd 3, eben per mktemp angelegt)
    # und nie wieder über den Pfad; ein Begrenzer (fd 4) lässt höchstens
    # US_MAX_LOG_BYTES durch und liest danach weiter, damit update-api nie an
    # einer vollen Pipe hängt oder per SIGPIPE abbricht.
    exec 3>>"$log"
    exec 4> >(LC_ALL=C awk -v max="$US_MAX_LOG_BYTES" '
        { n += length($0) + 1
          if (n <= max) { print; fflush() }
          else if (!cut) { print "katana-update: Protokoll gekürzt (mehr als " max " Bytes)"; fflush(); cut = 1 } }' >&3)
    local limiter=$!

    trap us_on_signal TERM INT HUP
    if [[ "$US_ACTION" == "refresh" ]]; then
        # refresh schreibt den Stand als JSON nach stdout; der Aufrufer liest
        # ihn danach mit "status". Ins Protokoll gehören nur die Meldungen.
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
        # wait kehrt bei einem gefangenen Signal mit >128 zurück, das Kind läuft
        # dann evtl. noch – erst aufhören, wenn es wirklich beendet ist.
        if kill -0 "$_US_CHILD" 2>/dev/null; then
            continue
        fi
        break
    done
    _US_CHILD=""
    trap - TERM INT HUP
    # Begrenzer schließen und auf seine letzten Zeilen warten (bash 3.2 kann
    # eine Prozess-Substitution nicht per wait abwarten), höchstens 10 s.
    # Nach einem Abbruch können Enkel (ohne systemd) die Pipe noch offen halten:
    # dann nur kurz warten und den Begrenzer beenden.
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
        printf 'katana-update: abgebrochen (Dienst gestoppt)\n' >&3
    fi
    exec 3>&-
    if us_status_json "$state" "$rc" "$(date +%s)" "$cancelled" | us_write_atomic "$US_INSTANCE.json"; then
        _US_FINAL=1
    else
        us_err "Endstatus nicht schreibbar"
    fi
    us_prune_logs || true
    us_say "katana-update: $US_INSTANCE beendet, Exit $rc"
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
                    us_err "--user braucht einen Namen (nur bei install)"
                    return 2
                fi
                US_USER="$2"
                shift 2
                ;;
            --yes|-y) US_YES=1; shift ;;
            --dry-run) US_DRY=1; shift ;;
            *) us_err "unbekannte Option '$1'"; us_usage; return 2 ;;
        esac
    done
}

# Prüft Werkzeuge und Versionen. polkit < 0.106 kennt keine JavaScript-Regeln;
# die alten .pkla-Dateien können nicht nach Unit-Namen unterscheiden – dann
# lieber gar keine Regel als eine zu weite.
us_check_platform() {
    local v
    if ! command -v systemctl >/dev/null 2>&1; then
        us_err "kein systemctl – der Update-Dienst braucht systemd"
        return 1
    fi
    v="$(systemctl --version 2>/dev/null | head -n 1 | awk '{print $2}')"
    if [[ ! "$v" =~ ^[0-9]+$ ]] || (( v < 236 )); then
        us_err "systemd ${v:-?} ist zu alt (nötig: 236 für CollectMode und polkit-Details unit/verb)"
        return 1
    fi
    if ! command -v pkaction >/dev/null 2>&1; then
        us_err "polkit fehlt (pkaction nicht gefunden) – sudo apt install polkitd pkexec"
        return 1
    fi
    v="$(pkaction --version 2>/dev/null | awk '{print $NF}')"
    local major="${v%%.*}" minor="${v#*.}"
    minor="${minor%%.*}"
    if [[ ! "$major" =~ ^[0-9]+$ ]]; then
        us_err "polkit-Version '$v' nicht lesbar"
        return 1
    fi
    if (( major == 0 )) && [[ "$minor" =~ ^[0-9]+$ ]] && (( minor < 106 )); then
        us_err "polkit $v kennt keine JavaScript-Regeln (nötig: 0.106 oder neuer, z. B. Debian bookworm)"
        return 1
    fi
}

# Werte, die in Unit und Regel landen, müssen harmlos sein: keine Leerzeichen,
# keine Anführungszeichen, kein % (systemd-Spezifizierer).
us_check_values() {
    if [[ ! "$US_USER" =~ ^[a-z_][a-z0-9_-]{0,31}$ ]]; then
        us_err "ungültiger Benutzername '$US_USER'"
        return 2
    fi
    if [[ "$US_USER" == "root" ]]; then
        us_err "nicht als root: der Update-Dienst läuft als der Benutzer von FLUXRAKER"
        return 2
    fi
    if ! id -u "$US_USER" >/dev/null 2>&1; then
        us_err "Benutzer '$US_USER' gibt es nicht"
        return 2
    fi
    US_GROUP="$(id -gn "$US_USER")"
    if [[ ! "$US_GROUP" =~ ^[a-z_][a-z0-9_-]{0,31}$ ]]; then
        us_err "ungültiger Gruppenname '$US_GROUP'"
        return 2
    fi
    if [[ ! "$US_KATANA_ROOT" =~ ^/[A-Za-z0-9_./-]+$ || "$US_KATANA_ROOT" == *..* ]]; then
        us_err "KATANA-Pfad '$US_KATANA_ROOT' enthält Zeichen, die in einer Unit nicht sicher sind"
        return 1
    fi
    # Die Unit führt Dateien aus diesem Verzeichnis aus: niemand außer dem
    # Besitzer darf dort schreiben.
    local p
    for p in "$US_KATANA_ROOT" "$US_KATANA_ROOT/modules" "$US_KATANA_ROOT/modules/system" \
             "$US_SELF_DIR/update_service.sh" "$US_SELF_DIR/update_api.sh"; do
        if [[ -n "$(find "$p" -maxdepth 0 -perm -0002 2>/dev/null)" || -n "$(find "$p" -maxdepth 0 -perm -0020 2>/dev/null)" ]]; then
            us_err "$p ist für Gruppe/andere beschreibbar – erst korrigieren: chmod go-w $p"
            return 1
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

# Gehört die Datei uns? Fremde Dateien gleichen Namens werden nie ersetzt
# oder entfernt.
us_ours() {
    [[ -f "$1" && ! -L "$1" ]] && grep -qF "$US_MARKER" "$1"
}

US_TPL_UNIT=""
US_TPL_RULES=""
us_templates() {
    US_TPL_UNIT="$US_KATANA_ROOT/configs/templates/services/katana-update@.service.template"
    US_TPL_RULES="$US_KATANA_ROOT/configs/templates/polkit/katana-update.rules.template"
    if [[ ! -f "$US_TPL_UNIT" || ! -f "$US_TPL_RULES" ]]; then
        us_err "Vorlagen fehlen unter $US_KATANA_ROOT/configs/templates"
        return 1
    fi
}

us_install_file() {
    local content="$1" dst="$2" tmp
    if [[ -e "$dst" || -L "$dst" ]] && ! us_ours "$dst"; then
        us_err "$dst gibt es schon und stammt nicht von KATANA – nicht überschrieben"
        return 1
    fi
    tmp="$(mktemp "${TMPDIR:-/tmp}/katana-update-service.XXXXXX")" || return 1
    printf '%s' "$content" >"$tmp"
    if ! us_as_root mkdir -p "${dst%/*}" || ! us_as_root install -m 0644 "$tmp" "$dst"; then
        rm -f "$tmp"
        us_err "$dst nicht schreibbar"
        return 1
    fi
    rm -f "$tmp"
    us_say "geschrieben: $dst"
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
    rules="$(us_render "$US_TPL_RULES")" || return 1
    if (( US_DRY )); then
        us_say "Plan (nichts wird geändert):"
        us_say "  $US_UNIT_PATH   (Unit-Vorlage, User=$US_USER)"
        us_say "  $US_RULES_PATH   (polkit: nur $US_USER, nur start/stop von katana-update@…)"
        us_say "  systemctl daemon-reload"
        us_say "--- $US_UNIT_PATH"
        printf '%s\n' "$unit"
        us_say "--- $US_RULES_PATH"
        printf '%s\n' "$rules"
        return 0
    fi
    if (( ! US_YES )); then
        us_err "richtet systemd-Unit und polkit-Regel ein – erst ansehen mit --dry-run, dann mit --yes"
        return 3
    fi
    us_install_file "$unit" "$US_UNIT_PATH" || return 1
    us_install_file "$rules" "$US_RULES_PATH" || return 1
    if ! us_as_root systemctl daemon-reload; then
        us_err "systemctl daemon-reload fehlgeschlagen"
        return 1
    fi
    us_say "Update-Dienst eingerichtet für Benutzer $US_USER."
    us_say "FLUXRAKER: [update_manager] mode = \"service\" (Vorgabe), siehe docs/UPDATE_SERVICE.md"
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
                us_err "$f stammt nicht von KATANA – bleibt"
                return 1
            fi
            found=1
        fi
    done
    if (( ! found )); then
        us_say "Update-Dienst ist nicht eingerichtet – nichts zu tun."
        return 0
    fi
    local active=""
    if command -v systemctl >/dev/null 2>&1; then
        active="$(us_active_jobs || true)"
    fi
    if (( US_DRY )); then
        us_say "Plan (nichts wird geändert):"
        [[ -e "$US_UNIT_PATH" ]] && us_say "  entfernen: $US_UNIT_PATH"
        [[ -e "$US_RULES_PATH" ]] && us_say "  entfernen: $US_RULES_PATH"
        us_say "  systemctl daemon-reload"
        [[ -n "$active" ]] && us_say "  ABBRUCH, solange ein Lauf aktiv ist: $active"
        return 0
    fi
    if [[ -n "$active" ]]; then
        us_err "ein Update-Lauf ist aktiv ($active) – erst abwarten, dann erneut"
        return 1
    fi
    if (( ! US_YES )); then
        us_err "entfernt systemd-Unit und polkit-Regel – erst ansehen mit --dry-run, dann mit --yes"
        return 3
    fi
    # Erst die Regel (dann kann niemand mehr starten), dann die Unit.
    for f in "$US_RULES_PATH" "$US_UNIT_PATH"; do
        if [[ -e "$f" ]]; then
            us_as_root rm -f "$f" || { us_err "$f nicht entfernbar"; return 1; }
            us_say "entfernt: $f"
        fi
    done
    if command -v systemctl >/dev/null 2>&1; then
        us_as_root systemctl daemon-reload || { us_err "systemctl daemon-reload fehlgeschlagen"; return 1; }
    fi
    us_say "Update-Dienst entfernt. FLUXRAKER kann jetzt nur noch den Stand lesen."
}

us_check() {
    if [[ $# -gt 0 ]]; then
        us_err "check nimmt keine Optionen"
        return 2
    fi
    local ok=1
    if us_ours "$US_UNIT_PATH"; then
        us_say "Unit:   $US_UNIT_PATH (von KATANA)"
        if ! grep -qF "update_service.sh run %i" "$US_UNIT_PATH" \
           || ! grep -qF "$US_KATANA_ROOT/modules/system/" "$US_UNIT_PATH"; then
            us_say "        zeigt auf ein anderes KATANA-Verzeichnis – neu einrichten: katanaos.sh update-service install --yes"
            ok=0
        fi
    else
        us_say "Unit:   fehlt ($US_UNIT_PATH)"
        ok=0
    fi
    if us_ours "$US_RULES_PATH"; then
        us_say "polkit: $US_RULES_PATH (von KATANA)"
    else
        us_say "polkit: fehlt ($US_RULES_PATH)"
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
        *) us_err "unbekannter Unterbefehl '$sub'"; us_usage; return 2 ;;
    esac
}

# Die ganze Datei ist gelesen, bevor us_main läuft – ein Upgrade von KATANA
# selbst (mitten in "run") kann den laufenden Prozess nicht im Text treffen.
if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
    { us_main "$@"; exit $?; }
fi
