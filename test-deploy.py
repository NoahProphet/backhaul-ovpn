"""Offline coordinator tests. No real SSH process, sudo, credentials or server changes."""
import argparse
from contextlib import redirect_stdout, redirect_stderr
import io
import os
from pathlib import Path
import shutil
import subprocess
import tarfile
import tempfile
import unittest
from unittest.mock import patch

import deploy

# Synthetic markers only; never use deployment inputs as fixtures.
TRANSFER = b"ab" * 32 + b"\n-----BEGIN CERTIFICATE-----\nZHVtbXk=\n-----END CERTIFICATE-----\n"
PROFILE = b"client\n" + b"".join(
    b"<%s>\nfixture\n</%s>\n\n" % (tag, tag) for tag in [b"tls-crypt", b"ca", b"cert", b"key"]
)


class FakeHost:
    def __init__(self, role, events, state="new"):
        self.role, self.events, self.state = role, events, state
        self.pending = False
        self.fail = None
        self.identity = role
        self.fingerprint = b"SHA256 Fingerprint=fixture"
        self.ip = "8.8.8.8" if role == "relay" else "10.0.0.10"

    def record(self, action):
        self.events.append((self.role, action))
        if self.fail == action:
            raise deploy.Stop("expected failure")

    def probe(self):
        self.record("probe")
        return {"identity": self.identity, "ip": self.ip, "port": 2222, "state": self.state}

    def execute(self, command, data):
        self.record("route")
        return b'["9.9.9.9","ens3"]'

    def upload(self, data):
        self.record("upload")

    def call(self, action, data=b"", private=False):
        self.record(action)
        if action in ("export", "import", "profile"):
            if not private:
                raise AssertionError("Private operation not marked private")
        if action == "import" and data != TRANSFER:
            raise AssertionError("Wrong deployment transfer")
        return {"export": TRANSFER, "profile": PROFILE, "verify": self.fingerprint}.get(action, b"")


class DeploymentTests(unittest.TestCase):
    def setUp(self):
        self.events = []
        self.a = FakeHost("relay", self.events)
        self.b = FakeHost("exit", self.events)
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.home = Path(directory.name)
        mock_home = patch.object(Path, "home", return_value=self.home)
        mock_home.start()
        self.addCleanup(mock_home.stop)

    def test_artifacts(self):
        with tarfile.open(fileobj=io.BytesIO(deploy.bundle())) as tar:
            self.assertEqual(tar.getnames(), list(deploy.FILES))
            for info in tar:
                self.assertTrue(info.isfile())
                self.assertNotIn(b"\r", tar.extractfile(info).read())
                self.assertFalse(info.name.endswith((".key", ".ovpn", ".crt", ".env")))
        for role in ("relay", "exit"):
            files = {f"{role}/{f.name}" for f in (deploy.ROOT / role).glob("*.service")}
            self.assertTrue(files.issubset(deploy.FILES))

    def test_role_answers_match_real_installer(self):
        bash = os.environ.get("TEST_BASH") or shutil.which("bash")
        if not bash:
            self.skipTest("Install Bash or set TEST_BASH to its executable")
        helper = (deploy.ROOT / "agent-host.sh").read_text()
        # Exercise only the input adapter. The substitute bash reads the installer's
        # real prompt functions, then checks the confirmation and exits.
        adapter = helper.split("    check|install)\n", 1)[1].split("        if [[ $mode == install", 1)[0]
        fixture = r"""
set -euo pipefail
dirname() { echo .; }
ip() { :; }
source ./install.sh
bash() {
    local approval
    choose
    ask approval 'Approval'
    [[ $role == "$expected" && $relay_ip == 192.0.2.10 && $exit_ip == 198.51.100.20 ]]
    [[ $uplink == "$expected_dev" ]]
    if [[ $mode == install ]]; then
        [[ $approval == INSTALL && $# == 1 ]]
    else
        [[ $approval != INSTALL && $2 == --check ]]
    fi
}
relay=192.0.2.10
exit_ip=198.51.100.20
for expected in relay exit; do
    for mode in check install; do
        role=$expected
        expected_dev=
        if [[ $role == exit ]]; then expected_dev=ens3; fi
        uplink=$expected_dev
""" + adapter + "\n    done\ndone\n"
        subprocess.run([bash, "-c", fixture], cwd=deploy.ROOT, check=True,
                       stdout=subprocess.DEVNULL, timeout=10)

    def test_clean_pair(self):
        with redirect_stdout(io.StringIO()) as output:
            deploy.deploy(self.a, self.b)
        self.assertNotIn("ZHVtbXk", output.getvalue())
        self.assertNotIn("<key>", output.getvalue())
        self.assertEqual(self.b.args, ["8.8.8.8", "9.9.9.9", "ens3", "2222"])
        self.assertEqual(self.a.args[2], "")
        self.assertEqual([x for x in self.events if x[1] in ("audit","check","install","export","import","test")],
                         [("relay","audit"), ("exit","audit"), ("relay","check"), ("exit","check"),
                          ("relay","install"), ("relay","export"), ("exit","import"),
                          ("exit","install"), ("exit","test")])
        self.assertEqual(next(self.home.rglob("*.ovpn")).read_bytes(), PROFILE)

    def test_no_changes_before_both_pass(self):
        self.b.fail = "audit"
        with self.assertRaises(deploy.Stop):
            deploy.deploy(self.a, self.b)
        self.assertNotIn(("relay", "packages"), self.events)
        self.assertFalse(list(self.home.iterdir()))

    def test_check_only(self):
        deploy.deploy(self.a, self.b, check=True)
        self.assertEqual({phase for _, phase in self.events}, {"probe", "route", "upload", "audit"})

    def test_existing_pair(self):
        self.a.state = self.b.state = "installed"
        deploy.deploy(self.a, self.b, check=True)
        self.assertEqual(self.events[-2:], [("relay","verify"), ("exit","verify")])
        self.assertNotIn(("exit","install"), self.events)
        self.b.fingerprint = b"different certificate"
        with self.assertRaises(deploy.Stop):
            deploy.deploy(self.a, self.b)
        self.assertNotIn(("exit","profile"), self.events)

    def test_unsafe_inventory(self):
        for state, identity, ip in [("installed", "relay", "8.8.8.8"), ("new", "exit", "8.8.8.8"),
                                    ("new", "relay", "10.0.0.1"), ("new","relay","9.9.9.9")]:
            self.a.state, self.a.identity, self.a.ip = state, identity, ip
            with self.assertRaises(deploy.Stop):
                deploy.deploy(self.a, self.b)
            self.assertNotIn(("exit", "upload"), self.events)

    def test_ssh_uses_pinned_keys_and_no_shell(self):
        for bad in ("-oProxyCommand=x", "foo:0", "test;id", "user:pass@host", "a:99999"):
            with self.assertRaises(argparse.ArgumentTypeError):
                deploy.target(bad)
        host = deploy.Host("exit", deploy.target("ubuntu@vpn-b:2200"))
        self.assertIn("StrictHostKeyChecking=yes", host.ssh)
        self.assertIn("ForwardAgent=no", host.ssh)
        self.assertEqual(host.ssh[-3:], ["-p","2200","ubuntu@vpn-b"])
        result = subprocess.CompletedProcess([], 1, b"private-data", b"STOP: private-data")
        with patch("deploy.subprocess.run", return_value=result), redirect_stderr(io.StringIO()) as errors:
            with self.assertRaises(deploy.Stop) as exc:
                host.call("import", TRANSFER, private=True)
        self.assertNotIn("private-data", str(exc.exception) + errors.getvalue())

    def test_firewall_reconnect_failure(self):
        self.b.probe = unittest.mock.Mock(side_effect=[self.b.probe(), deploy.Stop("SSH failed")])
        with self.assertRaises(deploy.Stop):
            deploy.deploy(self.a, self.b)
        self.assertTrue(self.b.pending)
        self.assertNotIn(("exit", "confirm"), self.events)
        self.assertNotIn(("relay", "install"), self.events)
        host = deploy.Host("exit", deploy.target("exit-b"))
        host.staged = host.pending = True
        with patch.object(host, "call") as call, patch.object(host, "execute"):
            host.close()
            call.assert_called_once_with("undo")

    def test_invalid_export_and_client(self):
        original = self.a.call
        self.a.call = lambda op, *a, **k: b"banner\n"+TRANSFER if op == "export" else original(op,*a,**k)
        with self.assertRaises(deploy.Stop):
            deploy.deploy(self.a, self.b)
        self.assertNotIn(("exit", "import"), self.events)
        with self.assertRaises(deploy.Stop):
            deploy.save_profile(PROFILE[:-18])
        self.assertFalse(list(self.home.iterdir()))


if __name__ == "__main__":
    unittest.main()
