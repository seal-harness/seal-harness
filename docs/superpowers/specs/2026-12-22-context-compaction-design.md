# Context compaction — Design

**Date**: 2026-12-22
**Revision**: rev 5 (after Design Review Gate rounds 1–4 — see
[`2026-12-22-context-compaction-gate-round1.md`](2026-12-22-context-compaction-gate-round1.md),
[`2026-12-22-context-compaction-gate-round2.md`](2026-12-22-context-compaction-gate-round2.md),
[`2026-12-22-context-compaction-gate-round3.md`](2026-12-22-context-compaction-gate-round3.md),
[`2026-12-22-context-compaction-gate-round4.md`](2026-12-22-context-compaction-gate-round4.md))
**Branch**: `feat/harness-loop-hardening`
**Requirements baseline (frozen)**:
[`2026-12-21-harness-loop-hardening-requirements.md`](../requirements/2026-12-21-harness-loop-hardening-requirements.md)
— behaviour 6 and Done-when 16–20
**Requirements amendment (frozen)**:
[`2026-12-22-context-compaction-requirements-amendments.md`](../requirements/2026-12-22-context-compaction-requirements-amendments.md)
— A1, Done-when 23–27

**Scope**: behaviour 6 of the frozen baseline (summarize old history instead of
silently dropping it) plus amendment A1 (prune old tool results before any
summary).

> **What this document is.** The technical design for the compaction change,
> measured against the frozen requirements. It contains no user-facing
> behaviour the requirements do not already state.

---

## 0. What this design owns, and what it consumes

One thing this design depends on is **not built yet on this branch**, and it is
behaviour 3 of the same frozen baseline:

| The thing | Where it belongs | Status |
|---|---|---|
| `modelContextWindow` = 128 000 for an unknown model + bare-id match (DoD 6) | behaviour 3 | not built — returns `0` (`ContextWindow.hs:27`) |
| request budget = window − output cap; `max_tokens` clamped and configurable (DoD 10) | behaviour 3 | not built — flat 65 536 (`Loop.hs:140`), no config key |
| a request is never sent over budget (DoD 7) | behaviour 3 | not built |
| the per-turn tool-output budget (DoD 8–9) | behaviour 3 | not built — **not** this design |

**This design consumes `contextBudget` and does not own it.** It is a pure
function in a new `Seal.Agent.ContextBudget`, delivered by behaviour 3's work
unit (or, if the plan lands compaction first, as a small prerequisites unit of
its own — the plan decides; this design only names the contract):

```haskell
data ContextBudget = ContextBudget
  { cbWindow      :: !Int  -- ^ the model's window (never 0)
  , cbOutputCap   :: !Int  -- ^ the output cap the request asks for
  , cbInputBudget :: !Int  -- ^ cbWindow - cbOutputCap
  , cbThreshold   :: !Int  -- ^ 80% of cbInputBudget, rounded down
  , cbTailTokens  :: !Int  -- ^ the verbatim tail: min 20000 (cbWindow div 4)
  }

contextBudget :: Text -> Int -> ContextBudget   -- model id, configured cap
```

The three numbers this design adds to that contract are the threshold (80% of
the input budget), the tail size, and the invariant that the window is never 0.
Everything else — the table, the default, the cap — is behaviour 3's.

**No new config key, no new opcode, no new transcript entry kind, no new file
format.**

---

## 1. Where the change lands

Compaction is an intervention at the moment a request is assembled, so it lives
where the request is already assembled and measured:

| Concern | File | Today |
|---|---|---|
| The request is built, truncated, sent | `src/Seal/Agent/Loop.hs:394–432` | `needsTruncation` → `truncateMessages` |
| Pure truncation + token estimate | `src/Seal/Agent/ContextTruncation.hs` | keep-20 + `shrinkToFit` |
| The model's window | `src/Seal/Providers/ContextWindow.hs` | unknown → `0` |
| The entry kind for a checkpoint | `src/Seal/Transcript/Entries.hs:48` (`EKCompaction`) | exists, never written |
| Reconstruction of a checkpoint | `src/Seal/Transcript/Reconstruct.hs:145`, `:362`, `:473` | an empty `Null` payload in all three arms |
| The gateway's wire projection | `src/Seal/Gateway/Transcript.hs:738`, `:942` | drops the payload |
| The chat transcript rows | `frontend/src/core/transcript/rows.ts:433`, `messages.ts:370` | nothing renders a compaction |
| Output logs the prune points at | `src/Seal/Tools/OutputLog.hs` | `referenceLine`, `loggedOpcode` |
| The summarizer's provider call | `src/Seal/Providers/Class.hs:424` (`providerStreamWithRetry`) | retryable stream |
| Provenance redaction | `src/Seal/Handles/Transcript.hs:746` (`redactMessages`) | writer-only today |
| Value scrub for a stored text | `src/Seal/Security/Scrub.hs:65` (`scrubDetail`) | exists, pattern rules only here |

---

## 2. The ladder

When `estimateTokenCount` of the request exceeds `cbThreshold`, the loop runs
the ladder **cheapest first** and stops at the first rung that fits. Every rung
is a pure function of `([Message], ContextBudget) -> [Message]` except rung 2
(one provider call).

```
rung 0  nothing        estimate <= threshold      → send as-is
rung 1  prune          old tool results -> stub    no model call
rung 2  summarize      checkpoint + verbatim tail  one model call   ← behaviour 6
rung 3  drop-oldest    today's truncateMessages    no model call   ← the fallback
```

After each rung the estimate is taken again; a rung that did not make it fit
falls through to the next. Rung 2 is reached only if rung 1 could not make it
fit (A1: "prune before summarize, always").

### 2.1 Rung 1 — prune old tool results (A1)

```haskell
data Prunable = Prunable
  { prMessageIndex :: !Int      -- ^ index into the message list
  , prPartIndex    :: !Int      -- ^ index of the body part inside that message
  , prBytes        :: !Int      -- ^ the part body's size
  , prLogName      :: !Text     -- ^ the log file the reference line names
  , prLogBytes     :: !Integer  -- ^ the byte count in that reference line
  }

pruneToolResults :: ContextBudget -> [Message] -> ([Message], [Prunable])
```

- **What is tail.** The newest messages that fit in `cbTailTokens`, walked
  whole turns backwards and never splitting a tool call from its result
  (`selectTail :: Int -> [Message] -> ([Message], Int)` — the index the tail
  starts at, so rungs 1 and 2 share one selection and one index).
- **What is pruned — per part, not per message.** A `CbToolResult` is a
  `[ToolResultPart]`, and the loop may prepend the repeat-warning note as its
  own part (`Loop.hs:977-978`). So the recogniser matches **one part**:
  - The loop builds a logged result's body part as
    `referenceLine name size <> "\n" <> body` (`Loop.hs:838`, `:849`), where
    `referenceLine` is `[output → NNNNNN.log, N bytes]` (`OutputLog.hs:113`).
    The recogniser is: a `TrpText` whose **first line** matches
    `[output → <name>, <digits> bytes]` with `isLogFileName name`.
  - **Only from the logged branch.** A part that came from the logged-result
    branch (`Loop.hs:838`, `:849`) always has that first line; a denial or
    abort text from the other branches (`Loop.hs:798-806`, `:821`) does not.
    A text that merely *contains* a reference line but does not *start* with
    one is not pruned — so a refusal whose reason quotes a reference line stays
    intact. (Gate round 2, finding 7.)
  - **Fail closed**: a text that does not parse is left alone, body and all.
  - A result with no reference line has **no log file** and is never pruned
    (A1 DoD 26): the five bypass opcodes (`loggedOpcode = False`,
    `OutputLog.hs:115`) never get one.
- **What the pruned part becomes.** One `TrpText`, exactly two lines:
  ```
  [output → 000012.log, 812345 bytes]
  [result pruned to fit the model's context window. Read 000012.log with
  SESSION_MANAGE {action: "read_output", file: "000012.log", offset: 0, limit: 500}.]
  ```
  The first line is **copied verbatim** from the original part's first line,
  so the pointer cannot be fabricated by the pruner; the second is a fixed
  sentence built from an `isLogFileName`-validated name.
- **Every other part is kept unchanged** — the repeat note stays in front, the
  block's `is_error` stays, and the tool call's pairing is untouched (DoD 25).
- **No `Injection` marker.** A pruned result is a tool result, not a synthetic
  user-role message, so it adds nothing to `Seal.Agent.Injection`. It is a
  request-only view: the transcript keeps the full body (DoD 27).
- **Order of pruning** — largest body first, until the estimate fits or no
  prunable part is left.

### 2.2 Rung 2 — summarize (behaviour 6)

```haskell
data Summary = Summary
  { smText        :: !Text     -- ^ the model's summary (already scrubbed)
  , smFoldedCount :: !Int      -- ^ how many messages it replaced
  , smKeptFrom    :: !Int      -- ^ the conversation index the verbatim tail starts at
  }

summarize :: SummaryRequest -> IO (Either Text Summary)
```

**The split.** `selectTail cbTailTokens msgs` → `(kept, keptFrom)`.
`drop keptFrom msgs` is the verbatim tail that is sent after the checkpoint.
`folded` is what the summarizer reads, and it is **the current view minus the
tail, from any existing checkpoint forward** — never the whole history:

```haskell
cpKeptFrom = maybe 0 cpKeptFrom existingCheckpoint   -- section 3.2
folded     = take (keptFrom - cpKeptFrom) (drop cpKeptFrom msgs)
```

(Gate round 3, finding 3.) With an existing checkpoint, `msgs` is still the
full on-disk conversation (section 3.1 rewrites nothing); folding
`take keptFrom msgs` would re-feed pre-checkpoint material and discard rung 1's
pruning. Nothing in `folded` is sent to the main model again.

**A second checkpoint carries the first one's summary forward.** (Gate round 4,
Architect and Security.) Because the fold starts at `cpKeptFrom`, and the new
checkpoint supersedes `cp` in the request view, everything the first summary
recorded would otherwise leave the model's view for good — which is precisely
what behaviour 6 forbids. So the summarizer's single `User` message has **two
sections**: the existing checkpoint's summary first, clearly delimited
(`<prior checkpoint summary>` / `<new messages to fold>`), then the slice above;
and the new `checkpoint.summary` records the model's merged summary, which
therefore restates what the prior one carried. The prompt says outright that
the prior summary must be preserved, not replaced. A test asserts a double
crossing keeps a fact from the first summary in the second summary's view.

**The summarizer sees only redacted material.** (Gate round 1, finding 1.)
`redactMessages` runs in the writer on the way to disk, not on the loop's
in-memory `msgs`, and the loop's `msgs` carries `orParts` verbatim
(`Loop.hs:821`) — so **within the turn a `SECRET_MANAGE get` ran**, a body
redacted on disk is still raw in memory. The summarizer input is therefore
`redactMessages (secretOpNames (aeRegistry env)) msgs msgs`
(`Handles/Transcript.hs:746`, already exported; `secretOpNames`,
`Registry.hs:91`).

**Two things redaction does not cover, and the fold renderer must.** (Gate
round 2, finding 4.) `redactMessages` rewrites `CbToolResult` texts only
(`:766-771`) and only for `secretOpcodes` (`Registry.hs:99`):

- **a secret opcode's tool-use input** — a `SECRET_MANAGE put` value sits in the
  `CbToolUse`'s input (`Ops/Secret.hs:69`), not in its result — so the fold
  renderer for a `CbToolUse` whose opcode is in `secretOpcodes` renders
  `{"action": …, "name": …}` only (the input's keys, values dropped);
- an **untrusted opcode's body** (a `SHELL_EXEC` output, a `FILE_READ` content)
  is not redacted by design (`Transcript.hs:736-741`) and is rendered as-is.

**The summary is scrubbed before it is kept.** The model's text goes through
`scrubDetail (Just [])` (`Security/Scrub.hs:65`) — the vault's values are not
available to the loop (no vault in `AgentEnv`, `Agent/Env.hs`), so only the
pattern rules apply (bearer tokens, `sk-`/`ghp_` prefixes, URL passwords). This
is a backstop. Two limits are stated plainly:

- `scrubDetail` caps its output at `detailCap = 4096` chars and marks the cut
  with `(cut)` (`Scrub.hs:63`, `:110`); the compaction prompt therefore budgets
  **2 000 characters** for the summary, well under the cap, so a summary is
  never cut by the scrub — and a test asserts the summary contains no `(cut)`.
- A short secret (`minSecretLength = 4`, `Scrub.hs:85`) the model paraphrases
  into its own words is out of scope, exactly as it is for `CbText` today; the
  redaction of the *input* is the load-bearing fix. The scrubbed text
  (`scrubbedText`) is what goes into `erMeta` and the checkpoint message.

**The summarizer is a provider call that cannot hang.** (Gate round 1, finding
4; round 2 findings 2, 15, 16; round 3 findings 1, 2.) It is **not** a bare
`completeSome`:

- It calls `streamComplete` with the **main call's `isTransient`** — one
  classification, one policy (baseline §5) — inside the loop's own retry shape,
  `goSummary attemptsLeft`, modelled on `goWithRetry` (`Loop.hs:368-394`):
  on a transient `Left` and `attemptsLeft > 0`, wait `backoffDelayMs
  (aeRetryBaseDelayMs env) attempt` (capped 30 s — no jitter today: that is
  behaviour 2's `backoffDelayMs`, and adding jitter here would be a second
  policy), call
  `logRetryAttempt (aeLogPath env) attempt (aeMaxModelRetries env) reason
  delayMs` (`Session/Log.hs:161` — the existing text, not a new one), and
  retry. (`goSummary` lives in `Seal.Agent.Loop` beside `goWithRetry` — both
  `isTransientError` and `backoffDelayMs` are module-local, `Loop.hs:1036`,
  `:1051`.) A 401/bad-response is not retried. This is why the summarizer does
  **not** go through `providerStreamWithRetry` (`Class.hs:424`): that wrapper
  calls `mkOnEvent attempt` before the attempt and exposes no pre-retry hook,
  so neither "fresh accumulator per attempt" nor "log the wait" can be built on
  it.
- `streamComplete`'s default wraps `complete` and emits per-block events
  (`Class.hs:330-341`); `StreamOutcome` itself carries no content
  (`Class.hs:400-403`). So the summary text is **reassembled from the stream
  events**, with a **fresh accumulator per attempt**: `eventsRef` is written
  `[]` before each attempt (the contract `Class.hs:415-422` states), and
  `smText = T.concat [t | StreamTextChunk t <- reverse evs]` from the
  successful attempt's events only. The callback also notes progress on a
  **fresh `progressRef`** created for the call.
- Each attempt is raced with the same guard as the main request:
  `race abortPoll (race (runStreamWatchdog (aeStreamTimeout env) progressRef)
  (streamComplete p req onEvent))` — so `/stop` cancels it, and a stalled
  provider is killed by the watchdog.
- `crTools = []`, `crToolChoice = ToolNone`, `crSystem = Just
  compactionSystemPrompt`, `crMaxTokens` capped by the model's output limit,
  and a single `User` message holding the fenced, redacted fold.

Only a **transient** failure is retried; a watchdog kill or an abort is not
retried. After the attempts are spent, a `Left` is a summarizer failure and
falls to rung 3 (DoD 20); an abort stops the turn as it would for a main
request.

**The summarizer's rendering of the fold.** `CbText` verbatim; `CbToolUse`
input as JSON except a secret opcode's (above); `CbToolResult` body as text
(already the redacted list); `CbAttachment` as its note; `CbThinking` omitted;
tool-result parts are the body only — no `orRecorded` metadata.

**The checkpoint message.** One `User`-role message, exactly three lines:

```
[harness: conversation checkpoint — N messages summarized]
<summary text>
[harness: end conversation checkpoint — continue from it above; do not repeat work it records as done.]
```

New `Injection` constructor `InCompactionCheckpoint` in `Seal.Agent.Injection`.
Its recogniser (gate round 2, finding 5) is **not** a bare prefix like
`InCompletion`: a single message is a checkpoint iff it **starts with the
opening marker, contains the closing marker, and ends with it** — so a human
whose line merely begins `[harness: conversation checkpoint` is still
`AuthorUser`. `classifyInjected` gains that guard; a round-trip property asserts
a human-authored line with the prefix is not classified harness.

**The next request starts from the checkpoint.** `erConvLen` is an absolute
cursor (`Handles/Transcript.hs:363`) — it cannot say where the tail starts. The
tail start is recorded in `checkpoint.keptFrom` (§3), and the request is:

```haskell
checkpointMsg : drop keptFrom msgs        -- msgs = the current, longer list
```

never `take erConvLen msgs` (which would re-send the prefix — DoD 19).

**A summary that is too large** is shortened to fit `cbThreshold` (the same
`shrinkToFit` head drop, then a hard cut on the text). It is never the reason a
request is rejected (DoD 20).

**A summarizer failure** (Left, empty, whitespace-only) falls to rung 3 and the
turn continues (DoD 20). Logged via `appendSessionLog` at WARN; never surfaced
as a turn failure.

### 2.3 Rung 3 — drop-oldest (the fallback)

`truncateMessages` as it exists, given the same budget. The only change: its
budget argument is `cbInputBudget` from `contextBudget`, not the ad-hoc
`contextWindow - defaultMaxTokens - system - tools`.

### 2.4 Never over budget

The frozen constraint is absolute (baseline §3; DoD 7): **a request is never
sent over budget**. After rung 3, if the estimate is *still* above
`cbInputBudget`, the turn **fails** — the request is not sent.

- The failure is `ProviderFailed` with `CauseProviderError` — the dedicated
  "conversation is too large" cause is behaviour 4's (its DoD 12, out of scope
  here). `headlineFor CauseProviderError` is currently *the provider returned
  an error* (`Transcript/TurnFailure.hs:203`); the requirements' too-large
  headline lands with that cause. This design does not invent a headline.
- The failure's own text (the smallest achievable estimate and the budget) is
  kept where `failureDetail` already keeps a failure's detail: scrubbed, in
  `seal.log`, never in the transcript.
- This is **not** "send and let the provider reject". The provider's rejection
  stays the backstop for **estimate error**, not licence to send knowingly over.

---

## 3. The transcript record (DoD 17, 18, 19)

`EKCompaction` already exists and reconstructs as a `Null` payload
(`Reconstruct.hs:145`, `:362`, `:473`). This design gives it a payload, a place,
and a reader.

### 3.1 Writing the entry

`erKind = EKCompaction`, `erConvLen = length conv` (the absolute total — the
same convention as `EKRequest`/`EKResponse`, honoured by `writeOne` at
`Handles/Transcript.hs:363` and by `foldEntryPrefix` in `Session/Branch.hs:57`),
and in `erMeta`:

| key | value |
|---|---|
| `checkpoint.summary` | the scrubbed summary text |
| `checkpoint.folded` | how many messages **this** checkpoint folded — `keptFrom - cpKeptFrom` (int), not a session total |
| `checkpoint.keptFrom` | the conversation index the verbatim tail starts at |

Written with `itwRecordAndAck` (ACK before the retry) and `aeOnEntry` so the web
transcript shows it live.

**The writer always receives the FULL, uncompacted conversation.** (Gate round
2, finding 3.) The write passes the whole `conv` with `erConvLen = length conv`,
so `newLen = max 0 (erConvLen - writtenLen) == 0` and nothing is appended to
`conversation.jsonl`; `checkAlignment` (`:425`) sees a non-harness entry whose
caller length matches, so neither `tooShort` nor `tailMismatch` fires. Passing a
*compacted* list instead would silently diverge `itsWritten` (the entry line is
still appended, `:395`) with no checkAlignment signal — so "the writer gets the
full list" is a stated contract on the loop, asserted by a test.

**The full history stays.** `conversation.jsonl` is untouched: the checkpoint
is an *entry*, not a rewrite.

### 3.2 Reading it back — the next turn (DoD 19)

Nothing in the loop reads entries today: `itwReadEntries` is called only at
`TurnEngine.hs:1565` and `InFlight.hs:124`. (Gate round 2, finding 8 — the
mechanism DoD 19 needs did not exist.) The loop gains one read:

```haskell
mCheckpoint <- newestCheckpoint <$> liftIO (itwReadEntries (aeTranscript env))
-- newestCheckpoint: the last EKCompaction whose erMeta carries a valid
-- checkpoint.summary / keptFrom / folded, and whose keptFrom <= length prior
```

- The request view is then `checkpointMsg cp : drop (cpKeptFrom cp) prior`
  (plus the new user message), and a request at or over threshold in such a
  session does **not** re-summarize the same prefix: the existing checkpoint is
  the baseline (DoD 19).
- A checkpoint entry that is malformed (missing/ill-typed fields) or whose
  `keptFrom` is past the end of `prior` is ignored — the session behaves as if
  it had none.
- The read is once per turn at the start (the same place `prior <-
  itwReadConversation` is read, `Loop.hs:239`), not per request; a checkpoint
  written mid-turn is carried in the loop's state from then on.

**Reconstruct — all three arms.** (Gate round 3, finding 4.) `EKCompaction`
has **three** payload-building arms in `Reconstruct.hs`: `:145` (pure
`reconstruct`), `:362` (`reconstructStreaming`) and `:473`
(`reconstructStreamingPage`); `:434` is `foldToStart` (cursor only). The web
gateway uses only the streaming pair (`Gateway/Transcript.hs:66`, `:298-299`),
and the pure `reconstruct` is called only from tests — so all three build the
payload `{"compaction": {"summary": …, "folded": …, "keptFrom": …}}` instead of
`Null`, and the streaming arms are what test item 5 asserts.

**Gateway projection.** `rewritePayload`'s `Request` branch passes keys through
by name (`Gateway/Transcript.hs:956`) and has no `compaction` key; add
`passthrough "compaction"`. The entry has no `harness` key, so the
`reconEntryToFrontend` filter does not drop it.

**Frontend row.** `rows.ts:processEntry` (`:433`) gains a branch, beside the
`failure` (`:463`) and `commandNote` (`:483`) early returns: a payload with a
`compaction` object becomes a `PreambleRow` row.

- **Widen** `PreambleRow['what']` (`messages.ts:136`) to include
  `'compaction'`; today the union is `'system' | 'tools' | 'skill'` and
  `render.ts:209` branches on it with two identical arms.
- Title `Conversation checkpoint — N messages summarized`, where N is this
  entry's `checkpoint.folded` (a per-checkpoint figure: a second checkpoint
  counts only what it folded, never a running total — gate round 3, finding 5);
  summary the first
  line of the summary; body the full summary; `mono: false`; **no `forkAt`** —
  the System prompt and Tools preamble rows carry none (`messages.ts:218-223`),
  and a checkpoint is the same kind of "what the model was sent" record.
- It is emitted at every detail position (`alwaysEmitted` is true for a
  preamble, `render.ts:63`) and opens at the last position like the others.
- **Fail closed**: a `compaction` payload missing a string summary or an
  integer count renders no row (not an empty one). The row appears only once
  the entry is on disk (it is written with `itwRecordAndAck` before the
  request is sent).
- The summary is rendered as text, never as HTML.

---

## 4. Prune: the recogniser and the stub

```haskell
-- Seal.Tools.OutputLog, alongside referenceLine
parseReferenceLine :: Text -> Maybe (Text, Integer)   -- (logName, bytes)
```

`parseReferenceLine` accepts only `[output → <name>, <digits> bytes]` with
`isLogFileName name`; anything else is `Nothing`. `referenceLine` and
`parseReferenceLine` are inverses; a QuickCheck round-trip property sits with
it, because the pruner's pointer comes from the parser and a mismatch would
either lose a log or point at a nonexistent one. The file's existence is never
checked: the pointer is one the loop itself wrote.

The stub sentence is built by one function, `prunedResultText`, so its wording
lives in one place and can be asserted exactly (DoD 23).

The bytes elided are counted for the session log line (DEBUG: how many results
were pruned and how many bytes that freed).

---

## 5. When it fires, when it doesn't

- **Every request the loop builds** (`goWithRetry`), before the provider call.
  That covers the first request of a turn and every tool-follow-up request in
  it, including a delegated child (the same `AgentEnv`).
- **Not** on a stopped turn, a max-turns stop, or a provider error path — those
  do not build a request.
- **Threshold crossed mid-turn**: the checkpoint is taken on the next request
  the loop builds; a turn that ends before that never checks.
- **Once per crossing.** The checkpoint sets the baseline for the rest of the
  turn and for later turns (§3.2): a later crossing does not re-summarize what
  the checkpoint already covers — it folds only from the existing checkpoint
  forward (§2.2's `folded`), so the summarizer never re-reads the prefix.
- **Reactive path (baseline behaviour 4)** calls the same ladder with the
  threshold forced to "compact now" — out of scope for this design.

---

## 6. Risks and things deliberately not done

| Risk | Handling |
|---|---|
| Summarizer call doubles the cost of a compacting turn | One call per crossing, tools empty, output capped, retries logged; the trigger is logged at INFO |
| Summary drops a fact the model needed | Tail kept by size; the checkpoint says what it replaced; the transcript keeps everything (`SESSION_MANAGE get` reads it) |
| A secret reaches the summarizer or the stored summary | Input is `redactMessages` over the whole conversation plus a secret opcode's tool-use input dropped; the summary goes through `scrubDetail (Just [])` with a 2 000-char prompt budget under its 4 096 cap; test (g) asserts absence from `crMessages` and `erMeta` |
| Pruner misrecognises a result | Fail-closed parser; the match is a part whose **first line** is a valid reference line, kept per part with the repeat note intact; a denial text quoting a reference line is not pruned |
| A summarizer that hangs | Shares the abort poll and the stream watchdog with a fresh progress ref; `/retry` logging like the main call |
| Compaction in a session whose model has an unknown window | The default window makes it run conservatively earlier, never later |
| A child session compacts its own history | Same loop; the child's transcript keeps the same record |
| `EKCompaction` confuses a reader assuming request/response | `foldEntryPrefix` and `writeOne` already treat it as absolute-cursor; a ReconstructSpec case covers the payload |
| A checkpoint entry is read by a turn whose `prior` is not a prefix-extension | `keptFrom > length prior` ⇒ ignored, no row, no compaction |

**PRE-EXISTING (filed, not fixed here):** `Transcript/TurnFailure.hs:15-18`
states "there is no secret-value scrubber anywhere in the tree" while
`Security/Scrub.hs` exists — a stale comment that misleads the next reader.

**Not done (stated so it is not re-litigated):** a cheap auxiliary model for
the summary; a memory flush before compaction; session-search as an undo path; a
pluggable `Compactor` seam; the reactive prompt-too-long recovery; the per-turn
tool-output budget (behaviour 3); pruning the persistent record; a tokenizer
(the estimate stays chars/4).

---

## 7. Test plan (TDD order)

Prerequisite, owned by behaviour 3's unit: `ContextBudgetSpec` — window default
128 000 and bare-id match; cap = min(configured, table); threshold = 80% of
input budget (floor); tail = min(20 000, window/4); window never 0.

Then, for this design:

1. `OutputLogSpec` — `parseReferenceLine` round-trip with `referenceLine`;
   rejects a bad name, a non-digit size, a non-reference line.
2. `ContextTruncationSpec` (new cases) — `selectTail` walks whole turns
   backwards, never splits a tool pair, honours the token budget, returns the
   index the tail starts at; a list that fits returns `(msgs, 0)`.
3. `PruneSpec` — prunes only a part whose first line is a valid reference line
   and only before the tail; keeps `is_error`, pairing and the repeat note
   part; leaves a bypass-opcode result untouched; leaves a denial text quoting
   a reference line untouched; stub text is exactly the frozen wording; pruning
   changes only the request list.
4. `LoopSpec` — (a) threshold + prunable result ⇒ no summary call, request fits;
   (b) no prunable result ⇒ one summary call, checkpoint message in
   `crMessages`, tail verbatim after it, summary reassembled from stream
   events; (c) the `EKCompaction` entry written with summary, `folded` and
   `keptFrom` in `erMeta` and `erConvLen = length conv`; (d) the writer received
   the full conversation (nothing appended); (e) the **next turn** reads the
   entry (`itwReadEntries`) and its request is checkpoint + tail, with no
   pre-summary message and no second summary call; (f) a failing summarizer
   falls to drop-oldest and the turn completes; (g) a summary over budget is
   shortened; (h) a secret-bearing turn ⇒ redacted body in the summarizer's
   `crMessages`, the secret opcode's `put` input not in the fold, no secret in
   `erMeta`; (i) cannot-fit after the last rung ⇒ the turn fails and **no**
   provider request is sent; (j) a summarizer that stalls is killed by the
   watchdog and the turn continues; a summarizer that is aborted stops the turn;
   (k) a summarizer that fails once mid-stream and then succeeds yields only
   the retry's text (a fresh accumulator per attempt); (l) a transient
   summarizer failure logs a retry attempt with its reason and a 401 does not;
   (m) a **second** crossing folds the prior checkpoint's summary forward: the
   summarizer's message carries the prior summary and the new slice, and a fact
   from the first summary is still in the second summary's view.
5. `ReconstructSpec` — `EKCompaction` with the new `erMeta` reconstructs to the
   expected payload in **all three arms** (`reconstruct`,
   `reconstructStreaming`, `reconstructStreamingPage`); `foldEntryPrefix` still
   includes it at the right cursor.
6. `Gateway/TranscriptSpec` — the compaction payload reaches the wire with its
   summary intact.
7. Frontend — `rows.test` / `messages.test`: a compaction payload yields the
   preamble row (`what: 'compaction'`, title with the count, summary, body, no
   `forkAt`); a malformed payload yields no row; `render.test`: emitted at every
   detail position.
8. `InjectionSpec` — a human line beginning with the checkpoint marker is not
   harness text; a real checkpoint message is.
9. `make check` green; `make e2e` for the live path.
