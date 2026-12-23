# Harness loop hardening — Requirements

**Status**: approved 2026-12-21 by the operator (accepted all five defaults
below). FROZEN — changing a requirement now needs an explicit scope-change
request.
**Branch**: `feat/harness-loop-hardening`

**Decisions taken at approval** (the five flagged questions, all defaults):

1. Compaction lands in this change.
2. One retry policy governs provider errors and empty responses.
3. Per-turn tool-output budget: 200,000 bytes, or 25% of the window when
   smaller.
4. One recovery attempt on a prompt-too-long rejection, then a distinct
   failure cause.
5. An unknown model's context window is 128,000 tokens.

The "Needs your call (5)" section below is retained as the record of what was
asked; it is no longer open.

**Scope**: the agent loop's failure handling — a model call that fails or is
retried, a tool call the harness cannot read, a request that does not fit the
model's window, a prompt-too-long answer, a repeated identical call, and the
output cap. What the model and the person see in each case.

**Baseline**: the six-harness comparison in
[2026-12-21-harness-loop-comparison-research.md](../specs/2026-12-21-harness-loop-comparison-research.md)
(Codex, Claude Code, Hermes, OpenClaw, OpenCode, Seal — source-level).

> **What this document is.** The operator's review surface: the complete
> user-facing behaviour of the feature, and nothing else. It is the baseline
> every later design and plan is measured against. ~3 minutes to review.

## Needs your call (5)

1. **Does compaction land in this change?** Default: **yes** — when a request
   reaches 80% of the room it has for input (the model's window minus the
   output cap), older history is replaced by a summary written by the model
   and the recent tail is kept verbatim.
   *Consequence:* one extra model call each time it triggers, and the summary
   loses detail; the full history stays in the transcript, so nothing is lost
   on disk.
2. **One retry policy for both provider errors and empty responses?** Default:
   **yes** — `max_model_retries` (default 3) and `model_retry_base_delay_ms`
   (default 1000) govern both, backoff doubles to a 30 s cap, with jitter, and
   a server's `Retry-After` wins. *Consequence:* a rate-limited turn now makes
   3 attempts with a 1 s first delay instead of today's 2 attempts at 50 ms —
   it waits a few seconds longer before failing.
3. **What is the per-turn tool-output budget?** Default: **200,000 bytes**, or
   25% of the model's context window (at 4 bytes per token) when that is
   smaller; largest results are elided first and keep their log pointer.
   *Consequence:* in a turn with many large outputs the model sees fewer of
   them inline; every one of them is still in the session's tool-output logs,
   and the model is told where.
4. **How hard does Seal try when a request is too large for the model?**
   Default: **one** recovery attempt — compact (question 1) and retry once;
   if that request is too large again, the turn fails with a cause that says
   so. *Consequence:* at most one extra request per turn, and a message that
   says "the conversation is too large for the model" instead of a generic
   provider error.
5. **What context window does an unknown model get?** Default: **128,000
   tokens**. *Consequence:* an unknown model with a larger window is trimmed
   earlier than it needs to be; an unknown model with a smaller window overflows
   and is rescued by the recovery in question 4 instead of failing outright.

---

## Behaviour

### 1. A retried model call leaves nothing behind

When a model call fails part-way and is retried, what the second attempt
produces is the whole answer: text from the attempt that died is not kept,
duplicated, or shown a second time.

- The text a person saw streaming from the attempt that failed is not sent
  again when the retry starts to produce text. What they see is one
  continuous answer.
- The transcript holds one assistant message for the call, containing only
  what the successful attempt produced.
- The same rule holds for tool calls: a tool call that arrived before the
  stream died is not dispatched, and not left in the transcript.

### 2. A tool call Seal cannot read is reported, not swallowed

When the model's tool call cannot be parsed — its arguments are not valid
JSON, or the call itself cannot be read — the model is **told**, in the tool
result, what was wrong with its call. The call is not executed.

- Nothing is executed with invented arguments.
- The result is an error result (`is_error: true`), with a sentence naming the
  problem and the parse error, e.g.
  `invalid JSON in the arguments for FILE_READ: unexpected end of input at line 1 column 12. Reissue the call with valid JSON.`
- This applies on every provider path that can deliver a broken call — an
  `arguments` string that is not JSON (OpenRouter / OpenAI-compatible, Ollama),
  or an `input` that is not an object (Anthropic) — streaming or not, so a
  broken call never fails the whole reply.
- A tool call whose name Seal does not know is answered with a sentence, not
  a rendering of Seal's internal error type: `no such tool: FOO`. Today the
  model receives `OpNotFound (OpName "FOO")`.
- A call Seal refuses (an authorization failure, a validation failure) is
  answered with the reason in a sentence: `denied: FILE_READ requires {path:string}`.
- Every one of these keeps its error flag, and its text is in the call's
  tool-output log like any other output.

### 3. Every request fits the model's window

A request Seal sends is one the model can accept. When the conversation
cannot fit, Seal makes it fit *before* sending.

- **A model's context window is knowable.** Every model — including one the
  static table does not list — has a window Seal uses: the table's value when
  it has one, **128,000** when it does not. A provider-prefixed model id
  (e.g. `anthropic/claude-opus-4-8`) is matched as its bare model id.
- **The space left for the answer is part of the window.** The request's
  budget is the window minus the output cap Seal is about to ask for — never
  a fixed 65,536 off the top, which today can exceed a small model's whole
  window.
- **A request is never sent over budget.** If the conversation still does not
  fit after compaction (section 6) or truncation, the largest tool results in
  it are shortened until it does; Seal never sends an over-budget request and
  hopes.
- **A tool-output budget exists for the turn.** In one turn the tool results
  the model sees inline are capped: 200,000 bytes, or 25% of the window when
  that is smaller. When adding a result would exceed it, the largest results
  already in this turn are elided — down to their reference line
  (`[output → 000012.log, 812345 bytes]`) plus a sentence saying the turn's
  budget is spent and naming the log to read with `SESSION_MANAGE read_output`.
  A result that is elided is still complete in its log file.
- **The output cap respects the model.** `max_tokens` sent to the provider is
  the smaller of the configured cap and the model's known output limit. An
  operator can set the cap with a top-level `max_tokens` key in `config.toml`
  (default 65,536).

### 4. A too-large request is recovered, once

When the provider answers that the request is too large for the model — a
prompt-too-long / context-overflow rejection — Seal does not end the turn on
the first such answer.

- Seal makes the conversation fit (section 6: compact; if compaction is
  unavailable or fails, drop the oldest history as today) and retries the
  request **once**.
- If the retry is rejected as too large again, the turn ends with a failure
  whose cause is *the conversation is too large for the model* — a distinct
  cause, shown to the person and recorded on the turn-failure entry — not a
  generic provider error.
- Only a request rejected for size is treated this way. Every other provider
  rejection keeps its existing handling.

### 5. One retry policy, one classification

How many times a failed model call is retried, and how long Seal waits
between attempts, is one setting — not two policies that disagree.

- **One budget.** `max_model_retries` (default 3) and
  `model_retry_base_delay_ms` (default 1000) govern every retry of a model
  call: a transient provider error, a stream that died, and an empty response.
- **One backoff.** The delay before attempt *n* is the base doubled *n−1*
  times, capped at 30 seconds, with random jitter so concurrent sessions do
  not retry in step.
- **The server's instruction wins.** When a provider says how long to wait
  (a `Retry-After` header or an equivalent field), Seal waits at least that
  long, up to a cap of 10 minutes. It does not honour a wait longer than
  that; it surfaces the failure instead.
- **One classification.** Whether an answer is retryable is decided by one
  table, not by a list of seven text fragments in the loop: rate limits
  (429), server errors (5xx), timeouts (408, 504), overload (529), and a
  transport failure are transient; a rejected key (401/403), a bad request
  (400) and a decode failure are not. A provider's own error type is used
  when it sends one.

### 6. Old history is summarized, not silently dropped

**A1 amendment (2026-12-22):** old tool results outside the recent tail are
pruned to their reference line *before* a summary is written — see
`2026-12-22-context-compaction-requirements-amendments.md`.

When the conversation reaches 80% of the room a request has for input (the
model's window minus the output cap Seal asks for), Seal replaces the older
part of it with a summary the model writes, and keeps the most recent part
verbatim. Compaction runs first; dropping the oldest history behind a notice
(today's behaviour) is the fallback, not the plan.

- **The model sees** a single checkpoint message saying this summarizes the
  earlier conversation, then the recent messages exactly as they were. It is
  told to continue from the checkpoint, not to repeat work the summary
  records as done.
- **The recent tail is kept by size, not by count** — the last messages that
  fit in a token budget (about 20,000 tokens, or a quarter of the window when
  that is smaller) — and never split between a tool call and its result.
- **The person sees** a marker in the transcript at the point of compaction,
  and can read the summary there.
- **The full history is kept on disk.** Compaction changes what a request
  contains; it never deletes what the transcript holds.
- **A later turn starts from the same checkpoint** — the next turn does not
  re-summarize what was already summarized, and does not send the pre-summary
  history again.
- **A failed summary does not fail the turn.** If the summarizer itself fails
  or returns nothing usable, Seal falls back to today's behaviour (drop the
  oldest history behind a notice) and the turn continues.
- **A summary that is itself too large** is shortened until it fits; it is
  never the reason a request is rejected.

### 7. Repeated identical calls are caught for every tool

The no-progress detector covers every opcode, not only session reads.

- The rules are unchanged: an identical call (same opcode, same arguments) in
  the last 16 calls of the session is noted on the 2nd and 3rd occurrence,
  and blocked from the 4th.
- The note and the block text name the actual opcode and say what to do
  instead; the note is prepended so the model sees it before the result.
- A blocked call is still an error result and still counts as a failed call
  in the session's tool tally.
- `ASK_HUMAN` and `SHOW_HUMAN` are exempt — they are the person's turns, not
  the model's tool steps.

---

## What the user sees

**A provider retry that succeeds.** No change: one answer, in one piece.

**A tool call with broken arguments** — the model receives:

```
invalid JSON in the arguments for FILE_READ: unexpected end of input at
line 1 column 12. Reissue the call with valid JSON.
```

**A tool call to a tool Seal does not have** — the model receives (today it
receives `OpNotFound (OpName "FOO")`):

```
no such tool: FOO
```

**A refused call** — the model receives (today: `Denied "FILE_READ requires
{path:string}"`):

```
denied: FILE_READ requires {path:string}
```

**A turn whose tool results exceed the turn budget** — the model receives,
for the largest result of the turn (its log file is intact):

```
[output → 000012.log, 812345 bytes]
[result elided: this turn's tool-output budget is spent. Read 000012.log with
SESSION_MANAGE {action: "read_output", file: "000012.log", offset: 0, limit: 500}.]
```

**A rate-limited provider** — the session log records the wait:

```
[WARN] retry 1/3 after 2000ms (retry-after 2s): HTTP 429
```

**A conversation that outgrew the window** — the transcript shows a marker and
the summary:

```
── conversation checkpoint — 41 messages summarized ──
(goal, decisions, files touched, what is left; written by the model)
── end checkpoint — the recent messages follow ──
```

**A turn that still does not fit** — the person sees a turn failure:

```
Turn failed — the conversation is too large for the model

Cause: context window exceeded
```

**A repeated identical call, blocked** — the model receives (as it does today
for session reads, now for any opcode):

```
blocked: repeated identical SHELL_EXEC call — refine the request or move on;
no new information is expected from repeating it
```

---

## Constraints

- **Retrying never duplicates.** After a retry, the transcript and the reply
  contain one attempt's content — never two.
- **Nothing is executed on unreadable arguments.** A call whose arguments did
  not parse is never dispatched, with `null` or with invented values.
- **No request is sent over the model's window.** Seal fits the request
  before sending; an over-budget request is a bug, not a provider to lean on.
- **Token estimates are still estimates.** The budget is computed from a
  conservative estimate (4 characters per token, per-tool-result estimates
  where a tool knows better); the provider's own answer, when it rejects for
  size, is the backstop (section 4).
- **A compaction never loses the conversation on disk.** The transcript keeps
  every message; only the request is summarized.
- **A compaction never splits a tool call from its result.**
- **The full output of every tool call is still in its log file**, whatever
  the turn budget elides — this feature adds no new exception to the
  tool-output-logs requirements.
- **The retry budget is one number.** No second, hard-coded retry count
  exists anywhere in the loop.
- **The context window and output cap of a model are never guessed upward** —
  an unknown model is assumed to be the conservative default (128,000), and
  its output cap is clamped to a known limit when the table has one.
- **No new opcode.** Nothing here is something the model calls.
- **Config is the operator's.** `max_tokens` joins `max_turns`,
  `max_model_retries` and `model_retry_base_delay_ms` in `config.toml`, under
  `~/.seal` — which no agent can write.
- **A retry does not multiply cost silently.** Every wait is recorded in the
  session log with its attempt number and reason.
- **A failure keeps its cause.** A turn that fails because the conversation
  is too large says that — not "provider error".

---

## Out of scope

- **Parallel tool calls.** Tool dispatch stays serial; a fast read-only batch
  is a separate change.
- **A wrap-up turn when the turn limit is hit.** The `(stopped: reached the
  N-turn limit …)` dead stop stays as it is.
- **A nudge on an empty response.** The retry re-sends the same request; it
  does not inject text.
- **Cache-token accounting.** `Usage` stays input/output; cache-read and
  cache-write tokens are not tracked here.
- **Anthropic thinking blocks with signatures.** `CbThinking` is unchanged;
  redacted-thinking support is not part of this.
- **The five opcodes that bypass the output cap** (`SECRET_MANAGE`,
  `ASK_HUMAN`, `SHOW_HUMAN`, `SKILL_LOAD`, `SKILL_MANAGE load`) stay as they
  are.
- **Per-model context-window configuration.** The operator cannot yet set a
  window per model.
- **Making the estimator a real tokenizer.** The estimate stays characters
  per token.
- **Changing the session's "Context" / "used in total" figures.** They are
  computed from usage as they are today.
- **Pruning or rotating tool-output logs.**

---

## Done when

1. A provider call that fails and is retried produces one reply — the text
   from the failed attempt is not in the transcript, and a person watching the
   stream sees the answer once.
2. A tool call that arrived before the stream died is neither dispatched nor
   present in the transcript.
3. Tool arguments that are not valid JSON produce an error tool result whose
   text names the parse error and asks for valid JSON — on the Ollama and
   OpenAI-compatible paths, and for a non-object `input` on Anthropic — and
   the tool is not executed.
4. A tool call to an unknown opcode produces the text `no such tool: <name>`
   with `is_error` set; a refused call produces `denied: <reason>` with
   `is_error` set; neither contains a Haskell `show` rendering.
5. An unreadable tool call is never silently dropped: it always becomes a tool
   result the model sees.
6. `modelContextWindow` returns a non-zero window for every model — 128,000 for
   an unknown one — and a provider-prefixed id resolves as its bare model id.
7. The request budget is the model's window minus the output cap Seal asks
   for; no request is sent whose estimated size exceeds it.
8. When even the minimum kept history does not fit, the largest tool results
   are shortened until the request fits — the request is never sent over
   budget.
9. In one turn, the tool-result bodies the model sees total at most the turn
   budget (200,000 bytes, or 25% of the window when smaller); the largest are
   elided first, each keeping its reference line and a sentence naming its log
   file and how to read it.
10. `max_tokens` on a request is `min(configured cap, the model's known output
    limit)`, is settable as `max_tokens` in `config.toml`, and defaults to
    65,536.
11. A prompt-too-long rejection from the provider triggers exactly one
    recovery: the conversation is compacted (or, failing that, trimmed) and
    the request is retried once.
12. When the retry is rejected for size again, the turn fails with a cause
    that reads as the conversation being too large for the model, distinct
    from a generic provider error.
13. `max_model_retries` and `model_retry_base_delay_ms` govern both a
    transient provider error and an empty response; no hard-coded retry count
    remains in the loop.
14. The wait before attempt *n* is the configured base doubled *n−1* times,
    capped at 30 s, with jitter; and a provider's `Retry-After` lengthens the
    wait (capped at 10 minutes) rather than being ignored.
15. Retryability is decided in one place: 429, 5xx, 408, 504, 529 and a
    transport failure are transient; 401/403, 400 and a decode failure are
    not.
16. At 80% of the request's input budget (window minus output cap), the older
    history is replaced by a model-written summary and the recent tail is kept
    verbatim; the model is told to continue from the checkpoint.
17. The transcript shows a compaction marker where the summary was inserted,
    and the summary is readable there.
18. The full pre-compaction history still exists in the transcript on disk.
19. The next turn starts from the same checkpoint; the pre-summary history is
    not sent again and is not summarized twice.
20. A summarizer failure falls back to drop-oldest-with-notice and the turn
    continues; an over-large summary is shortened until it fits.
21. Repeat detection covers every opcode except `ASK_HUMAN` and `SHOW_HUMAN`,
    with the same thresholds (note on the 2nd–3rd identical call, block from
    the 4th) and the same note and block texts.
22. A blocked repeat is an error result and counts as a failed call in the
    session tally.

---

## Notes for the design phase

Facts the design should not have to rediscover — **not** requirements.

### Where each behaviour lives today

- **The loop** is `Seal.Agent.Loop`: `runTurnWithCompletions` (Loop.hs:225) →
  `go` (:360) → `goWithRetry` (:368) → `handleResponse` (:583) → `go` (:748).
  `aeMaxTurns` default 200; `aeMaxModelRetries` default 3 and
  `aeRetryBaseDelayMs` default 1000 (Config/File.hs:479/484), resolved per
  turn by `loopLimits` (TurnEngine.hs:1354) so a delegated child shares them.
- **The retry that matters today is the other one.** `providerStreamWithRetry`
  (Providers/Class.hs:416) wraps `streamComplete` in
  `exponentialBackoff 50_000 <> limitRetries 2` (Class.hs:410) — 50 ms, no
  jitter, no cap, ignores config. It is called at Loop.hs:497 with the *same*
  `onEvent` callback that appends to `collectedRef` (:450, :468), and
  `collectedRef` is created once before the race (:450). That is the
  duplication in section 1. `isTransientError` (Loop.hs:1023) is the
  7-substring list; `classifyProviderError` (Transcript/TurnFailure.hs:111)
  is the separate user-facing classification.
- **Text is streamed to the person from inside `onEvent`** via
  `ccSend (aeCaps env) delta` (Loop.hs:452-461) — so a retried attempt also
  re-sends text the person already saw. Whatever resets the accumulator per
  attempt must also decide what the person sees on a retry (the live preview
  is driven by `ccResponseStart`, Gateway/Send.hs:1321, which already clears
  the preview per model call).
- **`providerCompleteWithRetry`** is referred to in comments (Loop.hs:445) but
  no longer exists — the streaming path replaced it.
- **The stream watchdog** (`Seal.Agent.StreamTimeout`) races the provider call
  against the abort poll at Loop.hs:496-499: idle 300 s, total 1800 s.
- **The `Show` error texts** are at Loop.hs:793 (`show (Denied denyMsg)`) and
  :807 / :829 (`show e` for `DispatchError`). `DispatchError` is
  `OpNotFound OpName | Denied Text | ExecFailed Text` (ISA/Dispatch.hs:57)
  with a derived `Show`. `Seal.Command.Call.renderDispatchError`
  (Command/Call.hs:114) already renders these as sentences for the slash
  command path — a candidate to reuse.
- **The malformed-argument sites**: `argsOf` in Providers/OpenAIStream.hs:226-228
  (`fromRight Null (eitherDecodeStrict …)`) and `assistantBlocks` in
  Providers/OpenRouter.hs:322-324 (`Left _e -> Null`). The Ollama path
  (`parseToolCallRaw`, Ollama.hs:322-329, fed through `processTool`
  Ollama.hs:301-313) drops a call that fails to parse — `Left _ -> (s, evs)`
  — so the call vanishes; both shapes are in section 2.
  `StreamToolEnd … Value` (Providers/Class.hs:388) carries only the parsed
  value; there is no place to carry a parse error today. The Anthropic path
  has no parse step at all — `o .: "input"` (Anthropic.hs:180) takes the
  already-parsed object the API sends, and a non-object there fails the whole
  `decodeResponse`, losing the reply as a decode error. (The Anthropic API
  parses the arguments itself, so that path is mostly theoretical; the
  OpenAI-compatible and Ollama paths are where a bad `arguments` string
  actually arrives.)
- **The window table** is `Seal.Providers.ContextWindow` (prefix match,
  unknown → 0): claude-* 200 000, gpt-4o-* / gpt-4-turbo / llama3.1 128 000,
  llama3 8192, glm-5 1 048 576, deepseek-v4 1 000 000. `modelMaxOutputTokens`
  is in the same file (claude-* 64 000, gpt-4o-* 16 384, llama3 4096,
  glm-5 8192, else 0) and today only the gateway API reads it
  (Gateway/API.hs:1043-1044) — never the loop. **Note** the table's own
  claude-* output limit (64 000) is below the 65 536 Seal sends today, and
  Anthropic rejects a `max_tokens` above the model's limit with HTTP 400.
- **`needsTruncation`** = `contextWindow > 0 && totalEstimate > contextWindow
  - defaultMaxTokens` (Loop.hs:408-409), with `defaultMaxTokens = 65536`
  (Loop.hs:140, also `crMaxTokens` at :432). A window of 0 skips truncation
  entirely (Loop.hs:402-409). Budget passed to `truncateMessages`:
  `contextWindow - defaultMaxTokens - estimateTokenCount system [] tools`
  (Loop.hs:411-413). `truncateMessages` keeps `tcKeepRecent = 20`, then
  `shrinkToFit` down to `tcMinKeep = 2` and **returns those even if they are
  over budget** (ContextTruncation.hs:208-214) — the over-budget request is
  then sent. `aggressiveTruncate` / `aggressiveKeepCount = 5` exist and are
  called only from tests.
- **The truncation notice** is an injection
  (`InTruncationNotice`, Agent/Injection.hs:88) and every injection marker is
  matched by `classifyInjected` (Injection.hs:105) — a new checkpoint message
  needs a marker there (or should not be an injection at all).
- **`EKCompaction` already exists** as an entry kind (Transcript/Entries.hs:48)
  and `Reconstruct` handles it (Reconstruct.hs:145, :362) — but nothing
  writes one today. Its `erConvLen` drives the same prefix-diff cursor as
  every other entry, which is how a durable checkpoint would be recorded
  without breaking `conversation.jsonl`'s prefix-extension invariant
  (the invariant is documented at Handles/Transcript.hs:409-423).
- **The per-call cap** is `ttcMaxOutputBytes = 50_000` (Tools/Timeout.hs:64,
  config `[tool_timeout] max_output_bytes`), enforced both in the reader
  (Exec/Proc.hs:256-278) and in the transform (`applyTransform … cap`,
  Loop.hs:817). Every logged call's full output is in
  `<sessionDir>/tool-output/NNNNNN.log` with a `[output → …]` reference line
  (Tools/OutputLog.hs); the turn budget in section 3 is a *second*, turn-scoped
  cap on what is sent inline, at dispatch time (`dispatchOne`, Loop.hs:766).
  A turn-scoped counter has to live beside the loop's other per-turn state
  (`aeRepeatTrack`, the abort flag).
- **Repeat detection** is `Seal.ISA.RepeatDetect`: `repeatWindowCapacity = 16`
  (:87), `repeatScope = {SESSION_MANAGE, SESSION_GET}` (:93-94),
  `windowVerdict` warn 2–3 / block ≥4 (:128-132), `repeatWarnNote` /
  `repeatBlockedMessage` (:98-107). The track is per session and survives
  across turns (looked up at TurnEngine.hs:905); a call denied by the
  confirmation gate is not recorded (Loop.hs:783-787).
- **`ASK_HUMAN` / `SHOW_HUMAN`** are the two opcodes already excluded from the
  session tool tally (Transcript/ToolTally.hs) — the same exemption applies
  to the repeat scope.
- **The failure vocabulary** is `FailureCause` (Transcript/TurnFailure.hs:64)
  — a closed enum whose wire form is `causeWire`/`parseCause` (:265, :285);
  adding a cause means adding it in both, plus the headline (:203), the cause
  line (:222), and `providerOutcomeOf` (Gateway/Health.hs:210). The new
  "conversation is too large" cause is a wire change; an unknown tag from an
  older/newer build degrades to `CauseOther`.
- **`Retry-After` does not exist anywhere in `src`.** The provider's error
  today is a plain `Text` (`streamComplete :: … -> IO (Either Text
  StreamOutcome)`): the HTTP status and body are rendered into that text by
  each provider (`httpErrorText`, Anthropic.hs:221; OpenRouter.hs:522) and
  headers are not captured. Honouring a header means either putting it in
  the text (e.g. `HTTP 429 … [retry-after: 20s]`) or widening the return
  type — worth deciding before the design.
- **`Usage` is `Usage { uInput, uOutput }`** (Providers/Class.hs:284) and is
  constructed positionally as `Usage 0 0` in ~340 test lines — relevant only
  if a later change adds fields.
- **The config surface**: top-level keys `max_turns`,
  `max_model_retries`, `model_retry_base_delay_ms` (Config/File.hs:557-565,
  template config/templates/config.toml:32-36); the `[tool_timeout]` section
  carries `max_output_bytes` (:600). A new top-level `max_tokens` follows the
  same `Toml.dioptional (Toml.int …)` shape and needs the template line.
- **`loopLimits`** (TurnEngine.hs:1354-1375) is the single place per-turn loop
  limits are resolved, and a delegated child gets the same values
  (Delegation/Worker.hs:508-515) — a new limit belongs there too.
- **The session "Context" figure** is `lastNonZeroUsageTokens`
  (Gateway/Transcript.hs:1133) = input + output of the last non-zero
  response; unchanged by this feature.
- **`make check` / `make lint`** wrap `nix develop`; bare `cabal` reports false
  failures off-Nix. Two builds must not run at once in one workdir.

### Precedent from the other five harnesses

- **Fresh accumulator per attempt**: OpenCode mints a new assistant message id
  on a post-output retry (`step.ts:416`); Claude Code tombstones the partial
  and re-sends (`query.ts:712-734`); Hermes turns the dead stream into a
  synthetic stub and continues; Codex re-sends the whole request from history.
- **Parse-error feedback**: Codex `"failed to parse function arguments: {err}"`
  (`tools/handlers/mod.rs:108`); OpenCode emits a text error and does not
  execute; Hermes retries the API call 3× then injects a tool-role error.
- **Window as a fraction**: OpenClaw `min(window − reserve, floor(window ×
  0.85))` with a 20 000 reserve floor capped at 25%; OpenCode
  `window − max(15%, 16 000)`; Hermes `max(0.50 × window, 64 000)` capped at
  85%; Claude Code ~167 K of 200 K; Codex 90% of a 95% window.
- **One retry policy**: Claude Code 10 × 500 ms (2ⁿ, 32 s cap, jitter,
  Retry-After bypasses the cap); OpenCode 10 with a 10 s cap and a separate
  hours-long schedule for unreachable hosts; Hermes 3 with 600 s Retry-After
  cap; Codex 4 HTTP + 5 stream attempts; OpenClaw 8 transient / 16 rate-limit.
- **Summarize-then-keep-tail**: Hermes prune → summarize (protect first 3 / last
  20); OpenCode summary + 15 000-token verbatim tail; Codex summarize at 90%;
  OpenClaw prune → summarize keeping 20 000 tokens; Claude Code a four-stage
  ladder ending in an LLM summary.
- **Aggregate turn cap**: Hermes 200 000 chars/turn plus 30% of the window;
  Claude Code 200 000 chars per user message; OpenClaw 0.5 × context.
