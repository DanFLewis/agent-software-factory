#!/usr/bin/env bash
# Zero-token PR preflight: inspects default-branch CI and all open PRs,
# classifying them into P0_GATE, FAST_TRACK_GREEN, CI_PENDING, NEEDS_LOCAL, DEFERRED, SKIP.

set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FACTORY_STATE_DIR="${FACTORY_STATE_DIR:-$SCRIPT_DIR/../.state}"
REPO_DIR="${REPO_DIR:-$HOME/projects/cockatrice}"
WEB_REPO_DIR="${WEB_REPO_DIR:-$HOME/projects/webatrice}"

usage() {
  cat <<'EOF'
Usage: bash scripts/pr-preflight.sh [--repo <owner/repo>] [--no-fetch]

Options:
  --repo <owner/repo>  GitHub repo (default: DanFLewis/cockatrice-commander)
  --no-fetch           Skip read-only git fetch on the local clone
  -h, --help           Show this help message and exit
EOF
}

repo="DanFLewis/cockatrice-commander"
no_fetch=0

while [ $# -gt 0 ]; do
  case "$1" in
    --repo)
      [ $# -ge 2 ] || { echo "pr-preflight: --repo requires an argument" >&2; exit 2; }
      repo="$2"; shift 2 ;;
    --no-fetch)
      no_fetch=1; shift ;;
    -h|--help)
      usage; exit 0 ;;
    *)
      echo "pr-preflight: unknown option: $1" >&2; usage >&2; exit 2 ;;
  esac
done

case "$repo" in
  DanFLewis/cockatrice-commander)
    base="commander-rules"
    remote="commander"
    local_repo="$REPO_DIR"
    workflow="Server Tests"
    kind="server"
    ;;
  DanFLewis/webatrice)
    base="main"
    remote="origin"
    local_repo="$WEB_REPO_DIR"
    workflow="Web Tests"
    kind="web"
    ;;
  *)
    base="main"
    remote="origin"
    local_repo=""
    workflow=""
    kind="other"
    ;;
esac

if [ "$no_fetch" -eq 0 ] && [ -n "$local_repo" ] && [ -d "$local_repo" ]; then
  if [ "$kind" = "web" ]; then
    git -C "$local_repo" fetch -q --no-recurse-submodules "$remote" "$base" 2>/dev/null || true
  else
    git -C "$local_repo" fetch -q "$remote" "$base" 2>/dev/null || true
  fi
fi

tmp_dir=$(mktemp -d)
cleanup() {
  rm -rf "$tmp_dir" 2>/dev/null || true
}
trap cleanup EXIT INT TERM

runs_json="$tmp_dir/runs.json"
prs_json="$tmp_dir/prs.json"

gh run list -R "$repo" --branch "$base" -L 10 --json workflowName,status,conclusion,headSha > "$runs_json" || exit 1
gh pr list -R "$repo" --state open --limit 50 \
  --json number,title,isDraft,author,headRefName,headRefOid,baseRefName,mergeable,mergeStateStatus,body,files,comments,statusCheckRollup \
  > "$prs_json" || exit 1

FACTORY_STATE_DIR="$FACTORY_STATE_DIR" python - "$repo" "$base" "$workflow" "$kind" "$runs_json" "$prs_json" <<'PYEOF'
import datetime
import glob
import json
import os
import re
import sys

repo, base, workflow, kind, runs_path, prs_path = sys.argv[1:7]

def load_json(path):
    with open(path, "r", encoding="utf-8-sig") as f:
        return json.load(f)

runs = load_json(runs_path)
prs = load_json(prs_path)

newest_pending_sha = None
saw_matching_run = False
last_completed_tag = None
last_completed_detail = "UNKNOWN"
last_completed_sha = ""
head_red = False

for r in runs:
    if workflow and r.get("workflowName") != workflow:
        continue
    if not saw_matching_run:
        saw_matching_run = True
        if r.get("status") != "completed":
            newest_pending_sha = (r.get("headSha") or "")[:9] or "unknown"
    if r.get("status") == "completed":
        concl = (r.get("conclusion") or "").lower()
        if concl in ("cancelled", "skipped"):
            continue
        last_completed_sha = (r.get("headSha") or "")[:9]
        if concl == "success":
            last_completed_tag = "GREEN"
            last_completed_detail = "GREEN"
        else:
            last_completed_tag = "RED"
            last_completed_detail = f"RED ({r.get('workflowName')} conclusion={concl})"
            head_red = True
        break

p0_gate_active = (newest_pending_sha is None) and head_red

open_nums = {p["number"] for p in prs}
now = datetime.datetime.now(datetime.timezone.utc)
cutoff_tasogare = datetime.datetime(2026, 12, 5, 21, 50, tzinfo=datetime.timezone.utc)

claim_re = re.compile(r"\bCLAIM(?:ED|ING)?\b|reviewing this now|taking this PR", re.I)
release_re = re.compile(r"\bRELEASED\b|review done|\bUNCLAIM\b", re.I)
stack_re = re.compile(r"(?:Includes|stacked\s+on|depends\s+on|merge\s+after)\s+#(\d+)", re.I)
p0_title_re = re.compile(r"(?:^CI[- ]?fix\b|\bP0\b)", re.I)
p0_branch_re = re.compile(r"(?:^ci[-_]?fix\b|\bp0\b)", re.I)

def parse_ts(s):
    if not s:
        return None
    try:
        return datetime.datetime.fromisoformat(s.replace("Z", "+00:00"))
    except ValueError:
        return None

def load_drainer_claims(target_repo):
    claimed = {}
    pattern = os.path.join(os.environ.get("FACTORY_STATE_DIR", ".state"), "claims", "drainer-*.json")
    now_epoch = now.timestamp()
    for path in glob.glob(pattern):
        try:
            mtime = os.path.getmtime(path)
            with open(path, "r", encoding="utf-8-sig") as f:
                data = json.load(f)
        except Exception:
            continue
        if not isinstance(data, dict):
            continue
        claim_repo = data.get("repo")
        if claim_repo and claim_repo.lower() != target_repo.lower():
            continue
        status = str(data.get("status") or "").lower()
        if data.get("released") is True or status in ("released", "done", "closed"):
            continue
        ts_val = None
        for k in ("updatedAt", "claimedAt", "createdAt", "timestamp"):
            if isinstance(data.get(k), str):
                ts_val = parse_ts(data.get(k))
                if ts_val:
                    break
        age_sec = (now - ts_val).total_seconds() if ts_val else (now_epoch - mtime)
        if age_sec > 3600:
            continue
        owner = str(data.get("drainer") or data.get("agent") or data.get("owner") or os.path.splitext(os.path.basename(path))[0])
        nums = []
        for k in ("pr", "pr_number", "prNumber", "number"):
            if data.get(k) is not None:
                try:
                    nums.append(int(str(data[k]).lstrip("#")))
                except ValueError:
                    pass
        for k in ("prs", "prNumbers", "claimed"):
            vals = data.get(k)
            if isinstance(vals, list):
                for v in vals:
                    try:
                        nums.append(int(str(v).lstrip("#")))
                    except ValueError:
                        pass
        for n in nums:
            claimed[n] = owner
    return claimed

drainer_claims = load_drainer_claims(repo)

def active_external_claim(comments):
    by_author = {}
    for c in comments or []:
        author = (c.get("author") or {}).get("login") or ""
        body = c.get("body") or ""
        ts = parse_ts(c.get("createdAt"))
        if not author or not ts:
            continue
        if re.search(r"\bPR-WATCH\b", body, re.I):
            continue
        if author.lower() == "tasogare-digitalily" and ts < cutoff_tasogare:
            continue
        by_author.setdefault(author, []).append((ts, body))
    for author, entries in by_author.items():
        entries.sort(key=lambda x: x[0])
        claimed_at = None
        for ts, body in entries:
            if claim_re.search(body):
                claimed_at = ts
            elif claimed_at and release_re.search(body):
                claimed_at = None
        if claimed_at and (now - claimed_at).total_seconds() <= 3600:
            return author
    return None

buckets = {
    "P0_GATE": [],
    "FAST_TRACK_GREEN": [],
    "CI_PENDING": [],
    "NEEDS_LOCAL": [],
    "DEFERRED": [],
    "SKIP": [],
}

for p in sorted(prs, key=lambda x: x["number"]):
    num = p["number"]
    title = p.get("title") or ""
    body = p.get("body") or ""
    head_ref = p.get("headRefName") or ""
    sha = (p.get("headRefOid") or "")[:9]
    author = ((p.get("author") or {}).get("login") or "")
    flags = []

    if kind == "server" and not re.search(r"still\s+manual", body, re.I):
        flags.append("no-still-manual")

    if p.get("isDraft") or "dependabot" in author.lower() or p.get("baseRefName") != base:
        if p.get("isDraft"):
            flags.append("draft")
        if "dependabot" in author.lower():
            flags.append("dependabot")
        if p.get("baseRefName") != base:
            flags.append(f"base:{p.get('baseRefName')}")
        buckets["SKIP"].append((num, sha, flags, title))
        continue

    stacked = sorted({int(m) for m in stack_re.findall(f"{title}\n{body}") if int(m) != num and int(m) in open_nums})
    claimer = active_external_claim(p.get("comments")) or drainer_claims.get(num)
    if stacked or claimer:
        for s in stacked:
            flags.append(f"stacked:#{s}")
        if claimer:
            flags.append(f"claimed:{claimer}")
        buckets["DEFERRED"].append((num, sha, flags, title))
        continue

    mergeable = p.get("mergeable") or "UNKNOWN"
    if mergeable == "CONFLICTING":
        flags.append("conflict")
    elif mergeable != "MERGEABLE":
        flags.append(f"mergeable:{mergeable}")

    checks = p.get("statusCheckRollup") or []
    fails = []
    pend = 0
    for c in checks:
        if "status" in c:
            if c.get("status") != "COMPLETED":
                pend += 1
            else:
                concl = c.get("conclusion") or ""
                if concl in ("FAILURE", "ERROR", "TIMED_OUT", "ACTION_REQUIRED"):
                    fails.append(c.get("name") or "check")
        else:
            st = c.get("state") or ""
            if st in ("PENDING", "EXPECTED"):
                pend += 1
            elif st in ("FAILURE", "ERROR"):
                fails.append(c.get("context") or "status")

    if fails:
        flags.append(f"ci-fail:{','.join(fails[:2])}")
    elif pend > 0 or (kind == "server" and len(checks) == 0):
        flags.append("ci-pending")

    paths = [(f.get("path") or "") for f in (p.get("files") or [])]
    if kind == "server":
        if any(pt.endswith(".proto") or pt == "docs/proto-registry.md" for pt in paths):
            flags.append("proto")
        if any(pt.endswith("server_card_effects.cpp") for pt in paths):
            flags.append("core")
    elif kind == "web":
        if any("vendor/cockatrice" in pt or pt.endswith(".proto") or "websocket" in pt.lower() for pt in paths):
            flags.append("core")

    if p0_title_re.search(title) or p0_branch_re.search(head_ref):
        buckets["P0_GATE"].append((num, sha, flags, title))
        continue

    needs_local = (
        mergeable == "CONFLICTING"
        or bool(fails)
    )

    if needs_local:
        buckets["NEEDS_LOCAL"].append((num, sha, flags, title))
    elif pend > 0 or (kind == "server" and len(checks) == 0) or mergeable != "MERGEABLE":
        buckets["CI_PENDING"].append((num, sha, flags, title))
    else:
        buckets["FAST_TRACK_GREEN"].append((num, sha, flags, title))

print(f"=== PR PREFLIGHT: {repo} (base: {base}) ===")
if newest_pending_sha is not None:
    if last_completed_tag:
        lc_str = f"{last_completed_tag} ({last_completed_sha})" if last_completed_sha else last_completed_tag
    else:
        lc_str = "UNKNOWN"
    print(f"HEAD_CI: PENDING ({newest_pending_sha}) [last_completed: {lc_str}]")
elif p0_gate_active:
    print(f"HEAD_CI: {last_completed_detail} ({last_completed_sha}) -- P0 GATE ACTIVE")
elif last_completed_tag == "GREEN":
    print(f"HEAD_CI: GREEN ({last_completed_sha})")
else:
    print("HEAD_CI: UNKNOWN")

counts = " ".join(f"{k}={len(v)}" for k, v in buckets.items())
print(f"COUNTS: {counts}")

if p0_gate_active:
    print("ACTION: HEAD is RED -- process ONLY P0_GATE PRs first; hold all other buckets.")

for name in ("P0_GATE", "FAST_TRACK_GREEN", "CI_PENDING", "NEEDS_LOCAL", "DEFERRED", "SKIP"):
    items = buckets[name]
    if not items:
        continue
    print(f"\n[{name}] ({len(items)})")
    for num, sha, flags, title in items:
        fstr = f"[{','.join(flags)}] " if flags else ""
        print(f"  #{num} {sha} {fstr}{title[:65]}")
PYEOF
