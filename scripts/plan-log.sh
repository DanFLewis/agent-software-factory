#!/usr/bin/env bash
# Add one newest-first line under "## Log" in the shared wiki Plan page, then push.
#   bash scripts/plan-log.sh "2026-12-05 ..."
set -e
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FACTORY_STATE_DIR="${FACTORY_STATE_DIR:-$SCRIPT_DIR/../.state}"
w="${WIKI_DIR:-$HOME/projects/cockatrice-commander.wiki}"
mkdir -p "$FACTORY_STATE_DIR"
cd "$w"
LOCK="$FACTORY_STATE_DIR/plan-log.lock"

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

for i in 1 2 3; do
  if ! git diff --quiet || ! git diff --cached --quiet; then
    git reset -q --hard HEAD
  fi
  git pull -q --rebase origin master
  l=$(grep -n "^## Log" Plan.md | cut -d: -f1)
  awk -v n="$l" -v line="- $1" 'NR==n{print; print line; next} 1' Plan.md > Plan.md.tmp && mv Plan.md.tmp Plan.md
  git add Plan.md && git commit -qm "Log: ${1:0:60}"
  if git push -q origin master; then echo ok; exit 0; fi
  if [ -z "$(git status --porcelain)" ]; then
    git reset -q --hard origin/master
  else
    git reset -q --mixed origin/master
    git checkout -q -- Plan.md
  fi
done
echo "push failed" >&2; exit 1
