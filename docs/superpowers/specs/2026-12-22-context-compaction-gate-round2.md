# Context compaction — Design Review Gate, round 2

**Design under review**: `docs/superpowers/specs/2026-12-22-context-compaction-design.md` (rev 2)
**Requirements baseline (frozen)**: `docs/superpowers/requirements/2026-12-21-harness-loop-hardening-requirements.md`
(behaviour 6, DoD 16–20) + amendment `docs/superpowers/requirements/2026-12-22-context-compaction-requirements-amendments.md`
(A1, DoD 23–27)
**Date**: 2026-12-22.

## How this round was run

Five fresh reviewers, narrow question briefs (the round-1 timeouts were budget
exhaustion). **All five returned a verdict.**

| Reviewer | Verdict | Findings |
|---|---|---|
| Architect | CHANGES REQUIRED | 3 |
| Security | CHANGES REQUIRED | 4 |
| Product | CHANGES REQUIRED | 4 |
| Designer | CHANGES REQUIRED | 3 |
| CTO | CHANGES REQUIRED | 3 (round-1: all 5 resolved, verified) |

Every finding was checked against source before triage.

## Findings and triage — round 2

| # | Reviewer | Finding | Bucket | Action |
|---|---|---|---|---|
| 1 | Architect | `scrubDetail` silently cuts at `detailCap = 4096` chars (`Security/Scrub.hs:63`, `:110`); the design routed the whole summary through it without naming the limit. | **IN SCOPE** | Fixed: §2.2 names the cap, the prompt budgets 2 000 chars, and a test asserts the cut is marked (`(cut)`). |
| 2 | Architect | The summarizer races `runStreamWatchdog … progressRef` but nothing writes that ref; default `streamComplete` emits no event until done, so the idle window bounds the whole call and a stale ref from the main call decides the verdict. | **IN SCOPE** | Fixed: the summarizer gets its own fresh progress ref, created for the call. |
| 3 | Architect | "prefix-extension invariant holds because `newLen == 0`" only if the checkpoint write receives the **full uncompacted** conversation. | **CONSTRAINT CORRECTION** | Fixed: §3 states it as a requirement — the writer always receives the full list; only the request view is compacted. |
| 4 | Security (HIGH) | `redactMessages` only rewrites `CbToolResult` bodies for `secretOpcodes` (`Handles/Transcript.hs:766`); a `SECRET_MANAGE put` value sits in the **`CbToolUse` input** (`Ops/Secret.hs:69`), which the summarizer rendered as JSON. | **IN SCOPE** | Fixed: the fold renderer omits a secret opcode's tool-use input (renders `{"action","name"}` only), and no tool-use input is rendered for an opcode in `secretOpcodes`. |
| 5 | Security | `InCompactionCheckpoint` prefix-matched like `InCompletion` lets a human's line beginning `[harness: conversation checkpoint` classify as harness (`Injection.hs:105`). | **IN SCOPE** | Fixed: the recogniser requires **both** the opening and closing checkpoint lines — a message that merely starts with the marker is not harness text. |
| 6 | Security | The `erMeta` summary gets `scrubDetail`'s cap; `minSecretLength = 4` and pattern rules only — state what is accepted. | **IN SCOPE** | Fixed: §2.2 states both limits plainly (a short secret the model echoes into its own words is out of scope, as it already is for `CbText`). |
| 7 | Security (PRE-EXISTING) | The approval-reply path also produces a `CbToolResult [TrpText …]` (`Loop.hs:798-806`); a prunable reference line could in principle come from it. | **PRE-EXISTING → guarded anyway** | The recogniser requires the reference line to be the **first body part of a logged-branch result** and fail-closed; an approval denial never carries one. A test covers a denial text with a fake reference line and asserts it is not pruned. |
| 8 | Product | **DoD 19 not delivered across a turn boundary**: nothing in the loop reads entries (`itwReadEntries` used only at `TurnEngine.hs:1565`, `InFlight.hs:124`), so a later turn cannot find the checkpoint. | **IN SCOPE** | Fixed: §3.1 adds the read — the loop reads `itwReadEntries` at turn start, takes the newest valid `EKCompaction`, and the request view is `checkpointMsg : drop keptFrom msgs`. |
| 9 | Product | §2.4's failure cannot be worded as promised: `headlineFor CauseProviderError` is "the provider returned an error" (`TurnFailure.hs:203`), not the too-large text. | **IN SCOPE** | Fixed: §2.4 says plainly that the dedicated cause is behaviour 4's (its DoD 12); until then the failure is `CauseProviderError` — the same cause a too-large request fails with today. |
| 10 | Product | Pruning a result whose parts include the prepended repeat note (`Loop.hs:977`) would drop the note or miss the result. | **IN SCOPE** | Fixed: §2.1 matches **per part** and keeps non-body parts. |
| 11 | Product | §2.4's "failure detail names the smallest achievable estimate and the budget" is user-facing text not in the frozen documents. | **NEW REQUIREMENT — declined** | Declined: the detail already exists as the scrubbed `failureDetail` in `seal.log`, not a new surface. §2.4 now says that instead. |
| 12 | Designer | `PreambleRow['what']` is a closed union `'system' \| 'tools' \| 'skill'` (`messages.ts:136`); `'compaction'` needs widening, and the value currently changes nothing (`render.ts:209`). | **IN SCOPE** | Fixed: §3.2 says widen the union and what each value means. |
| 13 | Designer | Person-visible wording: the frozen example is `── conversation checkpoint — 41 messages summarized ──`, but a bare `Conversation checkpoint` title dropped the count; heading is "Seal / Sent to the model"; is `forkAt` passed? | **IN SCOPE** | Fixed: title carries the count; the preamble heading is kept (it is what the model was sent); **no** `forkAt` on the row (the system/tools preamble precedent). |
| 14 | Designer | No rule for a malformed payload, or for an entry not yet acknowledged. | **IN SCOPE** | Fixed: §3.2 fails closed — a malformed compaction payload renders no row; the row appears only once the entry is on disk. |
| 15 | CTO | `streamComplete` returns `StreamOutcome` with no content (`Class.hs:400`); "no stream events to handle" has nowhere to read the summary from. | **IN SCOPE** | Fixed: §2.2 names the accumulator — text is reassembled from `StreamTextChunk` events. |
| 16 | CTO | Reusing `isTransient` + `streamRetryPolicy` retries a 401/bad-response summarizer and records nothing; the constraint requires every wait be logged with attempt and reason. | **IN SCOPE** | Fixed: §2.2 logs each summarizer retry like the main call (`retry n/m after Xms: reason`), and only transient failures are retried. |
| 17 | CTO (PRE-EXISTING) | `TurnFailure.hs:15-18` says there is no scrubber while `Security/Scrub.hs` exists. | **PRE-EXISTING** | Filed as an issue; one line in §6. |

## Counts

| Bucket | Count |
|---|---|
| IN SCOPE (design corrected) | 13 |
| CONSTRAINT CORRECTION | 1 |
| PRE-EXISTING | 1 (filed) |
| NEW REQUIREMENT | 1 (declined) |

Two findings changed the design's shape rather than its wording: **#8** (the
cross-turn read — DoD 19 had no mechanism at all) and **#4** (secret tool-use
inputs reaching the summarizer). Both are facts about the tree, not opinions.

## What rev 3 changes

1. §2.2 summarizer: text reassembled from `StreamTextChunk`; its own fresh
   progress ref and watchdog; retry logging; 4 096-char scrub cap named; secret
   opcode tool-use inputs omitted from the fold.
2. §2.1 pruner: per-part match, non-body parts kept, logged-branch guard.
3. §3.1 new: the cross-turn read — `itwReadEntries` at turn start, newest valid
   `EKCompaction` wins, request view `checkpointMsg : drop keptFrom msgs`.
4. §3 writer contract: full uncompacted list always handed to the writer.
5. §2.4: failure is `CauseProviderError` until behaviour 4's cause lands.
6. §3.2 frontend: widen `what`; title carries the count; no `forkAt`;
   fail-closed on a malformed payload.
7. Injection recogniser requires opening **and** closing lines.
