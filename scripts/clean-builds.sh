#!/usr/bin/env bash
# Delete build folders of Cockatrice worktrees whose PR is merged or closed.
# Keeps the $KEEP most recently built merged worktrees as a recycle pool (see recycle-worktree.sh).
# Only build*/ folders are removed; worktrees, branches and sources stay.
# Usage: bash clean-builds.sh [--dry-run]
KEEP=${KEEP:-6}
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FACTORY_STATE_DIR="${FACTORY_STATE_DIR:-$SCRIPT_DIR/../.state}"
REPO="${REPO_DIR:-$HOME/projects/cockatrice}"
GITHUB_REPO="${GITHUB_REPO:-DanFLewis/cockatrice-commander}"
DRY=$1
cd "$REPO" || exit 1
tmp=$(mktemp)
git worktree list --porcelain | awk '/^worktree/{print $2}' | while read -r wt; do
  [ "$wt" = "$REPO" ] && continue
  ls -d "$wt"/build*/ >/dev/null 2>&1 || continue
  br=$(git -C "$wt" branch --show-current 2>/dev/null); [ -z "$br" ] && continue
  st=$(gh pr list -R "$GITHUB_REPO" --head "$br" --state all --json state -q '.[0].state' 2>/dev/null)
  case "$st" in MERGED|CLOSED) ;; *) continue ;; esac
  # Skip a worktree that holds a build slot right now.
  grep -qsF "${wt#C:}" "$FACTORY_STATE_DIR"/build-slots/slot*/cwd && continue
  m=$(stat -c %Y "$wt"/build*/build.ninja 2>/dev/null | sort -n | tail -1)
  echo "${m:-0} $wt" >> "$tmp"
done
sort -rn "$tmp" | tail -n +$((KEEP+1)) | while read -r _ wt; do
  if [ "$DRY" = "--dry-run" ]; then echo "would clean $wt"; else rm -rf "$wt"/build*/ && echo "cleaned $wt"; fi
done
echo "pool kept:"; sort -rn "$tmp" | head -n "$KEEP" | cut -d' ' -f2-
rm -f "$tmp"
