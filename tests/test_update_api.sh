#!/usr/bin/env bash
# ==============================================================================
# KATANA update-api – contract tests (fluxraker-update/1)
# ------------------------------------------------------------------------------
# Runs entirely in a temp directory: fake repos (bare + clone), a fake release
# mirror (file://), stubbed systemctl/sudo/pip.
# No network: GIT_ALLOW_PROTOCOL=file, releases only via file://.
# Invoked the way FLUXRAKER does: env -i with PATH, HOME, LANG, no stdin.
#
# Exit 0 = all green, exit 1 = failures found.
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
        echo "SKIP: $tool is missing"
        exit 0
    fi
done

T="$(mktemp -d "${TMPDIR:-/tmp}/katana-update-api.XXXXXX")" || { echo "mktemp failed" >&2; exit 1; }
T="$(cd "$T" && pwd -P)" || exit 1
case "$T" in
    */katana-update-api.*) ;;
    *) echo "unexpected temp directory '$T' – aborting" >&2; exit 1 ;;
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
cat >"$BIN/pgrep" <<EOF
#!/bin/sh
[ "\$*" = "-x git" ] || exit 2
exit "\$(cat "$T/pgrep.rc" 2>/dev/null || echo 1)"
EOF
chmod +x "$BIN/systemctl" "$BIN/sudo" "$BIN/pgrep"

# --- Fixtures ----------------------------------------------------------------
# new_upstream NAME: bare repo + working clone with a first commit
new_upstream() {
    local name="$1"
    g init -q --bare "$UP/$name.git"
    g clone -q "$UP/$name.git" "$WK/$name" 2>/dev/null
    echo "first version" >"$WK/$name/README"
    g -C "$WK/$name" add -A
    g -C "$WK/$name" commit -q -m "Initial state"
    g -C "$WK/$name" tag v1.0.0
    g -C "$WK/$name" push -q --tags origin main
}
# push_commit NAME FILE CONTENT MESSAGE
push_commit() {
    mkdir -p "$(dirname "$WK/$1/$2")"
    printf '%s\n' "$3" >"$WK/$1/$2"
    g -C "$WK/$1" add -A
    g -C "$WK/$1" commit -q -m "$4"
    g -C "$WK/$1" push -q origin main
}
head_of() { git -C "$1" rev-parse HEAD; }

# Klipper: engine layout klipper_repo + symlink, virtualenv with a fake pip
new_upstream klipper
push_commit klipper scripts/klippy-requirements.txt "greenlet==3.0.3" "Dependencies"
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

# KATANA itself: copy of the three files update-api needs
new_upstream katana
mkdir -p "$WK/katana/modules/system" "$WK/katana/core"
cp "$SRC_ROOT/katanaos.sh" "$WK/katana/katanaos.sh"
cp "$SRC_ROOT/modules/system/update_api.sh" "$WK/katana/modules/system/update_api.sh"
cp "$SRC_ROOT/core/integrity.sh" "$WK/katana/core/integrity.sh"
g -C "$WK/katana" add -A
g -C "$WK/katana" commit -q -m "KATANA with update-api"
g -C "$WK/katana" push -q origin main
g clone -q "$UP/katana.git" "$H/KATANA"

# HORIZON: release mirror with two versions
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
# test configuration
[horizon]
path = ~/horizon//
releases = file://$REL

$1
EOF
}
write_conf ""

# --- Invocation as by FLUXRAKER ----------------------------------------------
OUT="$T/out"; ERR="$T/err"; RC=0
api() {
    env -i PATH="$BIN:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin" HOME="$H" LANG=C.UTF-8 \
        KATANA_RUST_BIN="${KATANA_RUST_BIN:-}" FLUXRAKER_UPDATE_CONTRACT=fluxraker-update/1 GIT_ALLOW_PROTOCOL=file GIT_CONFIG_NOSYSTEM=1 \
        "$H/KATANA/katanaos.sh" update-api "$@" </dev/null >"$OUT" 2>"$ERR"
    RC=$?
}
# js EXPR – evaluates EXPR on the JSON in $OUT (d = document, v = version_info)
js() {
    python3 -c 'import json,sys
d=json.load(open(sys.argv[1])); v=d["version_info"]
r=eval(sys.argv[2]); print(json.dumps(r) if not isinstance(r,str) else r)' "$OUT" "$1" 2>>"$T/py.err"
}
expect_rc() { if [[ "$RC" == "$1" ]]; then pass "$2 (exit $RC)"; else fail "$2: exit $RC, expected $1 – stderr: $(tail -3 "$ERR" | tr '\n' ' ')"; fi; }
expect_eq() { if [[ "$1" == "$2" ]]; then pass "$3"; else fail "$3: '$1' ≠ '$2'"; fi; }
expect_grep() { if grep -q -- "$1" "$2"; then pass "$3"; else fail "$3: '$1' not in $(basename "$2")"; fi; }
json_only() { if python3 -c 'import json,sys; json.load(open(sys.argv[1]))' "$OUT" 2>/dev/null; then pass "$1: stdout is pure JSON"; else fail "$1: stdout is not pure JSON: $(head -c 200 "$OUT")"; fi; }

# ==============================================================================
section "Contract and invocation checks"
api contract
expect_rc 0 "contract"
expect_eq "$(head -n 1 "$OUT")" "fluxraker-update/1" "contract: first line"

for bad in "status -- klipper" "rollback" "upgrade klipper" "upgrade -- ../x" "upgrade -- -rf" \
           "refresh -- a/b" "upgrade -- doesnotexist" "frobnicate" "upgrade -- klipper extra"; do
    # shellcheck disable=SC2086
    api $bad
    expect_rc 2 "bad invocation: '$bad'"
done
api
expect_rc 2 "no subcommand"

# ==============================================================================
section "status – no network access, read-only"
api status
expect_rc 0 "status"
json_only "status"
expect_eq "$(js 'sorted(v.keys())')" '["fluxraker", "horizon", "katana", "klipper"]' "status: four components"
expect_eq "$(js 'v["klipper"]["current_hash"]')" "$(head_of "$H/klipper")" "status: klipper current_hash"
expect_eq "$(js 'v["klipper"]["configured_type"]')" "git_repo" "status: klipper type"
expect_eq "$(js 'v["klipper"]["engine"]')" "klipper" "status: engine klipper"
expect_eq "$(js 'v["klipper"]["is_dirty"]')" "false" "status: klipper clean"
expect_eq "$(js 'v["klipper"]["is_valid"]')" "true" "status: klipper valid"
expect_eq "$(js 'v["klipper"]["commits_behind_count"]')" "0" "status: klipper 0 commits behind"
expect_eq "$(js 'v["fluxraker"]["is_valid"]')" "false" "status: fluxraker without build step invalid"
expect_grep "no build step" "$OUT" "status: fluxraker names the reason"
expect_eq "$(js 'v["horizon"]["configured_type"]')" "web" "status: horizon type web"
expect_eq "$(js 'v["horizon"]["version"]')" "v0.1.0" "status: horizon version"

push_commit klipper klippy/a.py "new" $'Fix "quote" with \\backslash, tab\tand Ümläut'
push_commit klipper scripts/klippy-requirements.txt "greenlet==3.1.0" "Bump dependency"
api status
expect_eq "$(js 'v["klipper"]["commits_behind_count"]')" "0" "status fetches nothing from the network"

chmod -R a-w "$H/klipper_repo"
api status
expect_rc 0 "status on a read-only repository"
json_only "status read-only"
chmod -R u+w "$H/klipper_repo"
expect_eq "$(git -C "$H/klipper_repo" status --porcelain)" "" "status does not modify the repository"

# ==============================================================================
section "refresh"
api refresh -- klipper
expect_rc 0 "refresh -- klipper"
json_only "refresh"
expect_eq "$(js 'v["klipper"]["commits_behind_count"]')" "2" "refresh: 2 commits behind"
expect_eq "$(js 'v["klipper"]["remote_hash"]')" "$(git -C "$UP/klipper.git" rev-parse main)" "refresh: remote_hash"
expect_eq "$(js 'v["klipper"]["commits_behind"][1]["subject"]')" $'Fix "quote" with \\backslash, tab\tand Ümläut' "refresh: commit subject encoded cleanly"

push_commit katana NOTES "new" "KATANA note"
api refresh -- klipper
expect_eq "$(js 'v["katana"]["commits_behind_count"]')" "0" "refresh -- klipper leaves katana untouched"

g -C "$H/FLUXRAKER" remote set-url origin "file://user:secret@$UP/fluxraker.git" 2>/dev/null || true
api status
if grep -q "secret" "$OUT"; then fail "credentials visible in remote_url"; else pass "credentials stripped from remote_url"; fi
g -C "$H/FLUXRAKER" remote set-url origin "$UP/fluxraker.git"

g -C "$H/FLUXRAKER" remote set-url origin "$T/does-not-exist.git"
api refresh -- fluxraker
expect_rc 1 "refresh: a failed fetch does not report success"
expect_grep "fetch from" "$ERR" "refresh: error named on stderr"
g -C "$H/FLUXRAKER" remote set-url origin "$UP/fluxraker.git"
api refresh -- fluxraker
expect_rc 0 "refresh after the error is fixed"

# ==============================================================================
section "upgrade / rollback – git"
OLD_K="$(head_of "$H/klipper")"
: >"$T/pip.log"; : >"$T/systemctl.log"
api upgrade -- klipper
expect_rc 0 "upgrade -- klipper"
expect_eq "$(head_of "$H/klipper")" "$(git -C "$UP/klipper.git" rev-parse main)" "upgrade: HEAD = upstream"
expect_grep "klippy-requirements.txt" "$T/pip.log" "upgrade: pip on changed dependencies"
expect_grep "restart klipper" "$T/systemctl.log" "upgrade: service klipper restarted"
expect_grep "no-block" "$T/systemctl.log" "upgrade: restart without waiting"
expect_grep "rollback point saved" "$OUT" "upgrade: progress on stdout"
api status
expect_eq "$(js 'v["klipper"]["rollback_version"]')" "$(git -C "$H/klipper" describe --always --tags --long "$OLD_K")" "status: rollback_version = previous state"
expect_eq "$(js 'v["klipper"]["commits_behind_count"]')" "0" "status: up to date after upgrade"

: >"$T/pip.log"; : >"$T/systemctl.log"
api rollback -- klipper
expect_rc 0 "rollback -- klipper"
expect_eq "$(head_of "$H/klipper")" "$OLD_K" "rollback: HEAD = previous state"
expect_grep "klippy-requirements.txt" "$T/pip.log" "rollback: dependencies reverted"
expect_grep "restart klipper" "$T/systemctl.log" "rollback: service restarted"
api rollback -- klipper
expect_rc 0 "rollback twice: nothing to do"
expect_grep "already" "$OUT" "rollback twice: reports it"

echo "local" >>"$H/klipper/README"
api upgrade -- klipper
expect_rc 1 "upgrade refused with local changes"
expect_eq "$(head_of "$H/klipper")" "$OLD_K" "local changes: HEAD unchanged"
git -C "$H/klipper" checkout -q -- README

g -C "$H/klipper" commit -q --allow-empty -m "local commit"
LOCAL_K="$(head_of "$H/klipper")"
api upgrade -- klipper
expect_rc 1 "upgrade refused without fast-forward"
expect_eq "$(head_of "$H/klipper")" "$LOCAL_K" "no fast-forward: HEAD unchanged"
git -C "$H/klipper" reset -q --hard "$OLD_K"

echo 1 >"$T/systemctl.rc"
api upgrade -- klipper
expect_rc 1 "restart not possible: exit 1"
expect_grep "could not restart" "$OUT" "restart not possible: named"
expect_grep "systemctl --no-block restart klipper" "$T/sudo.log" "restart: sudo -n as the second route"
if [[ -n "${KATANA_RUST_BIN:-}" ]]; then
    expect_eq "$(tail -1 "$T/sudo.log")" "-n -k -- systemctl --no-block restart klipper" "restart: exact passwordless sudoers command without cached credentials"
fi
rm -f "$T/systemctl.rc"
api rollback -- klipper
expect_rc 0 "rollback after a failed restart"

# ==============================================================================
section "Build step, automatic rollback, interruption"
push_commit fluxraker src/main.rs "fn main() {}" "FLUXRAKER new"
OLD_F="$(head_of "$H/FLUXRAKER")"
api upgrade -- fluxraker
expect_rc 1 "fluxraker without build step: upgrade blocked"
expect_eq "$(head_of "$H/FLUXRAKER")" "$OLD_F" "fluxraker without build step: unchanged"

# The build fails only on the new state (src/main.rs only exists there): the
# automatic rollback has to build the old state again.
write_conf "[fluxraker]
build = if [ -f src/main.rs ]; then exit 3; fi; echo old-built >> $T/build.log
service = fluxraker@pi"
: >"$T/systemctl.log"; : >"$T/build.log"
api upgrade -- fluxraker
expect_rc 1 "build step fails: exit 1"
expect_eq "$(head_of "$H/FLUXRAKER")" "$OLD_F" "build step fails: rolled back automatically"
expect_grep "old-built" "$T/build.log" "automatic rollback builds the old state"
expect_grep "previous state restored" "$OUT" "automatic rollback reported"
if [[ -s "$T/systemctl.log" ]]; then fail "no restart after automatic rollback"; else pass "no restart after automatic rollback"; fi

write_conf "[fluxraker]
build = echo built >> $T/build.log
service = fluxraker@pi"
api upgrade -- fluxraker
expect_rc 0 "build step succeeds"
expect_grep "built" "$T/build.log" "build step executed"
expect_grep "restart fluxraker@pi" "$T/systemctl.log" "service from update.conf restarted"
api rollback -- fluxraker
expect_rc 0 "rollback -- fluxraker"
expect_eq "$(head_of "$H/FLUXRAKER")" "$OLD_F" "rollback fluxraker"

# Interruption in the middle of an upgrade (like FLUXRAKER's SIGKILL after a timeout)
write_conf "[fluxraker]
build = kill -KILL \$(readlink $H/.local/state/katana/update/lock)
service = fluxraker@pi"
{ api upgrade -- fluxraker; } 2>/dev/null   # suppresses the shell's "Killed" message
expect_eq "$RC" "137" "interruption by SIGKILL simulated"
if [[ -L "$H/.local/state/katana/update/lock" ]]; then pass "interruption leaves the lock behind"; else fail "interruption leaves the lock behind"; fi
write_conf "[fluxraker]
build = true"
api rollback -- fluxraker
expect_rc 0 "rollback after interruption (stale lock, phase started)"
expect_eq "$(head_of "$H/FLUXRAKER")" "$OLD_F" "rollback after interruption: previous state"
expect_grep "stale lock" "$ERR" "stale lock reported"

# Busy: lock held by a live process
SD="$H/.local/state/katana/update"
ln -s $$ "$SD/lock"
api upgrade -- fluxraker
expect_rc 1 "busy: second run refused"
expect_grep "busy" "$ERR" "busy: reported"
if [[ "$(readlink "$SD/lock")" == "$$" ]]; then pass "busy: foreign lock left untouched"; else fail "busy: foreign lock removed"; fi
rm -f "$SD/lock"
# Stale lock, but another run is reclaiming it right now: do not touch
sh -c 'exit 0' & DEAD=$!; wait "$DEAD"
ln -s "$DEAD" "$SD/lock"; ln -s $$ "$SD/lock.reclaim"
api upgrade -- fluxraker
expect_rc 1 "reclaim mutex held: refused"
if [[ -L "$SD/lock" ]]; then pass "reclaim mutex held: lock not removed"; else fail "reclaim mutex held: lock removed"; fi
rm -f "$SD/lock" "$SD/lock.reclaim"

# The rollback itself was interrupted: HEAD is already at the target, follow-up
# steps are still missing. Another rollback must run them, not report "already".
write_conf "[fluxraker]
build = echo caught-up >> $T/build.log
service = fluxraker@pi"
api upgrade -- fluxraker
expect_rc 0 "setup: upgrade fluxraker"
NEW_F="$(head_of "$H/FLUXRAKER")"
expect_eq "$NEW_F" "$(git -C "$UP/fluxraker.git" rev-parse main)" "setup: fluxraker at the new state"
git -C "$H/FLUXRAKER" reset -q --hard "$OLD_F"
sed -i.bak 's/^phase=.*/phase=rolling_back/' "$SD/fluxraker.rollback" && rm -f "$SD/fluxraker.rollback.bak"
: >"$T/build.log"; : >"$T/systemctl.log"
api rollback -- fluxraker
expect_rc 0 "interrupted rollback is completed"
expect_grep "caught-up" "$T/build.log" "interrupted rollback: build step re-run"
expect_grep "restart fluxraker@pi" "$T/systemctl.log" "interrupted rollback: service restarted"
api rollback -- fluxraker
expect_grep "already" "$OUT" "afterwards: already at the rollback state"

# Interrupted upgrade with changes made afterwards: patch instead of loss
api upgrade -- fluxraker
sed -i.bak 's/^phase=.*/phase=started/' "$SD/fluxraker.rollback" && rm -f "$SD/fluxraker.rollback.bak"
echo "by hand after the interruption" >>"$H/FLUXRAKER/README"
echo "staged" >>"$H/FLUXRAKER/src/main.rs"; git -C "$H/FLUXRAKER" add src/main.rs
api rollback -- fluxraker
expect_rc 0 "interruption + local change: rollback"
expect_eq "$(head_of "$H/FLUXRAKER")" "$OLD_F" "interruption + local change: previous state"
SAVED="$(find "$SD" -maxdepth 1 -type d -name 'fluxraker.preserved-*' | head -n 1)"
if [[ -n "$SAVED" ]] && grep -q "by hand after the interruption" "$SAVED/worktree.patch"; then pass "unstaged change saved"; else fail "unstaged change not saved"; fi
if [[ -n "$SAVED" ]] && grep -q "staged" "$SAVED/staged.patch"; then pass "staged change saved separately"; else fail "staged change not saved"; fi
rm -rf "$SAVED"

# Interruption, then an untracked file at a path that the target state tracks
git -C "$WK/fluxraker" rm -q README && g -C "$WK/fluxraker" commit -q -m "Remove README" && g -C "$WK/fluxraker" push -q origin main
api upgrade -- fluxraker
expect_rc 0 "setup: upgrade without README"
sed -i.bak 's/^phase=.*/phase=started/' "$SD/fluxraker.rollback" && rm -f "$SD/fluxraker.rollback.bak"
echo "own note" >"$H/FLUXRAKER/README"
api rollback -- fluxraker
expect_rc 0 "colliding untracked file: rollback"
SAVED="$(find "$SD" -maxdepth 1 -type d -name 'fluxraker.preserved-*' | head -n 1)"
if [[ -n "$SAVED" ]] && grep -q "own note" "$SAVED/untracked/README" 2>/dev/null; then pass "colliding untracked file saved"; else fail "colliding untracked file not saved"; fi
# A young index.lock (git operation in progress) is left alone
api upgrade -- fluxraker
sed -i.bak 's/^phase=.*/phase=started/' "$SD/fluxraker.rollback" && rm -f "$SD/fluxraker.rollback.bak"
: >"$H/FLUXRAKER/.git/index.lock"
api rollback -- fluxraker
expect_rc 1 "young index.lock: rollback waits"
if [[ -e "$H/FLUXRAKER/.git/index.lock" ]]; then pass "young index.lock stays in place"; else fail "young index.lock removed"; fi
touch -t 202001010000 "$H/FLUXRAKER/.git/index.lock"
echo 0 >"$T/pgrep.rc"
api rollback -- fluxraker
expect_rc 1 "old index.lock with a running git: refused"
echo 3 >"$T/pgrep.rc"
api rollback -- fluxraker
expect_rc 1 "failed process enumeration: refused"
expect_grep "pgrep" "$OUT" "failed process enumeration: reason named"
if [[ -f "$H/FLUXRAKER/.git/index.lock" ]]; then pass "uncertain index.lock stays in place"; else fail "uncertain index.lock removed"; fi
rm -f "$T/pgrep.rc"
api rollback -- fluxraker
expect_rc 0 "old index.lock: moved aside, rollback runs"
expect_eq "$(head_of "$H/FLUXRAKER")" "$OLD_F" "old index.lock: previous state"
if find "$SD" -name 'fluxraker.index.lock.*' | grep -q .; then pass "index.lock kept instead of deleted"; else fail "index.lock not kept"; fi

# ==============================================================================
section "web (HORIZON)"
mkdir "$H/.horizon.katana-stage.foreign"
echo keep >"$H/.horizon.katana-stage.foreign/private"
echo v0.2.0 >"$REL/LATEST"
api refresh -- horizon
expect_rc 0 "refresh -- horizon"
expect_eq "$(js 'v["horizon"]["remote_version"]')" "v0.2.0" "refresh: remote_version"
api upgrade -- horizon
expect_rc 0 "upgrade -- horizon"
expect_eq "$(cat "$H/.horizon.katana-stage.foreign/private")" "keep" "upgrade preserves stages from other runs"
expect_eq "$(cat "$H/horizon/.version")" "v0.2.0" "upgrade: new bundle active"
expect_eq "$(cat "$H/horizon.old/.version")" "v0.1.0" "upgrade: old state in horizon.old"
api status
expect_eq "$(js 'v["horizon"]["rollback_version"]')" "v0.1.0" "status: horizon rollback_version"
api rollback -- horizon
expect_rc 0 "rollback -- horizon"
expect_eq "$(cat "$H/horizon/.version")" "v0.1.0" "rollback: old state active"

echo "0000000000000000000000000000000000000000000000000000000000000000  horizon.zip" >"$REL/download/v0.2.0/horizon.zip.sha256"
api upgrade -- horizon
expect_rc 1 "wrong checksum: refused"
expect_eq "$(cat "$H/horizon/.version")" "v0.1.0" "wrong checksum: nothing changed"
(cd "$REL/download/v0.2.0" && shasum -a 256 horizon.zip >horizon.zip.sha256)

# An archive containing a symbolic link is rejected
mkdir -p "$T/bundle-evil" "$REL/download/v0.3.0"
echo "<html>evil</html>" >"$T/bundle-evil/index.html"; echo v0.3.0 >"$T/bundle-evil/.version"
ln -s "$T/victim" "$T/bundle-evil/.horizon-install"
(cd "$T/bundle-evil" && zip -q -y -r "$REL/download/v0.3.0/horizon.zip" index.html .version .horizon-install)
(cd "$REL/download/v0.3.0" && shasum -a 256 horizon.zip >horizon.zip.sha256)
echo v0.3.0 >"$REL/LATEST"
api upgrade -- horizon
expect_rc 1 "archive with symlink: refused"
if [[ -e "$T/victim" ]]; then fail "archive with symlink: file written outside"; else pass "archive with symlink: nothing written outside"; fi
expect_eq "$(cat "$H/horizon/.version")" "v0.1.0" "archive with symlink: bundle unchanged"
echo v0.2.0 >"$REL/LATEST"

# A failing rename inside the swap must fail the upgrade and leave the previous
# state in place. update-api runs these steps under `|| rc=1`, where errexit is
# off, so this proves the explicit checks. The mv wrapper fails once, for the
# destination named in $T/mv.fail; the restore that follows succeeds.
cat >"$BIN/mv" <<EOF
#!/bin/bash
if [[ -f "$T/mv.fail" && "\${!#}" == "\$(cat "$T/mv.fail")" ]]; then rm -f "$T/mv.fail"; exit 1; fi
exec /bin/mv "\$@"
EOF
chmod +x "$BIN/mv"
# Native renames bypass PATH. Replace the selected directory during download
# with an identical copy and require the release binary to preserve both
# versions. The Rust filesystem recorder fails each rename after publication
# begins and verifies the recovery path separately.
if [[ -n "${KATANA_RUST_BIN:-}" ]]; then
    cat >"$BIN/curl" <<EOF
#!/bin/bash
if [[ -f "$T/mv.fail" ]]; then
    dst="\$(cat "$T/mv.fail")"
    rm "$T/mv.fail" || exit 1
    /bin/mv "\$dst" "\$dst.fixture-original" || exit 1
    cp -R "\$dst.fixture-original" "\$dst" || exit 1
fi
exec "$(command -v curl)" "\$@"
EOF
    chmod +x "$BIN/curl"
fi
printf '%s' "$H/horizon" >"$T/mv.fail"
api upgrade -- horizon
expect_rc 1 "swap: new bundle cannot be moved in -> failure"
expect_eq "$(cat "$H/horizon/.version")" "v0.1.0" "swap failure: previous bundle restored"
expect_eq "$(cat "$H/horizon.old/.version")" "v0.2.0" "swap failure: horizon.old restored"
printf '%s' "$H/horizon.old" >"$T/mv.fail"
api upgrade -- horizon
expect_rc 1 "swap: current bundle cannot be moved aside -> failure"
expect_eq "$(cat "$H/horizon/.version")" "v0.1.0" "swap failure (aside): bundle unchanged"
expect_eq "$(cat "$H/horizon.old/.version")" "v0.2.0" "swap failure (aside): horizon.old unchanged"
rm -f "$T/mv.fail" "$BIN/mv" "$BIN/curl"

# Rollback swap interrupted after the second rename (journal present)
api upgrade -- horizon
expect_rc 0 "setup: horizon v0.2.0"
SW="$(mktemp -d "$H/.horizon.katana-swap.XXXXXX")"
mv "$H/horizon" "$SW/bundle"; mv "$H/horizon.old" "$H/horizon"
printf 'swap=%s\n' "$SW" >"$H/.local/state/katana/update/horizon.webswap"
api status
expect_grep "interrupted" "$OUT" "status reports the interrupted swap"
api rollback -- horizon
expect_rc 0 "rollback after an interrupted rollback swap"
expect_grep "completed interrupted" "$OUT" "interrupted swap is completed"
expect_eq "$(cat "$H/horizon/.version")" "v0.1.0" "completed rollback: v0.1.0 active (no second swap)"
expect_eq "$(cat "$H/horizon.old/.version")" "v0.2.0" "completed rollback: v0.2.0 in .old"

# Swap interrupted between the two renames
mv "$H/horizon" "$H/horizon.old.tmp"; rm -rf "$H/horizon.old"; mv "$H/horizon.old.tmp" "$H/horizon.old"
api rollback -- horizon
expect_rc 0 "rollback after an interrupted swap"
expect_eq "$(cat "$H/horizon/.version")" "v0.1.0" "interrupted swap: bundle back in place"

# ==============================================================================
section "upgrade without a name, KATANA updates itself"
printf '\n# new line from upstream\n' >>"$WK/katana/modules/system/update_api.sh"
g -C "$WK/katana" commit -q -am "Change update-api"
g -C "$WK/katana" push -q origin main
write_conf "[fluxraker]
enabled = no"
api upgrade
expect_rc 0 "upgrade (all)"
expect_eq "$(head_of "$H/klipper")" "$(git -C "$UP/klipper.git" rev-parse main)" "all: klipper up to date"
expect_eq "$(head_of "$H/KATANA")" "$(git -C "$UP/katana.git" rev-parse main)" "all: KATANA up to date (self-update)"
expect_eq "$(cat "$H/horizon/.version")" "v0.2.0" "all: horizon up to date"
LAST="$(grep "updated to" "$OUT" | tail -n 1)"
if [[ "$LAST" == katana:* ]]; then pass "KATANA is updated as the last component"; else fail "KATANA not last: $LAST"; fi
api status
json_only "status after self-update"
expect_eq "$(js '"fluxraker" in v')" "false" "enabled = no hides the component"
api rollback -- katana
expect_rc 0 "rollback -- katana"

# ==============================================================================
section "Kalico"
mkdir -p "$UP/KalicoCrew"
g clone -q --bare "$UP/klipper.git" "$UP/KalicoCrew/kalico.git"
g clone -q "$UP/KalicoCrew/kalico.git" "$H/kalico_repo"
rm "$H/klipper"; ln -s "$H/kalico_repo" "$H/klipper"
api status
expect_eq "$(js 'v["klipper"]["engine"]')" "kalico" "Kalico detected as engine"
expect_eq "$(js 'v["klipper"]["owner"]')" "KalicoCrew" "Kalico: owner from remote_url"

# ==============================================================================
echo ""
echo "Result: $PASS passed, $FAIL failed"
[[ "$FAIL" -eq 0 ]]
