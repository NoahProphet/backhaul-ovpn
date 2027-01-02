#!/usr/bin/env bash
# No root, real network changes, credential access, or service starts.
set -euo pipefail
[[ $EUID != 0 ]] || { echo 'Run tests as a regular account.' >&2; exit 1; }
cd "$(dirname "$0")"
bash -n install.sh
python3 -B - <<'PY'
import preflight as p
from unittest.mock import patch
from pathlib import Path
from tempfile import TemporaryDirectory

def blocked(fn, *args):
    try:
        fn(*args)
    except SystemExit:
        return
    raise AssertionError(f"{fn.__name__} should have stopped")

for address in ("127.0.0.1", "224.1.1.1", "0.0.0.0"):
    blocked(p.address, address)
assert p.address("192.0.2.10") == "192.0.2.10"
for role, addr in (("relay", "*:1080"), ("exit", "127.0.0.1:1080"), ("relay", "*:443"), ("relay", "[::]:8444"),
                   ("exit", "0.0.0.0:1194"), ("exit", "127.0.0.1:1194")):
    with patch.object(p, "run", return_value=f"tcp LISTEN 0 128 {addr} *:*"):
        blocked(p.check_sockets, role)
with patch.object(p, "run", side_effect=["udp UNCONN 0 0 *:1194 *:*", ""]):
    p.check_sockets("exit")
with patch.object(p, "run", return_value="-A DOCKER -p tcp --dport 440:450 -j DNAT"):
    blocked(p.check_firewall, "relay")
with patch.object(p, "run", return_value="-A POSTROUTING -s 10.84.44.0/24 -j MASQUERADE"):
    blocked(p.check_firewall, "exit")
blocked(p.check_routes, [{"dst":"10.84.0.0/16", "dev":"tun0"}])
p.check_routes([{"dst":"default"}, {"dst":"172.16.16.0/24"}])
with TemporaryDirectory() as tmp:
    proc=Path(tmp)
    (proc/"comm").write_text("backhaul")
    (proc/"cmdline").write_bytes(b"backhaul\0-c\0config.toml\0")
    (proc/"cwd").mkdir()
    config=proc/"cwd/config.toml"
    with patch.object(Path,"glob",return_value=[proc]):
        config.write_text('[server]\nports=["8000-8500=127.0.0.1:80"]')
        blocked(p.check_backhaul, "relay")
        config.write_text('[server]\nports=["8443=127.0.0.1:1194"]')
        p.check_backhaul("relay")
print("Preflight fixtures passed.")
PY

# Use the actual Bash functions against disposable paths and command doubles.
source ./install.sh
scratch=$(mktemp -d)
trap 'rm -rf "$scratch"' EXIT
base=$scratch/config
units=$scratch/units
mkdir "$units"
choose <<< $'iran\n192.0.2.10\n198.51.100.20'
[[ $role == relay && $dependency == relay8444-filter.service ]]
ip() { :; }
choose <<< $'germany\n192.0.2.10\n198.51.100.20\neth0'
[[ $role == exit && $dependency == vpn8444.service && $uplink == eth0 ]]
dependencies() { :; }
preflight() { echo "checked" >> "$scratch/events"; }
verify_import() { :; }
flock() { :; }
build() { echo build >> "$scratch/events"; }
prepare() { mkdir "$base"; owned_dir=true; }
systemctl() {
    echo "$*" >> "$scratch/events"
    if [[ $1 == start ]]; then return 1; fi
}
iptables() { [[ $* != *POSTROUTING* ]]; }
ufw() { echo "$*" >> "$scratch/events"; }
printf '%s\n' existing > "$units/backhaul.service"
main --check <<< $'1\n192.0.2.10\n198.51.100.20'
main <<< $'1\n192.0.2.10\n198.51.100.20\ncancel'
[[ ! -e $base && $(wc -l < "$scratch/events") == 2 ]]
for role in relay exit; do
    if [[ $role == exit ]]; then dependency=vpn8444.service; extra=(socks1080.service); else dependency=relay8444-filter.service; extra=(); fi
    set +e
    ( set -e; trap cleanup EXIT; prepare; activate )
    result=$?
    set -e
    [[ $result != 0 ]]
    [[ ! -e $units/socks1080.service ]]
    grep -qx "stop backhaul8444.service $dependency${extra[*]:+ ${extra[*]}}" "$scratch/events"
    [[ ! -e $units/backhaul8444.service && ! -e $units/$dependency ]]
    [[ $(cat "$units/backhaul.service") == existing ]]
    rmdir "$base"
done
grep -q '^route delete allow in on tun8444 ' "$scratch/events"
echo 'Cancellation and both rollback paths passed.'

# Run the success paths with stubbed readiness, keeping unit and firewall selection real.
check_baseline() { :; }
listening() { echo "listener $*" >> "$scratch/events"; }
connected() { :; }
python3() { [[ $* == '-B socks.py local' ]]; }
bash() {
    [[ $* == install-socksuser.sh ]] || return 1
    echo 'account helper installed' >> "$scratch/events"
}
sleep() { :; }
ip() { echo '10.84.44.0/24 dev tun8444'; }
iptables() {
    echo "$*" >> "$scratch/events"
    [[ $* != *POSTROUTING* || -f $scratch/nat-active ]]
}
systemctl() {
    echo "$*" >> "$scratch/events"
    if [[ $* == 'start vpn8444.service' ]]; then touch "$scratch/nat-active"; fi
}
for role in relay exit; do
    if [[ $role == exit ]]; then dependency=vpn8444.service; extra=(socks1080.service); else dependency=relay8444-filter.service; extra=(); fi
    ( prepare; activate )
    [[ -s $units/backhaul8444.service && -s $units/$dependency ]]
    grep -qx "start $dependency" "$scratch/events"
    if [[ $role == exit ]]; then
        grep -qx 'account helper installed' "$scratch/events"
        rm -- "$units/socks1080.service"
    fi
    rm -- "$units/backhaul8444.service" "$units/$dependency"
    rmdir "$base"
done
grep -qx 'listener 127.0.0.1 1194' "$scratch/events"
grep -qx 'listener 192.0.2.10 443' "$scratch/events"
grep -qx 'listener 127.0.0.1 1080' "$scratch/events"
grep -qx 'enable backhaul8444.service vpn8444.service socks1080.service' "$scratch/events"
echo 'Both simulated activations passed.'
