#!/usr/bin/env bash
# Usage on Germany: sudo bash make-client.sh RELAY_IPV4 LOCAL_USER DEVICE
# Use --enable-multiple in place of DEVICE for the initial policy change.
set -euo pipefail
umask 077
die() { echo "$*" >&2; exit 1; }
[[ $EUID == 0 ]] || die 'Run with sudo on the German server.'
[[ $# == 3 ]] || die 'Usage: make-client.sh RELAY_IPV4 LOCAL_USER --enable-multiple|DEVICE'
relay=$1
recipient=$2
shift 2
[[ $relay =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}$ ]] || die 'Expected a relay IPv4 address.'
for octet in ${relay//./ }; do
    (( 10#$octet <= 255 )) || die 'Invalid IPv4 address.'
done
if [[ $recipient != --private ]]; then
    [[ $recipient =~ ^[a-z_][a-z0-9_-]*$ ]] || die 'Invalid account name.'
    [[ $(id -u "$recipient") != 0 ]] || die 'Choose a non-root account.'
fi
cd /etc/tunnel8444
exec 9>.issue.lock
flock -x 9
exact='verify-x509-name relay8444-client name'
prefix='verify-x509-name relay8444-client name-prefix'
grep -qxF 'local 127.0.0.1' vpn.conf || die 'Unexpected VPN listener.'
grep -qxF 'remote-cert-tls client' vpn.conf || die 'Client verification missing.'
if [[ $1 == --enable-multiple ]]; then
    if grep -qxF "$prefix" vpn.conf; then
        echo 'Multiple client names already enabled.'
        exit 0
    fi
    grep -qxF "$exact" vpn.conf || die 'Unexpected certificate policy.'
    systemctl is-active --quiet vpn8444.service || die 'VPN service is inactive.'
    sessions=$(ss -Htn state established 'sport = :1194')
    [[ -z $sessions ]] || die 'Disconnect TCP VPN clients before enabling multiple names.'
    backup=$(mktemp vpn.conf.before-clients.XXXXXXXX)
    cp -p vpn.conf "$backup"
    echo "Backup: $PWD/$backup"
    candidate=$(mktemp .vpn.XXXXXXXX)
    trap 'rm -f "$candidate"' EXIT
    sed "s/^$exact$/$prefix/" vpn.conf > "$candidate"
    openvpn --config "$candidate" --show-ciphers >/dev/null
    mv "$candidate" vpn.conf
    if systemctl restart vpn8444.service && sleep 2 &&
       systemctl is-active --quiet vpn8444.service &&
       ss -Hltn 'sport = :1194' | grep -q '127.0.0.1:1194'; then
        echo 'Multiple client names enabled.'
        exit 0
    fi
    cp -p "$backup" vpn.conf
    systemctl restart vpn8444.service
    die 'Startup failed. Restored the original policy.'
fi

[[ $1 =~ ^[a-zA-Z0-9][a-zA-Z0-9_-]{0,31}$ ]] || die 'Use 1-32 letters, digits, underscores or hyphens, starting with a letter or digit.'
grep -qxF "$prefix" vpn.conf || die 'Run with --enable-multiple first.'
name="relay8444-client-$1"
mkdir -p clients
[[ ! -e clients/$name ]] || die 'Device already issued. Choose a new name.'
work=$(mktemp -d .issue.XXXXXXXX)
trap 'rm -rf -- "$work"' EXIT
openssl req -new -nodes -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 \
    -subj "/CN=$name" -keyout "$work/key" -out "$work/request" 2>"$work/req.log" ||
    die 'Could not generate the device key.'
printf '%s\n' 'basicConstraints=critical,CA:FALSE' 'keyUsage=critical,digitalSignature' \
    'extendedKeyUsage=clientAuth' > "$work/extensions"
openssl x509 -req -in "$work/request" -CA ca.crt -CAkey ca.key \
    -set_serial "0x$(openssl rand -hex 16)" -days 365 -sha256 \
    -extfile "$work/extensions" -out "$work/cert"
openssl verify -purpose sslclient -CAfile ca.crt "$work/cert"
openssl verify -purpose sslserver -CAfile ca.crt server.crt
profile="$work/$1.ovpn"
cat > "$profile" <<PROFILE
client
dev tun
proto tcp4-client
remote $relay 8444
nobind
persist-key
persist-tun
remote-cert-tls server
verify-x509-name relay8444-server name
tls-version-min 1.2
data-ciphers AES-256-GCM:AES-128-GCM:CHACHA20-POLY1305
verb 3
PROFILE
for item in tls-crypt:tls.key ca:ca.crt cert:"$work/cert" key:"$work/key"; do
    tag=${item%:*}
    printf '<%s>\n' "$tag" >> "$profile"
    awk '{sub(/\r$/, ""); print}' "${item#*:}" >> "$profile"
    printf '</%s>\n\n' "$tag" >> "$profile"
done
openvpn --config "$profile" --show-ciphers >/dev/null
rm "$work/key" "$work/request" "$work/extensions" "$work/req.log"
if [[ $recipient == --private ]]; then
    # The coordinator downloads this over pinned SSH without a second copy in a user's home.
    mv -T "$work" "clients/$name"
    echo 'Profile stored privately with the issued certificate.'
    exit 0
fi
sudo -u "$recipient" -H bash -c '
    set -euC
    umask 077
    cd "$HOME"
    mkdir -p vpn8444-profiles
    cat > "vpn8444-profiles/$1.ovpn"
' bash "$1" < "$profile"
rm "$profile"
mv -T "$work" "clients/$name"
echo "Download via SFTP: ~/vpn8444-profiles/$1.ovpn"
