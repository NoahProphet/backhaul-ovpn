# Backhaul WSS + OpenVPN TCP

Use two Ubuntu servers to give your phone or laptop a German IPv4 address. The device connects to **Iran on TCP 8444**. Germany connects back to Iran on **TCP 443** using WebSocket over TLS (WSS). Germany runs OpenVPN and sends the client's IPv4 traffic to the Internet.

```text
Phone ── TCP 8444 ──► Iran (A) ◄── WSS TCP 443 ── Germany (B)
                                                    │
                                       OpenVPN on 127.0.0.1:1194
                                                    │
                                              Internet exit
```

This guide walks through a **manual installation**. Run one block at a time and stop if a command fails. If you prefer prompts, use the [interactive installer](INSTALL.md) instead. Choose one method per host. For an existing installation, skip to [verification](#verify-the-path).

[Prepare both servers](#1-get-ready) → [Check ports](#2-check-ports-and-protect-ssh) → [Start Iran](#3-start-the-relay-in-iran) → [Transfer files](#4-copy-two-files-from-iran-to-germany) → [Start Germany](#5-start-openvpn-and-backhaul-in-germany) → [Create a profile](#issue-a-device-profile) → [Test](#verify-the-path)

## 1. Get ready

You need two fresh **Ubuntu 24.04 LTS amd64** servers, one public IPv4 each, a regular account with sudo on each, and a computer with SSH and SCP. Germany needs a working TUN device. Keep your provider's web console available in case you lose SSH access.

Open three terminals. Keep the two SSH sessions open throughout. Each code block tells you where to run it.

| Terminal | Where you type | What it does |
| --- | --- | --- |
| **A · Iran** | SSH session on the Iranian server | Receives phone connections and hosts the WSS listener |
| **B · Germany** | SSH session on the German server | Runs the VPN, signs profiles and provides Internet access |
| **Computer** | Local PowerShell, macOS Terminal or Linux shell | Transfers files privately between machines |

**Computer** — open each connection in its own tab. Replace the usernames and IPs with yours. Compare the first SSH fingerprint with the provider console before accepting it. For a custom SSH port use `ssh -p PORT` and `scp -P PORT`.

```sh
ssh alice@192.0.2.10
```

```sh
ssh bob@198.51.100.20
```

**Both servers** — install the common tools and download the repository. Review the package list before accepting. If you already cloned the repo, just enter its directory.

```bash
sudo -v
sudo apt-get update
sudo apt-get install --no-install-recommends git ca-certificates curl openssl python3 iproute2 iptables nftables util-linux
git clone https://github.com/NoahProphet/backhaul-ovpn.git
cd backhaul-ovpn
git rev-parse --short HEAD
```

Check that both copies show the same commit. Run every server command below from this folder. If you reconnect, run `cd ~/backhaul-ovpn` and set your variables again.

**B · Germany** — install the VPN and build tools. Record the public IP and look for the word after `dev` in the route output. For example, `dev ens3` means your Internet interface is `ens3`.

```bash
sudo apt-get install --no-install-recommends openvpn golang-go ufw
curl -4fsS https://api.ipify.org
echo
ip -4 route get 1.1.1.1
test -c /dev/net/tun && echo 'TUN available'
```

**Both servers** — replace these two example IPs before pasting. Use the same values on both servers. The examples below are reserved for documentation.

```bash
export RELAY_IPV4=192.0.2.10
export EXIT_IPV4=198.51.100.20
```

**B · Germany** — replace `eth0` with the interface you just found. Both routes should use that interface.

```bash
export UPLINK=eth0
ip -4 route get "$RELAY_IPV4"
ip -4 route get 1.1.1.1
```

## 2. Check ports and protect SSH

In the provider dashboard, keep your current SSH rule on both servers. Add the following inbound TCP rules. Keep return traffic and Germany's outbound Internet access available.

| Host | TCP port | Allowed source |
| --- | --- | --- |
| Iran | 443 | Germany's public IPv4 only, with /32 |
| Iran | 8444 | Client networks. For roaming phones, allow any IPv4 if needed. |
| Germany | 1194 | No public rule. OpenVPN listens only on loopback. |

**A · Iran** — confirm the relay IP appears on a local interface. The socket command should return no TCP listeners. If a website, SSH or another tunnel uses either port, stop here. The relay's filter restricts access to 443.

```bash
ip -br -4 addr
sudo ss -lntp '( sport = :443 or sport = :8444 )'
sudo iptables -S INPUT
sudo ufw status verbose
```

This guide assumes Iran has inactive UFW and an ACCEPT input policy with no conflicting rules. Keep your current firewall if it differs and review [manual prerequisites](MANUAL.md#1-check-for-conflicts-and-save-the-baseline). Never disable an active firewall to make the check pass.

**B · Germany** — check the VPN listener, subnet and UFW. TCP 1194 on loopback or a wildcard address is a conflict. An existing UDP 1194 listener can coexist. Stop if another route covers `10.84.44.0/24`, or if `tun8444` already exists.

```bash
sudo ss -lntup 'sport = :1194'
ip -br link
ip -4 route show table all
sudo ufw status verbose
sysctl net.ipv4.ip_forward
```

If UFW is inactive **on a fresh Germany server with no other firewall manager**, allow your actual SSH port first. Replace 22 if needed. Review any existing rules with `sudo ufw show added`. Keep your current session open and verify a second SSH login after enabling UFW. If UFW is already active, skip this block. [Ubuntu firewall guide](https://documentation.ubuntu.com/server/how-to/security/firewalls/)

```bash
sudo ufw allow 22/tcp
sudo ufw enable
sudo ufw status verbose
```

If forwarding is **0**, review the server's forwarding policy first. This setting affects all interfaces. On a dedicated exit with forwarding denied by default, enable it once and record the change for rollback. Skip this block if the value is already **1**.

```bash
sudo sh -c 'set -C; echo net.ipv4.ip_forward=1 > /etc/sysctl.d/90-vpn8444.conf'
sudo sysctl -p /etc/sysctl.d/90-vpn8444.conf
```

**Both servers** — run the installer's read-only checks. Choose **1** on Iran and **2** on Germany. Enter the addresses from step 1 and Germany's interface when prompted. This command checks for occupied systemd names, tunnel mappings, ports, overlapping routes and firewall rules. A fresh setup should report **Local preflight passed** on each host. Resolve any conflict before continuing.

```bash
sudo bash install.sh --check
```

**Both servers** — create the private directory once and save the current state. If the directory exists, stop and inspect it. Keep these snapshots private.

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

## 3. Start the relay in Iran

**A · Iran** — run the build as your regular user. It checks the archive's SHA-256 before extraction. The remaining commands install the binary, generate a fresh TLS certificate and token, and write the private server configuration. The two shell variables fill in the firewall settings.

```bash
bash build-backhaul.sh relay
sudo install -m 0755 backhaul /etc/tunnel8444/backhaul
sudo bash generate-keys.sh relay "$RELAY_IPV4"
sudo python3 render.py relay "$RELAY_IPV4"
printf 'RELAY_IPV4=%s\nEXIT_IPV4=%s\n' "$RELAY_IPV4" "$EXIT_IPV4" |
  sudo sh -c 'umask 077; set -C; cat > /etc/tunnel8444/relay.env'
```

**A · Iran** — install the relay and its source filter. The relay starts the filter automatically.

```bash
sudo install -m 0644 relay/*.service /etc/systemd/system/
sudo systemd-analyze verify /etc/systemd/system/{relay8444-filter,backhaul8444}.service
sudo systemctl daemon-reload
sudo systemctl enable --now backhaul8444.service
systemctl is-active relay8444-filter backhaul8444
sudo ss -lntp 'sport = :443'
sudo iptables -S INPUT | grep -- '--dport 443 '
```

Expect two `active` lines and your Iran IP on TCP 443. Check the filter exempts Germany's IP. Port 8444 may appear only after Germany connects. Verify a new SSH login before continuing.

## 4. Copy two files from Iran to Germany

Only the public certificate `wss.crt` and the secret token file `shared` go to Germany. Leave `wss.key` on Iran. This method works with normal sudo password prompts. Use a private computer and keep the temporary files outside the repository and cloud-synced folders.

**A · Iran** — stage the two files for your SSH user. The last line prints a temporary folder name. Write down that path. The certificate fingerprint is safe to compare.

```bash
transfer=$(sudo mktemp -d /tmp/relay8444.XXXXXXXX)
sudo install -m 0600 -o "$(id -un)" /etc/tunnel8444/{wss.crt,shared} "$transfer/"
sudo chown "$(id -un)" "$transfer"
sudo openssl x509 -in /etc/tunnel8444/wss.crt -noout -fingerprint -sha256
echo "$transfer"
```

**B · Germany** — make a private receiving folder. If it already exists, inspect it before proceeding.

```bash
mkdir -m 0700 ~/relay8444-in
```

**Computer** — replace the example addresses, usernames and `XXXXXXXX` with the actual values. Use the same temporary folder from Iran for both downloads. Start in your private home directory. On Windows PowerShell, `cd ~` goes there.

```sh
cd ~
mkdir relay8444-transfer
cd relay8444-transfer
scp alice@192.0.2.10:/tmp/relay8444.XXXXXXXX/wss.crt .
scp alice@192.0.2.10:/tmp/relay8444.XXXXXXXX/shared .
scp wss.crt shared bob@198.51.100.20:relay8444-in/
```

**B · Germany** — compare the fingerprint with Iran's. If it differs, stop. The second check should print `Verify return code: 0 (ok)`. A timeout usually means the relay address, source restriction or provider firewall needs review.

```bash
openssl x509 -in ~/relay8444-in/wss.crt -noout -fingerprint -sha256
```

```bash
sudo install -m 0600 ~/relay8444-in/{wss.crt,shared} /etc/tunnel8444/
sudo openssl s_client -connect "$RELAY_IPV4:443" -verify_ip "$RELAY_IPV4" \
  -verify_return_error -CAfile /etc/tunnel8444/wss.crt </dev/null 2>/dev/null |
  grep 'Verify return code: 0'
```

After verification, remove the temporary copies. On **A** run `rm -- "$transfer/shared" "$transfer/wss.crt"` and `rmdir "$transfer"` in the same session. On **B** run `rm -- ~/relay8444-in/{shared,wss.crt}` and `rmdir ~/relay8444-in`. On your **computer**, delete only the two downloaded files in `relay8444-transfer`. Preserve the copies in /etc/tunnel8444 on both servers.

## 5. Start OpenVPN and Backhaul in Germany

**B · Germany** — build the client as your regular user. The first build may take a few minutes while Go downloads its tools. This build verifies the relay IP against the certificate you transferred. The VPN uses a separate certificate authority (CA) to sign device profiles.

```bash
bash build-backhaul.sh exit "$RELAY_IPV4"
sudo install -m 0755 verified-client /etc/tunnel8444/verified-client
sudo install -d -m 0700 /etc/tunnel8444/trust-empty
sudo bash generate-keys.sh exit
sudo python3 render.py exit "$RELAY_IPV4"
sudo install -m 0600 exit/vpn.conf.example /etc/tunnel8444/vpn.conf
printf 'UPLINK=%s\n' "$UPLINK" | sudo sh -c 'umask 077; set -C; cat > /etc/tunnel8444/exit.env'
sudo install -m 0644 exit/*.service /etc/systemd/system/
sudo systemd-analyze verify /etc/systemd/system/{vpn8444,backhaul8444}.service
sudo systemctl daemon-reload
```

**B · Germany** — preview the forwarding rule. It should allow the VPN subnet to leave through the selected interface. If the preview is correct, add it. The VPN service handles address translation (NAT) on startup.

```bash
sudo ufw --dry-run route allow in on tun8444 out on "$UPLINK" from 10.84.44.0/24 to any
```

```bash
sudo ufw route allow in on tun8444 out on "$UPLINK" from 10.84.44.0/24 to any
sudo systemctl enable --now vpn8444.service
sudo ss -lntp 'sport = :1194'
ip -4 addr show dev tun8444
```

Expect **127.0.0.1:1194** and **10.84.44.1/24**. If TCP 1194 is public, stop `vpn8444.service` and check the `local` line in [vpn.conf](exit/vpn.conf.example). Once loopback is correct, open the return tunnel.

```bash
sudo systemctl enable --now backhaul8444.service
systemctl is-active vpn8444 backhaul8444
sudo ss -tn state established dst "$RELAY_IPV4:443"
```

**A · Iran** — look for both listeners now. Confirm a fresh SSH login still works on each server.

```bash
sudo ss -lntp '( sport = :443 or sport = :8444 )'
```

## Issue a device profile

**B · Germany** — run this as your regular SSH user from the repository root. The script creates a device certificate and a single file containing everything OpenVPN Connect needs. The supplied server configuration already supports multiple client names.

```bash
sudo install -o root -g root -m 0700 make-client.sh /usr/local/sbin/make-client-8444
sudo /usr/local/sbin/make-client-8444 "$RELAY_IPV4" "$(id -un)" iphone
ls -l ~/vpn8444-profiles/iphone.ovpn
```

Use a new name for each additional device, such as `laptop`. Run only the second command again with the new name. The [generator](make-client.sh) issues a one-year certificate. Keep an encrypted backup of Germany's CA and server credentials. Deleting a profile file leaves its certificate valid.

**Computer** — replace Germany's username and address. The file contains a private key. Store it privately and transfer the complete file to your device over a trusted channel.

```sh
cd ~
scp bob@198.51.100.20:vpn8444-profiles/iphone.ovpn .
```

On iPhone, install **OpenVPN Connect**, open the downloaded file in **Files**, tap **Share → OpenVPN**, import and connect. If the app asks for a URL, switch to file import. On desktop, open OpenVPN Connect and select the .ovpn file. [OpenVPN profile import guide](https://openvpn.net/connect-docs/import-profile/)

## Verify the path

**B · Germany** — expect two active services, a forwarding allowance for tun8444 and a VPN masquerade rule. Save the IPv4 printed by the last command.

```bash
systemctl is-active vpn8444 backhaul8444
systemctl is-enabled vpn8444 backhaul8444
sudo ufw status | grep tun8444
sudo iptables -t nat -nvL POSTROUTING | grep vpn8444
curl -4fsS https://api.ipify.org
echo
```

**Phone** — connect over cellular or a different Wi-Fi network. Open [the IPv4 check](https://api.ipify.org). The number should match Germany's result. Open another website by name to check DNS. This setup tunnels IPv4 only. IPv6 can still use the phone's own network.

**A · Iran** — confirm boot configuration. The filter starts automatically as a dependency. Compare the current listeners with the snapshot on both machines.

```bash
systemctl is-enabled backhaul8444
systemctl is-active relay8444-filter backhaul8444
sudo ss -lntup
sudo cat /etc/tunnel8444/prior.listeners
```

## Troubleshooting

| Symptom | First check |
| --- | --- |
| A port is occupied | Use `sudo ss -lntp` to identify the owner. Leave the existing service in place. |
| Germany cannot verify WSS | Recheck both certificate fingerprints, the IP in the certificate and Germany's actual public source allowed on 443. |
| Iran has 443 but no 8444 | Check the established connection on B in step 5. Compare the two shared files privately. |
| Profile import says a block is unclosed | Transfer the .ovpn again as a file. Compare `sha256sum` on Germany with `Get-FileHash` in PowerShell. |
| VPN connects but sites fail | Check forwarding, UFW, the interface in exit.env and the NAT counters while opening a site. |
| Handshake stalls | Try Wi-Fi and cellular separately. Check the VPN log below for the time of the attempt. |

**B · Germany** — inspect errors locally. Remove identifying details before sharing any log lines. The dedicated Backhaul units suppress process output to keep credentials private.

```bash
sudo journalctl -u vpn8444.service -n 30 --no-pager
```

## Roll back only this deployment

Before stopping, record the current listeners and keep an SSH session open. These steps disconnect clients on the new tunnel. They leave the original Backhaul and UDP VPN units in place.

On **B · Germany**, confirm `echo "$UPLINK"` still shows the interface you configured in step 1. Stopping vpn8444 removes its dedicated NAT rule.

```sh
sudo systemctl disable --now backhaul8444.service vpn8444.service
sudo ufw route delete allow in on tun8444 out on "$UPLINK" from 10.84.44.0/24 to any
```

On **A · Iran**, stop the WSS listener before removing its source restriction.

```sh
sudo systemctl disable --now backhaul8444.service
sudo systemctl stop relay8444-filter.service
```

Compare current state with `prior.rules`, `prior.forward`, `prior.listeners` and `prior.services` in the dedicated directory. B also has `prior.ufw`. Use the snapshots for comparison so later production changes survive. Verify a fresh SSH login to both hosts and check the original listeners again. Configuration and keys stay on disk after rollback.

If you enabled forwarding in step 2 and no other application needs it, remove only the file you created and restore the old value on **B**.

```bash
sudo rm -- /etc/sysctl.d/90-vpn8444.conf
sudo sysctl -w net.ipv4.ip_forward=0
```

Remove only the provider rules added for this deployment. Keep the private directory for recovery. For certificate renewal and installation details see [the maintenance guide](MANUAL.md#5-verify-issue-and-maintain).

## Service map

Both hosts run Ubuntu 24.04 LTS on x86-64. The dedicated working directory is `/etc/tunnel8444` (root, 0700), with secret files mode 0600. Unit files live in `/etc/systemd/system/`.

| Host | Unit | Files and behavior |
| --- | --- | --- |
| A | relay8444-filter.service | Required by the relay. Restricts TCP 443 on the relay IPv4 to the German egress IPv4. |
| A | backhaul8444.service | `backhaul -c /etc/tunnel8444/server.toml` binds TCP 443 and publishes TCP 8444 after the client connects. |
| B | vpn8444.service | `openvpn --config /etc/tunnel8444/vpn.conf` opens TCP 1194 on loopback and manages the dedicated NAT rule. |
| B | backhaul8444.service | `verified-client -c /etc/tunnel8444/client.toml` requires vpn8444 and initiates WSS to A. |

### Backhaul

The [v0.7.2 release](https://github.com/Musixal/Backhaul/releases/tag/v0.7.2) Linux amd64 archive had SHA-256 `57bf95c2eabeddb1152d2e94ac42f4310883ce0fb909ee2a57bd53503b2dabbc`. This digest applies to the downloaded archive. B uses a separate build from the tagged source.

The [upstream WSS dialer](https://github.com/Musixal/Backhaul/blob/v0.7.2/internal/utils/network/ws_dialer.go) skips certificate verification. In B's source tree, the WSS TLS configuration replaces that setting with `ServerName` set to the relay IPv4. B was built with Go 1.23.1 using `CGO_ENABLED=0 go build -trimpath -o ../verified-client .`. The service sets `SSL_CERT_FILE=/etc/tunnel8444/wss.crt` and `SSL_CERT_DIR=/etc/tunnel8444/trust-empty`. The relay certificate has an IP subject alternative name. Verify this change after every rebuild. An IP change requires updating the certificate, trust file, client build, firewall and client profiles.

| Configuration | Iran | Germany |
| --- | --- | --- |
| Backhaul | [Server](relay/server.toml.example) | [Client](exit/client.toml.example) |
| systemd | [WSS relay](relay/backhaul8444.service) and [port filter](relay/relay8444-filter.service) | [WSS client](exit/backhaul8444.service) and [OpenVPN with NAT](exit/vpn8444.service) |
| Host settings | [Allowed addresses](relay/relay.env.example) | [Internet interface](exit/exit.env.example) and [VPN settings](exit/vpn.conf.example) |

The [manual reference](MANUAL.md) includes an alternative SSH transfer for operators with noninteractive sudo. The [interactive guide](INSTALL.md) covers automated installation and recovery.
