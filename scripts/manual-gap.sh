#!/usr/bin/env bash
# Record one thing a slice left manual on the wiki "Still-Manual" page, then push.
# Coverage counts a recognised keyword as enabled even when part of it is still played by hand;
# this page is where those leftovers live so they can be ranked and picked up later.
#   bash scripts/manual-gap.sh "<Area>" "<what stays manual>" "<~faces or ?>" "<PR # or slice>"
# Example: manual-gap.sh "Foretell" "{2} foretell payment (paid by hand)" "~55" "KW-FORETELL"
# To close a gap, a slice runs: manual-gap.sh --done "<exact what text>" "<PR #>"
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

esc_pipe() {
  printf '%s' "$1" | sed 's/|/\\|/g'
}

acquire_lock
trap release_lock EXIT INT TERM

for i in 1 2 3; do
  if ! git diff --quiet || ! git diff --cached --quiet; then
    git reset -q --hard HEAD
  fi
  git pull -q --rebase origin master
  if [ "$1" = --done ]; then
    what=$(esc_pipe "$2")
    pr=$(esc_pipe "$3")
    grep -qF "| $what |" Still-Manual.md || { echo "no open gap matching: $2" >&2; exit 1; }
    awk -v w="| $what |" -v pr="$pr" 'index($0,w) && /^\| open/ {sub(/^\| open/, "| done " pr); } 1' Still-Manual.md > s.tmp && mv s.tmp Still-Manual.md
    msg="Still-Manual done: ${2:0:50}"
  else
    [ $# -eq 4 ] || { echo "usage: manual-gap.sh <area> <what> <faces> <source>  |  --done <what> <PR>" >&2; exit 2; }
    area=$(esc_pipe "$1")
    what=$(esc_pipe "$2")
    faces=$(esc_pipe "$3")
    src=$(esc_pipe "$4")
    if grep -qF "| $what |" Still-Manual.md; then echo "already listed"; exit 0; fi
    echo "| open | $area | $what | $faces | $src | $(date +%F) |" >> Still-Manual.md
    msg="Still-Manual: $1: ${2:0:50}"
  fi
  git add Still-Manual.md; git commit -qm "$msg"
  if git push -q origin master; then echo ok; exit 0; fi
  if [ -z "$(git status --porcelain)" ]; then
    git reset -q --hard origin/master
  else
    git reset -q --mixed origin/master
    git checkout -q -- Still-Manual.md
  fi
done
echo "push failed" >&2; exit 1
