#!/usr/bin/env bash
# Tests scripts/pilot-tally.sh against scripts/fixtures/pilot-tally: a made-up pilot day's log and Inbox. Exits non-zero
# on the first wrong answer's run, after printing every result.
set -uo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
fixture="$here/fixtures/pilot-tally"
fail=0
work=$(mktemp -d -t iris-pilot-tally-test)
trap 'chmod -R u+w "$work"; rm -rf "$work"' EXIT

# home <dir> [wal]: a home with the fixture's store and logs.
home() {
    mkdir -p "$1"
    sqlite3 "$1/conversations.sqlite" <"$fixture/schema.sql" && sqlite3 "$1/conversations.sqlite" <"$fixture/rows.sql" || exit 1
    [[ "${2:-}" == wal ]] && sqlite3 "$1/conversations.sqlite" "PRAGMA journal_mode=WAL;" >/dev/null
    cp -R "$fixture/logs" "$1/logs"
}
ok() { echo "ok   $1"; }
bad() { echo "FAIL $1"; fail=1; }
# has <name> <output> <line>...: every line appears in the output, exactly.
has() {
    local name="$1" out="$2"; shift 2
    local line
    for line in "$@"; do
        grep -qF -- "$line" <<<"$out" || { bad "$name: no line \"$line\" in:"; sed 's/^/       /' <<<"$out"; return; }
    done
    ok "$name"
}
snapshot() { (cd "$1" && find . -exec ls -ld {} + | awk '{print $1, $5, $NF}' && find . -type f -exec shasum {} +) | sort; }

h="$work/home"; home "$h"
out=$("$here/pilot-tally.sh" 2026-12-02 --home "$h" 2>&1)
has "the day's judge tally, by role and call" "$out" \
    "The judge saw 5 calls; it didn't approve 3 of them." \
    "dev-a  swift build   3       2            0          1       0" \
    "dev-b  swift test    1       0            1          0       0" \
    "dev-b  vcs pr_ready  1       0            0          0       1" \
    "timedOut  1"
has "the Inbox: decisions, waits and the denial note" "$out" \
    "The Inbox held 3 of the judge's calls for you." \
    "dev-a  run_command   1     0        0           1           0           4.0" \
    "dev-b  run_command   1     1        0           0           0           2.0" \
    "dev-b  vcs pr_ready  1     0        0           0           1" \
    "Answered: 2; median wait 3.0 min, longest 4.0 min." \
    "dev-a  run_command  touches release.sh" \
    "Tally check: the judge didn't approve 3, and the Inbox held 3. They agree."
grep -q "make" <<<"$out" && bad "a line with no judge class, or a ladder hold, is counted" || ok "a pre-#1565 line and a ladder hold aren't counted"

out=$("$here/pilot-tally.sh" 2026-12-03 --home "$h" 2>&1)
has "another day counts only its own" "$out" \
    "The judge saw 1 calls; it didn't approve 1 of them." "The Inbox held 1 of the judge's calls for you." "They agree."
out=$("$here/pilot-tally.sh" 2026-12-09 --home "$h" 2>&1)
has "an empty day" "$out" "The judge saw 0 calls" "The Inbox held 0 of the judge's calls for you." "They agree."

# Never writes: nothing in the home changes, and it runs the same with the home made read-only.
for mode in plain wal; do
    w="$work/rw-$mode"; home "$w" "$mode"
    before=$(snapshot "$w")
    out=$("$here/pilot-tally.sh" 2026-12-02 --home "$w" 2>&1)
    [[ "$(snapshot "$w")" == "$before" ]] && ok "nothing in the home changes ($mode store)" || bad "the home changed ($mode store)"
    chmod -R a-w "$w"
    out=$("$here/pilot-tally.sh" 2026-12-02 --home "$w" 2>&1)
    has "a read-only home ($mode store, as after Iris quits)" "$out" "The Inbox held 3 of the judge's calls for you." "They agree."
done

# Iris starting while it reads a quit store: a -wal appears mid-run, so the immutable read is thrown away.
started="$work/started"; home "$started" wal
mkdir -p "$work/shim"
cat >"$work/shim/sqlite3" <<EOF
#!/usr/bin/env bash
"$(command -v sqlite3)" "\$@"; rc=\$?
touch "$started/conversations.sqlite-wal"
exit \$rc
EOF
chmod +x "$work/shim/sqlite3"
out=$(PATH="$work/shim:$PATH" "$here/pilot-tally.sh" 2026-12-02 --home "$started" 2>&1); got=$?
[[ $got -eq 1 ]] && grep -qF "Iris started while this was reading its store" <<<"$out" \
    && ok "a -wal appearing mid-read (Iris started) discards the immutable read" \
    || bad "Iris starting mid-read: exit $got, output: $out"

# A repeat of an identical held call adds a log line but no second Inbox item: fewer held is normal.
repeat="$work/repeat"; home "$repeat"
echo '{"kind":"approval","at":"2026-12-02T10:05:00Z","role":"dev-b","tool":"run_command","shape":"swift test","judge":"escalate","approved":false}' >>"$repeat/logs/loop-approvals.jsonl"
has "a repeated call: fewer held is called normal" "$("$here/pilot-tally.sh" 2026-12-02 --home "$repeat" 2>&1)" \
    "the judge didn't approve 4, and the Inbox held 3. Fewer is normal"
# More held than the judge failed to approve can't happen from repeats, so it's flagged.
extra="$work/extra"; home "$extra"
sed -i '' '/"judge":"deny"/d' "$extra/logs/loop-approvals.jsonl"
has "more held than unapproved is flagged" "$("$here/pilot-tally.sh" 2026-12-02 --home "$extra" 2>&1)" \
    "but the Inbox held 3, more than it could. Check"

odd="$work/a home?with #odd %chars"; home "$odd"
has "a home path with URI characters" "$("$here/pilot-tally.sh" 2026-12-02 --home "$odd" 2>&1)" "The Inbox held 3"

nolog="$work/nolog"; home "$nolog"; rm -rf "$nolog/logs"
has "no log" "$("$here/pilot-tally.sh" 2026-12-02 --home "$nolog" 2>&1)" \
    "No logs/loop-approvals*.jsonl, so nothing the judge decided is counted." "The Inbox held 3"
nostore="$work/nostore"; home "$nostore"; rm "$nostore/conversations.sqlite"
has "no store" "$("$here/pilot-tally.sh" 2026-12-02 --home "$nostore" 2>&1)" "The judge saw 5 calls" "so the Inbox isn't counted."

for args in "2026-2-1" "yesterday" "2026-12-02 2026-12-03" "--frobnicate" "--home"; do
    # shellcheck disable=SC2086
    "$here/pilot-tally.sh" $args --home "$h" >/dev/null 2>&1; got=$?
    [[ $got -eq 2 ]] && ok "refused: $args" || bad "\"$args\" exited $got, want 2"
done

exit "$fail"
