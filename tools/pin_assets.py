#!/usr/bin/env python3
"""Regenerate release hashes. Run after modifying files in assets/."""

import hashlib
from pathlib import Path
import re
import sys

root = Path(__file__).resolve().parents[1]
src = root / "install.sh"


def sha(p):
    return hashlib.sha256(p.read_bytes()).hexdigest()


assets = sorted(
    p
    for p in (root / "assets").rglob("*")
    if p.is_file() and "__pycache__" not in p.parts and "fake-sites" not in p.parts
)
items = {p.relative_to(root).as_posix(): sha(p) for p in assets}
sites = {f"{i:02}": sha(root / f"assets/fake-sites/site-{i:02}/index.html") for i in range(1, 51)}
code = src.read_text(encoding="utf-8")
for k, vs in (("ASSET_SHA256", items), ("SITE_SHA256", sites)):
    value = "declare -A " + k + "=(\n" + "\n".join(f'    ["{n}"]="{v}"' for n, v in vs.items()) + "\n)"
    code, count = re.subn(r"declare -A " + k + r"=\(\n.*?\n\)", value, code, flags=re.S)
    if count != 1:
        raise SystemExit("Missing manifest " + k)
if "--check" in sys.argv:
    if code != src.read_text(encoding="utf-8"):
        raise SystemExit("Stale SHA-256 manifest")
else:
    src.write_bytes(code.encode("utf-8"))
print(f"Verified {len(items)} assets and {len(sites)} HTML templates.")
