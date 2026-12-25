#!/usr/bin/env bash
# The contract of an app that takes BobukKit pinned with SwiftPM, checked offline in less than a
# minute: the app's own manifest, lock, managed scripts and release.env, no executable use of
# Vendor/BobukKit, the commands of a new cycle and of the locked checks (with a mock kit
# repository and a mock swift), and that every broken contract is refused, in temporary copies.
# It never changes the app and never uses the network, Keychain or the installed app.
#   Scripts/release/test_spm_consumer.sh [app root]    (default: the app of this script)
# Whether the scripts are those of the locked revision needs the SwiftPM checkout: this program
# compares them when it is there; Scripts/check.sh --locked always does.
set -euo pipefail
KIT_SOURCE=$(cd "$(dirname "$0")" && pwd)
APP=$(cd "${1:-$KIT_SOURCE/../..}" && pwd -P)
TMP=$(mktemp -d "${TMPDIR:-/tmp}/spm-consumer.XXXXXX")
TMP=$(cd "$TMP" && pwd -P)
trap 'rm -rf "$TMP"' EXIT
broken() { echo "BROKEN: $*" >&2; exit 1; }

# The app's files that git would commit, or every file without git.
app_files() {
  if [[ "$(git -C "$1" rev-parse --show-prefix 2>/dev/null || echo none)" == '' ]]; then
    (cd "$1" && git ls-files --cached --others --exclude-standard)
  else
    (cd "$1" && find . \( -name .git -o -name .build -o -name build -o -name dist \) -prune -o -type f -print | sed 's@^\./@@')
  fi | LC_ALL=C sort -u
}

# --- The contract of one app folder, without its checkout ---------------------------------------
contract() (
  app=$1 dependency="$1/Scripts/release/dependency.sh"
  files=$(mktemp "$TMP/files.XXXXXX")
  for file in Package.swift Package.resolved release.env version.env; do
    [[ -f "$app/$file" ]] || broken "$file is missing"
  done
  [[ -f "$dependency" ]] || broken 'Scripts/release/dependency.sh is missing; run Scripts/check.sh'
  # shellcheck source=dependency.sh
  source "$KIT_SOURCE/dependency.sh"
  [[ "$(kit_mode "$app")" == pinned ]] || broken 'Package.swift still takes Vendor/BobukKit'
  check_declaration "$app"
  [[ ! -e "$app/Vendor/BobukKit" && ! -L "$app/Vendor/BobukKit" ]] || broken 'Vendor/BobukKit is still there'

  # The managed files are unchanged copies, all there, with nothing next to them.
  release="$app/Scripts/release"
  [[ "$(cat "$release/.bobukkit-release" 2>/dev/null)" == "$RELEASE_MARKER" ]] || broken 'Scripts/release has no BobukKit marker'
  [[ -f "$release/.bobukkit-files" && -f "$release/ENTRIES" ]] || broken 'Scripts/release has no list of managed files'
  while IFS= read -r name; do
    [[ -x "$app/Scripts/$name" && ! -L "$app/Scripts/$name" ]] || broken "Scripts/$name is missing or not executable"
  done < <(entries "$release" managed)
  managed_hashes "$release" "$app/Scripts" > "$files" 2>/dev/null || broken 'a managed file cannot be read'
  difference=$(diff "$release/.bobukkit-files" "$files" | sed -n -E 's/^[<>] [0-9a-f]+  //p' | LC_ALL=C sort -u | head -5 || true)
  [[ -z "$difference" ]] || broken "managed files were changed, added or removed: $(tr '\n' ' ' <<<"$difference")"
  while IFS= read -r name; do
    [[ ! -e "$app/Scripts/$name" ]] || broken "Scripts/$name is an obsolete entry point of the kit"
  done < <(entries "$release" obsolete)

  # Nothing that runs uses the old snapshot. Documents may name it; whole-line comments too.
  while IFS= read -r file; do
    case "$file" in
      *.md|LICENSE*|docs/*|.lorebook/*|Scripts/release/*|Vendor/*) continue ;;
    esac
    [[ -f "$app/$file" ]] || continue
    ! entries "$release" managed | grep -qxF "${file#Scripts/}" || continue
    found=$(grep -nIE "Vendor[\"', )/]+BobukKit|check-vendor\.sh" "$app/$file" | grep -vE '^[0-9]+:[[:space:]]*(#|//)' | head -1 || true)
    [[ -z "$found" ]] || broken "$file still uses Vendor/BobukKit: $found"
  done < <(app_files "$app")

  # release.env, read the way the release scripts read it.
  cd "$app"
  unset APP_NAME BUNDLE_ID BUNDLE_CHECK EXTRA_TESTS PACKAGE_RESOURCES PACKAGE_ICON
  # shellcheck source=/dev/null
  source ./release.env || broken 'release.env cannot be read'
  [[ -n "${APP_NAME:-}" && -n "${BUNDLE_ID:-}" ]] || broken 'release.env has no APP_NAME or BUNDLE_ID'
  for file in ${BUNDLE_CHECK:-} ${PACKAGE_ICON:-} ${PACKAGE_RESOURCES-}; do
    [[ -f "$file" ]] || broken "release.env names $file, which does not exist"
  done
  ! grep -qE 'update_bobukkit\.sh|check\.sh([^a-z]|$)|swift package (update|resolve)' <<<"${EXTRA_TESTS:-}" \
    || broken 'EXTRA_TESTS starts an update or the checks again; a release uses only the locked revision'
)

contract "$APP"
echo "ok: manifest, lock, managed files and release.env of $APP"
# shellcheck source=dependency.sh
revision=$(bash "$APP/Scripts/release/dependency.sh" revision "$APP")
if git -C "$APP/.build/checkouts/BobukKit" cat-file -e "$revision^{commit}" 2>/dev/null \
  && [[ "$(git -C "$APP/.build/checkouts/BobukKit" rev-parse HEAD)" == "$revision" ]]; then
  bash "$APP/Scripts/update_bobukkit.sh" --check
else
  echo "note: no SwiftPM checkout of ${revision:0:12}; Scripts/check.sh --locked compares the managed files with it"
fi

# --- The commands, with a mock kit repository made of the app's own scripts -----------------------
# shellcheck source=spm_fixture.sh
source "$APP/Scripts/release/spm_fixture.sh"
STATE="$TMP/state"
fixture_init "$TMP"
KIT="$TMP/kit"
fixture_kit "$KIT"
A=$(git -C "$KIT" rev-parse HEAD)
BASE="$TMP/base"
mkdir -p "$BASE"
(cd "$APP" && app_files "$APP" | grep -E '^(Package\.(swift|resolved)|release\.env|version\.env|\.gitignore|Scripts/.*)$' \
  | while IFS= read -r file; do rsync -aR "$file" "$BASE/"; done)
# The files that release.env names, empty, and a stand-in for the app's other suites.
(cd "$BASE" && set +u && source ./release.env && for file in $BUNDLE_CHECK $PACKAGE_ICON $PACKAGE_RESOURCES; do
  [[ -e "$file" ]] || { mkdir -p "$(dirname "$file")"; : > "$file"; }; done)
printf '\nEXTRA_TESTS='\''echo extra tests >> "$STATE/calls.log"'\''\n' >> "$BASE/release.env"
sed -i.bak "s/$revision/$A/" "$BASE/Package.resolved" && rm "$BASE/Package.resolved.bak"
git init -q "$BASE"; git -C "$BASE" add -A; git -C "$BASE" commit -q -m app

tree() { (cd "$1" && find . \( -name .git -o -name .build \) -prune -o -type f -exec shasum -a 256 {} + | LC_ALL=C sort -k2); }
fetches() { grep -c "^fetch git clone --quiet --no-checkout" "$STATE/calls.log" || true; }
used() { grep -E '^(build|test) uses ' "$STATE/calls.log" | LC_ALL=C sort -u; }
wiring() { # label revision fetches command...: the checks ran, all of them with this revision
  local label=$1 expected=$2 count=$3; shift 3
  : > "$STATE/calls.log"
  (cd "$BASE" && bash "$@") > "$TMP/out" 2>&1 || { cat "$TMP/out" >&2; broken "$label failed"; }
  [[ "$(fetches)" == "$count" ]] || broken "$label fetched main $(fetches) times, not $count"
  [[ "$(used)" == "build uses $expected locked=true native"$'\n'"test uses $expected locked=true native" ]] \
    || broken "$label did not build and test the locked $expected: $(used)"
  grep -qx 'extra tests' "$STATE/calls.log" || broken "$label did not run EXTRA_TESTS"
  [[ "$(bash "$BASE/Scripts/release/dependency.sh" revision "$BASE")" == "$expected" ]] || broken "$label did not lock $expected"
}
others() { jq -c '.pins[] | select(.identity != "bobukkit")' "$BASE/Package.resolved"; }
before=$(tree "$BASE") pins=$(others)
wiring 'Scripts/check.sh --locked' "$A" 0 Scripts/check.sh --locked
[[ "$(tree "$BASE")" == "$before" ]] || broken 'Scripts/check.sh --locked changed a file'
cp -R "$BASE" "$TMP/good"
B=$(fixture_advance "$KIT" B)
: > "$STATE/calls.log"
if (cd "$BASE" && bash Scripts/update_bobukkit.sh "$A") >"$TMP/out" 2>&1; then broken 'Scripts/update_bobukkit.sh accepted a ref'; fi
if (cd "$BASE" && BOBUKKIT_REPO="$FIXTURE_URL" bash Scripts/update_bobukkit.sh) >"$TMP/out" 2>&1; then broken 'Scripts/update_bobukkit.sh accepted BOBUKKIT_REPO'; fi
[[ "$(fetches)" == 0 && "$(tree "$BASE")" == "$before" ]] || broken 'a refused ref or BOBUKKIT_REPO fetched a kit or changed a file'
wiring 'Scripts/check.sh --locked after main moved' "$A" 0 Scripts/check.sh --locked
[[ "$(tree "$BASE")" == "$before" ]] || broken 'Scripts/check.sh --locked changed a file after main moved'
wiring 'Scripts/check.sh' "$B" 1 Scripts/check.sh
[[ "$(cat "$BASE/Scripts/release/FIXTURE")" == *B ]] && grep -q 'fixture revision B' "$BASE/Scripts/install.sh" \
  || broken 'Scripts/check.sh did not take the release kit of the new revision'
[[ "$(others)" == "$pins" ]] || broken 'Scripts/check.sh changed the pin of another package'
for hook in network_fail resolve_fail build_fail test_fail; do
  : > "$STATE/$hook"
  if (cd "$BASE" && bash Scripts/check.sh) >"$TMP/out" 2>&1; then broken "Scripts/check.sh passed with $hook"; fi
  rm "$STATE/$hook"
done
[[ ! -e "$STATE/credential_used" ]] || broken 'a credential helper was used'
echo 'ok: a new cycle takes public main once; --locked keeps the lock; failures fail'

# --- Every broken contract is refused ---------------------------------------------------------------
# mutation <name> <static|check> <expected text> <commands in the copy>: static is the contract
# above, check is Scripts/update_bobukkit.sh --check. Neither may repair anything.
JOBS=()
finish() { local pid; for pid in ${JOBS[@]+"${JOBS[@]}"}; do wait "$pid" || FAILED=1; done; JOBS=(); }
mutation() {
  [[ ${#JOBS[@]} -lt 6 ]] || finish
  (
    copy="$TMP/m.$1" before='' log="$TMP/log.$1"
    cp -R "$TMP/good" "$copy"
    (cd "$copy" && eval "$4") || broken "cannot make the mutation $1"
    before=$(tree "$copy")
    if [[ "$2" == static ]]; then run=(contract "$copy"); else run=(bash "$copy/Scripts/update_bobukkit.sh" --check); fi
    if "${run[@]}" >"$log" 2>&1; then broken "$1 was accepted"; fi
    grep -qE -- "$3" "$log" || { cat "$log" >&2; broken "$1 was refused without \"$3\""; }
    [[ "$(tree "$copy")" == "$before" ]] || broken "the check changed a file: $1"
    rm -rf "$copy"
  ) & JOBS+=($!)
}
FAILED=0
lock_edit() { jq "$1" Package.resolved > lock.new && mv lock.new Package.resolved; }
pin='(.pins[] | select(.identity == "bobukkit"))'
for kind in static check; do
  mutation "missing-lock-$kind" $kind 'Package.resolved is missing|Package.resolved' 'rm Package.resolved'
  mutation "corrupt-lock-$kind" $kind 'malformed' 'echo "{" > Package.resolved; echo "\"identity\" : \"bobukkit\"" >> Package.resolved'
  mutation "other-lock-source-$kind" $kind 'another source' "lock_edit '$pin.location = \"https://example.invalid/BobukKit.git\"'"
  mutation "other-lock-branch-$kind" $kind 'branch dev' "lock_edit '$pin.state.branch = \"dev\"'"
  mutation "short-revision-$kind" $kind 'no full revision' "lock_edit '$pin.state.revision = \"${A:0:12}\"'"
  mutation "changed-script-$kind" $kind 'common\.sh' 'echo "# local" >> Scripts/release/common.sh'
  mutation "missing-script-$kind" $kind 'build\.sh' 'rm Scripts/release/build.sh'
  mutation "extra-script-$kind" $kind 'extra\.sh' 'echo x > Scripts/release/extra.sh'
  mutation "changed-entry-$kind" $kind 'release_next\.sh' 'echo "# local" >> Scripts/release_next.sh'
  mutation "missing-entry-$kind" $kind 'package_app\.sh' 'rm Scripts/package_app.sh'
  mutation "vendor-snapshot-$kind" $kind 'Vendor/BobukKit' 'mkdir -p Vendor/BobukKit'
done
mutation local-path static 'path|cannot read' 'sed -i.bak "s@url: *\"[^\"]*BobukKit[^\"]*\", *branch: *\"main\"@path: \"../BobukKit\"@" Package.swift; rm Package.swift.bak'
mutation other-branch static 'not branch=main' 'sed -i.bak "s@\(BobukKit[^\"]*\", *branch: *\)\"main\"@\1\"dev\"@" Package.swift; rm Package.swift.bak'
mutation mirror static 'mirror replaces' 'mkdir -p .swiftpm/configuration; echo "{\"object\":[{\"mirror\":\"https://example.invalid/BobukKit.git\",\"original\":\"$FIXTURE_URL\"}],\"version\":1}" > .swiftpm/configuration/mirrors.json'
mutation vendor-in-release-env static 'release.env still uses' 'echo "EXTRA_TESTS=\"bash Vendor/BobukKit/Scripts/check-vendor.sh\"" >> release.env'
mutation vendor-in-script static 'local\.sh still uses' 'echo "swift test --package-path Vendor/BobukKit" > Scripts/local.sh; git add Scripts/local.sh'
mutation update-in-extra-tests static 'only the locked revision' 'echo "EXTRA_TESTS=\"bash Scripts/update_bobukkit.sh\"" >> release.env'
mutation missing-bundle-check static 'does not exist' 'echo "BUNDLE_CHECK=Scripts/none.swift" >> release.env'
mutation dirty-checkout check 'local changes' 'chmod -R u+w .build/checkouts; echo x >> .build/checkouts/BobukKit/VERSION'
mutation no-checkout check 'No SwiftPM checkout' 'rm -rf .build'
finish
[[ $FAILED -eq 0 ]] || broken 'a broken contract was not refused as expected'
echo 'ok: every broken contract is refused and nothing is repaired'
echo "SPM_CONSUMER_TESTS_PASSED: $APP"
