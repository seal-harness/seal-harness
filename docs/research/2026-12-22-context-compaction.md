# Context Compaction Across Harnesses — Research Note

**Date:** 2026-12-22
**Author:** Zoe
**Status:** Research complete (docs + source where available)

> Working answer to: how do the top harnesses actually make room when the
> context window fills? What's borrowed, what's cheap, what's worth copying
> into Seal Harness.

Confidence markers: **[S]** = read in source/docs, **[D]** = vendor docs,
**[R]** = reverse-engineered write-ups (closed source, treat as strong hint).

---

## 1. The one-line summary

Every serious harness converged on the same skeleton:

1. **Prevent** — cap tool output *before* it enters context (spill to disk, keep a preview/pointer).
2. **Prune** — delete old tool results cheaply, no LLM call.
3. **Summarize** — one structured checkpoint with fixed sections, keeping the recent tail verbatim.
4. **Recover** — overflow error handling that does an emergency collapse and retries once.

The differences are in *when* each fires, *what is guaranteed never to be dropped*,
and *whether compaction is a mutation or an append*.

---

## 2. Per-harness notes

### Claude Code — 5-layer cascade **[R]**
Escalates cheapest-first, before every model call:

| Layer | Mechanism | Cost |
|---|---|---|
| 0 | Tool result budget: >50K chars → persist to disk, 2KB preview + path in context | zero |
| 1 | History snip (feature-gated): drop stale scaffolding; frees tokens counted into threshold | zero |
| 2 | Microcompact: drop old tool-result bodies; two paths — cold cache edits messages, hot cache uses server-side `cache_edits` so the prompt prefix cache stays warm | zero API calls |
| 3 | Context collapse (~90%): background "marble_origami" agent stages span summaries, commits them as `<collapsed>` placeholders. **Read-time projection** — original messages stay in the JSONL; a commit log records which spans are folded | one fork, non-destructive |
| 4 | Auto-compact (~93% effective): full model summary; structured contract (user intent, decisions, files touched, errors+fixes, pending tasks, next step). Rehydration: boundary marker + summary + re-read recent files + todo list + plan state | one API call, irreversible |
| 5 | Reactive: on HTTP 413 `prompt_too_long`, keep last 4 messages and retry | emergency |

Also: session-memory compact (uses persistent memory to rebuild segments), idle
compaction, and `/compact [focus...]` to steer the summary.

**Takeaway:** the interesting part is levels 0–3. Everything is designed so the
LLM summary is the *last* resort, not the first.

### Codex CLI — remote compaction v2 **[S]**
- Client appends `{"type":"compaction_trigger"}` to the normal Responses request;
  server returns **one** `{"type":"compaction","encrypted_content":...}` item.
- History is rebuilt as: retained real user messages verbatim (newest-first, ~64k
  token budget [R]) + freshly re-injected initial context (developer
  instructions, AGENTS.md, env) + the opaque compaction item.
- The blob is opaque on purpose — it preserves the model's *latent* understanding,
  not a human-readable summary.
- Non-OpenAI providers fall back to local summarization: a handoff summary stored
  as a user message starting with "Another language model started to solve this
  problem…".
- Knobs: `model_auto_compact_token_limit`, `..._scope: total | body_after_prefix`,
  `model_post_turn_compact_threshold_percent`, pre/post-compact hooks.
  `token_budget` feature: compaction just **resets the window without summarizing**.
- Codex warns that long threads and *repeated* compactions reduce accuracy.

**Takeaway:** keeping user messages verbatim across the boundary + opaque
server-side state is the state of the art for fidelity. We can copy the first
half; we can't copy the second.

### OpenCode — compaction is a message **[S]**
- Estimate before each call (JSON serialize, 4 chars/token); trigger at
  `limit − max(requested_output, buffer)`. Default buffer 15% of window, ≥16k.
- Keeps a tail: `keep.tokens` default **15,000**; tail selection walks whole
  turns backwards, `splitTurn` if a turn doesn't fit.
- Compaction is written as a normal inbox `Part` in the history (visible,
  replayable, an anchor) — not a hidden state mutation.
- Runs on a hidden `compaction` agent with **all tools denied**.
- **Incremental**: previous summary passed as `previousSummary`, new summary
  merges into it; old compaction pairs hidden from input.
- Overflow (`provider rejected as too long`): replay the triggering user message
  after compaction, rewriting media attachments as `[Attached type: name]`.
- Background precompute: starts summarizing up to 60k tokens before threshold.

**Takeaway:** previous-summary-merges-in is right. Compaction-as-a-history-entry
is a very clean model and matches our append-only transcript rule.

### Gemini CLI **[S]**
- `compressionThreshold` default 0.5 of context `[D]`.
- Split point keeps the newest **~30% of turns** verbatim.
- Compression prompt: private `<scratchpad>` then a rigid `<state_snapshot>` XML
  with `overall_goal`, `key_knowledge`, `file_system_state`, `recent_actions`,
  `current_plan` — a schema, so the summary is a drop-in for the trimmed history.
- **Reverse token budget**: iterate history newest→oldest counting tool-response
  tokens; once over `COMPRESSION_FUNCTION_RESPONSE_TOKEN_BUDGET`, older large
  tool responses are truncated to their **last 30 lines and saved to a temp file**.
- High-fidelity decision: send the *original* pre-split history to the summarizer
  if it fits the model's window, else the truncated one.
- Failure guard: `hasFailedCompressionAttempt` blocks re-expansion until forced.

**Takeaway:** the rigid output schema is a real quality win and costs nothing.
The "keep last 30 lines + pointer to file" trick for old tool output is directly
portable.

### Aider — budgeted, not summarized into oblivion **[S]**
- Repo map: tree-sitter tags + Personalized PageRank, token budget = 1/8 of the
  input window clamped 1,024–4,096 (`--map-tokens`); binary search to ~15% of budget.
- Chat history: threshold = 1/16 of window clamped 1,024–8,192; a background
  thread summarizes the older part with the **cheap "weak" model**, keeping
  roughly half the budget word-for-word.
- Philosophy: context is a *budgeted artifact*, not a transcript that grows.

**Takeaway:** use a cheap model for the summarization call. There's no reason
the checkpoint should be written by the same model that's mid-task.

### Cline **[D]**
- Auto-compact at ~80%, always on; Focus Chain todo list persists across it.
- `/newtask`: agent proposes a *distilled* structured handoff (plan, decisions,
  relevant files, next steps) the operator can edit before committing — a fresh
  task with a clean window, not a summary in the old window.
- Docs are blunt: auto-compact is a guardrail, the workflow is scoping tasks.

**Takeaway:** the human-approved handoff is a nice escape hatch we don't have.

### Cursor **[D]**
- Summarization at the limit; **latest user request kept word for word** (3.24);
  facts from early in the conversation no longer dropped; near the limit it
  *reuses a summary started in the previous turn* instead of restarting it.
- "Dynamic context discovery": long tool responses become files the agent can
  `tail`; after summarizing, the **chat history itself is given to the agent as a
  file** so it can search it to recover details missing from the summary.
- Composer is trained **with compaction in the loop**: at a fixed trigger it gets
  a synthetic "summarize" query, scratch space to think, then loops with summary
  + conversation state (plan state, remaining tasks, number of prior
  summarizations).

**Takeaway:** "the history is a file I can search" is the single cheapest thing
on this page. It turns lossy compression into lossy compression *with an undo
path*.

### Hermes **[S]**
- Dual layer: gateway hygiene at **85%** (rough estimate, safety net between
  turns) and in-loop `ContextCompressor` at **50%** (real reported usage).
  Running both at 50% caused premature compression every turn.
- Compression algo, in order: prune old tool results (no LLM) → protect head
  (first 3 messages) → protect tail by **token budget (~20K**, 20% of threshold) →
  LLM-summarize the middle with a structured template → iterative update on
  later compactions.
- Budgets are derived from the *threshold*, not the window; image-aware char
  counting so 5 images don't count as tiny.
- **Micro-compaction**: after every normal turn, absorb exactly one old exchange
  into a *single rolling summary*; cursor is recovered from the transcript by
  finding the last summary marker. **User messages are never summarized** —
  exchanges start at the assistant message.
- Credentials are replaced with `[REDACTED]` in summaries.
- Pluggable context engine (`context.engine: compressor | lcm | …`).

**Takeaway:** the rolling-summary micro-compaction (bounded per-turn cost, no
big cliff) is the best cost shape here. 50% threshold is aggressive but cheap:
it means compression happens while the cache is warm and the transcript is small.

### OpenClaw **[S]**
- Fires before a request at `min(85% of window, window − compaction reserve)`,
  also on overflow and `/compact`.
- One **checkpoint** with fixed sections, a stated budget, the previous
  checkpoint updated in place, and **the user's own messages quoted verbatim**
  (very long messages keep their opening + a pointer to full text).
- `keepRecentTokens` default **20,000** kept verbatim after the checkpoint.
- **Memory flush**: a silent agentic turn *before* compaction writes durable
  state to memory (soft threshold 4,000 tokens below compaction; force at 2MB
  transcript); runs after the reply is delivered, in a detached view of the
  conversation, `NO_REPLY` so the user sees nothing. On by default.
- Idle compaction: precompute a summary while an idle session's cache is still
  warm; use it only if the session returns after cache expiry.
- Pruning is separate from compaction: drop old tool results from the in-memory
  prompt without rewriting the transcript.
- Chunked summarization: split by token share (base ratio 0.4, min 0.15, safety
  margin 1.2), summarize parts, **merge** with explicit "MUST PRESERVE" list
  (active tasks + status, batch progress like `5/17`, last request, decisions +
  rationale, TODOs/constraints/commitments; prefer recent over older).
- Identifier preservation policy: preserve UUIDs, hashes, tokens, hostnames,
  IPs, ports, URLs, filenames verbatim.
- Tool-result `details` are stripped before compaction — untrusted/verbose
  payloads never reach the summarizer.
- Failure fallback string: `"No prior history."`

**Takeaway:** the memory flush is the direct answer to "compaction loses the
thing I cared about" — dump to durable memory *first*, then summarize. We have a
memory system; this is a one-turn hook.

### OpenHands — condensation as an append-only event **[S]**
- `Condensation` event carries `forgotten_event_ids`, `summary`,
  `summary_offset`; nothing is ever deleted from the store. `View.from_events`
  filters forgotten ids and inserts the summary at the offset — a tombstone,
  like Kafka.
- **Manipulation indices**: the condenser may only cut and insert at points
  where tool-call/result pairing and message roles stay valid. This is the fix
  for the classic "unexpected tool_use_id" bug.
- Strategies: `LLMSummarizingCondenser` (rolling text), `StructuredSummaryCondenser`
  (forced 17-field `StateSummary` via function calling), `LLMAttentionCondenser`
  (LLM ranks events by importance and keeps the top-N — **no summary text**).

**Takeaway:** the manipulation-index constraint is a correctness requirement, not
an optimization. If we split a tool_use/tool_result pair the provider errors.
We already do `alignToolPair` in `truncateMessages` for the same reason.

### DeepSeek Harness / Anthropic API / others **[S]/[D]**
- **DSH**: `compaction-basic` plugin — pressure detection on `agent/pre-step`,
  overflow on `agent/request-error`; tool-result pruning runs **before** summary
  compaction; retry loop only reopens when the replacement generation advances
  (guards against a compaction that didn't shrink anything).
- **Anthropic API** now ships compaction natively: `compact_20260112` in
  `context_management.edits`, trigger default 150k (min 50k),
  `pause_after_compaction`, `instructions`; the returned `compaction` block is
  round-tripped and the API drops everything before it. Also on-demand
  compaction (`compact-2026-09-04`), background compaction, keep-recent-turns.
  Separately `clear_tool_uses_20250919` (default trigger 100k, keep last 3 tool
  uses) — server-side pruning of tool output.
- **Hermes/OpenClaw** both expose the context engine as a **plugin point**.

---

## 3. Cross-cutting patterns worth stealing

| Pattern | Who | Why it matters |
|---|---|---|
| Spill large tool output to disk, keep a pointer + preview | Claude Code, Cursor, Gemini, OpenClaw | Removes most of the pressure before any summarization |
| Prune old tool results *before* summarizing | Hermes, DSH, Claude Code, Anthropic API | Free, and tool bodies are the bulk of the tokens |
| Structured summary schema (fixed fields) | Gemini (`<state_snapshot>`), OpenCode (checkpoint), Hermes | Summary becomes a drop-in replacement; fewer dropped facts |
| User messages verbatim, never summarized | Hermes, OpenClaw, Codex, Cursor | Intent is the thing you can't reconstruct |
| Keep a recent tail by token budget, not message count | Hermes (~20k), OpenCode (15k), OpenClaw (20k) | Fixed counts break on agentic turns with huge tool results |
| Incremental: next summary merges the previous one | Hermes, OpenCode, OpenClaw | Avoids summary-of-summary drift |
| Compaction is an append, never a mutation | OpenHands, OpenCode, Seal ISA design | Auditability; `--resume` and replay stay honest |
| Cheap/auxiliary model writes the summary | Aider, Hermes, OpenCode | Cost + the working model stays on task |
| Tool-pair boundary discipline | OpenHands manipulation indices, OpenClaw pairing repair, Seal `alignToolPair` | Correctness, not polish |
| Guard against non-shrinking compaction | Gemini `hasFailedCompressionAttempt`, DSH generation check | Prevents a compaction loop that eats the window |
| Memory flush before compaction | OpenClaw | Durable memory gets the good stuff before the lossy pass |
| History available as a file for search after compaction | Cursor | Gives the agent an undo path for lossy compression |
| Background/precomputed summary while cache is warm | Cursor, OpenCode, OpenClaw idle | Compaction latency disappears |
| Threshold relative to the *usable* window (minus output reserve) | Hermes, OpenClaw, OpenCode | Compaction at 85% of a window with 32k of output is 85% wrong |

---

## 4. Where Seal Harness stands today

Read from `~/code/seal-harness`:

- `Seal/Agent/ContextTruncation.hs` — pure token estimate (chars/4, image cost
  models per provider) and `truncateMessages`: keep the last `tcKeepRecent = 20`
  messages, `alignToolPair` so a tool_use/tool_result pair is never split,
  `shrinkToFit` down to `tcMinKeep = 2`, insert a truncation notice.
  `aggressiveTruncate` for prompt-too-long recovery (keeps `aggressiveKeepCount`).
- `Seal/Agent/Loop.hs:411` — truncation is a **per-request transient**; the
  on-disk transcript keeps the full conversation. Unknown models skip it.
- `ContextWarning` — warns the operator at a percentage and says "start a new
  session". **There is no compaction path today.** The ISA spec
  (`isa-plan.md` §SESSION_COMPACT) already describes `SESSION_COMPACT` as
  "Context compacted via LLM summarization. Original transcript preserved.
  Compaction is a new transcript entry, not a mutation." — the design is
  right; it isn't built.

So the gap is exactly one layer: **summarize instead of drop**. Right now,
past `tcKeepRecent` messages, information is simply gone from the model's view
with a one-line "older messages were truncated" notice.

## 5. Proposal for Seal Harness (ranked, cheapest first)

1. **Prune before truncate** (no LLM). Before dropping whole messages, replace
   old tool-result bodies with a stub (`[tool output elided — NN kB]`) and keep
   the assistant's tool call + the result's first/last lines. Matches what
   Hermes/Anthropic/DSH do first, and it's pure code in the same module.
2. **Token-budget tail, not a message count.** Replace `tcKeepRecent = 20` with
   a token budget derived from the window (e.g. 15–20k), falling back to the
   count as a floor. A single `aggressiveTruncate`-sized tool result currently
   blows through 20 messages' worth of budget.
3. **`COMPACT` as a new transcript entry** (append-only, per the ISA). One
   structured checkpoint — sections for objective / decisions / files+state /
   errors+fixes / remaining work / next step — plus a verbatim tail of the user's
   messages. Written by an auxiliary cheap model. The original transcript stays
   intact; the model sees checkpoint + tail. Reuse `truncateMessages`' pairing
   invariant at the boundary.
4. **A memory-flush hook** one turn before compaction (OpenClaw's shape, inverted
   for us: the operator sees nothing, our `MEMORY_MANAGE`/daily-note writes
   survive). We already have the durable-memory substrate; the missing piece is
   the trigger.
5. **Session-search as the undo path.** After a compaction, give the agent a
   pointer to its own transcript (`SESSION_MANAGE` search already exists) so a
   detail lost in the checkpoint can be recovered. Cursor's history-as-a-file.
6. **Threshold = min(85% of window, window − reserve).** One predicate, one
   place, unit-testable (like `contextWarning`). Never compact at a fixed message
   count again.
7. **Plug point, not a hardcode.** Hermes and OpenClaw both let the engine be
   swapped. Our ISA + plugin boundary is the natural version: a `Compactor`
   record / typeclass with a default `llmSummary`, and `truncateMessages` as the
   `neverLosePairing` invariant.

Non-goals: opaque server-side compaction (Codex/Anthropic) — we're a
provider-agnostic harness; and training-time compaction-in-the-loop (Cursor) —
not available to us.

---

## Sources

- Claude Code 5-layer pipeline: harrisonsec.com/blog/claude-code-context-engineering-compression-pipeline;
  reverseengineeringclaudecode.com/chapters/09-five-layer-compaction-pipeline;
  claude-harness.dev/en/articles/06-context-management; wzf1997.github.io/claude-code-guide
  chapter-10 (context collapse); code.claude.com/docs/en/context-window. **[R]**
- Codex: openai.com/index/unrolling-the-codex-agent-loop; github.com/openai/codex
  `core/src/session/context_window.rs`, `compact.rs`, `compaction_replacement.rs`;
  gist.github.com/osolmaz/a38acf6e522df67530e3ed47c80fdcd5 (remote compaction v2
  measurements). **[S]**
- OpenCode: opencode.ai/docs/compaction, v2.opencode.ai/compaction,
  github.com/anomalyco/opencode `packages/core/src/session/compaction.ts`,
  daiw.org/manual/opencode/compaction (Chinese source walkthrough). **[S]**
- Gemini CLI: geminicommands docs configuration, `packages/core/src/context/chatCompressionService.ts`,
  `packages/core/src/core/prompts.ts` (compression prompt),
  leslieo2.github.io/posts/context-engineering. **[S]**
- Aider: aider.chat/docs/repomap.html, aider.chat/docs/config/options.html,
  masihmoafi.com/blog/aider-under-the-hood, lossless-group.github.io/context-v-corpus/corpus/aider. **[S]**
- Cline: docs.cline.bot/features/auto-compact, /features/slash-commands/new-task,
  /getting-started/understanding-context-management. **[D]**
- Cursor: cursor.com/docs/agent/prompting, docs.cursor.com/agent/chat/summarization,
  cursor.com/blog/dynamic-context-discovery, cursor.com/blog/self-summarization,
  release notes 3.24. **[D]**
- Hermes: hermes-agent.nousresearch.com/docs/developer-guide/context-compression-and-caching,
  /docs/developer-guide/micro-compaction; source `~/code/hermes-agent/agent/context_compressor.py`. **[S]**
- OpenClaw: docs.openclaw.ai/concepts/compaction, /concepts/context,
  /reference/session-management-compaction/housekeeping, /compaction;
  source `~/code/openclaw/src/agents/compaction.ts`. **[S]**
- OpenHands: docs.openhands.dev/sdk/arch/condenser,
  github.com/OpenHands/software-agent-sdk `sdk/context/condenser/` and
  `sdk/event/condenser.py`. **[S]**
- Anthropic API: platform.claude.com/docs/en/build-with-claude/compaction,
  compaction-threshold, compaction-on-demand, compaction-background. **[D]**
- DSH: `~/Documents/agent-notes/knowledge-base/agent-frameworks/deepseek-harness.md`.
