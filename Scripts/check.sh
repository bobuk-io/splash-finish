#!/usr/bin/env bash
# The checks of this app: swift build, the full swift test (with TEST_ARGS) and EXTRA_TESTS of
# release.env.
#   Scripts/check.sh            a new cycle: take public BobukKit main with update_bobukkit.sh, then
#                               check the app with it. A changed Package.resolved or Scripts/ needs a
#                               new commit of the app, after the checks pass
#   Scripts/check.sh --locked   the same checks with the committed Package.resolved; never looks at
#                               main and changes no tracked file. Review, the Merge train, packaging
#                               and a Deploy use the locked revision
set -euo pipefail

# One function, so that bash has read this file before the update replaces it.
main() {
    local app mode before='' flags=()
    app=$(cd "$(dirname "$0")/.." && pwd -P)
    cd "$app"
    case "$*" in
        '')
            bash Scripts/update_bobukkit.sh
            # The checks of the kit that is in the app now.
            exec bash Scripts/check.sh --locked ;;
        --locked) ;;
        *) echo 'Usage: Scripts/check.sh [--locked]' >&2; exit 2 ;;
    esac
    TEST_ARGS='' EXTRA_TESTS=''
    # shellcheck source=/dev/null
    source ./release.env
    bash Scripts/update_bobukkit.sh --locked
    mode=$(bash Scripts/release/dependency.sh mode "$app")
    if [[ "$mode" == pinned ]]; then
        flags=(--force-resolved-versions)
        before=$(shasum -a 256 Package.resolved)
    fi
    swift build ${flags[@]+"${flags[@]}"}
    # shellcheck disable=SC2086
    swift test ${flags[@]+"${flags[@]}"} $TEST_ARGS
    if [[ -n "$EXTRA_TESTS" ]]; then bash -c "$EXTRA_TESTS"; fi
    if [[ "$mode" == pinned ]]; then
        [[ "$(shasum -a 256 Package.resolved)" == "$before" ]] || { echo 'check: the checks changed Package.resolved.' >&2; exit 1; }
        bash Scripts/update_bobukkit.sh --check
    fi
    echo "CHECKS_PASSED: $app"
}
main "$@"
exit
