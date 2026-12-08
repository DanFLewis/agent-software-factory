#!/usr/bin/env bash
# Free disk by removing finished Cockatrice worktrees.
# A worktree is removable when its branch's PR is MERGED or CLOSED, the tree is clean (tracked files),
# no build slot is using it, and nothing in it changed in the last 2 hours.
# The newest KEEP finished worktrees that still have a build are kept as the recycle-worktree.sh pool.
# Usage: bash prune-worktrees.sh [--dry-run] [--keep N]
dry=0; KEEP=${KEEP:-5}
while [ $# -gt 0 ]; do case $1 in --dry-run) dry=1 ;; --keep) KEEP=$2; shift ;; esac; shift; done
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FACTORY_STATE_DIR="${FACTORY_STATE_DIR:-$SCRIPT_DIR/../.state}"
REPO="${REPO_DIR:-$HOME/projects/cockatrice}"
GITHUB_REPO="${GITHUB_REPO:-DanFLewis/cockatrice-commander}"
SLOTS="$FACTORY_STATE_DIR/build-slots"
mkdir -p "$FACTORY_STATE_DIR"
cd "$REPO" || exit 1
LOCK="$FACTORY_STATE_DIR/recycle.lock"

acquire_lock() {
  while ! mkdir "$LOCK" 2>/dev/null; do
    if [ -n "$(find "$LOCK" -maxdepth 0 -mmin +2 2>/dev/null)" ]; then
      rm -rf "$LOCK" 2>/dev/null
    fi
    sleep 2
  done
  echo $$ > "$LOCK/pid" 2>/dev/null || true
}

release_lock() {
  if [ -d "$LOCK" ] && [ "$(cat "$LOCK/pid" 2>/dev/null)" = "$$" ]; then
    rm -rf "$LOCK" 2>/dev/null
  fi
}

# Callers that already hold recycle.lock (recycle-worktree.sh) set PRUNE_LOCK_HELD=1.
if [ -z "$PRUNE_LOCK_HELD" ]; then
  acquire_lock
  trap release_lock EXIT INT TERM
fi

# One gh call for every PR head state (newest PR per branch wins).
declare -A state
while read -r br st; do [ -z "${state[$br]}" ] && state[$br]=$st; done < <(
  gh pr list -R "$GITHUB_REPO" --state all --limit 1000 --json headRefName,state \
    -q '.[] | "\(.headRefName) \(.state)"')
busy=$(cat "$SLOTS"/slot*/cwd 2>/dev/null | tr 'A-Z' 'a-z' | sed 's#^c:/#/c/#')
now=$(date +%s)
cands=()
for wt in $(git worktree list --porcelain | awk '/^worktree/{print $2}'); do
  [ "$wt" = "$REPO" ] && continue
  # Never: the shared vcpkg tree every build points at, or PR-WATCH's own worktrees
  # (it releases those itself with a .prwatch-released marker).
  case "$wt" in *cockatrice-replacements*|*e2e-server*|*-live*|*pr-fix*|*agy-*|*cov-regen*) continue ;; esac
  case "$wt" in *pr-watch*|*pr-review*|*prw-*) [ -f "$wt/.prwatch-released" ] || continue ;; esac
  br=$(git -C "$wt" branch --show-current 2>/dev/null)
  # Detached HEAD counts only when PR-WATCH released it (it detaches merged worktrees).
  [ -z "$br" ] && [ ! -f "$wt/.prwatch-released" ] && continue
  # Finished = PR merged/closed, or PR drainer released it.
  if [ ! -f "$wt/.prwatch-released" ]; then
    case "${state[$br]}" in MERGED|CLOSED) ;; *) continue ;; esac
  fi
  norm=$(echo "$wt" | tr 'A-Z' 'a-z' | sed 's#^c:/#/c/#')
  echo "$busy" | grep -q "^$norm" && continue
  [ -z "$(git -C "$wt" status --porcelain --untracked-files=no)" ] || continue
  # Activity = newest of the index, build.ninja log and the worktree folder.
  t=$(stat -c %Y "$wt/.git" "$wt/build/.ninja_log" "$wt" 2>/dev/null | sort -n | tail -1)
  [ $((now - t)) -lt 7200 ] && continue
  # Prefer keeping level-0 builds in the recycle pool and evicting old full-debug builds first.
  grep -q '^COCKATRICE_DEBUG_INFO_LEVEL:STRING=0$' "$wt/build/CMakeCache.txt" 2>/dev/null && t=$((t + 10000000000))
  cands+=("$t $wt")
done
kept=0; removed=0
while read -r t wt; do
  [ -z "$wt" ] && continue
  if [ -f "$wt/build/build.ninja" ] && [ $kept -lt "$KEEP" ]; then kept=$((kept + 1)); continue; fi
  if [ $dry = 1 ]; then echo "would remove $wt"; else
    git worktree remove --force "$wt" 2>/dev/null || { rm -rf "$wt"; git worktree prune; }
    echo "removed $wt"
  fi
  removed=$((removed + 1))
done < <(printf '%s\n' "${cands[@]}" | sort -rn)
echo "kept $kept for recycling, removed $removed"
