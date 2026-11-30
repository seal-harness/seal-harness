# Requirements: Approval-Gate Integrity

**Status:** APPROVED & FROZEN (2026-11-27, operator approval in-session)
**Scope decision (2026-11-28, operator):** THIS PR implements **R1, R3, R4,
R7** plus flagged decisions 2 (re-prompt bound) and 4 (child-agent truthful
text). R2 (pinned panel / reconnect refetch), R5 (/stop wiring), R6
(restart repair), the R8 frontend revival-guard, the "Reject (for this
session)" button label, and a permissions-management UI (operator proposal —
view/clear cached approvals+rejections) are **follow-ups**, tracked as
separate issues. R8's *harm* is neutralized by R1 (revived-form clicks become
visible normal messages, never silent gate answers).

**Source:** Live diagnosis of "stuck chats + false 'FILE_WRITE rejected by
human'" (full file:line evidence in the diagnosis session; see also the PR
that implements this).
**Branch:** `fix/approval-gate-false-rejection`

User-facing behavior only. No implementation detail.

## Background

Under default Supervised autonomy, Untrusted opcodes require human approval
before running. Four defects chain together today: the approval prompt can
be invisible (inline in the transcript, lost on websocket blips,
size-sensitive matching); a typed composer message is silently consumed as
the approval "answer"; any reply other than exactly `y`/`yes` is recorded as
a human rejection; and that fabricated rejection is cached for the session,
so every later call to the same opcode auto-denies with "denied by human".
The transcript then contains approval evidence of a human decision that
never happened. Separately, a restart while a prompt is pending leaves the
session permanently unusable (provider rejects the dangling tool call on
every subsequent message), and `/stop` cannot unblock a turn waiting for
approval. The denial message also hardcodes "SHELL_EXEC denied by human"
for every opcode.

## Requirements

**R1.** A message typed in the chat composer is always delivered as a chat
message. It is never silently consumed as an approval decision for a tool
call.

**R2.** (FOLLOW-UP) An approval prompt for an Untrusted opcode is always
visible and answerable: pinned at the bottom of the chat (like ASK_HUMAN
questions), showing a readable summary (opcode + concise input, not a
multi-KB JSON dump), and it recovers after a websocket reconnect without a
tab switch.

**R3.** Only an explicit human choice resolves an approval prompt (button
click, or an explicit scope word on channels without buttons). An unknown or
ambiguous reply re-prompts (bounded) — it is never recorded as a rejection.

**R4.** Denials tell the truth, and the transcript never fabricates a human
decision: the tool result and the recorded approval evidence distinguish
"human rejected" from "cancelled", "timed out", and "no answer given", and
name the actual opcode (no hardcoded "SHELL_EXEC" prefix).

**R5.** (FOLLOW-UP) `/stop` aborts a turn that is waiting for an approval. A
missed or unanswerable prompt never blocks the session forever.

**R6.** (FOLLOW-UP) After a server restart, a session whose turn was
interrupted mid-tool-call stays usable: the next message produces a normal
turn (no permanent provider errors), and the transcript shows the truth
about the interrupted call (it never ran).

**R7.** Chat channels (Telegram/Signal) get the same guarantees: plain
messages answer ASK_HUMAN questions only; approval gates are answered with
explicit words ("allow once", "allow for session", "allow always",
"reject"), with R3/R4 applying to their replies.

**R8.** (FOLLOW-UP, harm neutralized by R1) A question the user has already
answered is never re-rendered as a pending question (no revived duplicate
forms after re-seeds/reconnects), and answers to a question always go to
that question — never to another pending ask of a different kind.

## Flagged decisions

1. **Rejection stickiness** — keep the current semantic (one Reject denies
   the opcode for the rest of the session); the UI label change is a
   follow-up.
2. **Re-prompt bound** (IN SCOPE) — re-prompt up to 3 times, then cancel the
   call with a truthful "no answer given" denial (not cached as a
   rejection).
3. **Ask timeout** — still none (block indefinitely); R5 would make that
   safe but is a follow-up. No timeout knob in this PR.
4. **Child agents** (IN SCOPE) — the one-line truthful text: "child agents
   cannot prompt — denied by policy" (no fabricated "denied by human").
5. **Interrupted-call message** — (FOLLOW-UP, with R6) "This call was
   interrupted by a server restart and never ran. Re-request it if still
   needed."
