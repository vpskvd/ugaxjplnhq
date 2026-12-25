"""Offline acceptance checks. Cache HTTP providers as <name>.<format> under --cache.

The production template stays untouched. The test removes the TUN and controller, substitutes
loopback-only DNS and SOCKS endpoints and uses local files in place of HTTP rule providers.
No connection is relayed. A test failure returns a non-zero exit status.
"""

import argparse
import contextlib
import ipaddress
import json
from pathlib import Path
import re
import shutil
import socket
import socketserver
import struct
import subprocess
import tempfile
import threading
import time
import yaml

LO = "127.0.0.1"
ROUTES = ("VPN", "DIRECT")
DNS_LABELS = (*ROUTES, "system", "default", "bootstrap")
DNS_IPS = {label: "192.0.2." + str(i + 10) for i, label in enumerate(DNS_LABELS)}
DNS_BY_IP = {ip: label for label, ip in DNS_IPS.items()}


def u16(i):
    return struct.pack("!H", i)


class DNSStub(socketserver.BaseRequestHandler):
    def handle(self):
        data, sock = self.request
        ptr = 12
        while data[ptr] != 0:
            ptr += data[ptr] + 1
        question = data[12 : ptr + 5]
        count = int(question[-4:] == b"\x00\x01\x00\x01")
        answer = b"\xc0\x0c" + question[-4:] + struct.pack("!IH", 5, 4) + self.server.address
        result = data[:2] + b"\x81\x80\x00\x01" + u16(count) + b"\x00" * 4 + question
        sock.sendto(result + (answer if count else b""), self.client_address)


class NoRelay(socketserver.BaseRequestHandler):
    def handle(self):
        conn = self.request
        conn.settimeout(4)
        buf = conn.makefile("rb")
        try:
            if buf.read(1) != b"\x05":
                return
            buf.read(buf.read(1)[0])
            conn.sendall(b"\x05\x00")
            req = buf.read(4)
            if len(req) != 4:
                return
            buf.read(buf.read(1)[0] if req[3] == 3 else (4 if req[3] == 1 else 16))
            buf.read(2)
            conn.sendall(b"\x05\x00\x00\x01" + socket.inet_aton(LO) + u16(self.server.udp_port))
            conn.recv(32)
        except (OSError, IndexError):
            pass
        finally:
            buf.close()


class Sink(socketserver.BaseRequestHandler):
    def handle(self):
        pass


def dual_port(exclude=0):
    for _ in range(100):
        with socket.socket() as tcp, socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as udp:
            tcp.bind((LO, 0))
            port = tcp.getsockname()[1]
            if port == exclude:
                continue
            try:
                udp.bind((LO, port))
            except OSError:
                continue
            return port
    raise RuntimeError("Cannot allocate a free TCP/UDP loopback port")


def launch(stack, server):
    stack.enter_context(server)
    threading.Thread(target=lambda: server.serve_forever(0.03), daemon=True).start()
    stack.callback(server.shutdown)
    return server.server_address[1]


def make_cfg(template, dest, cache, stack, udp, fake):
    cfg = yaml.safe_load(
        template.replace("${PROXIES_BLOCK}", "proxies: []").replace("${PROXY_NAMES_BLOCK}", "      - test")
    )
    cfg["external-controller"] = ""
    cfg["tun"]["enable"] = False
    cfg["sniffer"]["enable"] = False
    cfg["find-process-mode"] = "off"
    cfg["log-level"] = "debug"
    cfg["profile"] = {"store-selected": False, "store-fake-ip": False}
    for name, v in cfg["rule-providers"].items():
        if v["type"] != "http":
            continue
        path = (cache / v.get("path", f"{name}.{v['format']}")).resolve()
        if not path.is_relative_to(cache.resolve()):
            raise RuntimeError("Unexpected provider path")
        target = dest / path.name
        if target.exists() and target.read_bytes() != path.read_bytes():
            raise RuntimeError("Conflicting provider names")
        shutil.copyfile(path, target)
        for key in ["url", "proxy", "interval"]:
            v.pop(key, None)
        v["type"] = "file"
        v["path"] = "./" + path.name
    dns = cfg["dns"]
    # Stub DNS is on loopback. Keep resolver tests independent of IP routing.
    dns["respect-rules"] = False
    dns["use-system-hosts"] = dns["use-hosts"] = False
    dns["enhanced-mode"] = "fake-ip" if fake else "redir-host"
    endpoints = {}
    for label, address in DNS_IPS.items():
        server = socketserver.UDPServer((LO, 0), DNSStub)
        server.address = socket.inet_aton(address)
        endpoints[label] = f"udp://{LO}:{launch(stack, server)}"

    def substitute(servers, fallback):
        if servers == "system":
            return [endpoints["system"]]
        groups = {s.rsplit("#", 1)[1] if "#" in s else fallback for s in servers}
        if len(groups) != 1:
            raise RuntimeError("Resolvers in a policy point to different groups")
        return [endpoints[groups.pop()]]

    for key in ("nameserver", "direct-nameserver", "default-nameserver", "proxy-server-nameserver"):
        if key not in dns:
            continue
        dns[key] = substitute(
            dns[key], {"nameserver": "default", "direct-nameserver": "DIRECT"}.get(key, "bootstrap")
        )
    for key, value in dns["nameserver-policy"].items():
        dns["nameserver-policy"][key] = substitute(value, "DIRECT")
    for group in cfg["proxy-groups"]:
        group.pop("icon", None)
        group["proxies"] = ["Lab" + group["name"]]
    for name in ROUTES:
        server = socketserver.ThreadingTCPServer((LO, 0), NoRelay)
        server.daemon_threads = True
        server.udp_port = launch(stack, socketserver.UDPServer((LO, 0), Sink))
        cfg["proxies"].append(
            {
                "name": "Lab" + name,
                "type": "socks5",
                "server": LO,
                "port": launch(stack, server),
                "udp": udp or name == "DIRECT",
            }
        )
    cfg["mixed-port"] = dual_port()
    dns["listen"] = f"{LO}:{dual_port(cfg['mixed-port'])}"
    cfg["rules"] = [re.sub(r",DIRECT(?=,|$)", ",LabDIRECT", r) for r in cfg["rules"]]
    # Capture an unmatched UDP packet on loopback instead of letting it leave the lab.
    cfg["rules"].append("MATCH,LabDIRECT")
    (dest / "config.yaml").write_text(
        yaml.safe_dump(cfg, sort_keys=False, allow_unicode=True), encoding="utf-8"
    )
    return cfg


def dns_lookup(addr, domain):
    name = b"".join(bytes([len(s)]) + s.encode("ascii") for s in domain.split(".")) + b"\0"
    query = struct.pack("!HHHHHH", 1742, 256, 1, 0, 0, 0) + name + u16(1) + u16(1)
    with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as sock:
        sock.settimeout(3)
        sock.sendto(query, (LO, int(addr.split(":")[-1])))
        data = sock.recv(2048)
        if data[0:2] != u16(1742) or data[6:8] == u16(0):
            raise AssertionError(f"Bad DNS response for {domain}")
        ip = socket.inet_ntoa(data[-4:])
        if ipaddress.ip_address(ip) in ipaddress.ip_network("198.18.0.0/16"):
            return "fake"
        return DNS_BY_IP[ip]


def probe(port, network, host, target_port, logs):
    mark = len(logs)
    try:
        addr = b"\x01" + socket.inet_aton(host)
    except OSError:
        addr = b"\x03" + bytes([len(host)]) + host.encode("ascii")
    dst = addr + u16(target_port)
    with (
        socket.create_connection((LO, port), timeout=3) as sock,
        socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as sender,
    ):
        sock.sendall(b"\x05\x01\x00")
        if sock.recv(2) != b"\x05\x00":
            raise RuntimeError("SOCKS handshake failed")
        if network == "tcp":
            sock.sendall(b"\x05\x01\x00" + dst)
            reply = sock.recv(64)
            if not reply or reply[1] != 0:
                raise RuntimeError(f"Local CONNECT failed: {reply!r} {logs[-3:]}")
            try:
                sock.sendall(b"lab")
            except OSError:
                pass
        else:
            sock.sendall(b"\x05\x03\x00\x01" + b"\x00" * 6)
            reply = sock.recv(64)
            if reply[1] != 0:
                raise RuntimeError("UDP associate failed")
            sender.sendto(b"\0\0\0" + dst + b"lab", (LO, int.from_bytes(reply[-2:], "big")))
        for _ in range(150):
            for line in logs[mark:]:
                if (
                    "[" + network.upper() + "]" in line
                    and " using " in line
                    and f"{host}:{target_port}" in line
                ):
                    action = line.split(" using ")[-1].split("[")[0].split('"')[0].strip()
                    return action.removeprefix("Lab"), line.split(f"{host}:{target_port}")[-1].split(
                        " using "
                    )[0].strip()
            time.sleep(0.01)
    raise RuntimeError(f"No outcome for {network} {host}. Last log lines {logs[-6:]}")


CASES = [
    ("printer.lan", "DIRECT", "default"),
    ("service.local", "DIRECT", "default"),
    ("sber.ru", "DIRECT", "DIRECT"),
    ("gosuslugi.ru", "DIRECT", "DIRECT"),
    ("vk.com", "DIRECT", "default"),
    ("fcm.googleapis.com", "DIRECT", "default"),
    ("mtalk.google.com", "DIRECT", "default"),
    ("push.apple.com", "DIRECT", "default"),
    ("faceit.com", "DIRECT", "default"),
    ("store.steampowered.com", "DIRECT", "default"),
    ("steamcommunity.com", "DIRECT", "default"),
    ("cache1.steamcontent.com", "DIRECT", "default"),
    ("steampipe.akamaized.net", "DIRECT", "default"),
    ("api.termius.com", "VPN", "default"),
    ("account.termius.com", "VPN", "default"),
    ("termius.com.example.org", "VPN", "default"),
    ("other-customer.akamaized.net", "VPN", "default"),
    ("discord.com", "VPN", "default"),
    ("voice.discord.media", "VPN", "default"),
    ("t.me", "VPN", "default"),
    ("telegram.org", "VPN", "default"),
    ("149.154.167.50", "VPN", None),
    ("youtube.com", "VPN", "default"),
    ("video.googlevideo.com", "VPN", "default"),
    ("www.twitch.tv", "VPN", "default"),
    ("api.ipify.org", "DIRECT", "default"),
    ("chatgpt.com", "VPN", "default"),
    ("1rx.io", "REJECT", None),
    ("example.org", "VPN", "default"),
    ("192.168.10.12", "DIRECT", None),
    ("17.0.0.1", "DIRECT", None),
    ("77.88.8.8", "DIRECT", None),
    ("1.1.1.1", "VPN", None),
]

UDP_CASES = [
    ("cache1.steamcontent.com", 443, "REJECT"),
    ("steampipe.akamaized.net", 443, "REJECT"),
    ("cache1.steamcontent.com", 27015, "DIRECT"),
    ("api.termius.com", 443, "REJECT"),
    ("other-customer.akamaized.net", 443, "REJECT"),
    ("steamcommunity.com.example.org", 443, "REJECT"),
    ("youtube.com", 443, "REJECT"),
    ("youtube.com", 8443, "VPN"),
    ("discord.com", 443, "REJECT"),
    ("voice.discord.media", 51000, "VPN"),
    ("35.213.129.2", 19312, "VPN"),
    ("35.213.129.2", 19328, "VPN"),
    ("t.me", 443, "REJECT"),
    ("t.me", 8443, "VPN"),
    ("149.154.167.50", 8443, "VPN"),
    ("1.1.1.1", 443, "REJECT"),
    ("192.168.10.12", 443, "REJECT"),
    ("192.168.10.12", 9000, "DIRECT"),
    ("example.org", 443, "REJECT"),
    ("example.org", 8443, "VPN"),
    ("api.ipify.org", 8443, "DIRECT"),
]


def verify(args, template, udp, fake, outcomes, check_no_process_bypass=False):
    with contextlib.ExitStack() as stack:
        dest = Path(stack.enter_context(tempfile.TemporaryDirectory()))
        cfg = make_cfg(template, dest, args.cache, stack, udp, fake)
        if check_no_process_bypass:
            cfg["find-process-mode"] = "strict"
            (dest / "config.yaml").write_text(
                yaml.safe_dump(cfg, sort_keys=False, allow_unicode=True), encoding="utf-8"
            )
        p = subprocess.Popen(
            [args.mihomo, "-d", dest],
            stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT,
            text=True,
            encoding="utf-8",
            errors="replace",
        )

        def finish():
            if p.poll() is None:
                p.terminate()
                p.wait(timeout=10)
            p.stdout.close()

        stack.callback(finish)
        logs = []
        threading.Thread(target=lambda: logs.extend(x.strip() for x in p.stdout), daemon=True).start()
        port = cfg["mixed-port"]
        for _ in range(600):
            if p.poll() is not None:
                raise RuntimeError(logs[-8:])
            if any(
                "Mixed(http+socks)" in x or "Mixed proxy" in x or "mixed(http+socks)" in x.lower()
                for x in logs
            ):
                break
            time.sleep(0.025)
        else:
            raise RuntimeError(logs[-10:])
        time.sleep(0.7)
        if any("level=error" in x or "level=warning" in x for x in logs):
            raise RuntimeError([x for x in logs if "level=error" in x or "level=warning" in x][:5])

        def record(kind, name, value, expected, matched=""):
            result = dict(
                kind=kind,
                host=name,
                value=value,
                expected=expected,
                matched=matched,
                passed=value == expected,
            )
            outcomes.append(result)
            if not result["passed"]:
                print("DIFF", kind, name, value, "expected", expected, matched, flush=True)

        if check_no_process_bypass:
            for network, host, number, expected in [
                ("tcp", "example.org", 22, "VPN"),
                ("tcp", "1.1.1.1", 2222, "VPN"),
                ("tcp", "1.1.1.1", 443, "VPN"),
                ("udp", "1.1.1.1", 27015, "VPN"),
                ("udp", "1.1.1.1", 443, "REJECT"),
                ("tcp", "store.steampowered.com", 443, "DIRECT"),
                ("udp", "cache1.steamcontent.com", 27015, "DIRECT"),
            ]:
                chosen, matched = probe(port, network, host, number, logs)
                label = f"{network} {host}:{number}"
                record("process-mode-strict", label, chosen, expected, matched)
                if expected == "DIRECT":
                    record("process-mode-strict", label + " match", "RuleSet(steam)" in matched, True)
            return
        if fake:
            for name, expected in [
                ("printer.lan", "default"),
                ("device.local", "default"),
                ("sber.ru", "DIRECT"),
                ("voice.discord.media", "fake"),
                ("www.youtube.com", "fake"),
                ("example.org", "fake"),
            ]:
                record("fake-ip", name, dns_lookup(cfg["dns"]["listen"], name), expected)
            return
        if udp:
            for name, action, dns in CASES:
                if dns:
                    record("dns", name, dns_lookup(cfg["dns"]["listen"], name), dns)
                chosen, matched = probe(port, "tcp", name, 443, logs)
                record("tcp", name, chosen, action, matched)
        if udp:
            # No application match: arbitrary SSH must still follow the default route.
            for number in (22, 2222):
                chosen, matched = probe(port, "tcp", "1.1.1.1", number, logs)
                record("unrelated-ssh", f"1.1.1.1:{number}", chosen, "VPN", matched)
        for name, number, expected in UDP_CASES:
            if not udp and expected == "VPN":
                expected = "DIRECT"
            chosen, matched = probe(port, "udp", name, number, logs)
            record("udp" if udp else "udp-disabled", f"{name}:{number}", chosen, expected, matched)


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--mihomo", type=Path, required=True)
    parser.add_argument("--cache", type=Path, required=True)
    parser.add_argument("--output", type=Path, required=True)
    parser.add_argument("--check-process", action="store_true", help="Check routing with strict process discovery enabled")
    parser.add_argument(
        "--template", type=Path, default=Path(__file__).resolve().parents[1] / "assets/clash/clash.yaml"
    )
    args = parser.parse_args()
    template = args.template.read_text(encoding="utf-8")
    outcomes = []
    try:
        for udp, fake in [(True, False), (False, False), (True, True)]:
            verify(args, template, udp, fake, outcomes)
        if args.check_process:
            verify(args, template, True, False, outcomes, check_no_process_bypass=True)
    finally:
        args.output.write_text(json.dumps(outcomes, indent=2, ensure_ascii=False), encoding="utf-8")
    failed = sum(not x["passed"] for x in outcomes)
    print(f"{len(outcomes)} checks, {failed} differences")
    if failed:
        raise SystemExit(1)


if __name__ == "__main__":
    main()
