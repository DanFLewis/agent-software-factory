#!/usr/bin/env bash
# Reuse a finished worktree for a new slice so the build is incremental instead of full.
# Finished = its PR is merged/closed, or PR-WATCH released it (.prwatch-released). The tree must be clean
# and have build/build.ninja. Picks the one built most recently (smallest rebuild against current
# commander-rules). Then prunes surplus finished worktrees when disk is low.
# Usage: bash recycle-worktree.sh <new-branch>
# Prints the worktree path to use. The path keeps its old name: CMake caches absolute paths,
# so the folder must not be moved or renamed. Falls back to a fresh worktree if none qualifies.
new=$1; [ -z "$new" ] && { echo "usage: recycle-worktree.sh <new-branch>" >&2; exit 2; }
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FACTORY_STATE_DIR="${FACTORY_STATE_DIR:-$SCRIPT_DIR/../.state}"
REPO="${REPO_DIR:-$HOME/projects/cockatrice}"
GITHUB_REPO="${GITHUB_REPO:-DanFLewis/cockatrice-commander}"
PLANS="$FACTORY_STATE_DIR"
mkdir -p "$PLANS"
cd "$REPO" || exit 1
git fetch -q commander commander-rules
LOCK=$PLANS/recycle.lock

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

acquire_lock
trap release_lock EXIT INT TERM

# Auto-prune runs when auto-prune.on marker exists in FACTORY_STATE_DIR.
prune_if_low() {
  local free; free=$(df -BG --output=avail /c 2>/dev/null | tail -1 | tr -dc 0-9)
  [ -f "$PLANS/auto-prune.on" ] && [ -n "$free" ] && [ "$free" -lt 80 ] && PRUNE_LOCK_HELD=1 bash "$SCRIPT_DIR/prune-worktrees.sh" >&2
}

declare -A state
while read -r br st; do [ -z "${state[$br]}" ] && state[$br]=$st; done < <(
  gh pr list -R "$GITHUB_REPO" --state all --limit 1000 --json headRefName,state \
    -q '.[] | "\(.headRefName) \(.state)"')
busy=$(cat "$PLANS"/build-slots/slot*/cwd 2>/dev/null | tr 'A-Z' 'a-z' | sed 's#^c:/#/c/#')
cands=()
for wt in $(git worktree list --porcelain | awk '/^worktree/{print $2}'); do
  [ "$wt" = "$REPO" ] && continue
  case "$wt" in *cockatrice-replacements*|*e2e-server*|*-live*|*pr-fix*|*agy-*|*cov-regen*) continue ;; esac
  [ -f "$wt/build/build.ninja" ] || continue
  # Detached HEAD counts only when PR-WATCH released it (it detaches merged worktrees).
  br=$(git -C "$wt" branch --show-current 2>/dev/null)
  [ -z "$br" ] && [ ! -f "$wt/.prwatch-released" ] && continue
  if [ ! -f "$wt/.prwatch-released" ]; then
    case "$wt" in *pr-watch*|*pr-review*|*prw-*|*pr-fix*|*agy-*|*cov-regen*) continue ;; esac
    case "${state[$br]}" in MERGED|CLOSED) ;; *) continue ;; esac
  fi
  norm=$(echo "$wt" | tr 'A-Z' 'a-z' | sed 's#^c:/#/c/#')
  echo "$busy" | grep -q "^$norm" && continue
  [ -z "$(git -C "$wt" status --porcelain --untracked-files=no)" ] || continue
  # Skip worktrees with recent activity: a clean tree can still belong to a live session that just
  # committed or is building (DELAYED-TRIGGER lost its tree to CI4, PR-WATCH 2026-12-07).
  # A session can also hold one explicitly with a .slice-active file.
  [ -f "$wt/.slice-active" ] && continue
  gd=$(git -C "$wt" rev-parse --absolute-git-dir 2>/dev/null)
  if [ -n "$(find "$gd/index" "$gd/HEAD" "$gd/logs/HEAD" "$wt/build/.ninja_log" -maxdepth 0 -mmin -45 2>/dev/null)" ]; then
    continue
  fi
  t=$(stat -c %Y "$wt/build/.ninja_log" 2>/dev/null || echo 0)
  # Builds already at debug level 0 sort first: reusing one is incremental (FLOW-REVIEW 2026-12-07).
  grep -q '^COCKATRICE_DEBUG_INFO_LEVEL:STRING=0$' "$wt/build/CMakeCache.txt" 2>/dev/null && t=$((t + 10000000000))
  cands+=("$t $wt")
done
claim_worktree() {
  local target_wt="$1"
  mkdir -p "$PLANS/claims"
  touch "$target_wt/.slice-active"
  local started_at
  started_at=$(date -u +"%Y-%m-%dT%H:%M:%SZ")
  python - "$PLANS/claims/$new.json" "$new" "$target_wt" "$started_at" <<'PYEOF'
import json, sys
path, slug, wt, started_at = sys.argv[1:5]
with open(path, "w", encoding="utf-8", newline="\n") as f:
    json.dump({"slug": slug, "worktree": wt, "started_at": started_at, "files": []}, f)
    f.write("\n")
PYEOF
}

while read -r t wt; do
  [ -z "$wt" ] && continue
  git -C "$wt" switch -q -c "$new" commander/commander-rules || continue
  git -C "$wt" clean -fd -q --exclude=/build/ --exclude=/.prwatch-released
  rm -f "$wt/.prwatch-released"
  prune_if_low
  claim_worktree "$wt"
  echo "$wt"; exit 0
done < <(printf '%s\n' "${cands[@]}" | sort -rn)
prune_if_low
wt="${WORKTREE_ROOT:-$(dirname "$REPO")}/cockatrice-$new"
git worktree add -q -b "$new" "$wt" commander/commander-rules || exit $?
claim_worktree "$wt"
echo "$wt"
