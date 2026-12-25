#!/usr/bin/env bash
# The long macOS validation of an app that pins BobukKit with SwiftPM: real SwiftPM, real builds, and
# nothing of this Mac's state. Several minutes; not a check line of a Ticket (that is
# test_spm_consumer.sh). It signs only ad hoc and never installs, notarizes or publishes.
#   Scripts/release/verify_spm_build.sh [app root]   (default: the app of this script)
#   Scripts/release/verify_spm_build.sh --fixture    a small app and a local kit repository instead:
#                                                    main moves from A to B, clean locked rebuilds stay
#                                                    at A, and only the next cycle takes B; no network
# The app's files are copied into two new folders without a sibling or Vendor/BobukKit, with their
# own HOME, SwiftPM and module caches and without the person's Git configuration, netrc, credential
# helpers or application settings. One copy runs Scripts/check.sh --locked (swift build and the full
# swift test); the other packages arm64 and x86_64 and runs BUNDLE_CHECK and check_privacy.swift.
# Both start from nothing, and in both Package.resolved and every managed file stay as they were.
# VERIFY_KEEP=1 keeps the folder with the logs and the bundle.
set -euo pipefail
KIT_SOURCE=$(cd "$(dirname "$0")" && pwd)
FIXTURE=false
if [[ "${1:-}" == --fixture ]]; then FIXTURE=true; shift; fi
[[ $# -le 1 ]] || { echo 'Usage: Scripts/release/verify_spm_build.sh [--fixture | app root]' >&2; exit 2; }
TMP=$(mktemp -d "${TMPDIR:-/tmp}/verify-spm.XXXXXX")
TMP=$(cd "$TMP" && pwd -P)
PIDS=()
cleanup() {
  local result=$? pid
  # Each background job is a process group of its own: swift and its compilers stop with it.
  for pid in ${PIDS[@]+"${PIDS[@]}"}; do kill -- "-$pid" 2>/dev/null || true; done
  [[ ${#PIDS[@]} -eq 0 ]] || wait 2>/dev/null || true
  if [[ -n "${VERIFY_KEEP:-}" ]]; then echo "Kept $TMP" >&2; else
    # A compiler that is just stopping may still write; the second try is after it.
    chmod -R u+w "$TMP" 2>/dev/null || true
    rm -rf "$TMP" 2>/dev/null || { sleep 2; chmod -R u+w "$TMP" 2>/dev/null || true; rm -rf "$TMP" || true; }
  fi
  exit "$result"
}
trap cleanup EXIT
T0=$SECONDS
say() { printf '[%3ds] %s\n' "$((SECONDS - T0))" "$*"; }
fail() { echo "VERIFY FAILED: $*" >&2; exit 1; }

# fixture_init isolates HOME, CFFIXED_USER_HOME (SwiftPM's caches and settings) and Git, and plants a
# credential helper that leaves a trace when anything asks it. Its mocks are only for --fixture.
unset SPARKLE_BIN RELEASE_T0 RELEASE_TIMING RELEASE_ARCHES ARCHES APP_IDENTITY NOTARY_PROFILE SIGNING_MODE APP_OUTPUT_DIR CM_DEPLOY_COMMIT
STATE="$TMP/state"
REAL_PATH=$PATH
# shellcheck source=spm_fixture.sh
source "$KIT_SOURCE/spm_fixture.sh"
fixture_init "$TMP"
rm "$FIXTURE_BIN/swift"
$FIXTURE || export PATH="$REAL_PATH"
export CLANG_MODULE_CACHE_PATH="$TMP/module-cache" SWIFTPM_MODULECACHE_OVERRIDE="$TMP/module-cache"

app_copy() { # from to: what git would commit, in a repository of its own
  mkdir -p "$2"
  (cd "$1" && { git ls-files -z --cached --others --exclude-standard 2>/dev/null || find . -type f -print0; } \
    | while IFS= read -r -d '' file; do [[ ! -e "$file" && ! -L "$file" ]] || printf '%s\0' "$file"; done \
    | rsync -a --from0 --files-from=- ./ "$2/")
  [[ ! -e "$2/Vendor/BobukKit" && ! -e "$2/../BobukKit" ]] || fail 'the copy has a Vendor or sibling kit'
  git init -q "$2"; git -C "$2" add -A; git -C "$2" commit -q -m 'verify'
}
# Package.resolved, Scripts/release and the entry points.
locked_files() {
  (cd "$1" && { echo Package.resolved; find Scripts/release -type f; sed -n -E 's@^managed[[:space:]]+@Scripts/@p' Scripts/release/ENTRIES; } \
    | LC_ALL=C sort -u | while IFS= read -r file; do shasum -a 256 "$file"; done)
}

run_checks() { (cd "$1" && bash Scripts/check.sh --locked); }
run_package() (
  cd "$1"
  APP_OUTPUT_DIR="$2" ARCHES='arm64 x86_64' SIGNING_MODE=adhoc bash Scripts/package_app.sh release
  # shellcheck source=common.sh
  source Scripts/release/common.sh
  # shellcheck source=/dev/null
  source ./release.env
  bundle="$2/$APP_NAME.app" binaries=("$2/$APP_NAME.app/Contents/MacOS/$APP_EXECUTABLE")
  for helper in ${PACKAGE_HELPERS:-}; do
    IFS=: read -r name folder _ <<<"$helper"
    binaries+=("$bundle/Contents/${folder:-MacOS}/$name")
  done
  for binary in "${binaries[@]}"; do
    for arch in arm64 x86_64; do lipo "$binary" -verify_arch "$arch" || die "$binary has no $arch"; done
  done
  for resource in ${PACKAGE_RESOURCES-LICENSE THIRD_PARTY_NOTICES.md}; do
    cmp "$resource" "$bundle/Contents/Resources/$(basename "$resource")" || die "the bundle has no $resource"
  done
  shopt -s nullglob
  for resources in .build/arm64-apple-macosx/release/*.bundle; do
    diff -r "$resources" "$bundle/Contents/Resources/$(basename "$resources")" || die "the bundle has no $(basename "$resources")"
  done
  for framework in .build/arm64-apple-macosx/release/*.framework; do
    [[ -d "$bundle/Contents/Frameworks/$(basename "$framework")" ]] || die "the bundle has no $(basename "$framework")"
  done
  codesign --verify --deep --strict "$bundle"
  run_bundle_check "$bundle"
  swift "$KIT/check_privacy.swift" "$bundle"
)

# validate <app root> <name>: sets TESTS and leaves the bundle in $TMP/<name>/bundle.
validate() {
  local app=$1 work="$TMP/$2" revision expected index labels=(checks package) copy
  revision=$(bash "$app/Scripts/release/dependency.sh" revision "$app")
  expected=$(locked_files "$app")
  for copy in "${labels[@]}"; do app_copy "$app" "$work/$copy/app"; done
  say "$2: BobukKit ${revision:0:12}; clean copies build and test, and package"
  # One after the other: SwiftPM cannot download an artifact into one new cache twice at a time.
  for copy in "${labels[@]}"; do
    bash "$work/$copy/app/Scripts/update_bobukkit.sh" --locked >"$work/resolve.log" 2>&1 \
      || { tail -30 "$work/resolve.log" >&2; fail "$2: cannot resolve the locked revision"; }
  done
  PIDS=()
  set -m
  run_checks "$work/checks/app" </dev/null >"$work/checks.log" 2>&1 & PIDS+=($!)
  run_package "$work/package/app" "$work/bundle" </dev/null >"$work/package.log" 2>&1 & PIDS+=($!)
  set +m
  for index in 0 1; do
    wait "${PIDS[$index]}" || { tail -60 "$work/${labels[$index]}.log" >&2; fail "$2: ${labels[$index]}"; }
  done
  PIDS=()
  for copy in "${labels[@]}"; do
    [[ "$(locked_files "$work/$copy/app")" == "$expected" ]] || fail "$2: $copy changed Package.resolved or a managed file"
    [[ "$(git -C "$work/$copy/app/.build/checkouts/BobukKit" rev-parse HEAD)" == "$revision" ]] || fail "$2: $copy did not use $revision"
  done
  [[ ! -e "$STATE/credential_used" ]] || fail "$2: a credential helper was used"
  # XCTest and Swift Testing count on their own.
  TESTS=$(sed -n -E -e 's/^.*Executed ([0-9]+) tests?,.*$/\1/p' "$work/checks.log" | sort -n | tail -1)
  TESTS=$((${TESTS:-0} + $(sed -n -E 's/^.*Test run with ([0-9]+) tests?.*$/\1/p' "$work/checks.log" | awk '{ n += $1 } END { print n + 0 }')))
  [[ $TESTS -gt 0 ]] || fail "$2: no test ran"
  say "$2: $TESTS tests passed; $(grep -h 'PRIVACY_CHECK_PASSED' "$work/package.log"); lock and managed files unchanged in both"
}

if ! $FIXTURE; then
  APP=$(cd "${1:-$KIT_SOURCE/../..}" && pwd -P)
  bash "$APP/Scripts/release/dependency.sh" revision "$APP" >/dev/null
  validate "$APP" app
  echo "SPM_BUILD_VERIFIED: $APP, $TESTS tests"
  exit 0
fi

# --- A local kit and a small app, with the real SwiftPM -------------------------------------------------
KIT="$TMP/kit"; fixture_kit "$KIT"; A=$(git -C "$KIT" rev-parse HEAD)
# Another package, so that its pin can be seen to stay: 1.1.0 appears together with B.
OTHER="$TMP/Other"; mkdir -p "$OTHER/Sources/Other"
printf '// swift-tools-version: 6.0\nimport PackageDescription\nlet package = Package(name: "Other", products: [.library(name: "Other", targets: ["Other"])], targets: [.target(name: "Other")])\n' > "$OTHER/Package.swift"
echo 'public let other = 1' > "$OTHER/Sources/Other/Other.swift"
git init -q "$OTHER"; git -C "$OTHER" add -A; git -C "$OTHER" commit -q -m 1; git -C "$OTHER" tag 1.0.0
APP="$TMP/source/app"; fixture_app "$APP"
rm "$APP/Package.resolved"
mkdir -p "$APP/Tests/DemoTests" "$APP/Sources/Demo/Data" "$APP/Sources/democtl"
cat > "$APP/Package.swift" <<MANIFEST
// swift-tools-version: 6.0
import PackageDescription
let kit: Target.Dependency = .product(name: "BobukCore", package: "BobukKit")
let package = Package(
    name: "Demo", platforms: [.macOS(.v14)],
    dependencies: [
        .package(url: "$FIXTURE_URL", branch: "main"),
        .package(url: "file://$OTHER", from: "1.0.0"),
    ],
    targets: [
        .executableTarget(name: "Demo", dependencies: [kit, .product(name: "Other", package: "Other")], resources: [.copy("Data")]),
        .executableTarget(name: "democtl", dependencies: [kit]),
        .testTarget(name: "DemoTests", dependencies: [kit]),
    ])
MANIFEST
echo data > "$APP/Sources/Demo/Data/data.txt"
printf 'import BobukCore\nimport Other\nprint(kitRevision, other)\n' > "$APP/Sources/Demo/main.swift"
printf 'import BobukCore\nprint(kitRevision)\n' > "$APP/Sources/democtl/main.swift"
printf 'import BobukCore\nimport Testing\n@Test func revision() { #expect(!kitRevision.isEmpty) }\n' > "$APP/Tests/DemoTests/DemoTests.swift"
printf 'PACKAGE_ICON=Scripts/icon\nPACKAGE_HELPERS=democtl:Helpers\nPACKAGE_RESOURCES=LICENSE\nBUNDLE_CHECK=Scripts/check_bundle\n' >> "$APP/release.env"
echo license > "$APP/LICENSE"
printf '#!/bin/sh\necho icon > "$1"\n' > "$APP/Scripts/icon"
printf '#!/bin/sh\ntest -f "$1/Contents/Resources/LICENSE"\n' > "$APP/Scripts/check_bundle"
chmod +x "$APP/Scripts/icon" "$APP/Scripts/check_bundle"
cp "$KIT/ReleaseKit/entry/update_bobukkit.sh" "$APP/Scripts/"
git init -q "$APP"
bash "$APP/Scripts/update_bobukkit.sh" >"$TMP/cycle.log" 2>&1 || { cat "$TMP/cycle.log" >&2; fail 'the first cycle'; }
git -C "$APP" add -A; git -C "$APP" commit -q -m 'kit A'
other_pin() { jq -r '.pins[] | select(.identity == "other") | .state.version' "$APP/Package.resolved"; }
revision() { bash "$APP/Scripts/release/dependency.sh" revision "$APP"; }
[[ "$(revision)" == "$A" && "$(other_pin)" == 1.0.0 ]] || fail 'the first cycle did not pin A'
say "first cycle: pinned A ${A:0:12}"

B=$(fixture_advance "$KIT" B)
git -C "$OTHER" commit -q --allow-empty -m 2; git -C "$OTHER" tag 1.1.0
validate "$APP" locked
[[ "$("$TMP/locked/bundle/Demo.app/Contents/MacOS/Demo")" == 'A 1' && "$("$TMP/locked/bundle/Demo.app/Contents/Helpers/democtl")" == A ]] \
  || fail 'the locked rebuild after main moved is not A'
say 'main moved to B: the clean locked rebuilds are still A'

bash "$APP/Scripts/check.sh" >"$TMP/cycle.log" 2>&1 || { tail -60 "$TMP/cycle.log" >&2; fail 'the next cycle'; }
[[ "$(revision)" == "$B" && "$(other_pin)" == 1.0.0 && "$("$APP/.build/debug/Demo")" == 'B 1' ]] || fail 'the next cycle did not take exactly B'
[[ "$(cat "$APP/Scripts/release/FIXTURE")" == *B ]] || fail 'the release kit is not of B'
[[ ! -e "$STATE/credential_used" ]] || fail 'a credential helper was used'
say "next cycle: pinned B ${B:0:12}, the pin of the other package stayed 1.0.0"
echo "SPM_FIXTURE_VERIFIED: $TESTS tests at A"
