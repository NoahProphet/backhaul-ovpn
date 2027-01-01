"""Run one device profile in private Linux namespaces on B without changing host routes."""
from contextlib import closing
import ctypes
import http.client
from pathlib import Path
import selectors
import socket
import ssl
import subprocess
import sys
import tempfile
import threading
import time


def run(*command):
    return subprocess.check_output(command, timeout=10, stderr=subprocess.DEVNULL, text=True)


def isolated_network(work):
    # Both the DNS mount and the tunnel routes disappear when the last process exits.
    if ctypes.CDLL(None).unshare(0x40000000 | 0x00020000) != 0:  # CLONE_NEWNET | CLONE_NEWNS
        raise SystemExit("STOP: private test namespaces unavailable.")
    run("mount", "--make-rprivate", "/")
    resolver = work / "resolv.conf"
    resolver.write_text("nameserver 1.1.1.1\nnameserver 9.9.9.9\noptions timeout:3 attempts:1\n")
    run("mount", "--bind", str(resolver), "/etc/resolv.conf")
    run("ip", "link", "set", "lo", "up")
    run("ip", "link", "add", "stub0", "type", "dummy")
    run("ip", "addr", "add", "192.0.2.2/30", "dev", "stub0")
    run("ip", "link", "set", "stub0", "up")
    run("ip", "route", "add", "default", "via", "192.0.2.1")


def bridge(listener, external):
    # external was connected in the original network namespace. The only other
    # endpoint is an isolated loopback socket. Forward the OpenVPN bytes verbatim.
    try:
        client, _ = listener.accept()
        with client, selectors.DefaultSelector() as selector:
            selector.register(client, selectors.EVENT_READ, external)
            selector.register(external, selectors.EVENT_READ, client)
            while True:
                for key, _ in selector.select():
                    data = key.fileobj.recv(65536)
                    if not data:
                        return
                    key.data.sendall(data)
    except OSError:
        return


def test(relay, expected):
    profile = Path("/etc/tunnel8444/clients/relay8444-client-device01/device01.ovpn").read_text()
    remote = f"remote {relay} 8444\n"
    if profile.count(remote) != 1:
        raise SystemExit("STOP: profile endpoint mismatch.")
    with socket.create_connection((relay, 8444), timeout=12) as external, \
            tempfile.TemporaryDirectory(dir="/run") as folder:
        # Create the listening socket after unshare, otherwise it stays on the host.
        isolated_network(Path(folder))
        external.settimeout(None)
        with socket.socket() as inside:
            inside.bind(("127.0.0.1", 0))
            inside.listen(1)
            port = inside.getsockname()[1]
            threading.Thread(target=bridge, args=(inside, external), daemon=True).start()
            config = profile.replace(remote, f"remote 127.0.0.1 {port}\n")
            vpn = subprocess.Popen(["openvpn", "--config", "stdin", "--disable-dco", "--dev", "tun0"],
                                   stdin=subprocess.PIPE, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
            try:
                vpn.stdin.write(config.encode())
                vpn.stdin.close()
                for _ in range(50):
                    if vpn.poll() is not None:
                        raise SystemExit("STOP: OpenVPN handshake failed.")
                    if "dev tun0" in run("ip", "-4", "route", "get", "1.1.1.1"):
                        break
                    time.sleep(1)
                else:
                    raise SystemExit("STOP: client did not receive a VPN route.")
                for address in ("1.1.1.1", "129.1.1.1"):
                    if "dev tun0" not in run("ip", "-4", "route", "get", address):
                        raise SystemExit("STOP: incomplete IPv4 routes.")
                if "10.84.44." not in run("ip", "-4", "addr", "show", "dev", "tun0"):
                    raise SystemExit("STOP: no VPN address.")
                with closing(http.client.HTTPSConnection("api.ipify.org", timeout=10,
                                                         context=ssl.create_default_context())) as conn:
                    conn.request("GET", "/")
                    response = conn.getresponse()
                    if response.status != 200 or response.read(64).decode().strip() != expected:
                        raise SystemExit("STOP: unexpected VPN exit IP.")
            finally:
                if vpn.poll() is None:
                    vpn.terminate()
                    try:
                        vpn.wait(timeout=5)
                    except subprocess.TimeoutExpired:
                        vpn.kill()
                        vpn.wait()


if __name__ == "__main__":
    try:
        test(*sys.argv[1:])
    except (OSError, ValueError, subprocess.SubprocessError, http.client.HTTPException):
        raise SystemExit("STOP: isolated VPN test failed. Check relay TCP 8444, TUN, DNS and NAT.") from None
