# nutflix-dist

Signed APT and DNF repositories for Nutflix, served from `https://pkg.nutflix.xyz` by a host that holds
**no key and no write credential**. Two suites: **stable** (signed releases only, with SovTech's
git@sovtech.pro OpenPGP key) and **edge** (every main push, opt-in, with a separate edge-only key).
`test` is the staging suite, signed by a throwaway key.

## Layout

```
repo/build-apt          stateless apt tree from a directory of verified .deb files (apt-ftparchive)
repo/build-rpm          stateless dnf tree from a directory of verified .rpm files (createrepo_c)
repo/sign-hook          signs a tree with a signer command passed in, then verifies it against the pin
repo/signers/gpg-signer the reference signer (edge workflow, tests)
repo/make-bundle        metadata + pool-sources.json -> one tar
repo/in-container       build-rpm in a digest-pinned createrepo_c image (the laptop has no createrepo_c)
repo/lib/repotool.py    rpm header reader, version order, keep-N, bundle writer (stdlib only)
alpha/pkg-pull          the puller: verify, fetch, refuse rollback, swap (stdlib + gpgv only)
alpha/pkg-pull@.service, alpha/pkg-pull@.timer, alpha/pkg-pull.conf.example
distribute.sh           the stable fan-out, called at the end of a release kit's sign script (SKELETON)
channels/*.sh           snap, flathub, aur, brew, ghcr, nix: TODO stubs that exit 1
edge/edge-repo.yml      the edge GitHub Actions workflow (DRAFT, not under .github/ yet)
edge/sign-edge.sh       the edge signing step (refuses every suite but edge)
keys/                   pinned PUBLIC keys and fingerprints (see keys/README.md)
tests/run.sh            the tests; Kata guests only
```

What alpha serves, one self-contained tree per suite (`/srv/pkg/<suite>` is a symlink into
`/srv/pkg/.trees/`):

```
<suite>/dists/<suite>/{Release, InRelease, Release.gpg}
<suite>/dists/<suite>/main/binary-{amd64,arm64}/Packages{,.gz,.xz}
<suite>/pool/main/<package>/<package>_<version>_<arch>.deb
<suite>/rpm/<suite>/repodata/{repomd.xml, repomd.xml.asc, <sha256>-{primary,filelists,other}.xml.gz}
<suite>/rpm/<suite>/Packages/<name>/<name>-<version>-<release>.<arch>.rpm
```

Clients:

```
# /etc/apt/sources.list.d/nutflix.sources
Types: deb
URIs: https://pkg.nutflix.xyz/stable/
Suites: stable
Components: main
Signed-By: /usr/share/keyrings/nutflix-archive-keyring.pgp

# /etc/yum.repos.d/nutflix.repo
[nutflix]
name=Nutflix
baseurl=https://pkg.nutflix.xyz/stable/rpm/stable/
repo_gpgcheck=1
gpgcheck=0
gpgkey=file:///etc/pki/rpm-gpg/RPM-GPG-KEY-nutflix
```

Edge is the same with `edge` for `stable` and the edge keyring.

## Trust model

1. A release's one Nostr signature (the kind-30071 notice) covers every artifact. `distribute.sh`
   re-verifies every file against it (`nutflix-pear/scripts/release-verify.mjs --all`) before any of
   them enters a tree.
2. The tree's metadata is signed once per suite: `InRelease` + `Release.gpg` over `Release` (which
   lists the sha256 of every `Packages` index, which lists the sha256 of every `.deb`), and
   `repomd.xml.asc` over `repomd.xml` (which lists the sha256 of `primary.xml.gz`, which lists the
   sha256 of every `.rpm`).
3. **The rpms are not signed.** dnf/zypper trust them through the signed repomd
   (`repo_gpgcheck=1`, `gpgcheck=0`), so the rpm alpha serves is byte for byte the one in the notice,
   and no rpm signing happens on the laptop. The cost: a `.rpm` downloaded by hand carries no
   signature of its own (check it against the notice instead).
4. **alpha pulls; nobody pushes to alpha.** It verifies everything against keys pinned per suite
   and swaps only a tree that checks out completely. GitHub is only the transport.
5. **One key, one suite.** The stable and edge keys are pinned separately, and the puller refuses a
   configuration that lists one fingerprint or keyring under two suites. The edge workflow can reach
   only the edge key and refuses to sign anything but edge.
6. **No `Valid-Until`**, deliberately: it would need the stable key to re-sign on a schedule. So a
   compromised alpha (or GitHub) can withhold updates (freeze) but never forge or roll them back past
   what clients already have. The puller itself refuses a rollback.

## Building (stateless)

```
repo/build-apt --suite SUITE --date EPOCH --in DIR --out TREE [--keep 3]
repo/build-rpm --suite SUITE --date EPOCH --in DIR --out TREE [--keep 3]
```

`--in` holds every package the suite should offer: the previous tree's pool (verified with
`pkg-pull fetch`) plus the new release's verified files. Input file names do not matter; the
builders read name, version and architecture from the packages and keep the newest 3 per package +
architecture (`dpkg --compare-versions` order for debs, rpm's EVR order for rpms; `~` sorts first,
so `0.1.5~edge.…` < `0.1.5`). Same inputs + same `--date` = byte-identical tree (sorted indexes,
`gzip -n`, single-threaded xz, rpm mtimes pinned to the date, one createrepo_c worker). The tests
prove it by rebuilding from a reversed, renamed copy of the inputs.

Release fields: `Origin: Nutflix`, `Label: Nutflix`, `Suite` = `Codename` = the suite,
`Components: main`, `Architectures: amd64 arm64`, `Date` = `--date`, SHA256 only (no MD5/SHA1/SHA512),
no `Valid-Until`. repomd: sha256, gzip, no sqlite, `revision` = `--date`.

The package name `nfxd` is retired (the daemon is `nutflixd` since 0.2.0): both builders refuse
it, so no suite can ever publish it.

**Where createrepo_c runs:** tests run it in the Kata guest (Debian's `createrepo-c`). On the laptop,
`distribute.sh` runs `repo/in-container build-rpm`: podman, `--network=none`, the repo and input
read-only, in an image built from `repo/container/Containerfile` (Debian trixie-20261104-slim pinned
by digest, packages from snapshot.debian.org of the same day). The edge workflow installs Ubuntu's
`createrepo-c` on the runner.

## Sign-hook contract

```
repo/sign-hook --tree TREE --suite SUITE --keyring PINNED.pgp --fpr PRIMARY_FPR [--fpr …] -- SIGNER [ARG]...
```

sign-hook runs the signer three times as `SIGNER [ARG]... MODE`:

| MODE | stdin | stdout | written to |
|---|---|---|---|
| `clearsign` | `dists/<suite>/Release` | cleartext-signed message | `dists/<suite>/InRelease` |
| `detach` | `dists/<suite>/Release` | armored detached signature | `dists/<suite>/Release.gpg` |
| `detach` | `rpm/<suite>/repodata/repomd.xml` | armored detached signature | `repomd.xml.asc` |

The signer:
- gets the bytes to sign on stdin, and no file name, path or other argument from sign-hook;
- writes only the armored result to stdout, diagnostics to stderr, and exits 0;
- signs with a SHA-2 digest (SHA512 in gpg-signer). A SHA-1 or MD5 signature is refused;
- signs with the key whose primary fingerprint is `--fpr` (a signing subkey of it is fine).

After the three calls sign-hook runs `alpha/pkg-pull verify-tree` on the result: every signature by
a pinned primary fingerprint, InRelease's signed text identical to Release, every index and pool
hash. On any failure it deletes the three files and exits 1, so a wrong key (say, the edge key
handed to the stable path) never produces a signed tree.

Signers:
- **stable**: `broker/pkg-sign-stable-client` (TODO). The key broker passes the
  task no argv, so the client sends MODE as the first line of the broker's stdin, then the data.
- **edge**: `repo/signers/gpg-signer` with the edge key in a throwaway `GNUPGHOME` (`edge/sign-edge.sh`).
- **tests**: gpg-signer with keys made inside the Kata guest.

## Bundle format

One uncompressed tar per suite, published as a release asset of SovereignTechnology/nutflix-dist:

| suite | release tag | asset | URL |
|---|---|---|---|
| stable | `stable-repo` | `nutflix-dist-stable.tar` | `https://github.com/SovereignTechnology/nutflix-dist/releases/download/stable-repo/nutflix-dist-stable.tar` |
| edge | `edge-repo` | `nutflix-dist-edge.tar` | `…/releases/download/edge-repo/nutflix-dist-edge.tar` |

Members (regular files only, sorted, mtime = the Release Date, no directories needed):

```
dists/<suite>/{Release, InRelease, Release.gpg}
dists/<suite>/main/binary-{amd64,arm64}/Packages{,.gz,.xz}
rpm/<suite>/repodata/{repomd.xml, repomd.xml.asc, <sha256>-{primary,filelists,other}.xml.gz}
pool-sources.json
```

The pool is not in the bundle. `pool-sources.json` says where to download each pool file:

```json
{"format": 1, "suite": "stable", "date": 1795800000,
 "files": {"pool/main/nutflix/nutflix_0.1.5_amd64.deb":
             {"sha256": "…", "size": 123, "url": "https://github.com/SovereignTechnology/nutflix-pear/releases/download/desktop-v0.1.5/nutflix_0.1.5_amd64.deb"},
           "rpm/stable/Packages/nutflix/nutflix-0.1.5-1.x86_64.rpm": {…}}}
```

It is **not signed and not trusted**: its paths, sizes and sha256s must equal the signed metadata's
exactly, and its URLs only say where to look. Stable URLs point at the products' own release assets;
edge pool files live on the `edge-repo` release, named `<sha256>.deb|.rpm`.

## How alpha's puller decides

`pkg-pull pull <suite>` (as user `pkgpull`, from `pkg-pull@<suite>.timer`), in this order. Any
"refuse" exits 1 and leaves `/srv/pkg/<suite>` exactly as it was:

1. **Config.** The suite's keyring and fingerprints must be set; no fingerprint or keyring may
   appear under two suites (refuse to start).
2. **Fetch** the bundle from `bundle_url` (an allowed prefix, which ends in `/`, and after it a plain
   path: no `..`, `%`, `?` or `#`; redirects only to https on `redirect_hosts`; 256 MiB cap) into a
   staging directory on the same filesystem.
3. **Unpack** only expected names (the list above) as regular files, each once; anything else (a
   symlink, `../`, a pool file, a second copy) refuses. A truncated tar refuses.
4. **Signatures** with `gpgv` against the suite's pinned keyring: `Release.gpg` over `Release`,
   `InRelease` (whose signed text must equal `Release` byte for byte), `repomd.xml.asc` over
   `repomd.xml`. Every signature must be good (no BADSIG/ERRSIG/EXPKEYSIG/REVKEYSIG), made by a
   pinned **primary** fingerprint, with SHA-256/384/512. An `InRelease` whose first line is not
   exactly `-----BEGIN PGP SIGNED MESSAGE-----` refuses before `gpgv` sees it: `gpgv` writes out
   what a compressed message expands to before it checks the signature.
5. **Release fields**: Origin/Label Nutflix, Suite and Codename = the suite asked for, main,
   amd64 arm64, a well-formed Date not more than 10 minutes in the future.
6. **Indexes**: every file Release lists must exist with its size and sha256; `Packages.gz/.xz`
   must decompress to exactly `Packages` (apt reads the .xz). repomd's revision must equal the
   Release Date; every repodata file must match repomd's sha256. Nothing is read past 64 MiB, also
   after decompression, and XML with a DTD refuses. All pool files together may have a signed size
   of 16 GiB at most. The disk must have room for up to three such pools per suite: the new tree,
   the live one and the one before it.
7. **Rollback**: the Date must be newer than both the live tree's Release and the last Date the
   puller installed (`/var/lib/pkg-pull/<suite>.date`). Same Date and identical Release = up to
   date, exit 0, nothing changes. Same Date, different Release = refuse.
8. **pool-sources.json** must name exactly the signed pool, with the signed sizes and sha256s, at
   allowed URLs.
9. **Pool**: each file is hard-linked from the live tree when it still verifies, otherwise
   downloaded (capped at its signed size); every file's sha256 is checked against the signed value.
10. **Completeness**: the staged tree holds exactly the verified metadata and the signed pool.
11. **Swap**: `rename(2)` of a new symlink over `/srv/pkg/<suite>`, fsync, record the Date; keep the
    previous tree, delete older ones.

Other modes reuse the same checks: `verify-tree` (sign-hook), `check-bundle` (before upload) and
`fetch` (distribute.sh and the edge workflow start from the current verified tree).

## alpha

Install (on the serving host):

```
useradd --system --home-dir /nonexistent --shell /usr/sbin/nologin pkgpull
install -d -o pkgpull -g pkgpull -m 0755 /srv/pkg
install -D -m 0755 alpha/pkg-pull /usr/local/lib/pkg-pull/pkg-pull
install -D -m 0644 keys/stable.pgp /etc/pkg-pull/keys/stable.pgp     # and edge.pgp
install -m 0644 <filled-in pkg-pull.conf> /etc/pkg-pull/pkg-pull.conf
install -m 0644 alpha/pkg-pull@.service alpha/pkg-pull@.timer /etc/systemd/system/
systemctl daemon-reload
systemctl enable --now pkg-pull@stable.timer pkg-pull@edge.timer
systemctl list-timers 'pkg-pull@*'   # a real NEXT for each
```

Needs `python3` and `gpgv` only. Caddy serves `/srv/pkg` read-only (static, no listing outside
`dists/`, `pool/`, `rpm/`). The unit's `IPAddressDeny=` keeps downloads off private, CGNAT and
link-local ranges; loopback stays open for the DNS stub (check alpha's resolver first).

## distribute.sh (skeleton)

`distribute.sh <product> <version> <verified-dir>`, step 4 of a kit's sign script:
1. argument checks (product `nutflix-desktop` = SovereignTechnology/nutflix-pear, or `nfx` =
   SovereignTechnology/nutflix with packages `nutflixd` + `nutflix-package`; `X.Y.Z`; the directory
   holds `release-event.json`);
2. every artifact verified against the signed notice (`release-verify.mjs --all`), the notice's
   version must be `<version>`; only its `.deb`/`.rpm` files go on;
3. the current stable tree, verified with `pkg-pull fetch` against `keys/stable.pgp` (`BOOTSTRAP=1`
   for the very first one);
4. build-apt + build-rpm (in the container), sign-hook with the stable signer, make-bundle,
   `pkg-pull check-bundle`;
5. `gh release upload stable-repo … --clobber` (TODO: through the broker task `pkg-upload-github`);
6. the channels named in `CHANNELS` (default `repo` only); every other channel is a TODO stub
   that exits 1.

It refuses today because `keys/stable.{fpr,pgp}` and `broker/pkg-sign-stable-client` do not exist yet.

## Edge

`edge/edge-repo.yml` (a draft; it moves to `.github/workflows/` when the edge key exists). Three jobs:
`build` (read-only token: fetch + verify the current edge tree, download the product's edge
packages, build), `sign` (environment `edge`, a read-only token, the only job that sees
`EDGE_SIGNING_KEY`; `edge/sign-edge.sh` refuses any suite but edge, a tree that names another suite,
and a key that is not `keys/edge.fpr` or is the stable key), `publish` (`contents: write`, pool files
first, the bundle last). Every action is pinned by commit SHA.

## Tests

Kata only (they install packages and run apt and dnf as root):

```
kata-run --net --cwd ~/Projects/nutflix-dist -- bash tests/run.sh
```

Covers: version order, keep-3, Release fields, determinism, sign-hook (and its refusal of an
unpinned key), bundle reproducibility, the puller as an unprivileged user (first install, up to
date, upgrade, old-tree cleanup), apt install + `apt-get upgrade` from the pulled tree with
`Signed-By:`, puller refusals with the live tree unchanged (wrong key, edge key on stable, an edge
bundle as stable, older Date, same Date with other content, tampered Packages / Release, a foreign
InRelease, truncated bundles, `../` and extra members, a pool URL outside the prefixes, a pool file
with other bytes, a pool-sources sha256 that disagrees, a config pinning edge for stable), apt
itself refusing a wrong-key tree, the edge suite and sign-edge's refusals, repomd.xml.asc with gpgv,
dnf with `repo_gpgcheck=1` (when the guest can install dnf), systemd-analyze on the units, and
distribute.sh's argument checks and channel stubs.

## License

AGPL-3.0-or-later, like the Nutflix apps it ships (`LICENSE`).
