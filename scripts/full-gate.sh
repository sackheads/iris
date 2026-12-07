#!/usr/bin/env bash
# The full-suite gate a PR needs, run in the host-wide build slot (rule 33, #1528): the serial suite
# (`swift test --no-parallel`; parallel misses deadlines, AGENTS.md's CI section), then
# scripts/check-warnings.sh. It takes the slot itself (scripts/build-slot.py run), so a dev Iris hosts
# and an outside session can't run two gates at once. When someone else holds the slot it exits 75 at
# once and names them: try again later, or ask them.
#
# Green means: both exit 0, Swift Testing's summary is a ✔ line (a ━ "passed with N known issues"
# fails CI, #1348), and XCTest reports 0 failures. The full log stays in $TMPDIR; this prints the
# summary lines, any failing ones, and the log's path.
#
#   scripts/full-gate.sh                     # GATE_MAX_MINUTES (default 60) bounds the whole run
set -uo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
root="$(cd "$here/.." && pwd)"
cd "$root" || exit 2

if [ "${BUILD_SLOT_HELD:-}" != 1 ]; then
    exec "$here/build-slot.py" run --purpose "full gate: $(basename "$root") @ $(git rev-parse --short HEAD 2>/dev/null)" \
        --max-minutes "${GATE_MAX_MINUTES:-60}" -- "$0" "$@"
fi

log=$(mktemp "${TMPDIR:-/tmp}/iris-full-gate.XXXXXX")
echo "full-gate: swift test --no-parallel (log: $log)"
swift test --no-parallel >"$log" 2>&1
test_status=$?
grep -E 'Test run with [0-9]+ tests?|Executed [0-9]+ tests?, with' "$log" | tail -n 3
grep -E '✘ Test .* (failed|recorded an issue)' "$log" | head -n 40

echo "full-gate: scripts/check-warnings.sh"
"$here/check-warnings.sh" >>"$log" 2>&1
warnings_status=$?
# check-warnings prints our own warnings with repo-relative paths, then its verdict.
grep -E '^check-warnings:|^(Sources|Tests)/[^:]+:[0-9]+:[0-9]+: warning:' "$log" | tail -n 20

# The same two checks as CI's Tests step (.github/workflows/test.yml).
if [ "$test_status" -eq 0 ] && [ "$warnings_status" -eq 0 ] \
    && grep -qE '^✔ Test run with [0-9]+ tests? in [0-9]+ suites? passed' "$log" \
    && grep -E 'Executed [0-9]+ tests?, with' "$log" | tail -n 1 | grep -qE 'Executed [1-9][0-9]* tests?, with 0 failures'; then
    echo "full-gate: green"
    exit 0
fi
echo "full-gate: NOT green (swift test exit $test_status, check-warnings exit $warnings_status); log: $log" >&2
exit 1
