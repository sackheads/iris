#!/usr/bin/env bash
# One pilot day's fleet-judge tally (#1420 section 4): what the judge decided, from logs/loop-approvals*.jsonl, and
# what you decided about what it held, from the Inbox. Read-only: the store is opened with -readonly and mode=ro, and
# nothing is written anywhere.
#
#   scripts/pilot-tally.sh [YYYY-MM-DD] [--home DIR]
#
# The day is a UTC day, today by default. The home is ~/.iris by default (a dev build's is ~/.iris-dev).
set -euo pipefail

day=""
home="$HOME/.iris"
while [[ $# -gt 0 ]]; do
    case "$1" in
        --home) [[ $# -ge 2 ]] || { echo "--home needs a directory" >&2; exit 2; }; home="$2"; shift 2 ;;
        --home=*) home="${1#--home=}"; shift ;;
        -h|--help) sed -n '2,8p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
        -*) echo "unknown option: $1" >&2; exit 2 ;;
        *) [[ -z "$day" ]] || { echo "one day at a time" >&2; exit 2; }; day="$1"; shift ;;
    esac
done
[[ -n "$day" ]] || day=$(date -u +%Y-%m-%d)
[[ "$day" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}$ ]] || { echo "the day must be YYYY-MM-DD, got: $day" >&2; exit 2; }
for tool in jq sqlite3; do
    command -v "$tool" >/dev/null || { echo "$tool is needed" >&2; exit 2; }
done

store="$home/conversations.sqlite"
logs=()
for f in "$home/logs/loop-approvals.1.jsonl" "$home/logs/loop-approvals.jsonl"; do [[ -f "$f" ]] && logs+=("$f"); done

echo "Fleet-judge tally for $day (UTC), from $home"
echo

# What the judge decided. Lines from before #1565 carry no judge class and aren't counted.
judged_unapproved=0
if [[ ${#logs[@]} -eq 0 ]]; then
    echo "No logs/loop-approvals*.jsonl, so nothing the judge decided is counted."
else
    summary=$(cat "${logs[@]}" | jq -s -r --arg day "$day" '
        def failed: IN("timedOut", "unreachable", "notAVerdict", "refused", "notAsked");
        map(select(.kind == "approval" and .judge != null and (.at // "")[0:10] == $day)) as $j
        | "judged \($j | length)",
          "unapproved \($j | map(select(.judge != "approve")) | length)",
          "-- by role and call",
          (["role", "call", "judged", "ran_unasked", "escalated", "denied", "failed_closed"] | @tsv),
          ($j | group_by([(.role // "(none)"), .shape]) | .[]
               | [(.[0].role // "(none)"), .[0].shape, length,
                  (map(select(.judge == "approve")) | length), (map(select(.judge == "escalate")) | length),
                  (map(select(.judge == "deny")) | length), (map(select(.judge | failed)) | length)] | @tsv),
          "-- failed closed",
          ($j | map(select(.judge | failed)) | group_by(.judge) | .[] | [.[0].judge, length] | @tsv)')
    judged=$(sed -n 's/^judged //p' <<<"$summary")
    judged_unapproved=$(sed -n 's/^unapproved //p' <<<"$summary")
    echo "The judge saw $judged calls; it didn't approve $judged_unapproved of them."
    if [[ "$judged" -gt 0 ]]; then
        echo
        sed -n '/^-- by role and call$/,/^-- failed closed$/p' <<<"$summary" | sed '1d;$d' | column -t -s $'\t'
        failed=$(sed -n '/^-- failed closed$/,$p' <<<"$summary" | sed '1d')
        if [[ -n "$failed" ]]; then
            echo
            echo "Failed closed, by class:"
            column -t -s $'\t' <<<"$failed" | sed 's/^/  /'
        fi
    fi
fi
echo

# What you decided about what it held.
held=0
if [[ ! -f "$store" ]]; then
    echo "No $store, so the Inbox isn't counted."
else
    # A URI, so `mode=ro` holds; its own reserved characters in the path are escaped. The store is in WAL mode, and a
    # read-only open can't create the -wal and -shm files it then needs, so with Iris quit (they're removed on a clean
    # close) it fails. With no -wal file nothing is writing the store, so it's opened immutable, which needs neither.
    # Immutable promises SQLite the file won't change, so it's only for a store Iris has quit: if a -wal appears by the
    # end (Iris started meanwhile), the counts may be torn, and they're thrown away below.
    uri_path=${store//%/%25}; uri_path=${uri_path//\?/%3F}; uri_path=${uri_path//#/%23}
    if [[ -f "$store-wal" ]]; then uri_mode="mode=ro"; else uri_mode="immutable=1"; fi
    # q <sqlite3 options>... <sql>: the day is bound as :day, never spliced into the SQL. `.param set` evaluates its value
    # as SQL after stripping one level of quotes, so the text needs both: unquoted, 2026-12-02 is the number 2012.
    q() { sqlite3 -readonly -bail -cmd ".param set :day \"'$day'\"" "${@:1:$#-1}" "file:$uri_path?$uri_mode" "${@: -1}"; }
    if ! q -batch -noheader "SELECT count(*) FROM inbox_items;" >/dev/null; then
        echo "Couldn't read $store, so the Inbox isn't counted." >&2
        exit 1
    fi
    held_cte="
      WITH held AS (
        SELECT coalesce(c.role, '(none)') AS role,
               CASE json_extract(l.callJSON, '\$.toolName') WHEN 'vcs' THEN 'vcs ' || json_extract(l.callJSON, '\$.args.action')
                    ELSE json_extract(l.callJSON, '\$.toolName') END AS call,
               coalesce(json_extract(i.answerJSON, '\$.chosenOptionId'), '(open)') AS answer,
               json_extract(i.answerJSON, '\$.freeText') AS why,
               (julianday(a.at) - julianday(i.createdAt)) * 1440 AS wait_min, i.createdAt AS created
        FROM inbox_loop_calls l
        JOIN inbox_items i ON i.id = l.itemId
        LEFT JOIN conversations c ON c.id = l.conversationId
        LEFT JOIN (SELECT itemId, min(at) AS at FROM inbox_thread WHERE kind = 'answer' GROUP BY itemId) a ON a.itemId = l.itemId
        WHERE i.situation LIKE '%The fleet judge %' AND date(i.createdAt) = :day)"
    held=$(q -batch -noheader "$held_cte SELECT count(*) FROM held;")
    echo "The Inbox held $held of the judge's calls for you."
    if [[ "$held" -gt 0 ]]; then
        echo
        q -batch -header -separator $'\t' "$held_cte
            SELECT role, call, count(*) AS held, sum(answer = 'run_once') AS you_ran,
                   sum(answer = 'always_allow') AS you_always, sum(answer = 'dont_run') AS you_denied,
                   sum(answer = '(open)') AS unanswered, round(max(wait_min), 1) AS max_wait_min
            FROM held GROUP BY role, call ORDER BY role, call;" | column -t -s $'\t'
        echo
        q -batch -noheader -separator ' ' "$held_cte, w AS (
              SELECT wait_min, row_number() OVER (ORDER BY wait_min) AS rn, count(*) OVER () AS n
              FROM held WHERE wait_min IS NOT NULL)
            SELECT 'Answered: ' || coalesce(max(n), 0) || '; median wait '
                   || coalesce(round(avg(CASE WHEN rn IN ((n + 1) / 2, (n + 2) / 2) THEN wait_min END), 1), '-')
                   || ' min, longest ' || coalesce(round(max(wait_min), 1), '-') || ' min.' FROM w;"
        denials=$(q -batch -noheader -separator $'\t' "$held_cte
            SELECT role, call, coalesce(why, '(no note)') FROM held WHERE answer = 'dont_run' ORDER BY created;")
        if [[ -n "$denials" ]]; then
            echo
            echo "You denied, with your note:"
            column -t -s $'\t' <<<"$denials" | sed 's/^/  /'
        fi
    fi
    if [[ "$uri_mode" == "immutable=1" && -f "$store-wal" ]]; then
        echo >&2
        echo "Iris started while this was reading its store, so the Inbox counts above may be wrong. Run it again." >&2
        exit 1
    fi
fi

# Every call the judge didn't approve became an Inbox item, except a repeat: a loop asking again for a call identical to
# one already held in the same loop entry adds no second item (recordUnattendedLoopDenial). So the Inbox may hold fewer.
if [[ ${#logs[@]} -gt 0 && -f "$store" ]]; then
    echo
    if [[ "$judged_unapproved" -eq "$held" ]]; then
        echo "Tally check: the judge didn't approve $judged_unapproved, and the Inbox held $held. They agree."
    elif [[ "$held" -lt "$judged_unapproved" ]]; then
        echo "Tally check: the judge didn't approve $judged_unapproved, and the Inbox held $held. Fewer is normal when a loop"
        echo "asked again for a call identical to one it was already waiting on; a big gap is worth a look."
    else
        echo "Tally check: the judge didn't approve $judged_unapproved, but the Inbox held $held, more than it could. Check"
        echo "this day by eye."
    fi
fi
