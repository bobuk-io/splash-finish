#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# Adapted from dimillian/skills; see THIRD_PARTY_NOTICES.md for license terms.
#
# Build, sign, notarize, staple and check a universal release, write the ZIP, the checksums
# and (with Sparkle) the signed appcast to dist/, then install the release in INSTALL_DIR and
# restart it. Publishing is a separate step: Scripts/release/publish.sh. APP_IDENTITY and
# NOTARY_PROFILE are optional: signing_defaults (common.sh) takes the one Developer ID
# Application identity of the Keychain and the notarytool profile `ting`. The preflight selects
# the store of that profile (select_notary_store); every later request uses the same one.
#
# The full test suite runs in the background, in its own scratch path, while the app builds
# and Apple notarizes it. Nothing is installed or published unless the tests pass.
# Set RELEASE_SERIAL_TESTS=1 to run the tests first instead.
source "$(dirname "$0")/common.sh"
read_version

[[ $# -eq 0 ]] || die "Usage: Scripts/release.sh (it takes no arguments)"
TESTS_SCRATCH="$ROOT/.build/release-tests"
if [[ "$KIT_MODE" == pinned ]]; then
  # Before the tests, the build and anything that signs: both scratch directories get exactly
  # the versions of Package.resolved.
  stage "Dependencies: BobukKit of Package.resolved"
  locked_kit && locked_kit "$TESTS_SCRATCH" || die "The dependencies do not match Package.resolved."
fi
signing_defaults
mkdir -p "$DIST"
WORK=$(mktemp -d "${TMPDIR:-/tmp}/release-notary.XXXXXX")
TESTS_PID=""
cleanup() {
  if [[ -n "$TESTS_PID" ]] && kill -0 "$TESTS_PID" 2>/dev/null; then kill "$TESTS_PID" 2>/dev/null || true; fi
  rm -rf "$WORK"
}
trap cleanup EXIT

# notary <output file> <notarytool command> [arguments]: one request to Apple's notary service.
# A network error or an overloaded server (a timeout, HTTP 429 or 5xx) is tried again, up to
# RELEASE_NOTARY_ATTEMPTS times; any other error, like a rejected login, fails at once.
NOTARY_ATTEMPTS=${RELEASE_NOTARY_ATTEMPTS:-10} NOTARY_PAUSE=${RELEASE_NOTARY_PAUSE:-15}
NOTARY_TRANSIENT='NSURLErrorDomain Code=-(1001|1003|1004|1005|1006|1009|1200) '
NOTARY_TRANSIENT+='|HTTPClientError\.(connectTimeout|readTimeout|deadlineExceeded|remoteConnectionClosed)'
NOTARY_TRANSIENT+='|(HTTP status code: |statusCode: (Optional\()?)(429|5[0-9][0-9])|temporary gateway timeout'
notary() {
  local out=$1 command=$2 err="$WORK/notarytool.err" attempt
  shift 2
  for ((attempt = 1; ; attempt++)); do
    if xcrun notarytool "$command" "${NOTARY_AUTH[@]}" "$@" >"$out" 2>"$err"; then return 0; fi
    cat "$out" >>"$err"
    if ! grep -Eq "$NOTARY_TRANSIENT" "$err"; then cat "$err" >&2; return 1; fi
    if ((attempt >= NOTARY_ATTEMPTS)); then
      cat "$err" >&2
      note "Apple did not answer notarytool $command in $attempt attempts." >&2
      return 1
    fi
    note "Apple did not answer notarytool $command (attempt $attempt of $NOTARY_ATTEMPTS); again in $NOTARY_PAUSE s."
    sleep "$NOTARY_PAUSE"
  done
}

stage "Preflight: $APP_NAME $MARKETING_VERSION ($BUILD_NUMBER)"
signing_summary
# Credentials stay inside Keychain; check them before an expensive build.
select_notary_store "$WORK/notarytool.err" notary "$WORK/history.json" history --output-format json \
  || die "notarytool cannot use the Keychain profile $NOTARY_PROFILE ($NOTARY_STORE)."
echo "Notary credentials: $NOTARY_STORE"
if [[ -n "$GITHUB_REPO" || -n "$SPARKLE_ACCOUNT" ]]; then
  [[ -f "$NOTES" ]] || die "Write the release notes $NOTES first."
fi
if [[ -n "$SPARKLE_ACCOUNT" ]]; then
  # Find the Sparkle tools once; the exported SPARKLE_BIN serves both appcast.sh runs.
  sparkle_tools
  note "Sparkle tools: $SPARKLE_BIN ($SPARKLE_SOURCE)"
  bash "$KIT/appcast.sh" --check
fi

TEST_LOG="$DIST/tests.log"
TEST_COMMAND=(swift test --scratch-path "$TESTS_SCRATCH" ${SWIFT_LOCKED[@]+"${SWIFT_LOCKED[@]}"})
# shellcheck disable=SC2206
if [[ -n "$TEST_ARGS" ]]; then TEST_COMMAND+=($TEST_ARGS); fi
# swift test, then the app's other suites (EXTRA_TESTS, run with bash -c).
run_tests() {
  "${TEST_COMMAND[@]}" || return 1
  if [[ -n "$EXTRA_TESTS" ]]; then bash -c "$EXTRA_TESTS" || return 1; fi
}
if [[ "${RELEASE_SERIAL_TESTS:-0}" == 1 ]]; then
  stage "Tests"
  run_tests </dev/null >"$TEST_LOG" 2>&1 || { tail -40 "$TEST_LOG" >&2; die "Tests failed; see $TEST_LOG."; }
else
  stage "Tests started in the background (log: dist/tests.log)"
  # No terminal for the tests: a test that starts an interactive shell must not stop on SIGTTOU.
  run_tests </dev/null >"$TEST_LOG" 2>&1 &
  TESTS_PID=$!
fi

stage "Build universal app ($ARCHES)"
ARCHES="$ARCHES" SIGNING_MODE=developer-id APP_IDENTITY="$APP_IDENTITY" APP_OUTPUT_DIR="$DIST" \
  "$ROOT/Scripts/package_app.sh" release
[[ -d "$APP_BUNDLE" ]] || die "Scripts/package_app.sh did not create $APP_BUNDLE."

stage "Check the signed bundle"
codesign --verify --deep --strict --verbose=2 "$APP_BUNDLE"
# One architecture per call: newer lipo refuses several after -verify_arch.
for ARCH in $ARCHES; do lipo "$APP_BUNDLE/Contents/MacOS/$APP_EXECUTABLE" -verify_arch "$ARCH"; done
ID=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$APP_BUNDLE/Contents/Info.plist")
SHORT=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$APP_BUNDLE/Contents/Info.plist")
BUILD=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$APP_BUNDLE/Contents/Info.plist")
[[ "$ID" == "$BUNDLE_ID" ]] || die "The bundle identifier is $ID, not $BUNDLE_ID."
[[ "$SHORT" == "$MARKETING_VERSION" && "$BUILD" == "$BUILD_NUMBER" ]] \
  || die "The bundle is $SHORT ($BUILD), version.env says $MARKETING_VERSION ($BUILD_NUMBER)."
run_bundle_check "$APP_BUNDLE"
swift "$KIT/check_privacy.swift" "$APP_BUNDLE"

stage "Notarize (Apple)"
/usr/bin/ditto --norsrc -c -k --keepParent "$APP_BUNDLE" "$WORK/Notarize.zip"
# Submit and wait apart: a request that times out while Apple works is asked again about the same
# submission. dist/notarization.json keeps its ID until the answer replaces it.
notary "$DIST/notarization.json" submit "$WORK/Notarize.zip" --output-format json \
  || die "Cannot submit $APP_NAME for notarization."
SUBMISSION=$(/usr/bin/plutil -extract id raw -o - "$DIST/notarization.json") \
  || die "notarytool submit gave no submission ID; see dist/notarization.json."
note "Notary submission: $SUBMISSION"
notary "$WORK/wait.json" wait "$SUBMISSION" --output-format json \
  || die "No answer about the notary submission $SUBMISSION."
mv "$WORK/wait.json" "$DIST/notarization.json"
STATUS=$(/usr/bin/plutil -extract status raw -o - "$DIST/notarization.json") || STATUS="no status"
if [[ "$STATUS" != "Accepted" ]]; then
  notary "$DIST/notarization-log.json" log "$SUBMISSION" || true
  die "Notarization was not accepted ($STATUS). See dist/notarization-log.json."
fi

stage "Staple and check Gatekeeper"
xcrun stapler staple "$APP_BUNDLE"
xcrun stapler validate "$APP_BUNDLE"
codesign --verify --deep --strict --verbose=2 "$APP_BUNDLE"
spctl --assess --type execute --verbose=2 "$APP_BUNDLE"
swift "$KIT/check_privacy.swift" "$APP_BUNDLE"

stage "Archive"
rm -f "$ZIP"
/usr/bin/ditto --norsrc -c -k --keepParent "$APP_BUNDLE" "$ZIP"
(cd "$DIST" && shasum -a 256 "$ARCHIVE" >"$CHECKSUMS_FILE")
if [[ -n "$SPARKLE_ACCOUNT" ]]; then
  stage "Sign the appcast (Sparkle)"
  # Sign the final archive. Do not modify the ZIP after this point.
  bash "$KIT/appcast.sh"
fi

if [[ -n "$TESTS_PID" ]]; then
  stage "Wait for the tests"
  if ! wait "$TESTS_PID"; then
    TESTS_PID=""
    tail -40 "$TEST_LOG" >&2
    die "Tests failed; see $TEST_LOG. Nothing was installed or published."
  fi
  TESTS_PID=""
fi
if grep -q 'warning:' "$TEST_LOG"; then note "The tests printed compiler warnings; see $TEST_LOG."; fi

check_kit && check_kit "$TESTS_SCRATCH" || die "The dependencies changed during the release. Nothing was installed or published."
stage "Install in $INSTALL_DIR and restart"
bash "$KIT/install.sh" "$APP_BUNDLE"
echo "RELEASE_READY: $ZIP"
