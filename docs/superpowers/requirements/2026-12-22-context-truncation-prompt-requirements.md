# Context-truncation prompt — Requirements

**Status**: approved (2026-12-22, operator; all five flagged defaults accepted,
with one modification to the offered options below).
**Branch**: `fix/context-truncation-logging` (increment 2 on top of the landed WARN logging)
**Scope**: when Seal has to drop older messages to fit a request in the model's
context window, tell the person and ask what they want to do — once per session.

## Approval record — the defaults taken

Recorded so the approved decisions are auditable from the frozen baseline:

1. **Unanswered prompt wait limit** — wait 2 minutes, matching the host-key
   confirmation ask, then continue with truncation.
2. **Compaction/Handoff presentation** — both remain selectable options.
   Compaction is marked "(not available yet)"; Handoff is offered as a
   **manual** handoff (Seal gives instructions, no automatic handoff work).
3. **Free-text answer** — any reply that is not Compaction/Handoff is treated
   as Truncate (continues).
4. **CLI/TUI** — included, because `ccPrompt` already exists there; web and
   chat channels are included too.
5. **When the "asked" mark is written** — before the question is shown, so a
   cancelled/timed-out prompt is still "asked" and never re-asks.

**Operator modification (2026-12-22):** truncation is not presented as a
cost-free choice — it is framed as continuing with older messages dropped, which
may lose context. Handoff is offered as something the person does manually (ask
Seal to write/push a handoff, then start a new session), requiring no new
automatic handoff implementation in this increment.

**Clarifications approved during design review (2026-12-22):**

6. **Cancelling the prompt vs stopping the turn** — the AskCard's own
   "Cancel the question" control cancels this prompt and the turn continues
   with truncation. The page's "Stop this turn" keeps its existing meaning: it
   stops the turn.
7. **Sessions with no person present** — `/bg` and cron sessions are not
   prompted (nobody is there to answer; avoids a 2-minute stall). A top-level
   handoff session is still prompted if a person later messages it through the
   gateway.
8. **Numbered replies on the web** — the existing ask behavior is kept: a
   numbered reply (`2`/`3`) sent from the web composer, chat, or CLI selects
   the numbered option. The AskCard's free-text "Other" field does not resolve
   numbers, so `2` there is Truncate per default 3.

> **What this document is.** The operator's review surface: complete
> user-facing behaviour, nothing else. ~2 minutes to review.

## Behaviour

When a request would exceed the model's context window, Seal has to shorten
the conversation sent to the model (it keeps the most recent messages and
prepends a notice about dropped messages). Today that happens silently to the
person. With this change, the **first** time truncation happens in a session,
Seal pauses the turn and asks the person a question through the channel's
normal ask mechanism:

- **Web** — an ask card in the session with the three choices as buttons and
  the usual free-text "Other" option.
- **Signal / Telegram** — the same question with the choices and their
  descriptions (numbered list or inline keyboard with the descriptions in the
  message body).
- **CLI / TUI** — the same numbered prompt; typing `1`, `2` or `3` selects
  the corresponding choice.

The question is:

```
This conversation is too large for the model's context window, so older
messages had to be dropped for this request. What would you like to do?

1) Truncate — Continue with older messages dropped (this may lose context)
2) Compaction — Summarise older messages (not available yet)
3) Handoff — Do a manual handoff: ask Seal to write a handoff, then start a new session
```

- Choosing **Truncate** (or giving any other reply) accepts today's behaviour
  and the turn continues; this is lossy and is not presented as the preferred
  option.
- Choosing **Compaction** says that option is not available yet and the turn
  continues with truncation.
- Choosing **Handoff** gives the person manual handoff instructions (ask Seal
  to write/push a handoff document, then start a new session) and the turn
  continues with truncation. Seal does not automatically write a handoff, push
  anything, or start a new session from this prompt.
- Cancelling the prompt (the AskCard's "Cancel the question" control) or
  letting it time out does not fail the turn; the turn continues with
  truncation as before. The page's "Stop this turn" keeps its existing meaning
  and stops the turn.
- The question is asked **at most once per session**, including after a
  gateway restart or a page reload. A session that has already been asked is
  never asked again, even if the prompt was cancelled or timed out.
- A session that is never truncated is never asked.
- The person still sees Seal's ordinary reply; the question is additional, never
  a replacement for the reply or for an existing question.
- The prompt is **not** part of the conversation the model sees: the model
  still gets only the existing truncation notice in the truncated request, and
  the on-disk transcript still keeps every message.
- Sub-agent sessions, `/bg` sessions and cron sessions are never prompted; they
  continue to truncate silently as before.

## What the user sees

A web ask card in the session, at the point truncation happens:

> **Seal**
> This conversation is too large for the model's context window, so older
> messages had to be dropped for this request. What would you like to do?
>
> [ Truncate ]  [ Compaction ]  [ Handoff ]
> *Truncate — Continue with older messages dropped (this may lose context)*
> *Compaction — Summarise older messages (not available yet)*
> *Handoff — Do a manual handoff: ask Seal to write a handoff, then start a new session*

A Telegram/Signal message:

> This conversation is too large for the model's context window, so older
> messages had to be dropped for this request. What would you like to do?
>
> 1) Truncate — Continue with older messages dropped (this may lose context)
> 2) Compaction — Summarise older messages (not available yet)
> 3) Handoff — Do a manual handoff: ask Seal to write a handoff, then start a new session
>
> Reply with a number or type your own answer.

After choosing Compaction, one additional line:

> Compaction is not available yet; continuing with the shortened context.

After choosing Handoff, one additional line:

> Handoff is manual: ask Seal to write a handoff document (and push it), then
> start a new session and give it the handoff. Continuing with the shortened
> context.

## Constraints

- **No secrets.** The question names no API key, vault value, file path, model
  key or prompt text.
- **A failed or unanswered prompt never fails the turn.** The turn still
  produces its normal reply with truncation.
- **Only the person sees the prompt.** It is never written into the model's
  conversation or into the transcript the model reads.
- **Once per session is durable.** Restarting the gateway or reloading the page
  does not make Seal ask again.
- **Truncation itself is unchanged.** Which messages are dropped, the notice
  the model sees, and the fact that the on-disk transcript keeps everything all
  stay exactly as they are.

## Out of scope

- **Wiring Compaction** — summarising older messages is issue #481's work.
- **Automatic Handoff** — Seal does not automatically write/push a handoff
  document or start a new session from this prompt; choosing Handoff only
  gives the person instructions for doing it manually.
- **Changing the context display** — the web status bar's "Context N%" figure
  is not changed.
- **Changing the context-window warning** — the separate 80% warning line is
  untouched.
- **Changing which models truncate** — unknown-window models still skip
  truncation entirely.

## Done when

1. The first truncation in a session raises the question on the surface the
   person is using, with the three named options.
2. Choosing Truncate continues the turn with today's truncated request, and the
   turn's reply arrives normally.
3. Choosing Compaction produces the "not available yet" line and continues the
   turn with truncation; choosing Handoff produces the manual-handoff
   instructions and continues the turn with truncation.
4. A later truncation in the same session does **not** ask again — including
   after restarting the gateway.
5. Cancelling or timing out the prompt leaves the turn completing normally with
   truncation.
6. The prompt, its options and the "not available yet" line do not appear in
   the transcript the model reads; the on-disk transcript still holds every
   message.
7. Sub-agent sessions never prompt.
8. `make check` is green, and the existing truncation WARN log still fires.

## Notes for the design phase

Facts the design should not have to rediscover — **explicitly not requirements**:

- Truncation is decided once in `src/Seal/Agent/Loop.hs` around the
  `needsTruncation` binding (`Loop.hs:403-427`), inside `goWithRetry` before
  `CompletionRequest` is built. That is the one place to hook the prompt.
- The channel prompt mechanism is `ChannelCaps.ccPrompt` (`Seal.Channel.Caps`),
  taking `AskPrompt question options kind` with `AkAskHuman`; the web path
  turns it into an ask card + needs-you count (`Seal.Gateway.Send.webTurnCaps`),
  and chat/CLI render a numbered list via `formatQuestionWithOptions`.
- Child agents already have a no-op `ccPrompt`
  (`Seal.Agent.Runtime.Delegation.Worker.childCcPrompt`), and
  `Seal.Handles.AskReply` has gate/ask kinds and cancellation/timeout outcomes.
- The once-per-session mark can persist in `session.json` (`SessionMeta` in
  `src/Seal/Session/Meta.hs`, tolerant optional boolean field like
  `smAgentChosen`/`smModelChosen`), or another durable store; `StreamBroker`'s
  `markContextWarned` is in-memory and does not satisfy the persisted choice.
- The existing truncation WARN log (`logContextTruncation`,
  `src/Seal/Session/Log.hs`) already runs on `needsTruncation` and must stay.
- `Loop.hs` does not have `SealPaths`; `AgentEnv` carries `aeLogPath` and
  `aeTranscript`. Persisting the mark needs a path/callback threaded through
  the turn env or an existing session metadata handle.
