# Sub-agent transcripts — design review gate, round 2 findings and triage

Round 2 reviewed design revision 2. Outcome: **Product CHANGES REQUIRED, CTO
CHANGES REQUIRED, Security CHANGES REQUIRED**; Architect errored (provider); the
Designer timed out at 1200s for the second round running.

Every load-bearing claim was re-verified in the tree before revision 3 was
written. Two round-2 claims were **false** and are recorded so they are not
re-raised in round 3.

## Two reviewer claims that did not survive verification

| Claim | Reviewer | Verification | Outcome |
|---|---|---|---|
| "A GET can create a directory under `~/.seal/state/sessions`" (via `ensureIndex` on a sid-derived index path) | Security (B6a, B5) | `ensureIndex` returns early when `conversation.jsonl` is absent (ConvIndex.hs:368); `buildIndex` refuses without it (:305) | **FALSE.** No write, no mkdir. A wrong *path*, not a reachability bug. Dropped |
| "Two children share a part-cache key → cross-session content disclosure" | CTO (B7), correcting revision 2 | `PartKey` carries `_partKey_session` (ToolResultPreview.hs:193); call site passes `sidTxt` (API.hs:4983) | **FALSE** — and it was *my* claim in revision 2. Dropped, with a note in the design |

The second is worth dwelling on: revision 2 asserted a disclosure bug that did
not exist. A false security finding is worse than a missing one — it goes into
the PR body and retires a reviewer who might have found something real.

## Blockers that survived verification

| # | Finding | Reviewer(s) | Verification | Bucket | Revision 3 |
|---|---|---|---|---|---|
| 1 | **Stop is a no-op.** `interruptAgent` writes one display field; the loop polls `aeAbortFlag`, not `crhInterrupted` | Product B1, CTO B3, Security B1 | `rg crhInterrupted` → definition (Delegation.hs:538) + a stale comment. Zero readers. Loop polls `aeAbortFlag` (Loop.hs:482), which is the child's own sid flag (Worker.hs:399,450) | IN SCOPE | Stop = `setSessionAbort (adAbortReg deps) childSid`; same registry as the session Stop (Serve.hs:751/787/912). `interruptAgent` for display only |
| 2 | **A restart loses name, outcome, duration, provider.** `writeChildMeta` writes `smAgent = Nothing`, `smAgentName = Nothing`, copies the parent's provider/model | Product B2, CTO B1, Security (medium 6) | Worker.hs:526-537 read | IN SCOPE | Durable `agent.json` per child, written at spawn / per tool call / at settle. **Operator decision: make it durable** |
| 3 | **Grandchildren invisible.** One-level walk; a grandchild lives at `…/agents/<child>/agents/<grandchild>` | Product B2, CTO B2 | Store.hs:209-232 (one level); Worker.hs:336 | IN SCOPE | `listDescendantSessions`, recursive, hard depth **and** count caps |
| 4 | **"What it is doing now" has no source.** `AgentStatus` carries no tool; child tool calls are a no-op hook | Product B3, CTO | Registry.hs:59-60; Worker.hs:446 | IN SCOPE | The child writes `activity` into `agent.json` at each tool call |
| 5 | **No emitter can reach the broker.** No `src/Seal/ISA/**` module imports `Seal.Gateway`; `AgentStartWiring` has no broker field | CTO B5 | `rg '^import Seal.Gateway' src/Seal/ISA/**` → 0 hits | IN SCOPE | `Maybe` callbacks beside `aswOnIdleCompletion` (TurnEngine.hs:1586) |
| 6 | **The child page shows the parent's model** — `srActive` | Product B6, CTO (credit), Security (P6) | API.hs:4930-4934 | IN SCOPE | Read the requested session's own meta. PR 1 |
| 7 | **§2 vs §4 contradiction** — finished `state` on the wire vs a client projection needing fields the payload lacks | CTO B5 | internal | IN SCOPE | Projection server-side, once, tested in Haskell |
| 8 | **Send again reimplements or bypasses authorization** | CTO B6, Security B4 | `authorizeStart` (Agent.hs:859-874); `authorizeHandoff` precedent (:892) | IN SCOPE | Dispatch `AGENT_MANAGE`; if the worker cannot be built from the gateway, say so and let the operator decide |
| 9 | **Parent binding decorative** — first match in `listDirectory` order; 200+`[]` for an unknown sid | Security B3, Product | Paths.hs:382-410; API.hs:4926-4928 | IN SCOPE | Validate the child's recorded parent equals `:id`; 404 on mismatch, both routes |
| 10 | **Archived not enforced server-side** | Security B4 | archive is a marker file; `SessionMeta` has no field (Store.hs:242-251) | IN SCOPE | Marker check on both POST routes |
| 11 | **Read path applies no redaction** while becoming the operator-facing reader | Security B2 | `Gateway/Transcript.hs` has no `redact`; the opcode path does (Ops/Session.hs:317-330) | IN SCOPE | Apply `redactMessages` on the child read; state the residual on-disk gap plainly |
| 12 | **Failed row has no safe data source** | Product B4, Security (medium 5) | payload had no cause; `crError`/`show e` are unsafe (TurnFailure.hs:12-26) | IN SCOPE | `cause` = `causeWire` closed vocabulary; `scrubDetail` for any raw detail |
| 13 | **Bounded-work claim wrong** — full parse per child, no caps | CTO (Q6), Security B5 | Transcript.hs reconstruction; no cap anywhere | IN SCOPE | `streamFirstMatch`/tail-seek; depth + count caps; measure |
| 14 | **All four paths must resolve**, not one | Security B5/B6 | Transcript.hs:209-213, 241, 253-260 | IN SCOPE | One directory, four paths |
| 15 | **DW10 entirely absent** — the transcript turn row | Product B5 | `turnWorkParts`/`whatRan` (labels.ts:38-81) | IN SCOPE | **NOT DONE — this row falsely claimed "Added as a work item".** Round 3 Product caught it: the design has zero occurrences of `turn row`/`labels.ts`/`whatRan`/`turnWorkParts`. Corrected in revision 4 |
| 16 | **`again` replays model-authored goal; needs echo/confirm** | Security (medium) | goal is free text; persisted | partially IN SCOPE (echo) / NEW REQUIREMENT (confirm dialog — **declined**) | Response echoes the exact goal re-sent |
| 17 | **The report on a timeout is a partial answer** | Security | `runChildWithTimeout` kills the thread (Delegation.hs:148) | IN SCOPE | Show `report` only when settled state is `done` |

## Constraint corrections (no action)

- **Read-only child page is still right** — Product confirmed; Stop on the panel is the coherent consequence.
- **`sanitizeField` is the wrong tool** for JSON fields (Security): its length bound and newline handling do not belong. The *control/bidi* half does, for row-spoofing. Revision 3 applies that half only.

## PRE-EXISTING (file issues)

- `createRun`/`completeRun`/`saveRunRecordToDisk`/`loadRunRecord` have no production callers; `CsFailed → OutcomeOk` (RunRecord.hs:700); `crhInterrupted` read nowhere. The module's documented durability is unimplemented.
- `cancelRunsForParent` mutates records that are never created, so the session-level Stop's documented cascade is a no-op.
- `AGENT_MANAGE stop` `killThread`s and deletes the entry, so a parent-stopped child loses its row.
- `writeChildMeta` copies the parent's provider/model.
- A child's `conversation.jsonl` is written with an empty secret-op set, so a `SECRET_MANAGE get` value lands on disk unredacted. **Deferred by operator decision; recorded privately, not as a public issue.**
- `show e` captured into `crSummary` on the crash path (Delegation.hs:732).

## Questions answered

- **CTO Q1** — PR 1 stands alone; keep it. Noted that `sessionReadDir` and a near-copy `sessionSearchDir` already exist, so the work is *unify three*, not *add a fourth*.
- **CTO Q3** — deferring the run-record dead code is defensible **only** if the design stops taking `killed` from it. Revision 3 does (state comes from `agent.json`).
- **CTO Q4** — the most likely item to fail is **Stop**, because it looks finished when it is not: it compiles, returns 200, the field changes, and revision 2's test would have passed.
- **Security Q1** — `again` and spawn pause: a human re-run is still fan-out, so pause applies. Stated.
- **Security Q4** — the child's recorded parent is authoritative; the URL is a check.

## Round 3 input

Revision 3 is frozen before round 3 starts. A gate reviewing a moving file is not
a gate — round 2 caught the file changing mid-review, which is a fair criticism
and a process defect on my side.
