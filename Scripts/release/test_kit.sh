#!/usr/bin/env bash
# Offline tests of the release kit: a temporary app tree with a local bare origin, a stub build,
# publish and cask, and mock gh, curl and cm. PATH holds only the mocks and the system folders,
# so a real cm, npm or gh never runs. They never touch the real repository, GitHub, the tap,
# the landing site, Keychain or the installed apps.
#   Scripts/release/test_kit.sh
set -euo pipefail
KIT_SOURCE=$(cd "$(dirname "$0")" && pwd)
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
REAL_GIT=$(command -v git)
export HOME="$TMP/home" GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL="$TMP/gitconfig"
export GIT_AUTHOR_NAME=Test GIT_AUTHOR_EMAIL=test@example.invalid
export GIT_COMMITTER_NAME=Test GIT_COMMITTER_EMAIL=test@example.invalid
mkdir -p "$HOME" "$TMP/bin" "$TMP/cmbin" "$TMP/docbin" "$TMP/sparkle"
printf '[init]\n\tdefaultBranch = main\n[commit]\n\tgpgsign = false\n' > "$GIT_CONFIG_GLOBAL"
export STATE="$TMP/state" RELEASE_SITE_URL=https://site.invalid RELEASE_FEED_WAIT=0 RELEASE_FEED_INTERVAL=0
export REAL_GIT
unset $("$REAL_GIT" rev-parse --local-env-vars) GIT_CONFIG_SYSTEM RELEASE_T0 RELEASE_TIMING SPARKLE_BIN \
  RELEASE_SITE_DEPLOY RELEASE_FEED_URL
# An inherited LANDING must never be used: it points at a sentinel checkout.
SENTINEL="$TMP/sentinel"
"$REAL_GIT" init -q "$SENTINEL" && "$REAL_GIT" -C "$SENTINEL" commit -q --allow-empty -m sentinel
SENTINEL_HEAD=$("$REAL_GIT" -C "$SENTINEL" rev-parse HEAD)
export LANDING="$SENTINEL"
fail() { echo "FAIL: $*" >&2; for f in out err calls.log; do echo "--- $f" >&2; cat "$STATE/$f" >&2 2>/dev/null || true; done; exit 1; }

# Mocks record their calls in $STATE/calls.log.
cat > "$TMP/bin/git" <<'MOCK'
#!/usr/bin/env bash
echo "git[$(basename "$PWD")] $*" >> "$STATE/calls.log"
exec "$REAL_GIT" "$@"
MOCK
cat > "$TMP/bin/gh" <<'MOCK'
#!/usr/bin/env bash
set -euo pipefail
echo "gh $*" >> "$STATE/calls.log"
[[ ! -e "$STATE/gh_fail" ]] || { echo 'gh: network error' >&2; exit 1; }
if [[ $# -eq 5 && "$1 $2 $3 $4" == 'api --paginate repos/test-org/demo/releases?per_page=100 --jq' ]]; then
  # releases.json holds the pages of the API; --paginate applies the filter to each page.
  jq -c '.[]' "$STATE/releases.json" | while IFS= read -r page; do jq -r "$5" <<<"$page"; done
  exit 0
fi
case "$*" in
  'api repos/test-org/demo/releases/latest')
    if [[ -s "$STATE/latest" ]]; then jq -n --arg t "$(cat "$STATE/latest")" '{tag_name:$t}'
    else echo '{"status":"404"}'; exit 1; fi ;;
  'api repos/bobuk-io/homebrew-tap/contents/Casks/demo.rb')
    [[ ! -e "$STATE/cask_fail" ]] || { echo '{"status":"500"}'; exit 1; }
    if [[ -f "$STATE/cask.rb" ]]; then jq -n --arg c "$(base64 < "$STATE/cask.rb")" '{sha:"tap-sha",content:$c}'
    else echo '{"status":"404"}'; exit 1; fi ;;
  'api repos/test-org/demo --jq .full_name'|'api repos/bobuk-io/homebrew-tap --jq .full_name') echo ok ;;
  *) echo "Unexpected gh call: $*" >&2; exit 1 ;;
esac
MOCK
# The site feed is $STATE/site.xml, the feed of the latest GitHub release $STATE/github.xml.
cat > "$TMP/bin/curl" <<'MOCK'
#!/usr/bin/env bash
echo "curl ${*: -1}" >> "$STATE/calls.log"
[[ ! -e "$STATE/curl_fail" ]] || { printf 000; exit 7; }
while [[ "$1" != -o ]]; do shift; done
case "${*: -1}" in
  https://site.invalid/apps/demo/appcast.xml\?v=*) feed=site.xml ;;
  https://github.com/test-org/demo/releases/latest/download/appcast.xml\?v=*) feed=github.xml ;;
  *) echo "Unexpected curl call: $*" >&2; exit 1 ;;
esac
if [[ -f "$STATE/$feed" ]]; then cp "$STATE/$feed" "$2"; printf 200; else : > "$2"; printf 404; fi
MOCK
cat > "$TMP/cmbin/cm" <<'MOCK'
#!/usr/bin/env bash
echo "cm $*" >> "$STATE/calls.log"
[[ ! -e "$STATE/cm_fail" ]]
MOCK
# Only doctor.sh gets these: Xcode, Keychain and Sparkle tools that always answer "ok".
for tool in swift xcrun codesign lipo ditto security; do printf '#!/bin/sh\nexit 0\n' > "$TMP/docbin/$tool"; done
printf '#!/bin/sh\necho "  1) ABC \\"Developer ID Application: Test\\""\n' > "$TMP/docbin/security"
printf '#!/bin/sh\necho test-key\n' > "$TMP/sparkle/generate_keys"
printf '#!/bin/sh\nexit 0\n' > "$TMP/sparkle/generate_appcast"
ln -s "$(command -v bash)" "$TMP/bin/bash"
ln -s "$(command -v jq)" "$TMP/bin/jq"
chmod +x "$TMP/bin/"* "$TMP/cmbin/"* "$TMP/docbin/"* "$TMP/sparkle/"*
SYSTEM_PATH=/usr/bin:/bin:/usr/sbin:/sbin
NO_CM_PATH="$TMP/bin:$SYSTEM_PATH"
export PATH="$TMP/bin:$TMP/cmbin:$SYSTEM_PATH"
! command -v npm >/dev/null || fail "npm is in the test PATH: $(command -v npm)"
[[ "$(command -v cm)" == "$TMP/cmbin/cm" ]] || fail 'the cm mock is not first in PATH'
! PATH="$NO_CM_PATH" command -v cm >/dev/null || fail 'a real cm is in the system PATH'

feed() { printf '<rss><item><sparkle:version>%s</sparkle:version></item></rss>\n' "$1"; }
cask() { printf 'cask "demo" do\n  version "%s"\n  sha256 "%s"\nend\n' "$1" "$(printf %064d 0)"; }

# A fresh world: Demo 0.7.5 (build 20) with its notes landed on main and pushed. GitHub has the
# published v0.7.4 (the latest), both feeds have build 19, the tap has the cask of 0.7.4. The
# sibling ../landing is a sentinel checkout that must stay as it is.
setup() {
  rm -rf "$TMP/w" "$STATE"
  mkdir -p "$TMP/w" "$STATE"
  : > "$STATE/calls.log"
  echo '[[{"tag_name":"v0.7.4","draft":false}]]' > "$STATE/releases.json"
  echo v0.7.4 > "$STATE/latest"
  feed 19 > "$STATE/site.xml"
  feed 19 > "$STATE/github.xml"
  cask 0.7.4 > "$STATE/cask.rb"
  APP="$TMP/w/demo" LAND="$TMP/w/landing"
  mkdir -p "$APP/Scripts/release" "$APP/Sources/DemoCore" "$APP/docs/releases"
  cp "$KIT_SOURCE"/* "$APP/Scripts/release/"
  cat > "$APP/release.env" <<'ENV'
APP_NAME="Demo App"
APP_EXECUTABLE=Demo
BUNDLE_ID=io.bobuk.demo
ARCHIVE_PREFIX=Demo
CHECKSUMS_FILE=SHA256SUMS.txt
GITHUB_REPO=test-org/demo
LANDING_SLUG=demo
SPARKLE_ACCOUNT=io.bobuk.demo
SPARKLE_PUBLIC_KEY=test-key
HOMEBREW_CASK=demo
VERSION_SWIFT_FILE=Sources/DemoCore/DemoVersion.swift
VERSION_SWIFT_PREFIX='marketing = "'
ENV
  cat > "$APP/Scripts/release/build.sh" <<'STUB'
#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/../.."
echo "build.sh $*" >> "$STATE/calls.log"
[[ ! -e "$STATE/build_fail" ]] || { echo 'Notarization was not accepted (Invalid).' >&2; exit 1; }
source version.env
mkdir -p dist
echo "archive $MARKETING_VERSION" > "dist/Demo-${MARKETING_VERSION}-universal.zip"
STUB
  cat > "$APP/Scripts/release/publish.sh" <<'STUB'
#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/../.."
echo "publish.sh $*" >> "$STATE/calls.log"
[[ "$(git rev-parse HEAD)" == "$(git ls-remote origin refs/heads/main | cut -f1)" ]] || { echo 'not on main' >&2; exit 1; }
source version.env
jq --arg tag "v$MARKETING_VERSION" '[[{tag_name:$tag,draft:false}]] + .' "$STATE/releases.json" > "$STATE/releases.new"
mv "$STATE/releases.new" "$STATE/releases.json"
echo "v$MARKETING_VERSION" > "$STATE/latest"
STUB
  cat > "$APP/Scripts/release/homebrew.sh" <<'STUB'
#!/usr/bin/env bash
echo "homebrew.sh $*" >> "$STATE/calls.log"
STUB
  printf '#!/bin/sh\n' > "$APP/Scripts/package_app.sh"
  printf 'cask "demo" do\n  version "@VERSION@"\n  sha256 "@SHA256@"\nend\n' > "$APP/Scripts/homebrew_cask.rb"
  chmod +x "$APP/Scripts/package_app.sh"
  printf '# Version.\nMARKETING_VERSION=0.7.5\nBUILD_NUMBER=20\n' > "$APP/version.env"
  printf 'public enum DemoVersion {\n    public static let marketing = "0.7.5"\n}\n' > "$APP/Sources/DemoCore/DemoVersion.swift"
  echo 'Notes of 0.7.4.' > "$APP/docs/releases/v0.7.4.md"
  echo 'Notes of 0.7.5.' > "$APP/docs/releases/v0.7.5.md"
  printf 'dist/\n' > "$APP/.gitignore"
  "$REAL_GIT" init -q --bare "$APP.git"
  (cd "$APP" && "$REAL_GIT" init -q && "$REAL_GIT" add -A && "$REAL_GIT" commit -qm init \
    && "$REAL_GIT" remote add origin "$APP.git" && "$REAL_GIT" push -q origin main \
    && "$REAL_GIT" fetch -q origin)
  "$REAL_GIT" init -q "$LAND" && echo page > "$LAND/page.txt"
  (cd "$LAND" && "$REAL_GIT" add -A && "$REAL_GIT" commit -qm landing)
  LAND_STATE=$(landing_state)
}
landing_state() {
  [[ -d "$LAND" ]] || return 0
  (cd "$LAND" && "$REAL_GIT" rev-parse HEAD && "$REAL_GIT" --no-optional-locks status --porcelain -uall --ignored && ls -A)
}
# A change landed on main by the Merge train: committed and pushed.
land() { (cd "$APP" && "$REAL_GIT" add -A && "$REAL_GIT" commit -qm "$1" && "$REAL_GIT" push -q origin main); }
published() { jq --arg tag "$1" '[[{tag_name:$tag,draft:false}]] + .' "$STATE/releases.json" > "$STATE/r" \
  && mv "$STATE/r" "$STATE/releases.json" && echo "$1" > "$STATE/latest"; }
run() { (cd "$APP" && APP_IDENTITY="${APP_IDENTITY-Developer ID Application: Test}" \
  NOTARY_PROFILE="${NOTARY_PROFILE-test}" bash Scripts/release/next.sh "$@" >"$STATE/out" 2>"$STATE/err"); }
prep() { (cd "$APP" && bash Scripts/release/prepare.sh "$@" >"$STATE/out" 2>"$STATE/err"); }
version_is() { grep -qx "MARKETING_VERSION=$1" "$APP/version.env" && grep -qx "BUILD_NUMBER=$2" "$APP/version.env" \
  && grep -q "marketing = \"$1\"" "$APP/Sources/DemoCore/DemoVersion.swift"; }
snapshot() {
  SNAP_APP=$(cd "$APP" && "$REAL_GIT" rev-parse HEAD) SNAP_APP_ORIGIN=$("$REAL_GIT" -C "$APP.git" rev-parse main)
  SNAP_FILES=$(cat "$APP/version.env" "$APP/Sources/DemoCore/DemoVersion.swift")
}
# Nothing was committed or pushed anywhere, and ../landing is as it was.
no_writes() {
  ! grep -Eq '^git\[[^]]*\] (add|commit|push)( |$)' "$STATE/calls.log" || fail "git wrote: $1"
  [[ "$(landing_state)" == "$LAND_STATE" ]] || fail "../landing changed: $1"
  [[ "$(cd "$APP" && "$REAL_GIT" rev-parse HEAD)" == "$SNAP_APP" ]] || fail "app commit: $1"
  [[ "$("$REAL_GIT" -C "$APP.git" rev-parse main)" == "$SNAP_APP_ORIGIN" ]] || fail "app push: $1"
}
# The run stopped with a message matching $1 before the build and changed nothing.
stopped() {
  : > "$STATE/calls.log"
  if run "${@:2}"; then fail "accepted: $1"; fi
  grep -q -- "$1" "$STATE/err" || fail "no message '$1'"
  [[ "$(cat "$APP/version.env" "$APP/Sources/DemoCore/DemoVersion.swift")" == "$SNAP_FILES" ]] || fail "version changed: $1"
  ! grep -Eq '^(build\.sh|publish\.sh|homebrew|cm )' "$STATE/calls.log" || fail "a step ran: $1"
  no_writes "$1"
}
# The recorded calls hold these lines in this order.
in_order() {
  local pattern line=0 found
  for pattern in "$@"; do
    found=$(tail -n "+$((line + 1))" "$STATE/calls.log" | grep -n -m1 -E -- "$pattern" | cut -d: -f1) \
      || fail "missing in order: $pattern"
    line=$((line + found))
  done
}

# --- release_next.sh: refusals before the build -------------------------------------------
setup; snapshot
stopped 'Usage: Scripts/release_next.sh' --dry-run
[[ ! -s "$STATE/calls.log" ]] || fail 'argument run called a command'
APP_IDENTITY='' stopped 'Set APP_IDENTITY'
NOTARY_PROFILE='' stopped 'Set NOTARY_PROFILE'
sed -i '' '/^GITHUB_REPO=/d' "$APP/release.env"
stopped 'release.env has no GITHUB_REPO'
(cd "$APP" && "$REAL_GIT" checkout -q release.env && "$REAL_GIT" checkout -q -b other)
stopped 'Check out branch main'
(cd "$APP" && "$REAL_GIT" checkout -q main)
echo x > "$APP/other.txt"
stopped 'change of other.txt'
rm "$APP/other.txt"; echo '# x' >> "$APP/version.env"; snapshot
stopped 'change of version.env'

# HEAD must be origin/main after the fetch: neither ahead nor behind.
setup; (cd "$APP" && echo local > feature.txt && "$REAL_GIT" add feature.txt && "$REAL_GIT" commit -qm local); snapshot
stopped 'HEAD of main is not origin/main'
setup; (cd "$APP" && echo landed > feature.txt && land landed && "$REAL_GIT" reset -q --hard HEAD~1); snapshot
stopped 'HEAD of main is not origin/main'

# The notes must be committed and not empty; version.env must match the Swift file.
setup; rm "$APP/docs/releases/v0.7.5.md"; land 'no notes'; snapshot
stopped 'commit the release notes docs/releases/v0.7.5.md'
setup; : > "$APP/docs/releases/v0.7.5.md"; land 'empty notes'; snapshot
stopped 'docs/releases/v0.7.5.md are empty'
setup; sed -i '' 's/0.7.5/0.7.4/' "$APP/Sources/DemoCore/DemoVersion.swift"; land drift; snapshot
stopped 'does not hold version 0.7.5'

# The version must be greater than the latest release, the build greater than both feeds.
setup; published v0.8.0; snapshot
stopped 'Version 0.7.5 must be greater than the latest release v0.8.0'
setup; feed 20 > "$STATE/site.xml"; snapshot
stopped 'BUILD_NUMBER=20 must be greater than the published 20'
setup; feed 21 > "$STATE/github.xml"; snapshot
stopped 'BUILD_NUMBER=20 must be greater than the published 21'
setup; touch "$STATE/curl_fail"; snapshot
stopped 'Cannot check the feed'
setup; touch "$STATE/gh_fail"; snapshot
stopped 'Cannot read the GitHub releases'

# Drafts, duplicates and already published versions.
setup; jq '[[{tag_name:"v0.7.5",draft:true}]] + .' "$STATE/releases.json" > "$STATE/r" && mv "$STATE/r" "$STATE/releases.json"; snapshot
stopped 'draft release v0.7.5'
setup; published v0.7.5; jq '. + .' "$STATE/releases.json" > "$STATE/r" && mv "$STATE/r" "$STATE/releases.json"; snapshot
stopped 'More than one GitHub release has the tag v0.7.5'
ALREADY='v0.7.5 уже выпущена; сначала влейте Тикет Release с prepare.sh'
setup; published v0.7.5; cask 0.7.5 > "$STATE/cask.rb"; snapshot
stopped "$ALREADY"
setup; published v0.7.5; sed -i '' '/^HOMEBREW_CASK=/d' "$APP/release.env"; land 'no cask'; snapshot
stopped "$ALREADY"
setup; published v0.7.5; touch "$STATE/cask_fail"; snapshot
stopped 'Cannot read the Homebrew cask'

# --- release_next.sh: a clean main is released, never raised, committed or pushed -----------
setup; snapshot
run || fail 'good run failed'
grep -q 'mode build, Demo App 0.7.5 (build 20)' "$STATE/out" || fail 'good run mode'
version_is 0.7.5 20 || fail 'the run changed the version'
in_order '^git\[demo\] fetch' '^build\.sh' '^publish\.sh' '^cm deploy landing$'
! grep -q '^homebrew' "$STATE/calls.log" || fail 'next.sh published the cask besides publish.sh'
grep -q '^RELEASE_DONE: Demo App 0.7.5 (build 20)$' "$STATE/out" || fail 'done line'
grep -q 'Stage times:' "$STATE/out" && grep -q ' total$' "$STATE/out" || fail 'no stage times'
no_writes 'good run'
# The same version again: it is out now, and its cask is current.
cask 0.7.5 > "$STATE/cask.rb"
stopped "$ALREADY"

# A failing build publishes nothing; the next run builds the same version again.
setup; snapshot; touch "$STATE/build_fail"
if run; then fail 'accepted a failing build'; fi
grep -q 'Notarization was not accepted' "$STATE/err" || fail 'message of the build'
! grep -Eq '^(publish\.sh|homebrew|cm )' "$STATE/calls.log" || fail 'a step ran after failure'
no_writes 'failing build'
rm "$STATE/build_fail"; : > "$STATE/calls.log"
run || fail 'second run failed'
version_is 0.7.5 20 || fail 'second run changed the version'
in_order '^build\.sh' '^publish\.sh' '^cm deploy landing$'
no_writes 'second run'

# Published, but the cask is stale or missing: only the cask (and the site), no build.
others() { jq -n '[range(100) | {tag_name: "v0.0.\(.)", draft: false}]'; }
setup; published v0.7.5
jq --argjson others "$(others)" '[$others] + .' "$STATE/releases.json" > "$STATE/r" && mv "$STATE/r" "$STATE/releases.json"; snapshot
run || fail 'stale cask run failed'
grep -q 'mode cask' "$STATE/out" || fail 'release on page 2 not found or cask not stale'
in_order '^homebrew\.sh --publish$' '^cm deploy landing$'
! grep -Eq '^(build|publish)\.sh' "$STATE/calls.log" || fail 'stale cask run built or published'
grep -q '^RELEASE_DONE: Demo App 0.7.5 (build 20)$' "$STATE/out" || fail 'stale cask done line'
no_writes 'stale cask'
setup; published v0.7.5; rm "$STATE/cask.rb"; snapshot
run || fail 'missing cask run failed'
in_order '^homebrew\.sh --publish$'
! grep -Eq '^(build|publish)\.sh' "$STATE/calls.log" || fail 'missing cask run built or published'

# The site deploy: printed without cm, off when empty, a failure names the command.
setup; snapshot
PATH="$NO_CM_PATH" run || fail 'run without cm failed'
grep -q 'publish the site with: cm deploy landing' "$STATE/out" || fail 'site command not printed'
! grep -q '^cm ' "$STATE/calls.log" || fail 'cm called while missing'
grep -q '^RELEASE_DONE' "$STATE/out" || fail 'run without cm not done'
setup; snapshot
RELEASE_SITE_DEPLOY='' run || fail 'run without a site deploy failed'
! grep -q '^cm \|cm deploy' "$STATE/calls.log" "$STATE/out" || fail 'empty RELEASE_SITE_DEPLOY still deployed'
setup; snapshot; touch "$STATE/cm_fail"
if run; then fail 'accepted a failed site deploy'; fi
grep -q "The site deploy failed; run 'cm deploy landing' again" "$STATE/err" || fail 'site deploy failure message'

# An app without Sparkle, Homebrew or landing page: no feed, cask or site.
setup
sed -i '' -E '/^(SPARKLE_|HOMEBREW_|LANDING_SLUG|VERSION_SWIFT)/d' "$APP/release.env"; land plain; snapshot
touch "$STATE/curl_fail"
run || fail 'plain app run failed'
in_order '^build\.sh' '^publish\.sh'
! grep -Eq '^(curl|homebrew|cm )' "$STATE/calls.log" || fail 'plain app used a feed, the tap or the site'
no_writes 'plain app'
echo 'release_next tests passed.'

# --- prepare.sh: no git, no network; a refusal changes nothing --------------------------------
[[ -x "$KIT_SOURCE/prepare.sh" ]] || fail 'prepare.sh is not executable'
setup; snapshot; : > "$STATE/calls.log"
if prep; then fail 'prepare accepted missing notes'; fi
grep -q 'Write the release notes docs/releases/v0.7.6.md first' "$STATE/err" || fail 'prepare notes message'
version_is 0.7.5 20 || fail 'prepare without notes changed the version'
: > "$APP/docs/releases/v0.7.6.md"
if prep; then fail 'prepare accepted empty notes'; fi
version_is 0.7.5 20 || fail 'prepare with empty notes changed the version'
for lower in 0.7.5 0.7.4 0.6.9; do
  if prep "$lower"; then fail "prepare accepted $lower"; fi
  grep -q "must be greater than the current 0.7.5" "$STATE/err" || fail "prepare message for $lower"
  version_is 0.7.5 20 || fail "prepare $lower changed the version"
done
for bad in 1.2 v0.8.0 '0.8.0 0.9.0'; do
  # shellcheck disable=SC2086
  if prep $bad; then fail "prepare accepted '$bad'"; fi
  version_is 0.7.5 20 || fail "prepare '$bad' changed the version"
done
echo 'Notes of 0.7.6.' > "$APP/docs/releases/v0.7.6.md"
sed -i '' 's/0.7.5/0.7.0/' "$APP/Sources/DemoCore/DemoVersion.swift"
if prep; then fail 'prepare accepted a drifted Swift file'; fi
grep -qx 'MARKETING_VERSION=0.7.5' "$APP/version.env" || fail 'prepare changed version.env with a drifted Swift file'
sed -i '' 's/0.7.0/0.7.5/' "$APP/Sources/DemoCore/DemoVersion.swift"
prep || fail 'prepare of the next patch failed'
version_is 0.7.6 21 || fail 'prepare did not raise to 0.7.6 (build 21)'
grep -q '^PREPARED: Demo App 0.7.6 (build 21)$' "$STATE/out" || fail 'prepare output'
grep -qx '# Version.' "$APP/version.env" || fail 'prepare lost the rest of version.env'
echo 'Notes of 0.9.0.' > "$APP/docs/releases/v0.9.0.md"
prep 0.9.0 || fail 'prepare 0.9.0 failed'
version_is 0.9.0 22 || fail 'prepare did not raise to 0.9.0 (build 22)'
! grep -Eq '^(git|gh|curl|cm)' "$STATE/calls.log" || fail "prepare used git or the network: $(cat "$STATE/calls.log")"
no_writes 'prepare'
echo 'prepare tests passed.'

# --- doctor.sh: no ../landing and no npm needed ----------------------------------------------
setup; rm -rf "$LAND"
(cd "$APP" && PATH="$TMP/docbin:$NO_CM_PATH" SPARKLE_BIN="$TMP/sparkle" APP_IDENTITY='Developer ID Application: Test' \
  NOTARY_PROFILE=test bash Scripts/release/doctor.sh >"$STATE/out" 2>"$STATE/err") || fail 'doctor failed without ../landing and npm'
grep -q '^DOCTOR: ready$' "$STATE/out" || fail 'doctor not ready'
grep -q 'cm is not in PATH' "$STATE/out" || fail 'doctor did not note the missing cm'
! grep -qi 'landing checkout\|npm' "$STATE/out" || fail 'doctor still checks the landing checkout or npm'
echo 'doctor tests passed.'

[[ "$("$REAL_GIT" -C "$SENTINEL" rev-parse HEAD)" == "$SENTINEL_HEAD" \
  && -z "$("$REAL_GIT" -C "$SENTINEL" status --porcelain)" ]] || fail 'the inherited LANDING checkout was touched'
bash "$KIT_SOURCE/test_publish.sh"
bash "$KIT_SOURCE/test_install.sh"
echo 'KIT_TESTS_PASSED'
