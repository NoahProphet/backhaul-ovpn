# Backhaul + OpenVPN

Choose **OpenVPN TCP 8444** for a full IPv4 tunnel or **SOCKS5 TCP 1080** for individual apps. Both connect to Iran and exit through Germany using the same WSS connection on TCP 443.

**[SOCKS5 setup and app settings](SOCKS5.md)** · Username and password required. SOCKS5 sends the login in cleartext to Iran. Restrict 1080 to trusted client IPs at the provider.

**[Deploy with an AI agent](AGENTS.md)** · **[Two-host command](DEPLOY.md)** · **[Interactive installer](installer/README.md)** · **[Detailed manual](MANUAL.md)** · **[Configuration files](#service-map)**

Give the agent two trusted SSH connections, **A for Iran** and **B for Germany**. It discovers the addresses and uplink, runs both checks, sets up the tunnel, tests the VPN and saves the VPN profile and proxy login privately.

```bash
python3 deploy.py relay-a exit-b
```

## Manual setup

Use two fresh Ubuntu 24.04 amd64 hosts. Keep SSH open. Run the server commands from the cloned folder. Install Git first if needed with `sudo apt update && sudo apt install git`. Stop on any error or occupied port.

### 1. Both servers

Replace the example addresses on both machines. Iran's IP must be assigned locally. Use Germany's public egress IP.

```bash
git clone https://github.com/NoahProphet/backhaul-ovpn.git
cd backhaul-ovpn
export RELAY_IPV4=192.0.2.10
export EXIT_IPV4=198.51.100.20
```

[Install dependencies and check the firewall](MANUAL.md#1-check-for-conflicts-and-save-the-baseline). On Iran, allow TCP 443 from Germany and 8444 from VPN clients and 1080 only from trusted proxy clients. Germany needs active UFW, IPv4 forwarding and a free `10.84.44.0/24`. Keep Germany’s 1194 and 1080 on loopback.

```bash
sudo bash install.sh --check
```

Choose **1** on Iran and **2** on Germany. Once both checks pass, run this once on each server. Stop if the directory exists.

```bash
sudo mkdir -m 0700 /etc/tunnel8444
```

### 2. Iran

```bash
bash build-backhaul.sh relay
sudo install -m 0755 backhaul /etc/tunnel8444/backhaul
sudo bash generate-keys.sh relay "$RELAY_IPV4"
sudo python3 render.py relay "$RELAY_IPV4"
printf 'RELAY_IPV4=%s\nEXIT_IPV4=%s\n' "$RELAY_IPV4" "$EXIT_IPV4" |
  sudo sh -c 'umask 077; set -C; cat > /etc/tunnel8444/relay.env'
sudo install -m 0644 relay/*.service /etc/systemd/system/
sudo systemctl daemon-reload
sudo systemctl enable --now backhaul8444.service
sudo ss -lntp 'sport = :443'
```

### 3. Transfer two files

Copy `wss.crt` and `shared` using [SCP](MANUAL.md#copy-with-a-sudo-password) or [SSH with noninteractive sudo](MANUAL.md#3-transfer-just-the-trust-certificate-and-shared-token) from Iran to Germany's `/etc/tunnel8444/`. Compare certificate fingerprints. Leave `wss.key` on Iran.

### 4. Germany

Run `ip route get 1.1.1.1` and use the interface after `dev` in place of `eth0`.

```bash
export UPLINK=eth0
sudo apt-get install --no-install-recommends perl libpam-modules libwrap0
bash build-backhaul.sh exit "$RELAY_IPV4"
sudo install -m 0755 verified-client /etc/tunnel8444/verified-client
sudo install -d -m 0700 /etc/tunnel8444/trust-empty
sudo bash generate-keys.sh exit
sudo python3 render.py exit "$RELAY_IPV4"
sudo install -m 0600 exit/vpn.conf.example /etc/tunnel8444/vpn.conf
printf 'UPLINK=%s\n' "$UPLINK" | sudo sh -c 'umask 077; set -C; cat > /etc/tunnel8444/exit.env'
sudo bash setup-socks.sh "$RELAY_IPV4" "$UPLINK"
sudo install -m 0644 exit/*.service /etc/systemd/system/
sudo systemctl daemon-reload
sudo ufw route allow in on tun8444 out on "$UPLINK" from 10.84.44.0/24 to any
sudo systemctl enable --now socks1080.service
sudo python3 -B socks.py local
sudo bash install-socksuser.sh
sudo systemctl enable --now vpn8444.service
sudo systemctl enable --now backhaul8444.service
```

## Use SOCKS5

For automatic installs, open the private `socks5.json` saved next to `device01.ovpn`. For manual installs, [download the login privately](SOCKS5.md#retrieve-the-login). Choose SOCKS5, Iran's IPv4, TCP **1080**, password authentication and remote DNS. You can connect without OpenVPN.

### Manage proxy users on Germany

```bash
sudo socksuser list
sudo socksuser add alice
sudo socksuser revoke alice
```

Add prompts privately for the password twice. Revoke blocks new logins. [Install the command on an older server or manage the first login](SOCKS5.md#manage-users).

## Issue a device profile

On **Germany**, export `RELAY_IPV4` again if you reconnected or used the installer. Give each device a unique name.

```bash
sudo install -o root -g root -m 0700 make-client.sh /usr/local/sbin/make-client-8444
sudo /usr/local/sbin/make-client-8444 "$RELAY_IPV4" "$(id -un)" iphone
ls -l ~/vpn8444-profiles/iphone.ovpn
```

On **your computer**, replace the username and Germany IP. Transfer the downloaded file privately to your phone and import it in **OpenVPN Connect** using file import. The profile contains a private key.

```sh
scp bob@198.51.100.20:vpn8444-profiles/iphone.ovpn .
```

## Verify the path

| Where | Command or check | Expected result |
| --- | --- | --- |
| Iran | `sudo ss -lntp '( sport = :443 or sport = :8444 or sport = :1080 )'` | All three TCP ports listening after Germany connects |
| Germany | `systemctl is-active vpn8444 socks1080 backhaul8444` | Three active services |
| Germany | `sudo ss -lntp 'sport = :1194'` | TCP on 127.0.0.1 only |
| Phone | Connect, open a website and [check IPv4](https://api.ipify.org) | DNS works and IPv4 matches Germany's `curl -4fsS https://api.ipify.org` |

If 8444 is missing, verify [WSS connectivity](MANUAL.md#3-transfer-just-the-trust-certificate-and-shared-token) from Germany. For VPN errors use `sudo journalctl -u vpn8444 -n 30` on Germany.

## Service map

| File | Iran | Germany |
| --- | --- | --- |
| Backhaul config | [server.toml](relay/server.toml.example) | [client.toml](exit/client.toml.example) |
| Backhaul service | [Relay](relay/backhaul8444.service) | [Client](exit/backhaul8444.service) |
| Firewall and NAT | [Source filter](relay/relay8444-filter.service) · [IP settings](relay/relay.env.example) | [VPN unit](exit/vpn8444.service) · [Uplink](exit/exit.env.example) |
| SOCKS5 | [TCP 1080 mapping](relay/server.toml.example) | [Dante](exit/socks1080.conf.example) · [PAM](exit/socks1080.pam.example) · [Unit](exit/socks1080.service) |
| OpenVPN | [Device profile example](examples/phone.ovpn.example) | [Server config](exit/vpn.conf.example) |

The scripts generate certificates and secrets in `/etc/tunnel8444`. Import the generated profile. The example contains placeholders.

## Roll back only this deployment

Follow the [per-host stop and firewall commands](MANUAL.md#rollback). Keep SSH open and verify the original services afterwards.
