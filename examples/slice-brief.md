# Worker Slice Brief Template (< 3.5 KB)

Repo: `<owner>/<repo>` (default branch `<base_branch>`, remote `<base_remote>`; never edit the primary checkout directly).
Spec: read `.slice-pack.md` inside your worktree (or a single section of your wave plan via `scripts/plan.sh`). Never read large backlog dumps whole.

## 1. Setup & Ownership (1-3 turns with `.slice-pack.md`)
- **Pre-packed:** read `.slice-pack.md` and `cd <worktree>` directly (`owned.sh --claim` is already recorded).
- **Manual setup:** run `bash scripts/owned.sh --blocking <files...>` (`0` owners -> proceed; `1+` -> STOP and report; do not stack unless explicitly instructed), then `bash scripts/recycle-worktree.sh <slug>` and `bash scripts/owned.sh --blocking --claim <slug> <wt> <files...>`.
- Read `.state/seam-map.md` (`< 4.5 KB`) for function/line landmarks; use ranged reads instead of loading 100-300 KB source files whole.

## 2. Quiet Builds & Tests
- **Build:** `bash scripts/quiet-build.sh [--light|--heavy] <wt> <targets...>` (uses `build-slot.sh`, shared `ccache`, and debug-level-0; full output saved to `.last-build.log`).
- **Test:** `bash scripts/quiet-test.sh [--reason <regex>] <wt> <targets...>` (saves full log before filtering; never combine `--gtest_filter` with multiple targets).
- **Coverage:** run the coverage test suite **once** post-edit against the baseline doc; include the delta in the PR body and revert any accidental changes to generated coverage docs.
- **Protocol checks:** reserve IDs in the shared registry before editing `.proto` files and run the protocol uniqueness check before pushing.
- **Freeze mega-tests:** never append to monolithic legacy test files; create focused `<topic>_test.cpp` files registered in an additive test list.

## 3. Implementation & Pre-PR Gate
- Implement generic, data-driven handlers rather than per-item special cases.
- Keep core/hot files minimal; put new logic in dedicated modules/handlers.
- Preserve fallback/manual behavior so automation assists rather than blocks.
- For new state fields, document lifecycle invariants in the PR body: cleared on reset/zone-change? serialized on reconnect? reverted on undo?
- Log any remaining manual edge cases via `bash scripts/manual-gap.sh "<Area>" "<what>" "<~count>" "<slug>"` (`--done` when closed) and include a `## Still manual` section in the PR body.
- **Pre-PR Gate:** commit cleanly (no attribution trailers, no force-push), run `bash scripts/pre-pr.sh <wt> <test_targets...>`, then `git push -u <base_remote> HEAD` and open the PR.

## 4. Turn & Context Budget
- **Target 20-30 turns** (hard cap **60**): stop adding scope at turn **40**, run `pre-pr.sh` and open the PR by turn **50** with a `## Next` section for any leftovers.
- **Keep context `< 80k`:** batch reads, rely on `.slice-pack.md` + `seam-map.md` + ranged reads, never dump raw build/test logs into context.
- **Report (`<= 12` lines):** PR URL/#, tested `HEAD` SHA, worktree path, tests run, coverage delta, and `Next` items.
