#!/usr/bin/env bash
# How an app depends on BobukKit. One implementation for Scripts/sync.sh of the kit,
# Scripts/update_bobukkit.sh, Scripts/check.sh and the release scripts of an app.
#
# A "pinned" app takes the Swift package from the public repository with SwiftPM:
#     .package(url: "https://github.com/bobuk-io/BobukKit.git", branch: "main")
# Its tracked Package.resolved holds the one revision of the Swift package AND of the release kit
# (Scripts/release and the entry points of ENTRIES). A "vendor" app still has the snapshot
# Vendor/BobukKit; it works as before until its own migration.
#
#   dependency.sh mode <app>                print pinned or vendor
#   dependency.sh revision <app>            print the locked revision
#   dependency.sh locked <app> [scratch]    resolve exactly Package.resolved, then check
#   dependency.sh check <app> [scratch]     read-only: the lock, the source, the SwiftPM checkout in
#                                           <scratch> (default .build) and every managed file
#   dependency.sh sync <app>                only from Scripts/sync.sh of a fresh public clone:
#                                           pin the clone's revision and copy its release kit
# `check` runs the copy of this file in the locked revision itself, read from git objects, so a
# changed copy in the app cannot vouch for itself. Git never reads the person's configuration or
# credentials here: the repository is public.
set -euo pipefail

KIT_URL=https://github.com/bobuk-io/BobukKit.git
KIT_BRANCH=main
KIT_IDENTITY=bobukkit
RELEASE_MARKER="Managed copy of BobukKit/ReleaseKit/release; edit upstream, then run BobukKit/Scripts/sync.sh."
# The entry points of the kits before ENTRIES existed (0.25.0 and older).
LEGACY_ENTRIES="install.sh package_app.sh publish.sh release.sh release_next.sh update_bobukkit.sh"

kit_die() { echo "bobukkit: $*" >&2; exit 1; }

# Run a command that reads only the public repository: no Git configuration, netrc or credential
# helper of the person, no prompt, no SSH.
DROP_GIT_ENV=()
public() {
    local name
    if [[ ${#DROP_GIT_ENV[@]} -eq 0 ]]; then
        for name in $(git rev-parse --local-env-vars); do DROP_GIT_ENV+=(-u "$name"); done
    fi
    env "${DROP_GIT_ENV[@]}" HOME=/var/empty GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null GIT_TERMINAL_PROMPT=0 \
        GIT_ASKPASS=/usr/bin/false SSH_ASKPASS=/usr/bin/false GIT_SSH_COMMAND=/usr/bin/false "$@"
}
# Git on one local repository, without optional writes, replaced objects or fsmonitor.
local_git() {
    local dir=$1; shift
    public env GIT_OPTIONAL_LOCKS=0 GIT_NO_REPLACE_OBJECTS=1 git -C "$dir" -c core.fsmonitor=false "$@"
}
file_hash() { shasum -a 256 "$1" | cut -d' ' -f1; }

# --- The declaration: Package.swift, mirrors and Package.resolved ----------------------------

# pinned: the lock has a BobukKit pin, or the manifest names BobukKit anywhere but at
# Vendor/BobukKit. A wrong source is pinned too, so that it is refused and never vendored again.
kit_mode() {
    local app=$1 code
    if [[ -f "$app/Package.resolved" ]] \
        && grep -qE "\"identity\"[[:space:]]*:[[:space:]]*\"$KIT_IDENTITY\"" "$app/Package.resolved"; then
        echo pinned; return
    fi
    [[ -f "$app/Package.swift" ]] || { echo vendor; return; }
    # Without comments; the // of a URL stays.
    code=$(sed -E -e 's@^[[:space:]]*//.*$@@' -e 's@([^:])//.*$@\1@' "$app/Package.swift" | tr '\n' ' ')
    if grep -qiE 'github\.com[:/]+bobuk-io/BobukKit' <<<"$code"; then echo pinned
    elif grep -qiE '\.package\([^)]*BobukKit' <<<"$code" \
        && ! grep -qE '\.package\([^)]*"(\./)?Vendor/BobukKit/?"' <<<"$code"; then echo pinned
    else echo vendor; fi
}

# Package.swift as SwiftPM reads it: exactly one BobukKit, from the public URL and branch. A
# mirror (.swiftpm, the shared configuration or SWIFTPM_MIRROR_CONFIG) shows up as another URL.
check_manifest() {
    local app=$1 dump found log
    log=$(mktemp "${TMPDIR:-/tmp}/bobukkit-manifest.XXXXXX")
    if ! dump=$(swift package --package-path "$app" dump-package 2>"$log"); then
        found=$(grep -m3 'error:' "$log" || tail -3 "$log"); rm -f "$log"
        kit_die "SwiftPM cannot read Package.swift of $app: $found"
    fi
    rm -f "$log"
    found=$(jq -r --arg id "$KIT_IDENTITY" '
        .dependencies[] | to_entries[] | .key as $kind | .value[]
        | select((.identity | ascii_downcase) == $id or ((.path // "") | test("BobukKit/?$"; "i")))
        | if $kind == "sourceControl" then
            "\(.location.remote[0].urlString? // .location.local[0]? // "unknown") \(.requirement | to_entries[0] | "\(.key)=\(.value[0] | tostring)")"
          else "\($kind) \(.path // "unknown")" end' <<<"$dump") \
        || kit_die "Cannot read the dependencies of Package.swift of $app."
    case "$found" in
        "$KIT_URL branch=$KIT_BRANCH") ;;
        '') kit_die "Package.swift has no BobukKit dependency; declare .package(url: \"$KIT_URL\", branch: \"$KIT_BRANCH\")." ;;
        *$'\n'*) kit_die "Package.swift declares BobukKit more than once: $(tr '\n' ';' <<<"$found")" ;;
        fileSystem\ *) kit_die "Package.swift takes BobukKit from the local path ${found#* }; declare .package(url: \"$KIT_URL\", branch: \"$KIT_BRANCH\")." ;;
        "$KIT_URL "*) kit_die "Package.swift takes BobukKit by ${found#* }, not branch=$KIT_BRANCH." ;;
        *)
            if grep -qF "\"$KIT_URL\"" "$app/Package.swift"; then
                kit_die "A SwiftPM mirror replaces $KIT_URL with ${found% *}; remove it (swift package config unset-mirror --original $KIT_URL, or SWIFTPM_MIRROR_CONFIG)."
            fi
            kit_die "Package.swift takes BobukKit from ${found% *}, not from $KIT_URL." ;;
    esac
}

# Print the revision of Package.resolved, or say what is wrong with the lock.
locked_revision() {
    local lock="$1/Package.resolved" pin
    local restore="restore it from git, or start a new cycle with Scripts/check.sh"
    [[ ! -L "$lock" ]] || kit_die "Package.resolved is a symbolic link."
    [[ -f "$lock" ]] || kit_die "Package.resolved is missing; $restore."
    jq -e '(.version == 2 or .version == 3) and (.pins | type == "array")' "$lock" >/dev/null 2>&1 \
        || kit_die "Package.resolved is malformed (not a SwiftPM lock of version 2 or 3); $restore."
    pin=$(jq -r --arg id "$KIT_IDENTITY" '[.pins[] | select(.identity == $id)]
        | if length != 1 then "count \(length)"
          else .[0] | "\(.kind) \(.location) \(.state.branch // "none") \(.state.revision // "none")" end' "$lock" 2>/dev/null) \
        || kit_die "Package.resolved is malformed; $restore."
    [[ "$pin" != count* ]] || kit_die "Package.resolved has ${pin#count } pins of BobukKit, not one; $restore."
    [[ "$pin" == "remoteSourceControl $KIT_URL "* ]] \
        || kit_die "Package.resolved pins BobukKit from another source: ${pin% * *}, not $KIT_URL."
    pin=${pin#"remoteSourceControl $KIT_URL "}
    [[ "${pin% *}" == "$KIT_BRANCH" ]] || kit_die "Package.resolved pins BobukKit on branch ${pin% *}, not $KIT_BRANCH."
    [[ "${pin#* }" =~ ^[0-9a-f]{40}$ ]] || kit_die "Package.resolved has no full revision of BobukKit: ${pin#* }."
    printf '%s\n' "${pin#* }"
}

check_declaration() {
    check_manifest "$1"
    locked_revision "$1" >/dev/null
    if local_git "$1" rev-parse --git-dir >/dev/null 2>&1 && local_git "$1" check-ignore -q Package.resolved; then
        kit_die "Package.resolved is ignored by git; it must be tracked."
    fi
}

# --- The SwiftPM checkout ---------------------------------------------------------------------

scratch_path() { case "${2:-.build}" in /*) printf '%s\n' "$2" ;; *) printf '%s\n' "$1/${2:-.build}" ;; esac; }

# Every file of the work tree is the file of the revision: compared through a fresh index, so
# ignored files and "assume unchanged" flags hide nothing. .DS_Store of Finder does not count.
local_changes() {
    local dir=$1 revision=$2 work result=0
    work=$(mktemp -d "${TMPDIR:-/tmp}/bobukkit-index.XXXXXX")
    {
        public env GIT_INDEX_FILE="$work/index" GIT_NO_REPLACE_OBJECTS=1 git -C "$dir" read-tree "$revision" \
            && public env GIT_INDEX_FILE="$work/index" GIT_NO_REPLACE_OBJECTS=1 git -C "$dir" -c core.fsmonitor=false \
                -c core.excludesFile=/dev/null status --porcelain=v1 -uall --ignored=matching > "$work/status"
    } || result=1
    if [[ $result -eq 0 ]]; then grep -v '\.DS_Store$' "$work/status" | head -5 || true; fi
    rm -rf "$work"
    return $result
}

# The checkout that this scratch directory builds from: its state in SwiftPM, its origin, its
# revision, the branch and its files.
check_checkout() {
    local app=$1 scratch=$2 revision=$3 checkout state found origin source
    local again="run Scripts/check.sh --locked"
    checkout="$scratch/checkouts/BobukKit" state="$scratch/workspace-state.json"
    [[ ! -e "$app/Packages/BobukKit" && ! -L "$app/Packages/BobukKit" ]] \
        || kit_die "Packages/BobukKit replaces the pinned package (swift package edit); remove it: swift package unedit BobukKit."
    [[ -f "$state" && -d "$checkout" ]] || kit_die "No SwiftPM checkout of BobukKit in $scratch; $again."
    [[ ! -L "$checkout" ]] || kit_die "The SwiftPM checkout $checkout is a symbolic link; remove it and $again."
    found=$(jq -r --arg id "$KIT_IDENTITY" '[.object.dependencies[] | select(.packageRef.identity == $id)]
        | if length != 1 then "\(length) entries" else .[0]
          | "\(.state.name) \(.packageRef.kind) \(.packageRef.location) \(.subpath) \(.state.checkoutState.branch // "none") \(.state.checkoutState.revision // "none")" end' \
        "$state" 2>/dev/null) || kit_die "Cannot read $state; remove $scratch and $again."
    [[ "$found" != edited* ]] || kit_die "BobukKit is in edit mode in $scratch; run swift package unedit BobukKit."
    [[ "$found" == "sourceControlCheckout remoteSourceControl $KIT_URL BobukKit $KIT_BRANCH $revision" ]] \
        || kit_die "SwiftPM in $scratch uses BobukKit \"$found\", not $KIT_URL $KIT_BRANCH $revision; $again."
    found=$(local_git "$checkout" rev-parse --verify -q HEAD) || kit_die "$checkout is not a git checkout; remove it and $again."
    [[ "$found" == "$revision" ]] \
        || kit_die "The SwiftPM checkout $checkout is at $found, not at the locked $revision; $again."
    # The checkout is a clone of SwiftPM's own bare repository. That one names the source which was
    # really fetched and has its branches; SwiftPM does not refresh those of the checkout.
    source=$(local_git "$checkout" config --local --get remote.origin.url) || source=unknown
    [[ "$source" == /* && -d "$source" ]] || kit_die "The SwiftPM checkout $checkout came from $source, not from SwiftPM's repository; remove $scratch and $again."
    origin=$(local_git "$source" config --local --get remote.origin.url) || origin=unknown
    [[ "$origin" == "$KIT_URL" ]] || kit_die "The SwiftPM checkout $checkout came from $origin, not from $KIT_URL; remove $scratch and $again."
    local_git "$source" merge-base --is-ancestor "$revision" "refs/heads/$KIT_BRANCH" 2>/dev/null \
        || kit_die "The locked revision $revision is not on branch $KIT_BRANCH of $KIT_URL."
    found=$(local_changes "$checkout" "$revision") || kit_die "Cannot compare $checkout with $revision; remove it and $again."
    [[ -z "$found" ]] || kit_die "The SwiftPM checkout $checkout has local changes; remove it and $again:"$'\n'"$found"
}

# --- The release kit in the app: Scripts/release and the entry points ---------------------------

entries() { sed -n -E "s/^$2[[:space:]]+([A-Za-z0-9_.-]+)[[:space:]]*\$/\1/p" "$1/ENTRIES"; }

# ENTRIES lists exactly the files of ReleaseKit/entry.
check_inventory() {
    local kit=$1 listed present
    [[ -f "$kit/release/ENTRIES" ]] || kit_die "The kit has no ReleaseKit/release/ENTRIES."
    listed=$(entries "$kit/release" managed | LC_ALL=C sort) present=$(cd "$kit/entry" && ls | LC_ALL=C sort)
    [[ -n "$listed" && "$listed" == "$present" ]] || kit_die "ReleaseKit/release/ENTRIES does not list the files of ReleaseKit/entry."
}

# "<sha256>  <path in Scripts>" of every managed file; sync writes it to
# Scripts/release/.bobukkit-files, so test_spm_consumer.sh finds a changed copy without the kit.
managed_hashes() { # release folder, entry folder
    { (cd "$1" && find . -type f ! -name .bobukkit-release ! -name .bobukkit-files ! -name .DS_Store -exec shasum -a 256 {} + | sed 's@  \./@  release/@')
      (cd "$2" && entries "$1" managed | while IFS= read -r name; do shasum -a 256 "$name"; done)
    } | LC_ALL=C sort -k2
}

# True when some revision of the kit shipped this very file as the entry point $2.
kit_shipped() {
    local kit=$1 name=$2 file=$3 blob commit
    blob=$(local_git "$kit" hash-object --no-filters "$file" 2>/dev/null) || return 1
    while IFS= read -r commit; do
        [[ "$(local_git "$kit" rev-parse -q --verify "$commit:./entry/$name" 2>/dev/null)" != "$blob" ]] || return 0
    done < <(local_git "$kit" rev-list HEAD -- "entry/$name" 2>/dev/null)
    return 1
}

was_managed() { # app name: the marked copy in the app owns this entry point
    local release="$1/Scripts/release"
    [[ "$(cat "$release/.bobukkit-release" 2>/dev/null)" == "$RELEASE_MARKER" ]] || return 1
    if [[ -f "$release/ENTRIES" ]]; then entries "$release" managed | grep -qxF "$2"
    else [[ " $LEGACY_ENTRIES " == *" $2 "* ]]; fi
}

retired_entries() { # app kit: names that the kit no longer manages
    { entries "$2/release" obsolete
      if [[ -f "$1/Scripts/release/ENTRIES" ]]; then entries "$1/Scripts/release" managed; fi
    } | LC_ALL=C sort -u | while IFS= read -r name; do
        entries "$2/release" managed | grep -qxF "$name" || printf '%s\n' "$name"
    done
}

# Refuse before the first write whatever sync_release would not own.
preflight_release() {
    local app=$1 kit=$2 name file
    [[ -f "$app/release.env" ]] || return 0
    [[ ! -L "$app/Scripts" && ! -L "$app/Scripts/release" ]] || kit_die "Refusing symlinked Scripts/release: $app"
    check_inventory "$kit"
    while IFS= read -r name; do
        file="$app/Scripts/$name"
        [[ ! -L "$file" ]] || kit_die "Refusing symlinked Scripts/$name: $app"
        [[ -e "$file" ]] || continue
        [[ -f "$file" ]] || kit_die "Scripts/$name of $app is not a file."
        was_managed "$app" "$name" || cmp -s "$kit/entry/$name" "$file" || kit_shipped "$kit" "$name" "$file" \
            || kit_die "Scripts/$name of $app belongs to the app, and the kit now has an entry point of that name; rename the app's file first."
    done < <(entries "$kit/release" managed)
    while IFS= read -r name; do
        file="$app/Scripts/$name"
        [[ -e "$file" || -L "$file" ]] || continue
        [[ -f "$file" && ! -L "$file" ]] && kit_shipped "$kit" "$name" "$file" \
            || kit_die "Scripts/$name of $app is no longer an entry point of the kit but has local changes; rename or remove it first."
    done < <(retired_entries "$app" "$kit")
}

sync_release() {
    local app=$1 kit=$2 release="$1/Scripts/release" name
    [[ -f "$app/release.env" ]] || return 0
    preflight_release "$app" "$kit"
    while IFS= read -r name; do rm -f "$app/Scripts/$name"; done < <(retired_entries "$app" "$kit")
    mkdir -p "$release"
    rsync -a --checksum --delete --exclude=.bobukkit-release --exclude=.bobukkit-files "$kit/release/" "$release/" \
        || kit_die "Cannot copy the release kit into $release; the copy is not complete, start the cycle again."
    printf '%s\n' "$RELEASE_MARKER" > "$release/.bobukkit-release"
    managed_hashes "$kit/release" "$kit/entry" > "$release/.bobukkit-files"
    # A new file each time: the running update_bobukkit.sh or check.sh keeps its old one.
    while IFS= read -r name; do
        cp -p "$kit/entry/$name" "$app/Scripts/.$name.bobukkit"
        mv -f "$app/Scripts/.$name.bobukkit" "$app/Scripts/$name"
    done < <(entries "$kit/release" managed)
}

same_mode() { if [[ -x "$1" ]]; then [[ -x "$2" ]]; else [[ ! -x "$2" ]]; fi; }

# Print every difference between the app's copies and the kit; fail when there is one.
compare_release() {
    local app=$1 kit=$2 release="$1/Scripts/release" name file status=0
    [[ -f "$app/release.env" ]] || return 0
    [[ ! -L "$app/Scripts" && ! -L "$release" ]] || { echo "Refusing symlinked Scripts/release: $app" >&2; return 1; }
    diff -qr -x .bobukkit-release -x .bobukkit-files "$kit/release" "$release" >&2 || status=1
    if [[ -n "$(find "$release" -type l 2>/dev/null)" ]]; then
        echo "$app: Scripts/release has symbolic links" >&2; status=1
    fi
    [[ "$(cat "$release/.bobukkit-release" 2>/dev/null)" == "$RELEASE_MARKER" ]] \
        || { echo "$app: Scripts/release has no BobukKit marker" >&2; status=1; }
    managed_hashes "$kit/release" "$kit/entry" | cmp -s - "$release/.bobukkit-files" \
        || { echo "$app: Scripts/release/.bobukkit-files is not the list of the kit's files" >&2; status=1; }
    while IFS= read -r file; do
        [[ ! -f "$release/$file" ]] || same_mode "$kit/release/$file" "$release/$file" \
            || { echo "$app: Scripts/release/$file has another file mode" >&2; status=1; }
    done < <(cd "$kit/release" && find . -type f)
    while IFS= read -r name; do
        file="$app/Scripts/$name"
        if [[ ! -e "$file" ]]; then echo "$app: Scripts/$name is missing" >&2; status=1
        elif [[ -L "$file" ]] || ! cmp -s "$kit/entry/$name" "$file" || ! same_mode "$kit/entry/$name" "$file"; then
            echo "$app: Scripts/$name differs from ReleaseKit/entry" >&2; status=1
        fi
    done < <(entries "$kit/release" managed)
    while IFS= read -r name; do
        [[ ! -e "$app/Scripts/$name" && ! -L "$app/Scripts/$name" ]] \
            || { echo "$app: Scripts/$name is an obsolete entry point of the kit" >&2; status=1; }
    done < <(entries "$kit/release" obsolete)
    [[ $status -eq 0 ]] || { echo "Release kit drift: $app" >&2; return 1; }
}

# --- check and locked ---------------------------------------------------------------------------

# Check with the scripts of the locked revision, unpacked from the objects of the SwiftPM checkout.
check_pinned() {
    local app=$1 scratch revision checkout work status=0
    scratch=$(scratch_path "$app" "${2:-}")
    revision=$(locked_revision "$app")
    checkout="$scratch/checkouts/BobukKit"
    if ! local_git "$checkout" cat-file -e "$revision^{commit}" 2>/dev/null; then
        # The reason may be the declaration; otherwise the checkout is missing or another one.
        check_declaration "$app"
        check_checkout "$app" "$scratch" "$revision"
        kit_die "The SwiftPM checkout $checkout does not have the locked $revision; run Scripts/check.sh --locked."
    fi
    work=$(mktemp -d "${TMPDIR:-/tmp}/bobukkit-locked.XXXXXX")
    local_git "$checkout" archive --format=tar "$revision" VERSION ReleaseKit 2>/dev/null | tar -xf - -C "$work" 2>/dev/null || true
    if [[ -f "$work/ReleaseKit/release/dependency.sh" ]]; then
        bash "$work/ReleaseKit/release/dependency.sh" compare "$app" "$scratch" "$revision" || status=1
    else
        echo "bobukkit: The locked revision $revision is older than the SwiftPM support of the kit; start a new cycle with Scripts/check.sh." >&2
        status=1
    fi
    rm -rf "$work"
    return $status
}

# Runs from the unpacked locked revision: this file's own folder is the expected release kit.
compare_pinned() {
    local app=$1 scratch=$2 revision=$3 kit
    kit=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
    check_declaration "$app"
    [[ "$(locked_revision "$app")" == "$revision" ]] || kit_die "Package.resolved changed during the check."
    check_checkout "$app" "$scratch" "$revision"
    [[ ! -e "$app/Vendor/BobukKit" && ! -L "$app/Vendor/BobukKit" ]] \
        || kit_die "Vendor/BobukKit is left over next to the pinned package; run Scripts/update_bobukkit.sh."
    check_inventory "$kit"
    compare_release "$app" "$kit" \
        || kit_die "The managed files differ from the locked $revision; restore them from git, or start a new cycle with Scripts/check.sh."
    echo "BobukKit $(cat "$kit/../VERSION") ${revision:0:12}: $app (locked, checked)"
}

# SwiftPM with the locked versions only, without the person's Git, netrc or Keychain credentials.
resolve_locked() {
    public swift package --package-path "$1" --scratch-path "$2" --disable-netrc --disable-keychain \
        resolve --force-resolved-versions >&2
}

locked_pinned() {
    local app=$1 scratch before
    scratch=$(scratch_path "$app" "${2:-}")
    check_declaration "$app"
    before=$(file_hash "$app/Package.resolved")
    resolve_locked "$app" "$scratch" || kit_die "SwiftPM cannot resolve the locked versions of $app."
    [[ "$(file_hash "$app/Package.resolved")" == "$before" ]] || kit_die "SwiftPM changed Package.resolved of $app."
    check_pinned "$app" "$scratch"
}

# --- sync: a new verification cycle --------------------------------------------------------------

# The kit is a fresh, unchanged clone of public main. update_bobukkit.sh passes the revision that
# it fetched; any other caller (an older updater, a checkout of the kit) must still be at public main.
check_clone() {
    local root=$1 head current changes
    head=$(local_git "$root" rev-parse --verify -q HEAD) && [[ "$(local_git "$root" rev-parse --show-prefix)" == '' ]] \
        || kit_die "$root is not a clone of the kit; use Scripts/update_bobukkit.sh of the app."
    [[ "$(local_git "$root" config --local --get remote.origin.url)" == "$KIT_URL" ]] \
        || kit_die "A pinned app takes the kit only from $KIT_URL; use its own Scripts/update_bobukkit.sh without BOBUKKIT_REPO."
    [[ "$head" == "$(local_git "$root" rev-parse --verify -q "refs/remotes/origin/$KIT_BRANCH")" ]] \
        || kit_die "The kit is at $head, not at $KIT_BRANCH of $KIT_URL; a pinned app follows only $KIT_BRANCH."
    changes=$(local_changes "$root" "$head") || kit_die "Cannot compare $root with $head."
    changes=$(grep -v -E '^!! (\.build|\.swiftpm)/' <<<"$changes" || true)
    [[ -z "$changes" ]] || kit_die "The clone of the kit has local changes:"$'\n'"$changes"
    if [[ -n "${BOBUKKIT_FETCHED_REVISION:-}" ]]; then current=$BOBUKKIT_FETCHED_REVISION
    else current=$(cd / && public git ls-remote "$KIT_URL" "refs/heads/$KIT_BRANCH" | cut -f1) || current=""; fi
    [[ "$head" == "$current" ]] || kit_die "The kit is at $head, public $KIT_BRANCH at ${current:-unknown}; use Scripts/update_bobukkit.sh of the app."
    printf '%s\n' "$head"
}

# Vendor/BobukKit may go only when it is the marked snapshot with nothing of the app in it.
preflight_vendor() {
    local vendor="$1/Vendor/BobukKit" work foreign
    [[ ! -L "$1/Vendor" && ! -L "$vendor" ]] || kit_die 'Refusing symlinked vendor directory.'
    [[ -e "$vendor" ]] || return 0
    [[ -d "$vendor" ]] || kit_die "$vendor is not a directory."
    [[ -n "$(ls -A "$vendor")" ]] || return 0
    [[ -f "$vendor/.bobukkit-vendor" && -f "$vendor/MANIFEST.sha256" ]] || kit_die "Refusing unmarked directory: $vendor"
    work=$(mktemp -d "${TMPDIR:-/tmp}/bobukkit-vendor.XXXXXX")
    cut -c67- "$vendor/MANIFEST.sha256" | LC_ALL=C sort > "$work/listed"
    (cd "$vendor" && find . \( -path ./.build -o -path ./.swiftpm \) -prune -o ! -type d ! -name .DS_Store \
        ! -path ./MANIFEST.sha256 -print) | LC_ALL=C sort > "$work/present"
    foreign=$(comm -13 "$work/listed" "$work/present" | head -5)
    [[ -n "$foreign" ]] || foreign=$(cd "$vendor" && { shasum -a 256 -c MANIFEST.sha256 2>/dev/null || true; } | grep -v ': OK$' | head -5 || true)
    rm -rf "$work"
    [[ -z "$foreign" ]] || kit_die "$vendor has files that are not of the kit's snapshot; move them out first:"$'\n'"$foreign"
}

# The pins in SwiftPM's own format; jq gets the filter and its arguments.
write_lock() {
    local lock=$1 work; shift
    work=$(mktemp "$(dirname "$lock")/.Package.resolved.XXXXXX")
    if jq -S --indent 2 "$@" "$lock" | sed -E 's/^( *"[^"]*"): /\1 : /' > "$work" && [[ -s "$work" ]]; then
        chmod 644 "$work"
        cmp -s "$work" "$lock" || cat "$work" > "$lock"
        rm -f "$work"
    else
        rm -f "$work"; return 1
    fi
}
other_pins() { jq -c --arg id "$KIT_IDENTITY" '.pins[] | select(.identity != $id)' "$1"; }

# Record the revision in Package.resolved and check it out. Every other pin stays as it is; when
# anything fails, the old lock is back.
pin_revision() (
    app=$1 root=$2 revision=$3 lock="$1/Package.resolved"
    work=$(mktemp -d "${TMPDIR:-/tmp}/bobukkit-pin.XXXXXX")
    had=false
    restore() {
        local result=$?
        if [[ $result -ne 0 ]]; then
            if $had; then cat "$work/before" > "$lock"; else rm -f "$lock"; fi
            echo "bobukkit: Package.resolved of $app is as it was before the update." >&2
        fi
        rm -rf "$work"
    }
    if [[ -f "$lock" ]]; then cp "$lock" "$work/before"; had=true; fi
    trap restore EXIT
    if $had; then
        jq -e '(.version == 2 or .version == 3) and (.pins | type == "array")' "$lock" >/dev/null 2>&1 \
            || kit_die "Package.resolved is malformed; restore it from git (or delete it when it never was committed) and start again."
        other_pins "$lock" > "$work/pins"
        if grep -qF "\"$KIT_IDENTITY\"" "$lock"; then
            old=$(locked_revision "$app") || exit 1
            if [[ "$old" != "$revision" ]]; then
                local_git "$root" merge-base --is-ancestor "$old" "$revision" 2>/dev/null \
                    || kit_die "Public $KIT_BRANCH $revision does not contain the locked $old; refusing an older or rewritten kit."
            fi
        fi
    else
        : > "$work/pins"
    fi
    if ! $had || ! grep -qF "\"$KIT_IDENTITY\"" "$lock"; then
        # The first pin: SwiftPM writes it with its own origin hash, at whatever main is by then.
        public swift package --package-path "$app" --disable-netrc --disable-keychain resolve >&2 \
            || kit_die "SwiftPM cannot resolve $app."
    fi
    write_lock "$lock" --arg id "$KIT_IDENTITY" --arg revision "$revision" \
        '(.pins[] | select(.identity == $id) | .state.revision) = $revision' || kit_die "Cannot write Package.resolved."
    [[ "$(locked_revision "$app")" == "$revision" ]] || kit_die "SwiftPM did not lock BobukKit."
    written=$(file_hash "$lock")
    resolve_locked "$app" "$app/.build" \
        || kit_die "SwiftPM cannot resolve $app at $revision. When Package.swift has other new dependencies, run swift package resolve first."
    [[ "$(file_hash "$lock")" == "$written" ]] || kit_die "SwiftPM changed Package.resolved while it resolved $revision."
    changed=$(other_pins "$lock" | grep -vxF -f - "$work/pins" || true)
    [[ -z "$changed" ]] || kit_die "The update would change other pins; resolve and commit them on their own first:"$'\n'"$changed"
)

sync_pinned() {
    local app=$1 kit root revision
    kit=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd) root=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)
    revision=$(check_clone "$root")
    [[ ! -L "$app/Package.resolved" ]] || kit_die "Package.resolved is a symbolic link."
    check_manifest "$app"
    preflight_vendor "$app"
    preflight_release "$app" "$kit"
    pin_revision "$app" "$root" "$revision"
    sync_release "$app" "$kit"
    if [[ -d "$app/Vendor/BobukKit" ]]; then
        rm -rf "$app/Vendor/BobukKit"
        rmdir "$app/Vendor" 2>/dev/null || true
    fi
    echo "BobukKit $(cat "$root/VERSION") ${revision:0:12}: $app (pinned)"
}

dependency_main() {
    local command=${1:-} app
    [[ $# -ge 2 ]] || { echo 'Usage: dependency.sh mode|revision|locked|check|sync <app> [scratch]' >&2; exit 2; }
    app=$(cd "$2" && pwd -P)
    case "$command" in
        mode) kit_mode "$app" ;;
        revision) locked_revision "$app" ;;
        locked) locked_pinned "$app" "${3:-}" ;;
        check) check_pinned "$app" "${3:-}" ;;
        compare) compare_pinned "$app" "$3" "$4" ;;
        sync) sync_pinned "$app" ;;
        *) echo "Unknown command: $command" >&2; exit 2 ;;
    esac
}
# Sourced by Scripts/sync.sh for the functions; run by everything else.
if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then dependency_main "$@"; exit; fi
