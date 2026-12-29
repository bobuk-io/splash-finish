#!/usr/bin/env bash
# Builds a debug app for this Mac's architecture in a temporary folder, ad-hoc signed, and runs
# test_packaged_resources.py on exactly that bundle. Installs and opens nothing.
set -euo pipefail

root=$(cd "$(dirname "$0")/.." && pwd -P)
output=$(mktemp -d "${TMPDIR:-/tmp}/splash-package.XXXXXX")
trap 'rm -rf "$output"' EXIT

ARCHES=$(uname -m) APP_OUTPUT_DIR="$output" SIGNING_MODE=adhoc bash "$root/Scripts/package_app.sh" debug
python3 "$root/Tests/test_packaged_resources.py" "$output/Splash Finish.app"
echo "PACKAGED_RESOURCES_PASSED"
