#!/usr/bin/env python3
"""Fast unit checks for alpha/pkg-pull helpers (no gpgv, no network)."""
import gzip, hashlib, importlib.machinery, importlib.util, lzma, os, sys, tempfile, time

path = sys.argv[1]
loader = importlib.machinery.SourceFileLoader("pkg_pull", path)
spec = importlib.util.spec_from_loader("pkg_pull", loader)
m = importlib.util.module_from_spec(spec)
loader.exec_module(m)
m.gpgv = lambda keyring, fprs, sig, data=None: open(sig, "rb").read() if sig.endswith("InRelease") else None
sha = lambda b: hashlib.sha256(b).hexdigest()


def evil_apt():
    m.MAX_META = 1000
    data = b"x" * 1001
    out = {}
    for ext, comp in ((".gz", gzip.compress(data)), (".xz", lzma.compress(data))):
        tmp = tempfile.mkdtemp(prefix="pkgpull-unit-")
        d = os.path.join(tmp, "dists", "stable")
        for a in ("amd64", "arm64"):
            os.makedirs(os.path.join(d, f"main/binary-{a}"))
        files = {f"main/binary-amd64/Packages": b"", f"main/binary-amd64/Packages{ext}": comp,
                 "main/binary-arm64/Packages": b""}
        lines = []
        for rel, b in files.items():
            open(os.path.join(d, rel), "wb").write(b)
            lines.append(f" {sha(b)} {len(b)} {rel}")
        date = time.strftime("%a, %d %b %Y %H:%M:%S UTC", time.gmtime())
        rel = ("Origin: Nutflix\nLabel: Nutflix\nSuite: stable\nCodename: stable\nComponents: main\n"
               f"Architectures: amd64 arm64\nDate: {date}\nSHA256:\n" + "\n".join(lines) + "\n").encode()
        open(os.path.join(d, "Release"), "wb").write(rel)
        open(os.path.join(d, "InRelease"), "wb").write(rel)
        open(os.path.join(d, "Release.gpg"), "wb").write(b"sig")
        try:
            m.verify_apt(tmp, "stable", "k", set(), m.Meta())
            out[ext] = "accepted"
        except m.Refused as e:
            out[ext] = str(e)
        assert "larger than 1000 bytes decompressed" in out[ext], (ext, out[ext])


def dtd():
    tmp = tempfile.mkdtemp(prefix="pkgpull-unit-")
    rd = os.path.join(tmp, "rpm/stable/repodata")
    os.makedirs(rd)
    open(os.path.join(rd, "repomd.xml"), "wb").write(
        b'<!DOCTYPE r [<!ENTITY x "1">]><repomd xmlns="http://linux.duke.edu/metadata/repo">'
        b"<revision>&x;</revision></repomd>")
    open(os.path.join(rd, "repomd.xml.asc"), "wb").write(b"sig")
    try:
        m.verify_rpm(tmp, "stable", "k", set(), m.Meta())
        raise AssertionError("DTD was accepted")
    except m.Refused as e:
        assert "DOCTYPE/ENTITY" in str(e), e


def urls():
    p = ["https://github.com/SovTech/nutflix/releases/download/"]
    base = "https://github.com/SovTech/nutflix/releases/download/v1/a.deb"
    for u, want in [
        (base, True),
        ("https://github.com.evil/SovTech/nutflix/releases/download/v1/a.deb", False),
        ("https://github.com/SovTech/nutflix/releases/download/%2e%2e/%2e%2e/etc/x", False),
        ("https://github.com/SovTech/nutflix/releases/download/%2e%2e%2f%2e%2e%2fx", False),
        ("https://github.com/SovTech/nutflix/releases/download/a..b.deb", True),
        (base + "#frag", False),
        (base.replace("https:", "http:"), False),
    ]:
        assert m.url_allowed(u, p) is want, (u, m.url_allowed(u, p), want)
    assert not m.url_allowed("https://github.com/SovTech/nutflix/releases/download-evil/x",
                             ["https://github.com/SovTech/nutflix/releases/download"])
    assert m.url_allowed("http://127.0.0.1:18081/assets/a.deb", ["http://127.0.0.1:18081/"])


evil_apt()
dtd()
urls()
print("pkg-pull unit: ok")
