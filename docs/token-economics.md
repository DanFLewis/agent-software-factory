# Token Economics & Empirical Telemetry

This analysis summarizes real quota telemetry collected across **542 worker subagents (28,471 LLM requests, 2.34 billion cache-read tokens)** while scaling parallel rules-engine development, and explains the concrete budget guardrails in [`examples/budget-rules.md`](../examples/budget-rules.md).

---

## 1. Where Token Spend Actually Went

Using normalized API-price weights (`cache_read x0.1`, `cache_write x1.25`, `output x5`, `high-tier model x1.67`), total session burn of **745 weighted units** broke down as follows:

| Role | Share of Spend | Weighted Units | Underlying Driver |
|---|---|---|---|
| **Standard code-gen workers (Sonnet)** | **53%** | 397 | 542 agents, 28,471 requests @ 82k avg context (`2.34B` cache tokens) |
| **Long-lived orchestrator (high-tier)** | **27%** | 200 | 6,179 requests @ ~135k avg context (`837M` cache tokens) |
| **High-tier worker subagents (Opus, 1M ctx)** | **17%** | 130 | 55 agents (`503M` cache); 30 runs exceeded 200k–334k context |
| **Architecture / external review** | **2%** | 16 | Periodic design reviews |

### Three Non-Obvious Findings

1. **The `requests × context` tail dominates worker cost:**
   - Median worker slice: **53 requests**, **115k peak context**, **4.1M cache tokens**.
   - However, **76 slices (14%)** ran **80–173 requests**, consuming **679M cache tokens (29% of all worker spend)**. Late turns sit at 150k–166k context, where every single tool call costs 3–4× an early turn.
   - Average worker slice cost grew **+40% over two days** (from 4.0M cache / 52 req to 5.7M cache / 68 req) as subsystems got denser—until context packing and turn caps reversed it.

2. **Persistent orchestrators tax every launch:**
   - Keeping one orchestrator session alive for hours pushed its context to **135k–153k** across **6,179 requests**—averaging **10 requests (1.4M cache, 0.33 units) just to launch and collect one subagent**, compared to **0.83 units** for an entire average worker slice.
   - Wake/notification turns—not background polling intervals—drove context growth.

3. **Accidental high-tier + 1M context escalations are catastrophic:**
   - A 6-hour burst of **30 high-tier 1M-context slices** (24 peaking between 200k and 334k) consumed **366M cache tokens (91 units, 3.0 units/slice)**—**3.3×** the per-slice cost of standard slices (`0.92` units) and **more total quota than 88 standard slices combined (81 units)**.

---

## 2. Mitigations & Estimated Impact

| Change | Implementation | Estimated Savings |
|---|---|---|
| **Fresh-session hourly orchestrator** | Hourly cron/schedule reading/writing `orchestrator-state.md`, exiting before ~45k–50k context | **~70%** of orchestrator cost (**~19% of total spend**) |
| **Run dispatch loop on standard tier** | Reserve high-tier model strictly for once-per-window planning/design, never dispatch | **~40%** of remaining orchestrator cost (**~3% of total**) |
| **Pin workers to standard 200k tier** | Explicit model pin on every subagent launch; stop and escalate rather than auto-upgrading | Eliminates 3.3× 1M-context spikes |
| **Hard 60-turn cap + single-focus slices** | Stop adding scope at turn 40, open PR with `## Next` by turn 50; 1 blocker group per slice | **15–25%** of worker cost (**8–13% of total**) |
| **Zero-LLM context packs (`<= 10 KB`)** | [`pack-slice.py`](../scripts/pack-slice.py) + [`gen-seam-map.py`](../scripts/gen-seam-map.py) (<4.5 KB) + ranged reads | Holding avg context 82k -> 60k saves **~29%** of worker cache burn |
| **Batch orchestrator bookkeeping** | [`finish-slice.sh`](../scripts/finish-slice.sh) collapses 5 checks + log append into 1 call (`<= 4` turns/batch) | **~60%** fewer orchestrator requests (**~5% of total**) |
| **Cap parallel in-flight slices at 6** | Down from ~16 concurrent slices (`~19%/h` window burn -> `~7%/h`) | Prevents 5-hour quota exhaustion & reduces file collisions |

---

## 3. Quota Admission & Pacing Math

From observed calibration (**519 slices = 50% weekly quota**, or **~10 slices per 1% weekly**; **~2.3% of a 5-hour rolling window per slice**):

- **Rolling 5-hour admission check** before every launch:
  $$\text{window\_pct} + 2.5 \times (\text{in\_flight} + 1) \le 85$$
  If `window_pct >= 60`, stop launching until the window resets.
- **Weekly linear pacing ceiling:** Track cumulative weekly `%` against linear daily checkpoints so high-throughput bursts cannot starve the rest of the week.
- **4-tier work routing:**
  1. **Zero-LLM scripts:** Ownership checks, context packing, seam maps, PR preflight, `git merge-tree` conflict checks, coverage regens (`0` cloud tokens).
  2. **Local LLM (Ollama):** Optional semantic diff pre-screens or terse implementation hints when build slots are idle.
  3. **Standard code-gen tier (200k):** Bounded C++/TypeScript implementation slices (`<= 60` turns).
  4. **Fast triage tier:** Pull-based batch PR draining (`4–8` settled PRs per run) using `pr-preflight.sh` + `pr-audit-diff.py`, routing non-trivial failures back to the code-gen queue rather than escalating models.
