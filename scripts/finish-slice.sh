#!/usr/bin/env bash
# Collapse the orchestrator post-PR checklist into one shell call:
# CR-byte check, attribution check, clang-format 18, .slice-active removal,
# gh pr view state/Still-Manual check, and optional plan-log.sh entry.

set -u

usage() {
  cat <<'EOF'
Usage: bash scripts/finish-slice.sh [--no-format] [--push-format] [--log "<note>"] <worktree> <pr-num>

Options:
  --no-format    Skip git clang-format check.
  --push-format  Apply clang-format changes to tracked files, commit, and push.
  --log <note>   Append one line via plan-log.sh after checking the PR.
  -h, --help     Show this help message and exit.
EOF
}

no_format=0
push_format=0
log_note=""

while [ $# -gt 0 ]; do
  case "$1" in
    --no-format) no_format=1; shift ;;
    --push-format) push_format=1; shift ;;
    --log)
      [ $# -ge 2 ] || { echo "finish-slice: --log requires an argument" >&2; exit 2; }
      log_note="$2"; shift 2 ;;
    -h|--help) usage; exit 0 ;;
    --) shift; break ;;
    -*) echo "finish-slice: unknown option: $1" >&2; usage >&2; exit 2 ;;
    *) break ;;
  esac
done

if [ $# -lt 2 ]; then
  usage >&2
  exit 2
fi

wt_arg="$1"
pr_num="$2"

wt=$(cd "$wt_arg" 2>/dev/null && pwd)
if [ -z "$wt" ]; then
  echo "finish-slice: invalid worktree '$wt_arg'" >&2
  exit 2
fi

cd "$wt" || exit 2

mb=$(git merge-base HEAD commander/commander-rules 2>/dev/null || git merge-base HEAD origin/commander-rules 2>/dev/null || true)
if [ -z "$mb" ]; then
  echo "finish-slice: cannot find merge-base with commander-rules" >&2
  exit 2
fi

# 1. CR-byte check (inlined crblob.sh)
cr_warns=()
while IFS= read -r f; do
  [ -z "$f" ] && continue
  h=$(git show "HEAD:$f" 2>/dev/null | tr -cd '\r' | wc -c | tr -d ' ')
  if [ "${h:-0}" -gt 0 ]; then
    b=$(git show "$mb:$f" 2>/dev/null | tr -cd '\r' | wc -c | tr -d ' ')
    cr_warns+=("WARN CR: $f base=${b:-0} head=$h")
  fi
done < <(git diff --name-only "$mb" HEAD)

if [ ${#cr_warns[@]} -eq 0 ]; then
  echo "CR: clean"
else
  printf '%s\n' "${cr_warns[@]}" | head -n 3
  [ ${#cr_warns[@]} -gt 3 ] && echo "WARN CR: ...and $(( ${#cr_warns[@]} - 3 )) more file(s)"
fi

# 2. Attribution check
attrib_cnt=$(git log "$mb..HEAD" --format=%B 2>/dev/null | grep -ciE 'co-authored-by|generated-with|generated with' || true)
if [ "${attrib_cnt:-0}" -eq 0 ]; then
  echo "ATTRIB: clean"
else
  echo "WARN ATTRIB: ${attrib_cnt} matching line(s) in commit messages"
fi

# 3. Format check (clang-format 18.x only, matching CI)
if [ "$no_format" -eq 1 ]; then
  echo "FORMAT: skipped (--no-format)"
else
  cf_bin=""
  for cand in \
    "${CLANG_FORMAT_BIN:-}" \
    "${APPDATA:-}/Python/Python313/Scripts/clang-format.exe" \
    "${LOCALAPPDATA:-}/Programs/Python/Python313/Scripts/clang-format.exe" \
    "$(command -v clang-format-18 2>/dev/null || true)"; do
    [ -n "$cand" ] && [ -x "$cand" ] || continue
    if "$cand" --version 2>/dev/null | grep -q 'version 18\.'; then
      cf_bin="$cand"
      break
    fi
  done

  gcf_bin="$(command -v git-clang-format 2>/dev/null || true)"
  if [ -z "$gcf_bin" ] && [ -f "/c/Program Files/LLVM/bin/git-clang-format" ]; then
    gcf_bin="/c/Program Files/LLVM/bin/git-clang-format"
  fi

  if [ -n "$cf_bin" ] && [ -n "$gcf_bin" ]; then
    if [ "$push_format" -eq 1 ]; then
      python "$gcf_bin" --binary "$cf_bin" "$mb" >/dev/null 2>&1 || true
      if ! git diff --quiet; then
        git add -u
        if git commit -qm "Format: clang-format" && git push -q commander HEAD; then
          echo "FORMAT: pushed $(git rev-parse --short HEAD)"
        else
          echo "WARN FORMAT: commit/push failed"
        fi
      else
        echo "FORMAT: clean"
      fi
    else
      cf_diff=$(python "$gcf_bin" --diff --binary "$cf_bin" "$mb" 2>/dev/null || true)
      if printf '%s\n' "$cf_diff" | grep -q '^diff --git'; then
        diff_cnt=$(printf '%s\n' "$cf_diff" | grep -cE '^[+-]' || true)
        echo "WARN FORMAT: unformatted diff lines (${diff_cnt:-0})"
      else
        echo "FORMAT: clean"
      fi
    fi
  else
    echo "FORMAT: skipped (clang-format 18 not found; install 'pip install clang-format==18.1.3' or set CLANG_FORMAT_BIN)"
  fi
fi

# 4. Release slice worktree lock & claim
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FACTORY_STATE_DIR="${FACTORY_STATE_DIR:-$SCRIPT_DIR/../.state}"
GITHUB_REPO="${GITHUB_REPO:-DanFLewis/cockatrice-commander}"
rm -f "$wt/.slice-active"
cur_br=$(git -C "$wt" branch --show-current 2>/dev/null || true)
if [ -n "$cur_br" ]; then
  rm -f "$FACTORY_STATE_DIR/claims/${cur_br}.json"
fi

# 5. PR state & Still-Manual check
pr_json=$(gh pr view "$pr_num" -R "$GITHUB_REPO" --json state,mergeable,mergeStateStatus,headRefOid,body 2>/dev/null || true)
if [ -n "$pr_json" ]; then
  PR_JSON="$pr_json" python - "$pr_num" <<'PYEOF'
import json, os, re, sys
pr = sys.argv[1]
raw = os.environ.get("PR_JSON", "").lstrip("\ufeff")
d = json.loads(raw)
head = (d.get("headRefOid") or "")[:9]
print(f"PR #{pr}: state={d.get('state')} mergeable={d.get('mergeable')} mergeState={d.get('mergeStateStatus')} head={head}")
body = d.get("body") or ""
if re.search(r"still\s+manual", body, re.I):
    print("STILL-MANUAL: present")
else:
    print('WARN STILL-MANUAL: missing "Still manual" section in PR body')
PYEOF
else
  echo "WARN PR #${pr_num}: gh pr view failed"
fi

# 6. Optional plan-log
if [ -n "$log_note" ]; then
  bash "$SCRIPT_DIR/plan-log.sh" "$log_note"
fi
