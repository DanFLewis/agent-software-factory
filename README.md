# Agent Software Factory

A battle-tested reference implementation of a multi-agent software factory extracted from shipping **540+ merged PRs** across [`DanFLewis/cockatrice-commander`](https://github.com/DanFLewis/cockatrice-commander) (a C++20 MTG rules engine) and [`DanFLewis/webatrice`](https://github.com/DanFLewis/webatrice) (a TypeScript/React client), reaching **60.2% full card automation** (`21,365 / 35,471` faces) with green CI.

Most agent coding setups fail past 3–4 concurrent workers for systems reasons, not prompting reasons: compiler OOMs, context-window quadratic burn, merge-conflict storms, and noisy test logs truncating real failures. This repository contains the **19 non-LLM systems guardrails** and **telemetry-driven operating rules** built to solve those bottlenecks.

> **Note:** This is an extracted reference implementation from a real C++/TypeScript monorepo-adjacent workflow, parameterized via environment variables so you can inspect and adapt the patterns rather than a generic drop-in framework.

---

## Architecture

```mermaid
flowchart LR
  Plan["Wave & Subsystem Plans<br/>(Wiki / plan.sh)"] --> Pack["Zero-LLM Slice Packer<br/>(pack-slice.py <= 10 KB)"]
  Seam["C++ Seam Map<br/>(gen-seam-map.py < 4.5 KB)"] --> Pack
  Pack --> Own["Ownership & Claim Gate<br/>(owned.sh)"]
  Own --> Pool["Worktree Pool<br/>(recycle-worktree.sh)"]
  Pool --> Worker["Bounded Worker Agent<br/>(<= 60 turns, < 80k ctx)"]
  Worker --> Build["Slot & Commit Guard<br/>(build-slot.sh / quiet-build.sh)"]
  Build --> Test["Log-First Test Runner<br/>(quiet-test.sh)"]
  Test --> Gate["Pre-PR Verification Gate<br/>(pre-pr.sh / finish-slice.sh)"]
  Gate --> Preflight["6-Bucket PR Preflight<br/>(pr-preflight.sh)"]
  Preflight --> Audit["Zero-LLM Diff & Merge-Tree Audit<br/>(pr-audit-diff.py)"]
  Audit --> Merge["Squash Merge + Release Pool<br/>(release-worktree.sh)"]
  Merge --> Log["Lock + Rebase Wiki Log<br/>(plan-log.sh / manual-gap.sh)"]
  Log -. "Idle / Hung Slot Alert" .-> Watch["Deadman Watchdog<br/>(loop-watchdog.ps1)"]
```

---

## Key Engineering Results & Guardrails

An empirical audit of **542 worker subagents (28,471 LLM requests, 2.34B cache tokens)** showed that `requests × context` creates quadratic token burn and OS-level contention dominates throughput. Every major script in `scripts/` targets a specific observed failure mode:

| Failure Mode | Observed Impact | Mechanism in This Repo |
|---|---|---|
| **MSVC `C1060` OOMs under parallel builds** | Naive core-count locks let 4+ `cl.exe` trees exhaust Windows commit charge before processes ramped | [`build-slot.sh`](scripts/build-slot.sh) & [`web-slot.sh`](scripts/web-slot.sh): slot semaphore + OS commit-charge check with a 90s ramp reservation (`PER_JOB_GB * jobs`) + disk guard |
| **Quadratic context & orchestrator bloat** | Persistent orchestrator hit 135k–153k/req (`27%` of total burn); `14%` of workers running 80–173 turns consumed `29%` of worker spend | [`pack-slice.py`](scripts/pack-slice.py) (`<= 10 KB` packs), [`gen-seam-map.py`](scripts/gen-seam-map.py) (`< 4.5 KB` anchors), [`plan.sh`](scripts/plan.sh), + hard 60-turn cap & hourly fresh-session dispatch |
| **Collision & rebase storms across parallel PRs** | Concurrent slices edited the same hot `.cpp` files or collided on protobuf IDs after clean `merge=union` rebases | [`owned.sh`](scripts/owned.sh) (live PR files + claim registry), [`pre-pr.sh`](scripts/pre-pr.sh) (`check_proto_numbers.cmake`, CR-byte & attribution gates) |
| **Noisy logs & broken-pipe truncation** | Piping huge test outputs into `head`/`grep` killed runs; compiler noise flooded agent windows | [`quiet-build.sh`](scripts/quiet-build.sh) & [`quiet-test.sh`](scripts/quiet-test.sh) (save full `.last-*.log` first, emit compact failure summaries) |
| **Persistent PR-watch polling burn** | Always-on review agents burned quota checking pending CI and rebasing already-green PRs | [`pr-preflight.sh`](scripts/pr-preflight.sh) (6-bucket classifier) + [`pr-audit-diff.py`](scripts/pr-audit-diff.py) (`git merge-tree` conflict sim + static checks) |
| **Lost commits on shared markdown plans** | Parallel agents pushing to the coordination wiki hit non-fast-forward conflicts | [`plan-log.sh`](scripts/plan-log.sh) & [`manual-gap.sh`](scripts/manual-gap.sh) (stale-PID lock dir + `git pull --rebase` retry loop) |

---

## Repository Map

### `scripts/` — Core Automation & Guardrails (19 tools)

**Context & Planning**
- [`scripts/pack-slice.py`](scripts/pack-slice.py) — Builds a `<= 10 KB` self-contained `.slice-pack.md` per task (target file landmarks, blocker excerpts, seam anchors, sample fixtures) and rejects file-ownership collisions at **0 LLM tokens** (`exit 3`).
- [`scripts/gen-seam-map.py`](scripts/gen-seam-map.py) — Extracts a `< 4.5 KB` C++ function/type landmark index directly from a git ref so workers use ranged reads instead of loading 200 KB files.
- [`scripts/plan.sh`](scripts/plan.sh) — Reads `toc`, `section`, `issues`, `log`, or `claims` from a large shared `Plan.md` without pulling the full file into context.

**Build Throttling & Worktree Pooling**
- [`scripts/build-slot.sh`](scripts/build-slot.sh) — Weighted slot semaphore + Windows commit-charge ramp guard + disk-free guard + shared `ccache` wiring (`COCKATRICE_DEBUG_INFO_LEVEL=0` for slice builds).
- [`scripts/web-slot.sh`](scripts/web-slot.sh) — Companion slot/memory/worker-cap throttle for TypeScript/Vitest/Playwright runs.
- [`scripts/quiet-build.sh`](scripts/quiet-build.sh) — Single-call MSVC/CMake/Ninja wrapper routed through `build-slot.sh`; saves full logs to `.last-build.log` and prints compact errors only.
- [`scripts/quiet-test.sh`](scripts/quiet-test.sh) — Runs compiled test binaries with full `.last-test-<target>.log` capture before filtering (prevents `SIGPIPE` truncation and catches silent 0-test runs).
- [`scripts/recycle-worktree.sh`](scripts/recycle-worktree.sh) — Reuses clean, merged git worktrees that already have `build/build.ninja` so new branches get incremental builds instead of cold compiles.
- [`scripts/release-worktree.sh`](scripts/release-worktree.sh) — Marks reviewed worktrees back into the idle recycle pool (or deletes them once `KEEP` idle builds exist).
- [`scripts/clean-builds.sh`](scripts/clean-builds.sh) — Removes `build*/` directories from older merged/closed worktrees while preserving the `KEEP` most recent ones.
- [`scripts/prune-worktrees.sh`](scripts/prune-worktrees.sh) — Backstop worktree garbage collector respecting active build slots, recent mtimes, and `.prwatch-released` markers.

**Ownership & Shared Coordination**
- [`scripts/owned.sh`](scripts/owned.sh) — Queries open GitHub PRs + active `.state/claims/*.json` locks to block conflicting parallel edits while ignoring designated hot-additive files.
- [`scripts/plan-log.sh`](scripts/plan-log.sh) — Prepends newest-first log entries to a shared GitHub Wiki `Plan.md` using a PID-tracked lock directory and rebase-retry loop.
- [`scripts/manual-gap.sh`](scripts/manual-gap.sh) — Maintains a structured `Still-Manual.md` ledger for runtime edge cases that static coverage metrics count as "automated."

**Pre-PR Gate, PR Triage & Operations**
- [`scripts/pre-pr.sh`](scripts/pre-pr.sh) — Worker pre-push gate: clean-tree check, optional base merge + retest, `clang-format 18`, CR-byte regression guard, commit-trailer check, and proto-number validation.
- [`scripts/finish-slice.sh`](scripts/finish-slice.sh) — Post-PR orchestrator checklist in one call (CR/attribution/format check, claim release, PR body validation, optional `plan-log.sh` entry).
- [`scripts/pr-preflight.sh`](scripts/pr-preflight.sh) — Zero-token PR batch classifier sorting open PRs into `P0_GATE`, `FAST_TRACK_GREEN`, `CI_PENDING`, `NEEDS_LOCAL`, `DEFERRED`, and `SKIP`.
- [`scripts/pr-audit-diff.py`](scripts/pr-audit-diff.py) — Zero-cloud-token PR auditor running `git merge-tree` against base + pairwise hunk-overlap checks + heuristic diff/CI checks (with optional local Ollama review).
- [`scripts/loop-watchdog.ps1`](scripts/loop-watchdog.ps1) — Deadman monitor alerting via Windows toast notification when plan-log/slot/PR activity stalls or a build slot stays held past threshold.

### `docs/` — Deep-Dive Case Study
- [`docs/architecture.md`](docs/architecture.md) — Stage-by-stage walkthrough of the factory pipeline and design trade-offs.
- [`docs/token-economics.md`](docs/token-economics.md) — Empirical telemetry from 542 agents (`2.34B` cache tokens), quota admission math, and multi-tier model routing.
- [`docs/lessons-learned.md`](docs/lessons-learned.md) — 8 concrete production failure modes and how each guardrail emerged.

### `examples/` — Generalized Agent Playbooks
- [`examples/slice-brief.md`](examples/slice-brief.md) — Compact `< 3.5 KB` worker contract.
- [`examples/budget-rules.md`](examples/budget-rules.md) — Quota pacing, concurrency caps, and 4-tier routing policy.
- [`examples/pr-triage-playbook.md`](examples/pr-triage-playbook.md) — Pull-based PR drainer workflow.

---

## Adapting to Your Environment

1. Copy [`.env.example`](.env.example) to `.env` (or export the variables in your shell):
   ```bash
   cp .env.example .env
   ```
2. Set `REPO_DIR`, `WIKI_DIR`, `GITHUB_REPO`, `BASE_REMOTE`, `BASE_BRANCH`, and `FACTORY_STATE_DIR` (defaults to `.state/` inside this repo).
3. Test the zero-LLM tools first on a target git checkout:
   ```bash
   bash scripts/owned.sh --help
   python scripts/gen-seam-map.py --help
   bash scripts/pr-preflight.sh --help
   ```

## License

[MIT](LICENSE)
