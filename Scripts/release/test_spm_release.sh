#!/usr/bin/env bash
# Offline tests of the release scripts in an app that pins BobukKit with SwiftPM: doctor.sh,
# release.sh (tests, both architectures, signing, install), package_app.sh, release_next.sh and the
# Sparkle tools use only the revision of Package.resolved, and any mismatch stops them before a
# command that signs, installs or publishes. The managed scripts are unchanged copies; mocks stand
# for swift and git (spm_fixture.sh), Xcode's tools, Keychain, GitHub and `open`. Run by test_kit.sh.
set -euo pipefail
KIT_SOURCE=$(cd "$(dirname "$0")" && pwd)
TMP=$(mktemp -d "${TMPDIR:-/tmp}/spm-release.XXXXXX")
TMP=$(cd "$TMP" && pwd -P)
trap 'rm -rf "$TMP"' EXIT
STATE="$TMP/state"
unset SPARKLE_BIN RELEASE_T0 RELEASE_TIMING RELEASE_FEED_URL RELEASE_SERIAL_TESTS RELEASE_ARCHES ARCHES CM_DEPLOY_COMMIT \
  APP_IDENTITY NOTARY_PROFILE SIGNING_MODE APP_OUTPUT_DIR
# shellcheck source=spm_fixture.sh
source "$KIT_SOURCE/spm_fixture.sh"
fixture_init "$TMP"
BIN="$TMP/bin"
mkdir -p "$BIN" "$TMP/sparkle" "$TMP/archive/bin"
for tool in codesign spctl open security gh curl; do
  printf '#!/usr/bin/env bash\necho "%s $*" >> "$STATE/calls.log"\n' "$tool" > "$BIN/$tool"
done
cat >> "$BIN/security" <<'MOCK'
echo '  1) 1111111111111111111111111111111111111111 "Developer ID Application: Test (ABCDE12345)"'
MOCK
cat >> "$BIN/gh" <<'MOCK'
case "$*" in
  *commits/main*) "$REAL_GIT" rev-parse HEAD ;;
  *releases/latest*) echo '{"status":"404"}'; exit 1 ;;
  *releases\?per_page*) ;;
  *full_name*) echo ok ;;
  *) exit 1 ;;
esac
MOCK
cat >> "$BIN/curl" <<'MOCK'
while [[ "$1" != -o ]]; do shift; done
case "${*: -1}" in
  *Sparkle*) cp "$SPARKLE_ARCHIVE" "$2" ;;
  *) : > "$2"; printf 404 ;;
esac
MOCK
cat > "$BIN/xcrun" <<'MOCK'
#!/usr/bin/env bash
echo "xcrun $*" >> "$STATE/calls.log"
case "$*" in
  notarytool\ submit*) echo '{"id":"test"}' ;;
  notarytool\ wait*) echo '{"status":"Accepted","id":"test"}' ;;
esac
MOCK
cat > "$BIN/lipo" <<'MOCK'
#!/usr/bin/env bash
case "$1" in
  -create) for last; do :; done; shift; while [[ "$1" != -output ]]; do cat "$1"; shift; done > "$last" ;;
  -archs) tr '\n' ' ' < "$2" ;;
  *) grep -qx "$3" "$1" ;;
esac
MOCK
printf '#!/bin/sh\necho test-key\n' > "$TMP/sparkle/generate_keys"
printf '#!/bin/sh\nfor last; do :; done\nprintf "<sparkle:version>19</sparkle:version>\\n" > "$last/appcast.xml"\n' > "$TMP/sparkle/generate_appcast"
chmod +x "$BIN"/* "$TMP/sparkle"/*
printf '# 2.10.1\n' > "$TMP/archive/CHANGELOG"; cp "$TMP/sparkle"/* "$TMP/archive/bin/"
tar -cJf "$TMP/Sparkle.tar.xz" -C "$TMP/archive" .
export SPARKLE_MOCK="$TMP/sparkle" SPARKLE_ARCHIVE="$TMP/Sparkle.tar.xz" RELEASE_SITE_DEPLOY=''
export RELEASE_SPARKLE_URL=https://sparkle.invalid/Sparkle.tar.xz RELEASE_SITE_URL=https://site.invalid
RELEASE_SPARKLE_SHA256=$(shasum -a 256 "$SPARKLE_ARCHIVE" | cut -d' ' -f1); export RELEASE_SPARKLE_SHA256
export PATH="$FIXTURE_BIN:$BIN:$PATH"

fail() { echo "FAIL: $*" >&2; cat "$STATE/out" "$STATE/calls.log" >&2 2>/dev/null || true; exit 1; }
# The app at revision A; main is already at B, so a new cycle or an unlocked resolution would show.
KIT="$TMP/kit"; fixture_kit "$KIT"; A=$(git -C "$KIT" rev-parse HEAD)
APP="$TMP/app"; fixture_app "$APP"
cat >> "$APP/release.env" <<ENV
APP_EXECUTABLE=Demo
INSTALL_DIR="$TMP/Applications"
GITHUB_REPO=test-org/demo
LANDING_SLUG=demo
SPARKLE_ACCOUNT=io.bobuk.demo
SPARKLE_PUBLIC_KEY=test-key
PACKAGE_ICON=Scripts/icon
PACKAGE_RESOURCES=LICENSE
ENV
echo license > "$APP/LICENSE"
printf '#!/bin/sh\necho icon > "$1"\n' > "$APP/Scripts/icon"; chmod +x "$APP/Scripts/icon"
mkdir -p "$APP/docs/releases"; echo Notes > "$APP/docs/releases/v1.2.3.md"
cp "$KIT/ReleaseKit/entry/update_bobukkit.sh" "$APP/Scripts/"
bash "$APP/Scripts/update_bobukkit.sh" >"$STATE/out" 2>&1 || fail 'no first cycle'
git init -q "$APP"; git -C "$APP" add -A; git -C "$APP" commit -q -m app
B=$(fixture_advance "$KIT" B)
[[ "$A" != "$B" ]] || fail 'no second revision'
LOCK=$(shasum "$APP/Package.resolved")

in_order() {
  local pattern line=0 found
  for pattern in "$@"; do
    found=$(tail -n "+$((line + 1))" "$STATE/calls.log" | grep -n -m1 -E -- "$pattern" | cut -d: -f1) || fail "missing in order: $pattern"
    line=$((line + found))
  done
}
run() { : > "$STATE/calls.log"; (cd "$APP" && bash "$@") >"$STATE/out" 2>&1; }
# Every resolution is locked, no new cycle started, and the app is as it was.
only_locked() {
  ! grep '^swift .* resolve' "$STATE/calls.log" | grep -v -- '--force-resolved-versions' || fail "$1 resolved without the lock"
  ! grep -Eq '^(build|test) uses ' "$STATE/calls.log" || ! grep -E '^(build|test) uses ' "$STATE/calls.log" | grep -v " uses $A locked=true" \
    || fail "$1 did not use $A"
  ! grep -q '^fetch git clone --quiet --no-checkout' "$STATE/calls.log" || fail "$1 started a new cycle"
  [[ "$(shasum "$APP/Package.resolved")" == "$LOCK" && -z "$(git -C "$APP" status --porcelain)" ]] || fail "$1 changed the app"
}

# doctor.sh: the dependencies before any other question; the Sparkle artifact of the locked resolution.
echo 2.10.1 > "$STATE/spm_version"
run Scripts/release/doctor.sh || fail 'doctor.sh'
grep -q "^  ok    BobukKit 0.0.0-A ${A:0:12}: " "$STATE/out" && grep -q '^DOCTOR: ready$' "$STATE/out" || fail 'doctor.sh is not ready'
grep -q '(SwiftPM artifact)$' "$STATE/out" || fail 'doctor.sh did not take the SwiftPM artifact'
in_order '^swift package .* resolve --force-resolved-versions$' '^security ' '^xcrun notarytool history'
only_locked doctor.sh
# The Sparkle archive when the artifact is another version.
rm -rf "$APP/.build/artifacts"; echo 2.9.0 > "$STATE/spm_version"
run Scripts/release/doctor.sh || fail 'doctor.sh with the archive'
grep -q '(downloaded archive)$' "$STATE/out" || fail 'doctor.sh did not download the archive'
only_locked 'the Sparkle fallback'
rm -rf "$APP/.build/sparkle-tools"; echo 2.10.1 > "$STATE/spm_version"

# release.sh, from clean scratch directories.
rm -rf "$APP/.build"
run Scripts/release.sh || fail 'release.sh'
grep -q '^RELEASE_READY: ' "$STATE/out" && grep -q '^INSTALLED_AND_RUNNING: ' "$STATE/out" || fail 'release.sh is not ready'
in_order '--scratch-path [^ ]*/app/.build .* resolve --force-resolved-versions$' '/app/.build/release-tests .* resolve --force-resolved-versions$' \
  '^security ' '^xcrun notarytool history' "^build uses $A locked=true arm64\$" "^build uses $A locked=true x86_64\$" '^codesign --force' \
  '^xcrun notarytool submit' '^xcrun notarytool wait' '^open '
grep -q "^test uses $A locked=true" "$STATE/calls.log" || fail 'release.sh did not test A'
grep -q '^swift test --scratch-path [^ ]*/release-tests --force-resolved-versions$\|^swift test --scratch-path [^ ]*/release-tests --force-resolved-versions --no-parallel$' "$STATE/calls.log" \
  || fail 'the release tests are not locked'
only_locked release.sh
APP_CONTENTS="$APP/dist/Demo.app/Contents"
[[ "$(cat "$APP_CONTENTS/MacOS/Demo")" == arm64$'\n'x86_64 && -f "$APP_CONTENTS/Resources/LICENSE" ]] || fail 'the bundle is not universal'
echo 'locked release tests passed.'

# --- A mismatch stops every command before it signs, installs or publishes ------------------------------
GOOD="$TMP/good"; cp -R "$APP" "$GOOD"
tree() { (cd "$1" && find . \( -path ./.git -o -path ./.build -o -path ./dist -o -path ./build \) -prune -o -type f -exec shasum {} + | LC_ALL=C sort -k2); }
JOBS=() FAILED=0
finish() { local pid; for pid in ${JOBS[@]+"${JOBS[@]}"}; do wait "$pid" || FAILED=1; done; JOBS=(); }
stops() { # name, expected text, commands in the copy
  [[ ${#JOBS[@]} -lt 6 ]] || finish
  (
    APP="$TMP/stop-$1"; STATE="$TMP/state-$1"; mkdir "$STATE"; echo "$KIT" > "$STATE/origin"; export STATE
    cp -R "$GOOD" "$APP"; rm -rf "$APP/dist"
    (cd "$APP" && eval "$3"); before=$(tree "$APP")
    for command in Scripts/release/doctor.sh Scripts/release.sh 'Scripts/package_app.sh release' 'Scripts/update_bobukkit.sh --check'; do
      # shellcheck disable=SC2086
      if APP_IDENTITY='Developer ID Application: Test' run $command; then fail "$1: $command passed"; fi
      grep -qE -- "$2" "$STATE/out" || fail "$1: $command did not say \"$2\""
      ! grep -Eq '^(codesign|xcrun|security|open|gh|curl|swift (build|test)) ?|^fetch git clone --quiet --no-checkout' "$STATE/calls.log" || fail "$1: $command went on"
      [[ "$(tree "$APP")" == "$before" ]] || fail "$1: $command changed a file"
      [[ ! -e "$APP/dist/Demo.app" && ! -e "$APP/build/Demo.app" ]] || fail "$1: $command made a bundle"
    done
    rm -rf "$APP"
  ) & JOBS+=($!)
}
checkout=.build/checkouts/BobukKit
stops missing-lock 'Package.resolved is missing' 'rm Package.resolved'
stops corrupt-lock 'Package.resolved is malformed' 'echo "{" >> Package.resolved'
stops wrong-source 'pins BobukKit from another source' 'sed -i.bak "s@bobuk-io/BobukKit.git@someone/BobukKit.git@" Package.resolved; rm Package.resolved.bak'
stops local-package 'local path|cannot read Package.swift' 'sed -i.bak "s@url: \"[^\"]*BobukKit.git\", branch: \"main\"@path: \"../BobukKit\"@" Package.swift; rm Package.swift.bak'
stops edited-package 'swift package edit' 'mkdir -p Packages/BobukKit'
stops other-checkout 'not at the locked' "git -C $checkout fetch -q '$KIT' main; git -C $checkout checkout -q --detach FETCH_HEAD; : > \"\$STATE/resolve_keeps_checkout\""
stops dirty-checkout 'has local changes' "echo x >> $checkout/VERSION"
stops changed-file 'common.sh|differ from the locked' 'echo "# x" >> Scripts/release/common.sh'
stops deleted-file 'icon.sh' 'rm Scripts/release/icon.sh'
stops no-dependency-script 'dependency\.sh' 'rm Scripts/release/dependency.sh'
stops extra-file 'extra.sh' 'echo x > Scripts/release/extra.sh'
stops changed-entry 'Scripts/check.sh differs' 'echo "# x" >> Scripts/check.sh'
stops missing-entry 'Scripts/publish.sh is missing' 'rm Scripts/publish.sh'
finish
[[ $FAILED -eq 0 ]] || fail 'a mismatch did not stop the release'

# release_next.sh with a clean, landed commit but a changed checkout: no build, no GitHub release.
echo x >> "$APP/$checkout/VERSION"
if run Scripts/release_next.sh; then fail 'release_next.sh passed with a changed checkout'; fi
grep -q 'has local changes' "$STATE/out" || fail 'release_next.sh did not name the checkout'
! grep -Eq '^(codesign|xcrun|open) |^gh release|^swift (build|test)' "$STATE/calls.log" || fail 'release_next.sh went on'
git -C "$APP/$checkout" checkout -q -f
# A build that changes the lock is not signed; tests that change the package are not installed.
printf 'echo >> "%s/Package.resolved"\n' "$APP" > "$STATE/on_build"
if run Scripts/package_app.sh release; then fail 'packaged after the build changed the lock'; fi
if APP_IDENTITY='Developer ID Application: Test' run Scripts/release.sh; then fail 'released after the build changed the lock'; fi
! grep -Eq '^(codesign|open) |^xcrun notarytool submit' "$STATE/calls.log" || fail 'signed after the build changed the lock'
rm "$STATE/on_build"; git -C "$APP" checkout -q Package.resolved
printf 'echo x >> "%s/.build/release-tests/checkouts/BobukKit/VERSION"\n' "$APP" > "$STATE/on_test"
if APP_IDENTITY='Developer ID Application: Test' run Scripts/release.sh; then fail 'installed after the tests changed the package'; fi
grep -q 'Nothing was installed or published' "$STATE/out" && ! grep -q '^open ' "$STATE/calls.log" || fail 'installed after the tests changed the package'
echo 'SPM_RELEASE_TESTS_PASSED'
