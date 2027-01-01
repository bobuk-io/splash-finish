#!/usr/bin/env bash
# Offline tests of the notarization in Scripts/release/build.sh: a request to Apple that times out is
# sent again without a second submission; a refusal stops at once; the preflight selects the store of
# the credentials and every later request keeps it. A stub package_app.sh and mock Xcode tools;
# `stapler` ends the build right after the notarization. HOME is temporary. Run by test_kit.sh.
set -euo pipefail
KIT_SOURCE=$(cd "$(dirname "$0")" && pwd)
TMP=$(mktemp -d "${TMPDIR:-/tmp}/notary-test.XXXXXX")
trap 'rm -rf "$TMP"' EXIT
unset RELEASE_T0 RELEASE_TIMING RELEASE_ARCHES
export STATE="$TMP/state" APP_IDENTITY=Test NOTARY_PROFILE=test RELEASE_SERIAL_TESTS=1
export RELEASE_NOTARY_ATTEMPTS=3 RELEASE_NOTARY_PAUSE=0
export HOME="$TMP/home folder"
APP="$TMP/app"
mkdir -p "$HOME" "$STATE" "$TMP/bin" "$APP/Scripts/release"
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
# $STATE/args has every call in full, its arguments joined by "|", without the temporary folder of the ZIP.
cat > "$TMP/bin/xcrun" <<'MOCK'
#!/usr/bin/env bash
[[ "$1" == notarytool ]] || { echo "$1" >> "$STATE/calls"; exit 1; }
echo "$2" >> "$STATE/calls"
(IFS='|'; echo "$*") | sed 's,|[^|]*/Notarize.zip,|Notarize.zip,' >> "$STATE/args"
answer=$(sed -n "$(grep -cx "$2" "$STATE/calls")p" "$STATE/$2" 2>/dev/null)
case "$answer" in
  timeout) echo 'Error: HTTPError(statusCode: nil, error: Error Domain=NSURLErrorDomain Code=-1001 "The request timed out." UserInfo={})' >&2; exit 1 ;;
  503) echo 'Error: HTTP status code: 503. Service unavailable.' >&2; exit 1 ;;
  401) echo 'Error: HTTP status code: 401. Invalid credentials.' >&2; exit 69 ;;
  missing) echo 'Error: No Keychain password item found for profile: test' >&2; exit 69 ;;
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
# An expected call is a notarytool command with the login Keychain, `<command>/legacy` is one
# without --keychain; the arguments are compared in full.
notarize() {
  local name=$1 calls=$2 text=$3 answers call auth store
  shift 3
  : > "$TMP/args"
  for call in $calls; do
    [[ "$call" != stapler ]] || continue
    auth='--keychain-profile|test' store='legacy store, without --keychain'
    if [[ "$call" != */legacy ]]; then
      auth+="|--keychain|$HOME/Library/Keychains/login.keychain-db" store='login Keychain'
    fi
    case "${call%/legacy}" in
      history) echo "notarytool|history|$auth|--output-format|json" ;;
      submit) echo "notarytool|submit|$auth|Notarize.zip|--output-format|json" ;;
      wait) echo "notarytool|wait|$auth|sub-1|--output-format|json" ;;
      log) echo "notarytool|log|$auth|sub-1" ;;
    esac >> "$TMP/args"
  done
  calls=${calls//\/legacy/}
  rm -rf "$APP/dist" "$STATE"; mkdir "$STATE"
  for answers in "$@"; do tr , '\n' <<<"${answers#*=}" > "$STATE/${answers%%=*}"; done
  (cd "$APP" && bash Scripts/release/build.sh) >"$STATE/out" 2>&1 || true
  if [[ "$(paste -sd ' ' "$STATE/calls")" != "$calls" ]] || ! grep -q "$text" "$STATE/out" \
    || ! diff "$TMP/args" "$STATE/args" >&2; then
    echo "FAIL: $name: calls: $(paste -sd ' ' "$STATE/calls")" >&2; cat "$STATE/out" >&2; FAILED=1
  fi
  # A release that passed the preflight says which store it uses.
  if [[ "$calls" == *submit* ]] && ! grep -qxF "Notary credentials: $store" "$STATE/out"; then
    echo "FAIL: $name: the store '$store' is not printed" >&2; cat "$STATE/out" >&2; FAILED=1
  fi
}
# `stapler` in the calls: the notarization passed.
notarize 'a wait that times out' 'history submit wait wait stapler' 'Staple and check' wait=timeout
notarize 'a busy login check and submit' 'history history submit submit wait stapler' 'Staple and check' history=timeout submit=503
notarize 'Apple never answers' 'history submit wait wait wait' 'No answer about the notary submission sub-1' wait=timeout,timeout,timeout
grep -q sub-1 "$APP/dist/notarization.json" || { echo 'FAIL: the submission ID is lost' >&2; FAILED=1; }
notarize 'a rejected login' 'history' 'cannot use the Keychain profile test (login Keychain)' history=401
notarize 'a refused app' 'history submit wait log' 'not accepted (Invalid)' wait=Invalid
# The legacy store only when the login Keychain has no such profile, and then to the end.
notarize 'a profile only in the legacy store' \
  'history history history/legacy history/legacy submit/legacy submit/legacy wait/legacy wait/legacy log/legacy' \
  'not accepted (Invalid)' history=timeout,missing,timeout submit=503 wait=timeout,Invalid
notarize 'no profile at all' 'history history/legacy' 'cannot use the Keychain profile test (legacy store' history=missing,missing
# After the preflight a missing profile is an error like any other.
notarize 'a profile lost before submit' 'history submit' 'Cannot submit Demo' submit=missing
notarize 'a profile lost before wait' 'history submit wait' 'No answer about the notary submission sub-1' wait=missing
notarize 'a profile lost before log' 'history submit wait log' 'not accepted (Invalid)' wait=Invalid log=missing
[[ $FAILED -eq 0 ]] || exit 1
echo 'notary tests passed.'
