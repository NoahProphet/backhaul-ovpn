# Backhaul WSS + OpenVPN TCP

Clients connect to an Iranian relay on **TCP 8444**. A Backhaul client in Germany maintains an outbound WSS connection to the relay on **TCP 443**. Germany terminates OpenVPN on loopback and provides the public IPv4 exit.

```text
Phone or laptop ── OpenVPN TCP 8444 ──► A (Iran)
                                       ▲
                                       │ WSS TCP 443 initiated by B
                                       │
Internet ◄── eth0 ◄── tun8444 ◄── OpenVPN ◄── Backhaul client on B (Germany)
                                 127.0.0.1:1194 TCP
```

Port 8443 already serves a live Backhaul tunnel through 9443. This deployment has its own units, credentials and configuration. Germany's existing UDP 1194 service uses tun0. The new TCP listener can share the port number because it uses a different transport.

This runbook uses RELAY_IPV4 and EXIT_IPV4 for the two public addresses. Keep their values, credentials, private keys and generated profiles outside Git. The examples describe the installed system. Rebuilding the German client also requires the local TLS verification change described below.

## Interactive installer

For a fresh pair of Ubuntu 24.04 amd64 hosts, run the preflight on **both servers** from the checkout. Choose **1 · Iran** for the relay or **2 · Germany** for the exit. Enter the relay IPv4, Germany's public egress IPv4 and, on Germany, the uplink interface.

```bash
sudo bash install.sh --check
```

Once both hosts pass, run `sudo bash install.sh` on Iran, [transfer the two inputs privately](INSTALL.md#3-transfer-the-two-private-deployment-inputs), then run the same installer on Germany. Review the [interactive guide](INSTALL.md) for the firewall assumptions and recovery steps. The installer refuses an existing deployment and leaves occupied ports in place.

## Deploy from the repository

Start with the [manual installation guide](MANUAL.md). It covers the host checks, verified downloads, WSS client build, private key generation, transfer between hosts, firewall setup and startup order.

| Task | A · Iran | B · Germany |
| --- | --- | --- |
| Tunnel configuration | [server.toml](relay/server.toml.example) | [client.toml](exit/client.toml.example) |
| Backhaul unit | [Relay](relay/backhaul8444.service) | [Verified client](exit/backhaul8444.service) |
| Network policy | [Source filter](relay/relay8444-filter.service) and [addresses](relay/relay.env.example) | [VPN unit with NAT](exit/vpn8444.service) and [uplink](exit/exit.env.example) |
| VPN endpoint | TCP 8444 on the relay | [OpenVPN server](exit/vpn.conf.example) |

Run [build-backhaul.sh](build-backhaul.sh) as an ordinary user. Run [generate-keys.sh](generate-keys.sh) and [render.py](render.py) separately on each host. Only the WSS public certificate and shared token travel from A to B.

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

Both sides use the same randomly generated token. The placeholders below require substitution in private files. [Backhaul configuration reference](https://github.com/Musixal/Backhaul/blob/v0.7.2/README.md)

**A · server.toml**

```toml
[server]
bind_addr = "RELAY_IPV4:443"
transport = "wss"
token = "REPLACE_WITH_SHARED_SECRET"
tls_cert = "/etc/tunnel8444/wss.crt"
tls_key = "/etc/tunnel8444/wss.key"
web_port = 0
sniffer = false
log_level = "warn"
ports = ["RELAY_IPV4:8444=127.0.0.1:1194"]
```

**B · client.toml**

```toml
[client]
remote_addr = "RELAY_IPV4:443"
transport = "wss"
token = "REPLACE_WITH_SHARED_SECRET"
connection_pool = 4
web_port = 0
sniffer = false
log_level = "warn"
```

### OpenVPN and routing on B

OpenVPN 2.6.19 uses a dedicated CA, mutual certificate authentication, TLS 1.2 or newer and tls-crypt. The server verifies the client certificate purpose and common-name prefix. Each profile verifies the server purpose and exact name `relay8444-server`. The following excerpt shows the multi-device policy and routing settings. [OpenVPN 2.6 manual](https://openvpn.net/community-docs/community-articles/openvpn-2-6-manual/)

```conf
local 127.0.0.1
port 1194
proto tcp4-server
dev tun8444
dev-type tun
disable-dco
topology subnet
server 10.84.44.0 255.255.255.0
ca ca.crt
cert server.crt
key server.key
tls-crypt tls.key
dh none
tls-version-min 1.2
remote-cert-tls client
verify-x509-name relay8444-client name-prefix
data-ciphers AES-256-GCM:AES-128-GCM:CHACHA20-POLY1305
push "redirect-gateway def1"
push "dhcp-option DNS 1.1.1.1"
push "dhcp-option DNS 9.9.9.9"
keepalive 10 60
persist-key
persist-tun
user nobody
group nogroup
verb 3
```

IPv4 forwarding was already enabled. UFW permits forwarding from `10.84.44.0/24` on tun8444 to eth0. The VPN unit adds the following rule on start and deletes it on stop.

```sh
sudo iptables -t nat -A POSTROUTING -s 10.84.44.0/24 -o eth0 -m comment --comment vpn8444 -j MASQUERADE
```

The client receives two IPv4 routes, 0.0.0.0/1 and 128.0.0.0/1. IPv6 is outside this deployment. The existing VPN and Docker networks use 172.16.16.0/24, 172.17.0.0/16 and 172.18.0.0/16.

## Issue a device profile

On B the installed generator is `~/make-client-8444.sh`. The [repository copy](make-client.sh) takes a relay IPv4 and a local account instead of embedding deployment identifiers. It needs Bash, OpenSSL, OpenVPN, sudo, flock, ss and systemd. Install the reviewed copy in a root-owned location and substitute your actual values.

```bash
sudo install -o root -g root -m 0700 make-client.sh /usr/local/sbin/make-client-8444
sudo /usr/local/sbin/make-client-8444 RELAY_IPV4 LOCAL_USER --enable-multiple
sudo /usr/local/sbin/make-client-8444 RELAY_IPV4 LOCAL_USER iphone
```

The one-time flag changes an exact client name to a prefix. It skips an already enabled policy. On the first change it checks for active TCP clients, saves a vpn.conf.before-clients backup, restarts only vpn8444 and restores the backup if startup fails. Schedule that change while disconnected. For subsequent devices run only the last command with a unique device name.

The generator signs a P-256 client certificate for 365 days and exports a mode-0600 file under the selected account's home in `vpn8444-profiles/`. It retains the issued certificate under `/etc/tunnel8444/clients/`. Deleting a downloaded file does not revoke a certificate. There is no automated revocation workflow here.

Transfer the complete .ovpn file privately via SFTP, then use Files → Share → OpenVPN on iOS. The profile includes a private key. Give each device its own profile. The iOS layout puts tls-crypt first and each closing tag on a separate line. If import reports an unclosed block, compare the transferred file size and hash with the source and transfer it again as a file. [OpenVPN iOS transfer guide](https://openvpn.net/connect-docs/help-transferring-ovpn-ios/)

## Verify the path

On A, check both listeners and the restricted source rule. Preserve the existing 8443 and 9443 listeners.

```sh
systemctl is-active relay8444-filter backhaul8444 backhaul-vpn
sudo ss -lntp '( sport = :443 or sport = :8444 or sport = :8443 or sport = :9443 )'
sudo iptables -S INPUT | grep -- '--dport 443 '
```

On B, set RELAY_IPV4 in your shell. Expect certificate verification code 0, an established WSS pool, TCP 1194 on loopback, and the original UDP listener.

```sh
sudo openssl s_client -connect "$RELAY_IPV4:443" -verify_ip "$RELAY_IPV4" \
  -CAfile /etc/tunnel8444/wss.crt -verify_return_error </dev/null 2>/dev/null | grep 'Verify return'
systemctl is-active vpn8444 backhaul8444
sudo ss -tn state established dst "$RELAY_IPV4:443"
sudo ss -lntup 'sport = :1194'
ip -4 route show dev tun8444
sysctl net.ipv4.ip_forward
sudo ufw status | grep tun8444
sudo iptables -t nat -nvL POSTROUTING | grep vpn8444
curl -4fsS https://api.ipify.org
```

Connect the phone to TCP 8444 on A. Check that the assigned address belongs to the VPN subnet, DNS works and [the public IPv4](https://api.ipify.org) matches B's curl result. An isolated client on A received 10.84.44.2, negotiated AES-256-GCM and matched B's egress. The operator confirmed a working phone connection. Earlier Windows and Germany tests stalled during TLS negotiation after certificate verification. If that recurs, compare the same profile on Wi-Fi and cellular and check TCP retransmissions on A using `ss -tin 'sport = :8444'`.

## Roll back only this deployment

Before stopping, record the current listeners and keep an SSH session open. These steps disconnect clients on the new tunnel. They leave the original Backhaul and UDP VPN units in place.

On B, stopping vpn8444 removes its masquerade rule.

```sh
sudo systemctl disable --now backhaul8444.service vpn8444.service
sudo ufw route delete allow in on tun8444 out on eth0 from 10.84.44.0/24 to any
```

On A, stop the WSS listener before removing its source restriction.

```sh
sudo systemctl disable --now backhaul8444.service
sudo systemctl stop relay8444-filter.service
```

Compare current state with `prior.rules`, `prior.forward`, `prior.listeners` and `prior.services` in the dedicated directory. B also has `prior.ufw`. Use the snapshots for comparison so later production changes survive. Verify a fresh SSH login to both hosts and check the original listeners again. Configuration and keys stay on disk after rollback.
