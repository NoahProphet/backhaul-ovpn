#!/usr/bin/env bash
# Run as an ordinary user from the checkout. Install the result separately.
set -euo pipefail
umask 077
version=v0.7.2
repo=https://github.com/Musixal/Backhaul
[[ $(uname -sm) == 'Linux x86_64' ]] || { echo 'Requires Linux amd64.' >&2; exit 1; }
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
output=$PWD
cd "$tmp"
case ${1:-} in
    relay)
        curl -fsSL "$repo/releases/download/$version/backhaul_linux_amd64.tar.gz" -o release.tar.gz
        echo '57bf95c2eabeddb1152d2e94ac42f4310883ce0fb909ee2a57bd53503b2dabbc  release.tar.gz' | sha256sum -c -
        tar -xzf release.tar.gz backhaul
        binary=backhaul
        ;;
    exit)
        ip=${2:?Supply the relay IPv4}
        python3 -c 'import ipaddress,sys; ipaddress.IPv4Address(sys.argv[1])' "$ip"
        curl -fsSL "https://codeload.github.com/Musixal/Backhaul/tar.gz/refs/tags/$version" -o source.tar.gz
        echo 'd8fdaef336cb454c5115b0eec801ef2fc6cae76c4eeec67a72e8c1d897235e5f  source.tar.gz' | sha256sum -c -
        tar -xzf source.tar.gz --strip-components=1
        dialer=internal/utils/network/ws_dialer.go
        [[ $(grep -c 'InsecureSkipVerify: true,' "$dialer") == 1 ]]
        sed -i "s/InsecureSkipVerify: true,.*/ServerName: \"$ip\",/; /Create a TLS configuration that allows insecure connections/d; s/Pass the insecure TLS config here/Verify relay identity/" "$dialer"
        if grep -q 'InsecureSkipVerify' "$dialer"; then exit 1; fi
        grep -Fq "ServerName: \"$ip\"," "$dialer"
        export GOTOOLCHAIN=auto CGO_ENABLED=0
        go version
        go mod download
        go mod verify
        go build -trimpath -o verified-client .
        binary=verified-client
        ;;
    *) echo 'Usage: bash build-backhaul.sh relay | exit RELAY_IPV4' >&2; exit 1 ;;
esac
[[ ! -e $output/$binary ]] || { echo "Already exists: $binary" >&2; exit 1; }
install -m 0755 "$binary" "$output/$binary"
sha256sum "$output/$binary"
