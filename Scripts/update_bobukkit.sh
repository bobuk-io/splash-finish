#!/usr/bin/env bash
# Take BobukKit into this app from a fresh public clone, so no sibling checkout is needed.
#   Scripts/update_bobukkit.sh            a new verification cycle: fetch public main once, pin that
#                                         revision in Package.resolved and copy Scripts/release and
#                                         the entry points from the same revision, then check
#   Scripts/update_bobukkit.sh --locked   resolve exactly Package.resolved, then --check; never
#                                         looks at main
#   Scripts/update_bobukkit.sh --check    read-only: compare the app with its locked revision
# --locked and --check take --scratch-path <dir> (default .build).
# Scripts/check.sh runs a cycle together with the app's build and tests.
#
# An app that still has Vendor/BobukKit gets the snapshot instead: [ref] (default main) names the
# kit to copy, --check [ref] compares the copies with the kit at ref, --locked does nothing, and
# BOBUKKIT_REPO is the kit to clone (a local checkout works too). The update of a pinned app refuses
# both before it fetches anything: it takes only public main.
set -euo pipefail

# One function, so that bash has read this file before the update replaces it.
main() {
    local app dependency command=update scratch='' ref='' mode='' tmp kit repo public fetch
    app=$(cd "$(dirname "$0")/.." && pwd -P)
    dependency="$app/Scripts/release/dependency.sh"
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --check|--locked) command=${1#--} ;;
            --scratch-path) scratch=${2:?--scratch-path needs a directory}; shift ;;
            -*) echo 'Usage: Scripts/update_bobukkit.sh [--check|--locked [--scratch-path dir]] [ref]' >&2; exit 2 ;;
            *) [[ -z "$ref" ]] || { echo 'Only one ref, please.' >&2; exit 2; }; ref=$1 ;;
        esac
        shift
    done
    if [[ "$command" != update ]]; then
        [[ -f "$dependency" ]] || { echo 'bobukkit: Scripts/release/dependency.sh is missing; restore it from git, or run Scripts/update_bobukkit.sh.' >&2; exit 1; }
        mode=$(bash "$dependency" mode "$app")
        if [[ "$mode" == pinned ]]; then
            [[ -z "$ref" ]] || { echo "bobukkit: A pinned app is compared with Package.resolved, not with $ref." >&2; exit 2; }
            exec bash "$dependency" "$command" "$app" "$scratch"
        fi
        if [[ "$command" == locked ]]; then echo 'bobukkit: Vendor/BobukKit is part of this app; nothing to resolve.'; exit 0; fi
    else
        # A missing or broken dependency.sh leaves the mode unknown; the update restores the file, and
        # the fetched kit then decides the mode by itself.
        if [[ -f "$dependency" ]]; then mode=$(bash "$dependency" mode "$app" 2>/dev/null) || mode=''; fi
        if [[ "$mode" == pinned && -n "$ref" ]]; then
            echo "bobukkit: A pinned app follows only public main, not $ref; nothing was changed. Run Scripts/update_bobukkit.sh without a ref." >&2; exit 2
        fi
        if [[ "$mode" == pinned && -n "${BOBUKKIT_REPO:-}" ]]; then
            echo 'bobukkit: A pinned app takes the kit only from https://github.com/bobuk-io/BobukKit.git; nothing was changed. Unset BOBUKKIT_REPO.' >&2; exit 2
        fi
    fi

    repo=${BOBUKKIT_REPO:-https://github.com/bobuk-io/BobukKit.git}
    tmp=$(mktemp -d "${TMPDIR:-/tmp}/bobukkit-update.XXXXXX")
    # shellcheck disable=SC2064
    trap "rm -rf '$tmp'" EXIT
    kit="$tmp/BobukKit"
    # The public repository needs no account: no Git configuration, netrc, credential helper or prompt.
    public=(env HOME=/var/empty GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null GIT_TERMINAL_PROMPT=0
            GIT_ASKPASS=/usr/bin/false SSH_ASKPASS=/usr/bin/false GIT_SSH_COMMAND=/usr/bin/false)
    # shellcheck disable=SC2046
    unset $(git rev-parse --local-env-vars)
    if [[ -z "${BOBUKKIT_REPO:-}" ]]; then fetch=("${public[@]}"); else fetch=(env); fi
    (cd "$tmp" && "${fetch[@]}" git clone --quiet --no-checkout "$repo" "$kit") \
        || { echo "bobukkit: Cannot fetch $repo; nothing was changed." >&2; exit 1; }
    "${public[@]}" git -C "$kit" -c advice.detachedHead=false checkout --quiet "${ref:-main}" 2>/dev/null \
        || "${public[@]}" git -C "$kit" -c advice.detachedHead=false checkout --quiet "origin/${ref:-main}"
    # A kit without dependency.sh does not know pinned apps: its sync.sh would put Vendor/BobukKit and
    # the old scripts back. Only an app that surely has the snapshot may ask for one, by its ref.
    [[ -f "$kit/ReleaseKit/release/dependency.sh" || ( "$mode" == vendor && -n "$ref" ) ]] \
        || { echo "bobukkit: ${ref:-main} of $repo is an older kit than the one in this app; nothing was changed." >&2; exit 1; }
    if [[ "$command" == update ]]; then
        BOBUKKIT_FETCHED_REVISION=$("${public[@]}" git -C "$kit" rev-parse HEAD) \
            bash "$kit/Scripts/sync.sh" "$app"
    fi
    bash "$kit/Scripts/sync.sh" --check "$app"
}
main "$@"
exit
