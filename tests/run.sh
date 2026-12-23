#!/bin/bash
# tests/run.sh: the nutflix-dist tests. Kata guest ONLY: it installs packages, adds a user and runs
# apt and dnf as root. Never on a laptop.
#
#   kata-run --net --cwd ~/Projects/nutflix-dist -- bash tests/run.sh
#
# Throwaway keys are made here and die with the guest. Ends with one SUMMARY line.
set -uo pipefail
ROOT=$(cd "$(dirname "$0")/.." && pwd)
if [ "$(id -u)" != 0 ] || { [ -z "${CI_PROJECT_DIR:-}" ] && [ "${NUTFLIX_DIST_TEST_GUEST:-}" != 1 ]; }; then
    echo "tests/run.sh: run it as root in a throwaway Kata guest (kata-run), never on a laptop" >&2
    exit 2
fi
export LC_ALL=C TZ=UTC DEBIAN_FRONTEND=noninteractive
T=$(mktemp -d /tmp/nutflix-dist-test.XXXXXX)
chmod 0755 "$T"
K=$T/keys
P1=18081 P2=18082 P3=18083
PASS=0 FAIL=0 SKIP=0
PIDS=()
trap 'for p in "${PIDS[@]}"; do kill "$p" 2> /dev/null; done' EXIT

ok() { PASS=$((PASS + 1)); echo "PASS: $*"; }
bad() { FAIL=$((FAIL + 1)); echo "FAIL: $*"; }
skip() { SKIP=$((SKIP + 1)); echo "SKIP: $*"; }
showlog() { sed 's/^/    | /' "$T/last.log" | tail -n "${1:-15}"; }
# check NAME CMD...: the command must succeed. Its output lands in $T/last.log only afterwards,
# so a check may grep the previous command's last.log.
check() {
    local name=$1 rc=0; shift
    "$@" > "$T/cur.log" 2>&1 || rc=1
    mv "$T/cur.log" "$T/last.log"
    if [ "$rc" = 0 ]; then ok "$name"; else bad "$name"; showlog; fi
}
# refused NAME CMD...: the command must fail.
refused() {
    local name=$1 rc=0; shift
    "$@" > "$T/cur.log" 2>&1 || rc=1
    mv "$T/cur.log" "$T/last.log"
    if [ "$rc" = 0 ]; then bad "$name (it was accepted)"; showlog; else ok "$name"; showlog 2; fi
}
section() { printf '\n== %s\n' "$*"; }

# ---- setup ---------------------------------------------------------------------------------
section "setup"
apt-get update -qq > "$T/apt.log" 2>&1
if ! apt-get install -y -qq --no-install-recommends apt-utils dpkg-dev gnupg gpgv xz-utils createrepo-c rpm \
    python3 curl ca-certificates passwd util-linux > "$T/apt.log" 2>&1; then
    echo "setup failed:"; tail -20 "$T/apt.log"; exit 1
fi
HAVE_DNF=0
apt-get install -y -qq --no-install-recommends dnf > "$T/dnf-install.log" 2>&1 && HAVE_DNF=1
HAVE_SYSTEMD=0
apt-get install -y -qq --no-install-recommends systemd > "$T/systemd-install.log" 2>&1 && HAVE_SYSTEMD=1
. /etc/os-release
echo "guest: $PRETTY_NAME, $(dpkg --print-architecture), python $(python3 -V 2>&1 | cut -d' ' -f2)," \
    "apt $(dpkg-query -W -f '${Version}' apt), gpgv $(dpkg-query -W -f '${Version}' gpgv)," \
    "createrepo-c $(dpkg-query -W -f '${Version}' createrepo-c), dnf=$HAVE_DNF systemd=$HAVE_SYSTEMD"
# From here on apt sees only the repos under test.
rm -f /etc/apt/sources.list /etc/apt/sources.list.d/*

export GNUPGHOME=$T/gnupg
mkdir -m 0700 "$GNUPGHOME" "$K"
gpg --batch --quiet --passphrase '' --quick-gen-key 'Nutflix stable TEST <stable@test.invalid>' rsa3072 cert 1y
gpg --batch --quiet --passphrase '' --quick-gen-key 'Nutflix edge TEST <edge@test.invalid>' ed25519 sign 1y
gpg --batch --quiet --passphrase '' --quick-gen-key 'Nutflix wrong TEST <wrong@test.invalid>' rsa3072 sign 1y
fpr_of() {
    local l
    l=$(gpg --batch --with-colons --list-keys "$1@test.invalid")
    awk -F: '$1 == "fpr" {print $10; exit}' <<< "$l"
}
S_FPR=$(fpr_of stable) E_FPR=$(fpr_of edge) W_FPR=$(fpr_of wrong)
# stable signs with a subkey, like a real key: the pin is the PRIMARY fingerprint
gpg --batch --quiet --passphrase '' --quick-add-key "$S_FPR" rsa3072 sign 1y
for who in stable edge wrong; do
    gpg --batch --export "$(fpr_of $who)" > "$K/$who.pgp"
    gpg --batch --armor --export "$(fpr_of $who)" > "$K/$who.asc"
done
declare -A FPR=([stable]=$S_FPR [edge]=$E_FPR [wrong]=$W_FPR)
echo "keys: stable $S_FPR (signing subkey), edge $E_FPR, wrong $W_FPR"

mkdeb() { # name version arch outdir
    local d=$T/src/deb/$1-$2-$3
    mkdir -p "$d/DEBIAN" "$d/usr/share/$1" "$4"
    printf '%s\n' "$2" > "$d/usr/share/$1/VERSION"
    printf '%s\n' "Package: $1" "Version: $2" "Architecture: $3" "Maintainer: SovTech <git@sovtech.pro>" \
        "Section: video" "Priority: optional" "Description: Nutflix test package $1" \
        " A dummy package for the nutflix-dist tests." > "$d/DEBIAN/control"
    SOURCE_DATE_EPOCH=1700000000 dpkg-deb --root-owner-group -Zxz --build "$d" "$4/${1}_${2}_$3.deb" > /dev/null
}
mkrpm() { # name version arch outdir
    local top=$T/src/rpm
    mkdir -p "$top/SPECS" "$4"
    printf '%s\n' 'Name: %{pkgname}' 'Version: %{pkgver}' 'Release: 1' 'Summary: Nutflix test package' \
        'License: MIT' '%description' 'A dummy package for the nutflix-dist tests.' '%install' \
        'mkdir -p %{buildroot}/usr/share/%{name}' 'echo %{version} > %{buildroot}/usr/share/%{name}/VERSION' \
        '%files' '/usr/share/%{name}/VERSION' > "$top/SPECS/t.spec"
    rpmbuild --quiet -bb --target "$3" --nodeps --define "_topdir $top" --define "pkgname $1" \
        --define "pkgver $2" --define 'debug_package %{nil}' --define '__os_install_post %{nil}' \
        --define '_build_id_links none' "$top/SPECS/t.spec" > "$T/rpmbuild.log" 2>&1 || return 1
    cp "$top/RPMS/$3/$1-$2-1.$3.rpm" "$4/"
}

IN1=$T/in1
for v in 0.1.1 0.1.2 0.1.3 0.1.4; do mkdeb nutflix "$v" amd64 "$IN1"; done
mkdeb nutflix 0.1.4 arm64 "$IN1"
mkdeb nutflixd 0.1.4 amd64 "$IN1"
mkdeb nutflixd 0.1.4 arm64 "$IN1"
mkdeb nutflix-data 0.1.4 all "$IN1"
RPM_ARM=1
for v in 0.1.1 0.1.2 0.1.3 0.1.4; do mkrpm nutflix "$v" x86_64 "$IN1" || { echo "rpmbuild failed:"; tail "$T/rpmbuild.log"; exit 1; }; done
mkrpm nutflix 0.1.4 aarch64 "$IN1" || { RPM_ARM=0; echo "note: rpmbuild --target aarch64 failed; arm64 rpm skipped"; }
NOW=$(date -u +%s)
D1=$((NOW - 7200)) D2=$((NOW - 3600)) D3=$((NOW - 1800))
datestr() { date -u -d "@$1" '+%a, %d %b %Y %H:%M:%S UTC'; }

build() { # suite date in out
    "$ROOT/repo/build-apt" --suite "$1" --date "$2" --in "$3" --out "$4" \
        && "$ROOT/repo/build-rpm" --suite "$1" --date "$2" --in "$3" --out "$4"
}
sign() { # tree suite who
    SIGNING_FPR=${FPR[$3]} "$ROOT/repo/sign-hook" --tree "$1" --suite "$2" --keyring "$K/$3.pgp" \
        --fpr "${FPR[$3]}" -- "$ROOT/repo/signers/gpg-signer"
}
bundle() { # tree suite out
    python3 -I "$ROOT/tests/helpers.py" publish-pool "$1" "$2" "$T/remote/assets" "http://127.0.0.1:$P1/assets" "$T/urls.json" \
        && "$ROOT/repo/make-bundle" --tree "$1" --suite "$2" --urls "$T/urls.json" --out "$3"
}
serve() { # bundle suite: what "GitHub" serves as the suite's bundle now
    mkdir -p "$T/remote/$2-repo" && cp "$1" "$T/remote/$2-repo/nutflix-dist-$2.tar"
}
digest() { # the live tree of a suite: its link and every file's hash
    { readlink "/srv/pkg/$1"; find "/srv/pkg/$1/" -type f | sort | xargs -r sha256sum; } | sha256sum | cut -c1-16
}

# ---- 1. units ----------------------------------------------------------------------------
section "1 version order and package reading"
check "pkg-pull unit: decompression cap, DTD refusal, URL rules" \
    python3 -I "$ROOT/tests/pkgpull_unit.py" "$ROOT/alpha/pkg-pull"
vc() { [ "$(python3 -I "$ROOT/repo/lib/repotool.py" vercmp "$1" "$2" "$3")" = "$4" ]; }
check "rpm: 1.10 > 1.9" vc rpm 1.10 1.9 1
check "rpm: 1.0~rc1 < 1.0" vc rpm 1.0~rc1 1.0 -1
check "rpm: 1.0^git1 > 1.0" vc rpm 1.0^git1 1.0 1
check "rpm: 1.0a > 1.0" vc rpm 1.0a 1.0 1
check "rpm: edge 0.1.5~edge.20261126T1800Z.abc1234 < 0.1.5" vc rpm 0.1.5~edge.20261126T1800Z.abc1234 0.1.5 -1
check "rpm: edge 0.1.5~edge.20261126T1800Z.abc1234 > 0.1.4" vc rpm 0.1.5~edge.20261126T1800Z.abc1234 0.1.4 1
check "rpm: edge stamps order" vc rpm 0.1.5~edge.20261126T1800Z.abc1234 0.1.5~edge.20261127T0100Z.0000000 -1
check "deb: 0.1.5~edge.20261126T1800Z.abc1234 < 0.1.5" vc deb 0.1.5~edge.20261126T1800Z.abc1234 0.1.5 -1
rpminfo=$(python3 -I "$ROOT/repo/lib/repotool.py" rpm-info "$IN1/nutflix-0.1.4-1.x86_64.rpm")
check "rpm-info reads name, EVR and arch" test "$rpminfo" = "$(printf 'nutflix\t0:0.1.4-1\tx86_64')"

# ---- 2. build ----------------------------------------------------------------------------
section "2 build the stable tree"
check "build-apt + build-rpm" build stable "$D1" "$IN1" "$T/t1"
R=$T/t1/dists/stable/Release
for f in 'Origin: Nutflix' 'Label: Nutflix' 'Suite: stable' 'Codename: stable' 'Components: main' \
    'Architectures: amd64 arm64' "Date: $(datestr "$D1")"; do
    check "Release has '$f'" grep -qx "$f" "$R"
done
check "Release has a SHA256 list" grep -qx 'SHA256:' "$R"
refused "Release has no Valid-Until (deliberate)" grep -q '^Valid-Until' "$R"
refused "Release has no MD5Sum/SHA1" grep -qE '^(MD5Sum|SHA1):' "$R"
PK=$T/t1/dists/stable/main/binary-amd64/Packages
n=$(grep -c '^Package: nutflix$' "$PK")
check "keep 3: three nutflix versions on amd64 (got $n)" test "$n" = 3
refused "keep 3: nutflix 0.1.1 dropped" grep -qx 'Version: 0.1.1' "$PK"
check "arch all lands in arm64 too" grep -qx 'Package: nutflix-data' "$T/t1/dists/stable/main/binary-arm64/Packages"
check "pool layout pool/main/<pkg>/" test -f "$T/t1/pool/main/nutflixd/nutflixd_0.1.4_arm64.deb"
check "Packages.xz == Packages" cmp -s <(xz -dc "$PK.xz") "$PK"
primary=$(ls "$T"/t1/rpm/stable/repodata/*-primary.xml.gz)
nr=$(zcat "$primary" | grep -c '<package type="rpm">')
want=$((3 + RPM_ARM))
check "keep 3: rpm count $nr = $want" test "$nr" = "$want"
check "repomd revision = Date" grep -q "<revision>$D1</revision>" "$T/t1/rpm/stable/repodata/repomd.xml"
# Same inputs in a different order, under other names, same Date: byte-identical tree.
mkdir -p "$T/in1rev"
for f in $(ls "$IN1" | sort -r); do cp "$IN1/$f" "$T/in1rev/x-$f"; done
build stable "$D1" "$T/in1rev" "$T/t1rev" > /dev/null 2>&1
treesum() { (cd "$1" && find . -type f | sort | xargs sha256sum); }
check "deterministic: same inputs + Date give a byte-identical tree" cmp -s <(treesum "$T/t1") <(treesum "$T/t1rev")
refused "build-apt refuses a non-empty output" "$ROOT/repo/build-apt" --suite stable --date "$D1" --in "$IN1" --out "$T/t1"
refused "build-apt refuses an unknown suite" "$ROOT/repo/build-apt" --suite main --date "$D1" --in "$IN1" --out "$T/tx"
mkdeb nfxd 0.1.5 amd64 "$T/in-retired"
mkrpm nfxd 0.1.5 x86_64 "$T/in-retired"
refused "build-apt refuses the retired package name nfxd" "$ROOT/repo/build-apt" --suite stable --date "$D1" --in "$T/in-retired" --out "$T/tr"
refused "build-rpm refuses the retired package name nfxd" "$ROOT/repo/build-rpm" --suite stable --date "$D1" --in "$T/in-retired" --out "$T/tr"

# ---- 3. sign -----------------------------------------------------------------------------
section "3 sign hook"
cp -a "$T/t1" "$T/t1bad"
refused "sign-hook refuses a signature by a key that is not pinned (edge key, stable pin)" \
    env SIGNING_FPR="$E_FPR" "$ROOT/repo/sign-hook" --tree "$T/t1bad" --suite stable --keyring "$K/stable.pgp" \
    --fpr "$S_FPR" -- "$ROOT/repo/signers/gpg-signer"
refused "... and leaves no signature behind" test -e "$T/t1bad/dists/stable/InRelease"
check "sign-hook signs and verifies (stable, subkey)" sign "$T/t1" stable stable
check "InRelease, Release.gpg, repomd.xml.asc exist" test -s "$T/t1/dists/stable/InRelease" -a -s "$T/t1/dists/stable/Release.gpg" -a -s "$T/t1/rpm/stable/repodata/repomd.xml.asc"
check "gpgv: repomd.xml.asc verifies against the stable keyring" \
    gpgv --keyring "$K/stable.pgp" "$T/t1/rpm/stable/repodata/repomd.xml.asc" "$T/t1/rpm/stable/repodata/repomd.xml"
refused "gpgv: repomd.xml.asc does not verify against the edge keyring" \
    gpgv --keyring "$K/edge.pgp" "$T/t1/rpm/stable/repodata/repomd.xml.asc" "$T/t1/rpm/stable/repodata/repomd.xml"
check "make-bundle" bundle "$T/t1" stable "$T/b1.tar"
check "check-bundle accepts it" python3 -I "$ROOT/alpha/pkg-pull" check-bundle "$T/b1.tar" --suite stable \
    --keyring "$K/stable.pgp" --fpr "$S_FPR" --url-prefix "http://127.0.0.1:$P1/"
cp "$T/b1.tar" "$T/b1again.tar"; bundle "$T/t1" stable "$T/b1again.tar" > /dev/null
check "the bundle is reproducible" cmp -s "$T/b1.tar" "$T/b1again.tar"

# ---- 4. alpha's puller -------------------------------------------------------------------
section "4 puller: first install"
id pkgpull > /dev/null 2>&1 || useradd --system --home-dir /nonexistent --shell /usr/sbin/nologin pkgpull
install -d -o pkgpull -g pkgpull -m 0755 /srv/pkg
install -d -o pkgpull -g pkgpull -m 0750 /var/lib/pkg-pull
install -d -m 0755 /usr/local/lib/pkg-pull /etc/pkg-pull/keys
install -m 0755 "$ROOT/alpha/pkg-pull" /usr/local/lib/pkg-pull/pkg-pull
install -m 0644 "$K/stable.pgp" "$K/edge.pgp" /etc/pkg-pull/keys/
write_conf() { # stable-fprs edge-fprs
    printf '%s\n' '[pull]' 'root = /srv/pkg' 'state = /var/lib/pkg-pull' "url_prefixes = http://127.0.0.1:$P1/" \
        'redirect_hosts =' '' '[suite:stable]' \
        "bundle_url = http://127.0.0.1:$P1/stable-repo/nutflix-dist-stable.tar" \
        'keyring = /etc/pkg-pull/keys/stable.pgp' "fingerprints = $1" '' '[suite:edge]' \
        "bundle_url = http://127.0.0.1:$P1/edge-repo/nutflix-dist-edge.tar" \
        'keyring = /etc/pkg-pull/keys/edge.pgp' "fingerprints = $2" > /etc/pkg-pull/pkg-pull.conf
}
write_conf "$S_FPR" "$E_FPR"
pull() { runuser -u pkgpull -- python3 -I /usr/local/lib/pkg-pull/pkg-pull --config /etc/pkg-pull/pkg-pull.conf pull "$1"; }
mkdir -p "$T/remote"
python3 -m http.server --bind 127.0.0.1 --directory "$T/remote" "$P1" > /dev/null 2>&1 & PIDS+=($!)
python3 -m http.server --bind 127.0.0.1 --directory /srv/pkg "$P2" > /dev/null 2>&1 & PIDS+=($!)
for p in $P1 $P2; do for _ in $(seq 50); do curl -fsS -o /dev/null "http://127.0.0.1:$p/" && break; sleep 0.2; done; done
serve "$T/b1.tar" stable
check "pull stable (first install, as user pkgpull)" pull stable
check "/srv/pkg/stable is a symlink into .trees/" test -L /srv/pkg/stable
check "the pool is complete" test -f /srv/pkg/stable/pool/main/nutflix/nutflix_0.1.4_amd64.deb
check "the bundle's pool-sources.json is not served" test ! -e /srv/pkg/stable/pool-sources.json
L=$(digest stable)
check "pull again: up to date" pull stable
check "... said so" grep -q 'up to date' "$T/last.log"
check "... and changed nothing" test "$(digest stable)" = "$L"
# Up to date still re-verifies the live tree: a missing pool file and an extra file are repaired.
POOL=/srv/pkg/stable/pool/main/nutflix/nutflix_0.1.4_amd64.deb
rm -f "$POOL"; echo junk > /srv/pkg/stable/EXTRA
check "pull again: damaged live tree is repaired" pull stable
check "... said repaired" grep -q 'repaired live tree' "$T/last.log"
check "... pool file restored" test -s "$POOL"
check "... extra file removed" test ! -e /srv/pkg/stable/EXTRA

# ---- 5. apt end to end -------------------------------------------------------------------
section "5 apt install from the pulled tree"
install -m 0644 "$K/stable.pgp" /usr/share/keyrings/nutflix-archive-keyring.pgp
printf '%s\n' 'Types: deb' "URIs: http://127.0.0.1:$P2/stable/" 'Suites: stable' 'Components: main' \
    'Signed-By: /usr/share/keyrings/nutflix-archive-keyring.pgp' > /etc/apt/sources.list.d/nutflix.sources
apt_update() { # fails on any error or warning line
    apt-get update > "$T/aptu.log" 2>&1 || { cat "$T/aptu.log"; return 1; }
    cat "$T/aptu.log"
    ! grep -qE '^(W|E|Err):' "$T/aptu.log"
}
check "apt-get update (Signed-By, InRelease)" apt_update
check "apt-get install nutflix" apt-get install -y -q nutflix
check "nutflix 0.1.4 installed" test "$(dpkg-query -W -f '${Version}' nutflix)" = 0.1.4
check "its file is there" grep -qx 0.1.4 /usr/share/nutflix/VERSION

# ---- 6. a new release: fetch the current tree, add, rebuild, pull, apt upgrade -----------
section "6 release 0.1.5: distribute-style rebuild, pull, upgrade"
check "pkg-pull fetch: the current stable tree, verified" python3 -I "$ROOT/alpha/pkg-pull" fetch --suite stable \
    --keyring "$K/stable.pgp" --fpr "$S_FPR" --bundle "http://127.0.0.1:$P1/stable-repo/nutflix-dist-stable.tar" \
    --out "$T/cur" --url-prefix "http://127.0.0.1:$P1/"
IN2=$T/in2
mkdir -p "$IN2"
find "$T/cur/tree" -type f \( -name '*.deb' -o -name '*.rpm' \) > "$T/carried"
while IFS= read -r f; do cp "$f" "$IN2/$(sha256sum < "$f" | cut -c1-64).${f##*.}"; done < "$T/carried"
mkdeb nutflix 0.1.5 amd64 "$IN2"
mkrpm nutflix 0.1.5 x86_64 "$IN2"
check "build + sign 0.1.5 tree" eval 'build stable "$D2" "$IN2" "$T/t2" && sign "$T/t2" stable stable && bundle "$T/t2" stable "$T/b2.tar"'
PK2=$T/t2/dists/stable/main/binary-amd64/Packages
refused "keep 3 rolls: 0.1.2 dropped" grep -qx "Version: 0.1.2" "$PK2"
check "keep 3 rolls: 0.1.5 added" grep -qx "Version: 0.1.5" "$PK2"
serve "$T/b2.tar" stable
check "pull stable (0.1.5)" pull stable
check "apt-get update" apt_update
check "apt-get upgrade" apt-get upgrade -y -q
check "nutflix 0.1.5 installed by a normal upgrade" test "$(dpkg-query -W -f '${Version}' nutflix)" = 0.1.5
L=$(digest stable)
echo "live stable: Date $D2, digest $L"

# ---- 7. the puller refuses, and the live tree stays -------------------------------------
section "7 puller refusals (live tree must not change)"
IN3=$T/in3
cp -a "$IN2" "$IN3"
mkdeb nutflix 0.1.6 amd64 "$IN3"
variant() { # name suite date who -> $T/v-name.tar, built from IN3
    build "$2" "$3" "$IN3" "$T/tv-$1" > /dev/null 2>&1 && sign "$T/tv-$1" "$2" "$4" > /dev/null 2>&1 \
        && bundle "$T/tv-$1" "$2" "$T/v-$1.tar" > /dev/null 2>&1
}
expect_refused() { # name bundle [reason that must appear in the refusal]
    serve "$2" stable
    refused "$1" pull stable
    [ -z "${3:-}" ] || check "  ... because: $3" grep -q -- "$3" "$T/last.log"
    check "  live tree unchanged after: $1" test "$(digest stable)" = "$L"
}
variant good stable "$D3" stable || bad "could not build the good 0.1.6 variant"
variant wrongkey stable "$D3" wrong || bad "could not build variant wrongkey"
expect_refused "signed by a key that is not pinned" "$T/v-wrongkey.tar" ERRSIG
variant edgekey stable "$D3" edge || bad "could not build variant edgekey"
expect_refused "stable signed by the EDGE key" "$T/v-edgekey.tar" ERRSIG
variant edgesuite edge "$D3" edge || bad "could not build variant edgesuite"
expect_refused "an edge bundle offered as stable" "$T/v-edgesuite.tar" "unexpected member"
variant older stable "$((D1 + 60))" stable || bad "could not build variant older"
expect_refused "rollback: an older Date" "$T/v-older.tar" rollback
variant same stable "$D2" stable || bad "could not build variant same"
expect_refused "same Date, different content" "$T/v-same.tar" "other content"
python3 -I "$ROOT/tests/helpers.py" append "$T/v-good.tar" "$T/v-pk.tar" dists/stable/main/binary-amd64/Packages $'\nPackage: evil\n'
expect_refused "tampered Packages" "$T/v-pk.tar" "does not match the signed metadata"
python3 -I "$ROOT/tests/helpers.py" append "$T/v-good.tar" "$T/v-rel.tar" dists/stable/Release $'X-Evil: 1\n'
expect_refused "tampered Release" "$T/v-rel.tar" BADSIG
python3 -I "$ROOT/tests/helpers.py" member "$T/b2.tar" dists/stable/InRelease > "$T/old-inrelease"
python3 -I "$ROOT/tests/helpers.py" replace "$T/v-good.tar" "$T/v-inrel.tar" dists/stable/InRelease "$T/old-inrelease"
expect_refused "InRelease from another (genuine) Release" "$T/v-inrel.tar" "same signed text"
sz=$(stat -c %s "$T/v-good.tar")
head -c $((sz / 2)) "$T/v-good.tar" > "$T/v-trunc.tar"
expect_refused "truncated bundle" "$T/v-trunc.tar"
head -c 2048 "$T/v-good.tar" > "$T/v-trunc2.tar"
expect_refused "bundle cut after its first members" "$T/v-trunc2.tar"
python3 -I "$ROOT/tests/helpers.py" add "$T/v-good.tar" "$T/v-trav.tar" ../../etc/evil 'x'
expect_refused "a member outside the tree (../)" "$T/v-trav.tar"
python3 -I "$ROOT/tests/helpers.py" add "$T/v-good.tar" "$T/v-extra.tar" pool/main/evil/evil_1_amd64.deb 'x'
expect_refused "an unexpected member" "$T/v-extra.tar"
python3 -I "$ROOT/tests/helpers.py" set-url "$T/v-good.tar" "$T/v-url.tar" "http://169.254.169.254/latest/meta-data"
expect_refused "a pool URL outside the allowed prefixes" "$T/v-url.tar" "allowed prefix"
python3 -I "$ROOT/tests/helpers.py" set-url "$T/v-good.tar" "$T/v-urlenc.tar" "http://127.0.0.1:$P1/assets/%2e%2e/x"
expect_refused "a pool URL with percent-encoded traversal" "$T/v-urlenc.tar" "allowed prefix"
# The new 0.1.6 deb is the one file the live tree does not have: swap its bytes at the "GitHub" URL.
new=$(sha256sum < "$T/tv-good/pool/main/nutflix/nutflix_0.1.6_amd64.deb" | cut -c1-64)
cp "$T/remote/assets/$new.deb" "$T/asset.bak"
head -c "$(stat -c %s "$T/asset.bak")" /dev/urandom > "$T/remote/assets/$new.deb"
expect_refused "a pool file whose bytes do not match the signed sha256" "$T/v-good.tar" "does not match the signed sha256"
evil=$(sha256sum < "$T/remote/assets/$new.deb" | cut -c1-64)
python3 -I "$ROOT/tests/helpers.py" set-sha "$T/v-good.tar" "$T/v-sha.tar" "$evil"
expect_refused "pool-sources.json naming another sha256 than the signed one" "$T/v-sha.tar" "disagrees with the signed metadata"
cp "$T/asset.bak" "$T/remote/assets/$new.deb"
write_conf "$S_FPR $E_FPR" "$E_FPR"
expect_refused "a config pinning the edge key for stable (refuses to start)" "$T/v-good.tar" "share a key"
write_conf "$S_FPR" "$E_FPR"
# Control: a GNU-tar repack of the good bundle is accepted, so the refusals above were the tampering.
mkdir -p "$T/repack"
tar -C "$T/repack" -xf "$T/v-good.tar"
tar -C "$T/repack" -cf "$T/v-repack.tar" dists rpm pool-sources.json
serve "$T/v-repack.tar" stable
check "control: the good 0.1.6 bundle (GNU tar repack) is accepted" pull stable
check "apt upgrade to 0.1.6" eval 'apt_update && apt-get upgrade -y -q && test "$(dpkg-query -W -f "\${Version}" nutflix)" = 0.1.6'
n=$(find /srv/pkg/.trees -mindepth 1 -maxdepth 1 -name 'stable-*' | wc -l)
check "old trees collected: 2 kept (got $n)" test "$n" = 2

# ---- 8. apt refuses a tree signed by another key -----------------------------------------
section "8 apt itself refuses the wrong key"
mkdir -p "$T/badsrv"
cp -a "$T/tv-wrongkey" "$T/badsrv/stable"
python3 -m http.server --bind 127.0.0.1 --directory "$T/badsrv" "$P3" > /dev/null 2>&1 & PIDS+=($!)
for _ in $(seq 50); do curl -fsS -o /dev/null "http://127.0.0.1:$P3/" && break; sleep 0.2; done
sed -i "s|127.0.0.1:$P2|127.0.0.1:$P3|" /etc/apt/sources.list.d/nutflix.sources
refused "apt-get update against a wrong-key tree" apt_update
sed -i "s|127.0.0.1:$P3|127.0.0.1:$P2|" /etc/apt/sources.list.d/nutflix.sources

# ---- 9. edge -----------------------------------------------------------------------------
section "9 edge suite"
DK=$T/distkeys
mkdir -p "$DK"
printf '%s\n' "$E_FPR" > "$DK/edge.fpr"
printf '%s\n' "$S_FPR" > "$DK/stable.fpr"
cp "$K/edge.pgp" "$DK/edge.pgp"
INE=$T/ine
mkdeb nutflix 0.1.7~edge.20261126T1800Z.abc1234 amd64 "$INE"
mkrpm nutflix 0.1.7~edge.20261126T1800Z.abc1234 x86_64 "$INE"
build edge "$D3" "$INE" "$T/te" > /dev/null 2>&1 || bad "could not build the edge tree"
build stable "$D3" "$INE" "$T/te-stable" > /dev/null 2>&1 || bad "could not build a stable tree for the edge refusals"
EKEY=$(gpg --batch --armor --export-secret-keys "$E_FPR")
SKEY=$(gpg --batch --armor --export-secret-keys "$S_FPR")
sign_edge() { # tree suite key
    EDGE_SIGNING_KEY=$3 NUTFLIX_DIST_KEYS=$DK GNUPGHOME='' "$ROOT/edge/sign-edge.sh" "$1" "$2"
}
refused "sign-edge refuses suite stable" sign_edge "$T/te-stable" stable "$EKEY"
refused "sign-edge refuses a stable tree passed as edge" sign_edge "$T/te-stable" edge "$EKEY"
refused "sign-edge refuses the stable key in EDGE_SIGNING_KEY" sign_edge "$T/te" edge "$SKEY"
check "sign-edge signs edge with the edge key" sign_edge "$T/te" edge "$EKEY"
check "edge bundle" bundle "$T/te" edge "$T/be.tar"
serve "$T/be.tar" edge
L=$(digest stable)
check "pull edge" pull edge
check "edge serves its edge version" grep -qx 'Version: 0.1.7~edge.20261126T1800Z.abc1234' /srv/pkg/edge/dists/edge/main/binary-amd64/Packages
check "stable untouched by the edge pull" test "$(digest stable)" = "$L"

# ---- 10. rpm / dnf -----------------------------------------------------------------------
section "10 rpm repo: dnf with repo_gpgcheck=1, gpgcheck=0"
RD=/srv/pkg/stable/rpm/stable/repodata
check "gpgv: served repomd.xml.asc verifies" gpgv --keyring "$K/stable.pgp" "$RD/repomd.xml.asc" "$RD/repomd.xml"
served=$(find /srv/pkg/stable/rpm/stable/Packages -name 'nutflix-0.1.5-1.x86_64.rpm')
check "the served rpm is byte-identical to the input (unsigned, = the notice's bytes)" cmp -s "$served" "$IN2/nutflix-0.1.5-1.x86_64.rpm"
if [ "$HAVE_DNF" = 1 ]; then
    mkdir -p "$T/dnf/repos" "$T/dnfroot"
    printf '%s\n' '[nutflix]' 'name=Nutflix' "baseurl=http://127.0.0.1:$P2/stable/rpm/stable/" 'enabled=1' \
        'repo_gpgcheck=1' 'gpgcheck=0' "gpgkey=file://$K/stable.asc" > "$T/dnf/repos/nutflix.repo"
    # skip_if_unavailable=False is Fedora's default; Debian's dnf would skip a refused repo and exit 0.
    DNF=(dnf -y --installroot="$T/dnfroot" --setopt=reposdir="$T/dnf/repos" --releasever=43
        --setopt=install_weak_deps=False --setopt=skip_if_unavailable=False --setopt=cachedir="$T/dnfcache" --nodocs)
    check "dnf makecache (repomd signature checked)" "${DNF[@]}" makecache
    check "dnf install nutflix" "${DNF[@]}" install nutflix
    check "dnf installed nutflix 0.1.5 (the newest rpm)" test "$(cat "$T/dnfroot/usr/share/nutflix/VERSION" 2> /dev/null)" = 0.1.5
    sed -i "s|stable.asc|wrong.asc|" "$T/dnf/repos/nutflix.repo"
    rm -rf "$T/dnfcache"
    refused "dnf refuses repodata when the key is not the signer's" "${DNF[@]}" makecache
else
    skip "dnf is not installable in this guest (see dnf-install.log)"
    tail -3 "$T/dnf-install.log"
fi

# ---- 11. units, distribute, channels -----------------------------------------------------
section "11 systemd units, distribute.sh and channel stubs"
if [ "$HAVE_SYSTEMD" = 1 ] && command -v systemd-analyze > /dev/null; then
    mkdir -p "$T/units"
    cp "$ROOT/alpha/pkg-pull@.service" "$T/units/pkg-pull@stable.service"
    cp "$ROOT/alpha/pkg-pull@.timer" "$T/units/pkg-pull@stable.timer"
    check "systemd-analyze verify (service + timer)" systemd-analyze verify --man=no "$T/units/pkg-pull@stable.service" "$T/units/pkg-pull@stable.timer"
    check "systemd-analyze security: exposure" eval 'systemd-analyze security --offline=yes "$T/units/pkg-pull@stable.service" | tail -3'
else
    skip "systemd-analyze not available"
fi
refused "distribute.sh: no arguments" "$ROOT/distribute.sh"
refused "distribute.sh: unknown product" "$ROOT/distribute.sh" nutflix-runtime 0.1.5 "$T"
refused "distribute.sh: not X.Y.Z" "$ROOT/distribute.sh" nfx 0.1.5-rc1 "$T"
refused "distribute.sh: no notice in the directory" "$ROOT/distribute.sh" nfx 0.1.5 "$T"
mkdir -p "$T/notice" && echo '{}' > "$T/notice/release-event.json"
refused "distribute.sh: unknown channel" env CHANNELS=repo,ftp "$ROOT/distribute.sh" nfx 0.1.5 "$T/notice"
check "  ... for that reason" grep -q 'unknown channel ftp' "$T/last.log"
refused "distribute.sh: no stable key pinned yet (keys/stable.fpr)" "$ROOT/distribute.sh" nfx 0.1.5 "$T/notice"
check "  ... for that reason" grep -q 'keys/stable.fpr' "$T/last.log"
for c in snap flathub aur brew ghcr nix; do refused "channel stub $c exits non-zero" "$ROOT/channels/$c.sh" nfx 0.1.5 "$T"; done

printf '\nSUMMARY: %d passed, %d failed, %d skipped\n' "$PASS" "$FAIL" "$SKIP"
[ "$FAIL" = 0 ]
