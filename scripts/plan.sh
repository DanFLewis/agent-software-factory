#!/usr/bin/env bash
# Read parts of PLAN.md without loading the whole file.
#   plan.sh toc                 headings with line numbers and section lengths
#   plan.sh section <text>      the one section whose heading contains <text> (case-insensitive)
#   plan.sh issues [status]     issue lines only; status filter like open, claimed, pr, fixed (default: open)
#   plan.sh log [n]             newest n Log entries (default 5)
#   plan.sh claims              the Claims table
# Works from any directory. Run it with Git Bash: bash scripts/plan.sh toc
WIKI_DIR="${WIKI_DIR:-$HOME/projects/cockatrice-commander.wiki}"
f="${PLAN_MD:-$WIKI_DIR/Plan.md}"
cmd="${1:-toc}"
case "$cmd" in
  toc)
    awk '/^##+ /{ if (h) printf "%5d  %4d lines  %s\n", s, NR-s, h; h=$0; s=NR } END { if (h) printf "%5d  %4d lines  %s\n", s, NR-s+1, h }' "$f" ;;
  section)
    awk -v want="$(echo "$2" | tr '[:upper:]' '[:lower:]')" '
      /^## /{ inside = index(tolower($0), want) > 0 }
      inside' "$f" ;;
  issues)
    st="${2:-open}"
    awk '/^## /{ inside = tolower($0) ~ /issue/ } inside' "$f" | grep -i -E "^\s*- \[${st}" ;;
  log)
    n="${2:-5}"
    awk '/^## /{ inside = ($0 ~ /^## Log/) } inside && /^- /' "$f" | head -n "$n" ;;
  claims)
    awk '/^## /{ inside = ($0 ~ /^## Claims/) } inside' "$f" ;;
  *) sed -n '2,7p' "$0" ;;
esac
