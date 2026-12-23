# Context compaction — Plan Review Gate, round 3 (final iteration)

**Plan under review**: `docs/superpowers/plans/2026-12-22-context-compaction-plan.md` (rev 3)
**Design**: `docs/superpowers/specs/2026-12-22-context-compaction-design.md` (rev 5, design gate PASSED 5/5)
**Requirements baseline (frozen)**: behaviour 6 (DoD 16–20) + amendment A1 (DoD 23–27)
**Date**: 2026-12-22.

## How this round was run

Three fresh adversarial reviewers on rev 3 — the third and final permitted
iteration.

| Reviewer | Verdict | Blocking findings |
|---|---|---|
| Scope & Alignment | **PASS** | 0 (3 warnings) |
| Feasibility | **FAIL** | 1 |
| Completeness | **FAIL** | 4 |

Every finding was verified against source before triage.

## Findings and triage — round 3

| # | Reviewer | Finding | Bucket | Action |
|---|---|---|---|---|
| 1 | Feasibility | WU-0b's `CauseNamed` re-exports through `Seal.Core.TurnEngine` (`TurnEngine.hs:147` exports `FailureCause (..)`), which WU-0 owns — so WU-0b cannot be green in its declared scope. Confirmed. | **IN SCOPE** | WU-0b's scope gains `Core/TurnEngine.hs` (the re-export line — no edit, re-verified only), and the scope row says so. |
| 2 | Completeness | Rung 3's budget drops the system+tools term: today `needsTruncation` compares `estimate(system+msgs+tools)` against `window − cap`, and the messages budget is `window − cap − estimate(system, [], tools)` (`Loop.hs:405-413`). `cbInputBudget` subtracts neither, and no RED asserts the **full** request estimate ≤ `cbInputBudget`. | **IN SCOPE** | WU-5 states: `overhead = estimateTokenCount imageCost (aeSystem env) [] tools`; `msgBudget = max 1 (cbInputBudget - overhead)`; every rung measures and fits **messages against `msgBudget`**, and the rung-0 gate is `overhead + estimate(msgs) <= cbInputBudget`. New RED (o): a turn whose system prompt + tools are large still fits the full budget. |
| 3 | Completeness | `compactionSystemPrompt` is referenced but no unit owns it; the 2 000-char summary budget and the "no `(cut)`" assertion appear in no RED list. | **IN SCOPE** | WU-4 owns `compactionSystemPrompt` (in `ContextCompaction.hs`), its text states the 2 000-character budget, and a RED asserts the prompt says so and that a summary over it is shortened (WU-5 g). |
| 4 | Completeness | DoD 25 clause 2's log-file assertion is vacuous (a pure function cannot rewrite the file); DoD 27 has no loop-level assertion that the transcript keeps the full tool result. | **IN SCOPE** | WU-3's assertion is re-worded (it checks the pure function never touches the filesystem — the log path is not opened); **WU-5 gains a loop-level RED**: after a turn whose request was pruned, `itwReadConversation` still holds the full tool-result body (DoD 27). |
| 5 | Completeness | The absolute-vs-relative basis of `keptFrom`/`folded` on a **second** crossing is unspecified and untested. | **IN SCOPE** | WU-5 states: the ladder's indices are **conversation-absolute** — `selectTail` is given the full on-disk `conv`, not the checkpoint view, so `keptFrom` is absolute and `folded = keptFrom − cpKeptFrom`; RED (c)/(m) assert the second entry's `keptFrom`/`folded`. |

## Counts

| Bucket | Count |
|---|---|
| IN SCOPE (plan corrected) | 5 |
| CONSTRAINT CORRECTION | 0 |
| PRE-EXISTING | 0 |
| NEW REQUIREMENT | 0 |

## Warnings accepted (not fixed)

- WU-0b's label table is larger than one label needs (the operator's ruling
  mandated the constructor, not the table) — kept, because a second label will
  use it.
- WU-0 legitimately changes user-visible behaviour for unknown models (a
  context warning now fires; the status bar shows a percentage) — both follow
  from DoD 6 and are documented.

## Status

**Iteration limit reached (3 of 3).** Scope PASS ×2 (rounds 2 and 3);
Feasibility and Completeness FAIL on 5 blocking findings, all fixed in rev 4.
The gate's escalation rule applies: the plan is presented to the operator with
these residual risks noted rather than run to a fourth round.
