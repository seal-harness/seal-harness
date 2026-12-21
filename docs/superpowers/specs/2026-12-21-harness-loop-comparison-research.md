# Harness loop comparison — research

**Date**: 2026-12-21. Source-level comparison of six harnesses' agent loops
(Codex, Claude Code, Hermes, OpenClaw, OpenCode, Seal). Companion to
`2026-12-21-harness-loop-hardening-requirements.md`.

# Harness loop comparison: Codex · Claude Code · Hermes · OpenClaw · OpenCode · Seal

Research date: 2026-12-19. Six independent read-the-source reports, one rubric
(same 10 questions per harness), constants taken from the code, absences marked
explicitly.

Repos read (all HEAD 2026-12-19):
- Codex — `openai/codex` 07dbaa6, Rust (`codex-rs/core/src/session/turn.rs`)
- Hermes — `NousResearch/hermes-agent` 22acdf5c, Python (`agent/conversation_loop.py` + ~60 `agent/turn_*.py`)
- OpenClaw — `openclaw/openclaw` cedf9f4c7, TS (`packages/agent-core/src/agent-loop.ts` + `src/agents/embedded-agent-runner/`)
- OpenCode — `anomalyco/opencode`, TS (`packages/core/src/session/runner/{llm,step}.ts`)
- Claude Code — local source snapshot `~/claude-code/src` (`query.ts` + `services/compact/`)
- Seal — `~/code/seal-harness` (`src/Seal/Agent/Loop.hs`, `Core/TurnEngine.hs`)

Full per-harness reports: `/Users/zoe/tmp/harness-loop/reports/*.md`
(hermes 39K, codex 32K, seal 30K, opencode 29K, claude-code 25K, openclaw 25K).

---

## 1. The shape of each loop

**Codex** — `run_turn` (`turn.rs:280`), a plain `loop {}` at `:607`. Each turn:
drain pending input → `run_sampling_request` → inner SSE loop → tool dispatch
(`stream_events_utils::handle_output_item_done` → `tools/parallel.rs`) → token
check. Outcome is a `SamplingRequestResult { needs_follow_up, … }`. **No
iteration cap anywhere in the tree**; the code says the quiet part out loud:
*"as long as compaction works well in getting us way below the token limit, we
shouldn't worry about being in an infinite loop"* (`turn.rs:934`).

**Claude Code** — `query()` → `queryLoop()` in `src/query.ts:241`, a single
`while (true)` with `state = next; continue` at 7 sites. Exit signal is derived
from the content blocks (`toolUseBlocks.length > 0`), never from `stop_reason`
(comment at `:556`: "stop_reason === 'tool_use' is unreliable"). No maxTurns in
interactive sessions; subagent forks hardcode 200.

**Hermes** — `run_conversation` → `_run_conversation_turn`; the `while` at
`conversation_loop.py:1750` loops over a *phase machine* (`_run_phase` over ~60
`turn_*.py` modules, 40-field `_LoopState`). `max_iterations` defaults to
`sys.maxsize`. On the cap it does a forced final answer (nudge + one toolless
request).

**OpenClaw** — `runAgentLoop` → `runLoop` (`packages/agent-core/src/agent-loop.ts:139`),
`while (true)` wrapping `while (hasMoreToolCalls || pendingMessages.length > 0)`.
No iteration cap in the core loop; the bound lives in the *embedded runner's*
attempt budget (`24 + 8×profiles`, clamped `[32,160]`) and in the tool-repeat
guard.

**OpenCode** — `SessionRunner.drain` (`packages/core/src/session/runner/llm.ts:97`),
an Effect generator: outer step loop + per-step attempt loop that re-enters the
provider on retry/compaction/continuation. `agent.steps` optional, unset by
default. On the last step it appends `MAX_STEPS_PROMPT` and refuses tools —
a real wrap-up.

**Seal** — `runTurnWithCompletions` (`Loop.hs:225`), tail recursion `go` →
`goWithRetry` → `handleResponse` → `go`. `aeMaxTurns` default 200. On
exhaustion: dead stop with the "(stopped: reached the N-turn limit…)" message.

Three shapes, then: flat `while` with continue-sites (CC, OpenCode), plain loop
(Codex, OpenClaw), and two recursions/phases (Seal, Hermes). The shape doesn't
predict anything; every other axis does.

---

## 2. The matrix

| | **Seal** | Claude Code | Hermes | OpenCode | Codex | OpenClaw |
|---|---|---|---|---|---|---|
| **max iterations** | 200 (config) | none interactive / 200 subagent | unlimited (`sys.maxsize`) | `agent.steps` optional | none | none in loop (retry budget 32–160) |
| **on cap** | dead stop + notice | dead stop | forced final answer | wrap-up prompt + tools refused | — | — |
| **provider retries** | **2, 50 ms base, no jitter, hard-coded** | 10, 500 ms, 2ⁿ cap 32 s, +25 % jitter | 3, 2 s base, 60 s cap, 0.5 jitter | 10, 2 s→10 s cap, jitter | 4 HTTP (200 ms, 2ⁿ, ±10 %) + 5 stream | 8 transient / 16 rate-limit, 1 s base, 30–60 s cap, jitter |
| **Retry-After** | ❌ | ✅ bypasses cap | ✅ ≤600 s | ✅ ≤15 min | ✅ absolute deadline | ✅ `max(jittered, retryAfter)` |
| **error taxonomy** | substring list (7 markers) | status + `x-should-retry` + `overloaded_error` | `ClassifiedError` + ~40 regex families | typed Effect error classes w/ `isRetryable` | `CodexErr::retry_policy()` enum | `FailoverReason` + classifier tables |
| **stream watchdog** | idle 300 s / total 1800 s | idle 90 s, SDK 600 s total | stale 180 s (scaled to ctx), api 1800 s | headers 300 s / chunk 900 s / total ∞ | idle 300 s only | idle 120 s (300 s self-hosted), first-event 120 s |
| **mid-stream partial** | **kept but duplicated across retry attempts** | tombstoned + discarded, non-stream fallback | kept as synthetic stub, continued | kept, fresh assistant id | items done are durable, retry re-sends whole | kept in place, retry re-sends from transcript |
| **ctx-overflow recovery** | ❌ (`aggressiveTruncate` dead) | legacy max_tokens recompute; reactiveCompact (gated) | full ladder: compress / 413 / image-shrink ×2 | compact-once then retry | 3 paths (full → guardian compact → trim-oldest) | compact-once → retry w/o compaction |
| **model fallback** | ❌ | `FallbackTriggeredError` on 529 | `_fallback_chain` + 5 autorecover cycles | ❌ | compaction model fallback | rotate_profile / fallback_model policy |
| **per-result cap** | 50 000 B, head-only | 50 K chars (per-tool overrides) | 100 K chars, also 15 % of window | 2000 lines / 50 KiB | 10 000 tokens (model policy ×1.2) | 16 K chars (32 K/64 K at 100 K/200 K ctx), 0.3×ctx |
| **aggregate / turn** | ❌ | 200 K per user message | 200 K / turn + 30 % of window | ❌ | ❌ | 0.5×ctx (or 4× per-result) |
| **truncation shape** | head only | persist + 2 KB preview | head 40 % + notice + tail | head+tail + cut note | middle-elided head+tail | head+tail (tail 30 %), spill-aware notes |
| **full output on disk** | ✅ always, numbered file + pointer line | ✅ oversize only, `<persisted-output>` | ✅ spillover dir | ✅ always, `tool_<id>` | ❌ (process handle instead) | ✅ spill file + `Full output: <path>` |
| **malformed tool JSON** | → `Null` (silent) | → `{}` + `InputValidationError` | re-request 3×, then error result | text error, loop continues | `"failed to parse function arguments: …"` | rejected + `REJECTED_TOOL_CALL_RETRY_INSTRUCTION` + repair pass |
| **unknown tool** | `show` → `OpNotFound (OpName "X")` | `<tool_use_error>No such tool available` | `"Tool 'x' does not exist. Did you mean …"` | `No tool named "X" …` | `"unsupported call: X"` | `"Unknown tool id: … Did you mean …"` |
| **schema validation** | hand-written `opAuthorize` | Zod | `check_tool_args` (refusal text) | Effect/StandardSchema | serde only | schema hints via `tool-search-recovery` |
| **parallel tools** | **serial (`mapM`)** | concurrency-safe batch, max 10 | segmented, 8 workers, ordered results | every call forks a fiber | per-tool read/write lock | ordered launch, overlapping execution |
| **repeat detection** | only SESSION_MANAGE/GET: warn 2–3, block ≥4 | ❌ | 6 thresholds + stall guard 3 + identical-result stub 512 | ❌ | ❌ | note at 3, **block at 20**, + streaming repetition guard |
| **degenerate response** | retry ×3 | (no specific) | empty retries ×3 ($0.25 → 1) | 2 continuations | `end_turn:false` → re-enter | 2 reasoning-only, 1 empty, 12 nudges |
| **`max_tokens`** | 65 536 hard-coded | 32 k, capped 8 k, escalate 64 k | `None` → provider default | min(catalog, 256 k) fit to window | **never sent** | 32 768 default, dynamic `min(32768, max(8192, floor(w/2)))` |
| **length continuation** | 3 | 1 escalate + 3 nudges | 4 (3 Codex) | 2 | **none — turn ends** | 1 |
| **compaction** | ❌ (drop oldest, keep 20, min 2) | 4-stage ladder, ~167 K / 200 K | prune → summarize (0.50, 64 K floor) | summarize at w−max(15 %,16 K), keep 15 K | summarize at 90 % of 95 % window | prune → summarize at min(w−res, 0.85w), keep 20 K |
| **token counting** | chars/4, static prefix table (0 = unknown → off) | provider usage + chars/4 | rough chars/4, authoritative `prompt_tokens` | measured anchor + chars/4 | provider `total_tokens` + chars/4 | estimate + usage, no tokenizer |
| **usage accounting** | input/output only | input + cache read + cache write | normalized incl. cache tiers | in/out/reasoning/cache r/w + TTL + USD | in + cached + cache_write + reasoning | in/out/cache r/w + TTL + reasoning |
| **Anthropic thinking** | no signature, no redacted | ✅ strip on fallback | ✅ `anthropic_thinking_replay` | ✅ require-signature path | `encrypted_content` replayed | encrypted/redacted replay |
| **cancel** | 100 ms poll; SIGTERM→5 s→SIGKILL; reap 1 s | abortController; treeKill SIGKILL | interrupt bit; 1 s poll; tree kill | cooperative 5 s → fiber interrupt → TERM 3 s → KILL | 100 ms grace; TERM 50 ms grace → KILL | steering; TERM → 10 s → KILL |
| **child limits** | 3 concurrent, 600 s, depth 3 (hard cap) | no depth limit, 200 turns | depth 1, 10 concurrent | depth 2 | depth 1, 4 threads | depth 5, swarm 32/50/200 |
| **budget** | ❌ | ❌ (--max-budget-usd print only) | ❌ | ❌ | ✅ `RolloutBudget` (token units) | goal token budget only if set |

---

## 3. Where Seal is already better than most of them

Do not "fix" these into the median.

1. **Always-spool + addressable output.** Every logged opcode's full output goes
   to `<session>/tool-output/NNNNNN.log` at 0600/exclusive-create, and the model
   gets `[output → 000008.log, N bytes]` plus `SESSION_MANAGE read_output /
   summarize_output` paging. Only OpenCode always-spools; Codex has no disk
   pointer at all (it hands back a process handle). Seal's is the cleanest of
   the six because it's *uniform* — one rule, not "oversize only".
2. **The two-window stream watchdog with evidence.** Idle 300 s vs total 1800 s,
   total wins on ties, and the kill message reports chunks / bytes / elapsed /
   provider / model with the knob to raise. Claude Code has idle only;
   Codex has idle only; OpenClaw has idle only. Hermes and OpenCode are
   comparable. Seal's is the most truthful.
3. **Closed `FailureCause` + secret-free transcript.** Only Seal structurally
   forbids arbitrary exception text from reaching `conversation.jsonl` (the
   design note in `TurnFailure.hs` says the redaction machinery is
   *provenance*-based, so the enum makes the leak impossible by construction).
   Nobody else has this.
4. **The model is told its own previous turn failed** ("A previous turn failed:
   … (cause: …, ref …)") and `turn-in-flight` repairs a crash as
   `CauseInterrupted` at next start. Codex has an interrupted-turn guidance
   string; the rest just have a dangling user message.
5. **Abort race is the best of the six**: three-way (worker vs timeout vs
   abort) with abort winning, process-group SIGTERM → 5 s grace → SIGKILL, and
   a bounded 1 s reap.
6. **Turn-counter reset on blocking opcodes** — an ASK_HUMAN answer restores
   the full turn budget. Nobody else models "the human just spoke" this way.
7. **Sub-agent completions drain before every model request** (not just at turn
   start) — Hermes/Claude Code/OpenCode all had bugs in this area.
8. **Leaked-XML tool-call recovery** (GLM-via-Ollama) with orphan-tag,
   orphan-param, trailing-partial cleanup in a 512-char scan window. Only
   Hermes and OpenClaw also do this; Codex and CC do nothing.

---

## 4. Seal's gaps, ranked

### P0 — correctness bugs in the loop itself

**G1. A provider retry duplicates the partial text.**
`providerStreamWithRetry` retries *inside* the callback that appends to
`collectedRef` (Class.hs:420, Loop.hs:450–468), and `collectedRef` is never
reset between attempts. A stream that emits 500 tokens, dies on a transient
error, then succeeds on attempt 2 produces attempt-1 ++ attempt-2 in the
transcript and in the reply. Every other harness handles this deliberately:
CC tombstones and discards, OpenCode mints a fresh assistant message id,
Hermes builds a synthetic stub and continues, Codex re-sends whole.
*Fix:* give each attempt its own accumulator (pass `IORef [StreamEvent]` into
the retry body), or make `providerStreamWithRetry` take a
`onAttemptStart` hook that clears it. Either way this is a ~5-line fix and the
highest-value change in this list.

**G2. Malformed tool-call JSON becomes `Null` and the model gets a useless
error.** `argsOf` = `fromRight Null (eitherDecodeStrict …)`
(OpenAIStream.hs:226–228). The opcode dispatches with `Null`, `opAuthorize`
rejects it, and the model is told `FILE_READ requires {path:string}` — no
mention that its JSON was broken. All four peers that parse tool JSON give a
real parse error (see matrix row). Seal is also the only one with no schema
validation before dispatch — `opAuthorize` is hand-written field checks.
*Fix:* carry the `Either` out of `argsOf` into a synthetic
`StreamToolEnd`-with-error, and render the parse error as the tool result:
"your arguments were not valid JSON: <err>. Reissue the call with valid JSON."
This is the same shape as G1: an error that is currently swallowed.

### P1 — the loop has no way back from the two failure modes that matter most

**G3. No context-overflow recovery at all.** `aggressiveTruncate` /
`aggressiveKeepCount = 5` exist in `ContextTruncation.hs` and are referenced
only by tests — dead code. Nothing matches `context_length_exceeded` / "prompt
is too long". An overflow surfaces as `CauseProviderError` and ends the turn.
Every other harness retries: Hermes has a full ladder (compress, 413, image
shrink), OpenCode does one compact-then-retry, Codex has three distinct paths,
OpenClaw compacts once and retries without re-compacting, CC has PTL retries
inside the summarizer.
*Fix:* classify the overflow (`classifyProviderError` gains a cause), call
`aggressiveTruncate` on the message list, retry the request once, then fail.
The dead function is already written.

**G4. The context-window lookup silently disables truncation, and the budget
math can go negative.**
- `modelContextWindow` is a prefix table; unknown → **0** → `needsTruncation`
  false → *no truncation at all*. From the 493 sessions in
  `~/.seal/state/sessions`, real models in use: qwen4 (0), gemma4 (0),
  inkling-2-mini (0), amazon/ergo-1.0 (0). Only deepseek-v4/glm-5 hit the table.
  Provider-prefixed ids ("anthropic/claude-…", which `imageCostModelFor`
  explicitly anticipates) don't match either.
- The reserve is a flat `defaultMaxTokens = 65536` regardless of the model. For
  `llama3` (8192) the budget is `8192 − 65536 − system − tools` — negative.
  Hermes/OpenCode/OpenClaw all use a *fraction* of the window with a floor
  (OpenClaw: `min(w−reserve, 0.85w)`, reserve floor 20 K capped at 25 % of w).
- `shrinkToFit` stops at `tcMinKeep = 2` and then **sends anyway**
  (ContextTruncation.hs:208–214) — no error, no recourse.
*Fix:* (a) unknown model → conservative default (128 K) instead of 0; normalize
the id (strip `provider/`, lowercase) before lookup; (b) reserve =
`min(defaultMaxTokens, contextWindow/4)`; (c) when even `tcMinKeep` overflows,
truncate the largest tool results in place rather than giving up — Seal is the
only harness whose per-result cap is a fixed byte count with no window scaling,
so it can't lean on that.

**G5. No aggregate per-turn tool-output budget.** 50 KB/call × N calls. Hermes
has 200 K/turn + 30 % of window, CC 200 K per user message, OpenClaw 0.5×ctx,
Codex a 10 k-token model policy applied to history. Seal: per-call cap only.
With 20 parallelish reads a single request can carry a megabyte.
*Fix:* a turn-scoped byte budget (e.g. `min(200_000, 0.3 × window)`), spent
largest-first, with the same head+pointer treatment for anything over budget.

### P2 — retry/classification quality

**G6. Two disconnected retry regimes, and the one that matters is the weak
one.** `aeMaxModelRetries = 3` / `aeRetryBaseDelayMs = 1000` (configurable,
backoff capped at 30 s) are used **only for degenerate responses**. Transient
provider errors retry inside `providerStreamWithRetry` with a hard-coded
`exponentialBackoff 50_000 <> limitRetries 2` — 2 retries, 50 ms base, no
jitter, no cap, ignores config. 50 ms is nothing against a 429. Everyone else
is at 8–10 attempts with a 500 ms–2 s base and jitter; Hermes additionally caps
Retry-After at 600 s, OpenCode at 15 min, CC lets Retry-After bypass the cap.

**G7. No Retry-After honoring** (grep: absent from `src`). Every peer honors it.

**G8. `isTransientError` is a 7-string substring list** ("could not reach",
"connection or transport error", HTTP 429/500/502/503/504). Missing: 408, 529,
`overloaded_error`, provider-specific. Peers all have a typed taxonomy, and
Hermes/OpenClaw still keep regex fallbacks for message text. Seal's
`classifyProviderError` (for the *user-facing* cause) is separate and
reasonable — but the retry decision doesn't use it.

**G9. Error text to the model is Haskell `show`.** Unknown tool →
`OpNotFound (OpName "FOO")`, denial → `Denied "…"` (Loop.hs:793, 807). Every
peer writes a designed sentence. This leaks internal representation into the
model's context on its most informative error path.

### P3 — context quality

**G10. No compaction.** Truncation = drop-from-the-front + a synthetic notice.
No summary, no protect-first-N, no tool-result pruning. Hermes: 0.50 threshold,
protect first 3 / last 20, prune placeholders before summarizing, full failure
ladder. CC: 4-stage (snip → microcompact → collapse → autocompact). Codex:
90 % threshold, LLM summarize. OpenCode: summary + 15 K verbatim tail +
60 K-token precompute. OpenClaw: prune → summarize, 0.85 threshold, 20 K tail.
Seal loses the entire early conversation to a notice instead of a checkpoint.

**G11. Repeat detection covers 2 of 5 opcodes.** `repeatScope =
{SESSION_MANAGE, SESSION_GET}` — from one incident (session 20261022-174851-823).
Hermes covers every tool (identical-call 3 / cycle 4 / identical-result stub),
OpenClaw notes at 3 and blocks at 20 plus a streaming text-repetition guard.
A model looping on `FILE_READ` or `SHELL_EXEC` is not caught.

**G12. `max_tokens = 65536` is a constant** — not configurable, not clamped per
model, and `modelMaxOutputTokens` (which exists) is only used by the gateway
API. `llama3`'s table entry is 4096.

**G13. No cache-token accounting.** `Usage {uInput, uOutput}` only; no
`cache_read` / `cache_creation` / `cached_tokens`. All five peers track them
(OpenCode even tracks the cache TTL). Given Seal's cost-per-token thesis this
is a measurement hole.

**G14. Anthropic thinking replay is incomplete.** `CbThinking` is re-sent with
no `signature` field and `redacted_thinking` is unsupported
(Anthropic.hs:126). Real extended-thinking models reject unsigned thinking.

### P4 — throughput / polish

**G15. Tool calls are strictly serial** (`mapM dispatchOne toolUses`).
Defensible for Untrusted opcodes; but read-only ops could run concurrently.
Peers: CC 10, Hermes 8 (segmented around barriers), OpenCode unbounded fibers,
Codex per-tool locks, OpenClaw ordered-parallel.

**G16. Max-turns dead stop** (no wrap-up message). OpenCode and Hermes both
give the model one final, tool-less turn.

**G17. Degenerate-empty responses get a retry but no nudge.** OpenCode injects
"Your previous response had no visible output…", OpenClaw has 12 scripted
nudges, Hermes 3. Seal retries the same request unchanged.

**G18. Five opcodes bypass the output cap and the transform stack entirely**
(SECRET_MANAGE, ASK_HUMAN, SHOW_HUMAN, SKILL_LOAD, SKILL_MANAGE load). Their
results are unbounded. Probably intentional for secrets; the others deserve a
cap.

---

## 5. What this says about making the loop bulletproof

The peers converge on five invariants that Seal mostly has half of:

1. **A failed attempt must not leave residue.** (Seal violates: G1, G2.)
2. **Every error the model caused must be reported to the model in words it can
   act on.** (Seal violates: G2, G9.)
3. **The loop must be able to recover from the two predictable hard stops —
   context overflow and output truncation.** Seal has output-truncation
   continuation (3×, good) and no overflow recovery (G3, G4).
4. **Context growth must be bounded by a *fraction of the window*, not a
   constant.** Seal uses constants in three places: the truncation reserve
   (65536), the per-result cap (50 000 B), and no aggregate (G4, G5).
5. **Retry policy belongs in one place, driven by a taxonomy, honoring the
   server's directive.** Seal has two policies, one of which is a hardcoded
   50 ms/2 (G6–G8).

A minimal fix set, ordered by value/effort:

| # | change | effort |
|---|---|---|
| G1 | fresh accumulator per stream attempt | ~5 lines |
| G2 | surface the tool-JSON parse error as the tool result | ~30 lines |
| G4 | unknown model → 128 K; strip provider prefix; reserve = min(64 K, w/4); don't send an over-budget request | ~40 lines |
| G3 | classify overflow → `aggressiveTruncate` → retry once | ~50 lines |
| G6–G8 | one configurable retry policy with jitter + Retry-After + real taxonomy, applied to both provider errors and degenerate responses | ~150 lines |
| G5 | per-turn aggregate tool-result budget | ~60 lines |
| G11 | widen `repeatScope` to all opcodes (keep the per-session window) | ~10 lines |
| G9 | designed error sentences instead of `show` | ~40 lines |
| G13 | cache-token fields in `Usage` | ~30 lines |
| G12 | clamp `crMaxTokens` by `modelMaxOutputTokens` when known | ~10 lines |
| G10 | LLM checkpoint compaction | design work |

G1–G5 are the ones that "bulletproof" actually means. Everything below P1 is
quality-of-life.

---

## 6. Things seen in peers worth stealing that Seal has no slot for

- **CC's "error withholding"** — recoverable API errors are suppressed from the
  stream and only surfaced if recovery fails, because hosts kill a session on
  any `error` field.
- **Codex's `normalize` on the request clone** — synthetic ids are *stable
  across retries* by design "to preserve prompt-cache reuse".
- **Hermes's prompt-cache discipline as an invariant** — `api_content`
  sidecars replay the exact bytes previously sent; nudges go at the *end*
  (appended to the newest tool row), never the front of the list; ids are
  deterministic (`<id>_d<n>`).
- **OpenCode's dual retry budgets** — unreachable-provider failures get their
  own 1-hour schedule that doesn't spend the general retry allowance;
  certificate failures are never retried.
- **OpenClaw's one-shot flags that only reset on a *successful* model
  response** — so overflow/degenerate recoveries cannot ping-pong forever.
- **Codex's `RolloutBudget`** — the only real token budget of the six.

---

## 7. Method / caveats

- Every constant above was read from source by an explorer and, wherever it
  mattered for a Seal recommendation, re-checked by me directly (`Loop.hs`,
  `ContextTruncation.hs`, `OutputTransform.hs`, `OutputLog.hs`,
  `StreamTimeout.hs`, `Tools/Timeout.hs`, `Providers/Class.hs`,
  `Providers/ContextWindow.hs`, `Config/File.hs`, `ISA/RepeatDetect.hs`).
- Claude Code is a source **snapshot** (`~/claude-code/src`, no git). Six
  `feature()`-gated modules (`reactiveCompact`, `contextCollapse`,
  `cachedMicrocompact`, `snipCompact`, `snipProjection`, `query/transitions`)
  are `require()`d by `query.ts` but absent from the snapshot — those paths are
  described from call sites only, so CC's PTL recovery is the least-verified
  column.
- Hermes's hinted filenames (`tools/tool_output_limits.py`,
  `tools/tool_result_storage.py`, `agent/context_engine.py`) are shims or
  nonexistent; real code is `tools/results.py` and `agent/turn_*.py`.
- OpenClaw's `codegraph index` wedges on the 1.1 GB tree (it stalled one
  explorer for 6 min and timed out a second at 1200 s). Findings there come
  from `rg`/`grep`/file reads plus the first explorer's 600 KB of raw output.
- Codex's and OpenClaw's explorers reported that the session's tool-output
  transform was rewrites identifiers in `rg` output; they re-derived claims
  from direct file reads.
