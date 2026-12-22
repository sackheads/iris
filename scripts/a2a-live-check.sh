#!/bin/zsh
# A release's a2a check against the deployed test gateway (#1822): A2ALiveTests (#1799), required for a cut.
# scripts/release.sh calls it twice: --config-only among its preconditions, so missing setup dies before anything is
# built, then with no arguments just before the archive.
#
#   scripts/a2a-live-check.sh --config-only    # read and check the config; build and run nothing
#   scripts/a2a-live-check.sh [LOG]            # check it, then run the suite (its output also goes to LOG)
#
# The config is one file you own, $IRIS_A2A_LIVE_CONFIG or ~/.config/iris/a2a-live.env, of NAME=value lines naming
# the suite's IRIS_A2A_LIVE_* variables (docs/releasing.md). It's read, never sourced, and no value is ever printed:
# a refusal names the variable, the file or the line number. The suite itself opens the token files and checks
# their mode and owner.
#
# A run passes only when the suite exits 0, nothing skipped, and at least as many tests passed as A2ALiveTests.swift
# declares: a filter that matched nothing, or a suite that skipped itself, is a failure.
# A2A_LIVE_CHECK_TEST_FILTER replaces scripts/test-filter.sh, for scripts/a2a-live-check-test.sh only; release.sh
# unsets it.
set -euo pipefail

REPO_ROOT=${0:A:h:h}
CONFIG="${IRIS_A2A_LIVE_CONFIG:-$HOME/.config/iris/a2a-live.env}"
SUITE_FILE="$REPO_ROOT/Tests/irisTests/A2ALive/A2ALiveTests.swift"
TEST_FILTER="${A2A_LIVE_CHECK_TEST_FILTER:-$REPO_ROOT/scripts/test-filter.sh}"
ALLOWED=(IRIS_A2A_LIVE_URL IRIS_A2A_LIVE_INBOX_TOKEN_FILE IRIS_A2A_LIVE_PEER_TOKEN_FILE
         IRIS_A2A_LIVE_NOSUBMIT_TOKEN_FILE IRIS_A2A_LIVE_EXPIRED_TOKEN_FILE IRIS_A2A_LIVE_GATEWAY_KEY
         IRIS_A2A_LIVE_GATEWAY_KEY_FILE IRIS_A2A_LIVE_PEER_PRINCIPAL IRIS_A2A_LIVE_NOSUBMIT_PRINCIPAL)

die() { print -r -- "a2a live check: $*" >&2; exit 1; }

config_only=0 log=""
case "${1:-}" in
  --config-only) config_only=1 ;;
  "") ;;
  -*) die "unknown option $1 (usage: a2a-live-check.sh [--config-only | LOG])" ;;
  *) log=$1 ;;
esac

# --- the config ----------------------------------------------------------------------------
[[ -e "$CONFIG" ]] || die "no config at $CONFIG; set it up once (docs/releasing.md, \"The a2a live check\")"
[[ -f "$CONFIG" && -r "$CONFIG" ]] || die "$CONFIG isn't a readable file"
typeset -A conf
n=0
while IFS= read -r line || [[ -n "$line" ]]; do
  (( ++n ))
  # A CRLF file's \r, a trailing comment (" # …", after whitespace) and surrounding whitespace aren't part of a value.
  line=${line%$'\r'}
  [[ "$line" == *[[:space:]]\#* ]] && line=${line%%[[:space:]]\#*}
  line="${line#"${line%%[![:space:]]*}"}"
  line="${line%"${line##*[![:space:]]}"}"
  [[ -z "$line" || "$line" == \#* ]] && continue
  [[ "$line" == *=* ]] || die "$CONFIG line $n isn't NAME=value"
  name=${line%%=*} value=${line#*=}
  # Only a name-shaped name is ever echoed: a base64 token pasted on its own line has = in it too (dev-3).
  [[ "$name" =~ '^IRIS_A2A_LIVE_[A-Z_]+$' ]] || die "$CONFIG line $n isn't NAME=value"
  (( ${ALLOWED[(Ie)$name]} )) || die "$CONFIG line $n sets $name, which the check doesn't read"
  [[ -n "$value" ]] || die "$CONFIG line $n sets $name to nothing"
  # A path may start with ~/; the suite opens it as given, so expand it here.
  [[ "$name" == *_FILE ]] && value=${value/#\~\//$HOME/}
  conf[$name]=$value
done < "$CONFIG"

[[ -n "${conf[IRIS_A2A_LIVE_URL]:-}" ]] || die "IRIS_A2A_LIVE_URL isn't set in $CONFIG"
for role in INBOX PEER NOSUBMIT EXPIRED; do
  var=IRIS_A2A_LIVE_${role}_TOKEN_FILE
  file=${conf[$var]:-}
  [[ -n "$file" ]] || die "$var isn't set in $CONFIG"
  # Never the value: a token pasted where its file's path belongs would be printed (dev-3).
  [[ -f "$file" && -r "$file" ]] || die "the file $var names in $CONFIG isn't a readable file"
done
if [[ -n "${conf[IRIS_A2A_LIVE_GATEWAY_KEY]:-}" && -n "${conf[IRIS_A2A_LIVE_GATEWAY_KEY_FILE]:-}" ]]; then
  die "both IRIS_A2A_LIVE_GATEWAY_KEY and IRIS_A2A_LIVE_GATEWAY_KEY_FILE are set in $CONFIG; set one"
elif [[ -n "${conf[IRIS_A2A_LIVE_GATEWAY_KEY_FILE]:-}" ]]; then
  file=${conf[IRIS_A2A_LIVE_GATEWAY_KEY_FILE]}
  [[ -f "$file" && -r "$file" ]] || die "the file IRIS_A2A_LIVE_GATEWAY_KEY_FILE names in $CONFIG isn't a readable file"
elif [[ -z "${conf[IRIS_A2A_LIVE_GATEWAY_KEY]:-}" ]]; then
  die "neither IRIS_A2A_LIVE_GATEWAY_KEY nor IRIS_A2A_LIVE_GATEWAY_KEY_FILE is set in $CONFIG"
fi

expected=$(grep -cE '^[[:space:]]*@Test\(' "$SUITE_FILE") || die "can't count the tests in $SUITE_FILE"
(( expected > 0 )) || die "$SUITE_FILE declares no tests"

(( config_only )) && { print -r -- "a2a live check: config at $CONFIG is complete ($expected tests to run)"; exit 0; }

# --- the run -------------------------------------------------------------------------------
[[ -n "$log" ]] || log=$(mktemp -t iris-a2a-live)
# Only the config's settings reach the suite: one of these left in the calling shell could contradict the file.
unset_args=()
for name in $ALLOWED; do unset_args+=(-u "$name"); done
# NO_COLOR: a coloured ✔ line wouldn't match the count below, and the escapes are stripped before counting anyway.
env_args=(IRIS_A2A_LIVE=1 NO_COLOR=1)
for name value in ${(kv)conf}; do env_args+=("$name=$value"); done

cd "$REPO_ROOT"
set +e
env "${unset_args[@]}" "${env_args[@]}" caffeinate -dims "$TEST_FILTER" A2ALiveTests 2>&1 | tee "$log"
rc=${pipestatus[1]}
set -e

plain=$(sed $'s/\x1b\\[[0-9;]*m//g' "$log")
passed=$(grep -cE '^✔ Test ".*" passed' <<< "$plain" || true)
skipped=$(grep -cE '(Test|Suite) ".*" skipped' <<< "$plain" || true)
(( rc == 0 )) || die "A2ALiveTests failed (exit $rc); its output is above and in $log. Don't ship."
(( skipped == 0 )) || die "A2ALiveTests skipped $skipped of its tests, so it proved nothing; its output is in $log"
(( passed >= expected )) \
  || die "A2ALiveTests passed $passed tests, and $SUITE_FILE declares $expected; its output is in $log"
print -r -- "a2a live check: all $passed of A2ALiveTests' tests passed against the test gateway"
