#!/usr/bin/env python3
"""Deploy the repository's fixed two-host layout from a trusted SSH workstation."""
import argparse
import io
import ipaddress
import json
import os
from pathlib import Path
import re
import secrets
import shlex
import subprocess
import sys
import tarfile
import tempfile

ROOT = Path(__file__).resolve().parent
FILES = (
    "install.sh", "build-backhaul.sh", "generate-keys.sh", "render.py", "preflight.py",
    "make-client.sh", "agent-host.sh", "agent-test.py",
    "relay/server.toml.example", "relay/relay8444-filter.service", "relay/backhaul8444.service",
    "exit/client.toml.example", "exit/vpn.conf.example", "exit/backhaul8444.service",
    "exit/vpn8444.service", "exit/socks1080.service", "exit/socks1080.conf.example",
    "exit/socks1080.pam.example", "setup-socks.sh", "socks.py", "install-socksuser.sh", "socksuser",
)
PROBE = r"""
import json, sys
from pathlib import Path
role, local_ip, ssh_port = sys.argv[1:]
base = Path('/etc/tunnel8444')
state = 'new'
if base.exists() or base.is_symlink():
    state = 'occupied'
    if (base / ('relay.env' if role == 'relay' else 'exit.env')).is_file():
        state = 'installed'
print(json.dumps(dict(identity=Path('/etc/machine-id').read_text().strip(),
                      ip=local_ip, port=int(ssh_port), state=state)))
"""
# Use the actual egress IP rather than a private interface address on a NATed exit.
ROUTE = r"""
import json, subprocess, sys, urllib.request
def route(ip):
    return json.loads(subprocess.check_output(['ip','-j','-4','route','get',ip]))[0]['dev']
with urllib.request.urlopen('https://api.ipify.org',timeout=12) as response:
    ip=response.read(64).decode('ascii').strip()
dev=route(sys.argv[1])
if dev != route('1.1.1.1'):
    raise SystemExit('Split routing requires manual review.')
print(json.dumps([ip,dev]))
"""


class Stop(Exception):
    pass


def target(value):
    match = re.fullmatch(r"((?:[a-z_][a-zA-Z0-9_-]*@)?[a-zA-Z0-9][a-zA-Z0-9_.-]*)(?::([0-9]+))?", value)
    if not match or not 1 <= int(match[2] or 22) <= 65535:
        raise argparse.ArgumentTypeError("Use an SSH alias or user@host[:port].")
    return match[1], match[2]


def bundle():
    stream = io.BytesIO()
    with tarfile.open(fileobj=stream, mode="w") as archive:
        for name in FILES:
            path = ROOT / name
            if not path.is_file() or path.is_symlink():
                raise Stop(f"Missing deployment source: {name}")
            data = path.read_bytes().replace(b"\r\n", b"\n")
            info = tarfile.TarInfo(name)
            info.size, info.mode = len(data), 0o600
            archive.addfile(info, io.BytesIO(data))
    return stream.getvalue()


class Host:
    def __init__(self, role, dest):
        self.role = role
        name, port = dest
        self.ssh = ["ssh", "-4", "-T", "-o", "BatchMode=yes", "-o", "StrictHostKeyChecking=yes",
                    "-o", "ForwardAgent=no", "-o", "ClearAllForwardings=yes", "-o", "ConnectTimeout=12",
                    "-o", "ControlMaster=no", "-o", "ControlPath=none", "-o", "ServerAliveInterval=20",
                    "-o", "ServerAliveCountMax=3"]
        if port:
            self.ssh.extend(["-p", port])
        self.ssh.append(name)
        self.stage = "/run/tunnel8444-" + secrets.token_hex(12)
        self.args = []
        self.pending = False
        self.staged = False

    def execute(self, command, data=b"", timeout=60, private=False):
        result = subprocess.run([*self.ssh, command], input=data, capture_output=True, timeout=timeout)
        if result.returncode:
            if result.returncode == 255:
                raise Stop(f"{self.role}: SSH failed. Check pinned host key, login and connectivity.")
            if not private:
                # Only expose dedicated installer diagnostics, never arbitrary host output.
                for line in (result.stdout + result.stderr).decode(errors="replace").splitlines():
                    if line.startswith(("STOP:", "Baseline changed:", "Missing prior sockets:",
                                        "Installation failed.", "Cleanup incomplete.", "Retained restricted")):
                        print(line[:200], file=sys.stderr)
            raise Stop(f"{self.role}: remote command failed (status {result.returncode}).")
        return result.stdout

    def probe(self):
        # SSH_CONNECTION gives the assigned address and real SSH port even behind an alias.
        command = f'set -- $SSH_CONNECTION; exec sudo -n python3 - {self.role} "$3" "$4"'
        try:
            return json.loads(self.execute(command, PROBE.encode()))
        except Stop as exc:
            raise Stop(f"{exc} Verify sudo -n id -u and Python 3 on {self.role}.") from None

    def upload(self, data):
        self.execute(f"sudo -n mkdir -m 0700 {self.stage}")
        self.staged = True
        self.execute(f"sudo -n tar -C {self.stage} --no-same-owner -xf -", data)

    def call(self, action, data=b"", private=False):
        print(f"{self.role}: {action}", flush=True)
        cmd = shlex.join(["sudo", "-n", "bash", self.stage + "/agent-host.sh", action, self.role, *self.args])
        try:
            return self.execute(cmd, data, timeout=1800 if action in ("install", "packages") else 120,
                                private=private)
        except Stop as exc:
            raise Stop(f"{action}: {exc}") from None

    def close(self):
        if not self.staged:
            return
        try:
            if self.pending:
                self.call("undo")
            self.execute("sudo -n rm -rf -- " + self.stage)
        except (Stop, subprocess.TimeoutExpired):
            print(f"{self.role}: review temporary state in {self.stage}.", file=sys.stderr)


def inventory(a, b):
    first, second = a.probe(), b.probe()
    if not first["identity"] or first["identity"] == second["identity"]:
        raise Stop("Two distinct server identities are required.")
    states = first["state"], second["state"]
    if states not in (("new", "new"), ("installed", "installed")):
        raise Stop("Partial or unrelated deployment detected. Preserving both hosts for review.")
    relay = ipaddress.IPv4Address(first["ip"])
    public, uplink = json.loads(b.execute("sudo -n python3 - " + str(relay), ROUTE.encode()))
    exit_ip = ipaddress.IPv4Address(public)
    if not relay.is_global or not exit_ip.is_global or relay == exit_ip or relay.is_multicast or exit_ip.is_multicast:
        raise Stop("Require a directly assigned public relay IPv4 and a distinct public exit IPv4.")
    if not re.fullmatch(r"[a-zA-Z0-9][a-zA-Z0-9_.-]{0,14}", uplink):
        raise Stop("Unsupported Internet interface.")
    for host, info, dev in ((a, first, ""), (b, second, uplink)):
        if not 1 <= info["port"] <= 65535:
            raise Stop("Cannot determine SSH port.")
        host.args = [str(relay), str(exit_ip), dev, str(info["port"])]
    return states[0]


def validate_proxy(raw, relay):
    try:
        account = json.loads(raw)
    except (ValueError, UnicodeError):
        raise Stop("Invalid SOCKS credentials stream.") from None
    if (not isinstance(account, dict) or set(account) != {"host", "port", "username", "password"}
            or account["host"] != relay or account["port"] != 1080
            or not isinstance(account["username"], str) or not isinstance(account["password"], str)
            or not re.fullmatch(r"proxy-[a-f0-9]{10}", account["username"])
            or not re.fullmatch(r"[a-f0-9]{40}", account["password"])):
        raise Stop("Unexpected SOCKS endpoint or login format.")


def save_profile(data, proxy):
    if not data.startswith(b"client\n") or not data.rstrip().endswith(b"</key>"):
        raise Stop("Unexpected profile stream. Check the SSH shell for extra output.")
    for tag in (b"tls-crypt", b"ca", b"cert", b"key"):
        if data.count(b"<"+tag+b">") != 1 or data.count(b"</"+tag+b">") != 1:
            raise Stop("Invalid device profile.")
    folder = Path(tempfile.mkdtemp(prefix="vpn8444-", dir=Path.home()))
    profile = folder / "device01.ovpn"
    try:
        with profile.open("xb") as file:
            file.write(data)
        if proxy is not None:
            with (folder / "socks5.json").open("xb") as file:
                file.write(proxy)
    except BaseException:
        (folder / "socks5.json").unlink(missing_ok=True)
        profile.unlink(missing_ok=True)
        folder.rmdir()
        raise
    return profile

def deploy(a, b, check=False):
    state = inventory(a, b)
    archive = bundle()
    for host in (a, b):
        host.upload(archive)
    if state == "new":
        # Complete inventory on both sides before installing packages or touching either firewall.
        for host in (a, b):
            host.call("audit")
        if check:
            print("Both inventories passed. Packages, provider ACLs and live traffic remain untested.")
            return
        for host in (a, b):
            host.call("packages")
        b.pending = True
        b.call("network")
        b.probe()  # A separate, non-multiplexed login before cancelling the recovery timer.
        b.call("confirm")
        b.pending = False
        for host in (a, b):
            host.call("check")
        a.call("install")
        a.probe()
        inputs = a.call("export", private=True)
        if not re.fullmatch(rb"[0-9a-f]{64}\n-----BEGIN CERTIFICATE-----\n[A-Za-z0-9+/=\n]+-----END CERTIFICATE-----\n", inputs):
            raise Stop("Unexpected relay credentials stream.")
        b.call("import", inputs, private=True)
        del inputs
        b.call("install")
        b.probe()
        b.call("finish")
    else:
        print("Existing pair detected. Verifying in place without reinstalling or restarting.")
    relay_fingerprint = a.call("verify").strip()
    if not relay_fingerprint or relay_fingerprint != b.call("verify").strip():
        raise Stop("The relay and exit trust certificates differ.")
    if check:
        print("Existing pair passed service, routing and WSS checks.")
        return
    if state == "installed":
        b.call("accounts")
    login = b.call("socks", private=True)
    if login == b"REVOKED\n":
        login = None
    else:
        validate_proxy(login, a.args[0])
    path = save_profile(b.call("profile", private=True), login)
    print(f"Private profile: {path}", flush=True)
    if login is None:
        print("Original proxy login intentionally revoked. Preserved managed logins; SOCKS test skipped.")
    else:
        print(f"Private SOCKS5 settings: {path.with_name('socks5.json')}", flush=True)
        a.call("socks-test", login, private=True)
        del login
        print("Verified SOCKS5 via Iran: required login, private-target denial and public IPv4 egress.")
    b.call("test")
    print("Verified OpenVPN through the relay, DNS and German IPv4 egress.")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("iran", type=target, help="SSH alias or user@host[:port] for A")
    parser.add_argument("germany", type=target, help="SSH alias or user@host[:port] for B")
    parser.add_argument("--check", action="store_true", help="Inventory only; no installation or profile creation")
    args = parser.parse_args()
    if args.iran == args.germany:
        parser.error("Choose different servers")
    if os.name == "nt" and sys.version_info < (3, 13):
        parser.error("Windows needs Python 3.13+ for private output directory ACLs")
    if os.name != "nt":
        os.umask(0o077)
    a, b = Host("relay", args.iran), Host("exit", args.germany)
    try:
        deploy(a, b, args.check)
    except (Stop, OSError, ValueError, KeyError, subprocess.TimeoutExpired, KeyboardInterrupt) as exc:
        # Remote output can include secrets. Never dump a subprocess or exception payload.
        print("Deployment stopped:", str(exc) if isinstance(exc, Stop) else type(exc).__name__, file=sys.stderr)
        return 1
    finally:
        for host in (b, a):
            host.close()
    return 0


if __name__ == "__main__":
    sys.exit(main())
