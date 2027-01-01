#!/usr/bin/env bash
# Offline tests of the notarization in Scripts/release/build.sh: a request to Apple that times out is
# sent again without a second submission; a refusal stops at once. A stub package_app.sh and mock
# Xcode tools; `stapler` ends the build right after the notarization. Run by test_kit.sh.
set -euo pipefail
KIT_SOURCE=$(cd "$(dirname "$0")" && pwd)
TMP=$(mktemp -d "${TMPDIR:-/tmp}/notary-test.XXXXXX")
trap 'rm -rf "$TMP"' EXIT
unset RELEASE_T0 RELEASE_TIMING RELEASE_ARCHES
export STATE="$TMP/state" APP_IDENTITY=Test NOTARY_PROFILE=test RELEASE_SERIAL_TESTS=1
export RELEASE_NOTARY_ATTEMPTS=3 RELEASE_NOTARY_PAUSE=0
APP="$TMP/app"
mkdir -p "$STATE" "$TMP/bin" "$APP/Scripts/release"
cp "$KIT_SOURCE"/*.sh "$KIT_SOURCE"/*.swift "$APP/Scripts/release/"
printf 'APP_NAME=Demo\nBUNDLE_ID=io.bobuk.demo\n' > "$APP/release.env"
printf 'MARKETING_VERSION=1.2.3\nBUILD_NUMBER=19\n' > "$APP/version.env"
cat > "$APP/Scripts/package_app.sh" <<'STUB'
#!/usr/bin/env bash
mkdir -p "$APP_OUTPUT_DIR/Demo.app/Contents"
/usr/libexec/PlistBuddy -c 'Add :CFBundleIdentifier string io.bobuk.demo' -c 'Add :CFBundleVersion string 19' \
  -c 'Add :CFBundleShortVersionString string 1.2.3' "$APP_OUTPUT_DIR/Demo.app/Contents/Info.plist" >/dev/null
STUB
for tool in swift codesign lipo; do printf '#!/bin/sh\nexit 0\n' > "$TMP/bin/$tool"; done
# The answers to `notarytool <command>` are the lines of $STATE/<command>, one per call; then "ok".
cat > "$TMP/bin/xcrun" <<'MOCK'
#!/usr/bin/env bash
[[ "$1" == notarytool ]] || { echo "$1" >> "$STATE/calls"; exit 1; }
echo "$2" >> "$STATE/calls"
answer=$(sed -n "$(grep -cx "$2" "$STATE/calls")p" "$STATE/$2" 2>/dev/null)
case "$answer" in
  timeout) echo 'Error: HTTPError(statusCode: nil, error: Error Domain=NSURLErrorDomain Code=-1001 "The request timed out." UserInfo={})' >&2; exit 1 ;;
  503) echo 'Error: HTTP status code: 503. Service unavailable.' >&2; exit 1 ;;
  401) echo 'Error: HTTP status code: 401. Invalid credentials.' >&2; exit 69 ;;
esac
case "$2" in
  submit) echo '{"id":"sub-1","message":"Successfully uploaded file"}' ;;
  wait) [[ "$*" == *' sub-1 '* ]] || exit 1; echo "{\"id\":\"sub-1\",\"status\":\"${answer:-Accepted}\"}" ;;
  *) echo '{}' ;;
esac
MOCK
chmod +x "$TMP/bin/"* "$APP/Scripts/package_app.sh"
export PATH="$TMP/bin:$PATH"

FAILED=0
# notarize <name> <expected calls> <expected text> [<command>=<answer>,<answer>...]...
notarize() {
  local name=$1 calls=$2 text=$3 answers
  shift 3
  rm -rf "$APP/dist" "$STATE"; mkdir "$STATE"
  for answers in "$@"; do tr , '\n' <<<"${answers#*=}" > "$STATE/${answers%%=*}"; done
  (cd "$APP" && bash Scripts/release/build.sh) >"$STATE/out" 2>&1 || true
  if [[ "$(paste -sd ' ' "$STATE/calls")" != "$calls" ]] || ! grep -q "$text" "$STATE/out"; then
    echo "FAIL: $name: calls: $(paste -sd ' ' "$STATE/calls")" >&2; cat "$STATE/out" >&2; FAILED=1
  fi
}
# `stapler` in the calls: the notarization passed.
notarize 'a wait that times out' 'history submit wait wait stapler' 'Staple and check' wait=timeout
notarize 'a busy login check and submit' 'history history submit submit wait stapler' 'Staple and check' history=timeout submit=503
notarize 'Apple never answers' 'history submit wait wait wait' 'No answer about the notary submission sub-1' wait=timeout,timeout,timeout
grep -q sub-1 "$APP/dist/notarization.json" || { echo 'FAIL: the submission ID is lost' >&2; FAILED=1; }
notarize 'a rejected login' 'history' 'cannot use the Keychain profile test' history=401
notarize 'a refused app' 'history submit wait log' 'not accepted (Invalid)' wait=Invalid
[[ $FAILED -eq 0 ]] || exit 1
echo 'notary tests passed.'
