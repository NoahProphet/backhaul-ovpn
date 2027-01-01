"""Read-only checks for the fixed 8444 layout. Never print raw firewall or process arguments."""
import argparse
import ipaddress
import json
from pathlib import Path
import re
import subprocess
import tomllib


def run(*cmd):
    result = subprocess.run(cmd, capture_output=True, text=True, timeout=20)
    if result.returncode:
        raise SystemExit(f"Could not inspect {' '.join(cmd[:2])}. Stopping.")
    return result.stdout


def require(condition, reason):
    if not condition:
        raise SystemExit("STOP: " + reason)


def address(value):
    ip = ipaddress.IPv4Address(value)
    require(not (ip.is_multicast or ip.is_loopback or ip.is_unspecified or ip.is_link_local
                 or ip.is_reserved), "Provide a usable host IPv4 address.")
    return str(ip)


def check_sockets(role):
    ports = {"443", "8444", "1080"} if role == "relay" else {"1194", "1080"}
    for row in run("ss", "-Hlnptu").splitlines():
        fields = row.split()
        host, port = fields[4].rsplit(":", 1)
        if port not in ports:
            continue
        owner = re.findall(r'"([^"]+)",pid=(\d+)', row)
        print(f"{fields[0]} {host}:{port} {owner or 'unknown owner'}", flush=True)
        if fields[0] == "tcp":
            require(role == "exit" and port != "1080" and host not in ("*", "[::]", "0.0.0.0", "127.0.0.1"),
                    f"TCP {host}:{port} already in use. Keep the existing listener running.")
    for row in run("ss", "-Htn", "state", "established").splitlines():
        host, port = row.split()[2].rsplit(":", 1)
        if port in ports and (role == "relay" or port == "1080" or host == "127.0.0.1"):
            raise SystemExit(f"Active connection still uses local TCP {host}:{port}.")


def check_backhaul(role):
    """A disconnected relay may reserve a published port before it starts listening."""
    wanted = {443, 8444, 1080} if role == "relay" else {1194, 1080}
    for proc in Path("/proc").glob("[0-9]*"):
        try:
            if "backhaul" not in (proc / "comm").read_text().lower():
                continue
            argv = (proc / "cmdline").read_bytes().decode().strip("\0").split("\0")
            options = iter(argv[1:])
            filename = next((next(options, "") for arg in options if arg in ("-c", "-config", "--config")), "")
            require(filename, f"Inspect the Backhaul configuration manually for PID {proc.name}.")
            path = proc / "cwd" / filename
            require(path.is_file() and path.stat().st_size < 1048576,
                    f"Cannot safely read configuration for Backhaul PID {proc.name}.")
            server = tomllib.loads(path.read_text()).get("server", {})
        except ProcessLookupError:
            continue
        except (OSError, ValueError):
            raise SystemExit(f"Review Backhaul PID {proc.name} manually.") from None
        mappings = [server.get("bind_addr", ""), *server.get("ports", [])]
        for mapping in mappings:
            if not mapping:
                continue
            port = str(mapping).split("=")[0].rsplit(":", 1)[-1].strip()
            require(re.fullmatch(r"\d+(-\d+)?", port),
                    f"Unknown Backhaul mapping on PID {proc.name}. Review manually.")
            bounds = port.split("-")
            for number in wanted:
                require(not int(bounds[0]) <= number <= int(bounds[-1]),
                        f"Backhaul PID {proc.name} reserves port {number}.")


def check_firewall(role, bootstrap=False):
    rules = run("iptables-save")
    require("vpn8444" not in rules and "tun8444" not in rules and "10.84.44." not in rules,
            "Existing firewall rule references the requested VPN.")
    ports = {443, 8444, 1080} if role == "relay" else {1194, 1080}
    for line in rules.splitlines():
        if not line.startswith("-A ") or " -p udp " in line:
            continue
        if role == "relay" and ("-j REDIRECT" in line or "-j DNAT" in line) and "--dport" not in line:
            raise SystemExit("Check broad DNAT or REDIRECT rules manually.")
        for spec in re.findall(r"--(?:dports?|destination-ports)\s+([0-9,:-]+)", line):
            for segment in spec.split(","):
                bounds = re.split("[:-]", segment)
                if not all(bounds):
                    raise SystemExit("Review open-ended firewall port ranges manually.")
                for port in ports:
                    if int(bounds[0]) <= port <= int(bounds[-1]):
                        raise SystemExit(f"Review existing {line.split()[1]} rule for TCP {port}.")
    if role == "relay":
        require(":INPUT ACCEPT " in rules or
                (":INPUT " not in rules and run("iptables", "-S", "INPUT").startswith("-P INPUT ACCEPT")),
                "Relay requires an ACCEPT input policy.")
        require(not Path("/etc/ufw/ufw.conf").exists() or
                "ENABLED=yes" not in Path("/etc/ufw/ufw.conf").read_text(),
                "Relay template requires inactive UFW.")
    elif not bootstrap or (Path("/etc/ufw/ufw.conf").is_file() and
                           "ENABLED=yes" in Path("/etc/ufw/ufw.conf").read_text()):
        require(run("ufw", "status").startswith("Status: active"), "Exit needs active UFW.")
        require("tun8444" not in run("ufw", "status", "numbered"), "Existing UFW route.")
        require("10.84.44." not in Path("/etc/ufw/user.rules").read_text(),
                "Existing UFW user rule overlaps the VPN subnet.")
    tables = run("nft", "list", "tables").splitlines()
    for table in tables:
        require(table in {"table ip filter", "table ip nat", "table ip mangle",
                          "table ip raw", "table ip6 filter", "table ip6 nat",
                          "table inet f2b-table"}, f"Review separate nftables policy in {table}.")


def check_routes(routes):
    vpn = ipaddress.ip_network("10.84.44.0/24")
    for route in routes:
        dst = route.get("dst", "default")
        if dst == "default":
            continue
        network = ipaddress.ip_network(dst, strict=False)
        require(not network.overlaps(vpn),
                f"{network} on {route.get('dev', 'unknown')} overlaps {vpn}.")

def check_containers(role):
    for engine, socket in (("docker", "/run/docker.sock"), ("podman", "/run/podman/podman.sock")):
        if not Path(socket).is_socket():
            continue
        published = run(engine, "ps", "-a", "--format", "{{.Ports}}")
        for low, high in re.findall(r":(\d+)(?:-(\d+))?->[\d-]+/tcp", published):
            for port in ([443, 8444, 1080] if role == "relay" else [1194, 1080]):
                require(not int(low) <= port <= int(high or low),
                        f"{engine} has a published TCP mapping on {port}.")


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("role", choices=["relay", "exit"])
    parser.add_argument("relay_ip", type=address)
    parser.add_argument("exit_ip", type=address)
    parser.add_argument("uplink", nargs="?", default="")
    parser.add_argument("--before-bootstrap", action="store_true",
                        help="Initial inventory only. Recheck all prerequisites after host preparation.")
    args = parser.parse_args()
    require(args.relay_ip != args.exit_ip, "Use two different host addresses.")
    units = ["backhaul8444", "relay8444-filter" if args.role == "relay" else "vpn8444"]
    if args.role == "exit":
        units.append("socks1080")
    for name in units:
        unit = name + ".service"
        state = run("systemctl", "show", unit, "-p", "LoadState", "--value").strip()
        require(state == "not-found", f"{unit} is already loaded, installed or masked.")
        for path in run("systemd-analyze", "unit-paths").splitlines():
            for suffix in ("", ".d"):
                candidate = Path(path) / (unit + suffix)
                require(not candidate.exists() and not candidate.is_symlink(),
                        f"Unit path occupied: {candidate}")
    check_sockets(args.role)
    check_backhaul(args.role)
    check_containers(args.role)
    if not args.before_bootstrap or all(Path("/usr/sbin", tool).exists()
                                        for tool in ("iptables-save", "nft")):
        check_firewall(args.role, args.before_bootstrap)
    addresses = json.loads(run("ip", "-j", "-4", "addr", "show"))
    local = {item["local"] for link in addresses for item in link["addr_info"]}
    if args.role == "relay":
        require(args.relay_ip in local, "Relay IPv4 must be assigned locally.")
    else:
        require(args.relay_ip not in local, "Relay resolves to this server.")
        require(re.fullmatch(r"[a-zA-Z0-9][a-zA-Z0-9_.-]{0,14}", args.uplink),
                "Invalid uplink interface name.")
        require(Path("/dev/net/tun").is_char_device(), "Missing TUN character device.")
        require(not Path("/sys/class/net/tun8444").exists(), "tun8444 already exists.")
        require(args.before_bootstrap or Path("/proc/sys/net/ipv4/ip_forward").read_text().strip() == "1",
                "Forwarding is off. Review the manual forwarding step before proceeding.")
        check_routes(json.loads(run("ip", "-j", "-4", "route", "show", "table", "all")))
        for dst in (args.relay_ip, "1.1.1.1"):
            route = json.loads(run("ip", "-j", "-4", "route", "get", dst))[0]
            require(route.get("dev") == args.uplink, f"Route to {dst} does not use this uplink.")
        require(len(json.loads(run("ip", "-j", "-4", "rule"))) == 3,
                "Custom policy routing requires manual review.")
    print("Local preflight passed.")


if __name__ == "__main__":
    main()
