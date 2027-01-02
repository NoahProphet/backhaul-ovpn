# Two SSH logins → OpenVPN and authenticated SOCKS5

Tell the agent **“Deploy this repo. A is Iran and B is Germany. Follow AGENTS.md.”** Supply both SSH connections together. The agent can use [deploy.py](deploy.py) directly without further choices.

## Run it yourself

From the checkout on a trusted workstation with OpenSSH and Python 3.11+ (3.13+ on Windows), use two SSH config aliases or `user@host[:port]`. Commands below use the aliases `relay-a` and `exit-b`. Use `python` on Windows if needed.

```bash
python3 deploy.py --check relay-a exit-b
python3 deploy.py relay-a exit-b
```

The first command inventories both servers. It temporarily stages the reviewed source in a private random directory under /run. It does not install packages, generate keys, or change services or firewall rules. A check on an installed pair verifies its services, certificates and routes.

The second command is the deployment authorization. It runs unattended. It prints a **local path** to device01.ovpn under a new private directory in your home. Send that file privately to the device and import it in OpenVPN Connect. The same private folder contains the SOCKS settings. Successful live tests verify both paths. [Check from the phone's network too](README.md#verify-the-path).

## Access and defaults

* Both hosts need pinned SSH host keys, noninteractive authentication and `sudo -n` access or root SSH with sudo installed. Confirm a fresh login to both using `ssh -o BatchMode=yes -o StrictHostKeyChecking=yes relay-a sudo -n id -u` and repeat for exit-b. Expect 0. Put the key path, username and port in your private SSH configuration. The coordinator never reads your SSH private key or stores passwords.
* Use two dedicated Ubuntu 24.04 amd64 systemd hosts with distinct machine IDs, working IPv4, Python 3, TUN on Germany and working package mirrors. Iran's SSH destination IPv4 must be the public IPv4 assigned on the server. Germany needs one stable public source as seen by Iran. Direct IPv4 SSH is required.
* Allow Iran TCP **443 from Germany** and **8444 from VPN clients** and **1080 from trusted SOCKS clients only** at the provider. Keep SSH available. Germany needs outbound TCP to Iran on 443 and 8444 for the test. The coordinator cannot change provider ACLs via SSH. Both builds require GitHub access. Germany needs Ubuntu's universe repository for dante-server. Germany also needs Go module downloads, public DNS and HTTPS to api.ipify.org for egress detection.
* [A](relay/server.toml.example) publishes TCP 8444 and 1080 over WSS. [B](exit/client.toml.example) delivers traffic to [OpenVPN](exit/vpn.conf.example) at 127.0.0.1:1194 TCP and to [Dante](exit/socks1080.conf.example) on 127.0.0.1:1080. Default VPN subnet is 10.84.44.0/24. Authorizing this workflow includes installing missing dependencies, issuing the device profile and adding the dedicated units and scoped firewall rules.

## What happens

1. Discover A's assigned IPv4 and Germany's egress IP and route. Stop on duplicate hosts, existing reservations, occupied ports, overlaps, or incompatible policy. Both inventory checks run before either host installs packages.
2. Install missing packages without removing or upgrading existing packages. On a clean exit only, prepare inactive UFW and IPv4 forwarding if necessary. Preserve the detected SSH port, arm a three-minute recovery timer, and verify a new SSH session before cancelling it. Existing complex networks require review. The agent never disables Iran's active firewall to make it fit the relay layout.
3. Run the existing [installer](installer/README.md) on Iran. Stream the public certificate and shared token through authenticated SSH into Germany's root-only staging directory. Germany verifies Iran's certificate and builds its own verified WSS client. The private WSS key stays on Iran. Germany generates a separate VPN CA and signs the profile.
4. Check listeners, systemd startup, WSS identity, VPN route and NAT. Run a real OpenVPN client using an isolated network and mount namespace on Germany. Its outer TCP connection goes to Iran's public 8444. Its DNS and HTTPS requests must leave through the VPN with Germany's IPv4. This requires permission to create namespaces and a working TUN device. It leaves the host's default route and resolver in place.

## SOCKS5 delivery

Germany installs the dependencies, creates one dedicated proxy login, and checks authentication before starting the WSS client. The coordinator saves **socks5.json** next to **device01.ovpn** in the private workstation folder. It passes the login over SSH in memory to a transient test on Iran. That test connects to Iran's public IPv4 listener, checks anonymous and bad-password denial, confirms that loopback access is blocked and checks Germany's exit IPv4 over HTTPS. This does not test a phone's provider ACL. Test from the intended client as well. See [SOCKS5 settings](SOCKS5.md).

## Proxy accounts on Germany

The exit installs the root-owned [socksuser](socksuser) command. A verified existing pair can receive this helper on a full run. `--check` never installs it. An unrelated executable at the destination stops installation. See [list, add and revoke](SOCKS5.md#manage-users).

## Repeating a run

A matching installed pair with both services is checked without reinstalling. If the initial login was revoked with `socksuser`, the runner preserves the user database, skips the SOCKS device file and test, and reports the skip. It does not create replacement passwords. Otherwise it reuses the initial login. It also reuses the dedicated device01 certificate and profile stored privately in Germany's issuance directory. Use [make-client.sh](make-client.sh) for another device. Disconnect active TCP VPN clients before repeating the live test, or use `--check` for service checks only.

Older VPN-only pairs, mixed, incomplete or incompatible installations stop for review. Each host's installer handles its own startup rollback. Successful earlier stages, packages, network prerequisites and restricted recovery files can remain after a later failure. Read [recovery](INSTALL.md#conflict-and-failure-behavior) and [rollback](MANUAL.md#rollback) before retrying. Never delete an existing CA just to retry.

Run `python3 -B test-deploy.py` for offline SSH simulations. The fixtures do not access either server. For local Ubuntu checks also run `bash test-installer.sh` as a regular user.
