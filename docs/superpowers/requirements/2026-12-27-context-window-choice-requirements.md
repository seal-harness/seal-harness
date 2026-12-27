# Context-window full: ask the person what to do — Requirements

**Status**: approved (2026-12-27, operator; all six flagged defaults accepted).
**Branch**: `fix/context-window-prompt`
**Scope**: when a request would exceed the model's context window, Seal pauses
and asks the person to choose Compact, Automatic handoff, or Manual handoff
before anything is sent. It never compacts, drops, or hands off without that
choice.

## Approval record — the defaults taken

1. **"Do nothing" has no button** — the three choices are Compact / Automatic
   handoff / Manual handoff; "do nothing" is what happens on no answer, cancel,
   timeout, or an unrecognised reply. The turn ends, nothing is sent, and every
   later turn warns.
2. **Warning + question both** — the "context window is too large" warning
   appears on every turn *in addition to* re-asking the three-way question.
3. **Automatic handoff with no agent named** — uses the session's bound agent
   (`smAgent`), else the configured default agent; if neither exists, a
   truthful failure message.
4. **Handoff goal text** — Seal derives it ("Continue the work from session
   <sid>: <last user message>"), since the person only picked a menu option.
5. **Compact is non-destructive** — already true today; the requirement pins
   it.
6. **Sub-agent / `/bg` / cron** — never compact or hand off; the turn fails
   visibly with the "no person is available to choose" line.

**Supersedes**: `2026-12-23-no-silent-context-truncation-requirements.md` where
in conflict — the approval gate, the durable record, the every-request prompt,
and the unattended-session refusal are kept; the two-option
Approve/Decline truncation prompt is replaced by the three-way choice below,
and compaction is now offered rather than out of scope.

> **What this document is.** The operator's review surface: complete
> user-facing behaviour, nothing else. ~2 minutes to review.

## Behaviour

**Context-window full** means the next request would not fit the model's
context window as it stands (the same threshold Seal uses today to start
compaction: roughly 85% of the window minus the reply allowance).

- **Seal always asks before it acts.** When a request would not fit, the turn
  pauses and the person in the session is asked to choose one of three things.
  Nothing is summarised, dropped, or handed off until they choose.
- **Every time, not once per session.** A later request in the same session
  that would not fit asks again. There is no "already asked" exemption and no
  persisted mark that suppresses the question.
- **The three choices are:**

  1. **Compact** — Seal summarises the older conversation and sends the
     request with that summary in place of the old messages. The summarising is
     **non-destructive**: the conversation on disk keeps every message, and the
     person can always go back and read the full history.
  2. **Automatic handoff** — Seal starts a new session to carry the work on
     (`AGENT_MANAGE handoff`), tells the person the new session's id, and ends
     this turn. The handoff does **not** require the person to name an agent:
     it uses the agent this session is bound to, and if this session has none,
     the configured default agent. If neither exists, Seal says so plainly
     instead of guessing.
  3. **Manual handoff** — Seal ends the turn and tells the person to write and
     commit the handoff document themselves, then start a new session. Seal
     does not write it for them.

- **No answer is not a choice.** If the person ignores the question, cancels
  it, lets it time out, or replies with something that is not one of the three,
  the turn ends **without sending the request**, and the session records that
  the request was not sent. Seal does not fall back to compacting, dropping, or
  handing off.
- **After a no-answer, the session warns on every turn** that its context
  window is too large for the model, until the person picks a choice, frees
  the window, or starts a new session. The warning is in addition to the
  question — the next turn that would not fit asks again.
- **Every outcome is visible in the session itself**, on every surface the
  person is using (web, Signal, Telegram, CLI/TUI) and survives a page reload
  and a gateway restart. Server logs are not a substitute.
- **Sessions with no person present never act on their own.** A sub-agent,
  `/bg`, or cron session cannot ask anyone, so it does not compact, drop, or
  hand off; the turn fails visibly and the session record says why.

## What the user sees

The question (wording indicative; exact copy may be refined in design):

> **Seal**
> This conversation is too large for the model's context window. What would
> you like to do?
>
> 1) Compact — Summarise older messages for this request. The full history
>    stays on disk.
> 2) Automatic handoff — Start a new session to continue this work, and end
>    this turn.
> 3) Manual handoff — End this turn so you can write and commit the handoff
>    yourself.
>
> Nothing is sent until you choose. Reply with a number or the option name.

After **Compact**:

> Older messages were summarised for the request just sent. The full
> conversation is still in this session's history.

After **Automatic handoff**:

> Handed off to a new session: <session id>. This turn ends here.

After **Manual handoff**:

> Turn ended. Write and commit the handoff document, then start a new session.

After **no choice** (no answer, cancel, timeout, or an unrecognised reply):

> Request not sent: this conversation is too large for the model's context
> window, and no choice was made. Compact, hand off, or start a new session.
>
> This session is over the model's context window. The next turn will ask
> again.

In a session with no person present (sub-agent, `/bg`, cron):

> Request not sent: the context window is full and no person is available to
> choose what to do.

In CLI/TUI the same prompt is a numbered prompt; Signal and Telegram show the
question and choices as a message in the conversation. The outcome line is a
visible note in the session transcript on every surface.

## Constraints

- **Never compact without an explicit choice.** No silent summarisation, no
  silence/timeout-means-yes, no cancel-means-yes, no once-per-session shortcut.
- **Never hand off without an explicit choice.**
- **Never discard the conversation on disk.** Compact changes only what is sent
  for that request; the session's stored history keeps every message.
- **A no-answer never sends the over-large request.**
- **Never rely on logs alone.** A person must be able to read the outcome in
  the session.
- **Never lose the record** on reload or gateway restart.
- **No secrets** appear in the prompt, the notes, or the session record.

## Out of scope

- **Changing which messages compaction drops or summarises**, its token
  estimate, or the summariser prompt.
- **Changing the existing 80% context warning** (once per session) or the
  status bar's "Context N%" figure.
- **Changing which models ask** — a model with an unknown context window
  still never triggers the question.
- **Writing the handoff document for the person** (manual handoff is theirs).
- **Choosing the handoff session's agent for them** — the existing
  `AGENT_MANAGE handoff` rules apply, minus the mandatory agent id.

## Done when

1. When a request would not fit the model's context window, Seal asks the
   person in the session to choose Compact / Automatic handoff / Manual
   handoff, before the request is sent.
2. A second such request in the same session asks again; nothing suppresses
   the question.
3. Compact sends the request with older messages summarised; the stored
   conversation still contains every message.
4. Automatic handoff starts a new session without the person naming an agent
   (bound agent, else configured default agent), and ends this turn.
5. Manual handoff ends the turn and tells the person to write and commit the
   handoff document themselves.
6. No answer (timeout, cancel, unrecognised reply) sends nothing, records that
   the request was not sent, and the session warns on every subsequent turn
   that its context window is too large.
7. Every outcome is a visible line in the session on web, Signal, Telegram,
   and CLI/TUI, and survives reload and gateway restart.
8. A sub-agent, `/bg`, or cron session never compacts or hands off on its own;
   it fails visibly and records why.
9. `make check` is green.

## Notes for the design phase

Facts the design should not have to rediscover — **explicitly not requirements**:

- The decision point is inside `goWithRetry` in `src/Seal/Agent/Loop.hs`
  (the `due` binding, around `Loop.hs:420`), before the `CompletionRequest` is
  built. That is the one place to hook the choice.
- Compaction today runs unconditionally (`compactConversation` in
  `src/Seal/Agent/Loop.hs`), via `planCompaction` / `finalizeCompaction` in
  `src/Seal/Agent/ContextCompaction.hs`. Its checkpoint is a request view only
  — the on-disk conversation is already never rewritten.
- The deleted approval gate from commit `c83ac1ec` (removed by `4f61c806`) is
  the shape to restore: `ccPrompt` + a durable `EKHarness` session-notice entry
  written via `itwRecordAndAck` with `erConvLen = 0`, rendered by the web's
  `sessionNotice` path in `frontend/src/core/transcript/rows.ts`.
- `AskPrompt` carries `apOptions :: [QuestionOption]` with
  `formatQuestionWithOptions` for the CLI/chat numbered-list rendering, and
  `resolveOptionIndex` turns a numeric reply into the option's label.
- `AGENT_MANAGE handoff` exists (`src/Seal/ISA/Ops/Agent.hs`): `handleHandoff`
  plus `authorizeHandoff`, which currently *requires* both `id` and `goal`. The
  "no agent named" rule means relaxing that gate to fall back to the session's
  bound agent (`smAgent`) and then the configured default agent.
- The once-per-session 80% warning is `announceContextWarning` in
  `src/Seal/Core/TurnEngine.hs` (gated by `markContextWarned` on the broker);
  the every-turn warning this document asks for is a different condition (the
  person's no-answer state), not that threshold.
- Child workers build their caps from `def { ccSend, ccStreaming, ccPrompt }`
  in `src/Seal/Agent/Runtime/Delegation/Worker.hs`; `childCcPrompt` answers
  `AkGate` with `noPromptReply` and `AkAskHuman` with `""`, which is how an
  unattended session is recognised.
