# Interactive installer for Iran and Germany

Run [install.sh](../install.sh) on each server. It installs one role per machine. Existing `/etc/tunnel8444` directories, matching services and occupied ports stop the installation.

## 1. Check both hosts

Use Ubuntu 24.04 amd64 with sudo. Follow the [package and firewall prerequisites](../INSTALL.md#1-check-both-servers-before-installing) first. Keep an SSH session open.

**Both servers** · Start as a regular user.

```bash
git clone https://github.com/NoahProphet/backhaul-ovpn.git
cd backhaul-ovpn
sudo bash install.sh --check
```

| Prompt | Iran | Germany |
| --- | --- | --- |
| Server | `1` | `2` |
| Iran IPv4 | Public IPv4 assigned to Iran | Same address |
| Germany IPv4 | Germany's public egress IPv4 | Same address |
| Internet interface | Skipped | Value after `dev` in `ip route get 1.1.1.1` |

Both hosts must pass. If a port is busy, leave its owner running. Review the [conflict report and recovery steps](../INSTALL.md#conflict-and-failure-behavior) before retrying.

## 2. Install Iran

Allow TCP 443 from Germany and TCP 8444 from clients at the provider. Run the command below, select **1**, repeat the IPs and type **INSTALL**.

```bash
sudo bash install.sh
systemctl is-active relay8444-filter backhaul8444
```

Expect two active services. Test a new SSH login.

## 3. Transfer credentials

Use [SSH with noninteractive sudo](../INSTALL.md#3-transfer-the-two-private-deployment-inputs) or [SCP with a sudo password](../MANUAL.md#copy-with-a-sudo-password). For SCP use the import folder below as the destination on Germany. Compare the SHA-256 certificate fingerprints. Germany expects these two root-owned files with mode 0600 in a root-owned 0700 directory.

```text
/root/tunnel8444-import/
├── wss.crt
└── shared
```

Keep the private key on Iran. The installer reads the token from disk. Never paste it into a prompt.

## 4. Install Germany

Select **2**, enter both IPs and the uplink, then type **INSTALL**. Germany checks the certificate before building the WSS client.

```bash
sudo bash install.sh
systemctl is-active vpn8444 backhaul8444
sudo ss -lntp 'sport = :1194'
```

Expect two active services and TCP 1194 on loopback. On Iran, check `sudo ss -lntp 'sport = :8444'`. Then [issue the first profile](../README.md#issue-a-device-profile), [test the exit IP](../README.md#verify-the-path) and [remove the temporary copies](../INSTALL.md#4-install-germany-and-verify).

If startup fails, the installer attempts to undo changes on that host and keeps the private files for inspection. Check [recovery](../INSTALL.md#conflict-and-failure-behavior) before retrying.
