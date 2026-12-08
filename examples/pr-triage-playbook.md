# Pull-Based PR Triage & Merge Playbook

A token-lean workflow for draining settled pull requests in batches without maintaining an always-on PR-watcher session.

## 1. Zero-Token Preflight (`pr-preflight.sh`)
Run once per batch before inspecting any PRs:
```bash
bash scripts/pr-preflight.sh --repo <owner/repo>
```
The preflight classifies open PRs into 6 buckets:
- `P0_GATE`: CI fixes when `HEAD_CI: RED`. **Hold all feature merges until P0 is green.**
- `FAST_TRACK_GREEN`: `MERGEABLE` + passing CI + no conflicts/deferrals.
- `CI_PENDING`: checks still running — **skip without spending tokens**.
- `NEEDS_LOCAL`: merge conflicts or CI failures requiring fixes.
- `DEFERRED`: stacked on another open PR or actively claimed.
- `SKIP`: drafts, dependency bots, or non-default base branches.

## 2. Zero-Token Diff & Conflict Audit (`pr-audit-diff.py`)
Run on the candidate `P0_GATE` / `FAST_TRACK_GREEN` / `NEEDS_LOCAL` batch (4-8 PRs):
```bash
python scripts/pr-audit-diff.py --repo <owner/repo> --ci-log <pr1> <pr2> ...
```
This computes:
- `git merge-tree --write-tree` against the local base branch (flags real conflicts before GitHub updates).
- Pairwise file and line-hunk overlap across the batch (identifies which PRs will conflict after an earlier merge).
- Static checks: hardcoded special-case branches, missing state-lifecycle/undo hooks, forbidden commit trailers, and `Still manual` body coverage.
- Compact CI error extraction (`--ci-log`) without downloading full logs into context.

## 3. Fast-Track vs. Local Verification
- **Fast-track green PRs:** if `mergeable == MERGEABLE`, `git merge-tree` is clean, CI is green on the head SHA, and no high-risk core/protocol files changed, skip local rebuilds and squash-merge directly with `--match-head-commit <sha>`.
- **High-risk or failing PRs:** check out locally, run targeted builds/tests via `quiet-build.sh` and `quiet-test.sh` (or the full fast suite when core engine, undo, protocol, or websocket files are touched, including `check_proto_numbers.cmake` whenever `.proto` or registry files change).
- **Out-of-budget failures:** if a failing PR requires non-trivial C++ rework, record a clear note and route it back to the code-gen queue instead of burning triage turns.

## 4. Merge Ordering & Cleanup
1. Serialize merges using squash commits (`gh pr merge <N> -R <repo> --squash --match-head-commit <sha>`).
2. Order: **P0 CI fixes first**, then base PRs before stacked PRs, then server PRs before dependent client/submodule PRs, and coverage-regeneration PRs last.
3. Release finished worktrees back to the incremental pool via `bash scripts/release-worktree.sh <worktree>`.
4. Never merge dependency bots or PRs targeting non-default branches automatically.
