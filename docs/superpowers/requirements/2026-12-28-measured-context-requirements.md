# Context use is measured, not guessed — Requirements

**Status**: approved (2026-12-28, operator; all four flagged defaults accepted
in the same session; branch placed on `fix/context-window-prompt` by the
operator).
**Branch**: `fix/context-window-prompt`
**Scope**: the "does the next request fit the model's context window" decision
is anchored on the provider's reported token count rather than a
from-scratch estimate, and the estimator no longer counts what the provider is
never sent.

## Approval record — the defaults taken

1. **Source of truth: the reported usage.** Anchor on the `uInput` the provider
   reported for the last request (zero extra API calls), not a count-tokens
   endpoint (which only Anthropic has, and costs a round trip per request).
2. **Branch**: `fix/context-window-prompt` (PR #494), per the operator.
3. **`seal analyze` replay is in scope.** It calls the loop's own
   `planRequest`, so it reports the decision the loop would make today.
4. **Anchor reset.** The measurement is discarded and the estimate used when
   the system prompt, the tool set, or the model changed since the measured
   request, or after a compaction.

## Why

Session `20261228-153132-412` stopped with "Request not sent: this conversation
is too large for the model's context window, and no choice was made" at an
input of **263,851** tokens on a model with a **1,000,000**-token window.

`estimateTokenCount` said **804,018**: 571,956 of that was `CbThinking`
(characters ÷ 4), which the OpenAI-compatible encoder that serves
`ollama-cloud` never sends — its own comment says so. Strip the thinking and
the estimate is ~232k, matching the provider's 263,851.

The same over-count is recorded on the earlier session `20261219-225206-751`
(estimated 954k of a 1M window; provider recorded 218k), and the
analyze-subcommand design (§12) already lists "Estimate counts thinking the
provider path drops" as a known risk whose fix is the loop's.

## Behaviour

- **The context-window check measures what the provider saw.** The figure that
  decides whether the next request fits is the provider's reported input token
  count for the last request, plus an estimate of only the messages appended
  since. It is not re-derived from the whole conversation.
- **The estimator counts only what is sent.** Content the provider's encoder
  drops (thinking on an OpenAI-compatible endpoint) is not counted; content it
  sends (thinking on Anthropic and on the native Ollama API) is.
- **Where there is no measurement, Seal falls back to the estimate.** A first
  request, or a provider that reported zero usage, is estimated as it is today.
- **A changed request is not anchored.** When the system prompt, the tool set,
  or the model differs from the measured request, or a compaction has folded
  the history, the measurement is dropped and the estimate used.
- **The threshold is unchanged.** Still the existing share of the usable window
  (the same point Seal uses today to start compaction). Only the figure that is
  compared to it changes.

## What the user sees

A session that has used 264k tokens of a 1M-token window **continues normally**:
no question, no compaction.

The context-full question ("This conversation is too large for the model's
context window. What would you like to do?") appears only when the measured
figure is actually at the threshold.

The session's reported context numbers — the status bar's `Context N%`, the
"this session is at N% of the model's context window" warning, and the
`seal analyze` calibration — agree with the token counts the provider reported.

## Constraints

- **Never count what the provider is not sent.** A figure that includes dropped
  content is what produced the false stop.
- **Never estimate when a measurement is available and still valid.**
- **Never act on a stale measurement** — a changed system prompt, tool set, or
  model invalidates it.
- **Never change when the question is asked for a correctly-measured session.**
  This is a correction to the measurement, not a change of threshold.
- **The conversation on disk is untouched.**

## Out of scope

- **A real tokenizer.** The estimate for the delta stays characters ÷ 4.
- **Changing the threshold percentage or the output reserve.**
- **Per-model configuration of the window.**
- **The summariser's own cost** and **the compaction chunk fan-out**.
- **Providers that report zero usage** (the local Ollama path can) — they keep
  the estimate fallback.

## Done when

1. On a session whose provider is OpenAI-compatible, thinking blocks are not
   counted in the estimate, and on Anthropic and native Ollama they are.
2. With a provider-reported input for the last request, the context-window
   figure is that count plus the estimate of what was appended since — not a
   from-scratch estimate.
3. With no measurement (first request, or zero usage), the estimate is used as
   it is today.
4. A change to the system prompt, the tool set, or the model, or a compaction,
   discards the measurement and falls back to the estimate.
5. The threshold and the choice prompt's behaviour are unchanged.
6. `seal analyze` reports the same decision the loop would make.
7. `make check` is green.

## Notes for the design phase

Facts the design should not have to rediscover — **explicitly not requirements**:

- The decision is the `due` binding in `goWithRetry` in
  `src/Seal/Agent/Loop.hs` (~line 438): `totalEstimate = estimateTokenCount …`,
  compared against `compactionDue cfg`. `planRequest` in
  `src/Seal/Agent/ContextCompaction.hs` is the same arithmetic for `seal
  analyze`.
- `Usage { uInput, uOutput }` is recorded on every `EKResponse`'s `erUsage`
  (`src/Seal/Agent/Loop.hs` `handleResponse`), so the last measured input is on
  disk in `entries.jsonl`. `Seal.Gateway.Transcript.lastNonZeroUsageTokens`
  already reads it for the status bar.
- The encoders: `Seal.Providers.OpenRouter.msgOpenAi` drops `CbThinking` (the
  header says so); `Seal.Providers.Ollama.encMsg` sends it as `"thinking"`;
  `Seal.Providers.Anthropic.encBlock` sends it as a thinking block. The
  provider is chosen in `Seal.Providers.Registry.resolveProvider`; a named
  OpenAI-compatible instance goes through the same `mkOpenAICompatible` client.
- Which encoder a provider uses is a property of the client, not of a model-id
  prefix — `imageCostModelFor` in `Seal.Agent.ContextUsage` is a prefix lookup
  and would misclassify a named instance.
- `estimateTokenCount` (`src/Seal.Agent.ContextUsage.hs`) is called by the loop
  (`Loop.hs:440,482`), by `planRequest`, and by `Seal.Analyze.Context`
  (`:233, :300`).
- Measured on the incident session (141 request→request pairs): anchoring on
  the previous `uInput` plus the estimate of the messages appended since,
  thinking excluded, gives a median error of 0.09% and p90 0.46% against the
  provider's next `uInput`.
- The compaction view (`viewWithCheckpoint`) prepends a checkpoint message and
  drops the folded prefix — a compaction changes how many messages are sent
  without changing the conversation, so an anchor measured before it no longer
  describes the request.
