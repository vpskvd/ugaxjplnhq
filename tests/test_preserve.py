"""Regression models use a subset of the v3.12.0 SQLite schema and dummy data."""

import contextlib
import json
from pathlib import Path
import sqlite3
import sys
import tempfile
import unittest

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE.parent / "assets"))
import preserve as p


class Preservation(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)
        self.src = self.root / "x-ui.db"
        self.copy = self.root / "snapshot.db"
        db = sqlite3.connect(self.src)
        db.row_factory = sqlite3.Row
        self.addCleanup(db.close)
        self.db = db
        db.execute("pragma journal_mode=WAL")
        db.execute("pragma wal_autocheckpoint=0")
        db.executescript((HERE / "schema.sql").read_text())
        db.executescript("""
        CREATE TABLE node_client_traffics (node INTEGER, client INTEGER, up INTEGER, down INTEGER);
        CREATE TABLE daily_stats (day TEXT, traffic INTEGER);
        CREATE TABLE users (id INTEGER PRIMARY KEY, label TEXT);
        INSERT INTO users VALUES (1,'sample');
        INSERT INTO daily_stats VALUES ('2026-01-01',4294967300);
        INSERT INTO settings (key,value) VALUES ('panelGuid','fixture'),('panelGuid','fixture');
        """)
        defaults = dict(
            webPort="34020",
            subPort="34021",
            webBasePath="/panel/",
            subPath="/feed/",
            subJsonPath="/json/",
            subClashPath="/clash/",
            subClashURI="",
            subClashEnable="true",
            subEnable="true",
            subJsonEnable="true",
            subJsonAutoDetect="true",
            subTitle="Edited",
            subURI="https://panel.example/feed/",
            subJsonURI="https://panel.example/json/",
            webCertFile="/root/cert/panel.example/fullchain.pem",
            webKeyFile="/root/cert/panel.example/privkey.pem",
            subCertFile="/root/cert/panel.example/fullchain.pem",
            subKeyFile="/root/cert/panel.example/privkey.pem",
            webListen="127.0.0.1",
            subListen="127.0.0.1",
            subJsonDns='{"custom":true}',
            subJsonRules="[]",
            customField="пользовательская настройка",
        )
        db.executemany("INSERT INTO settings (key,value) VALUES (?,?)", defaults.items())
        for i in range(1, 5):
            remote = i <= 2
            kind = "tcp" if i % 2 else "xhttp"
            host = kind + ("-remote" if remote else "") + ".example"
            port = p.MODES[kind]
            stream = dict(
                network=kind,
                security="reality",
                realitySettings=dict(serverNames=[host, "spare.example"]),
                sockopt=dict(acceptProxyProtocol=True, custom=True),
                xhttpSettings=dict(host=host, path="/path"),
            )
            db.execute(
                "INSERT INTO inbounds (id,node_id,port,protocol,tag,remark,stream_settings,settings,enable,up,down) "
                "VALUES (?,?,?,?,?,?,?,?,?,?,?)",
                (
                    i,
                    7 if remote else None,
                    port,
                    "vless",
                    ("node-" if remote else "inbound-") + str(port),
                    "custom-" + str(i),
                    json.dumps(stream),
                    '{"clients":[]}',
                    i != 3,
                    10000000000 + i,
                    50000 + i,
                ),
            )
            db.execute(
                "INSERT INTO hosts(inbound_id,remark,address,port) VALUES (?,?,?,443)",
                (i, kind + "-reality", host),
            )
        db.execute(
            "INSERT INTO hosts(inbound_id,remark,address,port) VALUES (3,'other','independent.example',443)"
        )
        for i, (proto, stream) in enumerate(
            [
                ("trojan", '{"network":"tcp"}'),
                ("vmess", '{"network":"ws"}'),
                ("vmess", '{"network": "ws"}'),
                ("vless", '{"network":"xhttp","security":"tls"}'),
                ("hysteria", "{}"),
            ],
            start=5,
        ):
            db.execute(
                "INSERT INTO inbounds(id,port,tag,protocol,stream_settings,node_id) VALUES (?,?,?,?,?,?)",
                (i, 9000 + i, "unrelated-" + str(i), proto, stream, 7 if i == 6 else None),
            )
        for i in range(1, 101):
            email = f"user{i}@example.test"
            db.execute(
                "INSERT INTO clients(id,email,sub_id,enable,comment) VALUES (?,?,?,?,?)",
                (i, email, "sample" + str(i), i % 7 != 0, "тест"),
            )
            db.execute(
                "INSERT INTO client_traffics(inbound_id,email,up,down,total,reset_count) VALUES (5,?,?,?,0,3)",
                (email, 2**36 + i, i),
            )
            db.execute("INSERT INTO node_client_traffics VALUES (7,?,?,?)", (i, i * 11, i * 23))
            for inbound in (1, 2, 3, 4, 5, 6):
                if (i + inbound) % 4 == 0:
                    continue
                db.execute(
                    "INSERT INTO client_inbounds VALUES (?,?,?,?)",
                    (i, inbound, "" if i % 2 else "xtls-rprx-vision", i),
                )
        db.commit()

    def plan(self, **kwargs):
        return p.discover(self.db, **kwargs)

    def test_hot_update_preserves_all_rows_and_committed_wal(self):
        self.assertGreater(Path(str(self.src) + "-wal").stat().st_size, 0)
        plan = self.plan()
        self.assertFalse(plan["edit"])
        self.assertEqual(plan["ids"], {"tcp": 3, "xhttp": 4})
        self.assertFalse(plan["enabled"]["tcp"])
        self.assertEqual(plan["reality_domain"], "tcp.example")
        p.snapshot(self.src, self.copy)
        for _ in range(2):
            with p.connection(self.copy, True) as db:
                p.rename_domains(db, plan)
            with p.connection(self.copy) as db:
                p.compare(self.db, db)
                self.assertEqual(db.execute("SELECT COUNT(*) FROM client_inbounds").fetchone()[0], 450)
                self.assertEqual(
                    db.execute("SELECT SUM(up) FROM client_traffics").fetchone()[0], 100 * 2**36 + 5050
                )

    def test_guard_detects_every_lost_or_changed_record(self):
        p.snapshot(self.src, self.copy)
        for sql in (
            "DELETE FROM clients WHERE id=2",
            "DELETE FROM client_inbounds WHERE client_id=1",
            "UPDATE client_traffics SET up=0",
            "UPDATE inbounds SET down=0",
            "DELETE FROM daily_stats",
            "DELETE FROM node_client_traffics",
            "UPDATE clients SET enable=1",
            "UPDATE settings SET value='reset' WHERE key='subTitle'",
            "DELETE FROM settings WHERE id=1",
            "DELETE FROM hosts WHERE id=5",
            "DROP TABLE users",
            "INSERT INTO client_traffics (email) VALUES ('unwanted')",
        ):
            with self.subTest(sql=sql), contextlib.closing(sqlite3.connect(self.copy)) as db:
                db.execute("BEGIN")
                db.execute(sql)
                with self.assertRaises(ValueError):
                    p.compare(self.db, db)
                db.rollback()

    def test_explicit_renames_only_change_managed_fields(self):
        p.snapshot(self.src, self.copy)
        plan = self.plan(
            overrides=dict(
                domain="next.example", reality_domain="newtcp.example", xhttp_domain="newhttp.example"
            )
        )
        with p.connection(self.copy, True) as db:
            p.rename_domains(db, plan)
            self.assertEqual(p.settings(db)["subTitle"], "Edited")
            self.assertEqual(p.settings(db)["subURI"], "https://next.example/feed/")
            self.assertEqual(p.settings(db)["subClashURI"], "")
            self.assertEqual(
                db.execute("SELECT address FROM hosts WHERE id=5").fetchone()[0], "independent.example"
            )
            self.assertEqual(
                db.execute("SELECT address FROM hosts WHERE id=3").fetchone()[0], "newtcp.example"
            )
            for table in (
                "clients",
                "client_inbounds",
                "client_traffics",
                "daily_stats",
                "node_client_traffics",
                "inbounds WHERE id NOT IN (3,4)",
                "hosts WHERE inbound_id NOT IN (3,4)",
            ):
                query = "SELECT * FROM " + table
                self.assertEqual(p.fingerprint(db.execute(query)), p.fingerprint(self.db.execute(query)))
            for iid, new in ((3, "newtcp.example"), (4, "newhttp.example")):
                st = json.loads(
                    db.execute("SELECT stream_settings FROM inbounds WHERE id=?", (iid,)).fetchone()[0]
                )
                self.assertEqual(st["realitySettings"]["serverNames"], [new, "spare.example"])
                self.assertTrue(st["sockopt"]["custom"])
                if iid == 4:
                    self.assertEqual(st["xhttpSettings"]["host"], new)

    def test_explicit_empty_url_repair_is_idempotent(self):
        p.rename_domains(self.db, self.plan(repair=True))
        self.assertEqual(p.settings(self.db)["subClashURI"], "https://panel.example/clash/")
        self.assertFalse(self.plan(repair=True)["edit"])
        self.db.execute("UPDATE settings SET value='https://custom.example/' WHERE key='subClashURI'")
        self.assertFalse(self.plan(repair=True)["edit"])

    def test_ambiguity_and_missing_local_port_fail_without_changing_anything(self):
        self.db.execute("INSERT INTO inbounds(port,tag,protocol) VALUES (8444,'other','vmess')")
        with self.assertRaises(ValueError):
            self.plan()
        self.db.rollback()
        self.db.execute("UPDATE inbounds SET port=9999 WHERE id=3")
        with self.assertRaises(ValueError):
            self.plan()
        self.db.rollback()
        self.db.execute("INSERT INTO settings(key,value) VALUES('panelGuid','different')")
        with self.assertRaises(ValueError):
            self.plan()

    def test_rename_rolls_back_for_custom_host(self):
        self.db.execute("UPDATE hosts SET remark='renamed' WHERE id=4")
        self.db.commit()
        p.snapshot(self.src, self.copy)
        plan = self.plan(overrides=dict(domain="new.example", xhttp_domain="newhttp.example"))
        with self.assertRaises(ValueError), p.connection(self.copy, True) as db:
            p.rename_domains(db, plan)
        with p.connection(self.copy) as db:
            p.compare(self.db, db)

    def test_read_only_snapshot_excludes_uncommitted_writes(self):
        self.db.execute("DELETE FROM daily_stats")
        p.snapshot(self.src, self.copy)
        with p.connection(self.copy) as db:
            self.assertEqual(db.execute("SELECT COUNT(*) FROM daily_stats").fetchone()[0], 1)
        self.db.rollback()
        with self.assertRaises(ValueError):
            p.snapshot(self.src, self.copy)
