#!/usr/bin/env bash
# Private helper called only by deploy.py via an authenticated SSH session.
set -Eeuo pipefail
export LC_ALL=C PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
umask 077
cd "$(dirname "$0")"
base=/etc/tunnel8444
incoming=/root/tunnel8444-import
mode=$1
role=$2
relay=$3
exit_ip=$4
uplink=$5
ssh_port=$6
[[ $EUID == 0 && ( $role == relay || $role == exit ) ]] || exit 1
stop() { echo "STOP: $*" >&2; exit 1; }

# Only an empty host may have forwarding or UFW switched on automatically.
fresh_network() {
    local state rules
    state=$(ss -Hltun | awk -v ssh="$ssh_port" '
        {n=split($5,a,":"); p=a[n]}
        $5 ~ /^(127\.|\[::1\])/ {next}
        $1=="tcp" && p==ssh {next}
        $1=="udp" && p ~ /^(68|546|123)$/ {next}
        {print "busy"}')
    [[ -z $state ]] || stop 'Additional listeners. Review forwarding and UFW manually.'
    [[ $(ip -o -4 addr show scope global | wc -l) == 1 ]] || stop 'Multiple IPv4 networks.'
    [[ ! -e /etc/sysctl.d/90-vpn8444.conf && ! -L /etc/sysctl.d/90-vpn8444.conf ]] ||
        stop 'Existing forwarding override.'
    [[ ! -e /etc/docker && ! -e /run/docker.sock && ! -e /run/podman/podman.sock ]] ||
        stop 'Container networking present.'
    [[ -z $(ip -o link show | awk -F': ' '$2 ~ /^(tun|tap|wg|br-|veth|docker|tailscale)/') ]] ||
        stop 'Existing tunnel or bridge.'
    if [[ -f /etc/ufw/ufw.conf ]] && grep -qx 'ENABLED=yes' /etc/ufw/ufw.conf; then
        grep -qx 'DEFAULT_FORWARD_POLICY="DROP"' /etc/default/ufw ||
            stop 'Forwarding policy is not DROP.'
        [[ -z $(iptables -S FORWARD | grep -vE '^-P FORWARD DROP$|^-A FORWARD -j ufw-' || :) ]] ||
            stop 'Existing forwarding policy.'
        [[ -z $(iptables -S ufw-user-forward | grep '^-A' || :) ]] || stop 'Existing routed traffic.'
    else
        for tool in iptables-save ip6tables-save; do
            if command -v "$tool" >/dev/null; then
                rules=$("$tool")
                if grep -Eq '^-A |^:.* (DROP|REJECT) ' <<<"$rules"; then
                    stop 'Existing firewall policy. Configure UFW manually.'
                fi
            fi
        done
        if command -v nft >/dev/null; then
            nft -j list ruleset | python3 -c '
import json,sys
for entry in json.load(sys.stdin)["nftables"]:
    if "rule" in entry or entry.get("chain", {}).get("policy", "accept") != "accept":
        raise SystemExit("STOP: existing nftables policy.")
'
        fi
        if [[ -f /etc/ufw/user.rules ]]; then
            rules=$(ufw show added)
            if grep -q '^ufw ' <<<"$rules"; then stop 'Saved UFW rules.'; fi
        fi
    fi
}

audit() {
    [[ ! -e $base && ! -L $base ]] || stop 'Existing or partial deployment. No overwrite.'
    [[ ! -e $incoming && ! -L $incoming ]] || stop 'Existing import directory. Inspect before retrying.'
    [[ $(uname -sm) == 'Linux x86_64' && -d /run/systemd/system ]] || stop 'Requires Ubuntu amd64 systemd.'
    grep -qx ID=ubuntu /etc/os-release && grep -qx 'VERSION_ID="24.04"' /etc/os-release ||
        stop 'Requires Ubuntu 24.04.'
    python3 preflight.py "$role" "$relay" "$exit_ip" "$uplink" --before-bootstrap
    if [[ $role == exit ]] && { ! grep -qsx 'ENABLED=yes' /etc/ufw/ufw.conf ||
                              [[ $(sysctl -n net.ipv4.ip_forward) != 1 ]]; }; then
        fresh_network
    fi
}

packages() {
    local packages=(ca-certificates curl openssl python3 iproute2 iptables nftables util-linux)
    if [[ $role == exit ]]; then packages+=(openvpn ufw golang-go perl libpam-modules libwrap0); fi
    local absent=() pkg
    for pkg in "${packages[@]}"; do
        if [[ $(dpkg-query -W -f='${db:Status-Status}' "$pkg" 2>/dev/null || :) != installed ]]; then
            absent+=("$pkg")
        fi
    done
    if (("${#absent[@]}")); then
        export DEBIAN_FRONTEND=noninteractive NEEDRESTART_MODE=l
        apt-get -o DPkg::Lock::Timeout=90 update -qq
        apt-get -s --no-install-recommends --no-upgrade --no-remove install "${absent[@]}" > packages.plan
        if grep -Eq '^Inst [^ ]+ \[|^Remv ' packages.plan; then stop 'Package upgrade or removal would be required.'; fi
        apt-get -o DPkg::Lock::Timeout=90 -y --no-install-recommends --no-upgrade --no-remove install "${absent[@]}"
    fi
    audit
}

# The timer restores SSH access if a new firewall prevents the next login.
undo_network() {
    if [[ -f added-forward ]]; then
        if grep -qx 'net.ipv4.ip_forward=1' /etc/sysctl.d/90-vpn8444.conf; then
            rm -- /etc/sysctl.d/90-vpn8444.conf
            sysctl -w net.ipv4.ip_forward=0 >/dev/null
        fi
        rm -f added-forward
    fi
    if [[ -f added-ufw ]]; then
        ufw --force disable
        ufw --force delete allow "$ssh_port/tcp"
        rm -f added-ufw
    fi
}

network() {
    [[ $role == exit ]] || return 0
    if grep -qsx 'ENABLED=yes' /etc/ufw/ufw.conf && [[ $(sysctl -n net.ipv4.ip_forward) == 1 ]]; then
        return 0
    fi
    fresh_network
    systemd-run --quiet --unit="restore-${PWD##*/}" --on-active=3min \
        /bin/bash "$PWD/agent-host.sh" undo "$role" "$relay" "$exit_ip" "$uplink" "$ssh_port"
    if ! grep -qsx 'ENABLED=yes' /etc/ufw/ufw.conf; then
        ufw allow "$ssh_port/tcp"
        touch added-ufw
        ufw --force enable
    fi
    if [[ $(sysctl -n net.ipv4.ip_forward) == 0 ]]; then
        (set -C; echo net.ipv4.ip_forward=1 > /etc/sysctl.d/90-vpn8444.conf)
        touch added-forward
        sysctl -p /etc/sysctl.d/90-vpn8444.conf
    fi
}

verify() {
    local dependency=relay8444-filter
    if [[ $role == exit ]]; then dependency=vpn8444; fi
    systemctl is-active --quiet backhaul8444 && systemctl is-active --quiet "$dependency" ||
        stop 'Dedicated service is inactive. Inspect locally; no restart attempted.'
    systemctl is-enabled --quiet backhaul8444
    if [[ $role == relay ]]; then
        grep -qxF "RELAY_IPV4=$relay" "$base/relay.env"
        grep -qxF "EXIT_IPV4=$exit_ip" "$base/relay.env"
        iptables -w -C INPUT -d "$relay" -p tcp --dport 443 ! -s "$exit_ip" -j DROP
        grep -Fq "$relay:1080=127.0.0.1:1080" "$base/server.toml" ||
            stop 'Missing SOCKS mapping. Existing tunnel left running; see SOCKS5.md.'
        for port in 443 8444 1080; do
            ss -Hltn "sport = :$port" | awk -v endpoint="$relay:$port" '$4==endpoint {ok=1} END{exit !ok}'
        done
    else
        systemctl is-active --quiet socks1080 && systemctl is-enabled --quiet socks1080 ||
            stop 'Dedicated SOCKS service missing. Preserve existing tunnels. See SOCKS5.md.'
        [[ $(ss -Hltn 'sport = :1080' | awk '{print $4}') == 127.0.0.1:1080 ]] ||
            stop 'Expected SOCKS on loopback only.'
        systemctl is-enabled --quiet vpn8444
        grep -qxF "UPLINK=$uplink" "$base/exit.env"
        [[ $(ss -Hltn 'sport = :1194' | awk '{print $4}') == 127.0.0.1:1194 ]]
        ip -4 route show dev tun8444 | grep -F '10.84.44.0/24' >/dev/null
        iptables -w -C ufw-user-forward -s 10.84.44.0/24 -i tun8444 -o "$uplink" -j ACCEPT
        iptables -w -t nat -C POSTROUTING -s 10.84.44.0/24 -o "$uplink" -m comment --comment vpn8444 -j MASQUERADE
        [[ $(sysctl -n net.ipv4.ip_forward) == 1 ]]
        local pid
        pid=$(systemctl show -p MainPID --value backhaul8444)
        ss -Htnp state established dst "$relay:443" | grep -F "pid=$pid," >/dev/null
        timeout 10 openssl s_client -connect "$relay:443" -verify_ip "$relay" \
            -verify_return_error -CAfile "$base/wss.crt" -no-CApath -no-CAstore \
            </dev/null >/dev/null 2>&1 || stop 'Relay identity check failed.'
    fi
    # Compare public certificate fingerprints only.
    openssl x509 -in "$base/wss.crt" -noout -fingerprint -sha256
}

case $mode in
    audit) audit ;;
    packages) packages ;;
    network) network ;;
    undo)
        # A failed reconnect can also trigger the independent timer. Only undo once.
        exec 7>network.lock
        flock -x 7
        undo_network
        systemctl stop "restore-${PWD##*/}.timer" 2>/dev/null || true
        ;;
    confirm)
        if [[ -f added-ufw || -f added-forward ]]; then
            systemctl is-active --quiet "restore-${PWD##*/}.timer" || stop 'Network timer expired.'
            systemctl stop "restore-${PWD##*/}.timer"
        fi
        ;;
    check|install)
        args=()
        answer=cancel
        if [[ $mode == check ]]; then args=(--check); else answer=INSTALL; fi
        answers=("$role" "$relay" "$exit_ip")
        if [[ $role == exit ]]; then answers+=("$uplink"); fi
        printf '%s\n' "${answers[@]}" "$answer" | bash install.sh "${args[@]}"
        if [[ $mode == install ]]; then
            [[ -d $base ]] && systemctl is-active --quiet backhaul8444 ||
                stop 'The installer exited without starting the requested role.'
        fi
        ;;
    export)
        [[ $role == relay ]] || exit 1
        cd "$base"
        for f in shared wss.crt; do
            [[ -f $f && ! -L $f && $(stat -c '%u:%a:%h' "$f") == 0:600:1 ]] || exit 1
        done
        cat shared wss.crt
        ;;
    import)
        [[ $role == exit ]] || exit 1
        mkdir -m 0700 "$incoming"
        trap 'rm -f "$incoming/shared" "$incoming/wss.crt"; rmdir "$incoming"' ERR
        IFS= read -r token
        [[ $token =~ ^[0-9a-f]{64}$ ]]
        printf '%s\n' "$token" > "$incoming/shared"
        cat > "$incoming/wss.crt"
        openssl verify -verify_ip "$relay" -CAfile "$incoming/wss.crt" "$incoming/wss.crt"
        ;;
    verify) verify ;;
    test)
        [[ $role == exit ]] || exit 1
        [[ -z $(ss -Htn state established 'sport = :1194') ]] ||
            stop 'An OpenVPN client is connected. Skipping the live test to preserve it.'
        timeout 85 python3 -B agent-test.py "$relay" "$exit_ip"
        ;;
    accounts)
        [[ $role == exit ]] || exit 1
        bash install-socksuser.sh
        ;;
    socks)
        [[ $role == exit ]] || exit 1
        file=$base/proxy/socks5.json
        if [[ -f $base/proxy/initial.revoked && ! -e $file && ! -L $file ]]; then
            printf 'REVOKED\n'
            exit 0
        fi
        [[ -f $file && ! -L $file && $(stat -c '%u:%a:%h' "$file") == 0:600:1 ]] ||
            stop 'Missing private SOCKS login. Never rotate existing credentials automatically.'
        cat "$file"
        ;;
    socks-test)
        [[ $role == relay ]] || exit 1
        timeout 65 python3 -B socks.py tunnel "$relay" "$exit_ip"
        ;;
    profile)
        [[ $role == exit ]] || exit 1
        file=$base/clients/relay8444-client-device01/device01.ovpn
        if [[ ! -e $file ]]; then
            bash make-client.sh "$relay" --private device01 >/dev/null 2>&1 ||
                stop 'Could not issue device01. Review existing certificates.'
        fi
        [[ -f $file && ! -L $file && $(stat -c '%u:%a:%h' "$file") == 0:600:1 ]] || exit 1
        cat "$file"
        ;;
    finish)
        if [[ $role == exit ]]; then
            cmp -s "$base/shared" "$incoming/shared" && cmp -s "$base/wss.crt" "$incoming/wss.crt" ||
                stop 'Import changed. Inspect the private staging directory.'
            rm -- "$incoming/shared" "$incoming/wss.crt"
            rmdir "$incoming"
        fi
        ;;
    *) stop 'Unknown host action.' ;;
esac
