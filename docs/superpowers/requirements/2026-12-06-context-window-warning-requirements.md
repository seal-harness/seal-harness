# Context-window warning — Requirements

**Status**: approved (2026-12-06, operator; all five flagged defaults accepted).
**Branch**: `web/context-window-warning`

## Approval record — the five defaults taken

Recorded so the approved decisions are auditable from the frozen baseline
rather than from the conversation that produced them. Provenance only; these
are not new requirements.

1. **Once per session**, not once per turn above the line.
2. **Percent is measured on the last request's size** (`tokensUsed`), not the
   session's cumulative total.
3. **The CLI/TUI is out of scope** — the operator named Signal, Telegram and
   the web frontend.
4. **The "already warned" mark does not survive a gateway restart** — held in
   memory like the thinking and needs-you marks, so a long session may warn
   once more after a restart.
5. **A new "Context" settings page** in the Sessions group beside Attachments,
   rather than a field on an existing page.

One later decision by the design phase, disclosed in the design's §3: the
numerator is `tokensUsed` = `input + output` of the last response, which is
what the status bar already shows, rather than `input` alone. This keeps the
warning from contradicting a visible figure.

**Scope**: tell the person when a session's context is nearly full, on every
surface they use, with the threshold configurable in `config.toml` and in the
settings tab.

> **What this document is.** The operator's review surface: complete
> user-facing behaviour, nothing else. ~2 minutes to review.

## Behaviour

A session's **context occupancy** is the size of the request the model was just
sent (the whole conversation is re-sent every turn), against the model's
context window. When a turn ends with occupancy at or above the configured
threshold, Seal warns the person **once**.

- The warning is a plain line of text in the session, on **every** surface that
  is showing the session at that moment:
  - **Web frontend** — it appears in the transcript as a line Seal said, in the
    same place as Seal's other notices (e.g. the host-key adoption notice).
  - **Signal** — it arrives as a message in the conversation.
  - **Telegram** — it arrives as a message in the chat.
- The warning is delivered to every channel currently following the session, not
  just the one the turn came from. A session followed from both Telegram and
  Signal warns both.
- **Once per session.** The first turn that ends at or above the threshold warns;
  later turns of the same session never warn again, however large the context
  grows. A session that never reaches the threshold never warns.
- A session whose model has an **unknown** context window never warns: with no
  window there is no percentage to warn about.
- Changing the threshold in settings affects **future** turns only. It never
  retroactively warns, and never re-warns a session that already warned.

### The setting

The threshold is a whole number percentage, **1 to 100**.

- In `config.toml`, under a new `[context]` section:

  ```toml
  [context]
  warn_at_percent = 80
  ```

- In the settings tab, on a new **Context** page in the **Sessions** group (next
  to Attachments): the value in effect, its allowed range, and the built-in
  default. Saved with the page's normal Save button; no restart needed.

The built-in default is **80**.

## What the user sees

A web transcript, after the turn that crossed the threshold:

> **Seal**
> This session is at 84% of the model's context window (168.2k of 200k). Older
> messages may start being dropped. Start a new session when you can.

A Telegram chat, the same turn:

> This session is at 84% of the model's context window (168.2k of 200k). Older
> messages may start being dropped. Start a new session when you can.

A Signal conversation gets the identical line.

The Context settings page:

> **Context**
> Warn when a session's context is nearly full
>
> [ 80 ]
> From 1 to 100 percent. Default 80 percent.
>
> *Warning: the session is at or above this share of the model's context
> window, once per session.*

## Constraints

- **No secrets.** The warning names a percentage, a token count and a window
  size. It never names a model API key, a vault value, a file path, or a prompt.
- **The threshold is not agent-settable.** No opcode may change it; only a human
  editing `config.toml` or the settings page can. (Same rule as the attachment
  limits and `~/.seal/` state.)
- **A failure to warn never fails the turn.** If the platform send fails or the
  web socket is down, the turn still completes normally and its reply is still
  delivered.
- **Warning does not consume the answer.** The warning is additional to the
  turn's normal reply, never a replacement for it, and never arrives in place of
  an `ASK_HUMAN` question.
- **At most one warning per session.** Reaching the threshold again on a later
  turn produces nothing.

## Out of scope

- **The CLI/TUI.** The operator listed Signal, Telegram and the web frontend.
  The CLI already prints turn output directly; warning it is a separate change.
- **Acting on the threshold.** Seal does not compact, truncate, fork or restart a
  session when the threshold is crossed. It only says so. (Seal already truncates
  to fit the window silently — that is existing behaviour and unchanged.)
- **The existing context display.** The web status bar already shows
  `168.2k / 200k (84%)`. This feature does not change it; the warning is a
  separate, once-only line.
- **Unknown-window models.** No estimate is synthesised for a model whose window
  is not in the table (see "Behaviour").
- **Warning levels.** One threshold, not a graded series (80%, then 95%). Anyone
  who wants a second level can lower the one number.

## Done when

1. A turn ending at or above the threshold produces **exactly one** warning line
   in the web transcript for that session, in the position Seal's notices appear.
2. The same turn produces **exactly one** message on each Signal and Telegram
   channel following that session.
3. A turn ending below the threshold produces **no** warning on any surface.
4. The second and later turns of a session that already warned produce **no**
   further warning.
5. A session whose model has no known context window never warns.
6. `[context] warn_at_percent = 60` in `config.toml` (with no settings-tab edit)
   makes a turn at 65% warn on the next turn; the default 80 does not.
7. The settings tab's Context page shows the value in effect, its 1–100 range and
   the default 80, and saving a new value changes when later turns warn, with no
   restart.
8. An out-of-range value (0, 101, or not a whole number) is refused by the
   settings page with a sentence, and in `config.toml` falls back to the default
   with a startup warning naming the bad key — matching how an out-of-range
   `[attachments]` limit already behaves.
9. The turn's own reply still arrives on every surface, and an `ASK_HUMAN`
   question still arrives, exactly as before.
10. `make check` is green.

## Notes for the design phase

Facts the design should not have to rediscover — **explicitly not requirements**:

- The numerator already exists on the wire: `SessionInfo.tokensUsed` (the
  `input + output` of the most recent completed response, from
  `sessionEntryFactsFast` in `Seal.Gateway.Transcript`). The denominator is
  `modelContextWindow` (`Seal.Providers.ContextWindow`), which returns `0` for an
  unknown model — that is the "no warning" case.
- The turn-end point where the reply is fanned out is the bracket cleanup in
  `runSessionTurnWithAttachments` (`Seal.Core.TurnEngine`), which already calls
  `noteLastTurnOutcome`, `broadcastHarnessStatus … "idle"` and
  `fanoutLastReply`.
- The web notice precedent is the host-key adoption notice in
  `Seal.Gateway.Send`: a `BeEntryRecorded` whose entry has only
  `id`/`role: assistant`/`content` and **no `direction`**, which the frontend
  decodes as a `notice` frame and renders as a line Seal said.
- The chat-channel delivery precedent is `fanoutFailure` → `replyFanout`
  (`Seal.Session.Lock`), which sends text to every `ChannelHandle` subscribed to
  the session.
- The settings-page precedent to copy wholesale is Attachments:
  `Seal.Gateway.AttachmentSettings` (`*SettingsJson` + `apply*Settings` with
  per-key `{min, max}` bounds and a `defaults` object), the
  `/api/settings/attachments` GET/PUT pair, `frontend/src/core/api/attachments.ts`,
  `frontend/src/core/settings/attachments.ts`, and
  `frontend/src/ui/settings/AttachmentsPage.tsx`.
- The config-file precedent is `attachmentsConfigCodec` +
  `resolveAttachmentLimits` in `Seal.Config.File`: an all-optional
  `[attachments]` table, a bounds check, and a startup warning for a value out of
  range. A new `[context]` table follows the same shape, and `RuntimeConfig` gains
  one field.
- "Once per session" needs somewhere to remember it for the life of the session.
  Note that `sbThinking`/`sbNeedsYou` in `StreamBroker` are the existing pattern
  for per-session in-memory marks; a session's own `session.json` is the
  existing pattern for something that must survive a restart. Whether the mark
  survives a restart is a design decision, not set here.
