"""Check nine REALITY short IDs using a local Mihomo parser, without external providers."""

from pathlib import Path
import base64
import runpy
import subprocess
import sys
import tempfile
import uuid
import yaml

if len(sys.argv) != 2:
    raise SystemExit("Usage: python3 tests/check_yaml.py MIHOMO_EXECUTABLE")
repo = Path(__file__).resolve().parents[1]
binary = Path(sys.argv[1]).resolve(strict=True)
backend = repo / "assets/diagnostics/mtr-backend.py"
code = runpy.run_path(str(backend))
values = [
    "0102030405060708",
    "0000000000000000",
    "1234567890123456",
    "a1a1b1b1c1c1d1d1",
    "0001000200030004",
    "3e34918234919452",
    "0000000000000008",
    "0ab1c2d3e4f56789",
    "000000000001e012",
]
with tempfile.TemporaryDirectory() as work:
    f = Path(work) / "fixture.yaml"
    for network, value in [(net, sid) for net in ("tcp", "xhttp") for sid in values]:
        node = dict(
            name="Example",
            type="vless",
            server="example.invalid",
            port=443,
            tls=True,
            servername="example.invalid",
            uuid=str(uuid.UUID(int=1)),
            network=network,
        )
        if network == "xhttp":
            node["xhttp-opts"] = {"path": "/test", "host": "example.invalid", "mode": "auto"}
        else:
            node["flow"] = "xtls-rprx-vision"
        node["reality-opts"] = {
            "public-key": base64.urlsafe_b64encode(bytes(range(1, 33))).decode().rstrip("="),
            "short-id": value,
        }
        # Only template substitutions are needed. Do not fetch any rule providers.
        template = (
            "$"
            + "{PROXIES_BLOCK}\nproxy-groups:\n  - name: test\n    type: select\n    proxies:\n$"
            + "{PROXY_NAMES_BLOCK}\n"
        )
        src = code["render_clash_profile"](
            template, code["validate_clash_proxies"]({"proxies": [node]}), "fixture"
        )
        opts = yaml.safe_load(src)["proxies"][0]["reality-opts"]
        if opts["short-id"] != value or opts.get("support-x25519mlkem768") is not True:
            raise RuntimeError("REALITY values changed")
        f.write_text(src, encoding="utf-8")
        result = subprocess.run(
            [str(binary), "-t", "-d", work, "-f", str(f)], cwd=work, capture_output=True, timeout=10
        )
        if result.returncode:
            raise RuntimeError("Mihomo rejected a generated profile")
print("PASS: 9 REALITY short IDs unchanged and accepted by Mihomo over TCP and XHTTP")
