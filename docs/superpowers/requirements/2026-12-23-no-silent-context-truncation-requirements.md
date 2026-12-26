# No silent context truncation — Requirements

**Status**: approved (2026-12-23, operator; flagged decisions recorded below).
**Branch**: `fix/context-truncation-logging`
**Scope**: every time Seal would drop older conversation messages to fit the
model's context window, the person sees it in the session and explicitly
approves it first — every time, on every surface.
**Supersedes**: `2026-12-22-context-truncation-prompt-requirements.md` where in
conflict — specifically the once-per-session prompt, cancelling the prompt
continuing with truncation, and silent truncation for sub-agent / `/bg` / cron
sessions.

## Approval record — operator decisions (2026-12-23)

1. **Unattended sessions** (sub-agent, `/bg`, cron): they should just fail. Seal
   must not try to continue.
2. **Repeated prompts**: yes, every request that would truncate asks again. If
   truncation is happening often, there are bigger problems and the user needs
   to be aware of them.
3. **Prompt timeout / no response**: truncation is ALWAYS a user-response-
   required concern. A truncation prompt must never automatically continue if
   no response arrives within a timeout. If the prompt times out or is left
   unanswered, Seal does not continue with truncation and does not send the
   shortened request. Whether and after how long a prompt times out is not
   prescribed here; the outcome is fixed.

> **What this document is.** The operator's review surface: complete
> user-facing behaviour, nothing else. ~2 minutes to review.

## Behaviour

**Context truncation** is when Seal shortens the conversation sent to the model
by dropping older messages (it currently keeps the most recent messages and
prepends a notice about dropped messages). The on-disk transcript still keeps
every message; this requirement is about what the model is sent and what the
person is told.

- **Every truncation requires explicit approval, before it happens.** Whenever a
  request would exceed the model's context window and Seal would drop older
  messages, Seal asks the person in the session whether to allow that request
  to be shortened. The shortened request is not sent until the person
  approves it.
- **Every truncation event asks — not once per session.** A later truncation in
  the same session asks again. There is no "already asked" exemption.
- **Every event is visible in the session itself**, on every surface the person
  is using: web, Signal, Telegram, and CLI/TUI. Server logs and the status bar
  are not a substitute.
- **The record is durable.** Each truncation event (approved, declined, or
  refused because no person was present) leaves a visible line in the session
  that survives a page reload and a gateway restart.
- **Declining, cancelling, or not responding is not approval.** The turn ends
  without sending the shortened request, and the session says the request was
  not sent. There is no automatic fallback to truncation, and a truncation
  prompt never automatically continues when no response arrives within a
  timeout. Truncation is always a user-response-required concern.
- **Sessions with no person present never truncate silently.** Sub-agent,
  `/bg`, and cron sessions cannot obtain approval, so they must not send a
  shortened request; the turn fails visibly (the sub-agent reports the refusal
  to its parent, and the session record explains why).
- **No truncation or compaction decision is ever made without the user's
  knowledge and approval.** This applies equally to any future compaction
  (summarising older messages) feature.
- **Approving one request approves only that request.** The next request that
  would drop older messages asks again.
- Models with an unknown context window do not truncate today; that is
  unchanged.

## What the user sees

When a request would be shortened, the session asks (wording indicative; exact
copy may be refined in design without changing behaviour):

> **Seal**
> This request is too large for the model's context window. Seal needs to drop
> older messages to send it. Allow this request to be shortened?
>
> [ Approve ]  [ Decline ]
> *Approving applies to this request only; you will be asked again next time.*

After approval, the session records the event:

> Older messages were dropped for the request just sent.

After decline, cancel, or no response (including timeout), the session records:

> Request not sent: dropping older messages was not approved. Start a new
> session or hand off to continue.

In a session with no person present (sub-agent, `/bg`, cron), the session
records:

> Request not sent: the context window is full and no person is available to
> approve dropping older messages.

In CLI/TUI, the same prompt is a numbered prompt; Signal and Telegram show the
question and choices as a message in the conversation. The event line is
visible in the session transcript on every surface.

## Constraints

- **Never truncate without explicit approval.** No silent truncation, no
  silence/timeout-means-yes, no cancel-means-yes, no once-per-session shortcut.
  Truncation is always a user-response-required concern; no code path continues
  with truncation without an affirmative user response.
- **Never compact without explicit approval.** No silent summarisation.
- **Never rely on logs alone.** A user must be able to see the truncation and
  its outcome by reading the session.
- **Never lose the record** on reload or gateway restart.
- **The on-disk transcript still keeps every message.** Dropping messages
  affects only what the model is sent for that request.
- **No secrets** appear in the prompt, the notice, or the session record.

## Out of scope

- **Implementing compaction** — summarising older messages is issue #481's
  work; only the approval-and-visibility gate is required here.
- **Prompt timeout duration** — how long the approval prompt waits before
  treating no response as no approval is not prescribed here; the outcome
  (never continue with truncation) is fixed.
- **Automatic handoff** — Seal does not automatically write or push a handoff
  document or start a new session.
- **Changing which messages truncation drops**, its token estimate, or the
  notice the model sees (beyond the approval prompt itself).
- **Changing the 80% context-window warning** or the status bar's "Context N%"
  figure.
- **Changing which models truncate** — unknown-window models still skip
  truncation entirely.

## Done when

1. Every request that would drop older messages asks the person in the session
   for explicit approval before the request is sent.
2. A second truncation in the same session asks again; no session-level or
   persisted mark suppresses the question.
3. Declining, cancelling, or not answering (including timeout) leaves the turn
   unsent and shows an in-session line saying the request was not sent because
   truncation was not approved.
4. Approving sends the shortened request and leaves a durable in-session line
   saying older messages were dropped.
5. Every truncation outcome is visible in the session on web, Signal, Telegram,
   and CLI/TUI, and survives reload and gateway restart.
6. A sub-agent, `/bg`, or cron session never sends a shortened request; it
   fails visibly and records why.
7. The on-disk transcript still contains every message; no message is deleted.
8. The existing server-side truncation log still fires; `make check` is green.

## Notes for the design phase

Facts the design should not have to rediscover — **explicitly not requirements**:

- Truncation is decided in `src/Seal/Agent/Loop.hs` around the
  `needsTruncation` binding (`Loop.hs:401-436`), inside `goWithRetry` before
  `CompletionRequest` is built. That is the one place to hook the approval gate.
- The current once-per-session prompt lives there via `ccPromptOnce`
  (`Seal.Channel.Caps`), with a persisted marker at
  `<sessionDir>/context-truncation-prompted` (`Seal.Config.Paths`,
  `Seal.Session.Store.claimContextTruncationPrompt`). That marker and the
  once-per-session semantics conflict with this requirement.
- The current prompt behaviour lives in `promptOnceClaim`
  (`Seal.Core.TurnEngine`); today a timeout or cancel continues with truncation.
  Both must change so no response/cancel never continues with truncation.
- `ChannelCaps.ccNotice` currently emits a non-persisted broker-only notice
  (lost on reload); the new durable session record needs a persisted,
  session-visible representation.
- Sub-agent workers build caps from `def { ccSend, ccStreaming, ccPrompt }`
  (`Seal.Agent.Runtime.Delegation.Worker`), so they currently fall through to
  default `ccPromptOnce` and truncate silently; they need the refusal path.
- The model's existing `InTruncationNotice` is separate from the person-facing
  approval prompt and record.
