# Production Lessons Learned

Eight failure modes encountered while scaling parallel coding agents from 2 concurrent threads to 540+ merged PRs—and the concrete fixes that eliminated them.

---

## 1. Naive Core-Count Semaphores Don't Stop MSVC `C1060` OOMs
- **Problem:** Limiting builds to `N` slots based on CPU cores still triggered `C1060: compiler is out of heap space` when 3–4 C++ worktrees started configuring or linking large translation units within seconds of each other.
- **Root Cause:** On Windows, MSVC fails on **OS virtual commit charge**, not physical RAM—and `/proc/meminfo` under Git Bash reports `MemFree + SwapFree`, overstating real available commit by ~25 GB. Worse, newly started Ninja builds use minimal memory for the first ~30–60 seconds before ramping up.
- **Solution:** [`scripts/build-slot.sh`](../scripts/build-slot.sh) queries `Win32_OperatingSystem` (`FreeVirtualMemory` / `FreePhysicalMemory`) directly via PowerShell and subtracts a `90s` ramp reservation (`jobs * PER_JOB_GB`) for every recently admitted slot before allowing another build to start.

## 2. Piping Large Test Runners Causes Silent Broken-Pipe Truncation
- **Problem:** Running `forge_coverage_test | head -n 40` or `| grep ...` caused intermittent failures and cut off summary lines when the pipe closed early.
- **Root Cause:** Downstream filters exit as soon as their line limit or match completes, sending `SIGPIPE` to the test binary before it flushes its final coverage summary or failure tail.
- **Solution:** [`scripts/quiet-test.sh`](../scripts/quiet-test.sh) always redirects the entire binary output to `<wt>/build/.last-test-<target>.log` first, checks for silent `Running 0 tests from 0 test suites` false passes, and only then runs `awk`/`grep` over the saved log file.

## 3. Mega-Test Files Quietly Bleed Context Across Every Worker
- **Problem:** Two monolithic test files (`card_effects_test.cpp` at 316 KB and `card_script_test.cpp` at 132 KB) kept growing with every slice, forcing each new worker to load or search massive files and causing constant merge conflicts.
- **Root Cause:** Agents naturally append new test cases to the nearest existing test file unless explicitly constrained.
- **Solution:** Froze both mega-tests in the worker brief and enforced focused per-topic test files (`tests/movecard_tests/<topic>_test.cpp`) registered in an additive `test-list.cmake` that [`scripts/owned.sh`](../scripts/owned.sh) marks as non-blocking.

## 4. `merge=union` Rebases Silently Allow Duplicate Protobuf IDs
- **Problem:** Parallel branches reserving new protobuf extension numbers merged cleanly in Git (`merge=union` on `docs/proto-registry.md`), only to fail downstream protocol checks or collide at runtime.
- **Root Cause:** A textually clean union merge doesn't validate numeric uniqueness across `.proto` files.
- **Solution:** Reserved protocol numbers ahead of time in `proto-numbers.md` and made `check_proto_numbers.cmake` a hard-fail gate in [`scripts/pre-pr.sh`](../scripts/pre-pr.sh) whenever any `.proto` or `docs/proto-registry.md` file changes.

## 5. Always-On PR Watchers Burn Quota Polling Pending CI
- **Problem:** A persistent `PR-WATCH` agent kept waking up on notifications, re-checking PRs whose CI hadn't finished, and needlessly rebasing already-mergeable green PRs.
- **Root Cause:** Event-driven polling keeps a high-context session alive while waiting on slow external CI runs.
- **Solution:** Replaced persistent watchers with a pull-based batch flow: [`scripts/pr-preflight.sh`](../scripts/pr-preflight.sh) buckets open PRs at 0 tokens (skipping `CI_PENDING` entirely), and [`scripts/pr-audit-diff.py`](../scripts/pr-audit-diff.py) simulates `git merge-tree` locally so clean green PRs squash-merge immediately without local rebuilds.

## 6. Concurrent Wiki Edits Drop Commits Without a Lock + Rebase Loop
- **Problem:** Multiple workers appending status lines to the shared GitHub Wiki `Plan.md` hit non-fast-forward push rejections and left dirty working trees.
- **Root Cause:** Standard `git commit && git push` isn't atomic across independent agent processes sharing one local wiki clone.
- **Solution:** [`scripts/plan-log.sh`](../scripts/plan-log.sh) and [`scripts/manual-gap.sh`](../scripts/manual-gap.sh) serialize access via an atomic `mkdir` lock directory (with PID tracking and 2-minute stale-lock reclamation) plus a 3-attempt `git pull --rebase` retry loop.

## 7. Unattended Self-Chaining Loops Drift and Snowball Context
- **Problem:** An orchestrator that endlessly rescheduled itself accumulated 150k+ tokens of stale turn history and burned ~0.33 units per launch just re-reading its own past messages.
- **Root Cause:** Long-running agent sessions pay quadratic cache-read costs on accumulated conversation state.
- **Solution:** Replaced self-chaining with an external hourly schedule that reads/writes a compact `orchestrator-state.md` file and exits cleanly before ~45k–50k context.

## 8. Static Coverage Metrics Hide Runtime "Manual" Gaps
- **Problem:** Parser/coverage tests marked thousands of cards as "automated" as soon as their keyword parser existed, even when runtime trigger/cost/UI edge cases still forced players to resolve effects manually.
- **Root Cause:** Static feature recognition is necessary but not sufficient for end-to-end playability.
- **Solution:** Added [`scripts/manual-gap.sh`](../scripts/manual-gap.sh) and a shared `Still-Manual.md` ledger so every slice records what remained manual at PR time (`--done` when closed), feeding a high-ROI backlog of silent runtime fixes.
