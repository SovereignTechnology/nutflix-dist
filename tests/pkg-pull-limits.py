#!/usr/bin/env python3
"""What pkg-pull refuses in metadata that is correctly signed: files that expand past the cap, XML
with a DTD, and pool URLs that are not a plain path under a prefix. No network, gpgv or root:

  python3 -I tests/pkg-pull-limits.py
"""
import gzip
import hashlib
import importlib.machinery
import importlib.util
import lzma
import os
import resource
import tempfile
import time
import unittest

PKG_PULL = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "alpha", "pkg-pull")
loader = importlib.machinery.SourceFileLoader("pkg_pull", PKG_PULL)
pp = importlib.util.module_from_spec(importlib.util.spec_from_loader("pkg_pull", loader))
loader.exec_module(pp)

REPO_NS = "http://linux.duke.edu/metadata/repo"
# Nine levels of ten: a few hundred bytes that stand for a billion.
ENTITIES = "".join(f'<!ENTITY {b} "{f"&{a};" * 10}">' for a, b in zip("abcdefghi", "bcdefghij"))
BOMB = f'<!DOCTYPE r [<!ENTITY a "x">{ENTITIES}]><repomd xmlns="{REPO_NS}"><revision>&j;</revision></repomd>'


def signed_text(keyring, fprs, sig, data=None):
    """Stands in for gpgv: every signature is good."""
    if data is None:
        with open(sig, "rb") as f:
            return f.read()
    return None


class Limits(unittest.TestCase):
    def setUp(self):
        gpgv, pp.gpgv = pp.gpgv, signed_text
        self.addCleanup(setattr, pp, "gpgv", gpgv)
        tmp = tempfile.TemporaryDirectory(prefix="pkg-pull-limits-")
        self.addCleanup(tmp.cleanup)
        self.tree = tmp.name

    def put(self, name, data):
        path = os.path.join(self.tree, name)
        os.makedirs(os.path.dirname(path), exist_ok=True)
        with open(path, "wb") as f:
            f.write(data)

    def verify_apt(self, extra):
        """A tree whose Release lists empty Packages files and `extra` ({name: bytes})."""
        files = {f"main/binary-{a}/Packages": b"" for a in pp.ARCHES} | extra
        lines = "".join(f"\n {hashlib.sha256(d).hexdigest()} {len(d)} {n}" for n, d in files.items())
        date = time.strftime("%a, %d %b %Y %H:%M:%S UTC", time.gmtime())
        release = ("Origin: Nutflix\nLabel: Nutflix\nSuite: stable\nCodename: stable\nComponents: main\n"
                   f"Architectures: {' '.join(pp.ARCHES)}\nDate: {date}\nSHA256:{lines}\n").encode()
        for name, data in files.items() | {("Release", release), ("InRelease", release), ("Release.gpg", b"")}:
            self.put(f"dists/stable/{name}", data)
        pp.verify_apt(self.tree, "stable", "keyring", set(), pp.Meta())

    def test_an_index_that_expands_past_the_cap_is_never_held(self):
        self.verify_apt({f"main/binary-amd64/Packages{ext}": pack(b"") for ext, pack in
                         ((".gz", gzip.compress), (".xz", lzma.compress))})
        zeros = bytes(1 << 20)
        for ext, opener in ((".gz", gzip.open), (".xz", lzma.open)):
            path = os.path.join(self.tree, "bomb")
            with opener(path, "wb") as f:
                for _ in range(512):
                    f.write(zeros)
            with open(path, "rb") as f:
                bomb = f.read()
            # 512 MiB of zeros. Reading them all would need more memory than this process may have.
            soft, hard = resource.getrlimit(resource.RLIMIT_AS)
            resource.setrlimit(resource.RLIMIT_AS, (320 << 20, hard))
            try:
                with self.subTest(ext), self.assertRaisesRegex(pp.Refused, "larger than"):
                    self.verify_apt({f"main/binary-amd64/Packages{ext}": bomb})
            finally:
                resource.setrlimit(resource.RLIMIT_AS, (soft, hard))

    def test_xml_with_a_dtd_is_refused_in_any_encoding(self):
        self.put("rpm/stable/repodata/repomd.xml.asc", b"")
        for encoding in ("utf-8", "utf-16", "utf-16-le"):
            self.put("rpm/stable/repodata/repomd.xml", BOMB.encode(encoding))
            with self.subTest(encoding), self.assertRaisesRegex(pp.Refused, "DTD"):
                pp.verify_rpm(self.tree, "stable", "keyring", set(), pp.Meta())

    def test_primary_xml_with_a_dtd_is_refused(self):
        primary = gzip.compress(b"<!DOCTYPE metadata><metadata/>")
        sha = hashlib.sha256(primary).hexdigest()
        href = f"repodata/{sha}-primary.xml.gz"
        self.put(f"rpm/stable/{href}", primary)
        self.put("rpm/stable/repodata/repomd.xml.asc", b"")
        self.put("rpm/stable/repodata/repomd.xml", (
            f'<repomd xmlns="{REPO_NS}"><revision>7</revision><data type="primary"><location href="{href}"/>'
            f'<checksum type="sha256">{sha}</checksum><size>{len(primary)}</size></data></repomd>').encode())
        meta = pp.Meta()
        meta.date = 7
        with self.assertRaisesRegex(pp.Refused, "DTD"):
            pp.verify_rpm(self.tree, "stable", "keyring", set(), meta)

    def test_a_pool_url_is_a_plain_path_under_a_prefix(self):
        prefix = "https://github.com/SovereignTechnology/nutflix/releases/download/"
        for rest in ("v0.1.5/nutflix_0.1.5_amd64.deb", "nutflixd-v0.2.0/nutflixd-0.2.0-1.x86_64.rpm",
                     "edge-pool/nutflix_0.1.7~edge.20261126T1800Z.abc1234_amd64.deb", "v1/a+b.deb"):
            self.assertTrue(pp.url_allowed(prefix + rest, [prefix]), rest)
        for rest in ("", "/x", "../x", "a/../../x", "%2e%2e/%2e%2e/x", "a/%2E%2E%2fx", "a/./x", "a//x", "a/",
                     "a?x=1", "a#x", "a\\..\\x", "a b", "a\n", "a/.x"):
            self.assertFalse(pp.url_allowed(prefix + rest, [prefix]), rest)
        for url in ("http" + prefix[5:] + "a", "https://github.com.evil.test/a", "https://user@github.com/a"):
            self.assertFalse(pp.url_allowed(url, [prefix]), url)

    def test_a_prefix_ends_at_a_slash(self):
        # Without one, it would also stand for every longer host or directory name.
        self.assertFalse(pp.url_allowed("https://github.community/a", ["https://github.com"]))
        self.assertFalse(pp.url_allowed("https://github.com/nutflix2/a", ["https://github.com/nutflix"]))


if __name__ == "__main__":
    unittest.main()
