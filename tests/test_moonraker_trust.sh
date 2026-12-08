#!/usr/bin/env bash
# Exercise the fallback installer in a temporary instance with recording host commands.
set -euo pipefail
export KATANA_ROOT
KATANA_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
source "$KATANA_ROOT/modules/engine/install_klipper.sh"
unset KATANA_RUST_BIN KATANA_TRUSTED_CLIENTS
fixture="$(mktemp -d)"
trap 'rm -rf "$fixture"' EXIT
export HOME="$fixture/home" LOG_FILE="$fixture/log" TRUST_FIXTURE="$fixture"
export PATH="$fixture/bin:$PATH"
mkdir -p "$fixture/bin" "$HOME/moonraker" "$HOME/moonraker-env/bin"
cat > "$fixture/bin/ip" <<'STUB'
#!/bin/sh
echo "$*" >> "$TRUST_FIXTURE/calls"
case "$*" in
    "-j -4 route show default") cat "$TRUST_FIXTURE/routes" ;;
    "-j addr show dev lan0") cat "$TRUST_FIXTURE/addresses" ;;
    "-j -4 route show table all") cat "$KATANA_ROOT/rust/katana/tests/fixtures/moonraker-routes-v4.json" ;;
    "-j -6 route show table all") cat "$KATANA_ROOT/rust/katana/tests/fixtures/moonraker-routes-v6.json" ;;
    *) exit 91 ;;
esac
exit "${IP_EXIT:-0}"
STUB
printf '#!/bin/sh\nexit 0\n' > "$HOME/moonraker-env/bin/pip"
chmod +x "$fixture/bin/ip" "$HOME/moonraker-env/bin/pip"
cp "$KATANA_ROOT/rust/katana/tests/fixtures/moonraker-addresses.json" "$fixture/addresses"
echo '[{"dev":"lan0"},{"dev":"lan0"}]' > "$fixture/routes"
wait_for_apt_lock() { :; }
katana_apt_get() { :; }
sudo() { :; }
systemctl() { :; }
install_service_from_template() { :; }
log_info() { :; }
log_success() { :; }
log_error() { echo "$*" >&2; }
katana_moonraker_conf_valid() { return 0; }

expected="$(printf '    %s\n' 127.0.0.1 ::1 10.23.42.0/24 192.168.3.0/24 fd01:2:3:4::/64)"
do_install_moonraker 2>"$fixture/discovery-warning"
grep -Fq '2001:db8::/56, fc00::/6 not trusted automatically (public network) — use --trusted-clients / KATANA_TRUSTED_CLIENTS to allow' "$fixture/discovery-warning"
grep -Fq 'fd01:2:3:5::/64 not trusted automatically: conflicting route fd01:2:3:5:abcd::/80' "$fixture/discovery-warning"
conf="$HOME/printer_data/config/moonraker.conf"
actual="$(sed -n '/^trusted_clients =$/,/^cors_domains =$/p' "$conf" | sed '1d;$d')"
if [[ "$actual" != "$expected" ]]; then
    printf 'Unexpected trusted_clients in generated config:\n%s\n' "$actual" >&2
    exit 1
fi
[[ "$(cat "$fixture/calls")" == $'-j -4 route show default\n-j addr show dev lan0\n-j -4 route show table all\n-j -6 route show table all' ]]

cp "$conf" "$fixture/original"
: > "$fixture/calls"
KATANA_TRUSTED_CLIENTS=203.0.113.0/24 do_install_moonraker
cmp "$conf" "$fixture/original"
[[ ! -s "$fixture/calls" ]]
KATANA_TRUSTED_CLIENTS=203.0.113.0/24 do_install_moonraker "$HOME/second"
grep -Fxq '    203.0.113.0/24' "$HOME/second/config/moonraker.conf"
[[ ! -s "$fixture/calls" ]]

for value in '0.0.0.0/0' '::/0' '192.0.2.1/24' '192.0.2.0/24,' ''; do
    if KATANA_TRUSTED_CLIENTS="$value" do_install_moonraker "$HOME/invalid" 2>"$fixture/error"; then exit 1; fi
    grep -q KATANA_TRUSTED_CLIENTS "$fixture/error"
done
[[ ! -e "$HOME/invalid" ]]
for routes in '[]' '[{"dev":"lan0"},{"dev":"lan1"}]' 'invalid'; do
    echo "$routes" > "$fixture/routes"
    actual="$(katana_moonraker_trust config 2>"$fixture/error")"
    [[ "$actual" == $'    127.0.0.1\n    ::1' ]]
    grep -Fq '[authorization] trusted_clients' "$fixture/error"
    grep -Fq -- '--trusted-clients' "$fixture/error"
done
echo '[{"dev":"lan0"}]' > "$fixture/routes"
[[ "$(IP_EXIT=1 katana_moonraker_trust plan)" == *'localhost only (ip query failed)'* ]]
printf '{' > "$fixture/addresses"
[[ "$(katana_moonraker_trust plan)" == *'localhost only (invalid ip JSON)'* ]]
mkdir "$fixture/no-ip"
ln -s "$(command -v python3)" "$fixture/no-ip/python3"
[[ "$(PATH="$fixture/no-ip" katana_moonraker_trust plan)" == *'localhost only (ip unavailable'* ]]
printf '#!/bin/sh\nexec sleep 30\n' > "$fixture/bin/ip"
[[ "$(katana_moonraker_trust plan)" == *'query timed out)'* ]]
printf '#!/bin/sh\nexec head -c 262145 /dev/zero\n' > "$fixture/bin/ip"
[[ "$(katana_moonraker_trust plan)" == *'localhost only (ip output exceeds size limit)'* ]]

# Use a clean module tree so bytecode or log writes by the preview are visible.
source "$KATANA_ROOT/core/headless.sh"
source "$KATANA_ROOT/core/env_check.sh"
mkdir "$fixture/katana_core"
cp "$KATANA_ROOT"/katana_core/*.py "$fixture/katana_core/"
cd "$fixture"
export KATANA_ROOT="$fixture" LOG_FILE="$fixture/preview.log"
unset PYTHONDONTWRITEBYTECODE
export PYTHONPYCACHEPREFIX="$fixture/preview-cache"
mkdir "$PYTHONPYCACHEPREFIX"
sudo() { [[ "$*" == "-n -k true" ]]; }
assert_preview_wrote_nothing() {
    if [[ -e "$LOG_FILE" || -e "$fixture/katana_core/__pycache__" || -n "$(ls -A "$PYTHONPYCACHEPREFIX")" ]]; then
        echo "Config preview wrote a log or bytecode." >&2
        exit 1
    fi
}
plan="$(KATANA_TRUSTED_CLIENTS=192.0.2.0/24 run_headless_install minimal none 0 1)"
[[ "$plan" == *'keep existing moonraker.conf settings'* ]]
assert_preview_wrote_nothing
cmp "$conf" "$fixture/original"
mv "$conf" "$conf.original"
printf '[server]\nport = invalid\n' > "$conf"
plan="$(KATANA_TRUSTED_CLIENTS=192.0.2.0/24 headless_print_plan minimal none)"
[[ "$plan" == *'Trusted clients: 127.0.0.1, ::1, 192.0.2.0/24'* ]]
assert_preview_wrote_nothing
mv "$conf" "$fixture/invalid.conf"
plan="$(run_headless_install minimal none 0 1)"
[[ "$plan" == *'localhost only (ip output exceeds size limit)'* ]]
assert_preview_wrote_nothing
for destination in directory dangling; do
    case "$destination" in
        directory) mkdir "$conf" ;;
        dangling) ln -s "$conf.missing" "$conf" ;;
    esac
    if plan="$(headless_print_plan minimal none)"; then exit 1; fi
    [[ "$plan" == *'moonraker   BLOCKED: cannot create moonraker.conf'* ]]
    [[ "$plan" != *'Trusted clients:'* ]]
    if [[ -L "$conf" ]]; then unlink "$conf"; else rmdir "$conf"; fi
done
