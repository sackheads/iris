# Shared helpers for the build scripts; source it, do not run it.

# Print the whole build log only when the build fails; a bare `| tail -1` hides the error.
# The commit an app build is stamped with (#1894): its short id, then `-dirty` when a tracked file differs from it, or
# `unknown` outside a git checkout. Untracked files don't count, since the generated Iris.xcodeproj is one.
git_commit_stamp() {
  local sha
  sha=$(git rev-parse --short=8 HEAD 2>/dev/null) || { echo unknown; return; }
  [[ -n "$(git status --porcelain --untracked-files=no 2>/dev/null)" ]] && sha+="-dirty"
  echo "$sha"
}

build_or_die() {
  local out
  if ! out=$("$@" 2>&1); then echo "$out"; echo "build failed" >&2; exit 1; fi
  echo "$out" | tail -1
}
