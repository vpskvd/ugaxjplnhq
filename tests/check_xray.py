"""Validate generated REALITY configs with Xray, without starting a listener.

python3 tests/check_xray.py /path/to/xray /path/to/3x-ui/internal/sub/default.json
Append git revisions to exercise upgrades from previous installer templates.
"""

import argparse
import json
import os
from pathlib import Path
import runpy
import shutil
import subprocess
import tempfile
import uuid

ROOT = Path(__file__).resolve().parents[1]
parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument("xray", type=Path)
parser.add_argument("panel_template", type=Path)
parser.add_argument("revisions", nargs="*")
args = parser.parse_args()
binary = args.xray.resolve(strict=True)
os.environ.setdefault("XRAY_LOCATION_ASSET", str(binary.parent))
os.environ.update(XUI_XRAY_BIN=str(binary), XUI_REALITY_DOMAIN="tcp.example.com",
                  XUI_XHTTP_DOMAIN="xhttp.example.com", XUI_XHTTP_PATH="sample")
reality = runpy.run_path(str(ROOT / "assets/reality.py"))


def asset(rev, name):
    path = f"assets/json/{name}.json"
    raw = (subprocess.check_output(["git", "show", f"{rev}:{path}"], cwd=ROOT)
           if rev else (ROOT / path).read_bytes())
    return json.loads(raw)


def check(doc, label):
    path = work / "config.json"
    path.write_bytes(json.dumps(doc).encode())
    result = subprocess.run([binary, "run", "-test", "-config", path], cwd=work,
                            capture_output=True, timeout=15)
    if result.returncode:
        raise RuntimeError(f"Xray rejected {label}. Check the binary and geodata versions.")
    print("PASS", label)


with tempfile.TemporaryDirectory() as directory:
    work = Path(directory)
    for file in ("diagnostics/mtr-backend.py", "json/dns.json", "json/rules.json"):
        shutil.copy(ROOT / "assets" / file, work)
    backend = runpy.run_path(str(work / "mtr-backend.py"))
    for network in ("tcp", "xhttp"):
        stream = reality["new_stream"](network)
        user = {"id": str(uuid.uuid4()), "flow": "xtls-rprx-vision" if network == "tcp" else ""}
        inbound = {
            "protocol": "vless", "listen": "127.0.0.1", "port": reality["INBOUNDS"][network][1],
            "settings": {"decryption": "none", "clients": [user]},
            "streamSettings": stream, "sniffing": reality["SNIFFING"],
        }
        check({"inbounds": [inbound], "outbounds": [{"protocol": "freedom"}]}, f"{network} server")

        # Mirror 3x-ui v3.12.0 streamData and genVless with temporary test keys.
        rc = stream["realitySettings"]
        domain = rc["serverNames"][0]
        stream["realitySettings"] = {
            "publicKey": rc["settings"]["publicKey"], "shortId": rc["shortIds"][0],
            "serverName": domain, "fingerprint": "firefox", "spiderX": "/",
        }
        if network == "xhttp":
            stream.pop("sockopt")
            for key in ("scMaxBufferedPosts", "scMaxEachPostBytes", "noSSEHeader"):
                stream["xhttpSettings"].pop(key)
        else:
            stream["tcpSettings"].pop("acceptProxyProtocol")
        proxy = {
            "tag": "proxy", "protocol": "vless", "streamSettings": stream,
            "settings": dict(user, address=domain, port=443, encryption="none", level=8),
        }
        for rev in [None, *args.revisions]:
            profile = json.loads(args.panel_template.read_bytes())
            profile["dns"] = asset(rev, "dns")
            profile["routing"]["rules"][:0] = asset(rev, "rules")
            profile["outbounds"].insert(0, proxy)
            doc = json.loads(backend["apply_xray_routing"](json.dumps(profile).encode()))
            if (doc["dns"] != asset(None, "dns") or doc["routing"]["rules"] != backend["subscription_rules"](["SOCKS"])
                    or doc["outbounds"][0]["settings"] != proxy["settings"]):
                raise RuntimeError(f"Unexpected subscription after upgrade from {rev}")
            check(doc, f"{network} {rev or 'fresh'}")
