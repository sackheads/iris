#!/bin/zsh
# Tests scripts/lib.sh's commit stamp (#1894): what build-app.sh stamps, what release.sh refuses before it archives, and
# its check of the exported app. Throwaway repositories and plists under a temp folder; commits use your own git
# identity, and the run is skipped without one. Exits non-zero on the first wrong answer.
set -u
here=${0:A:h}
source "$here/lib.sh"
fail=0
tmp=$(mktemp -d -t iris-lib-test)
trap 'rm -rf "$tmp"' EXIT

ok() { echo "ok   $1"; }
bad() { echo "FAIL $1"; fail=1; }

# A repository with one commit holding one tracked file.
repo="$tmp/repo"
git init -q "$repo" && echo one > "$repo/tracked" && git -C "$repo" add tracked \
  && git -C "$repo" commit -q -m fixture 2>/dev/null \
  || { echo "skip: no git identity for the fixture commit"; exit 0; }
sha=$(git -C "$repo" rev-parse --short=8 HEAD)

stamp() { (cd "$1" && git_commit_stamp); }
release() { (cd "$1" && release_commit_stamp 2>/dev/null); }

[[ $(stamp "$repo") == "$sha" ]] && ok "a clean tree is its commit" || bad "clean: $(stamp "$repo")"
echo new > "$repo/untracked"
[[ $(stamp "$repo") == "$sha" ]] && ok "an untracked file doesn't count" || bad "untracked: $(stamp "$repo")"
release "$repo" >/dev/null && ok "a release takes a tree with only untracked files" || bad "release refused an untracked-only tree"
echo two > "$repo/tracked"
[[ $(stamp "$repo") == "$sha-dirty" ]] && ok "a changed tracked file makes it -dirty" || bad "modified: $(stamp "$repo")"
release "$repo" >/dev/null && bad "a release took a -dirty tree" || ok "a release refuses a -dirty tree"
git -C "$repo" add tracked
[[ $(stamp "$repo") == "$sha-dirty" ]] && ok "a staged change is -dirty too" || bad "staged: $(stamp "$repo")"
mkdir "$tmp/plain"
[[ $(stamp "$tmp/plain") == unknown ]] && ok "outside git it's unknown" || bad "no git: $(stamp "$tmp/plain")"
release "$tmp/plain" >/dev/null && bad "a release took an unknown commit" || ok "a release refuses an unknown commit"

# The exported app's check, on plists with the key right, wrong, empty and missing.
plist() { /usr/bin/plutil -create xml1 "$tmp/$1.plist" && { (( $# < 2 )) || /usr/bin/plutil -insert IrisGitCommit -string "$2" "$tmp/$1.plist"; }; }
plist right 1a2b3c4d; plist wrong 9f9f9f9f; plist empty ""; plist missing
check_stamped_commit "$tmp/right.plist" 1a2b3c4d 2>/dev/null && ok "the archived commit passes" || bad "right was refused"
for p in wrong empty missing; do
  check_stamped_commit "$tmp/$p.plist" 1a2b3c4d 2>/dev/null && bad "the $p stamp passed" || ok "the $p stamp is refused"
done

exit $fail
