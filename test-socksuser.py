#!/usr/bin/env python3
"""Offline DB_File tests. Use only a temporary directory, never a service database."""
import contextlib
import io
import json
import os
from pathlib import Path
import runpy
import subprocess
import tempfile
from unittest.mock import patch

ops = runpy.run_path(str(Path(__file__).with_name("socksuser")))
manage = ops["manage"]
access = ops["access"]


def rejected(function, *args):
    try:
        function(*args)
    except SystemExit:
        return
    raise AssertionError("Expected operation to be refused")


def check(folder):
    db = folder / "accounts.db"
    subprocess.run(["perl", "-MDB_File", "-e", """
        use Fcntl; my %db;
        tie %db,'DB_File','accounts.db',O_CREAT|O_RDWR|O_EXCL,0600,$DB_HASH or die;
        $db{'fixture-owner'}='fixture'; untie %db;
    """], cwd=folder, check=True)
    saved = folder / "socks5.json"
    saved.write_text(json.dumps({"username": "fixture-owner"}))
    calls = {"private_file": lambda f: None} if os.getuid() else {}
    with patch.dict(manage.__globals__, calls), contextlib.redirect_stdout(io.StringIO()) as out:
        original = db.read_bytes()
        rejected(manage, db, "revoke", "absent")
        rejected(manage, db, "add", "fixture-owner")
        rejected(manage, db, "add", "bad/name")
        with patch("getpass.getpass", side_effect=["x"*18, "y"*18]):
            rejected(manage, db, "add", "fixture2")
        assert original == db.read_bytes()
        with patch("getpass.getpass", return_value="x"*24):
            manage(db, "add", "fixture2")
        assert set(access(db)) == {"fixture-owner", "fixture2"}
        assert db.stat().st_mode & 0o777 == 0o600
        manage(db, "list", None)
        assert "fixture2" in out.getvalue()
        assert "x"*24 not in out.getvalue() and "$6$" not in out.getvalue()
        snapshot = db.read_bytes()
        with patch("os.replace", side_effect=OSError("test interruption")):
            try:
                manage(db, "revoke", "fixture2")
            except OSError:
                pass
            else:
                raise AssertionError("Expected simulated write failure")
        assert db.read_bytes() == snapshot
        manage(db, "revoke", "fixture2")
        assert saved.exists() and access(db) == ["fixture-owner"]
        manage(db, "revoke", "fixture-owner")
        assert not saved.exists() and (folder / "initial.revoked").exists()
        assert access(db) == []
        with patch("getpass.getpass", return_value="x"*20):
            manage(db, "add", "after-empty")
        assert access(db) == ["after-empty"]
        assert not list(folder.glob(".accounts-*"))


if __name__ == "__main__":
    os.umask(0o077)
    with tempfile.TemporaryDirectory() as tmp:
        check(Path(tmp))
    print("Account manager fixtures passed.")
