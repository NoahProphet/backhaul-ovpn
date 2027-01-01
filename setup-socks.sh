#!/usr/bin/env bash
# Germany only. Never edit /etc/danted.conf, /etc/pam.d or a system login.
set -euo pipefail
umask 077
export LC_ALL=C
cd "$(dirname "$0")"
base=/etc/tunnel8444
[[ $EUID == 0 && $# == 2 ]] || { echo 'Usage: sudo bash setup-socks.sh RELAY_IPV4 UPLINK' >&2; exit 1; }
[[ $(stat -c '%u:%a' "$base") == 0:700 && ! -L $base ]] || exit 1
[[ ! -e $base/proxy && ! -L $base/proxy ]] || { echo 'STOP: existing proxy directory.' >&2; exit 1; }
[[ -z $(ss -Hltn 'sport = :1080') ]] || { echo 'STOP: existing TCP 1080 listener.' >&2; exit 1; }
perl -MDB_File -e 1
test -f /lib/x86_64-linux-gnu/security/pam_userdb.so
stage=$(mktemp -d "$base/.proxy.XXXXXXXX")
trap 'rm -rf -- "$stage"' EXIT
# Reuse an installed executable only. Extract the authenticated Ubuntu archive
# when absent so package hooks cannot start or alter a second public listener.
if [[ -x /usr/sbin/danted ]]; then
    install -m 0755 /usr/sbin/danted "$stage/danted"
else
    (
        cd "$stage"
        apt-get -o Acquire::AllowInsecureRepositories=false download dante-server
        archive=(./dante-server_*.deb)
        [[ ${#archive[@]} == 1 && -f ${archive[0]} ]]
        dpkg-deb --fsys-tarfile "${archive[0]}" | tar -xOf - ./usr/sbin/danted > danted
        chmod 0755 danted
        rm -- "${archive[0]}"
    )
fi
install -d -m 0700 "$stage/pam"
for name in sockd danted socks1080; do
    install -m 0600 exit/socks1080.pam.example "$stage/pam/$name"
done
printf 'auth required pam_deny.so\naccount required pam_deny.so\n' > "$stage/pam/other"
python3 socks.py create "$stage" "$1" "$2"
"$stage/danted" -V -f "$stage/danted.conf" || { echo 'STOP: Dante configuration rejected.' >&2; exit 1; }
mv -T "$stage" "$base/proxy"
trap - EXIT
echo 'SOCKS login created in the private proxy directory on Germany.'
