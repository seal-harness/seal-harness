# Context compaction — Plan Review Gate, round 2

**Plan under review**: `docs/superpowers/plans/2026-12-22-context-compaction-plan.md` (rev 2)
**Design**: `docs/superpowers/specs/2026-12-22-context-compaction-design.md` (rev 5, design gate PASSED 5/5)
**Requirements baseline (frozen)**: behaviour 6 (DoD 16–20) + amendment A1 (DoD 23–27)
**Date**: 2026-12-22.

## How this round was run

Three fresh adversarial reviewers (Feasibility, Completeness, Scope & Alignment),
each seeing only rev 2, the design and the frozen baseline.

| Reviewer | Verdict | Blocking findings |
|---|---|---|
| Scope & Alignment | **PASS** | 0 (2 warnings) |
| Feasibility | **FAIL** | 3 |
| Completeness | **FAIL** | 4 |

Every finding was verified against source before triage.

## Findings and triage — round 2

| # | Reviewer | Finding | Bucket | Action |
|---|---|---|---|---|
| 1 | Feasibility, Completeness | A **third** reader of the `0` sentinel: `test/Seal/Gateway/SendSpec.hs:1249` "does not warn for a model with no known window" (model `unlisted-model`, `warn_at_percent = 1`, 7000 tokens) asserts no notice and no send. With unknown ⇒ 128 000 and the `TurnEngine.hs:1340` guard gone, 5.5% ≥ 1 ⇒ a notice fires. Confirmed in source. | **IN SCOPE** | WU-0's scope gains `test/Seal/Gateway/SendSpec.hs`; the test is rewritten to the new truth: an unknown model has 128 000, so at `warn_at_percent = 1` it **does** warn — and a separate case asserts a model below the threshold still does not. |
| 2 | Feasibility | WU-0's QuickCheck property `0 < cbThreshold <= cbInputBudget` is false when `configured ≥ window` on a model with no output-table entry: `max 1 (128000 - 200000) = 1` ⇒ `cbThreshold = 1*80 div 100 = 0` — and a threshold of 0 makes rung 0 compact every request. | **IN SCOPE** | `cbThreshold = max 1 (cbInputBudget * 80 div 100)`; the property is stated with the precondition `configured < cbWindow` plus an explicit degenerate case (a cap ≥ the window ⇒ budget ≥ 1, threshold ≥ 1, never 0). |
| 3 | Feasibility | WU-4's recogniser (start + contains + end) breaks three existing properties over `allInjections`: `InjectionSpec.hs:31-34` (round-trip), `:36-38` (QuickCheck round-trip), `:41` (`isHarnessAuthored (injectionMarker i)`), because `injectionMarker InCompactionCheckpoint` would be the bare opening marker and would not self-classify. | **IN SCOPE** | `injectionMarker InCompactionCheckpoint` is the **canonical complete checkpoint message** (opening line, a placeholder body, closing line) so `classifyInjected (injectionMarker i) == Just i` still holds; the three properties stay green and are named in WU-4's scope. |
| 4 | Completeness | DoD 25's second clause ("its log file still holds the full output") is untested. | **IN SCOPE** | WU-3's RED gains that assertion: pruning is a pure function of the message list, so the test asserts the log file on disk is byte-identical after the prune. |
| 5 | Completeness | An empty / whitespace-only summarizer result is not treated as a failure (design §2.2 / DoD 20 "nothing usable"): a 200-OK stream with no text would write a checkpoint with `summary = ""`, and turn N+1 would send an empty checkpoint. | **IN SCOPE** | WU-5's `goSummary` spells it out: a blank summary is a **summarizer failure** ⇒ rung 3, no `EKCompaction` entry written; RED (f) names empty text explicitly. |
| 6 | Completeness | DoD 16's "told to continue from the checkpoint" is unverified: WU-4's RED asserts only the count line. | **IN SCOPE** | WU-4's RED asserts the exact three lines: the opening marker with the count, the summary, and the closing line that tells the model to continue and not repeat work. |
| 7 | Feasibility | `selectTail` / `pruneToolResults` / `ContextBudget` need new export lines — unstated. | **IN SCOPE** | Each unit's Change names the export list edit (WU-0 `ContextBudget (..)`, `contextBudget`; WU-1 `parseReferenceLine`; WU-2 `selectTail`; WU-3 `pruneToolResults`, `prunedResultText`, `Prunable (..)`; WU-4 `Checkpoint (..)`, `checkpointMessage`, `renderFold`, `newestCheckpoint`). |
| 8 | Scope (warning) | WU-0b lists `providers.ts` / `setup/causes.ts` in scope while saying they add no key. | **IN SCOPE** | Scope row says "verify only — a one-line check that neither map is exhaustive-enforced; no key added". |
| 9 | Scope (warning) | WU-5 carries 14 RED tests; land its rungs in separate commits. | **IN SCOPE** | WU-5 notes: three commits — read+checkpoint view, the prune rung, the summarize rung + fail — each green on its own. |

## Counts

| Bucket | Count |
|---|---|
| IN SCOPE (plan corrected) | 9 |
| CONSTRAINT CORRECTION | 0 |
| PRE-EXISTING | 0 |
| NEW REQUIREMENT | 0 |

## Rev 3 applied

- WU-0 scope gains `SendSpec.hs` + the rewritten unknown-model warning test; the
  threshold gains `max 1`; the property states its precondition and a degenerate
  case.
- WU-4: `injectionMarker` is the canonical complete checkpoint message; the
  three InjectionSpec properties named; the exact three-line assertion.
- WU-3: the on-disk log-unchanged assertion; export list.
- WU-5: blank summary is a failure; the per-rung commit split; export list.
- WU-0b scope row re-worded for the two frontend maps.

**Gate status after round 2: Scope PASS. Feasibility and Completeness FAIL on 7
blocking findings, all fixed in rev 3.** Round 3 is the last permitted
iteration.
