"""Create and test one dedicated TCP-only Dante login. Never log the credentials."""
import ipaddress
import json
import os
from pathlib import Path
import re
import secrets
import socket
import ssl
import subprocess
import sys
from contextlib import closing
from http.client import HTTPException, HTTPResponse


def require(ok, message):
    if not ok:
        raise SystemExit("STOP: " + message)


def create(folder, relay, interface):
    os.umask(0o077)
    relay = str(ipaddress.IPv4Address(relay))
    require(re.fullmatch(r"[a-zA-Z0-9][a-zA-Z0-9_.-]{0,14}", interface), "Invalid uplink.")
    networks = json.loads(subprocess.check_output(
        ["ip", "-j", "-4", "addr", "show", "dev", interface, "scope", "global"]))
    addresses = networks[0]["addr_info"]
    require(len(addresses) == 1, "Review the SOCKS egress IP on a multi-address interface.")
    addr = addresses[0]
    network = ipaddress.IPv4Interface(f"{addr['local']}/{addr['prefixlen']}").network
    template = (Path(__file__).parent / "exit/socks1080.conf.example").read_text()
    config = template.replace("UPLINK", interface).replace("EXIT_NETWORK", str(network))
    config = config.replace("RELAY_IPV4", relay)
    username = "proxy-" + secrets.token_hex(5)
    password = secrets.token_hex(20)
    hashed = subprocess.check_output(["openssl", "passwd", "-6", "-stdin"],
                                     input=(password + "\n").encode())
    require(hashed.startswith(b"$6$"), "Password hash generation failed.")
    # Ubuntu 24.04's pam_userdb reads Berkeley DB with the .db extension.
    subprocess.run(["perl", "-MDB_File", "-e", r"""
        use strict; use Fcntl; my %accounts;
        tie %accounts, 'DB_File', 'accounts.db', O_CREAT|O_EXCL|O_RDWR, 0600, $DB_HASH
            or die 'Cannot create private database';
        my $name = <STDIN>; chomp $name;
        my $hash = <STDIN>; chomp $hash;
        $accounts{$name} = $hash;
        untie %accounts;
    """], cwd=folder, input=(username + "\n").encode() + hashed, check=True)
    (folder / "danted.conf").write_text(config)
    with (folder / "socks5.json").open("x") as output:
        json.dump({"host": relay, "port": 1080, "username": username, "password": password},
                  output, indent=2)
        output.write("\n")


def receive(sock, size):
    data = bytearray()
    while len(data) < size:
        part = sock.recv(size - len(data))
        require(part, "SOCKS negotiation closed prematurely.")
        data.extend(part)
    return bytes(data)


def authenticate(sock, user, password):
    sock.sendall(b"\x05\x01\x02")
    require(receive(sock, 2) == b"\x05\x02", "SOCKS username/password method unavailable.")
    sock.sendall(bytes([1, len(user)]) + user + bytes([len(password)]) + password)
    return receive(sock, 2)


def request(sock, address, port):
    name = address.encode("ascii")
    sock.sendall(bytes([5, 1, 0, 3, len(name)]) + name + port.to_bytes(2, "big"))
    head = receive(sock, 4)
    require(head[0] == 5, "Invalid SOCKS reply.")
    if not head[1]:
        require(head[3] in (1, 4), "Unexpected bound address.")
        receive(sock, 6 if head[3] == 1 else 18)
    return head[1]


def verify(host, credentials, expected=None):
    username = credentials["username"].encode()
    password = credentials["password"].encode()

    def connect():
        return socket.create_connection((host, 1080), timeout=12)

    with connect() as sock:
        sock.sendall(b"\x05\x01\x00")
        require(receive(sock, 2) == b"\x05\xff", "Anonymous SOCKS access was not rejected.")
    with connect() as sock:
        status = authenticate(sock, username, b"invalid-test-password")
        require(status[0] == 1 and status[1] != 0,
                "Bad SOCKS password was not explicitly rejected.")
    with connect() as sock:
        require(authenticate(sock, username, password) == b"\x01\x00", "SOCKS login failed.")
        require(request(sock, "127.0.0.1", 1194) == 2, "SOCKS must deny private targets.")
    if expected is None:
        return
    with connect() as sock:
        require(authenticate(sock, username, password) == b"\x01\x00", "Tunnel authentication failed.")
        require(request(sock, "api.ipify.org", 443) == 0, "SOCKS DNS or public CONNECT failed.")
        with ssl.create_default_context().wrap_socket(sock, server_hostname="api.ipify.org") as tls:
            tls.sendall(b"GET / HTTP/1.1\r\nHost: api.ipify.org\r\nConnection: close\r\n\r\n")
            with closing(HTTPResponse(tls)) as response:
                response.begin()
                require(response.status == 200 and response.read(64).decode().strip() == expected,
                        "SOCKS public IPv4 differs from the exit.")


if __name__ == "__main__":
    try:
        mode, *args = sys.argv[1:]
        if mode == "create":
            create(Path(args[0]), args[1], args[2])
        elif mode == "local":
            file = Path("/etc/tunnel8444/proxy/socks5.json")
            require(file.exists(), "Initial login unavailable. Test with a managed login per SOCKS5.md.")
            verify("127.0.0.1", json.loads(file.read_bytes()))
        elif mode == "tunnel":
            relay, expected = args
            account = json.load(sys.stdin)
            require(account["host"] == relay and account["port"] == 1080, "Wrong proxy target.")
            verify(relay, account, expected)
        else:
            raise SystemExit("Usage: socks.py create DIR RELAY_IPV4 UPLINK | local | tunnel RELAY_IPV4 EXIT_IPV4")
    except (OSError, KeyError, ValueError, HTTPException, subprocess.SubprocessError, IndexError):
        raise SystemExit("STOP: SOCKS configuration or connection failed; inspect socks1080 locally.") from None
