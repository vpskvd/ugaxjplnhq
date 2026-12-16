"""Offline checks for both subscription formats. Run with python3 -m unittest discover -s tests."""

import hashlib
import json
import re
import runpy
import unittest
from pathlib import Path

import yaml


ROOT = Path(__file__).resolve().parents[1]
BACKEND = runpy.run_path(str(ROOT / "assets/diagnostics/mtr-backend.py"))
RULES = json.loads((ROOT / "assets/json/rules.json").read_bytes())
DNS = json.loads((ROOT / "assets/json/dns.json").read_bytes())
TEMPLATE = (ROOT / "assets/clash/clash.yaml").read_text(encoding="utf-8")
NODES = [{"type": "socks5", "name": "local", "server": "127.0.0.1", "port": 1080}]
CLASH = yaml.safe_load(BACKEND["render_clash_profile"](TEMPLATE, NODES, "test"))


def panel_profile():
    # 3x-ui v3.12.0 prepends subJsonRules to the final rule in internal/sub/default.json.
    final = {"type": "field", "network": "tcp,udp", "outboundTag": "proxy"}
    return {
        "dns": DNS,
        "inbounds": [{"tag": "mixed", "protocol": "socks"}, {"tag": "http", "protocol": "http"}],
        "outbounds": [{"tag": t} for t in ("proxy", "direct", "block")],
        "routing": {"domainStrategy": "AsIs", "rules": RULES + [final]},
    }


class RoutingTest(unittest.TestCase):
    def test_nginx_hides_usage_only_for_json_subscriptions(self):
        script = (ROOT / "install.sh").read_text(encoding="utf-8")
        locations = re.findall(r"^    location ([^\n]+) \{\n(.*?)^    \}$", script, re.M | re.S)
        hide = re.compile(r"^\s*proxy_hide_header\s+Subscription-Userinfo\s*;", re.I | re.M)
        self.assertCountEqual([path for path, body in locations if hide.search(body)], [
            "/${json_path}",
            "/${json_path}/",
            r"~ ^/__json_sub/(?<json_sub_id>[^/]+)\$",
        ])
        self.assertEqual(len(hide.findall(script)), 3)

    def test_reality_always_has_hybrid_key_support(self):
        key = "support-x25519mlkem768"
        for network in ("tcp", "xhttp"):
            for value in (None, False, True):
                with self.subTest(network=network, source=value):
                    options = {"short-id": "0102030405060708"}
                    if value is not None:
                        options[key] = value
                    node = {"name": "sample", "type": "vless", "network": network, "reality-opts": options}
                    nodes = BACKEND["validate_clash_proxies"]({"proxies": [node]})
                    result = BACKEND["render_clash_profile"](TEMPLATE, nodes, "test")
                    opts = yaml.safe_load(result)["proxies"][0]["reality-opts"]
                    self.assertIs(opts[key], True)
                    self.assertEqual(opts["short-id"], "0102030405060708")
                    self.assertIn('"short-id": "0102030405060708"', result)
        node = {"name": "other", "type": "vless"}
        self.assertNotIn("reality-opts", BACKEND["validate_clash_proxies"]({"proxies": [node]})[0])

    def test_installer_hashes(self):
        script = (ROOT / "install.sh").read_text(encoding="utf-8")
        pins = re.findall(r'\["(assets/[^"]+)"\]="([0-9a-f]{64})"', script)
        self.assertTrue(pins)
        for path, digest in pins:
            self.assertEqual(hashlib.sha256((ROOT / path).read_bytes()).hexdigest(), digest, path)

    def test_json_subscription(self):
        transform = BACKEND["apply_xray_routing"]
        original = panel_profile()
        result = transform(json.dumps([original] * 3).encode())
        self.assertEqual(transform(result), result)
        profiles = json.loads(result)
        self.assertEqual(len(profiles), 3)
        for profile in profiles:
            self.assertEqual(profile["outbounds"][:-1], original["outbounds"])
            self.assertEqual(profile["outbounds"][-1], {"protocol": "dns", "tag": "dns-out"})
            routing = profile["routing"]
            self.assertEqual(routing["domainStrategy"], "IPOnDemand")
            self.assertEqual(routing["rules"][0], {
                "type": "field", "inboundTag": ["mixed"], "network": "udp",
                "port": "53", "outboundTag": "dns-out",
            })
            self.assertEqual(routing["rules"][1:], original["routing"]["rules"])

    def test_custom_profiles_and_notices(self):
        custom = panel_profile()
        custom["routing"]["balancers"] = [{"tag": "custom"}]
        for body in (json.dumps(custom).encode(), b'[notice]', b'{"error":"unavailable"}'):
            self.assertEqual(BACKEND["apply_xray_routing"](body), body)

    def test_domain_priority(self):
        forced = next(i for i, r in enumerate(RULES) if "domain:gitverse.ru" in r.get("domain", []))
        ru = next(i for i, r in enumerate(RULES) if "geosite:category-ru" in r.get("domain", []))
        self.assertLess(forced, ru)
        self.assertLess(ru, next(i for i, r in enumerate(RULES) if "ip" in r))
        self.assertEqual(RULES[forced]["outboundTag"], "proxy")
        self.assertEqual(RULES[ru]["outboundTag"], "direct")
        for item in CLASH["rule-providers"]["force-vpn-domains"]["payload"]:
            domain = "domain:" + item[2:] if item.startswith("+.") else "full:" + item
            self.assertIn(domain, RULES[forced]["domain"])
        for domain in ("domain:gitverse.ru", "domain:animego.ru", "domain:2ip.ru"):
            self.assertIn(domain, DNS["servers"][1]["domains"])
            self.assertIn(domain, DNS["servers"][2]["domains"])
        self.assertTrue(DNS["servers"][2]["finalQuery"])

    def test_sociallib_uses_clash_vpn(self):
        domains = CLASH["rule-providers"]["sociallib-domains"]["payload"]
        for host in ("mangalib.me", "animelib.org", "anilib.me", "ranobelib.me",
                     "novelslib.me", "lib.social", "cdnlibs.org", "imglib.info"):
            self.assertIn("+." + host, domains)
        self.assertIn("mixlib.me", domains)
        policy = CLASH["dns"]["nameserver-policy"]
        servers = policy["rule-set:sociallib-domains"]
        self.assertTrue(servers and all(s.endswith("#VPN") for s in servers))
        rules = CLASH["rules"]
        idx = rules.index("RULE-SET,sociallib-domains,VPN")
        self.assertEqual(rules[idx + 1], "AND,((NETWORK,udp),(RULE-SET,sociallib-domains)),REJECT")
        self.assertLess(idx, next(i for i, r in enumerate(rules) if r.startswith("PROCESS-")))
        self.assertLess(idx, rules.index("RULE-SET,geosite-ru,DIRECT"))

    def test_manual_groups_and_voice_priority(self):
        groups = CLASH["proxy-groups"]
        self.assertEqual({g["name"] for g in groups}, {"VPN", "Discord", "YouTube"})
        self.assertTrue(all(g["type"] == "select" and "local" in g["proxies"] for g in groups))
        rules = CLASH["rules"]
        self.assertEqual(rules[-1], "MATCH,DIRECT")
        self.assertIn("RULE-SET,telegram-domains,VPN", rules)
        self.assertIn("RULE-SET,telegram-ips,VPN,no-resolve", rules)
        self.assertTrue(any("ayugram" in r and r.endswith(",VPN") for r in rules))
        self.assertTrue(all(s.endswith("#VPN") for s in CLASH["dns"]["nameserver-policy"]["rule-set:telegram-domains"]))
        self.assertNotIn("Telegram", TEMPLATE)
        voice = [r for r in rules if "discord-voiceips" in r and r.endswith(",Discord")]
        self.assertEqual(len(voice), 2)
        for rule in voice:
            self.assertIn("(NETWORK,udp)", rule)
            self.assertIn("(DST-PORT,", rule)
            self.assertLess(rules.index(rule), rules.index("RULE-SET,games-direct,DIRECT"))
            self.assertEqual(rules[rules.index(rule) + 1], rule.rsplit(",", 1)[0] + ",REJECT")
