# Context compaction — Design Review Gate, round 3

**Design under review**: `docs/superpowers/specs/2026-12-22-context-compaction-design.md` (rev 3)
**Requirements baseline (frozen)**: `docs/superpowers/requirements/2026-12-21-harness-loop-hardening-requirements.md`
(behaviour 6, DoD 16–20) + amendment `docs/superpowers/requirements/2026-12-22-context-compaction-requirements-amendments.md`
(A1, DoD 23–27)
**Date**: 2026-12-22.

## How this round was run

Narrow confirmation round: each reviewer answered "is my last round's finding
resolved, and did rev 3 introduce a new defect?".

| Reviewer | Round-2 findings | New defect | Verdict |
|---|---|---|---|
| Product | 4/4 resolved | one minor (`folded` semantics) | **APPROVE** |
| Architect | 3/3 resolved | one (accumulator not per attempt) | CHANGES REQUIRED |
| Security | 4/4 resolved | one (rung 2 folds from the full history) | CHANGES REQUIRED |
| Designer | 3/3 resolved | one (three `EKCompaction` reconstruct arms, not one) | CHANGES REQUIRED |
| CTO | 2/3 resolved | one (same accumulator) + one (retry logging has no mechanism) | CHANGES REQUIRED |

## Findings and triage — round 3

| # | Reviewer | Finding | Bucket | Action |
|---|---|---|---|---|
| 1 | Architect, CTO | §2.2's accumulator is bound **outside** `mkOnEvent`; `providerStreamWithRetry` calls `mkOnEvent` per attempt precisely so a retry starts fresh (`Class.hs:415-422`). A transient failure then success concatenates two summaries. | **IN SCOPE** | Fixed: `mkOnEvent attempt` mints a fresh `IORef`, keeps the attempt's ref, and the last successful attempt's text is the summary. |
| 2 | CTO | "every retry is logged with attempt and reason" has no mechanism: `providerStreamWithRetry` exposes no pre-retry hook. | **IN SCOPE** | Fixed: the summarizer owns a small retry loop shaped like the loop's `goWithRetry` (`Loop.hs:368-394`), reusing `isTransient`, `backoffDelayMs`, `aeMaxModelRetries` and `logRetryAttempt` (`Session/Log.hs:161`) — one budget, one text. |
| 3 | Security | §2.2 folds `take keptFrom msgs` over the **whole** history even when a checkpoint already exists — re-feeding pre-checkpoint material and discarding rung 1's pruning; contradicts §3.2/§5's "does not re-summarize". | **IN SCOPE** | Fixed: the fold is the current view minus the tail — `take (keptFrom - cpKeptFrom) (drop cpKeptFrom msgs)` — from the existing checkpoint forward. |
| 4 | Designer | `EKCompaction` has **three** payload arms in `Reconstruct.hs` (`:145` pure, `:362` streaming, `:473` paged); the web gateway uses only the streaming pair (`Gateway/Transcript.hs:66`, `:298-299`), so editing `:145` alone leaves the person with no marker. | **IN SCOPE** | Fixed: §3.2 names all three; test item 5 asserts the streaming arm. |
| 5 | Product | `folded` semantics under a second checkpoint: cumulative or per-checkpoint? | **IN SCOPE** | Fixed: per-checkpoint (`keptFrom - cpKeptFrom`), and the title's count shows that same number. |

## Counts

| Bucket | Count |
|---|---|
| IN SCOPE (design corrected) | 5 |
| CONSTRAINT CORRECTION | 0 |
| PRE-EXISTING | 0 |
| NEW REQUIREMENT | 0 |

## Round 3 → rev 4 applied

| # | Change made in rev 4 |
|---|---|
| 1 | §2.2: fresh accumulator per attempt (`eventsRef` written `[]` before each attempt) |
| 2 | §2.2: the summarizer owns a small retry loop (`goSummary`) using `isTransient`, `backoffDelayMs`, `aeMaxModelRetries`, `logRetryAttempt`; it no longer uses `providerStreamWithRetry` (which has no pre-retry hook) |
| 3 | §2.2: `folded = take (keptFrom - cpKeptFrom) (drop cpKeptFrom msgs)`; §5 "once per crossing" says the same |
| 4 | §3.2: all three `Reconstruct` arms (`:145`, `:362`, `:473`) named; test item 5 asserts the streaming arms |
| 5 | §3.1/§3.2: `folded` is per-checkpoint; the title's N is that figure |

## Proportionality check — stop reviewing

Per the gate skill's proportionality check: every finding this round is a
concrete correction to one paragraph, not a growth of the feature. Rev 4 applies
all five, and the design is done. The plan phase takes over.
