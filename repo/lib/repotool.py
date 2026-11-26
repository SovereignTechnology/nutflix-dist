#!/usr/bin/env python3
"""Small helpers for the nutflix-dist builders. Python stdlib only.

  repotool.py rpm-info FILE              NAME<TAB>EPOCH:VERSION-RELEASE<TAB>ARCH of a binary rpm
  repotool.py keep deb|rpm N             stdin: KEY<TAB>VERSION<TAB>PATH lines; prints the PATHs
                                         of the newest N versions of each KEY
  repotool.py vercmp deb|rpm A B         prints -1, 0 or 1
  repotool.py bundle TREE SUITE URLS OUT the bundle tar (README "Bundle format"); URLS is a JSON
                                         object {sha256: url} that must name every pool file
"""
import calendar
import functools
import hashlib
import io
import json
import os
import re
import struct
import subprocess
import sys
import tarfile
import time

SUITES = ("stable", "edge", "test")
RPM_NAME = re.compile(r"[A-Za-z0-9][A-Za-z0-9._+-]{0,127}")
RPM_VER = re.compile(r"[A-Za-z0-9._+~^]{1,64}")
RPM_ARCHES = ("x86_64", "aarch64", "noarch")


def die(msg):
    sys.stderr.write(f"repotool: {msg}\n")
    sys.exit(1)


# ---- rpm headers -------------------------------------------------------------------------

def _rpm_header(f, pad):
    head = f.read(16)
    if len(head) != 16 or head[:4] != b"\x8e\xad\xe8\x01":
        raise ValueError("not an rpm header")
    nindex, hsize = struct.unpack(">II", head[8:16])
    if nindex > 65536 or hsize > (64 << 20):
        raise ValueError("rpm header too large")
    index = f.read(16 * nindex)
    store = f.read(hsize)
    if len(index) != 16 * nindex or len(store) != hsize:
        raise ValueError("truncated rpm header")
    if pad:  # the signature header is padded to 8 bytes
        f.read((8 - hsize % 8) % 8)
    tags = {}
    for i in range(nindex):
        tag, typ, off, cnt = struct.unpack(">IIII", index[16 * i:16 * i + 16])
        if off >= hsize:
            raise ValueError("rpm header entry out of range")
        tags[tag] = (typ, off, cnt)
    return tags, store


def rpm_info(path):
    """(name, epoch, version, release, arch) of a binary rpm, read from its main header."""
    with open(path, "rb") as f:
        lead = f.read(96)
        if len(lead) != 96 or lead[:4] != b"\xed\xab\xee\xdb":
            raise ValueError(f"{path} is not an rpm")
        if struct.unpack(">H", lead[6:8])[0] != 0:
            raise ValueError(f"{path} is a source rpm")
        _rpm_header(f, pad=True)
        tags, store = _rpm_header(f, pad=False)

    def string(tag):
        if tag not in tags or tags[tag][0] not in (6, 9):  # STRING, I18NSTRING
            raise ValueError(f"{path}: rpm tag {tag} missing")
        off = tags[tag][1]
        return store[off:store.index(b"\0", off)].decode("ascii")

    epoch = 0
    if 1003 in tags:
        typ, off, _ = tags[1003]
        if typ != 4:  # INT32
            raise ValueError(f"{path}: bad epoch tag")
        epoch = struct.unpack(">I", store[off:off + 4])[0]
    name, ver, rel, arch = string(1000), string(1001), string(1002), string(1022)
    if not RPM_NAME.fullmatch(name) or not RPM_VER.fullmatch(ver) or not RPM_VER.fullmatch(rel):
        raise ValueError(f"{path}: unexpected name or version {name!r} {ver!r} {rel!r}")
    if arch not in RPM_ARCHES:
        raise ValueError(f"{path}: architecture {arch!r} is not one of {RPM_ARCHES}")
    return name, epoch, ver, rel, arch


# ---- version order -----------------------------------------------------------------------

def rpmvercmp(a, b):
    """rpm's rpmvercmp(): segments of digits or letters; ~ sorts before anything, ^ after."""
    if a == b:
        return 0
    i = j = 0
    alnum = lambda c: c.isascii() and c.isalnum()  # noqa: E731
    while i < len(a) or j < len(b):
        while i < len(a) and not alnum(a[i]) and a[i] not in "~^":
            i += 1
        while j < len(b) and not alnum(b[j]) and b[j] not in "~^":
            j += 1
        ta, tb = i < len(a) and a[i] == "~", j < len(b) and b[j] == "~"
        if ta or tb:
            if not ta:
                return 1
            if not tb:
                return -1
            i, j = i + 1, j + 1
            continue
        ca, cb = i < len(a) and a[i] == "^", j < len(b) and b[j] == "^"
        if ca or cb:
            if i >= len(a):
                return -1
            if j >= len(b):
                return 1
            if not ca:
                return 1
            if not cb:
                return -1
            i, j = i + 1, j + 1
            continue
        if i >= len(a) or j >= len(b):
            break
        si, sj = i, j
        isnum = a[i].isdigit()
        test = (lambda c: c.isascii() and c.isdigit()) if isnum else (lambda c: c.isascii() and c.isalpha())
        while i < len(a) and test(a[i]):
            i += 1
        while j < len(b) and test(b[j]):
            j += 1
        s1, s2 = a[si:i], b[sj:j]
        if not s2:
            return 1 if isnum else -1
        if isnum:
            s1, s2 = s1.lstrip("0"), s2.lstrip("0")
            if len(s1) != len(s2):
                return 1 if len(s1) > len(s2) else -1
        if s1 != s2:
            return 1 if s1 > s2 else -1
    if i >= len(a) and j >= len(b):
        return 0
    return -1 if i >= len(a) else 1


def evrcmp(a, b):
    """Compare EPOCH:VERSION-RELEASE strings the way rpm does."""
    def split(evr):
        e, _, vr = evr.partition(":")
        v, _, r = vr.rpartition("-")
        return int(e), v, r
    (ea, va, ra), (eb, vb, rb) = split(a), split(b)
    if ea != eb:
        return 1 if ea > eb else -1
    return rpmvercmp(va, vb) or rpmvercmp(ra, rb)


def debvercmp(a, b):
    for op, res in (("lt", -1), ("gt", 1)):
        if subprocess.run(["dpkg", "--compare-versions", a, op, b]).returncode == 0:
            return res
    return 0


def keep(flavour, n, lines):
    cmp = {"deb": debvercmp, "rpm": evrcmp}[flavour]
    groups = {}
    for line in lines:
        if not line.strip():
            continue
        key, ver, path = line.rstrip("\n").split("\t")
        groups.setdefault(key, []).append((ver, path))
    out = []
    for key in sorted(groups):
        vers = groups[key]
        seen = {}
        for ver, path in vers:
            if ver in seen:
                die(f"{key} {ver} is given twice ({seen[ver]} and {path})")
            seen[ver] = path
        vers.sort(key=functools.cmp_to_key(lambda x, y: cmp(x[0], y[0])))
        out += [path for _, path in vers[-n:]]
    return out


# ---- the bundle --------------------------------------------------------------------------

def sha256_file(path):
    h = hashlib.sha256()
    with open(path, "rb") as f:
        for chunk in iter(lambda: f.read(1 << 20), b""):
            h.update(chunk)
    return h.hexdigest()


def release_epoch(tree, suite):
    with open(os.path.join(tree, "dists", suite, "Release"), encoding="utf-8") as f:
        for line in f:
            if line.startswith("Date: "):
                # Python never sets LC_TIME from the environment, so %a and %b are English.
                return calendar.timegm(time.strptime(line[6:].strip(), "%a, %d %b %Y %H:%M:%S UTC"))
    die("the Release file has no Date")


def walk_files(top):
    for dirpath, dirnames, filenames in os.walk(top):
        dirnames.sort()
        for name in sorted(filenames):
            p = os.path.join(dirpath, name)
            if os.path.islink(p) or not os.path.isfile(p):
                die(f"{p} is not a regular file")
            yield p


def bundle(tree, suite, urls_path, out):
    if suite not in SUITES:
        die(f"unknown suite {suite!r}")
    with open(urls_path, encoding="utf-8") as f:
        urls = json.load(f)
    epoch = release_epoch(tree, suite)
    meta, pool = [], {}
    for top in (f"dists/{suite}", f"rpm/{suite}/repodata"):
        meta += [os.path.relpath(p, tree) for p in walk_files(os.path.join(tree, top))]
    for top, ext in (("pool", ".deb"), (f"rpm/{suite}/Packages", ".rpm")):
        if not os.path.isdir(os.path.join(tree, top)):
            continue
        for p in walk_files(os.path.join(tree, top)):
            rel = os.path.relpath(p, tree)
            if not rel.endswith(ext):
                die(f"{rel} is not a {ext} file")
            sha = sha256_file(p)
            if sha not in urls:
                die(f"no download URL for {rel} (sha256 {sha})")
            pool[rel] = {"sha256": sha, "size": os.path.getsize(p), "url": urls[sha]}
    sources = json.dumps({"format": 1, "suite": suite, "date": epoch, "files": pool},
                         indent=1, sort_keys=True).encode() + b"\n"
    members = sorted([(m, None) for m in meta] + [("pool-sources.json", sources)])
    tmp = out + ".tmp"
    with tarfile.open(tmp, "w", format=tarfile.USTAR_FORMAT) as tf:
        for name, data in members:
            if data is None:
                with open(os.path.join(tree, name), "rb") as f:
                    data = f.read()
            ti = tarfile.TarInfo(name)
            ti.size, ti.mtime, ti.mode, ti.type = len(data), epoch, 0o644, tarfile.REGTYPE
            ti.uid = ti.gid = 0
            ti.uname = ti.gname = "root"
            tf.addfile(ti, io.BytesIO(data))
    os.replace(tmp, out)
    print(f"bundle: {out} ({len(meta)} metadata files, {len(pool)} pool files)")


def main(argv):
    if not argv:
        die(__doc__.strip())
    cmd, args = argv[0], argv[1:]
    try:
        if cmd == "rpm-info" and len(args) == 1:
            name, epoch, ver, rel, arch = rpm_info(args[0])
            print(f"{name}\t{epoch}:{ver}-{rel}\t{arch}")
        elif cmd == "keep" and len(args) == 2 and args[0] in ("deb", "rpm") and args[1].isdigit():
            for p in keep(args[0], int(args[1]), sys.stdin):
                print(p)
        elif cmd == "vercmp" and len(args) == 3 and args[0] in ("deb", "rpm"):
            print({"deb": debvercmp, "rpm": rpmvercmp}[args[0]](args[1], args[2]))
        elif cmd == "bundle" and len(args) == 4:
            bundle(*args)
        else:
            die(__doc__.strip())
    except (OSError, ValueError, KeyError, json.JSONDecodeError) as e:
        die(str(e))


if __name__ == "__main__":
    main(sys.argv[1:])
