#!/bin/bash
# Release builds (public releases and the owner's own install) come only from main, with everything
# merged, committed and pushed (AGENTS.md). Exits 1 with the reason otherwise.
# Usage: scripts/require-main.sh "A public release"
set -euo pipefail
cd "$(dirname "$0")/.."
what="${1:-This build}"
fail() {
  echo "error: $what is built only from main: $1." >&2
  echo "       Merge everything into main, commit and push it, then build from a main checkout (AGENTS.md)." >&2
  exit 1
}
branch="$(git symbolic-ref --quiet --short HEAD || echo "a detached HEAD")"
[ "$branch" = main ] || fail "this checkout is on $branch"
[ -z "$(git status --porcelain --untracked-files=no)" ] || fail "there are uncommitted changes"
git fetch --quiet origin main || fail "origin/main could not be fetched"
[ "$(git rev-parse HEAD)" = "$(git rev-parse origin/main)" ] || fail "main differs from origin/main (pull or push first)"
# Recently active branches whose work is not in main yet (last 14 days): shown so nothing meant for
# this build is left out by accident.
since=$(( $(date +%s) - 14 * 86400 ))
recent="$(git for-each-ref --no-merged main --format='%(committerdate:unix) %(refname:short)' refs/heads |
  awk -v since="$since" '$1 >= since { print $2 }')"
if [ -n "$recent" ]; then
  echo "note: these branches changed in the last 14 days and are not merged into main (not part of this build):" >&2
  printf '        %s\n' $recent >&2
fi
