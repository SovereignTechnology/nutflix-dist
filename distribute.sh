#!/bin/bash
# distribute.sh: fan a SIGNED release out to the package channels. Step 4 of a release kit's sign
# script (after the notice is signed and the GitHub release is public). Re-running it is safe.
#
#   distribute.sh <product> <version> <verified-dir>
#
#   product       nutflix-desktop (SovereignTechnology/nutflix-pear, tag desktop-v<version>)
#                 nfx             (SovereignTechnology/nutflix, tag v<version>; the notice d tag is
#                                  still "nfx"; packages nutflixd + nutflix-package)
#   version       X.Y.Z (stable releases only; edge is the edge workflow's)
#   verified-dir  the kit's release directory: release-event.json (the signed kind-30071 notice)
#                 and every artifact it names
#
# Environment:
#   NUTFLIX_PEAR_WT  a built nutflix-pear checkout (scripts/release-verify.mjs + node_modules);
#                    the kit's $WT. Default ~/Projects/nutflix-pear.
#   SIGNER           the stable signer (sign-hook contract). Default broker/pkg-sign-stable-client.
#   CHANNELS         comma list, default "repo". snap,flathub,aur,brew,ghcr,nix are TODO stubs.
#   BOOTSTRAP=1      the first stable bundle ever: start from an empty pool.
#   NO_UPLOAD=1      build, sign and check, but upload nothing.
#
# SKELETON (plan Phase 3): the apt/dnf path is complete; the signer client and the channels are not.
set -euo pipefail
export LC_ALL=C TZ=UTC
here=$(cd "$(dirname "$0")" && pwd)
step() { printf '\n== %s\n' "$*"; }
die() { printf 'distribute: STOPPED: %s\n' "$*" >&2; exit 1; }

DIST_REPO=SovereignTechnology/nutflix-dist
STABLE_TAG=stable-repo
BUNDLE=nutflix-dist-stable.tar
STABLE_BUNDLE_URL=https://github.com/$DIST_REPO/releases/download/$STABLE_TAG/$BUNDLE
URL_PREFIX=https://github.com/SovereignTechnology/
REDIRECTS=(--redirect-host release-assets.githubusercontent.com --redirect-host objects.githubusercontent.com)

# ---- 0. arguments ----------------------------------------------------------------------------
[ $# -eq 3 ] || die "usage: distribute.sh <product> <version> <verified-dir>"
product=$1 version=$2 dir=$3
case $product in
    nutflix-desktop) src_repo=SovereignTechnology/nutflix-pear tag=desktop-v$version d=nutflix-desktop ;;
    nfx) src_repo=SovereignTechnology/nutflix tag=v$version d=nfx ;;
    *) die "unknown product '$product' (nutflix-desktop or nfx)" ;;
esac
[[ $version =~ ^(0|[1-9][0-9]{0,3})\.(0|[1-9][0-9]{0,3})\.(0|[1-9][0-9]{0,3})$ ]] || die "version must be X.Y.Z"
[ -d "$dir" ] && [ -f "$dir/release-event.json" ] || die "$dir has no release-event.json"
channels=${CHANNELS:-repo}
[[ $channels =~ ^[a-z]+(,[a-z]+)*$ ]] || die "CHANNELS must be a comma list"
for c in ${channels//,/ }; do
    case $c in repo | snap | flathub | aur | brew | ghcr | nix) ;; *) die "unknown channel $c" ;; esac
done
keyring=$here/keys/stable.pgp
fpr=$(tr -d '[:space:]' < "$here/keys/stable.fpr" 2> /dev/null || true)
[[ $fpr =~ ^[0-9A-F]{40}$ ]] && [ -f "$keyring" ] \
    || die "keys/stable.fpr + keys/stable.pgp are not set yet (Phase 0: pkg-key-info)"
signer=${SIGNER:-$here/broker/pkg-sign-stable-client}
[ -x "$signer" ] || die "the stable signer $signer is not installed (TODO: broker task pkg-sign-stable)"
WT=${NUTFLIX_PEAR_WT:-$HOME/Projects/nutflix-pear}
[ -f "$WT/scripts/release-verify.mjs" ] || die "$WT has no scripts/release-verify.mjs"
for t in node python3 gh apt-ftparchive podman sha256sum; do command -v "$t" > /dev/null || die "$t is not installed"; done
W=$(mktemp -d)
trap 'rm -rf "$W"' EXIT
mkdir -p "$W/in"

# ---- 1. every file against the signed notice -------------------------------------------------
step "1 verify $product $version against its signed notice"
out=$(cd "$WT" && node scripts/release-verify.mjs "$(cd "$dir" && pwd)/release-event.json" --d "$d" --all "$(cd "$dir" && pwd)") \
    || die "release-verify refused the notice or a file"
printf '%s\n' "$out"
head_line=$(grep -E "^$d release " <<< "$out" || true)
[[ $head_line == "$d release $version "* || $head_line == "$d release $version" ]] \
    || die "the notice is for '${head_line:-nothing}', not $d $version"
: > "$W/new.tsv"
while read -r ok sha name; do
    [ "$ok" = OK ] || continue
    [[ $sha =~ ^[0-9a-f]{64}$ ]] || die "malformed release-verify line for $name"
    case $name in *.deb | *.rpm) printf '%s\t%s\n' "$sha" "$name" >> "$W/new.tsv" ;; esac
done <<< "$out"
[ -s "$W/new.tsv" ] || die "the notice names no .deb or .rpm"

# ---- 2. the current stable pool, verified like alpha does ------------------------------------
step "2 the current stable tree"
if [ "${BOOTSTRAP:-0}" = 1 ]; then
    echo "BOOTSTRAP=1: starting from an empty pool"
    echo '{"format": 1, "suite": "stable", "date": 0, "files": {}}' > "$W/sources.json"
    prev_date=0
else
    python3 -I "$here/alpha/pkg-pull" fetch --suite stable --keyring "$keyring" --fpr "$fpr" \
        --bundle "$STABLE_BUNDLE_URL" --out "$W/current" --url-prefix "$URL_PREFIX" "${REDIRECTS[@]}"
    cp "$W/current/pool-sources.json" "$W/sources.json"
    prev_date=$(cat "$W/current/date")
    [[ $prev_date =~ ^[0-9]{1,12}$ ]] || die "bad date from the current tree"
    # Inputs are named by sha256: the builders read names from the packages, not the files.
    for top in "$W/current/tree/pool" "$W/current/tree/rpm/stable/Packages"; do
        [ -d "$top" ] || continue
        find "$top" -type f \( -name '*.deb' -o -name '*.rpm' \) > "$W/carried"
        while IFS= read -r f; do cp "$f" "$W/in/$(sha256sum < "$f" | cut -c1-64).${f##*.}"; done < "$W/carried"
    done
fi

# ---- 3. add the new release's packages -------------------------------------------------------
step "3 add $product $version"
python3 -I - "$W/sources.json" "$W/new.tsv" "$src_repo" "$tag" "$W/urls.json" << 'EOF'
import json, sys
sources, new, repo, tag, out = sys.argv[1:]
urls = {e["sha256"]: e["url"] for e in json.load(open(sources))["files"].values()}
for line in open(new):
    sha, name = line.rstrip("\n").split("\t")
    urls.setdefault(sha, f"https://github.com/{repo}/releases/download/{tag}/{name}")
json.dump(urls, open(out, "w"), indent=1, sort_keys=True)
EOF
while IFS=$'\t' read -r sha name; do
    dest=$W/in/$sha.${name##*.}
    [ -e "$dest" ] && continue   # already published (a re-run): same bytes, same file
    cp "$dir/$name" "$dest"
    [ "$(sha256sum < "$dest" | cut -c1-64)" = "$sha" ] || die "$name changed after it was verified"
done < "$W/new.tsv"

# ---- 4. build, sign, check -------------------------------------------------------------------
step "4 build and sign the stable tree"
date=$(date -u +%s)
[ "$date" -gt "$prev_date" ] || die "the clock says $date, not after the current tree's $prev_date"
"$here/repo/build-apt" --suite stable --date "$date" --in "$W/in" --out "$W/tree"
"$here/repo/in-container" build-rpm --suite stable --date "$date" --in "$W/in" --out "$W/tree"
"$here/repo/sign-hook" --tree "$W/tree" --suite stable --keyring "$keyring" --fpr "$fpr" -- "$signer"
"$here/repo/make-bundle" --tree "$W/tree" --suite stable --urls "$W/urls.json" --out "$W/$BUNDLE"
python3 -I "$here/alpha/pkg-pull" check-bundle "$W/$BUNDLE" --suite stable --keyring "$keyring" --fpr "$fpr" \
    --url-prefix "$URL_PREFIX"

# ---- 5. publish: alpha pulls it within 15 minutes --------------------------------------------
step "5 upload the bundle"
if [ "${NO_UPLOAD:-0}" = 1 ]; then
    cp "$W/$BUNDLE" "$dir/$BUNDLE"
    echo "NO_UPLOAD=1: kept $dir/$BUNDLE, uploaded nothing"
else
    # TODO (plan Phase 3): through the broker task pkg-upload-github, not ambient gh credentials.
    gh release upload "$STABLE_TAG" "$W/$BUNDLE" --clobber -R "$DIST_REPO"
fi
echo "repo: OK (stable Date $date)"

# ---- 6. the other channels (TODO stubs: each exits non-zero) ---------------------------------
for c in ${channels//,/ }; do
    [ "$c" = repo ] && continue
    step "6 channel $c"
    "$here/channels/$c.sh" "$product" "$version" "$dir" || die "channel $c failed"
    echo "$c: OK"
done
printf '\ndistribute: DONE (%s)\n' "$channels"
