"""Backup/rollback of the installed tree. All inputs are local and root-owned."""

import argparse
import hashlib
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import time

sys.path.insert(0, str(Path(__file__).resolve().parent))
import preserve

STATE = Path("/var/lib/3x-ui-pro")
MANIFEST = STATE / "manifest.txt"
OWNERS = STATE / "managed.json"
HOOK = Path("/etc/letsencrypt/renewal-hooks/deploy/50-3x-ui-pro")
SYSCTL = Path("/etc/sysctl.d/90-3x-ui-pro.conf")
APP = Path("/usr/local/x-ui")
CONFIG = Path("/etc/x-ui")
SITES = Path("/etc/nginx/sites-available")
LINKS = Path("/etc/nginx/sites-enabled")
MAIN = Path("/etc/nginx/nginx.conf")
STREAM = Path("/etc/nginx/stream-enabled/stream.conf")
DIAG = Path("/var/www/diagnostics")
DIAG_UNIT = Path("/etc/systemd/system/mtr-backend.service")
PANEL_UNIT = Path("/etc/systemd/system/x-ui.service")
PROFILE = Path("/etc/profile.d/3x-ui-pro.sh")
SCREEN = Path("/usr/local/sbin/3x-ui-screen")
TEMPLATE = Path("/var/www/subpage/clash.yaml.tpl")
CLI = Path("/usr/bin/x-ui")
SERVICES = ["nginx", "x-ui", "mtr-backend", "certbot.timer"]
OLD_JOBS = {
    "@daily   x-ui restart > /dev/null 2>&1 && nginx -s reload",
    '@monthly certbot renew --non-interactive --pre-hook "systemctl stop nginx" --post-hook "systemctl start nginx" > /dev/null 2>&1',
}
INCLUDE = "stream { include /etc/nginx/stream-enabled/*.conf; }"
BINARIES = [APP, CLI, PANEL_UNIT]
FIXED = [
    STREAM,
    Path("/etc/nginx/snippets/includes.conf"),
    DIAG_UNIT,
    PROFILE,
    SCREEN,
    TEMPLATE,
    Path("/usr/local/lib/3x-ui-pro/verify.py"),
    Path(str(TEMPLATE) + ".dist"),
    HOOK,
    SYSCTL,
    Path("/usr/local/lib/3x-ui-pro/mtr-backend.py"),
    Path("/usr/local/lib/3x-ui-pro/dns.json"),
    Path("/usr/local/lib/3x-ui-pro/rules.json"),
    Path("/var/www/html/index.html"),
    Path("/var/www/site-tcp/index.html"),
    Path("/var/www/site-xhttp/index.html"),
    *(
        DIAG / n
        for n in (
            "index.html",
            "speedtest.js",
            "speedtest_worker.js",
            "testfiles/test-15k.bin",
            "testfiles/test-17k.bin",
            "testfiles/test-100m.bin",
            "testfiles/test-1g.bin",
        )
    ),
]


def run(*cmd, check=True, **opts):
    return subprocess.run([str(x) for x in cmd], check=check, capture_output=True, text=True, **opts)


def exists(path):
    return path.exists() or path.is_symlink()


def digest(path):
    if path.is_symlink():
        return "link:" + os.readlink(path)
    if not path.is_file():
        return None
    if path.parent == DIAG / "testfiles" and path.stat().st_blocks == 0:
        return "sparse-zero:" + str(path.stat().st_size)
    h = hashlib.sha256()
    with path.open("rb") as f:
        for chunk in iter(lambda: f.read(1024 * 1024), b""):
            h.update(chunk)
    return h.hexdigest()


def read_json(path):
    return json.loads(path.read_text(encoding="utf-8")) if path.is_file() else {}


def save(path, obj):
    tmp = path.with_name(path.name + ".new")
    tmp.write_text(json.dumps(obj, indent=2, sort_keys=True), encoding="utf-8")
    tmp.chmod(0o600)
    os.replace(tmp, path)


def vhosts(domains):
    return [d / n for n in [*domains, "00-maps.conf", "80.conf"] for d in (SITES, LINKS)]


def certlinks(domain):
    return [Path("/root/cert") / domain / name for name in ("fullchain.pem", "privkey.pem")]


def domains_from_manifest():
    result = set()
    for line in preserve.read(MANIFEST).splitlines():
        p = Path(line)
        if p.parent == SITES and p.name not in ("80.conf", "00-maps.conf"):
            preserve.hostname(p.name)
            result.add(p.name)
    return sorted(result)


def copy(src, dst):
    dst.parent.mkdir(parents=True, exist_ok=True)
    run("cp", "-a", "--reflink=auto", "--sparse=always", "--", src, dst)


def remove(p):
    if p.is_symlink() or p.is_file():
        p.unlink()
    elif p.is_dir():
        shutil.rmtree(p)


def backup_db(folder):
    target = folder / "etc-x-ui"
    target.mkdir(mode=0o700)
    for p in CONFIG.iterdir():
        if p.name not in ("x-ui.db", "x-ui.db-wal", "x-ui.db-shm", "x-ui.db-journal"):
            copy(p, target / p.name)
    preserve.snapshot(CONFIG / "x-ui.db", target / "x-ui.db")


def cron():
    r = run("crontab", "-l", check=False, env=dict(os.environ, LC_ALL="C"))
    if r.returncode and "no crontab for" not in r.stderr:
        raise ValueError("Cannot read root crontab")
    return None if r.returncode else r.stdout


def snapshot(folder, mode, domains):
    previous = domains_from_manifest()
    old = read_json(OWNERS)
    all_domains = sorted(set(previous + domains))
    paths = [*FIXED, *vhosts(all_domains), MAIN, STATE, *BINARIES]
    for name in all_domains:
        paths.extend(certlinks(name))
        paths.append(Path("/etc/letsencrypt/renewal") / (name + ".conf"))
    paths.append(CONFIG)
    state = dict(mode=mode, domains=domains, previous=previous, files={}, services={}, old=old)
    for svc in SERVICES:
        state["services"][svc] = [
            run("systemctl", "is-active", "--quiet", svc, check=False).returncode == 0,
            run("systemctl", "is-enabled", "--quiet", svc, check=False).returncode == 0,
        ]
    state["cron"] = cron() if shutil.which("crontab") else None
    state["ufw"] = (
        run("ufw", "status", check=False).stdout.startswith("Status: active")
        if shutil.which("ufw")
        else False
    )
    state["rules"] = []
    state["sysctl"] = {}
    for path in dict.fromkeys(paths):
        state["files"][str(path)] = exists(path)
        if not exists(path):
            continue
        if path == CONFIG:
            if (CONFIG / "x-ui.db").exists():
                backup_db(folder)
            else:
                copy(CONFIG, folder / "etc-x-ui")
        else:
            copy(path, folder / "files" / path.relative_to("/"))
    for name in ("preserve.py", "transaction.py"):
        copy(Path(__file__).parent / name, folder / name)
    save(folder / "state.json", state)


def restore(folder):
    meta = read_json(folder / "state.json")
    preserve.require(meta and meta["files"], "Missing recovery metadata")
    hot = meta["mode"] == "hot" or not (folder / "panel.changing").exists()
    if not hot:
        run("systemctl", "stop", "x-ui", check=False)
        preserve.require(
            run("systemctl", "is-active", "--quiet", "x-ui", check=False).returncode != 0,
            "x-ui still active, refusing to replace the database",
        )
        if (CONFIG / "x-ui.db").is_file() and not (folder / "interrupted.db").exists():
            try:
                preserve.snapshot(CONFIG / "x-ui.db", folder / "interrupted.db")
            except Exception:
                # A partially created DB may not have a full schema. Keep it for diagnosis.
                copy(CONFIG, folder / ("interrupted-" + str(time.time_ns())))
    run("systemctl", "stop", "mtr-backend", check=False)
    for svc, (_, enabled) in meta["services"].items():
        if not enabled and run("systemctl", "is-enabled", "--quiet", svc, check=False).returncode == 0:
            run("systemctl", "disable", svc)
    for name, had in meta["files"].items():
        dst = Path(name)
        if hot and (dst == CONFIG or dst in BINARIES):
            continue
        src = folder / "etc-x-ui" if dst == CONFIG else folder / "files" / dst.relative_to("/")
        if had:
            preserve.require(exists(src), "Incomplete rollback snapshot")
        if dst.parent == Path("/etc/letsencrypt/renewal") and not had:
            # Leave any newly issued certificate lineage intact.
            continue
        if had and (src.is_dir() and not src.is_symlink()):
            staged = dst.with_name(dst.name + ".recover-" + str(time.time_ns()))
            copy(src, staged)
            if exists(dst):
                old = dst.with_name(dst.name + ".failed-" + str(time.time_ns()))
                os.replace(dst, old)
                try:
                    os.replace(staged, dst)
                except BaseException:
                    os.replace(old, dst)
                    raise
                remove(old)
            else:
                os.replace(staged, dst)
        else:
            if dst.is_dir() and not dst.is_symlink() and dst not in (APP, CONFIG, STATE):
                raise ValueError("Unexpected directory instead of managed file")
            remove(dst)
            if had:
                copy(src, dst)
    if (folder / "cron.changed").exists():
        if meta["cron"] is None:
            run("crontab", "-r", check=False)
        else:
            run("crontab", "-", input=meta["cron"])
    for k, v in meta["sysctl"].items():
        run("sysctl", "-w", k + "=" + v, check=False)
    if (folder / "ufw.enabled").exists() and not meta["ufw"]:
        run("ufw", "--force", "disable")
    for rule in reversed(meta["rules"]):
        run("ufw", "--force", "delete", "allow", rule, check=False)
    run("systemctl", "daemon-reload")
    for svc, (active, enabled) in meta["services"].items():
        if svc == "x-ui" and hot:
            if active:
                run("systemctl", "start", svc)
            continue
        if run("systemctl", "is-enabled", "--quiet", svc, check=False).returncode == 0 and not enabled:
            run("systemctl", "disable", svc, check=False)
        if enabled:
            run("systemctl", "enable", svc)
        if active:
            run("systemctl", "reload-or-restart" if svc == "nginx" else "start", svc)
        elif run("systemctl", "is-active", "--quiet", svc, check=False).returncode == 0:
            run("systemctl", "stop", svc)
    (folder / "rolled-back").touch()


def clean_cron(folder):
    if not shutil.which("crontab"):
        return
    before = cron()
    if not before:
        return
    lines = [line for line in before.splitlines(keepends=True) if line.strip() not in OLD_JOBS]
    after = "".join(lines)
    if before != after:
        (folder / "cron.changed").touch()
        run("crontab", "-", input=after)


def record(folder):
    STATE.mkdir(mode=0o700, parents=True, exist_ok=True)
    state = read_json(folder / "state.json")
    old = state["old"]
    tracked = {}
    for p in [*FIXED, *vhosts(state["domains"]), *certlinks(state["domains"][0]), CLI, PANEL_UNIT]:
        if not exists(p):
            continue
        if p == TEMPLATE and (folder / "custom-clash").exists():
            continue
        if (
            p == Path("/var/www/html/index.html")
            and state["files"].get(str(p))
            and str(p) not in old.get("hashes", {})
        ):
            continue
        tracked[str(p)] = digest(p)
    save(
        OWNERS,
        dict(
            hashes=tracked,
            domains=state["domains"],
            firewall=old.get("firewall", []) + state["rules"],
            sysctl=old.get("sysctl", {}) or state["sysctl"],
            stream_added=old.get(
                "stream_added", INCLUDE not in preserve.read(folder / "files" / MAIN.relative_to("/"))
            ),
        ),
    )
    MANIFEST.write_text("".join(k + "\n" for k in sorted(tracked)), encoding="utf-8")
    (STATE / "uninstalled").unlink(missing_ok=True)


def remove_stale(folder):
    state = read_json(folder / "state.json")
    for name in set(state["previous"]) - set(state["domains"]):
        file = SITES / name
        link = LINKS / name
        if not file.is_file():
            continue
        expected = state["old"].get("hashes", {}).get(str(file))
        text = preserve.read(file)
        if expected:
            preserve.require(
                digest(file) == expected, "Edited old vhost. Resolve manually before changing domains."
            )
        else:
            preserve.require(
                f"server_name {name};" in text
                and ("include /etc/nginx/snippets/includes.conf;" in text or "root /var/www/site-" in text),
                "Unknown legacy vhost",
            )
        if exists(link):
            preserve.require(link.is_symlink() and link.resolve() == file.resolve(), "Unexpected site link")
            link.unlink()
        file.unlink()


def uninstall(folder, purge):
    state = read_json(folder / "state.json")
    old = state["old"]
    names = state["previous"]
    # Allowlist paths even when using a legacy manifest. Never pass its contents to rm.
    allowed = [*FIXED, *vhosts(names), CLI, PANEL_UNIT]
    for n in names:
        allowed.extend(certlinks(n))
    if not old:
        preserve.require(len(names) == 3 and MANIFEST.is_file(), "No recognized installation manifest")
    for svc in ("x-ui", "mtr-backend"):
        if run("systemctl", "is-active", "--quiet", svc, check=False).returncode == 0:
            run("systemctl", "stop", svc)
        run("systemctl", "disable", svc, check=False)
    for p in allowed:
        if not exists(p):
            continue
        expected = old.get("hashes", {}).get(str(p))
        if old:
            if not expected or expected != digest(p):
                print("Kept untracked or modified file:", p)
                continue
        elif p in (SYSCTL, HOOK, Path("/var/www/html/index.html")) or p.parent.parent == Path("/root/cert"):
            continue
        if p.is_file() or p.is_symlink():
            p.unlink()
    if old.get("stream_added", True) and MAIN.is_file() and not list(STREAM.parent.glob("*.conf")):
        MAIN.write_text("".join(l for l in MAIN.read_text().splitlines(True) if l.strip() != INCLUDE))
    clean_cron(folder)
    if purge:
        remove(CONFIG)
        remove(APP)
        remove(STATE)
    else:
        # Retain version metadata for a subsequent -update or an explicit purge.
        (STATE / "uninstalled").touch()
    run("systemctl", "daemon-reload")
    run("nginx", "-t")
    if state["services"]["nginx"][0]:
        run("systemctl", "reload", "nginx")
    print("Certificates and existing host firewall policy were not removed.")


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument(
        "op",
        choices=[
            "snapshot",
            "final-db",
            "restore",
            "cron",
            "record",
            "prune",
            "uninstall",
            "sysctl",
            "rule",
            "template-owned",
        ],
    )
    parser.add_argument("folder", type=Path)
    parser.add_argument("extra", nargs="*")
    args = parser.parse_args()
    folder = args.folder.resolve()
    preserve.require(
        folder.is_dir() and folder.stat().st_uid == 0 and not folder.stat().st_mode & 0o077,
        "A private root-owned snapshot directory is required",
    )
    if args.op == "snapshot":
        snapshot(folder, args.extra[0], args.extra[1:])
    elif args.op == "final-db":
        snap = folder / "etc-x-ui"
        if snap.exists():
            os.replace(snap, folder / "before-stop")
        backup_db(folder)
    elif args.op == "restore":
        restore(folder)
    elif args.op == "cron":
        clean_cron(folder)
    elif args.op == "record":
        record(folder)
    elif args.op == "template-owned":
        sys.exit(0 if digest(TEMPLATE) == read_json(OWNERS).get("hashes", {}).get(str(TEMPLATE)) else 1)
    elif args.op == "prune":
        remove_stale(folder)
    elif args.op == "uninstall":
        uninstall(folder, args.extra == ["y"])
    else:
        meta = read_json(folder / "state.json")
        if args.op == "sysctl":
            for k in args.extra:
                prev = run("sysctl", "-n", k, check=False)
                if prev.returncode == 0:
                    meta["sysctl"][k] = prev.stdout.strip()
        else:
            meta["rules"].append(args.extra[0])
        save(folder / "state.json", meta)


if __name__ == "__main__":
    try:
        main()
    except (OSError, ValueError, subprocess.CalledProcessError) as e:
        sys.exit(f"Installation state operation failed: {e}")
