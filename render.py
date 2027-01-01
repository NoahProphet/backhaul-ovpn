"""Render one Backhaul template with a private token on the target host."""
import argparse
import ipaddress
import os
from pathlib import Path
import re
import tomllib

parser = argparse.ArgumentParser()
parser.add_argument("role", choices=["relay", "exit"])
parser.add_argument("relay_ip", type=ipaddress.IPv4Address)
args = parser.parse_args()
os.umask(0o077)
base = Path("/etc/tunnel8444")
filename = "server.toml" if args.role == "relay" else "client.toml"
source = Path(__file__).parent / args.role / (filename + ".example")
token = (base / "shared").read_text().strip()
if not re.fullmatch("[0-9a-f]{64}", token):
    raise SystemExit("Expected a shared file containing 32 hex-encoded random bytes")
config = source.read_text().replace("RELAY_IPV4", str(args.relay_ip))
config = config.replace("REPLACE_WITH_SHARED_SECRET", token)
try:
    tomllib.loads(config)
except tomllib.TOMLDecodeError:
    raise SystemExit("Invalid Backhaul TOML") from None
with (base / filename).open("x") as output:
    output.write(config)
