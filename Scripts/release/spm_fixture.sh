# Offline fixtures of the pinned BobukKit for the kit's tests; sourced, never run and never part
# of a release. The scripts under test are the real ones and have no test switch: a `git` first in
# PATH sends the public URL to a local repository, and a `swift` keeps Package.resolved, the
# checkout and workspace-state.json the way SwiftPM does (the manifest is read by the real
# `swift package dump-package`, which needs no network).
#
#   fixture_init <tmp>              isolate HOME, SwiftPM and Git; make $STATE and the mocks in $FIXTURE_BIN
#   fixture_kit <dir>               a repository of the kit, at revision A; it is the public one now
#   fixture_advance <dir> <label>   the next commit on its main; prints the revision
#   fixture_app <dir>               a pinned app without lock and kit; add them with a cycle
# Switches of the mocks are files in $STATE: network_fail, resolve_fail, resolve_edits_lock,
# resolve_edits_pins, resolve_keeps_checkout, build_fail, test_fail, and the scripts on_resolve, on_build and on_test.
FIXTURE_URL=https://github.com/bobuk-io/BobukKit.git
FIXTURE_SOURCE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)

fixture_init() {
  local tmp=$1
  REAL_GIT=${REAL_GIT:-$(command -v git)} REAL_SWIFT=${REAL_SWIFT:-$(command -v swift)}
  STATE=${STATE:-$tmp/state} FIXTURE_BIN="$tmp/fixture-bin" FIXTURE_CACHE="$tmp/manifests"
  # shellcheck disable=SC2046
  unset $("$REAL_GIT" rev-parse --local-env-vars) GIT_CONFIG_SYSTEM BOBUKKIT_REPO BOBUKKIT_FETCHED_REVISION SWIFTPM_MIRROR_CONFIG
  export REAL_GIT REAL_SWIFT STATE FIXTURE_CACHE FIXTURE_URL
  export HOME="$tmp/home" CFFIXED_USER_HOME="$tmp/home" GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL="$tmp/gitconfig"
  export GIT_AUTHOR_NAME=Test GIT_AUTHOR_EMAIL=test@example.invalid
  export GIT_COMMITTER_NAME=Test GIT_COMMITTER_EMAIL=test@example.invalid
  mkdir -p "$HOME" "$STATE" "$FIXTURE_BIN" "$FIXTURE_CACHE"
  # A configuration that a public fetch must not use: it would ask this helper or sign or run hooks.
  printf '[init]\n\tdefaultBranch = main\n[commit]\n\tgpgsign = false\n[core]\n\thooksPath = /dev/null\n[credential]\n\thelper = "!touch %s/credential_used; :"\n' "$STATE" > "$GIT_CONFIG_GLOBAL"
  printf 'machine github.com login nobody password nothing\n' > "$HOME/.netrc"
  cat > "$FIXTURE_BIN/git" <<'MOCK'
#!/usr/bin/env bash
case " $* " in
  *" $FIXTURE_URL "*)
    echo "fetch git $* config=${GIT_CONFIG_GLOBAL:-} home=${HOME:-} prompt=${GIT_TERMINAL_PROMPT:-}" >> "$STATE/calls.log"
    [[ ! -e "$STATE/network_fail" ]] || { echo 'fatal: unable to access the network' >&2; exit 128; } ;;
esac
export GIT_ALLOW_PROTOCOL=file
exec "$REAL_GIT" -c "url.file://$(cat "$STATE/origin").insteadOf=$FIXTURE_URL" "$@"
MOCK
  cat > "$FIXTURE_BIN/swift" <<'MOCK'
#!/usr/bin/env bash
set -euo pipefail
echo "swift $*" >> "$STATE/calls.log"
package=. scratch='' forced=false action='' arch=''
while [[ $# -gt 0 ]]; do
  case "$1" in
    --package-path) package=$2; shift ;;
    --scratch-path) scratch=$2; shift ;;
    --arch) arch=$2; shift ;;
    -c|--build-system) shift ;;
    --force-resolved-versions) forced=true ;;
    resolve|dump-package|build|test) action=${action:-$1} ;;
  esac
  shift
done
scratch=${scratch:-$package/.build} lock="$package/Package.resolved"
manifest() {
  local key
  key=$( { cat "$package/Package.swift" "$package/.swiftpm/configuration/mirrors.json" "${SWIFTPM_MIRROR_CONFIG:-/dev/null}" 2>/dev/null || true; } | shasum | cut -d' ' -f1)
  if [[ ! -f "$FIXTURE_CACHE/$key" ]]; then
    "$REAL_SWIFT" package --package-path "$package" dump-package > "$FIXTURE_CACHE/$key.$$" || return 1
    mv "$FIXTURE_CACHE/$key.$$" "$FIXTURE_CACHE/$key"
  fi
  cat "$FIXTURE_CACHE/$key"
}
pin() { jq -r '.pins[] | select(.identity == "bobukkit") | .state.revision' "$lock" 2>/dev/null; }
save() { jq -S --indent 2 "$@" | sed -E 's/^( *"[^"]*"): /\1 : /' > "$lock.new" && mv "$lock.new" "$lock"; }
case "$action" in
  dump-package) manifest ;;
  resolve)
    [[ ! -e "$STATE/resolve_fail" ]] || { echo 'error: cannot resolve' >&2; exit 1; }
    [[ ! -f "$STATE/on_resolve" ]] || bash "$STATE/on_resolve"
    if [[ -s "$STATE/spm_version" ]]; then
      mkdir -p "$scratch/artifacts/sparkle/Sparkle/bin"
      printf '# %s\n\n' "$(cat "$STATE/spm_version")" > "$scratch/artifacts/sparkle/Sparkle/CHANGELOG"
      cp "$SPARKLE_MOCK"/* "$scratch/artifacts/sparkle/Sparkle/bin/"
    fi
    grep -q "$FIXTURE_URL" "$package/Package.swift" || exit 0
    if $forced && [[ ! -f "$lock" ]]; then echo 'error: a resolved file is required' >&2; exit 1; fi
    mkdir -p "$scratch/repositories" "$scratch/checkouts"
    repository="$scratch/repositories/BobukKit-fixture" checkout="$scratch/checkouts/BobukKit"
    if [[ ! -d "$repository" ]]; then git clone -q --mirror "$FIXTURE_URL" "$repository"; fi
    revision=$(pin) || revision=''
    if [[ -z "$revision" ]] || ! git -C "$repository" cat-file -e "$revision^{commit}" 2>/dev/null; then
      # SwiftPM fetches again only for a revision that it does not have.
      git -C "$repository" fetch -q --prune "$FIXTURE_URL" '+refs/*:refs/*'
    fi
    if [[ -z "$revision" ]]; then
      ! $forced || { echo 'error: an out-of-date resolved file was detected' >&2; exit 1; }
      revision=$(git -C "$repository" rev-parse refs/heads/main)
      [[ -f "$lock" ]] || echo '{"pins":[],"version":3}' > "$lock"
      cp "$lock" "$lock.old"
      save --arg url "$FIXTURE_URL" --arg r "$revision" --arg hash "$(shasum -a 256 "$package/Package.swift" | cut -d' ' -f1)" \
        '.originHash = $hash | .pins += [{identity:"bobukkit",kind:"remoteSourceControl",location:$url,state:{branch:"main",revision:$r}}] | .pins |= sort_by(.identity)' "$lock.old"
      rm "$lock.old"
    fi
    [[ ! -e "$STATE/resolve_edits_lock" ]] || echo >> "$lock"
    if [[ -e "$STATE/resolve_edits_pins" ]]; then
      cp "$lock" "$lock.old"; save '(.pins[] | select(.identity != "bobukkit") | .state.version) = "9.9.9"' "$lock.old"; rm "$lock.old"
    fi
    if [[ ! -d "$checkout" ]]; then git clone -q --shared --no-checkout "$repository" "$checkout"; fi
    if [[ -e "$STATE/resolve_keeps_checkout" ]]; then :
    elif [[ "$(git -C "$checkout" rev-parse HEAD)" != "$revision" || ! -f "$checkout/VERSION" ]]; then
      git -C "$checkout" checkout -q -f --detach "$revision" || { echo "error: Couldn't check out revision" >&2; exit 1; }
    fi
    jq -n --arg url "$FIXTURE_URL" --arg r "$revision" '{object:{artifacts:[],dependencies:[{basedOn:null,
      packageRef:{identity:"bobukkit",kind:"remoteSourceControl",location:$url,name:"BobukKit"},
      state:{checkoutState:{branch:"main",revision:$r},name:"sourceControlCheckout"},subpath:"BobukKit"}],prebuilts:[]},version:7}' \
      > "$scratch/workspace-state.json" ;;
  build|test)
    if [[ -d "$scratch/checkouts/BobukKit" ]]; then
      echo "$action uses $("$REAL_GIT" -C "$scratch/checkouts/BobukKit" rev-parse HEAD) locked=$forced ${arch:-native}" >> "$STATE/calls.log"
    fi
    if [[ -n "$arch" ]]; then
      mkdir -p "$scratch/$arch-apple-macosx/release"
      echo "$arch" > "$scratch/$arch-apple-macosx/release/Demo"
    fi
    [[ ! -f "$STATE/on_$action" ]] || bash "$STATE/on_$action"
    [[ ! -e "$STATE/${action}_fail" ]] || { echo "error: $action failed" >&2; exit 1; } ;;
esac
exit 0
MOCK
  chmod +x "$FIXTURE_BIN"/*
  : > "$STATE/calls.log"
  export PATH="$FIXTURE_BIN:$PATH"
}

fixture_kit() {
  local dir=$1 name entry="$FIXTURE_SOURCE/../entry" root="$FIXTURE_SOURCE/../.."
  # In an app the entry points are next to Scripts/release.
  [[ -d "$entry" ]] || entry="$FIXTURE_SOURCE/.."
  mkdir -p "$dir/ReleaseKit/release" "$dir/ReleaseKit/entry" "$dir/Scripts" "$dir/Sources/BobukCore" "$dir/Tests" "$dir/Examples"
  rsync -a --exclude=.bobukkit-release --exclude=.bobukkit-files "$FIXTURE_SOURCE/" "$dir/ReleaseKit/release/"
  sed -n -E 's/^managed[[:space:]]+([^[:space:]]+).*/\1/p' "$FIXTURE_SOURCE/ENTRIES" | while IFS= read -r name; do
    cp -p "$entry/$name" "$dir/ReleaseKit/entry/"
  done
  if [[ -f "$root/Scripts/sync.sh" && -d "$root/ReleaseKit" ]]; then
    cp -p "$root/Scripts/sync.sh" "$root/Scripts/check-vendor.sh" "$dir/Scripts/"
  else
    # The part of Scripts/sync.sh for a pinned app.
    cat > "$dir/Scripts/sync.sh" <<'SYNC'
#!/usr/bin/env bash
command=sync
if [[ "$1" == --check ]]; then command=check; shift; fi
exec bash "$(dirname "$0")/../ReleaseKit/release/dependency.sh" "$command" "$1"
SYNC
  fi
  printf '// swift-tools-version: 6.0\nimport PackageDescription\nlet package = Package(name: "BobukKit", products: [.library(name: "BobukCore", targets: ["BobukCore"])], targets: [.target(name: "BobukCore")])\n' > "$dir/Package.swift"
  for name in LICENSE README.md AGENTS.md COOKBOOK.md Tests/note.txt Examples/note.txt; do echo fixture > "$dir/$name"; done
  printf '.build/\n.swiftpm/\n.DS_Store\n' > "$dir/.gitignore"
  "$REAL_GIT" init -q -b main "$dir"
  printf '%s\n' "$dir" > "$STATE/origin"
  # Revision A has the scripts exactly as they are here.
  printf '0.0.0-A\n' > "$dir/VERSION"
  printf 'public let kitRevision = "A"\n' > "$dir/Sources/BobukCore/Revision.swift"
  "$REAL_GIT" -C "$dir" add -A
  "$REAL_GIT" -C "$dir" commit -q -m A
}

fixture_advance() {
  local dir=$1 label=$2
  printf 'public let kitRevision = "%s"\n' "$label" > "$dir/Sources/BobukCore/Revision.swift"
  printf '0.0.0-%s\n' "$label" > "$dir/VERSION"
  # One line in the release kit and one in an entry point show which revision an app has.
  printf 'Fixture revision %s\n' "$label" > "$dir/ReleaseKit/release/FIXTURE"
  sed -i.bak -e '/^# fixture revision/d' "$dir/ReleaseKit/entry/install.sh" && rm "$dir/ReleaseKit/entry/install.sh.bak"
  printf '# fixture revision %s\n' "$label" >> "$dir/ReleaseKit/entry/install.sh"
  "$REAL_GIT" -C "$dir" add -A
  "$REAL_GIT" -C "$dir" commit -q -m "$label"
  "$REAL_GIT" -C "$dir" rev-parse HEAD
}

fixture_app() {
  local dir=$1
  mkdir -p "$dir/Scripts" "$dir/Sources/Demo"
  cat > "$dir/Package.swift" <<MANIFEST
// swift-tools-version: 6.0
import PackageDescription
let package = Package(
    name: "Demo", platforms: [.macOS(.v14)],
    dependencies: [
        .package(url: "$FIXTURE_URL", branch: "main"),
        .package(url: "https://github.com/sparkle-project/Sparkle", exact: "2.10.1"),
    ],
    targets: [.executableTarget(name: "Demo", dependencies: [.product(name: "BobukCore", package: "BobukKit")])])
MANIFEST
  printf 'import BobukCore\nprint(kitRevision)\n' > "$dir/Sources/Demo/main.swift"
  printf 'APP_NAME=Demo\nBUNDLE_ID=io.bobuk.demo\nTEST_ARGS=--no-parallel\n' > "$dir/release.env"
  printf 'MARKETING_VERSION=1.2.3\nBUILD_NUMBER=19\n' > "$dir/version.env"
  printf '.build/\nbuild/\ndist/\n' > "$dir/.gitignore"
  printf '#!/bin/sh\necho the app runs\n' > "$dir/Scripts/run.sh"
  cat > "$dir/Package.resolved" <<'LOCK'
{
  "originHash" : "33c8a5a1e5e8596eb98cdeb0083e3396c373fc09b1a2bf6615128b7587684e5b",
  "pins" : [
    {
      "identity" : "sparkle",
      "kind" : "remoteSourceControl",
      "location" : "https://github.com/sparkle-project/Sparkle",
      "state" : {
        "revision" : "ab7d71291238df6e0492143b120c9b696a35f603",
        "version" : "2.10.1"
      }
    }
  ],
  "version" : 3
}
LOCK
}
