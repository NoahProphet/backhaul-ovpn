#!/usr/bin/env bash
# Install only the management command. No unit reload, account changes or service restart.
set -euo pipefail
export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin LC_ALL=C
umask 077
cd -- "$(dirname -- "$0")"
[[ $EUID == 0 ]] || { echo 'Run sudo bash install-socksuser.sh on Germany.' >&2; exit 1; }
target=/usr/local/sbin/socksuser
perl -MDB_File -e 1
command -v openssl >/dev/null
test -x /usr/bin/python3
if [[ -e $target || -L $target ]]; then
    if [[ -f $target && ! -L $target && $(stat -c '%u:%g:%a:%h' "$target") == 0:0:755:1 ]] &&
       cmp -s socksuser "$target"; then
        "$target" list >/dev/null
        echo 'socksuser is already current.'
        exit 0
    fi
    echo 'STOP: a different socksuser command exists. Review it before replacing.' >&2
    exit 1
fi
if command -v socksuser >/dev/null; then
    echo 'STOP: socksuser already exists elsewhere in PATH.' >&2
    exit 1
fi
tmp=$(mktemp /usr/local/sbin/.socksuser.XXXXXXXX)
trap 'rm -f -- "$tmp"' EXIT
install -m 0755 -o root -g root socksuser "$tmp"
"$tmp" list >/dev/null
ln -T "$tmp" "$target"
echo 'Installed /usr/local/sbin/socksuser on Germany.'
