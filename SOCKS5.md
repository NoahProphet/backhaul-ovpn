# SOCKS5 through the existing Backhaul tunnel

```text
App ── SOCKS5 TCP 1080 ──► Iran ── existing WSS pool ──► Germany 127.0.0.1:1080 ──► Internet
```

OpenVPN on TCP 8444 and SOCKS5 on TCP 1080 share one WSS tunnel. A SOCKS-aware app can use the proxy while OpenVPN is disconnected. Only connections the app sends to the proxy use Germany.

**Restrict TCP 1080 to trusted client IPs at Iran's provider firewall.** SOCKS username/password authentication sends credentials in cleartext from the device to Iran. WSS protects the link between servers. Use HTTPS for sensitive destinations. [SOCKS authentication security](https://www.rfc-editor.org/rfc/rfc1929#section-3)

## App settings

| Setting | Value |
| --- | --- |
| Type | SOCKS5, TCP CONNECT |
| Address | Iran's public IPv4 |
| Port | 1080 |
| Authentication | Username and password from your private `socks5.json` |
| DNS | Resolve hostnames through the proxy (SOCKS5h) |

In **v2rayN for Windows**, choose **Servers → Add [SOCKS]**, enter these values, save and select **Set as active**. Set the system proxy for apps that follow Windows settings. In **Proxifier**, add a SOCKS5 server, enable authentication and select it for your app. Use one proxy manager at a time. This service supports public IPv4 TCP destinations. It does not carry UDP or provide a system-wide VPN.

## Retrieve the login

**Automatic two-host install:** use the private local `socks5.json` next to `device01.ovpn`. The two files are independent. Repeat deployments preserve the login unless you revoke it. The JSON is a private settings file. Enter the fields separately in your app. [See the shape with dummy values](examples/socks5.json.example).

**Manual or interactive install:** on Germany, copy the file to your own SSH account once. Stop if that name already exists. The following commands never print the password.

```bash
sudo -v
sudo test -s /etc/tunnel8444/proxy/socks5.json &&
  (umask 077; set -C; sudo cat /etc/tunnel8444/proxy/socks5.json > "$HOME/socks5.json")
```

On your computer, use a private folder outside the repo. Substitute your SSH alias for `exit-b`.

```sh
scp exit-b:socks5.json .
```

Open the file privately. After successful transfer, remove the temporary copy on Germany with `rm -- "$HOME/socks5.json"`. Keep the original root-owned copy under /etc/tunnel8444/proxy. Avoid putting the password in a URL, shell history, chat or screenshots.

## Manage users

SSH into **Germany**. New deployments install [socksuser](socksuser) in `/usr/local/sbin`. Run these commands separately.

| Command | Result |
| --- | --- |
| `sudo socksuser list` | Shows usernames only. |
| `sudo socksuser add alice` | Asks for a new password twice with typing hidden. Refuses duplicate names. |
| `sudo socksuser revoke alice` | Removes Alice's login. New authentication attempts fail immediately. |

Give each person a different name. Use 1–32 letters, digits, hyphens or underscores, starting with a letter or digit. Choose a unique password of 16–128 printable ASCII characters. Use a password manager and transfer credentials privately. All users share Iran's IP and port 1080. They need no Linux account or OpenVPN certificate.

**To change a password**, revoke the username and add it again. Keep the two commands separate. Revocation affects future logins. Existing TCP sessions can continue. If an immediate disconnect is required, `sudo systemctl restart socks1080` disconnects **all** proxy users.

**Original generated user:** revoking the user named in Germany’s `socks5.json` removes the server copy and records `initial.revoked`. Files already downloaded keep the old password and should be deleted. Repeat deployments preserve the revocation, deliver OpenVPN independently and skip the SOCKS credential test. Manually added logins stay private. Test them with the curl prompt below.

### Add the command to an existing proxy

In the repo on Germany run:

```bash
git pull --ff-only
sudo bash install-socksuser.sh
sudo socksuser list
```

The [installer](install-socksuser.sh) checks the private database and installs only the command. No service reload or VPN interruption is needed. It recognizes the original `/etc/socks1080/users.db` and the repo’s `/etc/tunnel8444/proxy/accounts.db`. It refuses missing or ambiguous databases and unrelated commands. It never writes to the system password database. Account updates are serialized and replace a verified 0600 copy atomically.

## Verify the tunnel

**Germany** · Confirm Dante listens only on 127.0.0.1. The local test rejects anonymous and incorrect logins, then checks valid login and denial of loopback targets. Run it from the checkout.

```bash
systemctl is-active socks1080 backhaul8444 vpn8444
sudo ss -lntp 'sport = :1080'
sudo python3 -B socks.py local
```

**Iran** · Confirm Backhaul owns both listeners. Germany needs outbound TCP 443 to Iran. Keep Germany's TCP 1080 closed at the provider.

```bash
sudo ss -lntp '( sport = :1080 or sport = :8444 )'
```

**Your computer** · Disconnect OpenVPN and use the app's proxy test. For a terminal test, replace the example IP and username. Curl prompts for the password privately. The result should equal Germany's public IPv4.

```sh
curl -fsS --proxy socks5h://192.0.2.10:1080 --proxy-user YOUR_USERNAME https://api.ipify.org
```

On Windows use `curl.exe`. If local tests pass but the external connection times out, check Iran's provider rules and the client's current public IP.

## Files and maintenance

* Iran's [server template](relay/server.toml.example) publishes TCP 1080 and 8444. Germany's [Backhaul client](exit/client.toml.example) uses the existing WSS pool.
* [setup-socks.sh](setup-socks.sh) uses Ubuntu's Dante binary. If absent, it extracts the executable from the APT archive without starting the system danted service. An extracted copy needs a manual update when Ubuntu publishes a fix. Preserve the credential directory and validate the replacement with `danted -V` before restarting only socks1080.
* [socks1080.service](exit/socks1080.service) mounts a private [PAM policy](exit/socks1080.pam.example) inside its own namespace. [socks.py](socks.py) generates a random login and writes a salted password hash to a separate database. A [Dante rule](exit/socks1080.conf.example) limits access to loopback clients and blocks private, metadata and local destinations. No system login is issued.
* Existing VPN-only installations stop for review. Adding the [second port](relay/server.toml.example) to a live Backhaul configuration can disconnect VPN users. Back up the private TOML, verify no clients are connected and schedule a maintenance window before editing it. Never overwrite the shared token or restart other tunnels.

To suspend proxy access on Germany, run `sudo systemctl stop socks1080`. Remove provider access to 1080 on Iran as well. This leaves OpenVPN running. To resume, run `sudo systemctl start socks1080` and restore your source allowlist.
