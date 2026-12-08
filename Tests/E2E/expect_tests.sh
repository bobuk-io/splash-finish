#!/bin/bash
# Runs `swift test --filter FILTER` and checks what XCTest reports, because `swift test` exits 0
# when tests are skipped or when no test matches.
#
#   Tests/E2E/expect_tests.sh EXPECT FILTER
#
# EXPECT:
#   none           no test is skipped
#   all            every executed test is skipped
#   only=<Class>   every skipped test belongs to <Class>, and every test of <Class> is skipped
#
# It exits non-zero when swift test fails, when the final summary executed 0 tests, or when
# the skipped count does not match EXPECT. The caller's environment goes to swift test as is,
# e.g. SPLASH_FINISH_E2E=1 Tests/E2E/expect_tests.sh none MCPQuestionsE2ETests
set -u

usage() { echo "usage: $0 none|all|only=<Class> FILTER" >&2; exit 2; }
[ $# -eq 2 ] || usage
expect=$1
filter=$2
case "$expect" in
    none|all) ;;
    only=?*) ;;
    *) usage ;;
esac

cd "$(dirname "$0")/../.." || exit 2
log=$(mktemp -t splash-finish-expect-tests) || exit 2
trap 'rm -f "$log"' EXIT

fail() { echo "expect_tests: FAIL: $*" >&2; exit 1; }

swift test --filter "$filter" 2>&1 | tee "$log"
status=${PIPESTATUS[0]}
[ "$status" -eq 0 ] || fail "swift test exited with $status"

# The last XCTest summary covers every selected test:
#   Executed 6 tests, with 2 tests skipped and 0 failures (0 unexpected) in 1.2 (1.2) seconds
summary=$(grep -E '^[[:space:]]*Executed [0-9]+ tests?, with ' "$log" | tail -n 1)
[ -n "$summary" ] || fail "no XCTest summary in the output"
executed=$(printf '%s\n' "$summary" | sed -E 's/^[[:space:]]*Executed ([0-9]+) tests?,.*/\1/')
skipped=$(printf '%s\n' "$summary" | sed -nE 's/.* with ([0-9]+) tests? skipped.*/\1/p')
skipped=${skipped:-0}
[ "$executed" -gt 0 ] || fail "the final summary executed 0 tests (does FILTER '$filter' match anything?)"

case "$expect" in
    none)
        [ "$skipped" -eq 0 ] || fail "expected no skipped test, $skipped of $executed were skipped"
        ;;
    all)
        [ "$skipped" -eq "$executed" ] || fail "expected every test skipped, $skipped of $executed were skipped"
        ;;
    only=*)
        class=${expect#only=}
        # One line per finished test case: "<Class> <passed|failed|skipped>".
        cases=$(sed -nE "s/^Test Case '-\[[A-Za-z0-9_]+\.([A-Za-z0-9_]+) [A-Za-z0-9_:]+\]' (passed|failed|skipped) .*/\1 \2/p" "$log")
        in_class=$(printf '%s\n' "$cases" | awk -v c="$class" '$1 == c' | grep -c . )
        in_class_skipped=$(printf '%s\n' "$cases" | awk -v c="$class" '$1 == c && $2 == "skipped"' | grep -c . )
        skipped_elsewhere=$(printf '%s\n' "$cases" | awk -v c="$class" '$1 != c && $2 == "skipped" { print $1 }' | sort -u | tr '\n' ' ')
        [ "$in_class" -gt 0 ] || fail "no test of $class ran"
        [ -z "$skipped_elsewhere" ] || fail "tests outside $class were skipped: $skipped_elsewhere"
        [ "$in_class_skipped" -eq "$in_class" ] || fail "only $in_class_skipped of $in_class tests of $class were skipped"
        [ "$skipped" -eq "$in_class_skipped" ] || fail "the summary skipped $skipped tests, the test cases show $in_class_skipped"
        ;;
esac

echo "expect_tests: OK: $expect, $executed executed, $skipped skipped ($filter)"
