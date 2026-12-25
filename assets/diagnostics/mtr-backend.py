#!/usr/bin/env python3
"""
MTR diagnostics backend — serves on 127.0.0.1:PORT only.
Accepts POST /api/mtr with count, from 1 to 100.
Client IP is taken from X-Real-IP header (set by nginx).
Never runs mtr to arbitrary hosts.
"""

import argparse
import hashlib
import http.client
from functools import lru_cache
from pathlib import Path
import socket
import ssl
import yaml
import ipaddress
import json
import logging
import os
import re
import subprocess
import sys
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from threading import Lock
from urllib.parse import parse_qs, urlparse

# ── Constants ──────────────────────────────────────────────────────────────────
MAX_PACKET_COUNT = 100
MIN_PACKET_COUNT = 1
DEFAULT_PACKET_COUNT = 5
MTR_TIMEOUT = 150
RATE_LIMIT_WINDOW = 60  # seconds
RATE_LIMIT_MAX = 3  # requests per window per IP
MTR_BIN = "/usr/bin/mtr"

logging.basicConfig(
    level=logging.INFO,
    format="%(asctime)s [%(levelname)s] %(message)s",
    stream=sys.stderr,
)
log = logging.getLogger("mtr-backend")

# ── Rate limiter ───────────────────────────────────────────────────────────────
_rate_lock = Lock()
_rate_store: dict[str, list[float]] = {}


def rate_check(client_ip: str) -> bool:
    """Returns True if request is allowed, False if rate-limited."""
    now = time.monotonic()
    with _rate_lock:
        for key in list(_rate_store):
            if now - _rate_store[key][-1] >= RATE_LIMIT_WINDOW:
                del _rate_store[key]
        times = _rate_store.get(client_ip, [])
        times = [t for t in times if now - t < RATE_LIMIT_WINDOW]
        if len(times) >= RATE_LIMIT_MAX:
            return False
        times.append(now)
        _rate_store[client_ip] = times
    return True


# ── IP validation ──────────────────────────────────────────────────────────────


def validate_ip(raw: str) -> str:
    """
    Strict IP validation. Rejects private/loopback/link-local/multicast ranges
    to prevent SSRF and abuse.
    Returns the normalized IP string or raises ValueError.
    """
    raw = raw.strip()
    # Strip IPv6 brackets
    if raw.startswith("[") and raw.endswith("]"):
        raw = raw[1:-1]
    # Strip IPv4-mapped IPv6 prefix
    if raw.startswith("::ffff:"):
        raw = raw[7:]

    try:
        addr = ipaddress.ip_address(raw)
    except ValueError as e:
        raise ValueError(f"Invalid IP address: {raw!r}") from e

    if addr.is_private:
        raise ValueError(f"Private IP not allowed: {raw}")
    if addr.is_loopback:
        raise ValueError(f"Loopback IP not allowed: {raw}")
    if addr.is_link_local:
        raise ValueError(f"Link-local IP not allowed: {raw}")
    if addr.is_multicast:
        raise ValueError(f"Multicast IP not allowed: {raw}")
    if addr.is_reserved:
        raise ValueError(f"Reserved IP not allowed: {raw}")

    return str(addr)


def validate_packet_count(raw: str) -> int:
    """Parse and validate packet count. Returns int or raises ValueError."""
    if not re.fullmatch(r"[1-9][0-9]{0,2}", raw):
        raise ValueError("Packet count must be a positive decimal integer")
    n = int(raw.strip())
    if not (MIN_PACKET_COUNT <= n <= MAX_PACKET_COUNT):
        raise ValueError(f"Packet count must be between {MIN_PACKET_COUNT} and {MAX_PACKET_COUNT}")
    return n


# ── MTR runner ─────────────────────────────────────────────────────────────────


def run_mtr(target_ip: str, count: int) -> dict:
    """
    Run mtr against target_ip with exactly `count` cycles.
    Returns a dict with keys: success, output, error.
    """
    if not os.path.isfile(MTR_BIN):
        return {"success": False, "error": "mtr not installed", "output": ""}

    # Build command — note: NO shell=True, all args as list
    cmd = [
        MTR_BIN,
        "--report",
        "--report-wide",
        "--no-dns",
        "--max-ttl",
        "30",
        "--report-cycles",
        str(count),
        "--",  # explicit end of options: prevents injection via IP
        target_ip,
    ]

    log.info("Running mtr: %s cycles → %s", count, target_ip)
    try:
        result = subprocess.run(
            cmd,
            capture_output=True,
            text=True,
            timeout=MTR_TIMEOUT,
            # Safety: drop stdin, clean environment
            stdin=subprocess.DEVNULL,
            env={"PATH": "/usr/bin:/bin", "HOME": "/tmp"},
        )
        output = result.stdout or ""
        error = result.stderr or ""
        if result.returncode != 0:
            return {
                "success": False,
                "error": f"mtr exited {result.returncode}: {error[:500]}",
                "output": output,
            }
        return {"success": True, "output": output, "error": ""}
    except subprocess.TimeoutExpired:
        return {"success": False, "error": "mtr timed out", "output": ""}
    except FileNotFoundError:
        return {"success": False, "error": "mtr binary not found", "output": ""}
    except Exception as exc:  # noqa: BLE001
        log.error("mtr exception: %s", exc)
        return {"success": False, "error": "internal error", "output": ""}


SUB_PORT = 0
CLASH_PATH = ""
TEMPLATE = "/var/www/subpage/clash.yaml.tpl"
SUB_HOST = ""
JSON_ROUTES = {}
MAX_PROFILE_BYTES = 16 * 1024 * 1024

# In the source tree the templates are siblings of diagnostics. The installer
# puts them beside this script so hot updates can leave the panel DB untouched.
POLICY_DIR = Path(__file__).resolve().parent
if POLICY_DIR.name == "diagnostics":
    POLICY_DIR = POLICY_DIR.parent / "json"
XRAY_RULES = json.loads((POLICY_DIR / "rules.json").read_bytes())
XRAY_DNS = json.loads((POLICY_DIR / "dns.json").read_bytes())

# Canonical JSON digests of the previously shipped rule and DNS templates.
OLD_RULES = {
    "35d27f413f803bdb3b3fcc685d8464dfa513e6fa269d07b17a0ccfc10fa3d786",
    "335bf022799522b850455af1a3fc081eb0b6a01a05dd9200db4644ba75b111ad",
    "75029d905f171c7b468861a0b0f2be84b3061dc945f3ef323bf817a883e9e3b2",
    "852811266cc0a80da89f2744a332b7362daaee98c74c786650021d054b564013",
}
OLD_DNS = {
    "d5639e0ec81b4a5a3480536bc279d3f34c5e6087d3dea0e3e9a31e791394ef87",
    "2785189794c43f083c99b4864c755b1b48900ee360bfb4cb35e07549ef8d0469",
}


def template_digest(value):
    raw = json.dumps(value, sort_keys=True, separators=(",", ":"), ensure_ascii=False)
    return hashlib.sha256(raw.encode()).hexdigest()


# Xray-core v26.11.9 SplitHTTP defaults, plus a 15-second HTTP/2 keepalive.
XMUX = {
    "maxConnections": "3",
    "hMaxRequestTimes": "600-900",
    "hMaxReusableSecs": "1800-3000",
    "hKeepAlivePeriod": 15,
}


def configure_xray_transport(proxy, direct):
    stream = proxy.get("streamSettings")
    if proxy.get("protocol") == "vless" and isinstance(stream, dict) and stream.get("network") == "xhttp":
        opts = stream.get("xhttpSettings")
        mux = proxy.get("mux")
        mux_off = mux is None or (isinstance(mux, dict) and not mux.get("enabled"))
        if isinstance(opts, dict) and "extra" not in opts and mux_off:
            opts.setdefault("xmux", XMUX)
    if direct.get("protocol") == "freedom":
        settings = direct.setdefault("streamSettings", {})
        if isinstance(settings, dict):
            sockopt = settings.setdefault("sockopt", {})
            if isinstance(sockopt, dict):
                sockopt.setdefault("domainStrategy", "UseIPv4")


def subscription_rules(socks):
    # 3x-ui stores nine rules with its own lowercase tags and appends a catch-all.
    # Publish the manual policy with the selected proxy as its only VPN exit.
    rules = [{"inboundTag": socks, "network": "udp", "outboundTag": "DNS-OUT", "port": "53"}]
    for source in XRAY_RULES:
        rule = {key: value for key, value in source.items() if key != "type"}
        if rule["outboundTag"] in ("direct", "block"):
            rule["outboundTag"] = rule["outboundTag"].upper()
        rules.append(rule)
    rules.append({"outboundTag": "proxy", "network": "tcp,udp"})
    return rules


def apply_xray_routing(payload: bytes) -> bytes:
    """3x-ui prepends subJsonRules but leaves its built-in AsIs strategy in place."""
    try:
        data = json.loads(payload)
    except (UnicodeDecodeError, json.JSONDecodeError):
        return payload  # The panel may return a text notice instead of JSON.
    changed = False
    for profile in data if isinstance(data, list) else [data]:
        if not isinstance(profile, dict):
            continue
        route = profile.get("routing")
        if not isinstance(route, dict) or route.get("domainStrategy") != "AsIs" or route.get("balancers"):
            continue
        rules = route.get("rules")
        outbounds = profile.get("outbounds")
        inbounds = profile.get("inbounds")
        # Leave panel notices, external links and custom/balanced profiles alone.
        if (
            not isinstance(rules, list)
            or not rules
            or rules[-1] != {"type": "field", "network": "tcp,udp", "outboundTag": "proxy"}
            or not isinstance(outbounds, list)
            or not isinstance(inbounds, list)
            or [o.get("tag") if isinstance(o, dict) else None for o in outbounds]
            != ["proxy", "direct", "block"]
        ):
            continue
        socks = [
            i
            for i in inbounds
            if isinstance(i, dict) and i.get("protocol") == "socks" and i.get("tag")
        ]
        if not socks:
            continue
        # Only upgrade managed templates. Preserve custom rules and DNS.
        if rules[:-1] != XRAY_RULES and template_digest(rules[:-1]) not in OLD_RULES:
            continue
        if template_digest(profile.get("dns")) in OLD_DNS:
            profile["dns"] = XRAY_DNS
        configure_xray_transport(outbounds[0], outbounds[1])
        if len(socks) == 1 and socks[0]["tag"] == "mixed" and not any(
            isinstance(i, dict) and i.get("tag") == "SOCKS" for i in inbounds
        ):
            socks[0]["tag"] = "SOCKS"
        route["domainStrategy"] = "IPIfNonMatch"
        route["rules"] = subscription_rules([i["tag"] for i in socks])
        outbounds[1]["tag"] = "DIRECT"
        outbounds[2]["tag"] = "BLOCK"
        outbounds.append({"protocol": "dns", "tag": "DNS-OUT"})
        changed = True
    return json.dumps(data, ensure_ascii=False, separators=(",", ":")).encode() if changed else payload


class PanelConnection(http.client.HTTPSConnection):
    """Dial only the local panel, verifying the certificate for the configured domain."""

    def connect(self):
        raw = socket.create_connection(("127.0.0.1", self.port), timeout=self.timeout)
        try:
            self.sock = self._context.wrap_socket(raw, server_hostname=self.host)
        except Exception:
            raw.close()
            raise


def read_subscription(method, target, headers, *, clash=False):
    # Keep the original route, query, UA and device headers: 3x-ui still decides access.
    forwarded = {
        key: headers[key]
        for key in (
            "User-Agent",
            "Accept",
            "Accept-Language",
            "X-Real-IP",
            "X-Forwarded-For",
            "X-Forwarded-Proto",
            "X-HWID",
            "X-Device-OS",
            "X-Ver-OS",
            "X-Device-Model",
        )
        if key in headers
    }
    forwarded.update({"Host": SUB_HOST, "Accept-Encoding": "identity"})
    conn = PanelConnection(SUB_HOST, SUB_PORT, timeout=10, context=ssl.create_default_context())
    try:
        conn.request(method, target, headers=forwarded)
        with conn.getresponse() as res:
            body = res.read(MAX_PROFILE_BYTES + 1)
            if len(body) > MAX_PROFILE_BYTES:
                raise ValueError("Oversized subscription")
            mime = res.headers.get_content_type()
            if (
                not clash
                and method == "GET"
                and res.status == 200
                and mime in ("application/json", "text/plain")
                and body.lstrip().startswith((b"{", b"["))
            ):
                body = apply_xray_routing(body)
            omit = {
                "connection",
                "transfer-encoding",
                "keep-alive",
                "content-length",
                "server",
                "date",
                "etag",
                "content-md5",
            }
            return res.status, [(k, v) for k, v in res.getheaders() if k.lower() not in omit], body
    finally:
        conn.close()


def subscription_path(name, raw_id, query=""):
    from urllib.parse import quote, unquote

    value = unquote(raw_id, errors="strict")
    if (
        not value
        or value in {".", ".."}
        or any(c in "/\\" or c.isspace() or ord(c) < 32 or ord(c) == 127 for c in value)
    ):
        raise ValueError("Invalid subscription identifier")
    return "/" + name.strip("/") + "/" + quote(value, safe="") + ("?" + query if query else "")


class ProfileDumper(yaml.SafeDumper):
    """Quote every string (also keys). Keep booleans, integers and nested lists typed."""


def string_representer(dumper, value):
    return dumper.represent_scalar("tag:yaml.org,2002:str", value, style='"')


ProfileDumper.add_representer(str, string_representer)


def checked_template():
    stat = os.stat(TEMPLATE)
    return _load_template(TEMPLATE, stat.st_ino, stat.st_mtime_ns, stat.st_size)


@lru_cache(maxsize=1)
def _load_template(path, inode, modified, size):
    with open(path, encoding="utf-8") as f:
        template = f.read()
    sample = [{"name": "Fixture", "type": "socks5", "server": "127.0.0.1", "port": 1080}]
    result = yaml.safe_load(render_clash_profile(template, sample, "fixture"))
    if (
        not isinstance(result, dict)
        or result.get("proxies") != sample
        or not result.get("proxy-groups")
        or not result.get("rules")
    ):
        raise ValueError("Clash template did not render a usable profile")
    return template


def validate_clash_proxies(parsed: object) -> list[dict]:
    proxies = parsed.get("proxies") if isinstance(parsed, dict) else None
    if not isinstance(proxies, list) or not proxies:
        raise ValueError("Clash subscription contains no nodes")
    reserved = {
        "vpn",
        "youtube",
        "discord",
        "telegram",
        "final",
        "direct",
        "reject",
        "reject-drop",
        "pass",
        "compatible",
        "global",
    }
    seen = set()
    for proxy in proxies:
        if not isinstance(proxy, dict):
            raise ValueError("Invalid Clash node")
        name, kind = proxy.get("name"), proxy.get("type")
        if not isinstance(name, str) or not name.strip() or "${" in name:
            raise ValueError("Invalid Clash node name")
        key = name.casefold()
        if key in seen or key in reserved:
            raise ValueError("Duplicate or reserved Clash node name")
        if not isinstance(kind, str) or not kind.strip():
            raise ValueError("Clash node type is missing")
        if "udp" in proxy and not isinstance(proxy["udp"], bool):
            raise ValueError("Invalid Clash UDP setting")
        seen.add(key)
        if kind == "vless":
            if isinstance(proxy.get("reality-opts"), dict):
                # This profile intentionally requires hybrid key exchange support for REALITY.
                proxy["reality-opts"]["support-x25519mlkem768"] = True
            if proxy.get("network", "tcp") == "tcp":
                proxy.setdefault("packet-encoding", "xudp")
            elif proxy["network"] == "xhttp":
                xhttp_opts = proxy.get("xhttp-opts")
                if isinstance(xhttp_opts, dict):
                    xhttp_opts.setdefault(
                        "reuse-settings",
                        {
                            "max-connections": XMUX["maxConnections"],
                            "h-max-request-times": XMUX["hMaxRequestTimes"],
                            "h-max-reusable-secs": XMUX["hMaxReusableSecs"],
                            "h-keep-alive-period": XMUX["hKeepAlivePeriod"],
                        },
                    )
    return proxies


def render_clash_profile(template: str, proxies: list[dict], sub_id: str) -> str:
    names = yaml.safe_dump(
        [proxy["name"] for proxy in proxies], default_style='"', allow_unicode=True
    ).rstrip()
    values = {
        "${PROXIES_BLOCK}": yaml.dump(
            {"proxies": proxies}, Dumper=ProfileDumper, allow_unicode=True, sort_keys=False
        ).rstrip(),
        "${PROXY_NAMES_BLOCK}": "\n".join("      " + line for line in names.split("\n")),
        "${SUB_ID}": sub_id,
    }
    if template.count("${PROXIES_BLOCK}") != 1 or "${PROXY_NAMES_BLOCK}" not in template:
        raise ValueError("Invalid Clash template placeholders")
    if set(re.findall(r"\$\{[^{}]+\}", template)) - values.keys():
        raise ValueError("Unknown Clash template placeholder")
    return re.sub(r"\$\{[^{}]+\}", lambda match: values[match.group()], template)


# ── HTTP handler ───────────────────────────────────────────────────────────────


class Handler(BaseHTTPRequestHandler):
    def log_message(self, fmt, *args):  # suppress default access log to stdout
        log.debug("http: " + fmt, *args)

    def _send_json(self, code: int, body: dict) -> None:
        payload = json.dumps(body).encode()
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(payload)))
        self.send_header("Cache-Control", "no-store")
        self.send_header("X-Content-Type-Options", "nosniff")
        self.end_headers()
        self.wfile.write(payload)

    def _client_ip(self) -> str:
        """Extract real client IP. nginx sets X-Real-IP via proxy_protocol chain."""
        # X-Real-IP: set by nginx real_ip module from proxy_protocol header
        ip = self.headers.get("X-Real-IP", "").strip()
        if ip:
            log.debug("IP from X-Real-IP: %s", ip)
            return ip
        # X-Forwarded-For: fallback, take first (leftmost) address in chain
        xff = self.headers.get("X-Forwarded-For", "").strip()
        if xff:
            ip = xff.split(",")[0].strip()
            log.debug("IP from X-Forwarded-For: %s (full: %s)", ip, xff)
            return ip
        # Direct connection — will be 127.0.0.1 when proxied through nginx
        ip = self.client_address[0]
        log.debug("IP from direct connection: %s", ip)
        return ip

    def _send_text(self, code: int, text: str) -> None:
        payload = text.encode()
        self.send_response(code)
        self.send_header("Content-Type", "text/plain; charset=utf-8")
        self.send_header("Content-Length", str(len(payload)))
        self.send_header("Cache-Control", "no-store")
        self.end_headers()
        self.wfile.write(payload)

    def _discard_body(self, max_bytes: int) -> int:
        """Read and discard the request body as fast as possible. Returns bytes read."""
        content_length = int(self.headers.get("Content-Length", "0"))
        to_read = min(content_length, max_bytes)
        received = 0
        buf = 1024 * 1024
        while received < to_read:
            chunk = self.rfile.read(min(buf, to_read - received))
            if not chunk:
                break
            received += len(chunk)
        return received

    def _xray(self, parsed):
        route, _, sub_id = parsed.path.removeprefix("/api/xray/").partition("/")
        try:
            target = subscription_path(JSON_ROUTES[route], sub_id, parsed.query)
        except (KeyError, ValueError):
            self.send_error(404)
            return
        try:
            status, headers, body = read_subscription(self.command, target, self.headers)
        except (OSError, ValueError, http.client.HTTPException) as exc:
            log.error("JSON subscription failed: %s", type(exc).__name__)
            self.send_error(502)
            return
        self.send_response(status)
        for key, value in headers:
            self.send_header(key, value)
        if self.command == "GET":
            self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        if self.command == "GET":
            self.wfile.write(body)

    def _clash(self, parsed):
        raw_id = parsed.path.removeprefix("/api/clash/")
        try:
            target = subscription_path(CLASH_PATH, raw_id, parsed.query)
        except ValueError:
            self.send_error(404)
            return
        try:
            status, headers, raw = read_subscription(self.command, target, self.headers, clash=True)
            if status != 200:
                self.send_response(status)
                for k, v in headers:
                    self.send_header(k, v)
                if self.command == "GET":
                    self.send_header("Content-Length", str(len(raw)))
                self.end_headers()
                if self.command == "GET":
                    self.wfile.write(raw)
                return
            if self.command == "GET":
                proxies = validate_clash_proxies(yaml.safe_load(raw))
                content = render_clash_profile(checked_template(), proxies, raw_id)
                payload = content.encode("utf-8")
            self.send_response(200)
            self.send_header("Content-Type", "text/yaml; charset=utf-8")
            self.send_header("Content-Disposition", "attachment; filename=clash.yaml")
            self.send_header("Cache-Control", "no-store")
            for k, v in headers:
                if k.lower() in {
                    "subscription-userinfo",
                    "profile-title",
                    "profile-update-interval",
                    "profile-web-page-url",
                }:
                    self.send_header(k, v)
            if self.command == "GET":
                self.send_header("Content-Length", str(len(payload)))
            self.end_headers()
            if self.command == "GET":
                self.wfile.write(payload)
        except (OSError, ValueError, TypeError, yaml.YAMLError, http.client.HTTPException) as exc:
            log.error("Clash subscription failed: %s", type(exc).__name__)
            self.send_error(502)

    def do_HEAD(self):
        parsed = urlparse(self.path)
        if parsed.path.startswith("/api/xray/"):
            return self._xray(parsed)
        if parsed.path.startswith("/api/clash/"):
            return self._clash(parsed)
        self.send_error(405)

    def do_GET(self):
        parsed = urlparse(self.path)
        if parsed.path.startswith("/api/xray/"):
            return self._xray(parsed)
        if parsed.path.startswith("/api/clash/"):
            return self._clash(parsed)
        if parsed.path == "/health":
            try:
                checked_template()
            except (OSError, ValueError, TypeError, yaml.YAMLError):
                self._send_json(503, {"ok": False, "profile": False})
                return
            self._send_json(200, {"ok": True, "profile": True})
            return
        if parsed.path == "/api/st/getip":
            self._send_text(200, self._client_ip())
            return
        self.send_error(404)

    def do_POST(self):
        parsed = urlparse(self.path)

        # ── LibreSpeed upload sink: discard body, empty 200 ────────────────
        # Client measures via XHR upload progress; server just consumes bytes.
        if parsed.path == "/api/st/up" or parsed.path.endswith("/api/st/up"):
            self._discard_body(64 * 1024 * 1024)  # librespeed blobs are ~20 MB
            self._send_text(200, "")
            return

        # ── Legacy upload speed test receiver ──────────────────────────────
        if parsed.path == "/api/upload" or parsed.path.endswith("/api/upload"):
            received = self._discard_body(600 * 1024 * 1024)
            self._send_json(200, {"received": received, "ok": True})
            return

        if not (parsed.path in ("/mtr", "/api/mtr") or parsed.path.endswith("/api/mtr")):
            self._send_json(404, {"error": "not found"})
            return

        try:
            target_ip = validate_ip(self._client_ip())
            length = int(self.headers.get("Content-Length", "0"))
            if not 0 <= length <= 200:
                raise ValueError("Invalid request length")
            raw = self.rfile.read(length).decode()
            if self.headers.get("Content-Type", "").startswith("application/json"):
                data = json.loads(raw)
                if not isinstance(data, dict):
                    raise ValueError("Expected object")
            else:
                data = {k: v[0] for k, v in parse_qs(raw, keep_blank_values=True).items()}
            if str(data.get("detect_only", "")) == "1":
                self._send_json(200, {"success": True, "target": target_ip})
                return
            packet_count = validate_packet_count(str(data.get("count", DEFAULT_PACKET_COUNT)))
        except (TypeError, ValueError):
            self._send_json(400, {"error": "Invalid request. Packet count must be an integer from 1 to 100."})
            return
        if not rate_check(target_ip):
            self._send_json(429, {"error": "Rate limit exceeded. Please wait 60 seconds."})
            return
        result = run_mtr(target_ip, packet_count)
        result.update(target=target_ip, count=packet_count)
        self._send_json(200 if result["success"] else 500, result)


# ── Entry point ────────────────────────────────────────────────────────────────


def main():
    global SUB_PORT, CLASH_PATH, SUB_HOST, JSON_ROUTES
    parser = argparse.ArgumentParser(description="MTR diagnostics backend")
    parser.add_argument("--port", type=int, default=18080, help="Listen port (127.0.0.1 only)")
    parser.add_argument("--sub-port", type=int, required=True, help="Local 3x-ui subscription port")
    parser.add_argument("--clash-path", type=str, required=True, help="Local 3x-ui subClashPath")
    parser.add_argument("--sub-host", required=True)
    parser.add_argument("--sub-path", required=True)
    parser.add_argument("--json-path", required=True)
    args = parser.parse_args()

    if not (1024 <= args.port <= 65535):
        sys.exit("Port must be between 1024 and 65535")
    if not (1 <= args.sub_port <= 65535):
        sys.exit("Subscription port must be between 1 and 65535")

    SUB_PORT = args.sub_port
    CLASH_PATH = args.clash_path
    if args.sub_host and args.sub_path and args.json_path:
        SUB_HOST = args.sub_host
        JSON_ROUTES = {"auto": args.sub_path.strip("/"), "json": args.json_path.strip("/")}

    # Threading: librespeed opens parallel download/upload streams
    server = ThreadingHTTPServer(("127.0.0.1", args.port), Handler)
    server.daemon_threads = True
    log.info("MTR backend listening on 127.0.0.1:%d", args.port)
    try:
        server.serve_forever()
    except KeyboardInterrupt:
        pass


if __name__ == "__main__":
    main()
