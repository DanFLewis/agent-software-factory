# Architecture: Software Factory Pipeline

This document details how the 19 scripts in [`scripts/`](../scripts) compose into a bounded, parallelizable software factory without requiring a heavy orchestration framework.

---

## 1. Work Decomposition & Ownership Gating

Parallel coding agents fail fastest when two workers touch the same non-trivial source file. Instead of letting agents discover merge conflicts at PR time, ownership is enforced **before** a worktree is created:

1. **Plan & Blocker Ranking:** Work is broken into bounded slices in a shared wave plan (see [`scripts/plan.sh`](../scripts/plan.sh) for section-level reads that avoid pulling a 500-line markdown file into context).
2. **Live PR + Claim Lock Check ([`scripts/owned.sh`](../scripts/owned.sh)):**
   - Queries `gh pr list --state open --json number,headRefName,files` for every file touched by currently open PRs.
   - Scans `$FACTORY_STATE_DIR/claims/*.json` for in-flight slices that have not opened a PR yet (expiring stale claims after 180 minutes if `.slice-active` is gone).
   - **Hot additive exception:** Files that only accept append-only registrations (e.g., `script_support.cpp`, `test-list.cmake`, `docs/proto-registry.md`) are ignored under `--blocking` so they never serialize unrelated slices.
   - If `owned.sh --blocking` returns any owner, [`pack-slice.py`](../scripts/pack-slice.py) exits with code `3` (`BLOCKED_OWNERSHIP`) at **zero LLM tokens**.

---

## 2. Zero-LLM Context Packing (`<= 10 KB`)

Reading a 100–300 KB `.cpp` file repeatedly across 50+ turns dominates token cost. Two zero-LLM Python tools replace exploratory `grep`/whole-file reads:

1. **C++ Seam Map ([`scripts/gen-seam-map.py`](../scripts/gen-seam-map.py)):**
   - Reads directly from a git ref (`git ls-tree` + `git show`, no checkout required).
   - Indexes the largest files and key subsystems with regex-extracted function/class/switch-case line numbers, capped strictly under `4,599` bytes.
2. **Per-Slice Context Pack ([`scripts/pack-slice.py`](../scripts/pack-slice.py)):**
   - Extracts candidate files, blocker keys, and card/fixture names from the wave plan row or `--spec`.
   - Streams matching entries from the full blocker dump, extracts up to 25 top-level symbol/line-number landmarks per target file, and fetches minimal fixture snippets.
   - Dynamically steps down landmark/fixture caps across 5 tiers until the generated `.slice-pack.md` fits strictly under `10,240` bytes (`10 KB`).
   - Optionally runs `--prepare-worktree`, chaining `owned.sh --blocking` -> `recycle-worktree.sh` -> writing `.state/claims/<slug>.json` in one deterministic pre-flight step.

---

## 3. OS-Level Resource Admission Control & Worktree Pooling

### The Commit-Charge Guard ([`scripts/build-slot.sh`](../scripts/build-slot.sh))
On Windows, MSVC (`cl.exe`) fails with `C1060: compiler is out of heap space` when total OS **virtual commit charge** saturates—even when physical RAM and CPU cores still show headroom. Worse, `/proc/meminfo` under Git Bash overstates available commit space via `SwapFree`.

`build-slot.sh` solves this with four layered checks inside a `mkdir`-locked admission loop:
1. **Dead-PID slot reaping:** Stale slot directories whose owning PID is no longer alive (`kill -0`) are reclaimed automatically.
2. **Cross-pool awareness:** Counts active slots in both `build-slots` and `web-slots` so C++ builds and Playwright/Vitest runs do not starve each other.
3. **90-second ramp reservation (`recent_reserved_mb`):** A newly launched `-j 4` Ninja build consumes very little commit during its first 10 seconds, then spikes to `2–3 GB` per `cl.exe` process. Each admitted build reserves `jobs * PER_JOB_GB` for `RAMP_SECS` (`90s`) so another worker launched 5 seconds later cannot slip past the memory check.
4. **Disk guard & shared `ccache`:** Refuses admission below `MIN_FREE_DISK_GB` (`40 GB`), exports shared `CCACHE_*` settings with `CCACHE_BASEDIR` mapped to the worktree root (enabling cross-worktree cache hits), and defaults slice configures to `COCKATRICE_DEBUG_INFO_LEVEL=0` unless `SLICE_DEBUG_INFO=1`.

[`scripts/web-slot.sh`](../scripts/web-slot.sh) mirrors the same semaphore + Windows commit-charge + disk-guard pattern for frontend test/E2E runs while exporting `WEB_MAX_WORKERS` / `VITEST_MAX_WORKERS` to cap worker fan-out.

### Incremental Worktree Recycling ([`scripts/recycle-worktree.sh`](../scripts/recycle-worktree.sh))
Cold CMake + C++ builds destroy cycle time. Because CMake embeds absolute worktree paths in `build/build.ninja`, worktrees cannot simply be renamed—instead, finished worktrees are reused **in place**:
- [`scripts/release-worktree.sh`](../scripts/release-worktree.sh) marks reviewed worktrees with `.prwatch-released` up to `KEEP` idle builds (deleting surplus worktrees immediately).
- [`scripts/recycle-worktree.sh`](../scripts/recycle-worktree.sh) picks the most recently built eligible tree (preferring `DEBUG_INFO_LEVEL=0` builds), switches it to a fresh branch from the updated base, cleans untracked files while preserving `/build/`, and marks `.slice-active`.
- [`scripts/clean-builds.sh`](../scripts/clean-builds.sh) and [`scripts/prune-worktrees.sh`](../scripts/prune-worktrees.sh) provide disk-reclaim backstops without ever deleting active or protected trees.

---

## 4. Context-Hygiene Wrappers & Pre-PR Verification

- **[`scripts/quiet-build.sh`](../scripts/quiet-build.sh):** Wraps `vcvars64.bat`, Qt/vcpkg paths, CMake configure detection, and `build-slot.sh`. Writes full build output to `<wt>/build/.last-build.log` and prints either `OK (12s): <targets>` or the first 40 matching compiler/linker errors.
- **[`scripts/quiet-test.sh`](../scripts/quiet-test.sh):** Runs test executables, saves the complete log to `<wt>/build/.last-test-<target>.log` *before* running `awk`/`grep` (avoiding `SIGPIPE` broken-pipe truncation on large coverage runs), rejects silent `0 tests from 0 test suites` passes, and prints only a compact pass/fail summary.
- **[`scripts/pre-pr.sh`](../scripts/pre-pr.sh):** Mandatory local gate before `git push` and `gh pr create`:
  1. Fails on uncommitted tracked edits.
  2. Fetches base and merges it (unless `--stacked`), rebuilding and retesting if the merge advances HEAD.
  3. Runs `clang-format 18` via `git-clang-format` and commits formatting fixes automatically.
  4. Hard-fails on accidental `docs/forge-coverage.md` edits, CR-byte increases (CRLF leakage), forbidden commit-message attribution trailers, or protobuf number collisions (`check_proto_numbers.cmake`).
- **[`scripts/finish-slice.sh`](../scripts/finish-slice.sh):** Collapses post-PR verification (CR check, attribution check, format check, `.slice-active` + claim JSON cleanup, PR body `Still manual` check, and optional `plan-log.sh` append) into one shell call.

---

## 5. Pull-Based Zero-LLM PR Triage & Merge

Instead of running an always-on review agent that wakes repeatedly on pending CI, PR draining is **pull-based** and front-loaded with deterministic checks:

1. **[`scripts/pr-preflight.sh`](../scripts/pr-preflight.sh):** Fetches base CI status and up to 50 open PRs in two `gh` calls, then classifies every PR into 6 buckets:
   - `P0_GATE` — CI fixes when default-branch CI is red (`HEAD_CI: RED` blocks all other buckets).
   - `FAST_TRACK_GREEN` — Clean `MERGEABLE` + passing CI + no conflicts/deferrals.
   - `CI_PENDING` — Checks still running (skipped without spending tokens).
   - `NEEDS_LOCAL` — Conflicting or failing CI.
   - `DEFERRED` — Stacked on an open PR (`stacked:#N`) or actively claimed (`claims/drainer-*.json` or PR comment claim).
   - `SKIP` — Drafts, bots (`dependabot`), or non-default target branches.
2. **[`scripts/pr-audit-diff.py`](../scripts/pr-audit-diff.py):** Audits a batch of PRs with zero cloud LLM tokens:
   - Runs `git merge-tree --write-tree` against the local base ref to verify a clean merge even before GitHub updates `mergeable`.
   - Computes pairwise file and line-hunk overlaps across the candidate batch so the drainer knows which PRs will conflict after the first merges.
   - Scans diffs for common failure patterns (hardcoded card-name branches, missing state-sync/undo hooks, attribution trailers) and optionally invokes a local Ollama reviewer (`--local-llm`).

---

## 6. Concurrency-Safe Wiki Coordination & Watchdog

- **[`scripts/plan-log.sh`](../scripts/plan-log.sh) & [`scripts/manual-gap.sh`](../scripts/manual-gap.sh):** Multiple parallel sessions append log entries and manual-gap rows to a shared GitHub Wiki repo. Both scripts guard edits with an atomic `mkdir` lock (auto-reclaiming stale locks older than 2 minutes via PID check) and a 3-attempt `git pull --rebase` + `git push` retry loop.
- **[`scripts/loop-watchdog.ps1`](../scripts/loop-watchdog.ps1):** Runs out-of-band (zero LLM cost) to compare timestamps across wiki edits, held build/web slots, and recent PRs. Emits a Windows toast alert (rate-limited to once per 60 minutes) if the loop goes idle for 30+ minutes or a slot remains held for 60+ minutes without progress.
