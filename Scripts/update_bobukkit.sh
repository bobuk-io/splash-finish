#!/usr/bin/env bash
# Copy BobukKit into this app from a fresh clone of the kit, so no sibling checkout is needed:
# Vendor/BobukKit and, for an app with release.env, Scripts/release and the entry points.
#   Scripts/update_bobukkit.sh [ref]          copy the kit at ref (default main), then check
#   Scripts/update_bobukkit.sh --check [ref]  only check the copies against the kit at ref
# BOBUKKIT_REPO is the kit to clone (default https://github.com/bobuk-io/BobukKit.git); a
# local checkout works too.
set -euo pipefail
APP=$(cd "$(dirname "$0")/.." && pwd -P)
CHECK=false
if [[ ${1:-} == --check ]]; then CHECK=true; shift; fi
[[ $# -le 1 ]] || { echo 'Usage: Scripts/update_bobukkit.sh [--check] [ref]' >&2; exit 2; }
REF=${1:-main}
REPO=${BOBUKKIT_REPO:-https://github.com/bobuk-io/BobukKit.git}
TMP=$(mktemp -d "${TMPDIR:-/tmp}/bobukkit-update.XXXXXX")
trap 'rm -rf "$TMP"' EXIT
git clone --quiet --no-checkout "$REPO" "$TMP/BobukKit"
git -C "$TMP/BobukKit" -c advice.detachedHead=false checkout --quiet "$REF" 2>/dev/null \
    || git -C "$TMP/BobukKit" -c advice.detachedHead=false checkout --quiet "origin/$REF"
$CHECK || bash "$TMP/BobukKit/Scripts/sync.sh" "$APP"
bash "$TMP/BobukKit/Scripts/sync.sh" --check "$APP"
