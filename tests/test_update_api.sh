#!/usr/bin/env bash
# ==============================================================================
# KATANA update-api – Vertragstests (fluxraker-update/1)
# ------------------------------------------------------------------------------
# Läuft vollständig in einem Temp-Verzeichnis: Attrappen-Repos (bare + Klon),
# ein Attrappen-Release-Spiegel (file://), gestubbte systemctl/sudo/pip.
# Kein Netz: GIT_ALLOW_PROTOCOL=file, Releases nur über file://.
# Aufgerufen wird wie durch FLUXRAKER: env -i mit PATH, HOME, LANG, ohne stdin.
#
# Exit 0 = alles grün, Exit 1 = Fehler gefunden.
# ==============================================================================
set -uo pipefail

SRC_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
GREEN=$'\033[0;32m'; RED=$'\033[0;31m'; NC=$'\033[0m'
PASS=0; FAIL=0
pass() { printf '  %s[PASS]%s %s\n' "$GREEN" "$NC" "$1"; PASS=$((PASS + 1)); }
fail() { printf '  %s[FAIL]%s %s\n' "$RED" "$NC" "$1"; FAIL=$((FAIL + 1)); }
section() { printf '\n=== %s ===\n' "$1"; }

for tool in git python3 unzip zip curl; do
    if ! command -v "$tool" >/dev/null 2>&1; then
        echo "SKIP: $tool fehlt"
        exit 0
    fi
done

T="$(mktemp -d "${TMPDIR:-/tmp}/katana-update-api.XXXXXX")" || { echo "mktemp fehlgeschlagen" >&2; exit 1; }
T="$(cd "$T" && pwd -P)" || exit 1
case "$T" in
    */katana-update-api.*) ;;
    *) echo "unerwartetes Temp-Verzeichnis '$T' – Abbruch" >&2; exit 1 ;;
esac
trap 'chmod -R u+w "$T" 2>/dev/null; rm -rf "$T"' EXIT
H="$T/home"; UP="$T/upstream"; WK="$T/work"; REL="$T/releases"; BIN="$T/bin"
mkdir -p "$H/.config/katana" "$UP" "$WK" "$REL" "$BIN"

export GIT_AUTHOR_NAME="Test" GIT_AUTHOR_EMAIL="test@example.invalid"
export GIT_COMMITTER_NAME="Test" GIT_COMMITTER_EMAIL="test@example.invalid"
export GIT_CONFIG_NOSYSTEM=1 GIT_ALLOW_PROTOCOL=file
export HOME="$H"
g() { git -c init.defaultBranch=main -c advice.detachedHead=false "$@"; }

# --- Stubs --------------------------------------------------------------------
cat >"$BIN/systemctl" <<EOF
#!/bin/sh
echo "\$*" >> "$T/systemctl.log"
exit \$(cat "$T/systemctl.rc" 2>/dev/null || echo 0)
EOF
cat >"$BIN/sudo" <<EOF
#!/bin/sh
echo "\$*" >> "$T/sudo.log"
exit 1
EOF
chmod +x "$BIN/systemctl" "$BIN/sudo"

# --- Attrappen ---------------------------------------------------------------
# new_upstream NAME: bare Repo + Arbeitsklon mit erstem Commit
new_upstream() {
    local name="$1"
    g init -q --bare "$UP/$name.git"
    g clone -q "$UP/$name.git" "$WK/$name" 2>/dev/null
    echo "erste Fassung" >"$WK/$name/README"
    g -C "$WK/$name" add -A
    g -C "$WK/$name" commit -q -m "Erster Stand"
    g -C "$WK/$name" tag v1.0.0
    g -C "$WK/$name" push -q --tags origin main
}
# push_commit NAME DATEI INHALT NACHRICHT
push_commit() {
    mkdir -p "$(dirname "$WK/$1/$2")"
    printf '%s\n' "$3" >"$WK/$1/$2"
    g -C "$WK/$1" add -A
    g -C "$WK/$1" commit -q -m "$4"
    g -C "$WK/$1" push -q origin main
}
head_of() { git -C "$1" rev-parse HEAD; }

# Klipper: Engine-Layout klipper_repo + Symlink, virtualenv mit Attrappen-pip
new_upstream klipper
push_commit klipper scripts/klippy-requirements.txt "greenlet==3.0.3" "Abhängigkeiten"
g clone -q "$UP/klipper.git" "$H/klipper_repo"
ln -s "$H/klipper_repo" "$H/klipper"
mkdir -p "$H/klippy-env/bin"
cat >"$H/klippy-env/bin/pip" <<EOF
#!/bin/sh
echo "\$*" >> "$T/pip.log"
exit 0
EOF
chmod +x "$H/klippy-env/bin/pip"

new_upstream fluxraker
g clone -q "$UP/fluxraker.git" "$H/FLUXRAKER"

# KATANA selbst: Kopie der beiden Dateien, die update-api braucht
new_upstream katana
mkdir -p "$WK/katana/modules/system"
cp "$SRC_ROOT/katanaos.sh" "$WK/katana/katanaos.sh"
cp "$SRC_ROOT/modules/system/update_api.sh" "$WK/katana/modules/system/update_api.sh"
g -C "$WK/katana" add -A
g -C "$WK/katana" commit -q -m "KATANA mit update-api"
g -C "$WK/katana" push -q origin main
g clone -q "$UP/katana.git" "$H/KATANA"

# HORIZON: Release-Spiegel mit zwei Ständen
make_release() {
    local tag="$1" d="$T/bundle-$1"
    mkdir -p "$d" "$REL/download/$tag"
    echo "<html>$tag</html>" >"$d/index.html"
    echo "$tag" >"$d/.version"
    (cd "$d" && zip -q -r "$REL/download/$tag/horizon.zip" index.html .version)
    (cd "$REL/download/$tag" && shasum -a 256 horizon.zip >horizon.zip.sha256)
}
make_release v0.1.0
make_release v0.2.0
echo v0.1.0 >"$REL/LATEST"
mkdir -p "$H/horizon"
cp "$T/bundle-v0.1.0/index.html" "$T/bundle-v0.1.0/.version" "$H/horizon/"

write_conf() {
    cat >"$H/.config/katana/update.conf" <<EOF
# Testkonfiguration
[horizon]
releases = file://$REL

$1
EOF
}
write_conf ""

# --- Aufruf wie durch FLUXRAKER ----------------------------------------------
OUT="$T/out"; ERR="$T/err"; RC=0
api() {
    env -i PATH="$BIN:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin" HOME="$H" LANG=C.UTF-8 \
        FLUXRAKER_UPDATE_CONTRACT=fluxraker-update/1 GIT_ALLOW_PROTOCOL=file GIT_CONFIG_NOSYSTEM=1 \
        "$H/KATANA/katanaos.sh" update-api "$@" </dev/null >"$OUT" 2>"$ERR"
    RC=$?
}
# js AUSDRUCK – wertet AUSDRUCK auf dem JSON in $OUT aus (d = Dokument, v = version_info)
js() {
    python3 -c 'import json,sys
d=json.load(open(sys.argv[1])); v=d["version_info"]
r=eval(sys.argv[2]); print(json.dumps(r) if not isinstance(r,str) else r)' "$OUT" "$1" 2>>"$T/py.err"
}
expect_rc() { if [[ "$RC" == "$1" ]]; then pass "$2 (Exit $RC)"; else fail "$2: Exit $RC, erwartet $1 – stderr: $(tail -3 "$ERR" | tr '\n' ' ')"; fi; }
expect_eq() { if [[ "$1" == "$2" ]]; then pass "$3"; else fail "$3: '$1' ≠ '$2'"; fi; }
expect_grep() { if grep -q -- "$1" "$2"; then pass "$3"; else fail "$3: '$1' nicht in $(basename "$2")"; fi; }
json_only() { if python3 -c 'import json,sys; json.load(open(sys.argv[1]))' "$OUT" 2>/dev/null; then pass "$1: stdout ist reines JSON"; else fail "$1: stdout ist kein reines JSON: $(head -c 200 "$OUT")"; fi; }

# ==============================================================================
section "Vertrag und Aufrufprüfung"
api contract
expect_rc 0 "contract"
expect_eq "$(head -n 1 "$OUT")" "fluxraker-update/1" "contract: erste Zeile"

for bad in "status -- klipper" "rollback" "upgrade klipper" "upgrade -- ../x" "upgrade -- -rf" \
           "refresh -- a/b" "upgrade -- gibtsnicht" "frobnicate" "upgrade -- klipper extra"; do
    # shellcheck disable=SC2086
    api $bad
    expect_rc 2 "Aufruf falsch: '$bad'"
done
api
expect_rc 2 "ohne Unterbefehl"

# ==============================================================================
section "status – ohne Netzabruf, read-only"
api status
expect_rc 0 "status"
json_only "status"
expect_eq "$(js 'sorted(v.keys())')" '["fluxraker", "horizon", "katana", "klipper"]' "status: vier Komponenten"
expect_eq "$(js 'v["klipper"]["current_hash"]')" "$(head_of "$H/klipper")" "status: klipper current_hash"
expect_eq "$(js 'v["klipper"]["configured_type"]')" "git_repo" "status: klipper Typ"
expect_eq "$(js 'v["klipper"]["engine"]')" "klipper" "status: Engine klipper"
expect_eq "$(js 'v["klipper"]["is_dirty"]')" "false" "status: klipper sauber"
expect_eq "$(js 'v["klipper"]["is_valid"]')" "true" "status: klipper gültig"
expect_eq "$(js 'v["klipper"]["commits_behind_count"]')" "0" "status: klipper 0 Commits zurück"
expect_eq "$(js 'v["fluxraker"]["is_valid"]')" "false" "status: fluxraker ohne Bauschritt ungültig"
expect_grep "kein Bauschritt" "$OUT" "status: fluxraker nennt den Grund"
expect_eq "$(js 'v["horizon"]["configured_type"]')" "web" "status: horizon Typ web"
expect_eq "$(js 'v["horizon"]["version"]')" "v0.1.0" "status: horizon Version"

push_commit klipper klippy/a.py "neu" $'Fix "Zitat" mit \\Backslash, Tab\tund Ümläut'
push_commit klipper scripts/klippy-requirements.txt "greenlet==3.1.0" "Abhängigkeit erhöht"
api status
expect_eq "$(js 'v["klipper"]["commits_behind_count"]')" "0" "status holt nichts aus dem Netz"

chmod -R a-w "$H/klipper_repo"
api status
expect_rc 0 "status auf schreibgeschütztem Repository"
json_only "status read-only"
chmod -R u+w "$H/klipper_repo"
expect_eq "$(git -C "$H/klipper_repo" status --porcelain)" "" "status verändert das Repository nicht"

# ==============================================================================
section "refresh"
api refresh -- klipper
expect_rc 0 "refresh -- klipper"
json_only "refresh"
expect_eq "$(js 'v["klipper"]["commits_behind_count"]')" "2" "refresh: 2 Commits zurück"
expect_eq "$(js 'v["klipper"]["remote_hash"]')" "$(git -C "$UP/klipper.git" rev-parse main)" "refresh: remote_hash"
expect_eq "$(js 'v["klipper"]["commits_behind"][1]["subject"]')" $'Fix "Zitat" mit \\Backslash, Tab\tund Ümläut' "refresh: Commit-Betreff sauber kodiert"

push_commit katana NOTES "neu" "KATANA-Notiz"
api refresh -- klipper
expect_eq "$(js 'v["katana"]["commits_behind_count"]')" "0" "refresh -- klipper lässt katana unberührt"

g -C "$H/FLUXRAKER" remote set-url origin "file://user:geheim@$UP/fluxraker.git" 2>/dev/null || true
api status
if grep -q "geheim" "$OUT"; then fail "Zugangsdaten in remote_url sichtbar"; else pass "Zugangsdaten aus remote_url entfernt"; fi
g -C "$H/FLUXRAKER" remote set-url origin "$UP/fluxraker.git"

g -C "$H/FLUXRAKER" remote set-url origin "$T/gibt-es-nicht.git"
api refresh -- fluxraker
expect_rc 1 "refresh: Abgleichfehler meldet keinen Erfolg"
expect_grep "Abgleich" "$ERR" "refresh: Fehler auf stderr benannt"
g -C "$H/FLUXRAKER" remote set-url origin "$UP/fluxraker.git"
api refresh -- fluxraker
expect_rc 0 "refresh nach behobenem Fehler"

# ==============================================================================
section "upgrade / rollback – git"
OLD_K="$(head_of "$H/klipper")"
: >"$T/pip.log"; : >"$T/systemctl.log"
api upgrade -- klipper
expect_rc 0 "upgrade -- klipper"
expect_eq "$(head_of "$H/klipper")" "$(git -C "$UP/klipper.git" rev-parse main)" "upgrade: HEAD = Upstream"
expect_grep "klippy-requirements.txt" "$T/pip.log" "upgrade: pip bei geänderten Abhängigkeiten"
expect_grep "restart klipper" "$T/systemctl.log" "upgrade: Dienst klipper neu gestartet"
expect_grep "no-block" "$T/systemctl.log" "upgrade: Neustart ohne Warten"
expect_grep "Rückweg gesichert" "$OUT" "upgrade: Fortschritt auf stdout"
api status
expect_eq "$(js 'v["klipper"]["rollback_version"]')" "$(git -C "$H/klipper" describe --always --tags --long "$OLD_K")" "status: rollback_version = vorheriger Stand"
expect_eq "$(js 'v["klipper"]["commits_behind_count"]')" "0" "status: nach upgrade aktuell"

: >"$T/pip.log"; : >"$T/systemctl.log"
api rollback -- klipper
expect_rc 0 "rollback -- klipper"
expect_eq "$(head_of "$H/klipper")" "$OLD_K" "rollback: HEAD = vorheriger Stand"
expect_grep "klippy-requirements.txt" "$T/pip.log" "rollback: Abhängigkeiten zurückgesetzt"
expect_grep "restart klipper" "$T/systemctl.log" "rollback: Dienst neu gestartet"
api rollback -- klipper
expect_rc 0 "rollback zweimal: nichts zu tun"
expect_grep "bereits" "$OUT" "rollback zweimal: meldet es"

echo "lokal" >>"$H/klipper/README"
api upgrade -- klipper
expect_rc 1 "upgrade verweigert bei lokalen Änderungen"
expect_eq "$(head_of "$H/klipper")" "$OLD_K" "lokale Änderungen: HEAD unverändert"
git -C "$H/klipper" checkout -q -- README

g -C "$H/klipper" commit -q --allow-empty -m "lokaler Commit"
LOCAL_K="$(head_of "$H/klipper")"
api upgrade -- klipper
expect_rc 1 "upgrade verweigert ohne Fast-Forward"
expect_eq "$(head_of "$H/klipper")" "$LOCAL_K" "kein Fast-Forward: HEAD unverändert"
git -C "$H/klipper" reset -q --hard "$OLD_K"

echo 1 >"$T/systemctl.rc"
api upgrade -- klipper
expect_rc 1 "Neustart nicht möglich: Exit 1"
expect_grep "nicht neu startbar" "$OUT" "Neustart nicht möglich: benannt"
expect_grep "systemctl --no-block restart klipper" "$T/sudo.log" "Neustart: sudo -n als zweiter Weg"
rm -f "$T/systemctl.rc"
api rollback -- klipper
expect_rc 0 "rollback nach fehlgeschlagenem Neustart"

# ==============================================================================
section "Bauschritt, automatischer Rückweg, Abbruch"
push_commit fluxraker src/main.rs "fn main() {}" "FLUXRAKER neu"
OLD_F="$(head_of "$H/FLUXRAKER")"
api upgrade -- fluxraker
expect_rc 1 "fluxraker ohne Bauschritt: Upgrade gesperrt"
expect_eq "$(head_of "$H/FLUXRAKER")" "$OLD_F" "fluxraker ohne Bauschritt: unverändert"

# Bau scheitert nur auf dem neuen Stand (src/main.rs gibt es erst dort): der
# automatische Rückweg muss den alten Stand wieder bauen.
write_conf "[fluxraker]
build = if [ -f src/main.rs ]; then exit 3; fi; echo alt-gebaut >> $T/build.log
service = fluxraker@pi"
: >"$T/systemctl.log"; : >"$T/build.log"
api upgrade -- fluxraker
expect_rc 1 "Bauschritt schlägt fehl: Exit 1"
expect_eq "$(head_of "$H/FLUXRAKER")" "$OLD_F" "Bauschritt schlägt fehl: automatisch zurück"
expect_grep "alt-gebaut" "$T/build.log" "automatischer Rückweg baut den alten Stand"
expect_grep "vorheriger Stand wiederhergestellt" "$OUT" "automatischer Rückweg gemeldet"
if [[ -s "$T/systemctl.log" ]]; then fail "nach automatischem Rückweg kein Neustart"; else pass "nach automatischem Rückweg kein Neustart"; fi

write_conf "[fluxraker]
build = echo gebaut >> $T/build.log
service = fluxraker@pi"
api upgrade -- fluxraker
expect_rc 0 "Bauschritt erfolgreich"
expect_grep "gebaut" "$T/build.log" "Bauschritt ausgeführt"
expect_grep "restart fluxraker@pi" "$T/systemctl.log" "Dienst aus update.conf neu gestartet"
api rollback -- fluxraker
expect_rc 0 "rollback -- fluxraker"
expect_eq "$(head_of "$H/FLUXRAKER")" "$OLD_F" "rollback fluxraker"

# Abbruch mitten im Upgrade (wie FLUXRAKERs SIGKILL nach Zeitlimit)
write_conf "[fluxraker]
build = kill -KILL \$(readlink $H/.local/state/katana/update/lock)
service = fluxraker@pi"
{ api upgrade -- fluxraker; } 2>/dev/null   # unterdrückt die „Killed“-Meldung der Shell
expect_eq "$RC" "137" "Abbruch durch SIGKILL simuliert"
if [[ -L "$H/.local/state/katana/update/lock" ]]; then pass "Abbruch hinterlässt Sperre"; else fail "Abbruch hinterlässt Sperre"; fi
write_conf "[fluxraker]
build = true"
api rollback -- fluxraker
expect_rc 0 "rollback nach Abbruch (verwaiste Sperre, Phase started)"
expect_eq "$(head_of "$H/FLUXRAKER")" "$OLD_F" "rollback nach Abbruch: vorheriger Stand"
expect_grep "verwaiste Sperre" "$ERR" "verwaiste Sperre gemeldet"

# Belegt: Sperre eines lebenden Prozesses
SD="$H/.local/state/katana/update"
ln -s $$ "$SD/lock"
api upgrade -- fluxraker
expect_rc 1 "belegt: zweiter Lauf verweigert"
expect_grep "belegt" "$ERR" "belegt: gemeldet"
if [[ "$(readlink "$SD/lock")" == "$$" ]]; then pass "belegt: fremde Sperre bleibt unangetastet"; else fail "belegt: fremde Sperre entfernt"; fi
rm -f "$SD/lock"
# Verwaiste Sperre, aber ein anderer Lauf räumt gerade auf: nicht anfassen
sh -c 'exit 0' & DEAD=$!; wait "$DEAD"
ln -s "$DEAD" "$SD/lock"; ln -s $$ "$SD/lock.reclaim"
api upgrade -- fluxraker
expect_rc 1 "Aufräum-Mutex belegt: verweigert"
if [[ -L "$SD/lock" ]]; then pass "Aufräum-Mutex belegt: Sperre nicht entfernt"; else fail "Aufräum-Mutex belegt: Sperre entfernt"; fi
rm -f "$SD/lock" "$SD/lock.reclaim"

# Rückweg wurde selbst abgebrochen: HEAD steht schon auf dem Ziel, Folgeschritte
# fehlen noch. Ein erneuter rollback muss sie nachholen, nicht „bereits“ melden.
write_conf "[fluxraker]
build = echo nachgeholt >> $T/build.log
service = fluxraker@pi"
api upgrade -- fluxraker
expect_rc 0 "Vorbereitung: upgrade fluxraker"
NEW_F="$(head_of "$H/FLUXRAKER")"
expect_eq "$NEW_F" "$(git -C "$UP/fluxraker.git" rev-parse main)" "Vorbereitung: fluxraker auf neuem Stand"
git -C "$H/FLUXRAKER" reset -q --hard "$OLD_F"
sed -i.bak 's/^phase=.*/phase=rolling_back/' "$SD/fluxraker.rollback" && rm -f "$SD/fluxraker.rollback.bak"
: >"$T/build.log"; : >"$T/systemctl.log"
api rollback -- fluxraker
expect_rc 0 "abgebrochener Rückweg wird vollendet"
expect_grep "nachgeholt" "$T/build.log" "abgebrochener Rückweg: Bauschritt nachgeholt"
expect_grep "restart fluxraker@pi" "$T/systemctl.log" "abgebrochener Rückweg: Dienst neu gestartet"
api rollback -- fluxraker
expect_grep "bereits" "$OUT" "danach: bereits auf dem Rückweg-Stand"

# Abgebrochenes Upgrade mit später gemachten Änderungen: Patch statt Verlust
api upgrade -- fluxraker
sed -i.bak 's/^phase=.*/phase=started/' "$SD/fluxraker.rollback" && rm -f "$SD/fluxraker.rollback.bak"
echo "nach dem Abbruch von Hand" >>"$H/FLUXRAKER/README"
echo "gestagt" >>"$H/FLUXRAKER/src/main.rs"; git -C "$H/FLUXRAKER" add src/main.rs
api rollback -- fluxraker
expect_rc 0 "Abbruch + lokale Änderung: rollback"
expect_eq "$(head_of "$H/FLUXRAKER")" "$OLD_F" "Abbruch + lokale Änderung: vorheriger Stand"
SAVED="$(find "$SD" -maxdepth 1 -type d -name 'fluxraker.offen-*' | head -n 1)"
if [[ -n "$SAVED" ]] && grep -q "nach dem Abbruch von Hand" "$SAVED/worktree.patch"; then pass "ungestagte Änderung gesichert"; else fail "ungestagte Änderung nicht gesichert"; fi
if [[ -n "$SAVED" ]] && grep -q "gestagt" "$SAVED/staged.patch"; then pass "gestagte Änderung getrennt gesichert"; else fail "gestagte Änderung nicht gesichert"; fi
rm -rf "$SAVED"

# Abbruch, danach unversionierte Datei an einem Pfad, den der Zielstand versioniert
git -C "$WK/fluxraker" rm -q README && g -C "$WK/fluxraker" commit -q -m "README entfernt" && g -C "$WK/fluxraker" push -q origin main
api upgrade -- fluxraker
expect_rc 0 "Vorbereitung: upgrade ohne README"
sed -i.bak 's/^phase=.*/phase=started/' "$SD/fluxraker.rollback" && rm -f "$SD/fluxraker.rollback.bak"
echo "eigene Notiz" >"$H/FLUXRAKER/README"
api rollback -- fluxraker
expect_rc 0 "kollidierende unversionierte Datei: rollback"
SAVED="$(find "$SD" -maxdepth 1 -type d -name 'fluxraker.offen-*' | head -n 1)"
if [[ -n "$SAVED" ]] && grep -q "eigene Notiz" "$SAVED/untracked/README" 2>/dev/null; then pass "kollidierende unversionierte Datei gesichert"; else fail "kollidierende unversionierte Datei nicht gesichert"; fi
# Junge index.lock (laufende git-Operation) wird nicht angetastet
api upgrade -- fluxraker
sed -i.bak 's/^phase=.*/phase=started/' "$SD/fluxraker.rollback" && rm -f "$SD/fluxraker.rollback.bak"
: >"$H/FLUXRAKER/.git/index.lock"
api rollback -- fluxraker
expect_rc 1 "junge index.lock: rollback wartet"
if [[ -e "$H/FLUXRAKER/.git/index.lock" ]]; then pass "junge index.lock bleibt liegen"; else fail "junge index.lock entfernt"; fi
touch -t 202001010000 "$H/FLUXRAKER/.git/index.lock"
if command -v pgrep >/dev/null 2>&1 && ! pgrep -x git >/dev/null 2>&1; then
    api rollback -- fluxraker
    expect_rc 0 "alte index.lock: beiseitegelegt, rollback läuft"
    expect_eq "$(head_of "$H/FLUXRAKER")" "$OLD_F" "alte index.lock: vorheriger Stand"
    if find "$SD" -name 'fluxraker.index.lock.*' | grep -q .; then pass "index.lock aufbewahrt statt gelöscht"; else fail "index.lock nicht aufbewahrt"; fi
else
    # Ohne pgrep lässt sich nicht ausschließen, dass git läuft: verweigern.
    api rollback -- fluxraker
    expect_rc 1 "alte index.lock ohne pgrep: verweigert"
    expect_grep "pgrep" "$OUT" "alte index.lock ohne pgrep: Grund genannt"
    rm -f "$H/FLUXRAKER/.git/index.lock"
    api rollback -- fluxraker
    expect_rc 0 "nach Entfernen von Hand: rollback läuft"
fi

# ==============================================================================
section "web (HORIZON)"
echo v0.2.0 >"$REL/LATEST"
api refresh -- horizon
expect_rc 0 "refresh -- horizon"
expect_eq "$(js 'v["horizon"]["remote_version"]')" "v0.2.0" "refresh: remote_version"
api upgrade -- horizon
expect_rc 0 "upgrade -- horizon"
expect_eq "$(cat "$H/horizon/.version")" "v0.2.0" "upgrade: neues Bündel aktiv"
expect_eq "$(cat "$H/horizon.old/.version")" "v0.1.0" "upgrade: alter Stand in horizon.old"
api status
expect_eq "$(js 'v["horizon"]["rollback_version"]')" "v0.1.0" "status: horizon rollback_version"
api rollback -- horizon
expect_rc 0 "rollback -- horizon"
expect_eq "$(cat "$H/horizon/.version")" "v0.1.0" "rollback: alter Stand aktiv"

echo "0000000000000000000000000000000000000000000000000000000000000000  horizon.zip" >"$REL/download/v0.2.0/horizon.zip.sha256"
api upgrade -- horizon
expect_rc 1 "falsche Prüfsumme: verweigert"
expect_eq "$(cat "$H/horizon/.version")" "v0.1.0" "falsche Prüfsumme: nichts verändert"
(cd "$REL/download/v0.2.0" && shasum -a 256 horizon.zip >horizon.zip.sha256)

# Archiv mit symbolischem Link wird abgelehnt
mkdir -p "$T/bundle-evil" "$REL/download/v0.3.0"
echo "<html>evil</html>" >"$T/bundle-evil/index.html"; echo v0.3.0 >"$T/bundle-evil/.version"
ln -s "$T/opfer" "$T/bundle-evil/.horizon-install"
(cd "$T/bundle-evil" && zip -q -y -r "$REL/download/v0.3.0/horizon.zip" index.html .version .horizon-install)
(cd "$REL/download/v0.3.0" && shasum -a 256 horizon.zip >horizon.zip.sha256)
echo v0.3.0 >"$REL/LATEST"
api upgrade -- horizon
expect_rc 1 "Archiv mit Symlink: verweigert"
if [[ -e "$T/opfer" ]]; then fail "Archiv mit Symlink: Datei außerhalb geschrieben"; else pass "Archiv mit Symlink: nichts außerhalb geschrieben"; fi
expect_eq "$(cat "$H/horizon/.version")" "v0.1.0" "Archiv mit Symlink: Bündel unverändert"
echo v0.2.0 >"$REL/LATEST"

# Rückweg-Tausch abgebrochen nach dem zweiten Umbenennen (Journal vorhanden)
api upgrade -- horizon
expect_rc 0 "Vorbereitung: horizon v0.2.0"
SW="$(mktemp -d "$H/.horizon.katana-swap.XXXXXX")"
mv "$H/horizon" "$SW/bundle"; mv "$H/horizon.old" "$H/horizon"
printf 'swap=%s\n' "$SW" >"$H/.local/state/katana/update/horizon.webswap"
api status
expect_grep "abgebrochen" "$OUT" "status meldet abgebrochenen Tausch"
api rollback -- horizon
expect_rc 0 "rollback nach abgebrochenem Rückweg-Tausch"
expect_grep "vollendet" "$OUT" "abgebrochener Tausch wird vollendet"
expect_eq "$(cat "$H/horizon/.version")" "v0.1.0" "vollendeter Rückweg: v0.1.0 aktiv (kein zweiter Tausch)"
expect_eq "$(cat "$H/horizon.old/.version")" "v0.2.0" "vollendeter Rückweg: v0.2.0 in .old"

# Austausch zwischen den beiden Umbenennungen abgebrochen
mv "$H/horizon" "$H/horizon.old.tmp"; rm -rf "$H/horizon.old"; mv "$H/horizon.old.tmp" "$H/horizon.old"
api rollback -- horizon
expect_rc 0 "rollback nach unterbrochenem Austausch"
expect_eq "$(cat "$H/horizon/.version")" "v0.1.0" "unterbrochener Austausch: Bündel wieder da"

# ==============================================================================
section "upgrade ohne Namen, KATANA aktualisiert sich selbst"
printf '\n# neue Zeile aus dem Upstream\n' >>"$WK/katana/modules/system/update_api.sh"
g -C "$WK/katana" commit -q -am "update-api geändert"
g -C "$WK/katana" push -q origin main
write_conf "[fluxraker]
enabled = no"
api upgrade
expect_rc 0 "upgrade (alle)"
expect_eq "$(head_of "$H/klipper")" "$(git -C "$UP/klipper.git" rev-parse main)" "alle: klipper aktuell"
expect_eq "$(head_of "$H/KATANA")" "$(git -C "$UP/katana.git" rev-parse main)" "alle: KATANA aktuell (Selbst-Update)"
expect_eq "$(cat "$H/horizon/.version")" "v0.2.0" "alle: horizon aktuell"
LAST="$(grep "aktualisiert auf" "$OUT" | tail -n 1)"
if [[ "$LAST" == katana:* ]]; then pass "KATANA wird als letzte Komponente aktualisiert"; else fail "KATANA nicht zuletzt: $LAST"; fi
api status
json_only "status nach Selbst-Update"
expect_eq "$(js '"fluxraker" in v')" "false" "enabled = no blendet aus"
api rollback -- katana
expect_rc 0 "rollback -- katana"

# ==============================================================================
section "Kalico"
mkdir -p "$UP/KalicoCrew"
g clone -q --bare "$UP/klipper.git" "$UP/KalicoCrew/kalico.git"
g clone -q "$UP/KalicoCrew/kalico.git" "$H/kalico_repo"
rm "$H/klipper"; ln -s "$H/kalico_repo" "$H/klipper"
api status
expect_eq "$(js 'v["klipper"]["engine"]')" "kalico" "Kalico als Engine erkannt"
expect_eq "$(js 'v["klipper"]["owner"]')" "KalicoCrew" "Kalico: owner aus remote_url"

# ==============================================================================
echo ""
echo "Ergebnis: $PASS bestanden, $FAIL fehlgeschlagen"
[[ "$FAIL" -eq 0 ]]
