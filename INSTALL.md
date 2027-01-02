[Installer quick start](installer/README.md) · [Manual setup](README.md#manual-setup)

# Interactive installation

Use [install.sh](install.sh) once on **Iran** and once on **Germany** from the same reviewed checkout. This is a fresh-install workflow for Ubuntu 24.04 amd64 with systemd. The installer refuses an occupied /etc/tunnel8444 or a matching unit. On an already running pair, use the [health checks](README.md#verify-the-path) instead.

## 1. Check both servers before installing

Keep a second SSH session open to each host. Run the following in a trusted checkout on **each** machine as a regular sudo user. Bash reads your answers locally. There is no need to enter any tunnel credentials.

```bash
sudo bash install.sh --check
```

| Prompt | Iran (1) | Germany (2) |
| --- | --- | --- |
| Iran IPv4 | IPv4 assigned on the relay | Same IPv4 for certificate validation |
| Germany IPv4 | Public source allowed on TCP 443 | Same public egress IP observed by Iran |
| Uplink | No prompt | Interface used to reach Iran and the Internet, e.g. eth0 |

The fixed layout reserves Iran TCP 443, 8444 and 1080, Germany TCP 127.0.0.1:1194 and 127.0.0.1:1080, tun8444 and 10.84.44.0/24. UDP 1194 may coexist. Existing 8443/9443 mappings stay separate. If the checker reports a conflict, keep the existing service running and review the [manual alternative](MANUAL.md). The installer never selects a different endpoint on its own.

**Prerequisites.** Follow [manual section 1](MANUAL.md#1-check-for-conflicts-and-save-the-baseline) for package review. Both hosts also need nftables for inspection, Bash, sudo, util-linux and Python 3.11+ with tomllib. Germany needs OpenVPN 2.6, Go, Perl with DB_File, libwrap0, libpam-modules, TUN, active UFW and IPv4 forwarding already enabled. Review the [forwarding step](MANUAL.md#4-prepare-b-the-vpn-exit) first if needed. Iran uses an ACCEPT input policy and inactive UFW. The installer does not install packages, enable forwarding, change a default policy or switch firewall managers.

**Preflight limits.** Review provider rules, separate network namespaces, dormant or custom tunnel configurations and reverse proxies before confirming. Check that the selected subnet is available at client sites. The [local checker](preflight.py) inspects sockets, existing service paths, active Backhaul configurations with recognized config arguments, container port publications, iptables rules, nftables table names, routes and host-specific prerequisites. A clean local check cannot determine provider policies, a remote NAT address, or a future listener. An unsupported layout can stop the install for manual review.

## 2. Install Iran first

Reserve Iran TCP 1080 for trusted SOCKS5 clients. Apply a provider source allowlist. The shared WSS tunnel encrypts the server-to-server connection only. See [SOCKS5](SOCKS5.md) for the private login and test.

```bash
sudo bash install.sh
```

Choose **1**, repeat the checked addresses and type **INSTALL** after reviewing the plan. Any other nonempty response cancels. The installer builds or extracts binaries under the original sudo user's account, repeats preflight, saves a private baseline in /etc/tunnel8444, creates fresh material and verifies both units. It starts the source restriction before opening WSS. Allow TCP 443 from Germany and TCP 8444 from your clients in the provider firewall. Check a fresh SSH login.

## 3. Transfer the two private deployment inputs

Germany needs the public WSS certificate and the shared token. Keep the WSS private key on Iran. Use a private authenticated transfer. The following **Bash** commands run on a trusted workstation with pinned SSH aliases relay-a and exit-b. They require noninteractive sudo for the commands shown. If your policy requires a terminal, use a private administrative file transfer to the same paths and permissions instead. Do not pipe binary tar data through Windows PowerShell.

```bash
set -euo pipefail
ssh -T exit-b 'sudo -n mkdir -m 0700 /root/tunnel8444-import'
for file in wss.crt shared; do
    ssh -T relay-a "sudo -n cat /etc/tunnel8444/$file" |
        ssh -T exit-b "sudo -n sh -c 'umask 077; set -C; cat > /root/tunnel8444-import/$file'"
done
ssh -T relay-a 'sudo -n openssl x509 -in /etc/tunnel8444/wss.crt -noout -fingerprint -sha256'
ssh -T exit-b 'sudo -n openssl x509 -in /root/tunnel8444-import/wss.crt -noout -fingerprint -sha256'
```

Compare fingerprints before continuing. On Germany the import directory must be root-owned 0700 with two root-owned 0600 regular files. Keep the token out of Git, logs and chat. If transfer fails, inspect the partial files before retrying.

## 4. Install Germany and verify

```bash
sudo bash install.sh
```

Choose **2**, enter the same addresses and the uplink, then confirm **INSTALL**. Germany checks the certificate and relay IPv4 over TCP 443, builds the verified client, and generates its own VPN CA and server credentials. It adds one UFW forwarding allowance and starts vpn8444, whose systemd unit owns the scoped NAT rule. It checks TCP loopback, the new route, NAT, and the new client's established connection to Iran before enabling startup.

Check a new SSH session to both hosts. On Iran run `sudo ss -lntp '( sport = :8444 or sport = :1080 )'` after Germany connects. Follow [end-to-end verification](README.md#verify-the-path), [device issuance](README.md#issue-a-device-profile) and the [certificate maintenance notes](MANUAL.md#5-verify-issue-and-maintain). A TCP connection alone cannot prove VPN egress. After confirming the path and backing up the private material, delete the two temporary copies on Germany.

```bash
sudo rm -- /root/tunnel8444-import/shared /root/tunnel8444-import/wss.crt
sudo rmdir /root/tunnel8444-import
```

Germany installs [socksuser](SOCKS5.md#manage-users) for ongoing account administration. Run `sudo socksuser list` over SSH on Germany. Issuing accounts does not restart the tunnel.

## Conflict and failure behavior

* The confirmation gate precedes downloads and server changes. The installer checks again after the build and creates unit paths exclusively. Do not run competing maintenance operations during installation.
* Each local attempt records prior services, addresses and ports, selected service PIDs, forwarding state and firewall snapshots. It compares original listeners and selected service PIDs during activation. A changed baseline stops the attempt. A service that changes independently needs investigation.
* On a caught failure after directory creation, the exit trap attempts to stop only the new units, remove the new forwarding allowance and remove only unit files created by the attempt. It keeps the restricted directory and snapshots for diagnosis. Inspect the result before moving the directory aside. Never flush the firewall or blindly restore an old snapshot.
* Each server is independent. A failed Germany installation leaves the Iranian relay available for another attempt. For a completed installation, power loss, SSH loss or incomplete cleanup, use the [per-host rollback procedure](README.md#roll-back-only-this-deployment). Substitute the chosen uplink for eth0. If the filter is still active, keep it in place until the dedicated WSS listener has stopped.
* To exercise conflict and failure fixtures, run `bash test-installer.sh` as a regular user. The tests use simulated commands and disposable paths.
