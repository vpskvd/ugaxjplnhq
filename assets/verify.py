"""Readiness checks over loopback with the real TLS host and a synthetic missing id."""

import http.client
from http.cookies import SimpleCookie
import json
import os
from pathlib import Path
import re
import secrets
import socket
import ssl
import subprocess
import sys
import time
from urllib.parse import urlencode


def require(ok, message):
    if not ok:
        raise RuntimeError(message)


def tls_socket(host, port):
    raw = socket.create_connection(("127.0.0.1", int(port)), timeout=4)
    try:
        return ssl.create_default_context().wrap_socket(raw, server_hostname=host)
    except BaseException:
        raw.close()
        raise


def certs(host, ports):
    file = Path("/etc/letsencrypt/live") / host / "fullchain.pem"
    pem = file.read_text().split("-----END CERTIFICATE-----")[0] + "-----END CERTIFICATE-----"
    expected = ssl.PEM_cert_to_DER_cert(pem)
    for port in ports:
        if not int(port):
            continue
        with tls_socket(host, port) as sock:
            require(sock.getpeercert(True) == expected, "Certificate not reloaded on port " + str(port))


def request(host, port, path, headers=None, body=None):
    con = http.client.HTTPSConnection(host, int(port), timeout=5)
    con.sock = tls_socket(host, port)
    try:
        con.request(
            "GET" if body is None else "POST", path, headers={"Host": host, **(headers or {})}, body=body
        )
        res = con.getresponse()
        return res.status, res.headers, res.read(1024 * 1024)
    finally:
        con.close()


def validate_route(remote, direct):
    status, headers, body = remote
    origin, hdr, expected = direct
    require(
        origin == 404
        and status == origin
        and headers.get_content_type() == hdr.get_content_type()
        and hdr.get_content_type() != "text/html"
        and body == expected,
        "Subscription probe did not reach the expected handler",
    )


def local_health(env):
    for service in ("nginx", "x-ui", "mtr-backend"):
        r = subprocess.run(["systemctl", "is-active", "--quiet", service], timeout=5)
        require(not r.returncode, service + " not ready")
    for kind, port in (("XHTTP", 8444), ("TCP", 8443)):
        if env[kind + "_ENABLED"] == "1":
            out = subprocess.check_output(["ss", "-H", "-ltnp", "sport = :" + str(port)], timeout=5)
            require(b"xray-linux-" in out, "Xray not listening on " + str(port))
        certs(env[kind + "_DOMAIN"], [443])
    host = env["DOMAIN"]
    subs = env["SUB_ENABLED"] == "1"
    certs(host, [443, env["PANEL_PORT"], env["SUB_PORT"] if subs else 0])
    health = http.client.HTTPConnection("127.0.0.1", int(env["MTR_PORT"]), timeout=4)
    try:
        health.request("GET", "/health")
        response = health.getresponse()
        obj = json.loads(response.read())
        require(
            response.status == 200 and obj.get("ok") is True and obj.get("profile") is True,
            "Diagnostics backend or Clash template not ready",
        )
    finally:
        health.close()
    base = "/" + env["PANEL_PATH"] + "/"
    status, headers, html = request(host, 443, base)
    m = re.search(rb'<meta name="csrf-token" content="([^"]+)"', html)
    require(status == 200 and m, "Panel page is not ready")
    if subs:
        probe = "health" + secrets.token_hex(8)
        for key, ua in (("SUB", "InstallerTest"), ("JSON", "v2rayNG"), ("CLASH", "mihomo")):
            if env[key + "_ENABLED"] != "1":
                continue
            path = "/" + env[key + "_PATH"] + "/" + probe
            opts = {"User-Agent": ua, "Accept": "*/*"}
            origin = request(host, env["SUB_PORT"], path, opts)
            validate_route(request(host, 443, path, opts), origin)
            if key == "CLASH" or (key == "JSON" and env["JSON_AUTO"] == "1"):
                validate_route(request(host, 443, "/" + env["SUB_PATH"] + "/" + probe, opts), origin)
    return headers, m[1].decode()


def login_new_panel(env, headers, token):
    host = env["DOMAIN"]
    base = "/" + env["PANEL_PATH"] + "/"
    cookies = SimpleCookie()

    def update(hdr):
        for cookie in hdr.get_all("Set-Cookie", []):
            cookies.load(cookie)
        return "; ".join(k + "=" + v.value for k, v in cookies.items())

    form = urlencode({"username": env["PANEL_USER"], "password": env["PANEL_PASS"]})
    status, hdr, response = request(
        host,
        443,
        base + "login",
        {
            "X-CSRF-Token": token,
            "Origin": "https://" + host,
            "Referer": "https://" + host + base,
            "Cookie": update(headers),
            "Content-Type": "application/x-www-form-urlencoded",
        },
        form,
    )
    require(status == 200 and json.loads(response).get("success") is True, "New panel login failed")
    status, _, response = request(host, 443, base + "panel/api/inbounds/list", {"Cookie": update(hdr)})
    require(status == 200, "Unable to read new panel configuration")
    info = json.loads(response)
    ports = {r["port"] for r in info.get("obj", []) if r.get("enable") and r.get("protocol") == "vless"}
    require(info.get("success") and {8443, 8444} <= ports, "Expected local inbounds not found")


def ready(action, timeout=80):
    until = time.monotonic() + timeout
    while True:
        try:
            return action()
        except (OSError, ValueError, RuntimeError, http.client.HTTPException, subprocess.TimeoutExpired) as e:
            if time.monotonic() >= until:
                raise RuntimeError("Readiness deadline exceeded: " + str(e)) from e
            time.sleep(1)


def main():
    if len(sys.argv) > 1 and sys.argv[1] == "--cert-only":
        require(len(sys.argv) == 5, "Expected domain, panel port and optional subscription port")
        ready(lambda: certs(sys.argv[2], [443, *sys.argv[3:]]), timeout=45)
        return
    headers, token = ready(lambda: local_health(os.environ))
    if os.getenv("PANEL_USER"):
        login_new_panel(os.environ, headers, token)


if __name__ == "__main__":
    main()
