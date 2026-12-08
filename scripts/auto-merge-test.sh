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
        [ "$6" = --disable-auto ] && grep -qx "$3" "$STUB_DIR/fail-disarm" 2>/dev/null && exit 1
        exit 0 ;;
    *) echo "stub gh: unexpected $*" >&2; exit 3 ;;
esac
EOF
chmod +x "$work/bin/gh"

repo=sackheads/iris
# pr <number> <draft> <labels json> <armed: no|auto|queued> [head repo, "" for a deleted fork] [state] [more labels: true]
#    [mergeable] [node id]
pr() {
    jq -n --argjson n "$1" --argjson draft "$2" --argjson labels "$3" --arg armed "$4" \
        --arg head "${5-$repo}" --arg state "${6:-OPEN}" --argjson more "${7:-false}" --arg mergeable "${8:-MERGEABLE}" --arg id "${9-}" --arg pwn "$work/pwned" '{
        number: $n, id: (if $id == "" then "PR_kw" + ($n | tostring) else $id end), state: $state, isDraft: $draft, mergeable: $mergeable,
        isInMergeQueue: ($armed == "queued"), autoMergeRequest: (if $armed == "auto" then {enabledAt: "2026-12-07T00:00:00Z"} else null end),
        labels: {pageInfo: {hasNextPage: $more}, nodes: ($labels | map({name: .}))},
        headRefOid: ("head" + ($n | tostring)), commits: {nodes: [{commit: {committedDate: "2026-12-07T10:00:00Z"}}]},
        timelineItems: {pageInfo: {hasPreviousPage: false}, nodes: []},
        title: ("$(touch " + $pwn + ") `touch " + $pwn + "`"), body: "x | y\n$(touch " + $pwn + ")",
        headRefName: ("feat/$(touch " + $pwn + ")"),
        headRepository: (if $head == "" then null else {nameWithOwner: $head} end),
        baseRepository: {nameWithOwner: "SackHeads/Iris"}}'
}
pr 101 false '[]' no >"$work/fix/pr-101.json"              # ready, unarmed: armed
pr 102 false '[]' auto >"$work/fix/pr-102.json"            # already armed: left alone
pr 103 true '[]' no >"$work/fix/pr-103.json"               # draft: skipped
pr 104 false '["hold"]' queued >"$work/fix/pr-104.json"    # held in the queue: disarmed and dequeued
pr 105 true '["hold"]' auto >"$work/fix/pr-105.json"       # held draft, armed: disarmed too
pr 106 false '[]' no other/iris >"$work/fix/pr-106.json"   # a fork's: never armed
pr 107 false '[]' no "" >"$work/fix/pr-107.json"           # its fork deleted: never armed
pr 108 false '["enhancement"]' no >"$work/fix/pr-108.json"
pr 109 false '[]' no "$repo" CLOSED >"$work/fix/pr-109.json"
pr 110 false '[]' queued >"$work/fix/pr-110.json"          # in the queue, no auto-merge request: left alone
pr 111 false '["a"]' no "$repo" OPEN true >"$work/fix/pr-111.json"  # labels past the first read: neither armed nor disarmed
pr 112 false '["hold"]' no >"$work/fix/pr-112.json"        # held, not armed: nothing to undo
pr 113 false '[]' no "$repo" OPEN false CONFLICTING >"$work/fix/pr-113.json"  # conflicts with main: not armed
pr 114 false '[]' no "$repo" OPEN false MERGEABLE 'PR_kw1;x' >"$work/fix/pr-114.json"  # a node id that isn't one: skipped
# The re-arm rule: after a merge-queue eject or a disable, a sweep arms only on a newer label change,
# ready, reopen or force push, or a head past the eject or newer than the disable.
with() { jq "$2" "$work/fix/pr-$1.json" >"$work/fix/tmp" && mv "$work/fix/tmp" "$work/fix/pr-$1.json"; }
# An eject as GitHub reports it: its time, and a beforeCommit that is the merge queue's own commit,
# never the PR's head (#1530, #1548), so the rule reads only the time.
eject() { echo "{__typename: \"RemovedFromMergeQueueEvent\", createdAt: \"${1:-2026-12-07T11:00:00Z}\", beforeCommit: {oid: \"3accf16e\"}}"; }
disable() { echo "{__typename: \"AutoMergeDisabledEvent\", createdAt: \"$1\"}"; }
event() { echo "{__typename: \"$1\", createdAt: \"2026-12-07T12:00:00Z\"}"; }
for n in 115 116 117 118 119 120 121 122 123 124; do pr $n false '[]' no >"$work/fix/pr-$n.json"; done
with 115 ".timelineItems.nodes = [$(eject)]"                                          # ejected since its last push: no
with 116 ".timelineItems.nodes = [$(eject), $(event LabeledEvent)]"                   # then a label: yes
with 117 ".timelineItems.nodes = [$(eject 2026-12-07T09:00:00Z)]"                     # pushed since the eject: yes
with 118 ".timelineItems.nodes = [$(disable 2026-12-07T11:00:00Z)]"                   # disabled after the head: no
with 119 ".timelineItems.nodes = [$(disable 2026-12-07T09:00:00Z)]"                   # head newer than the disable: yes
with 120 ".timelineItems.nodes = [$(disable 2026-12-07T11:00:00Z), $(event ReadyForReviewEvent)]"  # readied since: yes
with 121 '.timelineItems.pageInfo.hasPreviousPage = true'                              # last disarm may be unread: no
with 122 ".timelineItems.nodes = [$(eject), $(event UnlabeledEvent), $(eject 2026-12-07T13:00:00Z)]"  # retried, ejected again: no
with 123 ".timelineItems.nodes = [$(eject), $(event HeadRefForcePushedEvent)]"        # force-pushed since: yes
with 124 ".timelineItems.nodes = [$(disable 2026-12-07T11:00:00Z), $(event ReopenedEvent)]"  # reopened since: yes
# Two pages, as --paginate prints them.
page() { jq -s '{data: {repository: {pullRequests: {nodes: ., pageInfo: {hasNextPage: false, endCursor: null}}}}}' "$@"; }
page "$work"/fix/pr-10[1-4].json >"$work/fix/page1.json"
{ cat "$work/fix/page1.json"; page "$work"/fix/pr-10[5-8].json "$work"/fix/pr-11[0-9].json "$work"/fix/pr-12[0-4].json; } >"$work/fix/list.json"

go() { # go <event> <pr>: runs the script; prints its exit status, then its output
    : >"$work/log"
    PATH="$work/bin:$PATH" STUB_DIR="$work" GITHUB_REPOSITORY=$repo EVENT="$1" PR="$2" \
        bash "$script" >"$work/out" 2>&1
    echo $?
}
log() { tr '\n' ';' <"$work/log"; }

# The sweep: each PR decided on its own, one line each.
check "a signalled sweep (workflow_run) acts as the scheduled one" "$(go workflow_run '')/$(log)" \
    "$(go schedule '')/$(log)"
check "sweep exits 0"                           "$(go schedule '')" 0
check "sweep arms only the ready, unarmed, same-repo PRs, and disarms the held" "$(log)" \
    "merge 101 --auto;dequeue PR_kw104;merge 105 --disable-auto;merge 108 --auto;merge 116 --auto;merge 117 --auto;merge 119 --auto;merge 120 --auto;merge 123 --auto;merge 124 --auto;"
check "sweep logs a line per PR"               "$(grep -c '^#1[012][0-9]' "$work/out")" 23
check "an eject since the last push stays disarmed" "$(grep -c '#115 was ejected or disarmed' "$work/out")" 1
check "a disable newer than the head stays disarmed" "$(grep -c '#118 was ejected or disarmed' "$work/out")" 1
check "a second eject after a retry stays disarmed" "$(grep -c '#122 was ejected or disarmed' "$work/out")" 1
check "an unread last disarm is skipped"        "$(grep -c '#121: its last disarm is older' "$work/out")" 1
check "a held PR with nothing armed gets no calls" "$(grep -c '#112: hold, not armed' "$work/out")" 1
check "a conflicting PR is not armed"           "$(grep -c '#113 conflicts with main' "$work/out")" 1
check "a malformed node id is skipped"          "$(grep -c '#114 has no readable node id' "$work/out")" 1
check "a PR whose labels don't fit one read is skipped" "$(grep -c '#111 has more labels than one read holds' "$work/out")" 1
check "a queued PR is left alone"               "$(grep -c '#110: already armed or in the merge queue' "$work/out")" 1
check "a fork's PR is skipped"                  "$(grep -c '#106 is from a fork' "$work/out")" 1
check "a PR whose fork is gone is skipped"      "$(grep -c '#107 is from a fork' "$work/out")" 1
check "no title, branch or body ran"            "$(ls "$work/pwned" 2>/dev/null)" ""
check "no title or body reached the log"        "$(grep -c 'touch' "$work/out")" 0

# One failing arm doesn't stop the sweep, and fails the run once it ends.
echo 101 >"$work/fail-arm"
check "a failed arm fails the sweep"            "$(go schedule '')" 1
check "  with a warning naming it"              "$(grep -c '::warning::#101' "$work/out")" 1
check "and the sweep still arms the rest"       "$(log | grep -o 'merge 108 --auto')" "merge 108 --auto"
rm "$work/fail-arm"
echo 105 >"$work/fail-disarm"
check "a failed disarm fails the sweep"         "$(go schedule '')" 1
check "  and the sweep still arms the rest"     "$(log | grep -o 'merge 108 --auto')" "merge 108 --auto"
rm "$work/fail-disarm"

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
check "dispatch disarms a held draft"           "$(go workflow_dispatch 105)/$(log)" "0/merge 105 --disable-auto;"
check "dispatch dequeues a held, queued PR"     "$(go workflow_dispatch 104)/$(log)" "0/dequeue PR_kw104;"
check "dispatch arms a PR the sweep leaves disarmed" "$(go workflow_dispatch 115)/$(log)" "0/merge 115 --auto;"
check "dispatch arms one whose last disarm is unread" "$(go workflow_dispatch 121)/$(log)" "0/merge 121 --auto;"
check "dispatch refuses a fork's"               "$(go workflow_dispatch 106)/$(log)" "1/"
check "dispatch skips a PR whose labels don't fit" "$(go workflow_dispatch 111)/$(log)" "1/"
check "dispatch refuses a closed PR"            "$(go workflow_dispatch 109)/$(log)" "1/"
check "dispatch refuses a PR it can't read"     "$(go workflow_dispatch 999)/$(log)" "1/"
for bad in '' 0 012 '1;id' '$(id)' 1234567890; do
    check "dispatch refuses pr '$bad' before any call" "$(go workflow_dispatch "$bad")/$(log)" "1/"
done
check "nothing ran from a fixture"              "$(ls "$work/pwned" 2>/dev/null)" ""

# Real timelines, as the workflow's own query read them (scripts/auto-merge-fixtures, fetched
# 2026-12-07), cut where each decision was made and reopened unarmed: #1530 was ejected for
# failed_checks, retried by a label toggle and ejected again on one head; #1545's auto-merge was
# disabled on its page, then the branch was pushed.
real() { # real <pr> <items to keep>
    jq --argjson k "$2" '.state = "OPEN" | .isInMergeQueue = false | .autoMergeRequest = null
        | .timelineItems.nodes |= .[:$k]' "$here/auto-merge-fixtures/pr-$1.json" >"$work/fix/pr-$1.json"
    jq '{data: {repository: {pullRequests: {nodes: [.], pageInfo: {hasNextPage: false}}}}}' \
        "$work/fix/pr-$1.json" >"$work/fix/list.json"
    go schedule '' >/dev/null; log
}
check "#1530 after its first eject stays disarmed"   "$(real 1530 2)" ""
check "#1530 after the label toggle is armed"        "$(real 1530 4)" "merge 1530 --auto;"
check "#1530 after its second eject stays disarmed"  "$(real 1530 5)" ""
check "#1545 after the disable and a push is armed"  "$(real 1545 3)" "merge 1545 --auto;"
check "real fixtures carry no title, branch or body" "$(jq -r 'paths | map(tostring) | join(".")' "$here"/auto-merge-fixtures/*.json | grep -ciE 'title|body|headRefName')" 0

# The trigger side (#1567 option C), read from the files: the signal workflow holds nothing, and a signalled sweep from a
# fork's pull request is skipped before any step, with nothing taken from the triggering run's payload.
signal="$here/../.github/workflows/pr-signal.yml"
check "the signal workflow has no token permissions"  "$(grep -c '^permissions: {}$' "$signal")" 1
check "the signal workflow reads no secret, expression or checkout" "$(grep -v '^ *#' "$signal" | grep -cE 'secrets|\$\{\{|checkout|uses:')" 0
check "a fork's signal takes a concurrency group of its own, never the sweep's" "$(ruby -ryaml -e 'g = YAML.load_file(ARGV[0])["concurrency"]["group"]; puts g.include?("head_repository.full_name != github.repository") && g.include?("format(\x27fork-{0}\x27, github.run_id)") && g.index("fork-") < g.index("sweep")' "$workflow")" true
check "a fork's signal is skipped at the job"        "$(grep -c "if: github.event_name != 'workflow_run' || github.event.workflow_run.head_repository.full_name == github.repository" "$workflow")" 1
check "nothing else is read from the workflow_run payload" "$(grep -o 'github\.event\.workflow_run\.[a-z_.]*' "$workflow" | sort -u | tr '\n' ' ')" \
    "github.event.workflow_run.head_repository.full_name "
check "the script's environment takes nothing from the event but its name" "$(sed -n '/^      - env:/,/^        run: |/p' "$workflow" | grep -c 'github\.event\.')" 0

exit $fail
