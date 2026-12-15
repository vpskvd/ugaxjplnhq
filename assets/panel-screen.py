#!/usr/bin/python3 -I
"""Root's interactive 3x-ui summary. Never change panel credentials."""

import getpass
import os
import sqlite3
import subprocess
import sys
import tempfile
from pathlib import Path
from urllib.parse import urlsplit

import bcrypt


DATABASE = Path("/etc/x-ui/x-ui.db")
SECRET = Path("/var/lib/3x-ui-pro/private/panel.cred")
CREDS = "/usr/bin/systemd-creds"


def account():
    db = sqlite3.connect(DATABASE.as_uri() + "?mode=ro", uri=True, timeout=1)
    try:
        settings = dict(db.execute("SELECT key, value FROM settings WHERE key IN ('subURI', 'webBasePath')"))
        user = db.execute("SELECT username, password FROM users ORDER BY id LIMIT 1").fetchone()
    finally:
        db.close()
    host = urlsplit(settings["subURI"]).hostname
    path = settings["webBasePath"].strip("/")
    if not host or not path or not user or not all(v.isprintable() for v in (host, path, user[0])):
        raise ValueError("Invalid panel settings")
    return f"https://{host}/{path}/", user[0], user[1].encode()


def crypt(action, data):
    option = "--with-key=host" if action == "encrypt" else "--newline=no"
    return subprocess.run(
        [CREDS, "--name=3x-ui-panel", option, action, "-", "-"],
        input=data, capture_output=True, check=True, timeout=5,
    ).stdout


def valid(password, digest):
    return bool(password and password.isprintable() and len(password.encode()) <= 72
                and bcrypt.checkpw(password.encode(), digest))


def saved_password(digest):
    try:
        password = crypt("decrypt", SECRET.read_bytes()).decode()
        if valid(password, digest):
            return password
    except (OSError, ValueError, subprocess.SubprocessError):
        pass
    return None


def remember(password, digest):
    if not valid(password, digest):
        return False
    encrypted = crypt("encrypt", password.encode())
    if not encrypted or crypt("decrypt", encrypted) != password.encode():
        raise ValueError("Credential verification failed")
    SECRET.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
    SECRET.parent.chmod(0o700)
    tmp = tempfile.NamedTemporaryFile(dir=SECRET.parent, delete=False)
    try:
        with tmp:
            tmp.write(encrypted)
        os.replace(tmp.name, SECRET)
    finally:
        Path(tmp.name).unlink(missing_ok=True)
    return True


def display(url, username, password):
    if not sys.stdout.isatty():
        return
    print(f"X-UI Panel:   {url}")
    print(f"Username:     {username}")
    print(f"Password:     {password or '[not saved]'}")
    print(f"Diagnostics:  {url}diag")
    print("Please save this screen!")


def main():
    if os.geteuid() != 0:
        return 1
    mode = sys.argv[1:]
    if not mode and not (sys.stdin.isatty() and sys.stdout.isatty()):
        return 0
    url, username, digest = account()
    if mode == ["--store"]:
        # Fresh install. Read only from the installer's private pipe.
        return 0 if remember(sys.stdin.buffer.read(73).decode(), digest) else 1
    if mode not in ([], ["--remember"], ["--setup"]):
        return 1
    password = saved_password(digest)
    if not mode:
        display(url, username, password)
        return 0
    if mode == ["--setup"] and password:
        return 0
    if not (sys.stdin.isatty() and sys.stderr.isatty()):
        return 0 if mode == ["--setup"] else 1
    while True:
        candidate = getpass.getpass("Current 3x-ui password for the root login screen (Enter to skip): ")
        if not candidate:
            return 0
        if remember(candidate, digest):
            return 0
        print("Password does not match the panel account.", file=sys.stderr)


if __name__ == "__main__":
    try:
        sys.exit(main())
    except (OSError, KeyError, ValueError, sqlite3.Error, subprocess.SubprocessError, EOFError):
        sys.exit("Unable to load or save the 3x-ui login screen.")
