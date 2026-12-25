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
            self.assertEqual(profile["outbounds"][0], original["outbounds"][0])
            self.assertEqual([o["tag"] for o in profile["outbounds"]], ["proxy", "DIRECT", "BLOCK", "DNS-OUT"])
            self.assertEqual(profile["outbounds"][-1], {"protocol": "dns", "tag": "DNS-OUT"})
            self.assertEqual(profile["inbounds"][0]["tag"], "SOCKS")
            routing = profile["routing"]
            self.assertNotIn("balancers", routing)
            self.assertEqual(routing["domainStrategy"], "IPIfNonMatch")
            self.assertEqual(routing["rules"][0], {
                "inboundTag": ["SOCKS"], "network": "udp",
                "port": "53", "outboundTag": "DNS-OUT",
            })
            self.assertEqual([r["outboundTag"] for r in routing["rules"]],
                             ["DNS-OUT", "BLOCK", "DIRECT", "proxy", "proxy"] + ["DIRECT"] * 5 + ["proxy"])
            self.assertEqual(routing["rules"][-1], {"network": "tcp,udp", "outboundTag": "proxy"})
            self.assertFalse(any("type" in rule or "balancerTag" in rule for rule in routing["rules"]))

    def test_previous_json_template_removes_steam_without_overwriting_custom_rules(self):
        transform = BACKEND["apply_xray_routing"]
        profile = panel_profile()
        # The panel may still have the previous managed rule template after
        # a hot update. Add only Steam to recreate that exact revision.
        profile = json.loads(json.dumps(profile))
        previous = profile["routing"]["rules"]
        previous[7]["domain"].append("geosite:steam")
        old_payload = json.dumps(profile).encode()
        result = transform(old_payload)
        self.assertNotEqual(result, old_payload)
        self.assertEqual(transform(result), result)
        self.assertEqual(json.loads(result)["routing"]["rules"], BACKEND["subscription_rules"](["SOCKS"]))
        previous[7]["domain"].append("domain:custom.example")
        custom_payload = json.dumps(profile).encode()
        self.assertEqual(transform(custom_payload), custom_payload)

    def test_custom_profiles_and_notices(self):
        custom = panel_profile()
        custom["routing"]["balancers"] = [{"tag": "custom"}]
        for body in (json.dumps(custom).encode(), b'[notice]', b'{"error":"unavailable"}'):
            self.assertEqual(BACKEND["apply_xray_routing"](body), body)

    def test_manual_policy_and_dns(self):
        self.assertEqual(len(RULES), 9)
        self.assertEqual([r["outboundTag"] for r in RULES],
                         ["block", "direct", "proxy", "proxy"] + ["direct"] * 5)
        self.assertEqual((RULES[0]["network"], RULES[0]["port"]), ("udp", "443"))
        self.assertEqual(RULES[1]["protocol"], ["bittorrent"])
        self.assertTrue(all("balancerTag" not in rule for rule in RULES))
        self.assertEqual(RULES[6]["domain"], ["domain:ascella.agency"])
        self.assertEqual(RULES[7]["domain"], ["geosite:private", "geosite:category-ru"])
        self.assertFalse(any("geosite:steam" in rule.get("domain", []) for rule in RULES))
        self.assertEqual(RULES[8]["ip"], ["geoip:private", "geoip:ru"])
        self.assertEqual(DNS["queryStrategy"], "UseIPv4")
        for index, name in enumerate(["one.one.one.one", "dns.google"]):
            self.assertIn("domain:" + name, RULES[2]["domain"])
            self.assertLessEqual(set(DNS["hosts"][name]), set(RULES[3]["ip"]))
            self.assertEqual(DNS["servers"][index], f"https://{name}/dns-query")
        self.assertEqual(DNS["servers"][2]["domains"], ["geosite:category-ru", "domain:gstatic.com"])
        self.assertEqual(DNS["servers"][3]["address"], "localhost")

    def test_xray_preserves_user_settings(self):
        transform = BACKEND["apply_xray_routing"]
        profile = panel_profile()
        profile["dns"] = {"servers": ["localhost"]}
        proxy, direct, _ = profile["outbounds"]
        direct["protocol"] = "freedom"
        proxy.update(protocol="vless", streamSettings={"network": "xhttp", "xhttpSettings": {"path": "/test"}})

        def render():
            return json.loads(transform(json.dumps(profile).encode()))

        result = render()
        self.assertEqual(result["dns"], profile["dns"])
        self.assertEqual(result["outbounds"][1]["streamSettings"]["sockopt"]["domainStrategy"], "UseIPv4")
        self.assertEqual(result["outbounds"][0]["streamSettings"]["xhttpSettings"]["xmux"]["maxConnections"], "3")
        proxy["streamSettings"]["xhttpSettings"]["xmux"] = {"maxConcurrency": "8"}
        self.assertEqual(render()["outbounds"][0], proxy)
        del proxy["streamSettings"]["xhttpSettings"]["xmux"]
        proxy["mux"] = {"enabled": True}
        self.assertEqual(render()["outbounds"][0], proxy)
        profile["routing"]["rules"].insert(0, {"domain": ["domain:test.example"], "outboundTag": "block"})
        self.assertEqual(render(), profile)

    def test_clash_profile(self):
        groups = CLASH["proxy-groups"]
        self.assertEqual([g["name"] for g in groups], ["VPN"])
        self.assertTrue(all(g["type"] == "select" and g["proxies"] == ["local"] for g in groups))
        self.assertFalse(CLASH["allow-lan"])
        self.assertEqual(CLASH["bind-address"], "127.0.0.1")
        self.assertEqual(CLASH["tun"]["stack"], "gvisor")
        self.assertTrue(CLASH["dns"]["respect-rules"])
        self.assertTrue(CLASH["dns"]["proxy-server-nameserver"])
        rules = CLASH["rules"]
        self.assertEqual(CLASH["find-process-mode"], "strict")
        expected_prefix = [
            "AND,((NETWORK,UDP),(DST-PORT,443)),REJECT",
            "RULE-SET,steam,DIRECT",
        ]
        self.assertEqual(rules[:len(expected_prefix)], expected_prefix)
        self.assertEqual(len(rules), 18)
        self.assertEqual(rules[-1], "MATCH,VPN")
        providers = CLASH["rule-providers"]
        keys = set(re.findall(r"RULE-SET,([^,)]+)", " ".join(rules)))
        self.assertEqual(keys | {"anthropic"}, set(providers))
        self.assertEqual(len(keys), 15)
        self.assertFalse(any("termius" in rule.lower() for rule in rules))
        self.assertFalse({"steam-app", "steam-direct", "termius-app", "termius"} & set(providers))
        self.assertFalse(any("process-name,steam" in rule.lower() for rule in rules))
        self.assertEqual(providers["steam"]["behavior"], "domain")
        self.assertEqual(providers["steam"]["format"], "mrs")
        self.assertEqual(providers["steam"]["url"],
            "https://raw.githubusercontent.com/MetaCubeX/meta-rules-dat/meta/geo/geosite/steam.mrs")
        for provider in providers.values():
            self.assertEqual(provider["type"], "http")
            self.assertEqual(provider["proxy"], "VPN")
            self.assertEqual(provider["interval"], 86400)
            self.assertNotIn("path", provider)
        self.assertLess(rules.index("RULE-SET,wld,DIRECT"), rules.index("RULE-SET,category-ban-ru,VPN"))
        self.assertLess(rules.index("RULE-SET,category-ban-ru,VPN"), rules.index("RULE-SET,geosite-ru,DIRECT"))
        self.assertIn("RULE-SET,youtube,VPN", rules)
        self.assertIn("OR,((RULE-SET,telegram_domains),(RULE-SET,telegram_ips)),VPN", rules)

    def test_xhttp_reuse_and_reserved_names(self):
        validate = BACKEND["validate_clash_proxies"]
        for opts in ({}, {"reuse-settings": {"max-concurrency": "8"}}):
            node = {"name": "local", "type": "vless", "network": "xhttp", "xhttp-opts": opts}
            expected = opts.get("reuse-settings", {
                "max-connections": "3", "h-keep-alive-period": 15,
                "h-max-request-times": "600-900", "h-max-reusable-secs": "1800-3000",
            })
            result = validate({"proxies": [node]})[0]
            self.assertEqual(result["xhttp-opts"]["reuse-settings"], expected)
        with self.assertRaises(ValueError):
            validate({"proxies": [{"name": "teLegram", "type": "vless"}]})
