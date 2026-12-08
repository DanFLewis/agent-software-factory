#!/usr/bin/env bash
# Live owned-files check + cross-session claim registry.
# Prints "#N file" for every OPEN PR on DanFLewis/cockatrice-commander and "CLAIM:<slug> file"
# for active in-flight claims in claims/*.json that touch one of the given files
# (repo-relative paths or basenames). No args: prints every open PR/claim file.
# Hot additive files never block (stack-free): script_support.cpp, tests/**/CMakeLists.txt,
# tests/movecard_tests/test-list.cmake, docs/forge-coverage.md, docs/proto-registry.md.
# Rule (Plan rule 3): 0 owners -> go; 1 owner -> coordinate or stack only when explicitly dependent; 2+ -> park / pick another slice.
# Usage: bash owned.sh [--blocking] [--claim <slug> <wt>] [file...]

set -u

usage() {
  cat <<'EOF'
Usage: bash scripts/owned.sh [--blocking] [--claim <slug> <wt>] [file...]

Options:
  --blocking            Ignore hot additive files (script_support.cpp, test lists, coverage/proto docs).
  --claim <slug> <wt>   Check blocking owners for [file...]; exit 1 if any found, else write claims/<slug>.json and exit 0.
  -h, --help            Show this help message and exit.
EOF
}

blocking=0
claim_mode=0
claim_slug=""
claim_wt=""

while [ $# -gt 0 ]; do
  case "$1" in
    --blocking) blocking=1; shift ;;
    --claim)
      [ $# -ge 3 ] || { echo "owned: --claim requires <slug> <wt>" >&2; exit 2; }
      claim_mode=1
      claim_slug="$2"
      claim_wt="$3"
      shift 3
      ;;
    -h|--help) usage; exit 0 ;;
    --) shift; break ;;
    -*) echo "owned: unknown option: $1" >&2; usage >&2; exit 2 ;;
    *) break ;;
  esac
done

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FACTORY_STATE_DIR="${FACTORY_STATE_DIR:-$SCRIPT_DIR/../.state}"
R="${GITHUB_REPO:-DanFLewis/cockatrice-commander}"
CLAIMS_DIR="$FACTORY_STATE_DIR/claims"

pr_json=$(gh pr list -R "$R" --state open --limit 200 --json number,headRefName,files) || {
  echo "owned: gh pr list failed" >&2
  exit 2
}

PR_JSON="$pr_json" python - "$blocking" "$claim_mode" "$claim_slug" "$claim_wt" "$CLAIMS_DIR" "$@" <<'PYEOF'
import datetime
import fnmatch
import glob
import json
import os
import sys
import time

blocking = sys.argv[1] == "1"
claim_mode = sys.argv[2] == "1"
claim_slug = sys.argv[3]
claim_wt = sys.argv[4]
claims_dir = sys.argv[5]
want_files = [w.replace("\\", "/") for w in sys.argv[6:]]

check_blocking = blocking or claim_mode

def is_non_blocking(path):
    return (
        fnmatch.fnmatch(path, "*script_support.cpp")
        or fnmatch.fnmatch(path, "*tests/*CMakeLists.txt")
        or fnmatch.fnmatch(path, "*tests/movecard_tests/test-list.cmake")
        or path == "docs/forge-coverage.md"
        or path == "docs/proto-registry.md"
    )

def matches_wanted(path):
    if not want_files:
        return True
    for want in want_files:
        if path == want or path.endswith("/" + want):
            return True
    return False

raw_prs = os.environ.get("PR_JSON", "").lstrip("\ufeff").strip()
prs = json.loads(raw_prs) if raw_prs else []

hits = []

for pr in prs:
    if claim_mode and pr.get("headRefName") == claim_slug:
        continue
    num = pr.get("number")
    for fobj in pr.get("files") or []:
        f = (fobj.get("path") or "").replace("\\", "/")
        if not f:
            continue
        if check_blocking and is_non_blocking(f):
            continue
        if matches_wanted(f):
            hits.append(f"#{num} {f}")

now = time.time()
stale_cutoff = 180 * 60
if os.path.isdir(claims_dir):
    for cpath in sorted(glob.glob(os.path.join(claims_dir, "*.json"))):
        try:
            with open(cpath, "r", encoding="utf-8") as fh:
                cdata = json.load(fh)
        except Exception:
            continue
        other_slug = cdata.get("slug") or os.path.splitext(os.path.basename(cpath))[0]
        if claim_mode and other_slug == claim_slug:
            continue
        other_wt = cdata.get("worktree") or ""
        slice_active = os.path.join(other_wt, ".slice-active") if other_wt else ""
        try:
            mtime = os.path.getmtime(cpath)
        except OSError:
            mtime = now
        if (not slice_active or not os.path.exists(slice_active)) and (now - mtime) > stale_cutoff:
            continue
        for f in cdata.get("files") or []:
            f_norm = str(f).replace("\\", "/")
            if not f_norm:
                continue
            if check_blocking and is_non_blocking(f_norm):
                continue
            if matches_wanted(f_norm):
                hits.append(f"CLAIM:{other_slug} {f_norm}")

for line in hits:
    print(line)

if claim_mode:
    if hits:
        sys.exit(1)
    os.makedirs(claims_dir, exist_ok=True)
    out_path = os.path.join(claims_dir, f"{claim_slug}.json")
    started_at = datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
    if os.path.isfile(out_path):
        try:
            with open(out_path, "r", encoding="utf-8") as fh:
                existing = json.load(fh)
            if existing.get("started_at"):
                started_at = existing["started_at"]
        except Exception:
            pass
    dedup_files = []
    seen = set()
    for w in want_files:
        if w not in seen:
            seen.add(w)
            dedup_files.append(w)
    payload = {
        "slug": claim_slug,
        "worktree": claim_wt,
        "started_at": started_at,
        "files": dedup_files,
    }
    with open(out_path, "w", encoding="utf-8", newline="\n") as fh:
        json.dump(payload, fh)
        fh.write("\n")
sys.exit(0)
PYEOF
