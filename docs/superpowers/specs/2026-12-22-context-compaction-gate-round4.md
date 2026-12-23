# Context compaction — Design Review Gate, round 4

**Design under review**: `docs/superpowers/specs/2026-12-22-context-compaction-design.md` (rev 4)
**Requirements baseline (frozen)**: `docs/superpowers/requirements/2026-12-21-harness-loop-hardening-requirements.md`
(behaviour 6, DoD 16–20) + amendment `docs/superpowers/requirements/2026-12-22-context-compaction-requirements-amendments.md`
(A1, DoD 23–27)
**Date**: 2026-12-22.

## How this round was run

Narrow confirmation: does rev 4 resolve round 3's findings, and does it
introduce anything new? (Product had already approved in round 3 and was not
re-run.)

| Reviewer | Round-3 finding resolved | New defect | Verdict |
|---|---|---|---|
| Designer | yes | none | **APPROVE** |
| CTO | yes (retry loop real; accumulator fresh per attempt) | one doc correction (no jitter) | **APPROVE** |
| Architect | yes ×2 | one (prior summary dropped on a 2nd checkpoint) | CHANGES REQUIRED |
| Security | yes | same as Architect | CHANGES REQUIRED |

## Findings and triage — round 4

| # | Reviewer | Finding | Bucket | Action |
|---|---|---|---|---|
| 1 | Architect, Security | A **second** checkpoint drops the first checkpoint's summary: the fold starts at `cpKeptFrom` and the new checkpoint supersedes `cp` in the request view, so everything the first summary recorded leaves the model's view. | **IN SCOPE** | Fixed: the summarizer's message has two sections — the prior summary, then the new slice; the prompt says the prior summary is preserved, not replaced; the new `checkpoint.summary` is the merged text. Test (m). |
| 2 | Architect | §3.2's guard is a bound (`keptFrom <= length prior`), not an identity check. | **CONSTRAINT CORRECTION** | The read is the newest valid `EKCompaction` in the same append-only transcript, so the index domain matches by construction; the bound is the fail-closed guard, not the identity test. No change needed. |
| 3 | CTO | "capped 30 s, jittered" — there is no jitter in the tree (`backoffDelayMs`, `Loop.hs:1052`), and jitter is behaviour 2's gap. | **IN SCOPE** | Struck "jittered"; states the gap belongs to behaviour 2, not this design. |
| 4 | CTO | `isTransientError` / `backoffDelayMs` are module-local (`Loop.hs:1036`, `:1050`) — `goSummary` must live in `Loop.hs`. | **IN SCOPE** | Stated in §2.2. |

## Counts

| Bucket | Count |
|---|---|
| IN SCOPE (design corrected) | 3 |
| CONSTRAINT CORRECTION | 1 |
| PRE-EXISTING | 0 |
| NEW REQUIREMENT | 0 |

## Rev 5 applied

1. §2.2: a second checkpoint folds the prior summary forward (two-section
   summarizer message), with test (m).
2. §2.2: "jittered" struck; jitter is behaviour 2's.
3. §2.2: `goSummary` lives in `Seal.Agent.Loop`.

## Round 4 → rev 5, then round 5 confirmation

Rev 5 applied the three in-scope findings (the prior-summary carry-forward and
test (m), "jittered" struck, `goSummary` located in `Seal.Agent.Loop`).

Round 5 (narrow confirmation, the three affected reviewers):

| Reviewer | Verdict |
|---|---|
| Architect | **APPROVE** |
| Security | **APPROVE** |
| CTO | **APPROVE** (one cosmetic citation `:1050` → `:1051` fixed) |

**Gate status: PASSED — 5 of 5 approved rev 5** (Product approved rev 3, Designer
and CTO approved rev 4, Architect and Security approved rev 5; no reviewer
asked for scope to be added).
