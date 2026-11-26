#!/bin/bash
# sign-edge.sh: sign an edge tree with the edge-only key, in the workflow's `sign` job.
#
#   EDGE_SIGNING_KEY=<armored secret key> edge/sign-edge.sh TREE edge
#
# Refuses: any suite but edge (stable above all), a tree that names another suite, and a key
# that is not the one pinned in keys/edge.fpr (or that is the stable key). The key lives in a
# temporary GNUPGHOME for this run only. NUTFLIX_DIST_KEYS overrides keys/ (tests only).
set -euo pipefail
root=$(cd "$(dirname "$0")/.." && pwd)
keys=${NUTFLIX_DIST_KEYS:-$root/keys}
die() { printf 'sign-edge: REFUSED: %s\n' "$*" >&2; exit 1; }

[ $# -eq 2 ] || die "usage: sign-edge.sh TREE edge"
tree=$1 suite=$2
[ "$suite" = edge ] || die "the edge key signs suite edge only, not '$suite'"
rel=$tree/dists/edge/Release
[ -f "$rel" ] || die "$rel is missing"
[ ! -e "$tree/dists/stable" ] && [ ! -e "$tree/rpm/stable" ] || die "the tree holds a stable suite"
grep -qx 'Suite: edge' "$rel" && grep -qx 'Codename: edge' "$rel" || die "the tree's Release does not say Suite/Codename edge"

edge_fpr=$(tr -d '[:space:]' < "$keys/edge.fpr" 2> /dev/null || true)
stable_fpr=$(tr -d '[:space:]' < "$keys/stable.fpr" 2> /dev/null || true)
[[ $edge_fpr =~ ^[0-9A-F]{40}$ ]] || die "keys/edge.fpr is not a fingerprint yet"
[ -f "$keys/edge.pgp" ] || die "keys/edge.pgp is missing"
[ "$edge_fpr" != "$stable_fpr" ] || die "keys/edge.fpr is the stable key"
[ -n "${EDGE_SIGNING_KEY:-}" ] || die "EDGE_SIGNING_KEY is empty"

GNUPGHOME=$(mktemp -d)
export GNUPGHOME
chmod 0700 "$GNUPGHOME"
trap 'gpgconf --kill all 2> /dev/null || true; rm -rf "$GNUPGHOME"' EXIT
printf '%s\n' "$EDGE_SIGNING_KEY" | gpg --batch --quiet --import 2> /dev/null || die "EDGE_SIGNING_KEY does not import"
unset EDGE_SIGNING_KEY
listing=$(gpg --batch --with-colons --list-secret-keys)
secret=$(awk -F: '$1 == "sec" {want = 1; next} want && $1 == "fpr" {print $10; want = 0}' <<< "$listing")
[ "$secret" = "$edge_fpr" ] || die "EDGE_SIGNING_KEY is not (only) the pinned edge key $edge_fpr"

SIGNING_FPR=$edge_fpr "$root/repo/sign-hook" --tree "$tree" --suite edge \
    --keyring "$keys/edge.pgp" --fpr "$edge_fpr" -- "$root/repo/signers/gpg-signer"
