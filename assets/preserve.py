"""SQLite-only update contract for 3x-ui. Never runs migrations on the live file."""

import argparse
import collections
import contextlib
import hashlib
import json
import os
from pathlib import Path
import re
import secrets
import sqlite3
import sys
import tempfile
import time
from urllib.parse import urlsplit


DB = Path("/etc/x-ui/x-ui.db")
MODES = {"tcp": 8443, "xhttp": 8444}
REQUIRED = {"clients", "client_inbounds", "client_traffics", "inbounds", "hosts", "settings"}
# Migration history itself is allowed to grow. Every pre-existing user record
# is compared, including tables introduced by upstream such as node counters.
INTERNAL = {"migrations", "migration_histories", "migration_states"}
IDENT = re.compile(r"[A-Za-z0-9_][A-Za-z0-9_.-]*")


def require(ok, message):
    if not ok:
        raise ValueError(message)


def quoted(name):
    return '"' + name.replace('"', '""') + '"'


@contextlib.contextmanager
def connection(path, writable=False):
    uri = Path(path).resolve().as_uri() + ("?mode=rw" if writable else "?mode=ro")
    with contextlib.closing(sqlite3.connect(uri, uri=True, timeout=10)) as db:
        db.row_factory = sqlite3.Row
        if not writable:
            db.execute("PRAGMA query_only=ON")
        with db:
            db.execute("BEGIN IMMEDIATE" if writable else "BEGIN")
            yield db


def tables(db):
    return {
        r[0]
        for r in db.execute("SELECT name FROM sqlite_master WHERE type='table'")
        if not r[0].startswith("sqlite_")
    }


def check(db):
    require([r[0] for r in db.execute("PRAGMA integrity_check")] == ["ok"], "SQLite integrity check failed")
    require(db.execute("PRAGMA foreign_key_check").fetchone() is None, "Foreign key check failed")
    require(REQUIRED <= tables(db), "Unsupported 3x-ui schema. Original database kept.")
    for table, field, target in (
        ("client_inbounds", "client_id", "clients"),
        ("client_inbounds", "inbound_id", "inbounds"),
        ("hosts", "inbound_id", "inbounds"),
    ):
        orphan = db.execute(
            f"SELECT 1 FROM {table} l LEFT JOIN {target} r ON r.id=l.{field} "
            f"WHERE l.{field} IS NOT NULL AND l.{field}<>0 AND r.id IS NULL LIMIT 1"
        ).fetchone()
        require(orphan is None, "Unresolved relationship in " + table)


def snapshot(source, destination):
    """Include committed WAL pages. Never copy a .db and .db-wal independently."""
    dest = Path(destination)
    require(not dest.exists(), "Backup target already exists")
    dest.parent.mkdir(parents=True, exist_ok=True, mode=0o700)
    fd, filename = tempfile.mkstemp(prefix=".snapshot-", dir=dest.parent)
    os.close(fd)
    tmp = Path(filename)
    try:
        until = time.monotonic() + 180

        def progress(status, left, total):
            if time.monotonic() > until:
                raise TimeoutError("Timed out creating SQLite backup")

        with connection(source) as src, contextlib.closing(sqlite3.connect(tmp)) as copy:
            src.backup(copy, pages=512, progress=progress)
            copy.execute("PRAGMA journal_mode=DELETE")
            check(copy)
        with tmp.open("r+b") as f:
            os.fsync(f.fileno())
        os.replace(tmp, dest)
    finally:
        tmp.unlink(missing_ok=True)


def settings(db):
    values = {}
    for key, value in db.execute("SELECT key,value FROM settings"):
        require(
            key not in values or values[key] == value,
            "Conflicting duplicate settings. Resolve before upgrading.",
        )
        values[key] = value
    return values


def segment(value, what):
    raw = (value or "").strip("/")
    require(IDENT.fullmatch(raw) and ".." not in raw, "Unsupported path for " + what)
    return raw


def hostname(value):
    name = value.strip().lower()
    require(
        len(name) <= 253
        and "." in name
        and all(re.fullmatch(r"[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?", part) for part in name.split(".")),
        "Invalid domain",
    )
    return name


def discover(db, nginx="", unit="", vhost="", overrides=None, repair=False):
    """Identify only the two local endpoints linked to the installer's stream map."""
    overrides = overrides or {}
    s = settings(db)
    loaded = {}
    for key, value in re.findall(r"^\s*([\w.-]+)\s+(www|xray_tcp|xray_xhttp);", nginx, re.M):
        if key == "default":
            continue
        key2 = {"www": "domain", "xray_tcp": "reality_domain", "xray_xhttp": "xhttp_domain"}[value]
        require(key2 not in loaded, "Multiple domains for the same upstream")
        loaded[key2] = hostname(key)
    matches = {}
    for row in db.execute("SELECT * FROM inbounds WHERE node_id IS NULL AND port IN (8443,8444)"):
        kind = "tcp" if row["port"] == 8443 else "xhttp"
        stream = json.loads(row["stream_settings"] or "{}")
        require(
            kind not in matches
            and row["protocol"] == "vless"
            and stream.get("network") == kind
            and stream.get("security") == "reality",
            f"Ambiguous or unsupported local owner of port {row['port']}. No automatic conversion.",
        )
        matches[kind] = (row, stream)
    require(
        matches.keys() == MODES.keys(), "Missing local TCP or XHTTP. Restore it in the panel before updating."
    )
    webcert = re.fullmatch(r"/root/cert/([^/]+)/fullchain.pem", s.get("webCertFile") or "")
    old = {
        "domain": loaded.get("domain")
        or hostname(webcert[1] if webcert else urlsplit(s.get("subURI", "")).hostname or "")
    }
    for typ, key in (("tcp", "reality_domain"), ("xhttp", "xhttp_domain")):
        names = matches[typ][1]["realitySettings"]["serverNames"]
        require(isinstance(names, list) and names, "Missing local serverNames")
        old[key] = loaded.get(key) or hostname(names[0])
        require(old[key] in [n.lower() for n in names], "Local serverNames disagree with the live stream map")
    cfg = {key: hostname(overrides.get(key) or val) for key, val in old.items()}
    require(len(set(cfg.values())) == 3, "All three hostnames must be distinct")
    require(len(set(old.values())) == 3, "Existing domains overlap")
    cfg.update(
        old=old,
        ids={k: v[0]["id"] for k, v in matches.items()},
        enabled={k: bool(v[0]["enable"]) for k, v in matches.items()},
        panel_port=int(s["webPort"]),
        sub_port=int(s["subPort"]),
        panel_path=segment(s.get("webBasePath"), "webBasePath"),
        sub_path=segment(s.get("subPath"), "subPath"),
        json_path=segment(s.get("subJsonPath"), "subJsonPath"),
        clash_path=segment(s.get("subClashPath"), "subClashPath"),
    )
    cfg["sub_enabled"] = {
        k: (s.get(k) or "").lower() == "true" for k in ("subEnable", "subJsonEnable", "subClashEnable")
    }
    cfg["json_auto"] = (s.get("subJsonAutoDetect") or "").lower() == "true"
    for key in ("webListen", "subListen"):
        require(
            s.get(key) in ("127.0.0.1", "", "0.0.0.0", "::"), f"Unsupported {key} for local reverse proxy"
        )
    require(
        len({cfg[k] for k in ("panel_path", "sub_path", "json_path", "clash_path")}) == 4,
        "Duplicate service paths",
    )
    match = re.search(r"--port\s+(\d+)", unit)
    cfg["mtr_backend_port"] = int(match[1]) if match else 0
    paths = re.search(r"location\s+\^~\s+(/net-[a-zA-Z0-9_-]+/)", vhost)
    token = re.search(r'map\s+\$cookie_diag_key\s+\$diag_auth\s*\{\s*"([A-Za-z0-9]{12,})"\s+1;', vhost)
    cfg["diag_path"] = paths[1] if paths else ""
    cfg["diag_token"] = token[1] if token else ""
    ports = [cfg["panel_port"], cfg["sub_port"]]
    if cfg["mtr_backend_port"]:
        ports.append(cfg["mtr_backend_port"])
    require(
        len(set(ports)) == len(ports)
        and all(1024 <= p <= 65535 and p not in (7443, 8443, 8444, 9443, 9444) for p in ports),
        "Incompatible port assignment",
    )
    cfg["repair"] = bool(repair and not s.get("subClashURI") and cfg["sub_enabled"]["subClashEnable"])
    cfg["edit"] = cfg["repair"] or any(cfg[k] != old[k] for k in old)
    return cfg


def rename_domains(db, plan):
    """Only explicit renames and an opt-in empty Clash URL repair can touch data."""
    old = plan["old"]
    s = settings(db)

    def change(key, value):
        if key in s:
            db.execute("UPDATE settings SET value=? WHERE key=?", (value, key))
        else:
            db.execute("INSERT INTO settings (key,value) VALUES (?,?)", (key, value))

    if old["domain"] != plan["domain"]:
        for key, filename in (
            ("webCertFile", "fullchain.pem"),
            ("subCertFile", "fullchain.pem"),
            ("webKeyFile", "privkey.pem"),
            ("subKeyFile", "privkey.pem"),
        ):
            require(
                s.get(key) == f"/root/cert/{old['domain']}/{filename}",
                "Custom certificate path. Change it in the panel first.",
            )
            change(key, f"/root/cert/{plan['domain']}/{filename}")
        for key in ("webDomain", "subDomain"):
            if s.get(key) == old["domain"]:
                change(key, plan["domain"])
        for key in ("subURI", "subJsonURI", "subClashURI"):
            uri = urlsplit(s.get(key) or "")
            if uri.hostname == old["domain"]:
                require(uri.netloc in (old["domain"], old["domain"] + ":443"), "Nonstandard subscription URI")
                change(key, uri._replace(netloc=plan["domain"]).geturl())
    if plan["repair"]:
        require(not s.get("subClashURI"), "Refusing to overwrite custom subClashURI")
        change("subClashURI", f"https://{plan['domain']}/{plan['clash_path']}/")
    for kind, key in (("tcp", "reality_domain"), ("xhttp", "xhttp_domain")):
        if old[key] == plan[key]:
            continue
        iid = plan["ids"][kind]
        row = db.execute(
            "SELECT stream_settings,tag FROM inbounds WHERE id=? AND node_id IS NULL "
            "AND protocol='vless' AND port=?",
            (iid, MODES[kind]),
        ).fetchone()
        require(row and row["tag"] == f"inbound-{MODES[kind]}", "Cannot establish local inbound ownership")
        stream = json.loads(row["stream_settings"])
        require(stream.get("network") == kind and stream["security"] == "reality", "Changed inbound")
        rt = stream["realitySettings"]
        require(old[key] in rt["serverNames"], "Domain no longer assigned")
        rt["serverNames"] = [plan[key] if name == old[key] else name for name in rt["serverNames"]]
        if (rt.get("settings") or {}).get("serverName") == old[key]:
            rt["settings"]["serverName"] = plan[key]
        if kind == "xhttp" and stream["xhttpSettings"].get("host") == old[key]:
            stream["xhttpSettings"]["host"] = plan[key]
        db.execute(
            "UPDATE inbounds SET stream_settings=? WHERE id=?",
            (json.dumps(stream, separators=(",", ":")), iid),
        )
        rows = db.execute(
            "SELECT id FROM hosts WHERE inbound_id=? AND remark=? AND address=? AND port=443",
            (iid, kind + "-reality", old[key]),
        ).fetchall()
        require(len(rows) == 1, "No unique managed host for the requested rename")
        db.execute("UPDATE hosts SET address=? WHERE id=?", (plan[key], rows[0][0]))
        cols = {row[1] for row in db.execute("PRAGMA table_info(hosts)")}
        for field in ("sni", "host_header"):
            if field in cols:
                db.execute(
                    f"UPDATE hosts SET {field}=? WHERE id=? AND {field}=?", (plan[key], rows[0][0], old[key])
                )


def fingerprint(rows):
    # A multiset preserves duplicate rows and ignores changes in row order.
    return collections.Counter(hashlib.sha256(repr(tuple(r)).encode()).digest() for r in rows)


def compare(before, after):
    """Reject dropped rows/columns, reset counters, rewritten settings or bindings."""
    check(before)
    check(after)
    names = tables(after)
    for table in sorted(tables(before) - INTERNAL):
        require(table in names, "Migration dropped table " + table)
        name = quoted(table)
        fields = [r[1] for r in before.execute(f"PRAGMA table_info({name})")]
        new = {r[1] for r in after.execute(f"PRAGMA table_info({name})")}
        require(set(fields) <= new, "Migration dropped columns from " + table)
        sql = "SELECT " + ",".join(map(quoted, fields)) + " FROM " + name
        expected, actual = fingerprint(before.execute(sql)), fingerprint(after.execute(sql))
        if table == "settings" and expected != actual:
            # Newly introduced defaults are acceptable, changed or repeated old keys aren't.
            original = settings(before)
            settings(after)
            idx = fields.index("key")
            actual = fingerprint(row for row in after.execute(sql) if row[idx] in original)
        require(expected == actual, "Migration changed protected rows in " + table)


def read(path):
    path = Path(path)
    return path.read_text(encoding="utf-8") if path.is_file() else ""


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("op", choices=["inspect", "snapshot", "compare", "apply", "install", "integrity"])
    parser.add_argument("db", type=Path)
    parser.add_argument("target", type=Path, nargs="?")
    args = parser.parse_args()
    if args.op == "snapshot":
        snapshot(args.db, args.target)
    elif args.op == "inspect":
        nginx = read("/etc/nginx/stream-enabled/stream.conf")
        unit = read("/etc/systemd/system/mtr-backend.service")
        with connection(args.db) as db:
            check(db)
            opts = dict(
                nginx=nginx,
                unit=unit,
                overrides={k: os.getenv(k.upper()) for k in ("domain", "reality_domain", "xhttp_domain")},
                repair=os.getenv("REPAIR_CLASH") == "y",
            )
            first = discover(db, **opts)
            plan = discover(db, vhost=read("/etc/nginx/sites-available/" + first["old"]["domain"]), **opts)
        args.target.write_text(json.dumps(plan), encoding="utf-8")
        for key in (
            "domain",
            "reality_domain",
            "xhttp_domain",
            "panel_port",
            "panel_path",
            "sub_port",
            "sub_path",
            "json_path",
            "clash_path",
            "mtr_backend_port",
            "diag_path",
            "diag_token",
            "edit",
        ):
            print(plan[key] or "")
        for v in plan["old"].values():
            print(v)
        for kind in MODES:
            print(int(plan["enabled"][kind]))
        for val in plan["sub_enabled"].values():
            print(int(val))
        print(int(plan["json_auto"]))
    elif args.op == "compare":
        with connection(args.db) as before, connection(args.target) as after:
            compare(before, after)
    elif args.op == "integrity":
        with connection(args.db) as db:
            check(db)
    elif args.op == "apply":
        with connection(args.db, True) as db:
            rename_domains(db, json.loads(read(args.target)))
            check(db)
    elif args.op == "install":
        # Caller holds the installer lock and has stopped x-ui. Stage on the
        # destination filesystem. No WAL from the previous DB may be replayed.
        dst = args.target
        nxt = dst.with_name(".pending-" + secrets.token_hex(8))
        snapshot(args.db, nxt)
        try:
            if dst.exists():
                with contextlib.closing(sqlite3.connect(dst, timeout=10)) as db:
                    require(
                        db.execute("PRAGMA wal_checkpoint(TRUNCATE)").fetchone()[0] == 0,
                        "Could not drain old WAL",
                    )
                for ext in ("-wal", "-shm", "-journal"):
                    Path(str(dst) + ext).unlink(missing_ok=True)
            os.replace(nxt, dst)
        finally:
            nxt.unlink(missing_ok=True)


if __name__ == "__main__":
    try:
        main()
    except (OSError, ValueError, TypeError, KeyError, IndexError, sqlite3.Error) as exc:
        sys.exit(f"Database preflight failed: {exc}")
