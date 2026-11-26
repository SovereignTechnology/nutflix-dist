#!/usr/bin/env python3
"""Test helpers for tests/run.sh (Kata guest only).

  helpers.py publish-pool TREE SUITE ASSETS URLBASE URLS.json
      copy the tree's pool files to ASSETS/<sha256>.<ext> and write {sha256: URLBASE/<sha256>.<ext>}
  helpers.py replace BUNDLE OUT NAME FILE      OUT = BUNDLE with member NAME's bytes from FILE
  helpers.py append BUNDLE OUT NAME TEXT       OUT = BUNDLE with TEXT appended to member NAME
  helpers.py add BUNDLE OUT NAME TEXT          OUT = BUNDLE plus a member NAME (any name, e.g. ../x)
  helpers.py set-url BUNDLE OUT URL            OUT = BUNDLE whose pool-sources.json points one file at URL
  helpers.py set-sha BUNDLE OUT SHA            OUT = BUNDLE whose pool-sources.json gives one file SHA
  helpers.py member BUNDLE NAME                print a member's bytes
"""
import hashlib
import io
import json
import os
import shutil
import sys
import tarfile


def members(path):
    with tarfile.open(path, "r:") as tf:
        return [(m, tf.extractfile(m).read()) for m in tf.getmembers()]


def write(out, items):
    with tarfile.open(out, "w", format=tarfile.USTAR_FORMAT) as tf:
        for m, data in items:
            ti = tarfile.TarInfo(m.name if hasattr(m, "name") else m)
            ti.size, ti.mode, ti.mtime = len(data), 0o644, 1700000000
            tf.addfile(ti, io.BytesIO(data))


def edit(path, out, name, fn):
    items = members(path)
    found = False
    for i, (m, data) in enumerate(items):
        if m.name == name:
            items[i] = (m, fn(data))
            found = True
    if not found:
        sys.exit(f"helpers: no member {name}")
    write(out, items)


def first_pool(data, key, value):
    src = json.loads(data)
    path = sorted(src["files"])[0]
    src["files"][path][key] = value
    return json.dumps(src).encode()


def main(a):
    cmd = a[0]
    if cmd == "publish-pool":
        tree, suite, assets, base, out = a[1:]
        os.makedirs(assets, exist_ok=True)
        urls = {}
        for top in ("pool", f"rpm/{suite}/Packages"):
            for dirpath, _, files in os.walk(os.path.join(tree, top)):
                for f in files:
                    p = os.path.join(dirpath, f)
                    sha = hashlib.sha256(open(p, "rb").read()).hexdigest()
                    name = f"{sha}.{f.rsplit('.', 1)[1]}"
                    if not os.path.exists(os.path.join(assets, name)):
                        shutil.copyfile(p, os.path.join(assets, name))
                    urls[sha] = f"{base}/{name}"
        json.dump(urls, open(out, "w"), indent=1)
    elif cmd == "replace":
        edit(a[1], a[2], a[3], lambda _: open(a[4], "rb").read())
    elif cmd == "append":
        edit(a[1], a[2], a[3], lambda d: d + a[4].encode())
    elif cmd == "add":
        items = members(a[1])
        items.append((a[3], a[4].encode()))
        write(a[2], items)
    elif cmd == "set-url":
        edit(a[1], a[2], "pool-sources.json", lambda d: first_pool(d, "url", a[3]))
    elif cmd == "set-sha":
        edit(a[1], a[2], "pool-sources.json", lambda d: first_pool(d, "sha256", a[3]))
    elif cmd == "member":
        for m, data in members(a[1]):
            if m.name == a[2]:
                sys.stdout.buffer.write(data)
    else:
        sys.exit(__doc__)


if __name__ == "__main__":
    main(sys.argv[1:])
