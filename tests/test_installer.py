"""Offline tests. Requires python3-bcrypt and python3-yaml for the full suite."""

import importlib.util
import io
import json
import os
import secrets
import sqlite3
import sys
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

import bcrypt


ROOT = Path(__file__).resolve().parents[1]


def load(name):
    spec = importlib.util.spec_from_file_location(name, ROOT / "assets" / (name + ".py"))
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


screen = load("panel-screen")
reality = load("reality")


class LoginTest(unittest.TestCase):
    def test_summary_is_four_lines_and_terminal_only(self):
        output = io.StringIO()
        with patch.object(sys, "stdout", output):
            screen.display("https://panel.example/path/", "user", "sample")
            self.assertEqual(output.getvalue(), "")
            with patch.object(output, "isatty", return_value=True):
                screen.display("https://panel.example/path/", "user", "sample")
        self.assertEqual(output.getvalue().splitlines(), [
            "X-UI Panel:   https://panel.example/path/",
            "Username:     user",
            "Password:     sample",
            "Diagnostics:  https://panel.example/path/diag",
        ])

    def test_rotation_and_failed_entry(self):
        password = secrets.token_hex(12)
        digest = bcrypt.hashpw(password.encode(), bcrypt.gensalt(rounds=4))
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / "private" / "panel.cred"
            with patch.object(screen, "SECRET", path), patch.object(screen, "crypt") as crypt:
                crypt.side_effect = [b"encrypted", password.encode(), password.encode(), password.encode()]
                self.assertFalse(screen.remember("wrong", digest))
                self.assertFalse(path.exists())
                self.assertTrue(screen.remember(password, digest))
                self.assertEqual(path.read_bytes(), b"encrypted")
                if os.name == "posix":
                    self.assertEqual(path.stat().st_mode & 0o777, 0o600)
                    self.assertEqual(path.parent.stat().st_mode & 0o777, 0o700)
                self.assertEqual(screen.saved_password(digest), password)
                changed = bcrypt.hashpw(secrets.token_bytes(12), bcrypt.gensalt(rounds=4))
                self.assertIsNone(screen.saved_password(changed))

    def test_login_does_not_read_db_for_non_root_or_without_tty(self):
        with patch.object(screen, "account") as account, patch.object(sys, "argv", ["screen"]):
            with patch.object(os, "geteuid", return_value=1000, create=True):
                self.assertEqual(screen.main(), 1)
            with patch.object(os, "geteuid", return_value=0, create=True), patch.object(sys.stdin, "isatty", return_value=False):
                self.assertEqual(screen.main(), 0)
            account.assert_not_called()


class InboundsTest(unittest.TestCase):
    def test_enabled_vless_pair_and_conflict(self):
        db = sqlite3.connect(":memory:")
        self.addCleanup(db.close)
        db.execute("""CREATE TABLE inbounds (id INTEGER PRIMARY KEY, user_id, up, down, total,
                    remark, enable, expiry_time, listen, port, protocol, settings, stream_settings,
                    tag, sniffing, sub_sort_index, node_id)""")
        cur = db.cursor()
        env = dict(XUI_XRAY_BIN="xray", XUI_REALITY_DOMAIN="tcp.example",
                   XUI_XHTTP_DOMAIN="xhttp.example", XUI_XHTTP_PATH="test")
        with patch.dict(os.environ, env), patch.object(reality.subprocess, "check_output") as keygen:
            keygen.return_value = "PrivateKey: test-key\nPassword (PublicKey): test-public\n"
            for network in ("xhttp", "tcp"):
                reality.create_inbound(cur, network, "🇵🇱 Poland")
            with self.assertRaises(ValueError):
                reality.create_inbound(cur, "tcp", "🇵🇱 Poland")
            self.assertEqual(keygen.call_count, 2)
        self.assertEqual(db.execute("SELECT remark, port, enable, sub_sort_index FROM inbounds ORDER BY id").fetchall(),
                         [("🇵🇱 Poland-1", 8444, 1, 1), ("🇵🇱 Poland-2", 8443, 1, 2)])
        for address, sniffing in db.execute("SELECT listen, sniffing FROM inbounds"):
            self.assertEqual(address, "127.0.0.1")
            self.assertTrue(json.loads(sniffing)["routeOnly"])
        streams = [json.loads(row[0]) for row in db.execute("SELECT stream_settings FROM inbounds ORDER BY id")]
        self.assertEqual([s["network"] for s in streams], ["xhttp", "tcp"])
        self.assertTrue(all(s["security"] == "reality" for s in streams))
