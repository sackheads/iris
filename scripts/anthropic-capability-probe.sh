#!/bin/zsh
# Probes what a Claude model takes before Iris sends it anything new (#1597's probe-first rule): the binding beta, adaptive
# thinking with a summarized display, and each effort level. PAID: each call is one short question capped at 512 output
# tokens, so at most about $0.01 a call on a $20/MTok-output model (7 calls a model). Prints one line a call: the HTTP
# status, whether a summarized thinking block came back, and the error's own message. Never prints the key or a token.
#
#   ANTHROPIC_API_KEY=… scripts/anthropic-capability-probe.sh api claude-opus-5-6 claude-sonnet-5-6
#   scripts/anthropic-capability-probe.sh vertex --project ID [--location global] claude-opus-5-6 claude-sonnet-5-6
#
# On that route: "base" 200 means adaptive thinking with display=summarized is accepted (a field the route rejected
# would be a 400), "beta" 200 means the binding beta is, and an effort level is listed only if its call answered 200.
# The display works if ANY call came back thinking=summarized: adaptive thinking skips a trivial question at a low
# effort, so thinking=none there isn't a missing capability (Opus and Sonnet 5.6, 2026-12-22, showed it only at xhigh/max).
set -uo pipefail
route=${1:-}; shift || true
project="" location=global
while [[ ${1:-} == --* ]]; do
    case $1 in
        --project) project=$2; shift 2 ;;
        --location) location=$2; shift 2 ;;
        *) print -u2 "unknown option $1"; exit 2 ;;
    esac
done
(( $# > 0 )) || { print -u2 "usage: $0 api|vertex [--project ID] [--location L] MODEL..."; exit 2 }
beta=thinking-binding-controls-2026-08-01

case $route in
    api) [[ -n ${ANTHROPIC_API_KEY:-} ]] || { print -u2 "ANTHROPIC_API_KEY isn't set"; exit 2 } ;;
    vertex)
        [[ -n $project ]] || { print -u2 "vertex needs --project"; exit 2 }
        token=$(gcloud auth application-default print-access-token 2>/dev/null) || { print -u2 "no ADC token"; exit 2 }
        host=$([[ $location == global ]] && print aiplatform.googleapis.com || print "$location-aiplatform.googleapis.com") ;;
    *) print -u2 "route is api or vertex"; exit 2 ;;
esac

# call MODEL LABEL WITH_BETA EXTRA_JSON: one request; prints its line.
call() {
    local model=$1 label=$2 with_beta=$3 extra=$4 body out http_status
    body="\"max_tokens\":512,\"messages\":[{\"role\":\"user\",\"content\":\"What is 17 times 23? Answer with the number.\"}]$extra"
    out=$(mktemp -t claude-probe)
    if [[ $route == api ]]; then
        local -a headers=(-H "x-api-key: $ANTHROPIC_API_KEY" -H "anthropic-version: 2023-06-01" -H "content-type: application/json")
        [[ $with_beta == yes ]] && headers+=(-H "anthropic-beta: $beta")
        http_status=$(curl -sS -o $out -w '%{http_code}' --max-time 120 "${headers[@]}" https://api.anthropic.com/v1/messages \
            -d "{\"model\":\"$model\",$body}")
    else
        local -a headers=(-H "Authorization: Bearer $token" -H "content-type: application/json")
        [[ $with_beta == yes ]] && headers+=(-H "anthropic-beta: $beta")
        http_status=$(curl -sS -o $out -w '%{http_code}' --max-time 120 "${headers[@]}" \
            "https://$host/v1/projects/$project/locations/$location/publishers/anthropic/models/${model}:rawPredict" \
            -d "{\"anthropic_version\":\"vertex-2023-10-16\",$body}")
    fi
    python3 -I - "$model" "$label" "$http_status" "$out" <<'PY'
import json, sys
model, label, status, path = sys.argv[1:5]
try:
    d = json.load(open(path))
except Exception:
    d = {}
err = d.get("error") if isinstance(d.get("error"), dict) else None
thinking = [b for b in d.get("content", []) if isinstance(b, dict) and b.get("type") == "thinking"]
shown = "summarized" if any(b.get("thinking") for b in thinking) else ("block, no text" if thinking else "none")
print(f"{model:22} {label:14} HTTP {status}  thinking={shown}" + (f"  error: {err.get('message', '')[:200]}" if err else ""))
PY
    rm -f $out
}

for model in "$@"; do
    adaptive=',"thinking":{"type":"adaptive","display":"summarized"}'
    call $model base no "$adaptive"
    call $model beta yes "$adaptive"
    for effort in low medium high xhigh max; do
        call $model "effort=$effort" no "$adaptive,\"output_config\":{\"effort\":\"$effort\"}"
    done
done
