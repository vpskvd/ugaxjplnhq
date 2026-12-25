"""VLESS Reality inbounds shared by fresh installs and upgrades."""

import json
import os
import secrets
import subprocess


SNIFFING = {"enabled": True, "destOverride": ["http", "tls", "quic", "fakedns"],
            "metadataOnly": False, "routeOnly": True}
INBOUNDS = {"xhttp": (1, 8444, 9444), "tcp": (2, 8443, 9443)}


def new_stream(network):
    domain = os.environ["XUI_XHTTP_DOMAIN" if network == "xhttp" else "XUI_REALITY_DOMAIN"]
    output = subprocess.check_output([os.environ["XUI_XRAY_BIN"], "x25519"], text=True, timeout=10)
    keys = {k: v.strip() for k, _, v in (line.partition(":") for line in output.splitlines())}
    private = keys.get("PrivateKey")
    public = keys.get("Password (PublicKey)") or keys.get("Password") or keys.get("PublicKey")
    if not private or not public:
        raise ValueError("Xray did not generate a Reality key pair")
    target = INBOUNDS[network][2]
    stream = {
        "network": network, "security": "reality",
        "realitySettings": {
            "show": False, "xver": 0, "target": f"127.0.0.1:{target}",
            "serverNames": [domain], "privateKey": private,
            "minClient": "", "maxClient": "", "maxTimediff": 0,
            "shortIds": [secrets.token_hex(8) for _ in range(8)],
            "settings": {"publicKey": public, "fingerprint": "firefox", "serverName": "", "spiderX": "/"},
        },
    }
    if network == "xhttp":
        stream["xhttpSettings"] = {
            "path": "/" + os.environ["XUI_XHTTP_PATH"], "host": domain, "headers": {},
            "scMaxBufferedPosts": 30, "scMaxEachPostBytes": "1000000", "noSSEHeader": False,
            "xPaddingBytes": "100-200", "mode": "auto",
        }
        stream["sockopt"] = {"acceptProxyProtocol": True}
    else:
        stream["tcpSettings"] = {"acceptProxyProtocol": True, "header": {"type": "none"}}
    return stream


def create_inbound(cur, network, location):
    index, port, _ = INBOUNDS[network]
    if cur.execute("SELECT 1 FROM inbounds WHERE node_id IS NULL AND (port=? OR tag=?)",
                   (port, f"inbound-{port}")).fetchone():
        raise ValueError(f"Local port or tag for {port} is already assigned")
    cur.execute(
        """INSERT INTO inbounds (user_id, up, down, total, remark, enable, expiry_time, listen,
           port, protocol, settings, stream_settings, tag, sniffing, sub_sort_index)
           VALUES (1,0,0,0,?,1,0,'127.0.0.1',?,'vless',?,?,?,?,?)""",
        (f"{location}-{index}", port, json.dumps({"clients": [], "decryption": "none", "fallbacks": []}),
         json.dumps(new_stream(network), separators=(",", ":")), f"inbound-{port}",
         json.dumps(SNIFFING, separators=(",", ":")), index),
    )
    return cur.lastrowid
