# Orchestrator Quota & Routing Policy

Rules for pacing parallel autonomous coding slices without exhausting rolling or weekly LLM quotas.

## 1. Rolling & Weekly Admission Control
1. Check quota before every worker launch. Launch only if:
   `window_pct + per_slice_burn * (in_flight + 1) <= 85`
   (calibrated around `per_slice_burn = 2.5%` of a 5-hour rolling window). If `window_pct >= 60`, release the dispatch lock and wait until window reset.
2. Track cumulative weekly utilization against a linear daily pacing curve. If above the pacing ceiling for the current timestamp, launch nothing until utilization drops back under the curve.
3. Cap concurrent in-flight workers at **6** (start at **3-4** until per-slice cost is verified, then scale to 5-6). P0 CI-fix slices count toward the cap and launch first; wait if default-branch CI is still pending on a recent P0 merge.
4. Cap launches per rolling window (e.g., max 20 launches per 5-hour window) and avoid stacked PRs unless explicitly required.

## 2. Session Lifecycle & Context Caps
1. **Fresh-session hourly orchestrator:** run the dispatcher on a scheduled hourly cadence rather than an unbounded self-chaining loop. Read/write externalized state (`orchestrator-state.md`) and exit before `~45k-50k` context or 50 minutes elapsed. Reserve high-tier reasoning models strictly for periodic planning/design reviews.
2. **Pre-pack before spawning:** prepare candidate slices (`<= 4` non-test files/slice, single subsystem) via `scripts/pack-slice.py --prepare-worktree` before launching a worker; an `exit 3` (`BLOCKED_OWNERSHIP`) skips the candidate at zero LLM tokens.
3. **Hard worker caps:** pin code-gen workers to standard 200k context (never auto-escalate to 1M-context tiers), cap at `maxTurns: 60` (stop scope at 40, open PR by 50 with `## Next`), and keep per-turn context `< 80k` using `.slice-pack.md`, `seam-map.md`, and `quiet-build.sh` / `quiet-test.sh` / `pre-pr.sh`.
4. **Compact dispatch bookkeeping:** handle worker completions in `<= 4` turns per batch via `scripts/finish-slice.sh --log`, and read shared plans strictly via `scripts/plan.sh` section queries.

## 3. Four-Tier Work Routing
- **Tier 0 — Zero-LLM scripts:** file-ownership checks (`owned.sh`), context packing (`pack-slice.py`), seam maps (`gen-seam-map.py`), PR classification (`pr-preflight.sh`), `git merge-tree` diff audits (`pr-audit-diff.py`), and coverage dumps.
- **Tier 1 — Local LLM (Ollama, optional):** semantic pre-screens on small diffs or terse implementation hints when C++/web build slots are idle.
- **Tier 2 — Standard code-gen model (200k):** bounded feature, bugfix, and P0 CI slices.
- **Tier 3 — Fast triage model:** pull-based batch PR draining (`4-8` settled PRs per run) paired with `pr-preflight.sh` and `pr-audit-diff.py`; route non-trivial code failures back to the Tier 2 backlog rather than escalating models mid-drain.
