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

expected="$(printf '    %s\n' 127.0.0.1 ::1 192.0.2.0/24 198.51.100.32/27 2001:db8::/56 fd01:2:3:4::/64)"
do_install_moonraker
conf="$HOME/printer_data/config/moonraker.conf"
actual="$(sed -n '/^trusted_clients =$/,/^cors_domains =$/p' "$conf" | sed '1d;$d')"
[[ "$actual" == "$expected" ]]
[[ "$(cat "$fixture/calls")" == $'-j -4 route show default\n-j addr show dev lan0' ]]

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
