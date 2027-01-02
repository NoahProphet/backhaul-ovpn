# Manual installation on two Ubuntu 24.04 amd64 hosts

Use this procedure on **fresh, dedicated paths**. On a working installation, use the [service map and checks](README.md#service-map) first. Replacing the CA, token or relay certificate can disconnect clients. The scripts build binaries and generate private files. You control installation, firewall changes and service startup.

Run commands from the repository root in Bash. On **both** hosts set the following values in the current shell. Substitute your own addresses. A needs the address present on its interface and B's actual public source as seen by A.

```bash
export RELAY_IPV4=192.0.2.10
export EXIT_IPV4=198.51.100.20
export UPLINK=eth0
```

## 1. Check for conflicts and save the baseline

Keep a second SSH session open. Check cloud firewalls, container mappings, reverse proxies, IPv6 listeners and local firewall managers. Stop on overlapping rules, interfaces or ports. Reserve **443/tcp, 8444/tcp and 1080/tcp on A**, **127.0.0.1:1194/tcp and 127.0.0.1:1080/tcp on B**, tun8444 and 10.84.44.0/24. A wildcard TCP listener also occupies loopback. UDP 1194 is independent.

```bash
sudo ss -lntup
ip -br addr
ip -4 route show table all
ip rule
sudo iptables-save | grep -E '443|8444|1080|1194|MASQUERADE|DNAT' || true
sudo nft list tables
sudo ufw status verbose
systemctl list-unit-files | grep -Ei 'backhaul|openvpn|8444'
if command -v docker >/dev/null; then sudo docker ps --format '{{.Ports}}'; fi
```

On B verify `test -c /dev/net/tun`, `ip route get "$RELAY_IPV4"` and `ip route get 1.1.1.1`. The latter must use the selected uplink. This guide assumes A uses iptables with INPUT ACCEPT, UFW inactive, and B runs active UFW with established return traffic allowed. Adapt the rules to your manager if those conditions differ. Preserve SSH and existing policies. Do not reload or flush the entire ruleset.

On both hosts, install missing dependencies after reviewing the package transaction. On B include openvpn, golang-go and ufw. The build downloads the module's requested Go toolchain if needed. Do not enable a new firewall manager over a live one.

```bash
sudo apt-get update
sudo apt-get install --no-install-recommends ca-certificates curl openssl python3 iproute2 iptables util-linux
# B only
sudo apt-get install --no-install-recommends openvpn golang-go ufw perl libpam-modules libwrap0
```

On each host run the following once. The initial mkdir fails if the directory exists. Check for unit name collisions, including disabled units in other systemd paths, before installing anything.

```bash
sudo bash <<'BASELINE'
set -eu
umask 077
mkdir -m 0700 /etc/tunnel8444
cd /etc/tunnel8444
iptables-save > prior.rules
sysctl -n net.ipv4.ip_forward > prior.forward
ss -Hlnptu > prior.listeners
systemctl list-units --type=service --state=running --no-legend > prior.services
if test -f /etc/ufw/user.rules; then cp -p /etc/ufw/user.rules prior.ufw; fi
BASELINE
```

## 2. Prepare A, the WSS relay

The [build script](build-backhaul.sh) checks SHA-256 before extracting anything. Run it unprivileged. The [key generator](generate-keys.sh) creates an IP-SAN certificate, private key and random token. The [renderer](render.py) reads the token from the root-only directory. It refuses to overwrite an existing TOML file.

```bash
bash build-backhaul.sh relay
sudo install -m 0755 backhaul /etc/tunnel8444/backhaul
sudo bash generate-keys.sh relay "$RELAY_IPV4"
sudo python3 render.py relay "$RELAY_IPV4"
sudo install -m 0600 relay/relay.env.example /etc/tunnel8444/relay.env
sudoedit /etc/tunnel8444/relay.env
```

Set both IPs in relay.env. Check that the **German egress** is the allowed source. Permit TCP 443 from that source and TCP 8444 from VPN clients and TCP 1080 only from trusted SOCKS clients in the provider firewall. The local filter drops other IPv4 sources on A's dedicated 443 address. The unit removes its own rule on stop. Avoid saving its runtime rule in another persistence mechanism.

```bash
sudo install -m 0644 relay/*.service /etc/systemd/system/
sudo systemd-analyze verify /etc/systemd/system/{relay8444-filter,backhaul8444}.service
sudo systemctl daemon-reload
sudo systemctl enable --now backhaul8444.service
sudo iptables -S INPUT | grep -- '--dport 443 '
sudo ss -lntp 'sport = :443'
```

Verify a new SSH login. TCP 8444 and 1080 become available after B connects.

## 3. Transfer just the trust certificate and shared token

Use a trusted workstation with pinned SSH host keys and SSH aliases `relay-a` and `exit-b`. The following Bash pipeline requires noninteractive sudo for the two tar commands. Use an authenticated private file transfer if your sudo policy requires a terminal. Keep the token out of command arguments, history, terminal output and the checkout. The WSS private key stays on A.

```bash
set -o pipefail
ssh -T relay-a 'sudo -n tar -C /etc/tunnel8444 -cf - wss.crt shared' |
  ssh -T exit-b 'sudo -n tar -C /etc/tunnel8444 --keep-old-files -xf -'
```

Compare `sudo openssl x509 -in /etc/tunnel8444/wss.crt -noout -fingerprint -sha256` on both hosts. On B verify the IP and trust chain before starting the tunnel.

```bash
sudo openssl s_client -connect "$RELAY_IPV4:443" -verify_ip "$RELAY_IPV4" \
  -verify_return_error -CAfile /etc/tunnel8444/wss.crt </dev/null 2>/dev/null | grep 'Verify return code: 0'
```

### Copy with a sudo password

**A · Iran** — stage the two files for your SSH user. The last line prints a temporary folder name. Write down that path. The certificate fingerprint is safe to compare.

```bash
transfer=$(sudo mktemp -d /tmp/relay8444.XXXXXXXX)
sudo install -m 0600 -o "$(id -un)" /etc/tunnel8444/{wss.crt,shared} "$transfer/"
sudo chown "$(id -un)" "$transfer"
sudo openssl x509 -in /etc/tunnel8444/wss.crt -noout -fingerprint -sha256
echo "$transfer"
```

**Your computer** — use a private folder. Replace the usernames, example IPs and temporary folder with your own. The first two SCP commands download the files. The last sends them to Germany.

```sh
cd ~
mkdir relay8444-transfer
cd relay8444-transfer
scp alice@192.0.2.10:/tmp/relay8444.XXXXXXXX/wss.crt .
scp alice@192.0.2.10:/tmp/relay8444.XXXXXXXX/shared .
ssh bob@198.51.100.20 'mkdir -m 0700 ~/relay8444-in'
scp wss.crt shared bob@198.51.100.20:relay8444-in/
```

**Germany** — copy the files into the private directory you created in step 1. For the interactive installer use `/root/tunnel8444-import` instead and create it first with `sudo mkdir -m 0700 /root/tunnel8444-import`.

```bash
sudo install -m 0600 ~/relay8444-in/{wss.crt,shared} /etc/tunnel8444/
sudo openssl x509 -in /etc/tunnel8444/wss.crt -noout -fingerprint -sha256
```

Compare the two fingerprints. Remove the temporary copies from the computer, Iran's temporary folder and Germany's private receiving folder after verification. Keep the root-owned originals.

## 4. Prepare B, the VPN exit

The build pins the v0.7.2 source archive, enables validation in its WSS dialer, and compiles in the relay IPv4. The service restricts Go's trust store to the transferred certificate and an empty directory. The private VPN CA is separate from the WSS certificate.

```bash
bash build-backhaul.sh exit "$RELAY_IPV4"
sudo install -m 0755 verified-client /etc/tunnel8444/verified-client
sudo install -d -m 0700 /etc/tunnel8444/trust-empty
sudo bash generate-keys.sh exit
sudo python3 render.py exit "$RELAY_IPV4"
sudo install -m 0600 exit/vpn.conf.example /etc/tunnel8444/vpn.conf
sudo install -m 0600 exit/exit.env.example /etc/tunnel8444/exit.env
sudoedit /etc/tunnel8444/exit.env
# Build the isolated authenticated proxy once. It refuses to overwrite an existing login.
sudo bash setup-socks.sh "$RELAY_IPV4" "$UPLINK"
sudo install -m 0644 exit/*.service /etc/systemd/system/
sudo systemd-analyze verify /etc/systemd/system/{vpn8444,socks1080,backhaul8444}.service
sudo systemctl daemon-reload
```

Set UPLINK in exit.env to the same interface as the shell variable. Back up ca.key, ca.crt, server.key, server.crt and tls.key in encrypted storage. The signing key is needed for additional devices.

Check `sysctl net.ipv4.ip_forward`. The reference exit already forwards IPv4. If it is disabled, review forwarding policy for **all** interfaces first. When forwarding is appropriate and the sysctl file is unused, persist it with the following commands. Record whether you made this change.

```bash
sudo sh -c 'set -C; echo net.ipv4.ip_forward=1 > /etc/sysctl.d/90-vpn8444.conf'
sudo sysctl -p /etc/sysctl.d/90-vpn8444.conf
```

Check for duplicate NAT rules before startup. The unit owns one MASQUERADE rule, so skip the illustrative NAT command in the README. Allow only the new subnet to forward from the VPN interface through the uplink. Keep TCP 1194 confined to loopback.

```bash
sudo iptables -t nat -S POSTROUTING
sudo ufw --dry-run route allow in on tun8444 out on "$UPLINK" from 10.84.44.0/24 to any
sudo ufw route allow in on tun8444 out on "$UPLINK" from 10.84.44.0/24 to any
```

Verify fresh SSH access again. Start the server and inspect its listener before starting the tunnel client.

```bash
sudo systemctl enable --now socks1080.service
sudo ss -lntp 'sport = :1080'
sudo python3 -B socks.py local
sudo bash install-socksuser.sh
sudo socksuser list
sudo systemctl enable --now vpn8444.service
sudo ss -lntp 'sport = :1194'
ip -4 addr show dev tun8444
sudo systemctl enable --now backhaul8444.service
systemctl is-enabled vpn8444 backhaul8444
```

## 5. Verify, issue and maintain

Use [socksuser on Germany](SOCKS5.md#manage-users) to issue or revoke separate logins. Keep the command installed while you retain the proxy database.

Confirm that only 127.0.0.1:1080 is listening in Germany. Follow [SOCKS verification and secure credential delivery](SOCKS5.md) before opening TCP 1080 at the provider. The dedicated service owns its own password database.

Follow the [path checks](README.md#verify-the-path) and [client procedure](README.md#issue-a-device-profile). The supplied vpn.conf already accepts multiple names under the client prefix. Verify full IPv4 routing and DNS on a device outside both hosts. Confirm the original production services still have their listeners. The Backhaul units discard process output to prevent credential logging. Check unit status, TCP sockets and certificate identity first. Use `sudo journalctl -u vpn8444 -n 30` locally for VPN errors.

Track the 730-day WSS and VPN server certificates and one-year device certificates. Before WSS renewal, stage both old and new public certificates in B's trust file. Restart the dedicated client, rotate A's matching certificate and key, verify the handshake, then retire the old trust entry. Never regenerate the shared token on just one side.

For teardown, see [Rollback](#rollback).


## Rollback

Before stopping, record the current listeners and keep an SSH session open. These steps disconnect clients on the new tunnel. They leave the original Backhaul and UDP VPN units in place.

On **B · Germany**, confirm `echo "$UPLINK"` still shows the interface you configured in step 1. Stopping vpn8444 removes its dedicated NAT rule.

```sh
sudo systemctl disable --now backhaul8444.service vpn8444.service socks1080.service
sudo ufw route delete allow in on tun8444 out on "$UPLINK" from 10.84.44.0/24 to any
```

On **A · Iran**, stop the WSS listener before removing its source restriction.

```sh
sudo systemctl disable --now backhaul8444.service
sudo systemctl stop relay8444-filter.service
```

If this tunnel alone enabled forwarding, remove the sysctl file you created and restore the previous forwarding value only after checking no other service needs it. If this VPN alone required forwarding, remove the sysctl file you created and restore the old forwarding value. Keep the configuration and keys for recovery. Remove only provider rules added for this deployment.
