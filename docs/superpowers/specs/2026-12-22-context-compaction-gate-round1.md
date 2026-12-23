# Context compaction — Design Review Gate, round 1

**Design under review**: `docs/superpowers/specs/2026-12-22-context-compaction-design.md` (rev 1)
**Requirements baseline (frozen)**: `docs/superpowers/requirements/2026-12-21-harness-loop-hardening-requirements.md`
(behaviour 6, DoD 16–20) + amendment `docs/superpowers/requirements/2026-12-22-context-compaction-requirements-amendments.md`
(A1, DoD 23–27)
**Date**: 2026-12-22.

## How this round was run — and its limitation

Five reviewers were spawned in the orchestrator role: `drg-architect`,
`drg-cto`, `drg-security`, `drg-product`, `drg-designer`.

| Reviewer | Outcome |
|---|---|
| CTO | **CHANGES REQUIRED** — 5 findings, all verified against source below |
| Architect | timed out at 1200 s, no verdict |
| Security | timed out at 1200 s, no verdict |
| Product | timed out at 1200 s, no verdict |
| Designer | timed out at 1200 s, no verdict |

**So this round produced one review, not five.** The four timed-out lenses are
unreviewed at this revision; the next round must re-run them (with narrower
briefs — the timeouts are budget exhaustion, not refusal).

Every CTO finding below was re-verified against source by the orchestrator
before triage; a claim that did not hold is recorded as such.

## Findings and triage

| # | Reviewer | Finding | Bucket | Action |
|---|---|---|---|---|
| 1 | CTO | The summarizer is handed raw secrets **within the turn a secret was read**, and the model-written summary is stored un-redacted in `erMeta` (rendered in the web transcript, fanned out to chat channels). §3.2 claimed `redactMessages` already runs "before this point" — it runs only in the **writer** (`Handles/Transcript.hs:354`), and the loop's in-memory `msgs` carries `orParts r` verbatim (`Loop.hs:821`). Verified. | **IN SCOPE** | Fixed: the summarizer input is `redactMessages (secretOpNames registry) msgs msgs`; the summary text is passed through `Seal.Security.Scrub.scrubDetail (Just [])` before it is stored or sent. |
| 1a | CTO | "There is no secret-value scrubber in this tree" (`TurnFailure.hs:15-18` says so). | **CONSTRAINT CORRECTION** | The comment is stale: `Seal.Security.Scrub` exists and `scrubDetail` is used by `TurnEngine.captureDetail` (`:1130`) and `Remote` (`:570`). Its *value* list needs a vault handle the loop has not got, so in the loop only the pattern rules apply — the provenance redaction of the input is the real fix, not the scrub. |
| 2 | CTO | The next-turn rule is written as `take k msgs` with `k = erConvLen entry`, which returns everything from message 0 — the pre-summary prefix — contradicting DoD 19. Verified: `erConvLen` is the absolute total (`Handles/Transcript.hs:363`). | **IN SCOPE** | Fixed: the tail is identified by **index** — `checkpoint.keptFrom` — and the next request is `checkpointMsg : drop keptFrom msgs`. `erConvLen` stays the absolute cursor for the writer and `foldEntryPrefix`. |
| 3 | CTO | §3.4 "the request is sent anyway" with an ERROR line contradicts the frozen constraint "**A request is never sent over budget** … Seal never sends an over-budget request and hopes" (baseline §3, DoD 7). The provider's rejection is the backstop for **estimate error**, not licence to send knowingly over. | **CONSTRAINT CORRECTION** | Fixed: when even the last-resort prune cannot bring the estimate under the budget, the turn **fails** rather than sending. The distinct "conversation is too large for the model" cause belongs to behaviour 4 (out of scope here); until it lands the turn fails with `CauseProviderError` and the headline the requirements name. |
| 4 | CTO | The summarizer call (`completeSome` → `complete`) has no timeout, no abort poll, no retry — unlike the main request which races the abort poll and stream watchdog and goes through `providerStreamWithRetry` (`Loop.hs:503-505`). `Anthropic.sendMessages` sets no `responseTimeout` (`Anthropic.hs:199-206`), so a hung summarizer blocks the turn with no `/stop`. | **IN SCOPE** | Fixed: the summarizer goes through `providerStreamWithRetry` — whose default `streamComplete` wraps `complete` (`Class.hs:330`) — inside the same `race abortPoll (race watchdog …)` shape, so it shares the one retry policy, is cancellable, and cannot hang. |
| 5 | CTO | Scope is declared narrower than the work it absorbs: §0 "nothing else in the baseline is in this design" and "no new config key" against §2 absorbing DoD 6, 7, 10 (window default, bare-id, `max_tokens` config). The behaviour-3 dependency is honest but the sequencing is a promise with no plan file behind it; and §3.4 took DoD 8's prune. | **IN SCOPE** | Fixed: §0 now states the dependency plainly. `ContextBudget` (DoD 6, 7, 10) is **owned by behaviour 3's own work unit** and **consumed** here; §3.4's last-resort prune is DoD 8's (behaviour 3) and is dropped from this design; `checkpoint.messages` (unread, shape undefined) is dropped. |
| 6 | CTO | `checkpoint.messages` index list is unsolicited and undefined in shape. | **IN SCOPE** | Dropped. |

## Counts

| Bucket | Count |
|---|---|
| IN SCOPE (design corrected) | 5 (finding 1, 2, 4, 5, 6) |
| CONSTRAINT CORRECTION | 2 (1a, 3) |
| PRE-EXISTING | 0 |
| NEW REQUIREMENT | 0 |

No finding asked to add scope. The two constraint corrections are recorded
because the reviewer lacked the premise (the crate's `Scrub` module, and the
"never sends over budget" constraint whose wording invites "then fail").

## What rev 2 changes

1. §3.2 summarizer input is the redacted conversation; summary scrubbed before
   storage and send; `Seal.Security.Scrub` cited.
2. §3.2 / §4 next-turn rule is index-based (`keptFrom`), not `take erConvLen`.
3. §3.4 replaced: cannot-fit ⇒ turn fails, never sends.
4. §3.2 the summarizer call shares the abort poll, the stream watchdog and the
   one retry policy via `providerStreamWithRetry`.
5. §0/§2 dependency stated: `ContextBudget` owned by behaviour 3; DoD-8 prune and
   `checkpoint.messages` dropped.
6. §6 risks table and §8 test plan updated to match.
