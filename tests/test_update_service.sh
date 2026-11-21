#!/usr/bin/env bash
# ==============================================================================
# KATANA update-service – Tests (Unit katana-update@.service, polkit-Regel, run)
# ------------------------------------------------------------------------------
# Läuft vollständig in einem Temp-Verzeichnis. Kein echtes systemctl, kein
# echtes sudo, kein polkit, kein Netz: alles Attrappen unter $T/bin, /etc liegt
# unter $T/root (KATANA_UPDATE_SERVICE_ROOT). update-api ist eine Attrappe.
# Die polkit-Regel wird mit node gegen eine nachgebaute polkit-API geprüft
# (ohne node: dieser Teil wird übersprungen und gemeldet).
#
# Exit 0 = alles grün, Exit 1 = Fehler gefunden.
# ==============================================================================
set -uo pipefail

SRC_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
GREEN=$'\033[0;32m'; RED=$'\033[0;31m'; YEL=$'\033[0;33m'; NC=$'\033[0m'
PASS=0; FAIL=0
pass() { printf '  %s[PASS]%s %s\n' "$GREEN" "$NC" "$1"; PASS=$((PASS + 1)); }
fail() { printf '  %s[FAIL]%s %s\n' "$RED" "$NC" "$1"; FAIL=$((FAIL + 1)); }
skip() { printf '  %s[SKIP]%s %s\n' "$YEL" "$NC" "$1"; }
section() { printf '\n=== %s ===\n' "$1"; }

if ! command -v python3 >/dev/null 2>&1; then
    echo "SKIP: python3 fehlt"
    exit 0
fi

T="$(mktemp -d "${TMPDIR:-/tmp}/katana-update-service.XXXXXX")" || { echo "mktemp fehlgeschlagen" >&2; exit 1; }
T="$(cd "$T" && pwd -P)" || exit 1
case "$T" in
    */katana-update-service.*) ;;
    *) echo "unerwartetes Temp-Verzeichnis '$T' – Abbruch" >&2; exit 1 ;;
esac
trap 'chmod -R u+w "$T" 2>/dev/null; rm -rf "$T"' EXIT
chmod 0755 "$T"

# KATANA-Kopie: nur, was der Dienst braucht; update-api ist eine Attrappe.
K="$T/katana"
mkdir -p "$K/modules/system" "$K/configs/templates/services" "$K/configs/templates/polkit"
cp "$SRC_ROOT/katanaos.sh" "$K/katanaos.sh"
cp "$SRC_ROOT/modules/system/update_service.sh" "$K/modules/system/"
cp "$SRC_ROOT/configs/templates/services/katana-update@.service.template" "$K/configs/templates/services/"
cp "$SRC_ROOT/configs/templates/polkit/katana-update.rules.template" "$K/configs/templates/polkit/"
cat >"$K/modules/system/update_api.sh" <<EOF
#!/usr/bin/env bash
# Attrappe von update-api: protokolliert den Aufruf und die Umgebung.
printf '%s\n' "\$*" >>"$T/api.calls"
env | sort >"$T/api.env"
case "\${1:-}" in
    refresh) echo '{"version_info": {}}'; echo "refresh: abgeglichen" >&2 ;;
    upgrade) echo "upgrade \${3:-alles}: Schritt 1"; echo "warnung auf stderr" >&2
             if [[ -f "$T/api.sleep" ]]; then sleep "\$(cat "$T/api.sleep")"; fi
             echo "upgrade: fertig" ;;
    rollback) echo "rollback \$3: zurück"; echo "rollback: fertig" ;;
esac
exit "\$(cat "$T/api.rc" 2>/dev/null || echo 0)"
EOF
chmod -R go-w "$K"

H="$T/home"; BIN="$T/bin"; ROOT="$T/root"
mkdir -p "$H" "$BIN" "$ROOT/etc/systemd/system" "$ROOT/etc/polkit-1/rules.d"
STATE="$H/.local/state/katana/update/service"

cat >"$BIN/systemctl" <<EOF
#!/bin/sh
echo "\$*" >> "$T/systemctl.log"
case "\$1" in
    --version) echo "systemd \$(cat "$T/systemd.version" 2>/dev/null || echo 252) (Attrappe)"; exit 0 ;;
    list-units) cat "$T/active.units" 2>/dev/null; exit 0 ;;
esac
exit 0
EOF
cat >"$BIN/sudo" <<EOF
#!/bin/sh
echo "\$*" >> "$T/sudo.log"
[ "\$1" = "-n" ] && shift
exec "\$@"
EOF
cat >"$BIN/pkaction" <<EOF
#!/bin/sh
[ "\$1" = "--version" ] && echo "pkaction version \$(cat "$T/polkit.version" 2>/dev/null || echo 122)"
EOF
chmod +x "$BIN/systemctl" "$BIN/sudo" "$BIN/pkaction"

OUT="$T/out"; ERR="$T/err"; RC=0
# Aufruf wie die Unit: leere Umgebung, HOME des Dienstbenutzers, kein stdin.
svc() {
    env -i PATH="$BIN:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin" HOME="$H" LANG=C.UTF-8 \
        KATANA_UPDATE_SERVICE_ROOT="$ROOT" ${INV:+INVOCATION_ID="$INV"} \
        bash "$K/katanaos.sh" update-service "$@" </dev/null >"$OUT" 2>"$ERR"
    RC=$?
}
run() {
    env -i PATH="$BIN:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin" HOME="$H" LANG=C.UTF-8 \
        ${INV:+INVOCATION_ID="$INV"} \
        bash "$K/modules/system/update_service.sh" run "$@" </dev/null >"$OUT" 2>"$ERR"
    RC=$?
}
expect_rc() { if [[ "$RC" == "$1" ]]; then pass "$2"; else fail "$2 (Exit $RC statt $1; $(head -c 300 "$ERR"))"; fi; }
expect_eq() { if [[ "$1" == "$2" ]]; then pass "$3"; else fail "$3 ('$1' statt '$2')"; fi; }
expect_grep() { if grep -qF -- "$1" "$2" 2>/dev/null; then pass "$3"; else fail "$3 ('$1' fehlt in ${2##*/})"; fi; }
expect_no_grep() { if grep -qF -- "$1" "$2" 2>/dev/null; then fail "$3 ('$1' in ${2##*/})"; else pass "$3"; fi; }
# jget DATEI AUSDRUCK – wertet AUSDRUCK auf dem JSON (d) aus
jget() { python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); print(json.dumps(eval(sys.argv[2])))' "$1" "$2" 2>/dev/null; }

# ------------------------------------------------------------------------------
section "run: Instanznamen"
for bad in "" "status" "contract" "rollback" "upgrade-" "upgrade--rf" "upgrade-.x" \
           "upgrade-a/b" "upgrade-a b" 'upgrade-x\x2dy' "upgrade-k;id" "Upgrade-klipper" \
           "upgrade-$(printf 'a%.0s' {1..65})" "refresh-klipper extra" "upgradeklipper"; do
    rm -rf "$H/.local"
    run "$bad"
    if [[ "$RC" == 2 && ! -e "$STATE" ]]; then
        pass "abgewiesen: '${bad:0:30}'"
    else
        fail "nicht abgewiesen: '${bad:0:30}' (Exit $RC)"
    fi
done
expect_eq "$(cat "$T/api.calls" 2>/dev/null)" "" "update-api wurde nie aufgerufen"
run upgrade-klipper extra
expect_rc 2 "run mit zwei Argumenten"

# ------------------------------------------------------------------------------
section "run: upgrade mit Namen"
INV="0123456789abcdef0123456789abcdef"
run upgrade-klipper
expect_rc 0 "upgrade-klipper Exit 0"
J="$STATE/upgrade-klipper.json"
expect_eq "$(jget "$J" 'd["schema"]')" '"katana-update-service/1"' "Status: Schema"
expect_eq "$(jget "$J" '[d["action"], d["name"], d["instance"]]')" '["upgrade", "klipper", "upgrade-klipper"]' "Status: Aktion/Name"
expect_eq "$(jget "$J" '[d["state"], d["exit_code"], d["cancelled"]]')" '["done", 0, false]' "Status: fertig, Exit 0"
expect_eq "$(jget "$J" 'd["invocation"]')" "\"$INV\"" "Status: INVOCATION_ID von systemd"
expect_eq "$(jget "$J" 'd["finished"] >= d["started"] > 0')" "true" "Status: Zeiten"
LOGN="$(jget "$J" 'd["log"]' | tr -d '"')"
case "$LOGN" in run."$INV".*) pass "Protokollname aus Invocation: $LOGN" ;; *) fail "Protokollname '$LOGN'" ;; esac
expect_grep "upgrade klipper: Schritt 1" "$STATE/$LOGN" "Protokoll: stdout"
expect_grep "warnung auf stderr" "$STATE/$LOGN" "Protokoll: stderr"
expect_grep "upgrade: fertig" "$STATE/$LOGN" "Protokoll: letzte Zeile"
expect_eq "$(tail -n 1 "$T/api.calls")" "upgrade -- klipper" "update-api: Name hinter --"
expect_grep "FLUXRAKER_UPDATE_CONTRACT=fluxraker-update/1" "$T/api.env" "update-api: Vertragsumgebung"
expect_no_grep "INVOCATION_ID" "$T/api.env" "update-api: sonst leere Umgebung"
perm() { python3 -c 'import os,sys; print(oct(os.lstat(sys.argv[1]).st_mode & 0o777))' "$1"; }
expect_eq "$(perm "$STATE")" "0o700" "Statusverzeichnis 0700"
expect_eq "$(perm "$J")" "0o600" "Statusdatei 0600"
expect_eq "$(perm "$STATE/$LOGN")" "0o600" "Protokoll 0600"
if ls "$STATE"/.tmp.* >/dev/null 2>&1; then fail "Temp-Dateien liegen geblieben"; else pass "keine Temp-Dateien"; fi

section "run: upgrade ohne Namen, Fehler, rollback, refresh"
INV="11111111111111111111111111111111"
echo 1 >"$T/api.rc"
run upgrade
expect_rc 1 "upgrade (alles) gibt Exit 1 von update-api weiter"
expect_eq "$(jget "$STATE/upgrade.json" '[d["state"], d["exit_code"], d["name"]]')" '["failed", 1, null]' "Status: failed, Exit 1, kein Name"
expect_eq "$(tail -n 1 "$T/api.calls")" "upgrade" "update-api: ohne Namen = alles"
rm -f "$T/api.rc"
INV="22222222222222222222222222222222"
run rollback-horizon.web
expect_rc 0 "rollback-horizon.web"
expect_eq "$(tail -n 1 "$T/api.calls")" "rollback -- horizon.web" "Name mit Punkt"
INV="33333333333333333333333333333333"
run refresh-klipper
expect_rc 0 "refresh-klipper"
LOGN="$(jget "$STATE/refresh-klipper.json" 'd["log"]' | tr -d '"')"
expect_grep "refresh: abgeglichen" "$STATE/$LOGN" "refresh: Meldungen im Protokoll"
expect_no_grep "version_info" "$STATE/$LOGN" "refresh: JSON nicht im Protokoll"
INV="not-hex"
run refresh
expect_rc 0 "refresh ohne gültige INVOCATION_ID"
expect_eq "$(jget "$STATE/refresh.json" 'len(d["invocation"]) == 32 and all(c in "0123456789abcdef" for c in d["invocation"])')" "true" "eigene Kennung erzeugt"
unset INV

section "run: Abbruch (systemctl stop)"
echo 30 >"$T/api.sleep"
INV="44444444444444444444444444444444"
( env -i PATH="$BIN:/usr/bin:/bin" HOME="$H" LANG=C.UTF-8 INVOCATION_ID="$INV" \
    bash "$K/modules/system/update_service.sh" run upgrade-klipper </dev/null >/dev/null 2>&1 ) &
WRAP=$!
for _ in $(seq 1 50); do
    [[ "$(jget "$STATE/upgrade-klipper.json" 'd["invocation"]')" == "\"$INV\"" ]] && break
    sleep 0.1
done
expect_eq "$(jget "$STATE/upgrade-klipper.json" 'd["state"]')" '"running"' "läuft: state running"
sleep 0.3
# systemd schickt SIGTERM an die ganze Gruppe; hier reicht der Hauptprozess.
WPID="$(jget "$STATE/upgrade-klipper.json" 'd["pid"]')"
kill -TERM "$WPID" 2>/dev/null
T0=$SECONDS
wait "$WRAP" 2>/dev/null
expect_eq "$(( SECONDS - T0 < 10 ))" "1" "Abbruch wartet nicht auf das Ende von update-api"
expect_eq "$(jget "$STATE/upgrade-klipper.json" '[d["state"], d["cancelled"], d["exit_code"] != 0]')" '["failed", true, true]' "Status: abgebrochen"
LOGN="$(jget "$STATE/upgrade-klipper.json" 'd["log"]' | tr -d '"')"
expect_grep "abgebrochen" "$STATE/$LOGN" "Protokoll nennt den Abbruch"
rm -f "$T/api.sleep"

section "run: ohne HOME, unerwartetes Ende"
env -i PATH="$BIN:/usr/bin:/bin" LANG=C.UTF-8 KATANA_UPDATE_STATE_DIR="$T/nohome" \
    bash "$K/modules/system/update_service.sh" run upgrade </dev/null >"$OUT" 2>"$ERR"
RC=$?
expect_rc 1 "ohne HOME: abgewiesen"
if [[ ! -e "$T/nohome" ]]; then pass "ohne HOME: kein Status geschrieben"; else fail "ohne HOME: Status geschrieben"; fi
# Fehlt update-api, endet der Lauf trotzdem mit einem Endstatus.
mv "$K/modules/system/update_api.sh" "$T/api.bak"
INV="77777777777777777777777777777777"
run upgrade-klipper
expect_eq "$(jget "$STATE/upgrade-klipper.json" '[d["state"], d["invocation"]]')" "[\"failed\", \"$INV\"]" "update-api fehlt: Endstatus failed"
mv "$T/api.bak" "$K/modules/system/update_api.sh"
unset INV

section "run: Protokoll begrenzt"
cat >"$T/api.big" <<'EOF'
#!/usr/bin/env bash
# 12 MiB Ausgabe, danach noch eine Zeile und Exit 0
head -c $((12 * 1024 * 1024)) /dev/zero | tr '\0' 'x' | fold -w 1000
echo "nach der Flut"
exit 0
EOF
mv "$K/modules/system/update_api.sh" "$T/api.bak"
cp "$T/api.big" "$K/modules/system/update_api.sh"
INV="88888888888888888888888888888888"
run upgrade
expect_rc 0 "viel Ausgabe: update-api läuft zu Ende"
LOGN="$(jget "$STATE/upgrade.json" 'd["log"]' | tr -d '"')"
SZ="$(wc -c <"$STATE/$LOGN" | tr -d ' ')"
expect_eq "$(( SZ <= 8 * 1024 * 1024 + 200 ))" "1" "Protokoll höchstens 8 MiB ($SZ Bytes)"
expect_grep "Protokoll gekürzt" "$STATE/$LOGN" "Kürzung vermerkt"
mv "$T/api.bak" "$K/modules/system/update_api.sh"
unset INV

section "run: Symlinks und Aufräumen"
echo "geheim" >"$T/opfer"
rm -f "$STATE/rollback-klipper.json"
ln -s "$T/opfer" "$STATE/rollback-klipper.json"
INV="55555555555555555555555555555555"
run rollback-klipper
expect_rc 0 "Lauf trotz untergeschobenem Symlink"
expect_eq "$(cat "$T/opfer")" "geheim" "Symlink-Ziel unverändert"
if [[ -f "$STATE/rollback-klipper.json" && ! -L "$STATE/rollback-klipper.json" ]]; then pass "Statusdatei ist jetzt eine echte Datei"; else fail "Statusdatei"; fi
for i in $(seq 1 30); do
    : >"$STATE/run.$(printf '%032d' "$i").abc123"
    touch -t "20200101$(printf '%04d' "$i")" "$STATE/run.$(printf '%032d' "$i").abc123"
done
: >"$STATE/fremd.txt"
INV="66666666666666666666666666666666"
run upgrade
expect_rc 0 "Lauf mit vielen alten Protokollen"
N="$(find "$STATE" -name 'run.*' | wc -l | tr -d ' ')"
expect_eq "$N" "20" "nur die neuesten 20 Protokolle bleiben"
if [[ -e "$STATE/fremd.txt" ]]; then pass "fremde Dateien bleiben"; else fail "fremde Datei gelöscht"; fi
LOGN="$(jget "$STATE/upgrade.json" 'd["log"]' | tr -d '"')"
if [[ -f "$STATE/$LOGN" ]]; then pass "aktuelles Protokoll bleibt"; else fail "aktuelles Protokoll gelöscht"; fi
chmod g+w "$H/.local/state/katana"
run upgrade
expect_rc 1 "Elternverzeichnis für die Gruppe beschreibbar: abgebrochen"
chmod g-w "$H/.local/state/katana"
mv "$STATE" "$T/state.bak"
ln -s "$T/state.bak" "$STATE"
run upgrade
expect_rc 1 "Statusverzeichnis als Symlink: abgebrochen"
rm -f "$STATE"; mv "$T/state.bak" "$STATE"
unset INV

# ------------------------------------------------------------------------------
section "install / check / uninstall"
UNIT="$ROOT/etc/systemd/system/katana-update@.service"
RULES="$ROOT/etc/polkit-1/rules.d/50-katana-update.rules"
ME="$(id -un)"
svc check
expect_rc 1 "check ohne Einrichtung: Exit 1"
svc install
expect_rc 3 "install ohne --yes: verweigert"
svc install --dry-run
expect_rc 0 "install --dry-run"
expect_grep "User=$ME" "$OUT" "dry-run zeigt die Unit"
if [[ ! -e "$UNIT" && ! -e "$RULES" ]]; then pass "dry-run schreibt nichts"; else fail "dry-run hat geschrieben"; fi
svc install --user root --yes
expect_rc 2 "install --user root: verweigert"
svc install --user 'a b' --yes
expect_rc 2 "install mit ungültigem Benutzer"
svc install --user gibt-es-nicht-katana --yes
expect_rc 2 "install mit unbekanntem Benutzer"
printf '#!/bin/sh\necho "pkaction version 0.105"\n' >"$BIN/pkaction"
svc install --yes
expect_rc 1 "polkit 0.105 (keine JS-Regeln): verweigert"
expect_grep "0.106" "$ERR" "nennt die nötige polkit-Version"
printf '#!/bin/sh\necho "pkaction version 122"\n' >"$BIN/pkaction"
echo 235 >"$T/systemd.version"
svc install --yes
expect_rc 1 "systemd 235: verweigert"
echo 252 >"$T/systemd.version"
chmod g+w "$K/modules/system/update_service.sh"
svc install --yes
expect_rc 1 "für die Gruppe beschreibbares Skript: verweigert"
chmod g-w "$K/modules/system/update_service.sh"
: >"$T/systemctl.log"
svc install --yes
expect_rc 0 "install --yes"
expect_grep "User=$ME" "$UNIT" "Unit: User"
expect_grep "Group=$(id -gn)" "$UNIT" "Unit: Group"
expect_grep "ExecStart=/bin/bash $K/modules/system/update_service.sh run %i" "$UNIT" "Unit: ExecStart mit %i"
expect_grep "CollectMode=inactive-or-failed" "$UNIT" "Unit: CollectMode"
expect_no_grep "{{" "$UNIT" "Unit: keine offenen Platzhalter"
expect_no_grep "PartOf=" "$UNIT" "Unit: nicht an klipper gebunden"
expect_no_grep "BindsTo=" "$UNIT" "Unit: nicht an klipper gebunden (BindsTo)"
expect_grep "subject.user !== \"$ME\"" "$RULES" "Regel: genau dieser Benutzer"
expect_no_grep "{{" "$RULES" "Regel: keine offenen Platzhalter"
expect_grep "daemon-reload" "$T/systemctl.log" "daemon-reload"
svc check
expect_rc 0 "check nach install: Exit 0"
svc install --yes
expect_rc 0 "install erneut (idempotent)"

# Die Regel wie polkit sie auswertet
if command -v node >/dev/null 2>&1; then
    cat >"$T/polkit-eval.js" <<'EOF'
const fs = require("fs");
const src = fs.readFileSync(process.argv[2], "utf8");
const user = process.argv[3];
const rules = [];
const polkit = { Result: { YES: "yes", NO: "no", NOT_HANDLED: null }, addRule: (f) => rules.push(f) };
new Function("polkit", src)(polkit);
const cases = JSON.parse(fs.readFileSync(0, "utf8"));
let bad = 0;
for (const [id, u, verb, unit, want] of cases) {
  const action = { id, lookup: (k) => ({ unit, verb })[k] };
  const got = rules[0](action, { user: u === "@" ? user : u });
  const ok = (got === "yes") === want;
  if (!ok) bad++;
  console.log(`${ok ? "ok " : "BAD"} ${id.split(".").pop()} ${u} ${verb} ${unit} -> ${got}`);
}
process.exit(bad ? 1 : 0);
EOF
    M="org.freedesktop.systemd1.manage-units"
    if python3 - "$M" <<'PY' >"$T/cases.json"
import json, sys
m = sys.argv[1]
ok = ["katana-update@upgrade.service", "katana-update@refresh.service",
      "katana-update@upgrade-klipper.service", "katana-update@refresh-crowsnest-1.2.service",
      "katana-update@rollback-horizon.service", "katana-update@upgrade-" + "a" * 64 + ".service"]
bad = ["klipper.service", "fluxraker@pi.service", "katana-update@.service",
       "katana-update@rollback.service", "katana-update@status.service",
       "katana-update@upgrade-.service", "katana-update@upgrade--rf.service",
       "katana-update@upgrade-x\\x2dy.service", "katana-update@upgrade-a.service.service ",
       "katana-update@upgrade-klipper.socket", "katana-update@upgrade-klipper.service\n",
       "xkatana-update@upgrade.service", "katana-update@upgrade-" + "a" * 65 + ".service",
       "katana-update@upgrade-k;id.service", "katana-update@upgrade-k/x.service"]
cases = [[m, "@", v, u, True] for u in ok for v in ("start", "stop")]
cases += [[m, "@", v, u, False] for u in ok for v in ("restart", "reload", "enable", "kill", "", None)]
cases += [[m, "@", "start", u, False] for u in bad]
cases += [[m, "root", "start", ok[0], False], [m, "pi2", "start", ok[2], False]]
cases += [["org.freedesktop.systemd1.manage-unit-files", "@", "start", ok[0], False],
          ["org.freedesktop.login1.reboot", "@", "start", ok[0], False]]
print(json.dumps(cases))
PY
    then
        if node "$T/polkit-eval.js" "$RULES" "$ME" <"$T/cases.json" >"$T/polkit.out" 2>&1; then
            pass "polkit-Regel: $(grep -c '^ok' "$T/polkit.out") Fälle wie erwartet (nur start/stop, nur Muster, nur $ME)"
        else
            fail "polkit-Regel: $(grep '^BAD' "$T/polkit.out" | head -5 | tr '\n' ';') $(grep -v '^ok\|^BAD' "$T/polkit.out" | head -3)"
        fi
    fi
    # Muster in Regel und run sind dasselbe
    RE_JS="$(grep -o '/\^katana-update@[^/]*\$/' "$RULES" | sed 's#^/\^katana-update@##; s#\\\.service\$/$##')"
    RE_SH="$(grep "^readonly US_INSTANCE_RE=" "$K/modules/system/update_service.sh" | sed "s/^readonly US_INSTANCE_RE='^//; s/\\\$'\$//")"
    if python3 - "$RE_JS" "$RE_SH" <<'PY'
import re, sys, itertools
js, sh = re.compile("^" + sys.argv[1] + "$"), re.compile("^" + sys.argv[2] + "$")
samples = ["upgrade", "refresh", "rollback", "upgrade-a", "rollback-a", "upgrade-", "status",
           "upgrade-a.b_c-d", "upgrade-.a", "upgrade-" + "a" * 64, "upgrade-" + "a" * 65,
           "refresh-x\\x2d", "upgrade--a", "Upgrade-a", "rollback-klipper"]
diff = [s for s in samples if bool(js.match(s)) != bool(sh.match(s))]
sys.exit(1 if diff else 0)
PY
    then pass "polkit-Muster = Muster von run"; else fail "polkit-Muster weicht von run ab"; fi
else
    skip "node fehlt – polkit-Regel nicht ausgewertet"
fi

# Fremde Dateien gleichen Namens werden nie ersetzt oder entfernt
svc uninstall --dry-run
expect_rc 0 "uninstall --dry-run"
if [[ -e "$UNIT" && -e "$RULES" ]]; then pass "dry-run entfernt nichts"; else fail "dry-run hat entfernt"; fi
echo "katana-update@upgrade-klipper.service loaded active running KATANA" >"$T/active.units"
svc uninstall --yes
expect_rc 1 "uninstall während eines Laufs: verweigert"
rm -f "$T/active.units"
svc uninstall
expect_rc 3 "uninstall ohne --yes: verweigert"
svc uninstall --yes
expect_rc 0 "uninstall --yes"
if [[ ! -e "$UNIT" && ! -e "$RULES" ]]; then pass "beide Dateien entfernt"; else fail "Dateien noch da"; fi
svc uninstall --yes
expect_rc 0 "uninstall erneut: nichts zu tun"
echo "# fremde Unit" >"$UNIT"
svc install --yes
expect_rc 1 "fremde Unit: install verweigert"
expect_eq "$(cat "$UNIT")" "# fremde Unit" "fremde Unit unverändert"
svc uninstall --yes
expect_rc 1 "fremde Unit: uninstall verweigert"
expect_eq "$(cat "$UNIT")" "# fremde Unit" "fremde Unit nicht entfernt"
rm -f "$UNIT"
svc bogus
expect_rc 2 "unbekannter Unterbefehl"
svc install --bogus
expect_rc 2 "unbekannte Option"

printf '\nErgebnis: %d bestanden, %d fehlgeschlagen\n' "$PASS" "$FAIL"
(( FAIL == 0 ))
