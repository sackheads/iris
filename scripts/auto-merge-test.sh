#!/usr/bin/env bash
# Tests the Auto-merge workflow's arming script (#1567): the lines between its markers in
# .github/workflows/auto-merge.yml, run against a stub `gh` over fixture pull requests. Exits
# non-zero on any wrong answer.
set -uo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
workflow="$here/../.github/workflows/auto-merge.yml"
work=$(mktemp -d -t iris-auto-merge-test.XXXXXX)
trap 'rm -rf "$work"' EXIT
fail=0
check() {
    if [[ "$2" == "$3" ]]; then echo "ok   $1"; else printf 'FAIL %s\n  want: %s\n  got:  %s\n' "$1" "$3" "$2"; fail=1; fi
}

# The script as the runner gets it: the block between the markers, its YAML indent removed.
script="$work/arm.sh"
sed -n '/# --- auto-merge: begin ---/,/# --- auto-merge: end ---/p' "$workflow" | sed 's/^          //' >"$script"
[ -s "$script" ] || { echo "FAIL no script between the markers"; exit 1; }

# A stub gh: answers GraphQL reads from fixtures and logs every action, one line each. A PR listed
# in $work/fail-arm fails its arm.
mkdir -p "$work/bin" "$work/fix"
cat >"$work/bin/gh" <<'EOF'
#!/usr/bin/env bash
fix="$STUB_DIR/fix"
case "$1 $2" in
    "api graphql")
        case "$*" in
            *dequeuePullRequest*)
                for a; do case "$a" in id=*) echo "dequeue ${a#id=}" >>"$STUB_DIR/log" ;; esac; done ;;
            *--paginate*)
                # With $STUB_DIR/page-fail, the first page arrives and the read then fails.
                if [ -f "$STUB_DIR/page-fail" ]; then head -c "$(wc -c <"$fix/page1.json")" "$fix/list.json"; exit 1; fi
                cat "$fix/list.json" ;;
            *)
                n=; for a; do case "$a" in number=*) n="${a#number=}" ;; esac; done
                [ -f "$fix/pr-$n.json" ] || { echo '{"data":{"repository":{"pullRequest":null}},"errors":[{"type":"NOT_FOUND"}]}'; exit 1; }
                jq '{data: {repository: {pullRequest: .}}}' "$fix/pr-$n.json" ;;
        esac ;;
    "pr merge")
        echo "merge $3 $6" >>"$STUB_DIR/log"
        [ "$6" = --auto ] && grep -qx "$3" "$STUB_DIR/fail-arm" 2>/dev/null && exit 1
        exit 0 ;;
    *) echo "stub gh: unexpected $*" >&2; exit 3 ;;
esac
EOF
chmod +x "$work/bin/gh"

repo=sackheads/iris
# pr <number> <draft> <labels json> <armed: no|auto|queued> [head repo, "" for a deleted fork] [state] [more labels: true]
pr() {
    jq -n --argjson n "$1" --argjson draft "$2" --argjson labels "$3" --arg armed "$4" \
        --arg head "${5-$repo}" --arg state "${6:-OPEN}" --argjson more "${7:-false}" --arg pwn "$work/pwned" '{
        number: $n, id: ("PR_kw" + ($n | tostring)), state: $state, isDraft: $draft,
        isInMergeQueue: ($armed == "queued"), autoMergeRequest: (if $armed == "auto" then {enabledAt: "2026-12-07T00:00:00Z"} else null end),
        labels: {pageInfo: {hasNextPage: $more}, nodes: ($labels | map({name: .}))},
        title: ("$(touch " + $pwn + ") `touch " + $pwn + "`"), body: "x | y\n$(touch " + $pwn + ")",
        headRefName: ("feat/$(touch " + $pwn + ")"),
        headRepository: (if $head == "" then null else {nameWithOwner: $head} end),
        baseRepository: {nameWithOwner: "SackHeads/Iris"}}'
}
pr 101 false '[]' no >"$work/fix/pr-101.json"              # ready, unarmed: armed
pr 102 false '[]' auto >"$work/fix/pr-102.json"            # already armed: left alone
pr 103 true '[]' no >"$work/fix/pr-103.json"               # draft: skipped
pr 104 false '["hold"]' queued >"$work/fix/pr-104.json"    # held in the queue: disarmed and dequeued
pr 105 true '["hold"]' no >"$work/fix/pr-105.json"         # held draft: disarmed too
pr 106 false '[]' no other/iris >"$work/fix/pr-106.json"   # a fork's: never armed
pr 107 false '[]' no "" >"$work/fix/pr-107.json"           # its fork deleted: never armed
pr 108 false '["enhancement"]' no >"$work/fix/pr-108.json"
pr 109 false '[]' no "$repo" CLOSED >"$work/fix/pr-109.json"
pr 110 false '[]' queued >"$work/fix/pr-110.json"          # in the queue, no auto-merge request: left alone
pr 111 false '["a"]' no "$repo" OPEN true >"$work/fix/pr-111.json"  # labels past the first read: neither armed nor disarmed
# Two pages, as --paginate prints them.
page() { jq -s '{data: {repository: {pullRequests: {nodes: ., pageInfo: {hasNextPage: false, endCursor: null}}}}}' "$@"; }
page "$work"/fix/pr-10[1-4].json >"$work/fix/page1.json"
{ cat "$work/fix/page1.json"; page "$work"/fix/pr-10[5-8].json "$work"/fix/pr-11[01].json; } >"$work/fix/list.json"

go() { # go <event> <pr>: runs the script; prints its exit status, then its output
    : >"$work/log"
    PATH="$work/bin:$PATH" STUB_DIR="$work" GITHUB_REPOSITORY=$repo EVENT="$1" PR="$2" \
        bash "$script" >"$work/out" 2>&1
    echo $?
}
log() { tr '\n' ';' <"$work/log"; }

# The sweep: each PR decided on its own, one line each.
check "sweep exits 0"                           "$(go schedule '')" 0
check "sweep arms only the ready, unarmed, same-repo PRs, and disarms the held" "$(log)" \
    "merge 101 --auto;merge 104 --disable-auto;dequeue PR_kw104;merge 105 --disable-auto;dequeue PR_kw105;merge 108 --auto;"
check "sweep logs a line per PR"               "$(grep -c '^#1[01][0-9]' "$work/out")" 10
check "a PR whose labels don't fit one read is skipped" "$(grep -c '#111 has more labels than one read holds' "$work/out")" 1
check "a queued PR is left alone"               "$(grep -c '#110: already armed or in the merge queue' "$work/out")" 1
check "a fork's PR is skipped"                  "$(grep -c '#106 is from a fork' "$work/out")" 1
check "a PR whose fork is gone is skipped"      "$(grep -c '#107 is from a fork' "$work/out")" 1
check "no title, branch or body ran"            "$(ls "$work/pwned" 2>/dev/null)" ""
check "no title or body reached the log"        "$(grep -c 'touch' "$work/out")" 0

# One failing arm doesn't stop the sweep, and fails the run once it ends.
echo 101 >"$work/fail-arm"
check "a failed arm fails the sweep"            "$(go schedule '')" 1
check "and the sweep still arms the rest"       "$(log | grep -o 'merge 108 --auto')" "merge 108 --auto"
rm "$work/fail-arm"

# A read of the open PRs that fails partway acts on none of them.
touch "$work/page-fail"
check "a partial read fails the sweep"          "$(go schedule '')" 1
check "  and acts on nothing"                   "$(log)" ""
rm "$work/page-fail"

# A dispatch: the same decision for one PR, and a refusal fails the run.
check "dispatch arms a ready PR"                "$(go workflow_dispatch 101)" 0
check "  with one merge"                        "$(log)" "merge 101 --auto;"
check "dispatch leaves an armed PR"             "$(go workflow_dispatch 102)/$(log)" "0/"
check "dispatch leaves a queued PR"             "$(go workflow_dispatch 110)/$(log)" "0/"
check "dispatch refuses a draft"                "$(go workflow_dispatch 103)/$(log)" "1/"
check "dispatch disarms a held draft"           "$(go workflow_dispatch 105)/$(log)" "0/merge 105 --disable-auto;dequeue PR_kw105;"
check "dispatch refuses a fork's"               "$(go workflow_dispatch 106)/$(log)" "1/"
check "dispatch skips a PR whose labels don't fit" "$(go workflow_dispatch 111)/$(log)" "1/"
check "dispatch refuses a closed PR"            "$(go workflow_dispatch 109)/$(log)" "1/"
check "dispatch refuses a PR it can't read"     "$(go workflow_dispatch 999)/$(log)" "1/"
for bad in '' 0 012 '1;id' '$(id)' 1234567890; do
    check "dispatch refuses pr '$bad' before any call" "$(go workflow_dispatch "$bad")/$(log)" "1/"
done
check "nothing ran from a fixture"              "$(ls "$work/pwned" 2>/dev/null)" ""

exit $fail
