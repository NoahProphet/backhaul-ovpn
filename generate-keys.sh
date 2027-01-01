#!/usr/bin/env bash
# Run separately on each host, in a fresh dedicated directory.
set -euo pipefail
umask 077
cd /etc/tunnel8444
exec 8>.generate.lock
flock -x 8
work=$(mktemp -d .keys.XXXXXXXX)
trap 'rm -rf -- "$work"' EXIT
case ${1:-} in
    relay)
        ip=${2:?Supply the relay IPv4}
        python3 -c 'import ipaddress,sys; ipaddress.IPv4Address(sys.argv[1])' "$ip"
        openssl req -x509 -nodes -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 \
            -days 730 -subj "/CN=$ip" -addext "subjectAltName=IP:$ip" \
            -addext basicConstraints=critical,CA:FALSE \
            -keyout "$work/wss.key" -out "$work/wss.crt"
        openssl verify -verify_ip "$ip" -CAfile "$work/wss.crt" "$work/wss.crt"
        openssl rand -hex 32 > "$work/shared"
        ;;
    exit)
        openssl req -x509 -nodes -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 \
            -days 3650 -subj /CN=Tunnel8444CA -addext basicConstraints=critical,CA:TRUE \
            -addext keyUsage=critical,keyCertSign,cRLSign -keyout "$work/ca.key" -out "$work/ca.crt"
        openssl req -new -nodes -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 \
            -subj /CN=relay8444-server -keyout "$work/server.key" -out "$work/server.csr"
        printf '%s\n' 'basicConstraints=critical,CA:FALSE' 'keyUsage=critical,digitalSignature' \
            'extendedKeyUsage=serverAuth' > "$work/ext"
        openssl x509 -req -in "$work/server.csr" -CA "$work/ca.crt" -CAkey "$work/ca.key" \
            -set_serial "0x$(openssl rand -hex 16)" -days 730 -sha256 -extfile "$work/ext" -out "$work/server.crt"
        openssl verify -purpose sslserver -CAfile "$work/ca.crt" "$work/server.crt"
        openvpn --genkey secret "$work/tls.key"
        rm "$work/server.csr" "$work/ext"
        ;;
    *) echo 'Usage: generate-keys.sh relay RELAY_IPV4 | exit' >&2; exit 1 ;;
esac
for file in "$work"/*; do
    [[ ! -e ${file##*/} ]] || { echo 'Existing material found. Stopping.' >&2; exit 1; }
done
mv -t . "$work"/*
