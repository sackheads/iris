# Shared helpers for the build scripts; source it, do not run it.

# Print the whole build log only when the build fails; a bare `| tail -1` hides the error.
build_or_die() {
  local out
  if ! out=$("$@" 2>&1); then echo "$out"; echo "build failed" >&2; exit 1; fi
  echo "$out" | tail -1
}

# The commit an app build is stamped with (#1894): its short id, then `-dirty` when a tracked file differs from it, or
# `unknown` outside a git checkout. Untracked files don't count, since the generated Iris.xcodeproj is one.
git_commit_stamp() {
  local sha
  sha=$(git rev-parse --short=8 HEAD 2>/dev/null) || { echo unknown; return; }
  [[ -n "$(git status --porcelain --untracked-files=no 2>/dev/null)" ]] && sha+="-dirty"
  echo "$sha"
}

# A release's stamp: the commit, or a failure saying why there's no clean one to stamp.
release_commit_stamp() {
  local stamp
  stamp=$(git_commit_stamp)
  if [[ "$stamp" == unknown || "$stamp" == *-dirty ]]; then echo "no clean commit to stamp: $stamp" >&2; return 1; fi
  echo "$stamp"
}

# Whether the app whose Info.plist is $1 is stamped with commit $2, saying what it carries when it isn't.
check_stamped_commit() {
  local built
  built=$(/usr/libexec/PlistBuddy -c "Print :IrisGitCommit" "$1" 2>/dev/null) || built=""
  if [[ "$built" != "$2" ]]; then echo "built app is stamped commit '$built', expected $2 (#1894)" >&2; return 1; fi
}
