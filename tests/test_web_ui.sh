#!/usr/bin/env bash
# ==============================================================================
# KATANA — WEB UI MODULE BEHAVIOUR TEST (modules/ui/install_ui.sh)
# ------------------------------------------------------------------------------
# Covers what the headless test cannot reach without network or root:
#
#   1. the release-checksum path (HORIZON: horizon.zip.sha256 of the pinned
#      release), with the download replaced by a local fixture lookup
#   2. failing steps inside the bundle swap (errexit does not protect them)
#   3. nginx port selection and the Debian 'default' site
#   4. HORIZON removal: only managed bundles, never a developer checkout
#
# Everything runs below a mktemp prefix: HOME, the nginx directory
# (KATANA_NGINX_DIR) and the update state. sudo runs the command unprivileged
# inside that prefix; nginx, systemctl, chown and dpkg-query are stubs. Nothing
# outside the prefix is read or written, no package or service is touched.
#
# Exit 0 = all green, exit 1 = at least one failure.
# ==============================================================================

# Assertions read variables set inside stubs and helper functions.
# shellcheck disable=SC2034
set -uo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)" || exit 1

PASS=0; FAIL=0
pass() { echo "  [PASS] $1"; PASS=$((PASS + 1)); }
fail() { echo "  [FAIL] $1"; FAIL=$((FAIL + 1)); }

for tool in unzip zip md5sum; do
    if ! command -v "$tool" >/dev/null 2>&1; then
        echo "  [SKIP] '$tool' not available — web UI test skipped."
        exit 0
    fi
done

ROOT="$(mktemp -d "${TMPDIR:-/tmp}/katana-webui-test.XXXXXX")" || exit 1
trap 'rm -rf "$ROOT"' EXIT

sha256_cmd() {
    if command -v sha256sum >/dev/null 2>&1; then sha256sum "$@"; else shasum -a 256 "$@"; fi
}

# --- the module under test, with a pin file of our own ------------------------
# KATANA_ROOT points at a scratch copy so the pin file can name a HORIZON
# release that does not exist upstream.
KROOT="$ROOT/katana"
mkdir -p "$KROOT/configs" "$KROOT/core" "$KROOT/modules/ui" || exit 1
cp "$REPO_ROOT/core/logging.sh" "$REPO_ROOT/core/interaction.sh" "$REPO_ROOT/core/integrity.sh" \
   "$KROOT/core/" || exit 1
cp "$REPO_ROOT/modules/ui/install_ui.sh" "$KROOT/modules/ui/" || exit 1
cat > "$KROOT/configs/ui_versions.conf" <<'PIN'
mainsail    mainsail-crew/mainsail  mainsail.zip   v2.19.0   c4d9d96f89851c6ae0709c2f20725447f3fe8c57cf193869b0083441bd93378a
fluidd      fluidd-core/fluidd      fluidd.zip     v1.38.1   eea2b7e95dbe4b1ddec4fc97547a36fd8aeac411070ad86f6cd77d67ddb57bc6
horizon     Extrutex/HORIZON        horizon.zip    v0.1.0    release
PIN
export KATANA_ROOT="$KROOT"
export LOG_FILE="$ROOT/katana.log"
export KATANA_NONINTERACTIVE=1

# shellcheck source=../core/logging.sh
source "$KROOT/core/logging.sh" || exit 1
# shellcheck source=../core/interaction.sh
source "$KROOT/core/interaction.sh" || exit 1
# shellcheck source=../core/integrity.sh
source "$KROOT/core/integrity.sh" || exit 1
# shellcheck source=../modules/ui/install_ui.sh
source "$KROOT/modules/ui/install_ui.sh" || exit 1
draw_header() { :; }
draw_success() { printf 'SUCCESS: %s\n' "$*"; }

# --- stubs --------------------------------------------------------------------
sudo() { "$@"; }
systemctl() { printf 'systemctl %s\n' "$*" >> "$ROOT/calls.log"; return "${STUB_SYSTEMCTL_RC:-0}"; }
nginx() { return 0; }
chown() { return 0; }
# dpkg's conffile record for sites-available/default: the md5 of the file the
# test calls "the package version".
dpkg-query() {
    printf ' /etc/nginx/sites-available/default %s\n' "$STUB_DEFAULT_MD5"
}

# Releases are served from $ROOT/release/<asset> instead of GitHub.
katana_fetch_url() {
    local src="$ROOT/release/${1##*/}"
    [ -f "$src" ] || return 1
    cp "$src" "$2"
}

new_home() {
    HOME="$ROOT/home-$1"
    rm -rf "$HOME"
    mkdir -p "$HOME" || exit 1
    export HOME
    export KATANA_NGINX_DIR="$ROOT/nginx-$1"
    rm -rf "$KATANA_NGINX_DIR"
    mkdir -p "$KATANA_NGINX_DIR/sites-available" "$KATANA_NGINX_DIR/sites-enabled" || exit 1
    : > "$ROOT/calls.log"
}

echo ""
echo "═══ WEB UI MODULE ═══"

# ------------------------------------------------------------------------------
echo ""
echo "  ─── 1. HORIZON release checksum (horizon.zip.sha256) ───"
mkdir -p "$ROOT/bundle" "$ROOT/release"
echo '<html>horizon</html>' > "$ROOT/bundle/index.html"
( cd "$ROOT/bundle" && zip -qr "$ROOT/horizon-good.zip" . ) || exit 1

release() {   # release <zip> <sumfile content | "none">
    rm -f "$ROOT/release/horizon.zip" "$ROOT/release/horizon.zip.sha256"
    cp "$1" "$ROOT/release/horizon.zip"
    if [ "$2" = "auto" ]; then
        ( cd "$ROOT/release" && sha256_cmd horizon.zip > horizon.zip.sha256 )
    elif [ "$2" != "none" ]; then
        printf '%s\n' "$2" > "$ROOT/release/horizon.zip.sha256"
    fi
}

new_home h-ok; release "$ROOT/horizon-good.zip" auto
rc=0; install_web_ui_bundle horizon "$HOME/horizon" > "$ROOT/out" 2>&1 || rc=$?
if [ "$rc" -eq 0 ] && [ -f "$HOME/horizon/index.html" ] && [ -f "$HOME/horizon/.horizon-install" ] \
        && [ "$(cat "$HOME/horizon/.version")" = "v0.1.0" ]; then
    pass "pinned release with matching .sha256: installed, marker and .version written"
else
    fail "pinned release with matching .sha256 failed (rc=$rc)"; tail -5 "$ROOT/out"
fi

new_home h-nosum; release "$ROOT/horizon-good.zip" none
rc=0; install_web_ui_bundle horizon "$HOME/horizon" > "$ROOT/out" 2>&1 || rc=$?
if [ "$rc" -ne 0 ] && [ ! -e "$HOME/horizon" ] && grep -q "cannot retrieve checksum" "$ROOT/out"; then
    pass "release without .sha256: refused, nothing installed"
else
    fail "release without .sha256 was not refused (rc=$rc)"
fi

new_home h-badsum; release "$ROOT/horizon-good.zip" "$(printf '%064d' 0)  horizon.zip"
rc=0; install_web_ui_bundle horizon "$HOME/horizon" > "$ROOT/out" 2>&1 || rc=$?
if [ "$rc" -ne 0 ] && [ ! -e "$HOME/horizon" ] && grep -q "SHA-256 mismatch" "$ROOT/out"; then
    pass "release with a wrong .sha256: refused before extraction"
else
    fail "release with a wrong .sha256 was not refused (rc=$rc)"
fi

new_home h-devcheckout; release "$ROOT/horizon-good.zip" auto
mkdir -p "$HOME/horizon/.git" "$HOME/horizon/src" && echo 'work' > "$HOME/horizon/src/app.tsx"
rc=0; install_web_ui_bundle horizon "$HOME/horizon" > "$ROOT/out" 2>&1 || rc=$?
if [ "$rc" -ne 0 ] && [ -f "$HOME/horizon/src/app.tsx" ] && [ ! -e "$HOME/horizon/index.html" ] \
        && [ -z "$(find "$HOME" -maxdepth 1 -name 'horizon.replaced.*')" ]; then
    pass "a developer checkout at ~/horizon is not replaced by an install"
else
    fail "install touched a developer checkout at ~/horizon (rc=$rc)"
fi

# ------------------------------------------------------------------------------
echo ""
echo "  ─── 2. failing steps inside the bundle swap ───"
mkdir -p "$ROOT/msbundle"
echo '<html>mainsail-new</html>' > "$ROOT/msbundle/index.html"
( cd "$ROOT/msbundle" && zip -qr "$ROOT/release/mainsail.zip" . ) || exit 1
export KATANA_MAINSAIL_URL="file://$ROOT/release/mainsail.zip"
KATANA_MAINSAIL_SHA256="$(sha256_cmd "$ROOT/release/mainsail.zip" | cut -d' ' -f1)"
export KATANA_MAINSAIL_SHA256

old_mainsail() { mkdir -p "$HOME/mainsail" && echo '<html>mainsail-old</html>' > "$HOME/mainsail/index.html"; }

# Moving the current installation aside fails. Before the fix, the next rename
# moved the new bundle INTO the old directory and the run reported success.
new_home swap-aside; old_mainsail
mv() {
    if [ "$1" = "$HOME/mainsail" ]; then return 1; fi
    command mv "$@"
}
rc=0; install_web_ui_bundle mainsail "$HOME/mainsail" > "$ROOT/out" 2>&1 || rc=$?
unset -f mv
if [ "$rc" -ne 0 ] && grep -q "mainsail-old" "$HOME/mainsail/index.html" \
        && [ -z "$(find "$HOME/mainsail" -mindepth 1 -type d)" ]; then
    pass "failed move-aside: run fails, old install intact, nothing moved into it"
else
    fail "failed move-aside was not handled (rc=$rc)"
    find "$HOME/mainsail" | sed 's/^/        /'
fi

# Moving the new bundle in fails: the previous installation is restored.
new_home swap-in; old_mainsail
mv() {
    case "$1" in */payload) return 1 ;; esac
    command mv "$@"
}
rc=0; install_web_ui_bundle mainsail "$HOME/mainsail" > "$ROOT/out" 2>&1 || rc=$?
unset -f mv
if [ "$rc" -ne 0 ] && grep -q "mainsail-old" "$HOME/mainsail/index.html" \
        && [ -z "$(find "$HOME" -maxdepth 1 -name 'mainsail.replaced.*')" ]; then
    pass "failed move-in: run fails, previous installation restored"
else
    fail "failed move-in was not handled (rc=$rc)"
fi

# The staging directory cannot be created.
new_home staging; old_mainsail
mktemp() { return 1; }
rc=0; install_web_ui_bundle mainsail "$HOME/mainsail" > "$ROOT/out" 2>&1 || rc=$?
unset -f mktemp
if [ "$rc" -ne 0 ] && grep -q "mainsail-old" "$HOME/mainsail/index.html" \
        && grep -q "staging directory" "$ROOT/out"; then
    pass "failed mktemp: run fails with a reason, old install intact"
else
    fail "failed mktemp was not handled (rc=$rc)"
fi

# Happy path still works with all of the above in place.
new_home swap-ok; old_mainsail
rc=0; install_web_ui_bundle mainsail "$HOME/mainsail" > "$ROOT/out" 2>&1 || rc=$?
if [ "$rc" -eq 0 ] && grep -q "mainsail-new" "$HOME/mainsail/index.html"; then
    pass "regular reinstall replaces the bundle"
else
    fail "regular reinstall failed (rc=$rc)"
fi
unset KATANA_MAINSAIL_URL KATANA_MAINSAIL_SHA256

# ------------------------------------------------------------------------------
echo ""
echo "  ─── 3. nginx: ports and Debian's default site ───"
DEBIAN_DEFAULT='server {
	listen 80 default_server;
	listen [::]:80 default_server;
	root /var/www/html;
	server_name _;
}'
# debian_default <case> [modified]
debian_default() {
    printf '%s\n' "$DEBIAN_DEFAULT" > "$KATANA_NGINX_DIR/sites-available/default"
    STUB_DEFAULT_MD5="$(md5sum < "$KATANA_NGINX_DIR/sites-available/default" | cut -d' ' -f1)"
    if [ "${1:-}" = "modified" ]; then
        printf '# local change\n' >> "$KATANA_NGINX_DIR/sites-available/default"
    fi
    ln -s ../sites-available/default "$KATANA_NGINX_DIR/sites-enabled/default"
}
port_of() { awk '$1 == "listen" { sub(/;$/, "", $2); print $2; exit }' "$KATANA_NGINX_DIR/sites-available/$1"; }
web_root() { mkdir -p "$HOME/$1" && echo x > "$HOME/$1/index.html"; }

new_home ng-fresh; debian_default; web_root mainsail
rc=0; setup_nginx mainsail > "$ROOT/out" 2>&1 || rc=$?
if [ "$rc" -eq 0 ] && [ "$(port_of mainsail)" = "80" ] \
        && [ ! -e "$KATANA_NGINX_DIR/sites-enabled/default" ] \
        && [ -f "$KATANA_NGINX_DIR/sites-available/default" ]; then
    pass "fresh Pi OS: unmodified Debian default disabled (file kept), first UI on port 80"
else
    fail "fresh Pi OS: first UI on port $(port_of mainsail), rc=$rc"; tail -5 "$ROOT/out"
fi

rc=0; setup_nginx mainsail > "$ROOT/out" 2>&1 || rc=$?
if [ "$rc" -eq 0 ] && [ "$(port_of mainsail)" = "80" ]; then
    pass "reinstall keeps port 80 (own vhost excluded from the port search)"
else
    fail "reinstall moved the UI to port $(port_of mainsail)"
fi

web_root fluidd
rc=0; setup_nginx fluidd > "$ROOT/out" 2>&1 || rc=$?
if [ "$rc" -eq 0 ] && [ "$(port_of fluidd)" = "81" ] && [ "$(port_of mainsail)" = "80" ]; then
    pass "second UI goes to port 81, the first stays on 80"
else
    fail "second UI on port $(port_of fluidd), first on $(port_of mainsail)"
fi

new_home ng-modified; debian_default modified; web_root mainsail
rc=0; setup_nginx mainsail > "$ROOT/out" 2>&1 || rc=$?
if [ "$rc" -eq 0 ] && [ -L "$KATANA_NGINX_DIR/sites-enabled/default" ] && [ "$(port_of mainsail)" = "81" ] \
        && grep -q "REFUSED: 'overwrite'" "$ROOT/out"; then
    pass "modified default: unattended run asks, is refused, keeps it; UI on the next free port"
else
    fail "modified default handled wrongly (rc=$rc, port $(port_of mainsail))"
fi

new_home ng-modified-ok; debian_default modified; web_root mainsail
rc=0; KATANA_ALLOW_DESTRUCTIVE=overwrite setup_nginx mainsail > "$ROOT/out" 2>&1 || rc=$?
if [ "$rc" -eq 0 ] && [ ! -e "$KATANA_NGINX_DIR/sites-enabled/default" ] && [ "$(port_of mainsail)" = "80" ]; then
    pass "modified default with explicit consent: disabled, UI on port 80"
else
    fail "modified default with consent not disabled (rc=$rc, port $(port_of mainsail))"
fi

new_home ng-nodpkg; debian_default; web_root mainsail; STUB_DEFAULT_MD5=""
rc=0; setup_nginx mainsail > "$ROOT/out" 2>&1 || rc=$?
if [ "$rc" -eq 0 ] && [ -L "$KATANA_NGINX_DIR/sites-enabled/default" ] && [ "$(port_of mainsail)" = "81" ]; then
    pass "no dpkg record: default counts as modified and is not disabled silently"
else
    fail "default disabled without a package record (rc=$rc)"
fi

# conf.d/*.conf is included by nginx.conf as well: a default_server there
# holds port 80 just like a site would.
new_home ng-confd; web_root mainsail
mkdir -p "$KATANA_NGINX_DIR/conf.d"
printf 'server {\n    listen 80 default_server;\n}\n' > "$KATANA_NGINX_DIR/conf.d/legacy.conf"
rc=0; setup_nginx mainsail > "$ROOT/out" 2>&1 || rc=$?
if [ "$rc" -eq 0 ] && [ "$(port_of mainsail)" = "81" ]; then
    pass "conf.d/*.conf listening on 80 is respected: UI on port 81"
else
    fail "conf.d listener ignored (rc=$rc, port $(port_of mainsail))"
fi

# A failing `nginx -t` must leave nginx exactly as it was: new link removed,
# vhost restored from its backup (or removed when there was none), Debian's
# default re-enabled, and the restored state passes `nginx -t` again.
nginx_state() {   # listing of the nginx dir: links with targets, files with md5
    ( cd "$KATANA_NGINX_DIR" && find . | LC_ALL=C sort | while IFS= read -r f; do
        case "$f" in *.bak) continue ;; esac
        if [ -L "$f" ]; then printf '%s -> %s\n' "$f" "$(readlink "$f")"
        elif [ -f "$f" ]; then printf '%s %s\n' "$f" "$(md5sum < "$f" | cut -d' ' -f1)"
        else printf '%s/\n' "$f"; fi
    done )
}
# nginx -t fails while the broken vhost is enabled, passes otherwise.
nginx_broken_when_enabled() {
    eval "nginx() { [ \"\$1\" = \"-t\" ] && [ -e \"\$KATANA_NGINX_DIR/sites-enabled/$1\" ] && return 1; return 0; }"
}

new_home ng-rollback-fresh; debian_default; web_root mainsail
before="$(nginx_state)"
nginx_broken_when_enabled mainsail
rc=0; setup_nginx mainsail > "$ROOT/out" 2>&1 || rc=$?
nginx() { return 0; }
if [ "$rc" -ne 0 ] && [ "$(nginx_state)" = "$before" ] && grep -q "restored to its previous state" "$ROOT/out"; then
    pass "nginx -t fails on a fresh host: new vhost removed, default re-enabled, state identical"
else
    fail "rollback after nginx -t failure incomplete (rc=$rc)"
    diff <(printf '%s\n' "$before") <(nginx_state) | sed 's/^/        /'
fi

new_home ng-rollback-reinstall; web_root mainsail
printf 'server {\n    listen 8080;\n    # previous, working vhost\n}\n' > "$KATANA_NGINX_DIR/sites-available/mainsail"
ln -s ../sites-available/mainsail "$KATANA_NGINX_DIR/sites-enabled/mainsail"
before="$(nginx_state)"
# Fails as soon as the vhost no longer is the previous one.
nginx() {
    if [ "$1" = "-t" ] && ! grep -q "previous, working vhost" "$KATANA_NGINX_DIR/sites-available/mainsail" 2>/dev/null; then
        return 1
    fi
    return 0
}
rc=0; setup_nginx mainsail > "$ROOT/out" 2>&1 || rc=$?
nginx() { return 0; }
if [ "$rc" -ne 0 ] && [ "$(nginx_state)" = "$before" ] && grep -q "restored to its previous state" "$ROOT/out"; then
    pass "nginx -t fails on a reinstall: previous vhost and link restored byte-identical"
else
    fail "reinstall rollback incomplete (rc=$rc)"
    diff <(printf '%s\n' "$before") <(nginx_state) | sed 's/^/        /'
fi

# nginx -t passes, but the service cannot start (port held by another
# program): the same full rollback.
new_home ng-rollback-start; debian_default; web_root mainsail
before="$(nginx_state)"
systemctl() {
    printf 'systemctl %s\n' "$*" >> "$ROOT/calls.log"
    case "$*" in "start nginx") return 1 ;; esac
    return 0
}
rc=0; setup_nginx mainsail > "$ROOT/out" 2>&1 || rc=$?
systemctl() { printf 'systemctl %s\n' "$*" >> "$ROOT/calls.log"; return "${STUB_SYSTEMCTL_RC:-0}"; }
if [ "$rc" -ne 0 ] && [ "$(nginx_state)" = "$before" ] && grep -q "restored to its previous state" "$ROOT/out" \
        && ! grep -q "Nginx configured for" "$ROOT/out"; then
    pass "nginx -t passes but start fails: full rollback, state identical, no success"
else
    fail "rollback after a failed nginx start incomplete (rc=$rc)"
    diff <(printf '%s\n' "$before") <(nginx_state) | sed 's/^/        /'
fi

# ------------------------------------------------------------------------------
echo ""
echo "  ─── 4. HORIZON removal ───"
state_dir() { printf '%s' "$HOME/.local/state/katana/update"; }

new_home rm-dev
mkdir -p "$HOME/horizon/.git" "$HOME/horizon/src" && echo 'work' > "$HOME/horizon/src/app.tsx"
rc=0; KATANA_ALLOW_DESTRUCTIVE=uninstall uninstall_horizon > "$ROOT/out" 2>&1 || rc=$?
if [ "$rc" -ne 0 ] && [ -f "$HOME/horizon/src/app.tsx" ] && ! grep -q "SUCCESS" "$ROOT/out"; then
    pass "developer checkout at ~/horizon survives an authorised uninstall, no success reported"
else
    fail "uninstall_horizon deleted a developer checkout or reported success (rc=$rc)"
fi

new_home rm-managed
for d in horizon horizon.old; do
    mkdir -p "$HOME/$d" && echo x > "$HOME/$d/index.html" && echo v0 > "$HOME/$d/.version"
done
mkdir -p "$(state_dir)" "$HOME/.horizon.katana-stage.abc123"
for f in remote rollback webswap; do echo x > "$(state_dir)/horizon.$f"; done
echo keep > "$(state_dir)/klipper.rollback"
echo vhost > "$KATANA_NGINX_DIR/sites-available/horizon"
ln -s ../sites-available/horizon "$KATANA_NGINX_DIR/sites-enabled/horizon"
rc=0; KATANA_ALLOW_DESTRUCTIVE=uninstall uninstall_horizon > "$ROOT/out" 2>&1 || rc=$?
if [ "$rc" -eq 0 ] && [ ! -e "$HOME/horizon" ] && [ ! -e "$HOME/horizon.old" ] \
        && [ -z "$(find "$(state_dir)" -name 'horizon.*')" ] && [ -f "$(state_dir)/klipper.rollback" ] \
        && [ ! -e "$HOME/.horizon.katana-stage.abc123" ] \
        && [ ! -e "$KATANA_NGINX_DIR/sites-available/horizon" ] && grep -q "SUCCESS" "$ROOT/out"; then
    pass "managed bundle: ~/horizon, ~/horizon.old, update state and vhost removed"
else
    fail "managed HORIZON removal incomplete (rc=$rc)"; tail -5 "$ROOT/out"
fi

new_home rm-sudofail
mkdir -p "$HOME/horizon" && echo x > "$HOME/horizon/index.html" && echo v0 > "$HOME/horizon/.version"
rc=0; STUB_SYSTEMCTL_RC=1 KATANA_ALLOW_DESTRUCTIVE=uninstall uninstall_horizon > "$ROOT/out" 2>&1 || rc=$?
if [ "$rc" -ne 0 ] && ! grep -q "SUCCESS" "$ROOT/out" && grep -q "nginx restart failed" "$ROOT/out"; then
    pass "failed nginx restart: error instead of success"
else
    fail "failed nginx restart still reported success (rc=$rc)"
fi

new_home rm-refused
mkdir -p "$HOME/horizon" && echo x > "$HOME/horizon/index.html" && echo v0 > "$HOME/horizon/.version"
rc=0; uninstall_horizon > "$ROOT/out" 2>&1 || rc=$?
if [ "$rc" -ne 0 ] && [ -f "$HOME/horizon/index.html" ]; then
    pass "unattended uninstall without consent: refused, bundle kept"
else
    fail "unattended uninstall without consent removed the bundle (rc=$rc)"
fi

# ------------------------------------------------------------------------------
echo ""
echo "  ─── 5. do_remove_ui ───"
new_home rmui-ok; web_root mainsail; web_root fluidd
for ui in mainsail fluidd; do
    echo vhost > "$KATANA_NGINX_DIR/sites-available/$ui"
    ln -s "../sites-available/$ui" "$KATANA_NGINX_DIR/sites-enabled/$ui"
done
rc=0; KATANA_ALLOW_DESTRUCTIVE=uninstall do_remove_ui > "$ROOT/out" 2>&1 || rc=$?
if [ "$rc" -eq 0 ] && [ ! -e "$HOME/mainsail" ] && [ ! -e "$HOME/fluidd" ] \
        && [ -z "$(ls -A "$KATANA_NGINX_DIR/sites-enabled")" ] && grep -q "SUCCESS" "$ROOT/out"; then
    pass "do_remove_ui removes both UIs and their vhosts"
else
    fail "do_remove_ui incomplete (rc=$rc)"
fi
new_home rmui-fail; web_root mainsail; web_root fluidd
rc=0; STUB_SYSTEMCTL_RC=1 KATANA_ALLOW_DESTRUCTIVE=uninstall do_remove_ui > "$ROOT/out" 2>&1 || rc=$?
if [ "$rc" -ne 0 ] && ! grep -q "SUCCESS" "$ROOT/out" && grep -q "uninstall incomplete" "$ROOT/out"; then
    pass "do_remove_ui: failed nginx restart -> error, no success message"
else
    fail "do_remove_ui reported success despite a failure (rc=$rc)"
fi
new_home rmui-rmfail; web_root mainsail; web_root fluidd
rm() { case "$*" in *"$HOME/fluidd"*) return 1 ;; esac; command rm "$@"; }
rc=0; KATANA_ALLOW_DESTRUCTIVE=uninstall do_remove_ui > "$ROOT/out" 2>&1 || rc=$?
unset -f rm
if [ "$rc" -ne 0 ] && ! grep -q "SUCCESS" "$ROOT/out" && grep -q "Cannot remove $HOME/fluidd" "$ROOT/out"; then
    pass "do_remove_ui: failed rm -> error, no success message"
else
    fail "do_remove_ui ignored a failed rm (rc=$rc)"
fi

# ------------------------------------------------------------------------------
echo ""
echo "  Passed: ${PASS}  |  Failed: ${FAIL}"
echo ""
[ "$FAIL" -eq 0 ]
