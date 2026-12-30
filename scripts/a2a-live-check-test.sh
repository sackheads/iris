#!/usr/bin/env bash
# Tests scripts/a2a-live-check.sh (#1822) with stub configs and a stub test-filter: no gateway, no tokens, no build.
# Exits non-zero on the first wrong answer.
set -uo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
check="$here/a2a-live-check.sh"
tmp=$(mktemp -d -t a2a-live-check-test)
trap 'rm -rf "$tmp"' EXIT
fail=0
expected=$(grep -cE '^[[:space:]]*@Test\(' "$here/../Tests/irisTests/A2ALive/A2ALiveTests.swift")

# Placeholder files, never real tokens. The URL carries a marker that must never be printed.
for f in inbox peer nosubmit expired key; do echo "placeholder-$f" > "$tmp/$f"; chmod 600 "$tmp/$f"; done
good() {
    cat <<EOF
# a comment, and a blank line

IRIS_A2A_LIVE_URL=https://never-printed.invalid
IRIS_A2A_LIVE_INBOX_TOKEN_FILE=$tmp/inbox
IRIS_A2A_LIVE_PEER_TOKEN_FILE=$tmp/peer
IRIS_A2A_LIVE_NOSUBMIT_TOKEN_FILE=$tmp/nosubmit
IRIS_A2A_LIVE_EXPIRED_TOKEN_FILE=$tmp/expired
IRIS_A2A_LIVE_GATEWAY_KEY_FILE=$tmp/key
EOF
}

# expect <want exit> <name> <text the output must contain> <config file> [args...]
expect() {
    local want="$1" name="$2" needle="$3" config="$4"; shift 4
    local out got
    out=$(IRIS_A2A_LIVE_CONFIG="$config" A2A_LIVE_CHECK_TEST_FILTER="$tmp/stub" "$check" "$@" 2>&1); got=$?
    if [[ "$got" -ne "$want" ]]; then echo "FAIL $name: exit $got, want $want: $out"; fail=1; return; fi
    if [[ "$out" != *"$needle"* ]]; then echo "FAIL $name: output lacks '$needle': $out"; fail=1; return; fi
    if [[ "$out" == *never-printed* || "$out" == *placeholder-* || "$out" == *cGxhY2Vob2xkZXI* ]]; then echo "FAIL $name: printed a value: $out"; fail=1; return; fi
    echo "ok   $name"
}
config() { local f="$tmp/config-$1"; shift; "$@" > "$f"; echo "$f"; }
gone_peer() { good | sed "s|PEER_TOKEN_FILE=.*|PEER_TOKEN_FILE=$tmp/gone|"; }
plus() { good; echo "$1"; }
without() { good | grep -v "^$1="; }
stub() { printf '#!/bin/sh\n%s\n' "$1" > "$tmp/stub"; chmod +x "$tmp/stub"; }

# --- config: each missing or bad piece dies before anything runs, naming it ---------------------
stub 'echo "stub ran"; exit 0'
expect 1 "no config file"          "no config at $tmp/absent"            "$tmp/absent" --config-only
expect 1 "no URL"                  "IRIS_A2A_LIVE_URL isn't set"         "$(config nourl without IRIS_A2A_LIVE_URL)" --config-only
for role in INBOX PEER NOSUBMIT EXPIRED; do
    expect 1 "no $role token file" "IRIS_A2A_LIVE_${role}_TOKEN_FILE isn't set" \
        "$(config "no$role" without "IRIS_A2A_LIVE_${role}_TOKEN_FILE")" --config-only
done
expect 1 "unreadable token file"   "the file IRIS_A2A_LIVE_PEER_TOKEN_FILE names in" "$(config gone gone_peer)" --config-only
# dev-3: a token where its file's path belongs, and a base64 token alone on a line, are never echoed.
pasted_peer() { good | sed "s|PEER_TOKEN_FILE=.*|PEER_TOKEN_FILE=placeholder-token-as-path|"; }
expect 1 "a token pasted as a path, never echoed" "the file IRIS_A2A_LIVE_PEER_TOKEN_FILE names in" \
    "$(config pastedpath pasted_peer)" --config-only
expect 1 "a padded base64 token alone on a line, never echoed" "line 9 isn't NAME=value" \
    "$(config b64 plus cGxhY2Vob2xkZXItYjY0LXRva2Vu==)" --config-only
expect 1 "no gateway key"          "neither IRIS_A2A_LIVE_GATEWAY_KEY nor" "$(config nokey without IRIS_A2A_LIVE_GATEWAY_KEY_FILE)" --config-only
expect 1 "both gateway keys"       "set one" \
    "$(config bothkeys plus IRIS_A2A_LIVE_GATEWAY_KEY=mldsa65:placeholder-key)" --config-only
expect 1 "unknown variable"        "line 9 sets IRIS_A2A_LIVE_TYPO"      \
    "$(config typo plus IRIS_A2A_LIVE_TYPO=x)" --config-only
expect 1 "a line that isn't NAME=value, never echoed" "line 9 isn't NAME=value" \
    "$(config bare plus placeholder-pasted-token)" --config-only
# The planner's review: a trailing comment, trailing spaces and CRLF endings aren't part of a value.
commented() { good | sed 's|^\(IRIS_A2A_LIVE_[A-Z_]*_FILE=.*\)$|\1    # a trailing comment|'; }
expect 0 "a trailing comment after a path is ignored" "is complete" "$(config commented commented)" --config-only
spaced() { good | sed 's|$|   |'; }
expect 0 "trailing whitespace is ignored"         "is complete" "$(config spaced spaced)" --config-only
crlf() { good | sed $'s|$|\r|'; }
expect 0 "CRLF line endings are ignored"          "is complete" "$(config crlf crlf)" --config-only
expect 1 "a mistyped option isn't a log path" "unknown option --config-onyl" "$(config good good)" --config-onyl
expect 0 "complete config"         "is complete ($expected tests to run)" "$(config good good)" --config-only

# --- the run: only a full, unskipped pass passes ---------------------------------------------
cfg="$(config good good)"
pass_lines() { local i; for ((i = 1; i <= $1; i++)); do echo "echo '✔ Test \"scenario $i\" passed after 0.1 seconds.'"; done; }
summary_line() { echo "echo '✔ Test run with $1 tests in 1 suite passed after 0.5 seconds.'"; }
full_pass() { pass_lines "$expected"; summary_line "$expected"; }
stub 'echo "✔ Test run with 0 tests in 0 suites passed after 0.001 seconds."; exit 0'
expect 1 "a run of 0 tests fails"   "passed 0 tests"                 "$cfg"
# Enough passes, so only the skip itself can fail it.
stub "$(full_pass); echo '➜ Test \"scenario extra\" skipped.'; exit 0"
expect 1 "a skipped run fails"      "skipped"                        "$cfg"
stub "$(pass_lines $((expected - 1))); $(summary_line $((expected - 1))); exit 0"
expect 1 "one test short fails"     "passed $((expected - 1)) tests" "$cfg"
# #1841: exactly the declared count, in the pass lines and in the run's summary.
stub "$(pass_lines $((expected + 1))); $(summary_line $((expected + 1))); exit 0"
expect 1 "one test too many fails"  "passed $((expected + 1)) tests" "$cfg"
stub "$(pass_lines "$expected"); $(summary_line $((expected + 3))); exit 0"
expect 1 "a summary that counts more fails" "summary counts $((expected + 3)) tests" "$cfg"
stub "$(pass_lines "$expected"); exit 0"
expect 1 "no summary fails"         "summary counts no tests"        "$cfg"
stub "$(pass_lines "$expected"); echo '✘ Test run with $expected tests failed.'; exit 1"
expect 1 "a failing run fails"      "failed (exit 1)"                "$cfg"
# Coloured output still counts: the escapes are stripped, and NO_COLOR reaches the run.
colour_lines() { local i; for ((i = 1; i <= $1; i++)); do echo "printf '\\033[32m✔\\033[0m Test \"scenario $i\" passed after 0.1 seconds.\\n'"; done; }
stub "[ \"\$NO_COLOR\" = 1 ] || exit 4
$(colour_lines "$expected"); printf '\\033[32m✔\\033[0m Test run with $expected tests in 1 suite passed after 0.5 seconds.\\n'; exit 0"
expect 0 "coloured pass lines count, and NO_COLOR is set" "all $expected of A2ALiveTests' tests passed" "$cfg"
# The stub fails unless the config reached it and the calling shell's stray setting didn't.
stub "[ \"\$IRIS_A2A_LIVE\" = 1 ] && [ -n \"\$IRIS_A2A_LIVE_URL\" ] && [ -z \"\${IRIS_A2A_LIVE_GATEWAY_KEY:-}\" ] || exit 3
$(full_pass); exit 0"
IRIS_A2A_LIVE_GATEWAY_KEY=stray-from-the-shell expect 0 "a full pass passes, on the config's settings only" \
    "all $expected of A2ALiveTests' tests passed" "$cfg"

# #1841: the filter names the type exactly, never a substring of other types' names.
stub "[ \"\$1\" = '^irisTests\\.A2ALiveTests(/|\$)' ] || { echo \"filter was \$1\"; exit 5; }
$(full_pass); exit 0"
expect 0 "the filter is anchored to the type" "all $expected of A2ALiveTests' tests passed" "$cfg"

# #1841: a hung run is stopped at the bound, its whole group with it, and the check names the bound.
stub "sleep 300 & echo \$! > '$tmp/grandchild'; sleep 300"
started=$SECONDS
A2A_LIVE_CHECK_TIMEOUT_SECONDS=2 expect 1 "a hung run fails at the bound, naming it" "didn't finish within 2 seconds" "$cfg"
if (( SECONDS - started > 40 )); then echo "FAIL the bound took $((SECONDS - started)) s"; fail=1; fi
sleep 1
if [ ! -s "$tmp/grandchild" ]; then echo "FAIL the hung stub never ran"; fail=1
elif kill -0 "$(cat "$tmp/grandchild")" 2>/dev/null; then
    echo "FAIL the hung run's child outlived the bound"; kill "$(cat "$tmp/grandchild")"; fail=1
else echo "ok   and nothing it started outlives it"; fi

# The planner's review: SwiftPM's test helper leads a process group of its own, so stopping the run's group misses
# it. A grandchild like it, in its own group and deaf to INT and TERM, holding the output, is gone after the bound
# too, and the check isn't held past it.
cat > "$tmp/helper.py" <<'PY'
import os, signal, sys, time
os.setpgid(0, 0)
signal.signal(signal.SIGINT, signal.SIG_IGN); signal.signal(signal.SIGTERM, signal.SIG_IGN)
open(sys.argv[1], "w").write(str(os.getpid()))
time.sleep(300)
PY
stub "python3 '$tmp/helper.py' '$tmp/helper' & sleep 300"
started=$SECONDS
A2A_LIVE_CHECK_TIMEOUT_SECONDS=2 expect 1 "a hung run whose helper leads its own group fails at the bound" "didn't finish within 2 seconds" "$cfg"
if (( SECONDS - started > 40 )); then echo "FAIL the bound took $((SECONDS - started)) s with a helper in its own group"; fail=1; fi
sleep 1
if [ ! -s "$tmp/helper" ]; then echo "FAIL the helper stub never ran"; fail=1
elif kill -0 "$(cat "$tmp/helper")" 2>/dev/null; then
    echo "FAIL the helper in its own group outlived the bound"; kill -9 "$(cat "$tmp/helper")"; fail=1
else echo "ok   and a helper in its own group is stopped too"; fi

# dev-3's and the planner's reviews: a process is signalled only while its pid still carries the start time recorded
# for it, so a pid reused since (a peer's test helper, after the pids wrap, leading its own group) never is.
if python3 -I - "$here/a2a-live-bounded.py" <<'PY'
import importlib.util, sys
spec = importlib.util.spec_from_file_location("bounded", sys.argv[1]); m = importlib.util.module_from_spec(spec)
spec.loader.exec_module(m)
T1, T2 = "Mon Dec 22 01:00:00 2026", "Mon Dec 22 01:30:00 2026"
rows = m.parse(f"""  100    50 {T1}
  101   100 {T1}
  102     1 {T1}
93368 71923 {T2}
  600     9 {T1}
""")
assert rows[93368] == (71923, T2), rows
seen = {100: T1, 101: T1, 102: T1, 93368: T1, 103: T1}   # 93368 was ours; a peer's helper has it now; 103 is gone
assert m.live(seen, rows) == {100, 101, 102}, m.live(seen, rows)
assert m.live({1: T1}, m.parse(f"    1     0 {T1}")) == set(), "never pid 1"
tree = m.parse(f"""  100    50 {T1}
  101   100 {T1}
  102   101 {T1}
  104     7 {T1}
""")
assert m.descendants([100], tree) == {100: T1, 101: T1, 102: T1}, m.descendants([100], tree)
assert m.descendants([102, 999], tree) == {102: T1}
PY
then echo "ok   only a process still carrying its recorded start time is signalled, never a reused pid"
else echo "FAIL the reuse filter"; fail=1; fi

# dev-3's review: a Ctrl-C passed on to the run ends what it started too, background jobs that ignore SIGINT included.
stub "sleep 300 & echo \$! > '$tmp/grandchild2'; sleep 300"
IRIS_A2A_LIVE_CONFIG="$cfg" A2A_LIVE_CHECK_TEST_FILTER="$tmp/stub" "$check" >/dev/null 2>&1 & checker=$!
for _ in $(seq 1 50); do [ -s "$tmp/grandchild2" ] && break; sleep 0.2; done
started=$SECONDS
pkill -INT -f "$tmp/stub" 2>/dev/null
wait "$checker"; got=$?
if [ ! -s "$tmp/grandchild2" ]; then echo "FAIL the interrupted stub never ran"; fail=1
elif (( SECONDS - started > 30 )); then echo "FAIL the interrupt took $((SECONDS - started)) s"; fail=1
elif [ "$got" -eq 0 ]; then echo "FAIL an interrupted run passed"; fail=1
elif kill -0 "$(cat "$tmp/grandchild2")" 2>/dev/null; then
    echo "FAIL an interrupted run's background job outlived it"; kill "$(cat "$tmp/grandchild2")"; fail=1
else echo "ok   an interrupt ends the run and everything it started (exit $got)"; fi

# #1858: start times are read in UTC, so a time zone change mid-run can't make a recorded start stop matching. On a
# host whose own zone is UTC the comparison can't tell, so the second line checks the reading isn't the far zone's.
if python3 -I - "$here/a2a-live-bounded.py" <<'PY'
import importlib.util, os, subprocess, sys
spec = importlib.util.spec_from_file_location("bounded", sys.argv[1]); m = importlib.util.module_from_spec(spec)
spec.loader.exec_module(m)
def lstart(tz):
    return subprocess.run(["/bin/ps", "-o", "lstart=", "-p", str(os.getpid())], capture_output=True, text=True,
                          env={"LC_ALL": "C", "PATH": "/usr/bin:/bin", "TZ": tz}).stdout.strip()
got = m.snapshot()[os.getpid()][1]
assert got == lstart("UTC0"), (got, lstart("UTC0"))
assert got != lstart("Pacific/Kiritimati"), "UTC+14 reads differently, so the check above can tell"
PY
then echo "ok   start times are recorded in UTC, whatever the Mac's time zone"
else echo "FAIL the recorded start times follow the local time zone"; fail=1; fi

# #1858: a stdout closed early doesn't turn a finished run's status into a failure; the log still has everything.
"$here/a2a-live-bounded.py" 20 "$tmp/closed.log" /bin/sh -c 'i=0; while [ $i -lt 2000 ]; do echo "line $i of the run"; i=$((i+1)); done' \
    2>"$tmp/closed.err" | head -c 1 >/dev/null
got=${PIPESTATUS[0]}
if [ "$got" -ne 0 ]; then echo "FAIL a run whose stdout closed early exited $got: $(head -c 300 "$tmp/closed.err")"; fail=1
elif ! grep -q "line 1999 of the run" "$tmp/closed.log"; then echo "FAIL the log lost output after stdout closed"; fail=1
else echo "ok   a closed stdout keeps a finished run's status (0), and the log has every line"; fi

# #1841: a cut reads only the documented config; a leftover IRIS_A2A_LIVE_CONFIG never reaches the check. release.sh
# can't run here (it signs and notarizes), so this pins the line both its calls go through.
if grep -qF 'LIVE_CHECK=(env -u A2A_LIVE_CHECK_TEST_FILTER -u A2A_LIVE_CHECK_TIMEOUT_SECONDS -u IRIS_A2A_LIVE_CONFIG' \
        "$here/release.sh" && [ "$(grep -c '"${LIVE_CHECK\[@\]}"' "$here/release.sh")" -eq 2 ] \
        && ! grep -q 'a2a-live-check.sh"* --config-only\|a2a-live-check.sh"* "\$WORK' "$here/release.sh"; then
    echo "ok   release.sh runs the check without IRIS_A2A_LIVE_CONFIG, both times"
else echo "FAIL release.sh can run the check with IRIS_A2A_LIVE_CONFIG"; fail=1; fi

exit $fail
