#!/usr/bin/env bash
# Fresh installations only. Run locally on each Ubuntu host from a reviewed checkout.
set -Eeuo pipefail
umask 077
export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin LC_ALL=C
unset CDPATH BASH_ENV
cd -- "$(dirname -- "$0")"
repo=$PWD
base=/etc/tunnel8444
units=/etc/systemd/system
incoming=/root/tunnel8444-import
service=backhaul8444.service
network=10.84.44.0/24
stage=
created=()
helper=/usr/local/sbin/socksuser
extra=()
owned_dir=false
route_added=false
started=false
enable_attempted=false

die() { echo "STOP: $*" >&2; exit 1; }
ask() {
    local answer
    read -r -p "$2: " answer || die 'Input closed.'
    [[ -n $answer ]] || die 'A value is required.'
    printf -v "$1" '%s' "$answer"
}

choose() {
    echo '1) Iran (relay)      2) Germany (VPN exit)'
    ask country 'Server [1/2]'
    extra=()
    case ${country,,} in
        1|iran|relay) role=relay; dependency=relay8444-filter.service; binary=backhaul ;;
        2|germany|exit) role=exit; dependency=vpn8444.service; extra=(socks1080.service); binary=verified-client ;;
        *) die 'Choose Iran or Germany.' ;;
    esac
    ask relay_ip 'Iran IPv4 assigned to the relay (WSS and phone endpoint)'
    ask exit_ip 'Germany public IPv4 as seen by Iran'
    uplink=
    if [[ $role == exit ]]; then
        ip -4 route show default
        ask uplink 'Germany Internet interface (for example eth0)'
    fi
}

dependencies() {
    local commands=(python3 systemctl systemd-analyze ss ip openssl curl sha256sum
                    tar iptables iptables-save nft flock runuser timeout)
    if [[ $role == exit ]]; then
        commands+=(openvpn ufw go perl dpkg-deb)
    fi
    local cmd
    for cmd in "${commands[@]}"; do
        command -v "$cmd" >/dev/null || die "Missing $cmd. See MANUAL.md section 1."
    done
    [[ $(uname -sm) == 'Linux x86_64' && -d /run/systemd/system ]] || die 'Requires amd64 systemd Linux.'
    grep -qx 'ID=ubuntu' /etc/os-release && grep -qx 'VERSION_ID="24.04"' /etc/os-release ||
        die 'This installer targets Ubuntu 24.04. Use MANUAL.md for other systems.'
    python3 -c 'import tomllib'
    if [[ $(id -u "${SUDO_USER:-root}") == 0 ]]; then
        command -v systemd-run >/dev/null || die 'Root SSH builds need systemd-run.'
    fi
    [[ -x /usr/sbin/iptables ]] || die 'Expected /usr/sbin/iptables.'
    if [[ $role == exit ]]; then
        perl -MDB_File -e 1 || die 'Missing Perl DB_File. Install perl.'
        [[ -f /lib/x86_64-linux-gnu/security/pam_userdb.so ]] || die 'Missing pam_userdb.'
        [[ -x /usr/sbin/openvpn ]] || die 'Expected /usr/sbin/openvpn.'
        openvpn --version | grep '^OpenVPN 2\.6\.' >/dev/null || die 'Expected OpenVPN 2.6.x.'
    fi
}

preflight() {
    [[ ! -e $base && ! -L $base ]] || die "$base exists. No upgrade or overwrite allowed."
    local name
    for name in "$dependency" "${extra[@]}" "$service"; do
        [[ ! -e $units/$name && ! -L $units/$name && ! -L $units/multi-user.target.wants/$name ]] ||
            die "Reserved unit path already exists for $name."
    done
    if [[ $role == exit ]]; then
        [[ ! -e $helper && ! -L $helper ]] && ! command -v socksuser >/dev/null ||
            die 'Existing socksuser command. Keep it in place and inspect before installation.'
    fi
    python3 preflight.py "$role" "$relay_ip" "$exit_ip" "$uplink"
}

verify_import() {
    local f
    [[ ! -L $incoming && $(stat -c '%u:%a' "$incoming") == 0:700 ]] ||
        die "Create a root-owned 0700 $incoming and transfer the two files first."
    for f in shared wss.crt; do
        [[ -f $incoming/$f && ! -L $incoming/$f && $(stat -c '%u:%a:%h' "$incoming/$f") == 0:600:1 ]] ||
            die "Expected private root-owned mode 0600 $incoming/$f."
    done
    [[ $(wc -l < "$incoming/shared") == 1 ]] && grep -qxE '[a-f0-9]{64}' "$incoming/shared" ||
        die 'Malformed shared token.'
    grep -qxF -- '-----BEGIN CERTIFICATE-----' "$incoming/wss.crt" || die 'Missing public certificate.'
    if grep -q 'PRIVATE KEY' "$incoming/wss.crt"; then die 'Unexpected key in public certificate.'; fi
    timeout 10 openssl s_client -connect "$relay_ip:443" -verify_ip "$relay_ip" \
        -verify_return_error -CAfile "$incoming/wss.crt" -no-CApath -no-CAstore \
        </dev/null >/dev/null 2>&1 || die 'WSS connection or certificate verification failed.'
    echo 'Relay certificate and IP verified.'
}

# Track service identities without displaying their arguments, environment or logs.
baseline() {
    systemctl list-units --type=service --state=running --no-legend --plain |
        awk '$1 ~ /^(ssh|backhaul|openvpn|nginx|apache2|haproxy|caddy|docker|containerd|x-ui|wg-quick|stunnel|sing-box|xray)/ {print $1}' |
        while read -r unit; do
            printf '%s %s\n' "$unit" "$(systemctl show -p MainPID --value "$unit")"
        done | sort
}

check_baseline() {
    local unit pid
    while read -r unit pid; do
        systemctl is-active --quiet "$unit" && [[ $(systemctl show -p MainPID --value "$unit") == "$pid" ]] ||
            { echo "Baseline changed: $unit" >&2; return 1; }
    done < "$base/baseline.pids"
    ss -Hlnut | awk '{print $1,$5}' | sort -u > "$base/current.endpoints" || return 1
    local missing
    missing=$(comm -23 "$base/prior.endpoints" "$base/current.endpoints") || return 1
    [[ -z $missing ]] || { echo "Missing prior sockets: $missing" >&2; return 1; }
}

cleanup() {
    local status=$?
    trap - EXIT INT TERM HUP
    set +e
    if [[ $status != 0 && $owned_dir == true ]]; then
        echo 'Installation failed. Reversing this attempt only.' >&2
        local failed=false
        if [[ $enable_attempted == true ]]; then
            systemctl disable --no-reload "${enable_units[@]}" || failed=true
        fi
        if [[ $started == true ]]; then
            systemctl stop "$service" "$dependency" "${extra[@]}" || failed=true
        fi
        if [[ $route_added == true ]]; then
            ufw route delete allow in on tun8444 out on "$uplink" from "$network" to any || failed=true
        fi
        if [[ $failed == false ]]; then
            for path in "${created[@]}"; do rm -f -- "$path"; done
            if ((${#created[@]})); then systemctl daemon-reload; fi
        else
            echo 'Cleanup incomplete. Review dedicated units and rules before retrying.' >&2
        fi
        if [[ -f $base/baseline.pids && -f $base/prior.endpoints ]]; then
            check_baseline || echo 'Review original services immediately.' >&2
        fi
        echo "Retained restricted files and snapshots in $base. Inspect before moving aside." >&2
    fi
    if [[ -n $stage ]]; then rm -rf -- "$stage"; fi
    exit "$status"
}

build() {
    # Root SSH has no ordinary invoking account. Use a disposable systemd user.
    stage=$(mktemp -d /var/tmp/tunnel8444.XXXXXXXX)
    if [[ $(id -u "${SUDO_USER:-root}") == 0 ]]; then
        systemd-run --quiet --collect --wait --pipe --expand-environment=no -p DynamicUser=yes -p PrivateTmp=yes \
            -p NoNewPrivileges=yes -p Nice=10 -p ProtectHome=yes -p UMask=0077 \
            /bin/bash -c '
                set -eu
                export HOME=$(mktemp -d) GOMAXPROCS=2
                cd "$HOME"
                cat > build-backhaul.sh
                bash build-backhaul.sh "$1" "$2" >&2
                cat "$3"
            ' bash "$role" "$relay_ip" "$binary" < build-backhaul.sh > "$stage/$binary"
        [[ -s $stage/$binary ]] || die 'Empty build output.'
        return
    fi
    install -m 0500 build-backhaul.sh "$stage/build-backhaul.sh"
    chown "$SUDO_USER" "$stage" "$stage/build-backhaul.sh"
    runuser -u "$SUDO_USER" -- env GOMAXPROCS=2 nice -n 10 bash -c 'cd "$1" || exit 1; exec bash build-backhaul.sh "$2" "$3"' \
        bash "$stage" "$role" "$relay_ip"
    [[ -f $stage/$binary && ! -L $stage/$binary ]] || die 'Missing build output.'
}

prepare() {
    mkdir -m 0700 "$base"
    owned_dir=true
    baseline > "$base/baseline.pids"
    ss -Hlnut | awk '{print $1,$5}' | sort -u > "$base/prior.endpoints"
    ss -Hlnptu > "$base/prior.listeners"
    systemctl list-units --type=service --state=running --no-legend > "$base/prior.services"
    iptables-save > "$base/prior.rules"
    sysctl -n net.ipv4.ip_forward > "$base/prior.forward"
    if [[ $(id -u "${SUDO_USER:-root}") == 0 ]]; then
        cp "$stage/$binary" "$base/$binary"
    else
        runuser -u "$SUDO_USER" -- cat "$stage/$binary" > "$base/$binary"
    fi
    chmod 0755 "$base/$binary"
    if [[ $role == relay ]]; then
        printf 'RELAY_IPV4=%s\nEXIT_IPV4=%s\n' "$relay_ip" "$exit_ip" > "$base/relay.env"
    else
        cp -p /etc/ufw/user.rules "$base/prior.ufw"
        install -m 0600 "$incoming/shared" "$incoming/wss.crt" "$base/"
        install -d -m 0700 "$base/trust-empty"
        bash setup-socks.sh "$relay_ip" "$uplink"
        install -m 0600 exit/vpn.conf.example "$base/vpn.conf"
        printf 'UPLINK=%s\n' "$uplink" > "$base/exit.env"
    fi
    bash generate-keys.sh "$role" "$relay_ip"
    python3 render.py "$role" "$relay_ip"
    if [[ $role == exit ]]; then
        (cd "$base" && openvpn --config vpn.conf --show-ciphers >/dev/null)
    fi
    SYSTEMD_UNIT_PATH="$repo/$role:" systemd-analyze verify "$role/"*.service
}

wait_for() {
    local attempt
    for attempt in {1..30}; do
        if "$@"; then return 0; fi
        sleep 1
    done
    die "Timed out waiting for $1."
}

listening() {
    ss -Hltn "sport = :$2" | awk -v addr="$1:$2" '$4 == addr {ok=1} END {exit !ok}'
}

connected() {
    local pid
    pid=$(systemctl show -p MainPID --value "$service") || return 1
    [[ $pid =~ ^[1-9][0-9]*$ ]] || return 1
    ss -Htnp state established dst "$relay_ip:443" | grep -F "pid=$pid," >/dev/null
}

activate() {
    local name
    # Use exclusive creation even if another installer appeared during the build.
    for name in "$dependency" "${extra[@]}" "$service"; do
        (set -C; : > "$units/$name")
        created+=("$units/$name")
        install -m 0644 "$role/$name" "$units/$name"
    done
    systemctl daemon-reload
    if [[ $role == exit ]]; then
        ufw --dry-run route allow in on tun8444 out on "$uplink" from "$network" to any >/dev/null
        if iptables -w -t nat -C POSTROUTING -s "$network" -o "$uplink" -m comment --comment vpn8444 -j MASQUERADE 2>/dev/null; then
            die 'NAT rule already exists.'
        fi
        ufw route allow in on tun8444 out on "$uplink" from "$network" to any
        route_added=true
        iptables -w -C ufw-user-forward -s "$network" -i tun8444 -o "$uplink" -j ACCEPT
    fi
    started=true
    systemctl start "$dependency"
    if [[ $role == relay ]]; then
        iptables -w -C INPUT -d "$relay_ip" -p tcp --dport 443 ! -s "$exit_ip" -j DROP
    else
        systemctl start socks1080.service
        wait_for listening 127.0.0.1 1080
        python3 -B socks.py local
        bash install-socksuser.sh
        created+=("$helper")
        wait_for listening 127.0.0.1 1194
        ip -4 route show dev tun8444 | grep -F "$network" >/dev/null
        iptables -w -t nat -C POSTROUTING -s "$network" -o "$uplink" -m comment --comment vpn8444 -j MASQUERADE
    fi
    check_baseline
    systemctl start "$service"
    if [[ $role == relay ]]; then
        wait_for listening "$relay_ip" 443
    else
        wait_for connected
        sleep 3
        connected || die 'The WSS pool disconnected.'
    fi
    systemctl is-active --quiet "$dependency"
    systemctl is-active --quiet "$service"
    check_baseline
    enable_units=("$service")
    if [[ $role == exit ]]; then enable_units+=("$dependency" "${extra[@]}"); fi
    enable_attempted=true
    systemctl enable "${enable_units[@]}"
    for name in "${enable_units[@]}"; do systemctl is-enabled --quiet "$name"; done
    check_baseline
}

main() {
    [[ $# == 0 || ( $# == 1 && $1 == --check ) ]] || die 'Usage: sudo bash install.sh [--check]'
    choose
    dependencies
    exec 9</run
    flock -n 9 || die 'Another install is in progress.'
    preflight
    echo "Dedicated files: $base, $units/$service and $units/$dependency"
    if [[ $role == relay ]]; then
        echo "Iran: $relay_ip:443 TCP restricted to $exit_ip, $relay_ip:8444 for OpenVPN and $relay_ip:1080 for authenticated SOCKS5 (TCP, cleartext login to Iran)."
        echo 'Confirm provider access and check any external firewall or port reservation.'
    else
        echo "Germany: WSS to $relay_ip:443, loopback TCP 1194 and SOCKS5 1080, $network on tun8444."
        echo "Add one UFW forwarding allowance and scoped masquerade through $uplink."
        echo "Required source IP at Iran: $exit_ip. Transfer directory: $incoming"
    fi
    if [[ ${1:-} == --check ]]; then
        echo 'Local checks only. No installation or credential transfer.'
        return
    fi
    if [[ $role == exit ]]; then verify_import; fi
    ask approval 'Type INSTALL to build and start only these new services, or anything else to cancel'
    [[ $approval == INSTALL ]] || { echo 'Cancelled.'; return 0; }
    trap cleanup EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM
    trap 'exit 129' HUP
    build
    preflight
    if [[ $role == exit ]]; then verify_import; fi
    prepare
    # Check once more before installing unit files or touching firewall state.
    python3 preflight.py "$role" "$relay_ip" "$exit_ip" "$uplink"
    check_baseline
    activate
    echo 'Local startup checks passed. Verify a fresh SSH login and provider firewall.'
    if [[ $role == relay ]]; then
        echo 'Next: transfer wss.crt and shared privately, then install Germany (INSTALL.md).'
    else
        echo 'Next: confirm Iran is listening on 8444 and 1080 and test a device as described in README.md.'
    fi
}

if [[ ${BASH_SOURCE[0]} == "$0" ]]; then
    [[ $EUID == 0 ]] || die 'Run sudo bash install.sh.'
    main "$@"
fi
