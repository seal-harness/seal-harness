# Context compaction — Plan Review Gate, round 1

**Plan under review**: `docs/superpowers/plans/2026-12-22-context-compaction-plan.md` (rev 1)
**Design**: `docs/superpowers/specs/2026-12-22-context-compaction-design.md` (rev 5, design gate PASSED 5/5)
**Requirements baseline (frozen)**: `docs/superpowers/requirements/2026-12-21-harness-loop-hardening-requirements.md`
(behaviour 6, DoD 16–20) + `docs/superpowers/requirements/2026-12-22-context-compaction-requirements-amendments.md`
(A1, DoD 23–27)
**Date**: 2026-12-22.

## How this round was run

Three fresh adversarial reviewers (Feasibility, Completeness, Scope & Alignment),
in parallel, each seeing only the plan, the design and the frozen baseline.

| Reviewer | Verdict | Blocking findings |
|---|---|---|
| Feasibility | **FAIL** | 3 |
| Completeness | **FAIL** | 6 |
| Scope & Alignment | **FAIL** | 2 |

Every finding was verified against source before triage.

## Findings and triage

| # | Reviewer | Finding | Bucket | Action |
|---|---|---|---|---|
| 1 | Feasibility, Completeness | `modelContextWindow`'s `0` → 128 000 flips two live call sites no unit owns: `Core/TurnEngine.hs:1340` (`when (window > 0)` — the context-warning gate) and `test/Seal/Agent/LoopSpec.hs:3411` ("does not truncate for an unknown model (context window = 0)"), which asserts `length (crMessages firstReq) == 101`. WU-0 cannot be green as written. | **IN SCOPE** | WU-0's scope gains `TurnEngine.hs` (the now-vacuous gate) and the one `LoopSpec` test; the consequence for the context warning (unknown models now warn) is stated and asserted. |
| 2 | Feasibility | WU-8 put the `PreambleRow` in `rows.ts:processEntry`, which returns `Message[]` (`rows.ts:433`). `PreambleRow` rows are only built in `messages.ts` (`preambleRow :215`, `skillRow :228`, `toRow`). | **IN SCOPE** | WU-8 moved to `messages.ts` (`toRow` branch + `preambleRow`), `rows.ts` touched only to carry the compaction payload through `processEntry` as a message. |
| 3 | Feasibility | WU-0's `ContextBudgetSpec` asserts tail 2000 for llama3-8b; `min 20000 (8192 div 4)` = 2048. | **IN SCOPE** | Corrected to 2048. |
| 4 | Feasibility | Citation errors: `ContextWindowSpec.hs:44-47` (the `0` assertions are `:48`, `:51`); `Reconstruct.hs:362` (streaming arm is `:370`); `docs/plans/active-plan.md` (the file is `docs/context/active-plan.md`). | **IN SCOPE** | Corrected throughout. |
| 5 | Completeness | WU-4's `InjectionSpec` case says a line with the prefix but no closing marker classifies as *not* a checkpoint — which reads as `Nothing`, while the design says it stays `AuthorUser`; and `allInjections` (`InjectionSpec.hs:98`) must gain the constructor. | **IN SCOPE** | The test asserts `classifyInjected` is `Nothing` **and** `classifyMessage` returns `AuthorUser`; `allInjections` added to WU-4's scope. |
| 6 | Completeness | The `goSummary` contract (fresh accumulator per attempt; a watchdog kill is not retried while a transient `Left` is; which timeout) is named only in tests, not in an implementation step. | **IN SCOPE** | WU-5 spells out the per-attempt accumulator reset, the retry decision table, and that the watchdog config is `aeStreamTimeout`. |
| 7 | Completeness | Malformed / missing `EKCompaction` handling has no construction step and only a "no crash" row; `keptFrom > length prior` untested. | **IN SCOPE** | WU-4 gains `newestCheckpoint :: [EntryRecord] -> Int -> Maybe Checkpoint` as a pure function with its own RED tests (malformed meta, `keptFrom` out of range, an older-build entry with empty `erMeta`). |
| 8 | Completeness | WU-8 left the `what`-union exhaustiveness "to check" and ignored `turns.test.ts` / `render.test.ts` `PreambleRow` literals. | **IN SCOPE** | `what` stays optional, so the literals compile; WU-8 states that and names `render.ts:209` (the two identical arms) as the site to touch. |
| 9 | Completeness | Rollback asserts mixed-version reader safety without evidence. | **IN SCOPE** | Rollback re-worded: an older build already treats `EKCompaction` as an absolute-cursor entry with a `Null` payload (`Branch.hs:57-70`, `Reconstruct.hs:145`), so it degrades to today's invisible entry — and the `newestCheckpoint` test covers an empty-`erMeta` entry being ignored. |
| 10 | Scope & Alignment | WU-5 fails the turn as `ProviderFailed CauseProviderError` when the conversation cannot fit — contradicting the frozen constraint "A failure keeps its cause" and DoD 12's distinct cause. | **IN SCOPE, operator decision** | The operator chose: **add the too-large cause now**, and prefer a generic text-carrying failure over enumerating constructors. WU-0b adds one `FailureCause` constructor carrying a Seal-authored label (`CauseNamed Text`), the too-large constant, and its wire/renderer/health sites. |
| 11 | Scope & Alignment | WU-0 claimed DoD 10 (`max_tokens` in `config.toml`) but no unit adds the key; `Config/File.hs` is in no scope. | **IN SCOPE** | WU-0 stops claiming DoD 10: it takes the cap as an `Int` argument (today's `defaultMaxTokens`), and the config key stays behaviour 3's. |

## Counts

| Bucket | Count |
|---|---|
| IN SCOPE (plan corrected) | 11 |
| CONSTRAINT CORRECTION | 0 |
| PRE-EXISTING | 0 |
| NEW REQUIREMENT | 0 |

## Operator decisions taken this round

1. **The too-large failure cause lands now** (not deferred to behaviour 4).
2. **A generic text-carrying failure cause** is preferred over enumerating one
   constructor per condition: the new constructor is `CauseNamed Text` carrying
   a **Seal-authored** label (never a provider message — the closed-vocabulary
   leak defence at `TurnFailure.hs:12-31` is preserved because the text is one
   of a small set of harness constants).

## Rev 2 applied

- WU-0 scope gains `TurnEngine.hs` + the one `LoopSpec` test; the cap is an
  argument, not a config key; the tail figure corrected; citations fixed.
- **WU-0b** (new): `CauseNamed Text` + the too-large label, wire + renderers +
  health + frontend labels.
- WU-4 gains `newestCheckpoint` with its own RED tests; `allInjections` added.
- WU-5 spells out the `goSummary` contract (per-attempt accumulator, retry
  table, watchdog config).
- WU-8 moved to `messages.ts`; `what` stays optional; `render.ts:209` named.
- Rollback re-worded.
