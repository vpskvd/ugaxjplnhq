"""Functional HTTP checks against a loopback handler with a synthetic upstream."""

from http.client import HTTPConnection
from http.server import ThreadingHTTPServer
import importlib.util
import json
from pathlib import Path
import threading
import unittest
from unittest.mock import patch
import yaml

ROOT = Path(__file__).resolve().parents[1]
spec = importlib.util.spec_from_file_location("diagnostics", ROOT / "assets/diagnostics/mtr-backend.py")
backend = importlib.util.module_from_spec(spec)
spec.loader.exec_module(backend)
backend.TEMPLATE = ROOT / "assets/clash/clash.yaml"
backend.CLASH_PATH = "clash"
backend.JSON_ROUTES = {"json": "json"}


class Backend(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.server = ThreadingHTTPServer(("127.0.0.1", 0), backend.Handler)
        t = threading.Thread(target=cls.server.serve_forever, args=(0.01,), daemon=True)
        t.start()
        cls.addClassCleanup(cls.server.server_close)
        cls.addClassCleanup(cls.server.shutdown)

    def call(self, method, path, body=None):
        c = HTTPConnection(*self.server.server_address, timeout=4)
        try:
            c.request(method, path, body, {"Content-Type": "application/json"})
            r = c.getresponse()
            return r.status, r.headers, r.read()
        finally:
            c.close()

    def test_errors_and_head(self):
        for method in ["HEAD", "GET"]:
            for code in (404, 403, 429):
                with (
                    self.subTest(method=method, status=code),
                    patch.object(
                        backend,
                        "read_subscription",
                        return_value=(code, [("Content-Type", "text/plain")], b"missing"),
                    ),
                ):
                    s, h, b = self.call(method, "/api/clash/abc")
                    self.assertEqual(s, code)
                    self.assertEqual(b, b"" if method == "HEAD" else b"missing")
        with patch.object(backend, "read_subscription", return_value=(200, [], b"")) as upstream:
            s, h, b = self.call("HEAD", "/api/clash/" + "x" * 65 + "?opt=1")
            self.assertEqual((s, b), (200, b""))
            self.assertEqual(upstream.call_args.args[0:2], ("HEAD", "/clash/" + "x" * 65 + "?opt=1"))
            self.assertEqual(h.get_content_type(), "text/yaml")

    def test_yaml(self):
        data = {
            "proxies": [
                dict(
                    name="example",
                    type="vless",
                    network="xhttp",
                    **{"reality-opts": {"support-x25519mlkem768": False, "short-id": "000000000001e012"}},
                )
            ]
        }
        upstream = (200, [("Subscription-Userinfo", "upload=3")], yaml.safe_dump(data).encode())
        with patch.object(backend, "read_subscription", return_value=upstream):
            s, h, b = self.call("GET", "/api/clash/abc")
            self.assertEqual(s, 200)
            self.assertEqual(h.get("subscription-userinfo"), "upload=3")
            obj = yaml.safe_load(b)
            self.assertEqual([g["name"] for g in obj["proxy-groups"]], ["VPN"])
            self.assertTrue(obj["proxies"][0]["reality-opts"]["support-x25519mlkem768"])
            self.assertEqual(obj["proxies"][0]["reality-opts"]["short-id"], "000000000001e012")

    def test_limits_and_detect(self):
        with (
            patch.object(backend, "validate_ip", return_value="192.0.2.3"),
            patch.object(backend, "rate_check", return_value=True) as rate,
            patch.object(backend, "run_mtr", return_value=dict(success=True)) as run,
        ):
            self.assertEqual(self.call("POST", "/api/mtr", b'{"detect_only":1}')[0], 200)
            for raw in [0, 101, -1, "5.9", 1.3, False, "1e2", ""]:
                self.assertEqual(self.call("POST", "/api/mtr", json.dumps({"count": raw}))[0], 400)
            rate.assert_not_called()
            run.assert_not_called()
            self.assertEqual(self.call("POST", "/api/mtr", b'{"count":100}')[0], 200)
            run.assert_called_once_with("192.0.2.3", 100)

    def test_invalid_profiles(self):
        for records in [[], [{}], [{"name": "VPN", "type": "vless"}], [{"type": "vless", "name": "x"}] * 2]:
            with self.assertRaises(ValueError):
                backend.validate_clash_proxies({"proxies": records})

    def test_health(self):
        self.assertTrue(json.loads(self.call("GET", "/health")[2])["profile"])
