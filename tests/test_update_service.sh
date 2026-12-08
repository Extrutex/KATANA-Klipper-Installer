#!/usr/bin/env bash
# ==============================================================================
# KATANA update-service – tests (unit katana-update@.service, polkit rule, run)
# ------------------------------------------------------------------------------
# Runs entirely in a temp directory. No real systemctl, no real sudo, no
# polkit, no network: everything is faked under $T/bin, /etc lives under
# $T/root (KATANA_UPDATE_SERVICE_ROOT). update-api is a fake.
# The polkit rule is evaluated with node against a mock polkit API
# (without node: that part is skipped and reported).
#
# Exit 0 = all green, exit 1 = failures found.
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
    echo "SKIP: python3 is missing"
    exit 0
fi

T="$(mktemp -d "${TMPDIR:-/tmp}/katana-update-service.XXXXXX")" || { echo "mktemp failed" >&2; exit 1; }
T="$(cd "$T" && pwd -P)" || exit 1
case "$T" in
    */katana-update-service.*) ;;
    *) echo "unexpected temp directory '$T' – aborting" >&2; exit 1 ;;
esac
trap 'chmod -R u+w "$T" 2>/dev/null; rm -rf "$T"' EXIT
chmod 0755 "$T"

# KATANA copy: only what the service needs; update-api is a fake.
K="$T/katana"
mkdir -p "$K/modules/system" "$K/core" "$K/configs/templates/services" "$K/configs/templates/polkit"
cp "$SRC_ROOT/katanaos.sh" "$K/katanaos.sh"
cp "$SRC_ROOT/core/integrity.sh" "$K/core/"
cp "$SRC_ROOT/modules/system/update_service.sh" "$K/modules/system/"
cp "$SRC_ROOT/configs/templates/services/katana-update@.service.template" "$K/configs/templates/services/"
cp "$SRC_ROOT/configs/templates/polkit/katana-update.rules.template" "$K/configs/templates/polkit/"
cat >"$K/modules/system/update_api.sh" <<EOF
#!/usr/bin/env bash
# Fake update-api: records the invocation and the environment.
printf '%s\n' "\$*" >>"$T/api.calls"
env | sort >"$T/api.env"
case "\${1:-}" in
    refresh) echo '{"version_info": {}}'; echo "refresh: fetched" >&2 ;;
    upgrade) echo "upgrade \${3:-all}: step 1"; echo "warning on stderr" >&2
             if [[ -f "$T/api.sleep" ]]; then sleep "\$(cat "$T/api.sleep")"; fi
             echo "upgrade: done" ;;
    rollback) echo "rollback \$3: back"; echo "rollback: done" ;;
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
    --version) echo "systemd \$(cat "$T/systemd.version" 2>/dev/null || echo 252) (fake)"; exit 0 ;;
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
# Invoked like the unit: empty environment, HOME of the service user, no stdin.
svc() {
    env -i PATH="$BIN:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin" HOME="$H" LANG=C.UTF-8 \
        KATANA_RUST_BIN="${KATANA_RUST_BIN:-}" KATANA_UPDATE_SERVICE_ROOT="$ROOT" ${INV:+INVOCATION_ID="$INV"} \
        bash "$K/katanaos.sh" update-service "$@" </dev/null >"$OUT" 2>"$ERR"
    RC=$?
}
run() {
    env -i PATH="$BIN:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin" HOME="$H" LANG=C.UTF-8 \
        KATANA_RUST_BIN="${KATANA_RUST_BIN:-}" ${INV:+INVOCATION_ID="$INV"} \
        bash "$K/modules/system/update_service.sh" run "$@" </dev/null >"$OUT" 2>"$ERR"
    RC=$?
}
expect_rc() { if [[ "$RC" == "$1" ]]; then pass "$2"; else fail "$2 (exit $RC instead of $1; $(head -c 300 "$ERR"))"; fi; }
expect_eq() { if [[ "$1" == "$2" ]]; then pass "$3"; else fail "$3 ('$1' instead of '$2')"; fi; }
expect_grep() { if grep -qF -- "$1" "$2" 2>/dev/null; then pass "$3"; else fail "$3 ('$1' missing in ${2##*/})"; fi; }
expect_no_grep() { if grep -qF -- "$1" "$2" 2>/dev/null; then fail "$3 ('$1' in ${2##*/})"; else pass "$3"; fi; }
# jget FILE EXPR – evaluates EXPR on the JSON (d)
jget() { python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); print(json.dumps(eval(sys.argv[2])))' "$1" "$2" 2>/dev/null; }

# ------------------------------------------------------------------------------
section "run: instance names"
for bad in "" "status" "contract" "rollback" "upgrade-" "upgrade--rf" "upgrade-.x" \
           "upgrade-a/b" "upgrade-a b" 'upgrade-x\x2dy' "upgrade-k;id" "Upgrade-klipper" \
           "upgrade-$(printf 'a%.0s' {1..65})" "refresh-klipper extra" "upgradeklipper"; do
    rm -rf "$H/.local"
    run "$bad"
    if [[ "$RC" == 2 && ! -e "$STATE" ]]; then
        pass "rejected: '${bad:0:30}'"
    else
        fail "not rejected: '${bad:0:30}' (exit $RC)"
    fi
done
expect_eq "$(cat "$T/api.calls" 2>/dev/null)" "" "update-api was never called"
run upgrade-klipper extra
expect_rc 2 "run with two arguments"

# ------------------------------------------------------------------------------
section "run: upgrade with a name"
INV="0123456789abcdef0123456789abcdef"
run upgrade-klipper
expect_rc 0 "upgrade-klipper Exit 0"
J="$STATE/upgrade-klipper.json"
expect_eq "$(jget "$J" 'd["schema"]')" '"katana-update-service/1"' "status: schema"
expect_eq "$(jget "$J" '[d["action"], d["name"], d["instance"]]')" '["upgrade", "klipper", "upgrade-klipper"]' "status: action/name"
expect_eq "$(jget "$J" '[d["state"], d["exit_code"], d["cancelled"]]')" '["done", 0, false]' "status: done, exit 0"
expect_eq "$(jget "$J" 'd["invocation"]')" "\"$INV\"" "status: INVOCATION_ID from systemd"
expect_eq "$(jget "$J" 'd["finished"] >= d["started"] > 0')" "true" "status: times"
LOGN="$(jget "$J" 'd["log"]' | tr -d '"')"
case "$LOGN" in run."$INV".*) pass "log name from invocation: $LOGN" ;; *) fail "log name '$LOGN'" ;; esac
expect_grep "upgrade klipper: step 1" "$STATE/$LOGN" "log: stdout"
expect_grep "warning on stderr" "$STATE/$LOGN" "log: stderr"
expect_grep "upgrade: done" "$STATE/$LOGN" "log: last line"
expect_eq "$(tail -n 1 "$T/api.calls")" "upgrade -- klipper" "update-api: name after --"
expect_grep "FLUXRAKER_UPDATE_CONTRACT=fluxraker-update/1" "$T/api.env" "update-api: contract environment"
expect_no_grep "INVOCATION_ID" "$T/api.env" "update-api: otherwise empty environment"
perm() { python3 -c 'import os,sys; print(oct(os.lstat(sys.argv[1]).st_mode & 0o777))' "$1"; }
expect_eq "$(perm "$STATE")" "0o700" "status directory 0700"
expect_eq "$(perm "$J")" "0o600" "status file 0600"
expect_eq "$(perm "$STATE/$LOGN")" "0o600" "log 0600"
if ls "$STATE"/.tmp.* >/dev/null 2>&1; then fail "temp files left behind"; else pass "no temp files"; fi

section "run: upgrade without a name, failure, rollback, refresh"
INV="11111111111111111111111111111111"
echo 1 >"$T/api.rc"
run upgrade
expect_rc 1 "upgrade (all) passes on exit 1 from update-api"
expect_eq "$(jget "$STATE/upgrade.json" '[d["state"], d["exit_code"], d["name"]]')" '["failed", 1, null]' "status: failed, exit 1, no name"
expect_eq "$(tail -n 1 "$T/api.calls")" "upgrade" "update-api: no name = everything"
rm -f "$T/api.rc"
INV="22222222222222222222222222222222"
run rollback-horizon.web
expect_rc 0 "rollback-horizon.web"
expect_eq "$(tail -n 1 "$T/api.calls")" "rollback -- horizon.web" "name with a dot"
INV="33333333333333333333333333333333"
run refresh-klipper
expect_rc 0 "refresh-klipper"
LOGN="$(jget "$STATE/refresh-klipper.json" 'd["log"]' | tr -d '"')"
expect_grep "refresh: fetched" "$STATE/$LOGN" "refresh: messages in the log"
expect_no_grep "version_info" "$STATE/$LOGN" "refresh: JSON not in the log"
INV="not-hex"
run refresh
expect_rc 0 "refresh without a valid INVOCATION_ID"
expect_eq "$(jget "$STATE/refresh.json" 'len(d["invocation"]) == 32 and all(c in "0123456789abcdef" for c in d["invocation"])')" "true" "own identifier generated"
unset INV

section "run: cancellation (systemctl stop)"
echo 30 >"$T/api.sleep"
INV="44444444444444444444444444444444"
( env -i PATH="$BIN:/usr/bin:/bin" HOME="$H" LANG=C.UTF-8 INVOCATION_ID="$INV" \
    bash "$K/modules/system/update_service.sh" run upgrade-klipper </dev/null >/dev/null 2>&1 ) &
WRAP=$!
for _ in $(seq 1 50); do
    [[ "$(jget "$STATE/upgrade-klipper.json" 'd["invocation"]')" == "\"$INV\"" ]] && break
    sleep 0.1
done
expect_eq "$(jget "$STATE/upgrade-klipper.json" 'd["state"]')" '"running"' "in progress: state running"
sleep 0.3
# systemd sends SIGTERM to the whole group; the main process is enough here.
WPID="$(jget "$STATE/upgrade-klipper.json" 'd["pid"]')"
kill -TERM "$WPID" 2>/dev/null
T0=$SECONDS
wait "$WRAP" 2>/dev/null
expect_eq "$(( SECONDS - T0 < 10 ))" "1" "cancellation does not wait for update-api to finish"
expect_eq "$(jget "$STATE/upgrade-klipper.json" '[d["state"], d["cancelled"], d["exit_code"] != 0]')" '["failed", true, true]' "status: cancelled"
LOGN="$(jget "$STATE/upgrade-klipper.json" 'd["log"]' | tr -d '"')"
expect_grep "cancelled" "$STATE/$LOGN" "log names the cancellation"
rm -f "$T/api.sleep"

section "run: no HOME, unexpected end"
env -i PATH="$BIN:/usr/bin:/bin" LANG=C.UTF-8 KATANA_UPDATE_STATE_DIR="$T/nohome" \
    bash "$K/modules/system/update_service.sh" run upgrade </dev/null >"$OUT" 2>"$ERR"
RC=$?
expect_rc 1 "no HOME: rejected"
if [[ ! -e "$T/nohome" ]]; then pass "no HOME: no status written"; else fail "no HOME: status written"; fi
# If update-api is missing, the run still ends with a final status.
mv "$K/modules/system/update_api.sh" "$T/api.bak"
INV="77777777777777777777777777777777"
run upgrade-klipper
expect_eq "$(jget "$STATE/upgrade-klipper.json" '[d["state"], d["invocation"]]')" "[\"failed\", \"$INV\"]" "update-api missing: final status failed"
mv "$T/api.bak" "$K/modules/system/update_api.sh"
unset INV
# run re-checks the code it executes: a group-writable update_api.sh is not
# executed, and the run still ends with a final status.
: >"$T/api.calls"
chmod g+w "$K/modules/system/update_api.sh"
INV="99999999999999999999999999999999"
run upgrade-klipper
expect_rc 1 "run: group-writable update_api.sh refused"
expect_eq "$(jget "$STATE/upgrade-klipper.json" '[d["state"], d["invocation"]]')" "[\"failed\", \"$INV\"]" "run refusal: final status failed"
if [[ -s "$T/api.calls" ]]; then fail "run refusal: update-api was executed"; else pass "run refusal: update-api not executed"; fi
chmod g-w "$K/modules/system/update_api.sh"
unset INV

section "run: log limited"
cat >"$T/api.big" <<'EOF'
#!/usr/bin/env bash
# 12 MiB of output, then one more line and exit 0
head -c $((12 * 1024 * 1024)) /dev/zero | tr '\0' 'x' | fold -w 1000
echo "after the flood"
exit 0
EOF
mv "$K/modules/system/update_api.sh" "$T/api.bak"
cp "$T/api.big" "$K/modules/system/update_api.sh"
INV="88888888888888888888888888888888"
run upgrade
expect_rc 0 "lots of output: update-api runs to completion"
LOGN="$(jget "$STATE/upgrade.json" 'd["log"]' | tr -d '"')"
SZ="$(wc -c <"$STATE/$LOGN" | tr -d ' ')"
expect_eq "$(( SZ <= 8 * 1024 * 1024 + 200 ))" "1" "log at most 8 MiB ($SZ bytes)"
expect_grep "log truncated" "$STATE/$LOGN" "truncation noted"
mv "$T/api.bak" "$K/modules/system/update_api.sh"
unset INV

section "run: symlinks and cleanup"
echo "secret" >"$T/victim"
rm -f "$STATE/rollback-klipper.json"
ln -s "$T/victim" "$STATE/rollback-klipper.json"
INV="55555555555555555555555555555555"
run rollback-klipper
expect_rc 0 "run despite a planted symlink"
expect_eq "$(cat "$T/victim")" "secret" "symlink target unchanged"
if [[ -f "$STATE/rollback-klipper.json" && ! -L "$STATE/rollback-klipper.json" ]]; then pass "status file is now a real file"; else fail "status file"; fi
for i in $(seq 1 30); do
    : >"$STATE/run.$(printf '%032d' "$i").abc123"
    touch -t "20200101$(printf '%04d' "$i")" "$STATE/run.$(printf '%032d' "$i").abc123"
done
: >"$STATE/foreign.txt"
INV="66666666666666666666666666666666"
run upgrade
expect_rc 0 "run with many old logs"
N="$(find "$STATE" -name 'run.*' | wc -l | tr -d ' ')"
expect_eq "$N" "20" "only the newest 20 logs are kept"
if [[ -e "$STATE/foreign.txt" ]]; then pass "foreign files are kept"; else fail "foreign file deleted"; fi
LOGN="$(jget "$STATE/upgrade.json" 'd["log"]' | tr -d '"')"
if [[ -f "$STATE/$LOGN" ]]; then pass "current log is kept"; else fail "current log deleted"; fi
chmod g+w "$H/.local/state/katana"
run upgrade
expect_rc 1 "parent directory writable by group: aborted"
chmod g-w "$H/.local/state/katana"
mv "$STATE" "$T/state.bak"
ln -s "$T/state.bak" "$STATE"
run upgrade
expect_rc 1 "status directory as symlink: aborted"
rm -f "$STATE"; mv "$T/state.bak" "$STATE"
unset INV

# ------------------------------------------------------------------------------
section "install / check / uninstall"
UNIT="$ROOT/etc/systemd/system/katana-update@.service"
RULES="$ROOT/etc/polkit-1/rules.d/50-katana-update.rules"
ME="$(id -un)"
svc check
expect_rc 1 "check without installation: exit 1"
svc install
expect_rc 3 "install without --yes: refused"
svc install --dry-run
expect_rc 0 "install --dry-run"
expect_grep "User=$ME" "$OUT" "dry-run shows the unit"
if [[ ! -e "$UNIT" && ! -e "$RULES" ]]; then pass "dry-run writes nothing"; else fail "dry-run wrote files"; fi
tmp_selector="$(mktemp /tmp/katana-private-tmp.XXXXXX)" || exit 1
chmod 0700 "$tmp_selector"
for selected in "$tmp_selector" /var/tmp/katana /./var//tmp/katana; do
    KATANA_RUST_BIN="$selected" svc install --yes
    expect_rc 1 "install refuses selector $selected"
    expect_grep "PrivateTmp" "$ERR" "refusal explains the unit's private temporary directories"
done
rm -f "$tmp_selector"
if [[ ! -e "$UNIT" && ! -e "$RULES" ]]; then pass "hidden selector writes nothing"; else fail "hidden selector installed"; fi
# Model a root installer checking a binary which the unit account cannot
# reach. The kernel checks the file and every ancestor in the target identity.
cat >"$BIN/id" <<'EOF'
#!/bin/sh
if [ "$*" = "-u" ]; then echo 0; else exec /usr/bin/id "$@"; fi
EOF
cat >"$BIN/runuser" <<EOF
#!/bin/sh
echo "\$*" > "$T/access-check"
exit 1
EOF
chmod +x "$BIN/id" "$BIN/runuser"
selected="$(python3 -c 'import os; print(os.path.realpath("/bin/sh"))')"
KATANA_RUST_BIN="$selected" svc install --user "$ME" --yes
expect_rc 1 "root installer refuses binary inaccessible to unit user"
expect_grep "-u $ME -- /bin/test -x $selected" "$T/access-check" "access checked as selected unit user"
if [[ ! -e "$UNIT" && ! -e "$RULES" ]]; then pass "inaccessible selector writes nothing"; else fail "inaccessible selector installed"; fi
rm -f "$BIN/id" "$BIN/runuser"
svc install --user root --yes
expect_rc 2 "install --user root: refused"
svc install --user 'a b' --yes
expect_rc 2 "install with an invalid user"
svc install --user no-such-user-katana --yes
expect_rc 2 "install with an unknown user"
printf '#!/bin/sh\necho "pkaction version 0.105"\n' >"$BIN/pkaction"
svc install --yes
expect_rc 1 "polkit 0.105 (no JS rules): refused"
expect_grep "0.106" "$ERR" "names the required polkit version"
printf '#!/bin/sh\necho "pkaction version 122"\n' >"$BIN/pkaction"
echo 235 >"$T/systemd.version"
svc install --yes
expect_rc 1 "systemd 235: refused"
echo 252 >"$T/systemd.version"
chmod g+w "$K/modules/system/update_service.sh"
svc install --yes
expect_rc 1 "group-writable script: refused"
chmod g-w "$K/modules/system/update_service.sh"
chmod g+w "$K/core/integrity.sh"
svc install --yes
expect_rc 1 "group-writable core/integrity.sh (sourced by update-api): refused"
chmod g-w "$K/core/integrity.sh"
# A symlink inside the checkout is refused, even if it points at a file that
# would pass every other check.
mv "$K/core/integrity.sh" "$T/integrity.real"
ln -s "$T/integrity.real" "$K/core/integrity.sh"
svc install --yes
expect_rc 1 "symlinked core/integrity.sh: install refused"
expect_grep "core/integrity.sh is a symbolic link" "$ERR" "symlink refusal names the file"
rm -f "$K/core/integrity.sh"; mv "$T/integrity.real" "$K/core/integrity.sh"
# A writable parent of the checkout would let others swap it: refused, at
# install time and by run.
chmod g+w "$T"
svc install --yes
expect_rc 1 "group-writable parent directory of KATANA: install refused"
expect_grep "parent directory $T is writable" "$ERR" "parent refusal names the directory"
chmod g-w "$T"
# The unit user must own the code (or root must): installing for another
# user than the owner of the checkout is refused.
if id -u nobody >/dev/null 2>&1 && [[ "$(id -u nobody)" != "$(id -u)" ]]; then
    svc install --yes --user nobody
    expect_rc 1 "unit user does not own the KATANA files: refused"
    expect_grep "not to the unit user" "$ERR" "owner refusal names the reason"
fi
: >"$T/systemctl.log"
svc install --yes
expect_rc 0 "install --yes"
expect_grep "User=$ME" "$UNIT" "Unit: User"
expect_grep "Group=$(id -gn)" "$UNIT" "Unit: Group"
expect_grep "ExecStart=/bin/bash $K/modules/system/update_service.sh run %i" "$UNIT" "Unit: ExecStart with %i"
if [[ -n "${KATANA_RUST_BIN:-}" ]]; then
    expect_grep "Environment=KATANA_RUST_BIN=$KATANA_RUST_BIN" "$UNIT" "unit retains the selected update backend"
fi
expect_grep "CollectMode=inactive-or-failed" "$UNIT" "Unit: CollectMode"
expect_no_grep "{{" "$UNIT" "Unit: no unresolved placeholders"
expect_no_grep "PartOf=" "$UNIT" "Unit: not bound to klipper"
expect_no_grep "BindsTo=" "$UNIT" "Unit: not bound to klipper (BindsTo)"
expect_grep "subject.user !== \"$ME\"" "$RULES" "rule: exactly this user"
expect_no_grep "{{" "$RULES" "rule: no unresolved placeholders"
expect_grep "daemon-reload" "$T/systemctl.log" "daemon-reload"
svc check
expect_rc 0 "check after install: exit 0"
svc install --yes
expect_rc 0 "install again (idempotent)"

# The rule as polkit evaluates it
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
            pass "polkit rule: $(grep -c '^ok' "$T/polkit.out") cases as expected (only start/stop, only the pattern, only $ME)"
        else
            fail "polkit rule: $(grep '^BAD' "$T/polkit.out" | head -5 | tr '\n' ';') $(grep -v '^ok\|^BAD' "$T/polkit.out" | head -3)"
        fi
    fi
    # The pattern in the rule and in run is the same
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
    then pass "polkit pattern = run pattern"; else fail "polkit pattern differs from run"; fi
else
    skip "node is missing – polkit rule not evaluated"
fi

# Foreign files with the same name are never replaced or removed
svc uninstall --dry-run
expect_rc 0 "uninstall --dry-run"
if [[ -e "$UNIT" && -e "$RULES" ]]; then pass "dry-run removes nothing"; else fail "dry-run removed files"; fi
echo "katana-update@upgrade-klipper.service loaded active running KATANA" >"$T/active.units"
svc uninstall --yes
expect_rc 1 "uninstall during a run: refused"
rm -f "$T/active.units"
svc uninstall
expect_rc 3 "uninstall without --yes: refused"
svc uninstall --yes
expect_rc 0 "uninstall --yes"
if [[ ! -e "$UNIT" && ! -e "$RULES" ]]; then pass "both files removed"; else fail "files still present"; fi
svc uninstall --yes
expect_rc 0 "uninstall again: nothing to do"
echo "# foreign unit" >"$UNIT"
svc install --yes
expect_rc 1 "foreign unit: install refused"
expect_eq "$(cat "$UNIT")" "# foreign unit" "foreign unit unchanged"
svc uninstall --yes
expect_rc 1 "foreign unit: uninstall refused"
expect_eq "$(cat "$UNIT")" "# foreign unit" "foreign unit not removed"
rm -f "$UNIT"
svc bogus
expect_rc 2 "unknown subcommand"
svc install --bogus
expect_rc 2 "unknown option"

printf '\nResult: %d passed, %d failed\n' "$PASS" "$FAIL"
(( FAIL == 0 ))
