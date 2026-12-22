#!/usr/bin/env bash
# Tests scripts/build-slot.py (#1528) against a slot directory of its own (BUILD_SLOT_DIR), never the real one. Exits
# non-zero on the first wrong answer. A "minute" is a second here (BUILD_SLOT_TEST_MINUTE_SECONDS).
set -uo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
slot="$here/build-slot.py"
work=$(mktemp -d -t iris-build-slot-test)
pids=()
cleanup() {
    for pid in "${pids[@]}"; do kill "$pid" 2>/dev/null; done
    chmod -R u+w "$work" 2>/dev/null
    rm -rf "$work"
}
trap cleanup EXIT
export BUILD_SLOT_DIR="$work/slot"
export BUILD_SLOT_TEST_MINUTE_SECONDS=1
fail=0

check() { # check <name> <wanted> <got>
    if [ "$2" = "$3" ]; then echo "ok   $1"; else echo "FAIL $1: wanted [$2], got [$3]"; fail=1; fi
}
# holder <var>: a live process to hold a claim, its pid in <var>; killed at the end.
holder() { sleep 300 >/dev/null 2>&1 & pids+=($!); printf -v "$1" %s $!; }
field() { python3 -I -c 'import json,sys; d=json.load(sys.stdin); [d:=d[k] for k in sys.argv[1:]]; print(d)' "$@"; }
# write_record <json>: plants a record as another version or a crafted holder would leave it.
write_record() { mkdir -p "$BUILD_SLOT_DIR"; chmod 700 "$BUILD_SLOT_DIR"; printf '%s\n' "$1" >"$BUILD_SLOT_DIR/slot.json"; }
start_of() { LC_ALL=C ps -o lstart= -p "$1"; }
reset() { rm -rf "$BUILD_SLOT_DIR"; }
# wait_until <command...>: up to 10 s.
wait_until() { for _ in $(seq 100); do "$@" && return 0; sleep 0.1; done; return 1; }
# slot_status: status's JSON, answering 0 whether free or held (75); unreachable (3) still fails.
slot_status() { "$slot" status; local s=$?; [ "$s" -eq 0 ] || [ "$s" -eq 75 ]; }
is_held() { [ "$(slot_status | field free)" = False ]; }
# run_group <var>: the held run's command group, once recorded. Until then the record names run's own group, which is
# this shell's, and signalling that would stop the test itself.
own_group=$(ps -o pgid= -p $$ | tr -d ' ')
group_recorded() { g=$(slot_status | field record holder pgid 2>/dev/null) && [ -n "$g" ] && [ "$g" != "$own_group" ]; }
run_group() { wait_until group_recorded && printf -v "$1" %s "$g"; }
# A command that leaves a zombie in its own group, with the zombie's parent alive outside it, and prints that
# parent's pid; then it exits 5, or with "wait" first waits for a signal. macOS answers EPERM to a signal for such a
# group (#1603). It goes on only once ps shows the zombie in the group, and exits 99 if that never happens, so a slow
# machine fails the rows rather than passing them without a zombie (dev-1's review).
zombie_group="$work/zombie-group.py"
cat >"$zombie_group" <<'EOF'
import os, signal, subprocess, sys, time
group, r_w = os.getpgrp(), os.pipe()
keeper = os.fork()
if keeper == 0:
    os.setpgid(0, 0)
    child = os.fork()
    if child == 0:
        os.setpgid(0, group)
        os._exit(0)
    seen = b"n"
    for _ in range(100):
        state = subprocess.run(["ps", "-o", "stat=,pgid=", "-p", str(child)], capture_output=True, text=True).stdout.split()
        if len(state) == 2 and state[0].startswith("Z") and state[1] == str(group):
            seen = b"x"
            break
        time.sleep(0.1)
    os.write(r_w[1], seen)
    time.sleep(60)
    os._exit(0)
if os.read(r_w[0], 1) != b"x":
    sys.exit(99)
print(keeper, flush=True)
if sys.argv[1:] == ["wait"]:
    signal.pause()
sys.exit(5)
EOF

# Free, then a claim, then a second claimant told who holds it.
reset
check "an empty directory is free" True "$(slot_status | field free)"
"$slot" status >/dev/null
check "status of a free slot answers 0" 0 $?
holder a; holder b
"$slot" acquire --holder-pid "$a" --name dev-a --purpose "dev-a: gate" --minutes 5 >/dev/null
check "a free slot is claimed" 0 $?
out=$("$slot" acquire --holder-pid "$b" --purpose "dev-b: gate" --minutes 5 2>"$work/err")
check "a held slot answers 75" 75 $?
check "the answer names the holder" "dev-a: gate" "$(echo "$out" | field record purpose)"
grep -q "held by dev-a for 0m0" "$work/err"; check "stderr says who and how long" 0 $?
check "status names the purpose" "held by dev-a" "$(slot_status | field summary | cut -c1-13)"
out=$("$slot" status)
check "status of a held slot answers 75, so status && <build> is a gate (#1830)" 75 $?
check "and still prints the record" "dev-a: gate" "$(echo "$out" | field record purpose)"
check "the directory is the user's alone" 700 "$(stat -f %Lp "$BUILD_SLOT_DIR")"
"$slot" release --holder-pid "$b" >/dev/null
check "someone else can't release it" 1 $?
"$slot" release --holder-pid "$a" >/dev/null
check "the holder releases it" 0 $?
check "released is free" True "$(slot_status | field free)"
"$slot" status >/dev/null
check "and status answers 0 again" 0 $?

# Stale holders are reclaimed, and the new record says why.
reset
holder c
"$slot" acquire --holder-pid "$c" --purpose dead --minutes 5 >/dev/null
kill "$c"; wait "$c" 2>/dev/null
out=$("$slot" status)
check "status of a reclaimable record answers 0" 0 $?
check "and says it's free" True "$(echo "$out" | field free)"
check "a dead holder is reclaimed" "holder process is gone" \
    "$("$slot" acquire --holder-pid "$a" --purpose next --minutes 5 | field record reclaimed_from reason)"
reset
"$slot" acquire --holder-pid "$a" --purpose short --minutes 1 >/dev/null
sleep 1.2
check "an expired claim is reclaimed" "claim expired" \
    "$("$slot" acquire --holder-pid "$b" --purpose next --minutes 5 | field record reclaimed_from reason)"
reset
now=$(date +%s)
write_record "{\"v\":1,\"mode\":\"claim\",\"holder\":{\"pid\":$a,\"start\":\"Thu Jan  1 00:00:00 2026\"},\"purpose\":\"old\",\"acquired_at\":$now,\"expires_at\":$((now + 600))}"
check "a reused pid is reclaimed" "holder pid was reused" \
    "$("$slot" acquire --holder-pid "$b" --purpose next --minutes 5 | field record reclaimed_from reason)"

# A record this version can't judge reads as held, never free, until it has sat untouched for hours.
reset
write_record '{"v":2,"whatever":true}'
"$slot" status >/dev/null 2>&1
check "status of a later version's record answers 75" 75 $?
"$slot" acquire --holder-pid "$a" --purpose next --minutes 5 >/dev/null 2>&1
check "a later version's record is held" 75 $?
write_record 'not json'
"$slot" acquire --holder-pid "$a" --purpose next --minutes 5 >/dev/null 2>&1
check "a torn record is held" 75 $?
touch -t "$(date -v-5H +%Y%m%d%H%M)" "$BUILD_SLOT_DIR/slot.json"
"$slot" acquire --holder-pid "$a" --purpose next --minutes 5 >/dev/null 2>&1
check "an unreadable record untouched for hours is reclaimed" 0 $?

# run: holds the slot for the command's life, passes its status through, and refuses when held.
reset
"$slot" run --purpose r -- sh -c 'exit 7' 2>/dev/null
check "run passes the command's status" 7 $?
check "run releases on exit" True "$(slot_status | field free)"
check "the command sees BUILD_SLOT_HELD" 1 "$("$slot" run --purpose r -- sh -c 'printf %s "$BUILD_SLOT_HELD"' 2>/dev/null)"
"$slot" acquire --holder-pid "$a" --purpose claimed --minutes 5 >/dev/null
"$slot" run --purpose r -- touch "$work/ran" >/dev/null 2>&1
check "run answers 75 while held" 75 $?
check "and doesn't run the command" no "$([ -e "$work/ran" ] && echo yes || echo no)"
"$slot" release --holder-pid "$a" >/dev/null

# A stop reaches the command, which runs in its own group, and frees the slot.
"$slot" run --purpose r -- sleep 30 2>/dev/null & w=$!
wait_until is_held
kill -TERM "$w"; wait "$w"
check "SIGTERM to run is forwarded and answered" 143 $?
check "a stopped run releases" True "$(slot_status | field free)"
# A stop that lands after the slot is taken but before the command has started is kept, not dropped: dropped, the
# command ran to its end and answered 0 (main went red on 12-07). The delay holds that gap open.
BUILD_SLOT_TEST_SPAWN_DELAY=2 "$slot" run --purpose r -- touch "$work/ran-late" 2>"$work/err" & w=$!
wait_until is_held
kill -TERM "$w"; wait "$w"
check "a stop before the command starts is answered, not dropped" 143 $?
check "and the command never ran" no "$([ -e "$work/ran-late" ] && echo yes || echo no)"
# Only the early return says this: a command spawned and then killed at once would leave no file either (#1614).
grep -q "stopped before the command started" "$work/err"; check "and run says it stopped before starting it" 0 $?
# The delay is test-only and never a traceback: a value that isn't a number is no delay (#1614).
for bad in soon inf nan; do
    BUILD_SLOT_TEST_SPAWN_DELAY=$bad "$slot" run --purpose r -- true 2>"$work/err"
    check "a delay of '$bad' is ignored" 0 $?
    check "and prints no traceback ($bad)" 0 "$(grep -c Traceback "$work/err")"
done
check "and the slot is released" True "$(slot_status | field free)"
"$slot" run --purpose r -- sleep 30 2>/dev/null & w=$!
run_group group
kill -KILL "$w"; wait "$w" 2>/dev/null
check "a SIGKILLed wrapper's command still holds the slot" False "$(slot_status | field free)"
kill -KILL -- "-$group"
wait_until sh -c '! kill -0 -- -'"$group"' 2>/dev/null'
check "once its group is gone the slot is reclaimable" "holder process is gone, and its group is gone" \
    "$(slot_status | field reclaimable_because)"

# A group left holding only a zombie answers EPERM to the cleanup's signal: run still answers with the command's own
# status, says nothing, and releases (#1603).
reset
"$slot" run --purpose r -- python3 -I "$zombie_group" >"$work/keeper" 2>"$work/err"
check "a command that leaves a zombie in its group answers with its own status" 5 $?
pids+=($(cat "$work/keeper"))
check "and run prints no traceback" 0 "$(grep -c Traceback "$work/err")"
check "and releases" True "$(slot_status | field free)"
"$slot" run --purpose r -- python3 -I "$zombie_group" wait >"$work/keeper" 2>"$work/err" & w=$!
run_group group
wait_until test -s "$work/keeper"
kill -TERM -- "-$group"; wait "$w"
check "a stop sent to the command's group from outside answers with its status" 143 $?
pids+=($(cat "$work/keeper"))
check "and run prints no traceback" 0 "$(grep -c Traceback "$work/err")"
check "and releases" True "$(slot_status | field free)"

# A run whose wrapper pid was reused still holds while its command's group lives (dev-1's review).
reset
python3 -I -c 'import os, time; os.setsid(); time.sleep(300)' & group=$!; pids+=($group)
wait_until sh -c '[ "$(ps -o pgid= -p '"$group"' | tr -d " ")" = '"$group"' ]'
now=$(date +%s)
write_record "{\"v\":1,\"mode\":\"run\",\"holder\":{\"pid\":$a,\"pgid\":$group,\"start\":\"Thu Jan  1 00:00:00 2026\"},\"purpose\":\"r\",\"acquired_at\":$now,\"max_minutes\":60}"
check "a reused wrapper pid with a live group stays held" False "$(slot_status | field free)"
kill "$group"; wait "$group" 2>/dev/null
check "and frees once the group is gone" "holder pid was reused, and its group is gone" "$(slot_status | field reclaimable_because)"

# --max-minutes ends the command's group, not the caller's, and releases.
reset
"$slot" run --purpose r --max-minutes 1 -- sh -c 'trap "" TERM; sleep 30' 2>/dev/null
check "a run past --max-minutes answers 124" 124 $?
check "and releases" True "$(slot_status | field free)"
check "the caller survives it" alive "$(kill -0 $$ && echo alive)"

# The lock file unlinked under a waiter: the waiter takes the new file's lock, never the old inode's.
reset
mkdir -p "$BUILD_SLOT_DIR"; chmod 700 "$BUILD_SLOT_DIR"
hold() { # hold <name>: flocks slot.lock until $work/<name>.go exists
    python3 -I -c '
import fcntl, os, sys, time
fd = os.open(sys.argv[1], os.O_RDWR | os.O_CREAT, 0o600); fcntl.flock(fd, fcntl.LOCK_EX)
open(sys.argv[2] + ".locked", "w").close()
while not os.path.exists(sys.argv[2] + ".go"): time.sleep(0.02)' "$BUILD_SLOT_DIR/slot.lock" "$work/$1" &
    pids+=($!)
    wait_until test -e "$work/$1.locked"
}
hold first
"$slot" acquire --holder-pid "$a" --purpose waiter --minutes 5 >"$work/waiter.out" 2>&1 & waiter=$!
sleep 0.5
rm "$BUILD_SLOT_DIR/slot.lock"
hold second  # a newcomer locks the new file
touch "$work/first.go"
sleep 0.7
check "the waiter doesn't run on the unlinked inode's lock" running "$(kill -0 "$waiter" 2>/dev/null && echo running)"
touch "$work/second.go"
wait "$waiter"
check "it takes the slot once the new lock is free" 0 $?

# Unreachable is its own answer, never held or free.
reset
mkdir -p "$work/shut"; chmod 500 "$work/shut"
BUILD_SLOT_DIR="$work/shut/slot" "$slot" acquire --holder-pid "$a" --purpose x --minutes 5 >/dev/null 2>"$work/err"
check "a directory that can't be made answers 3" 3 $?
BUILD_SLOT_DIR="$work/shut/slot" "$slot" status >/dev/null 2>&1
check "status answers 3 there too, never free (#1830)" 3 $?
mkdir -p "$work/unreadable"; chmod 000 "$work/unreadable"
BUILD_SLOT_DIR="$work/unreadable" "$slot" status >/dev/null 2>&1
check "status of a slot it can't read answers 3, never 0 or 75" 3 $?
chmod 700 "$work/unreadable"
grep -q "slot unreachable" "$work/err"; check "and says so" 0 $?
BUILD_SLOT_DIR="$work/shut/slot" "$slot" run --purpose x -- touch "$work/ran2" 2>/dev/null
check "run answers 3 too" 3 $?
check "without running the command" no "$([ -e "$work/ran2" ] && echo yes || echo no)"
ln -s "$work" "$work/link"
BUILD_SLOT_DIR="$work/link" "$slot" acquire --holder-pid "$a" --purpose x --minutes 5 >/dev/null 2>&1
check "a slot directory that is a link answers 3" 3 $?
BUILD_SLOT_DIR="$work/link" "$slot" status >/dev/null 2>&1
check "and status answers 3 for it too" 3 $?

# A sandbox that confines writes the way a judged run's does (JudgedSandbox.profile) reaches the default slot and
# resolves it to the same path as this shell. macOS only; Iris's own test runs it under the real profile.
if [ -x /usr/bin/sandbox-exec ]; then
    unset BUILD_SLOT_DIR
    user_temp=$(cd "$(getconf DARWIN_USER_TEMP_DIR)" && pwd -P)
    probe="$user_temp/iris-build-slot-test-$$"
    mkdir -p "$work/ws"
    profile='(version 1)(allow default)(deny file-write*)(allow file-write* (subpath (param "WS")) (subpath (param "TMP")) (regex #"^/dev/"))'
    inside=$(sandbox-exec -p "$profile" -D WS="$(cd "$work/ws" && pwd -P)" -D TMP="$user_temp" \
        /usr/bin/env TMPDIR="$work/ws" /bin/zsh -f -c 'getconf DARWIN_USER_TEMP_DIR')
    check "inside the sandbox it resolves the same directory" "$(getconf DARWIN_USER_TEMP_DIR)" "$inside"
    sandbox-exec -p "$profile" -D WS="$(cd "$work/ws" && pwd -P)" -D TMP="$user_temp" \
        /usr/bin/env BUILD_SLOT_DIR="$probe" "$slot" run --purpose sandboxed -- true 2>/dev/null
    check "a sandboxed run takes a slot under the user's temporary directory" 0 $?
    sandbox-exec -p "$profile" -D WS="$(cd "$work/ws" && pwd -P)" -D TMP="$user_temp" \
        /usr/bin/env BUILD_SLOT_DIR="$HOME/.local/state/iris-build-slot-test-$$" "$slot" run --purpose sandboxed -- true 2>/dev/null
    check "and answers 3 where the sandbox denies writes" 3 $?
    # A sandbox that can't even read the directory: unreachable, never a traceback (#1830, dev-2's review). chmod 000
    # can't show this, since lstat needs only the parent's search bit.
    mkdir -p "$work/hidden"
    hidden=$(cd "$work/hidden" && pwd -P)
    sandbox-exec -p "(version 1)(allow default)(deny file-read* (subpath \"$hidden\"))" \
        /usr/bin/env BUILD_SLOT_DIR="$hidden" "$slot" status >/dev/null 2>"$work/err"
    check "status answers 3 where the sandbox denies reading the slot" 3 $?
    grep -q Traceback "$work/err"; check "and prints no traceback" 1 $?
    rm -rf "$probe"
fi

exit $fail
