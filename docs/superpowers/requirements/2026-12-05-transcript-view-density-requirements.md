# Transcript View Density — Requirements
**A3. Only the newest thinking is expanded, and it slides.** At most **one**
thinking block is expanded in Readable: the newest one there is. When a new
thinking block appears below, the previous one collapses and the new one
expands — so a long session is a moving window of thought, not an ever-growing
wall of it. Everything is unaffected: every thinking block is expanded there.

**A3a. "Collapse", not "remove".** A thinking block that has slid out of the
newest position stays on the page as a **closed one-line "Thinking"** control.
This matters for a turn that wrote no prose: without it the turn would render
nothing but a timestamp, which is the empty row the whole feature exists to
remove. So in Readable, a reply with prose shows no thinking line at all; a
prose-less reply always shows one, expanded if it is the newest and closed
otherwise.


**Status**: approved & frozen (2026-12-05, operator: "defaults"), amended 2026-12-05 (operator: two changes, see Amendment).
**Branch**: `web/transcript-view-density`
**Scope**: a two-position view control at the top of a session transcript — **Readable** (only your messages and each turn's final reply) and **Everything** (all of it, expanded).

**Decisions taken (operator, 2026-12-05 — "defaults"):**

1. **Readable is the default** on first visit; Everything is one click away.
2. The control lives in the **page head**, beside Files and Copy ID, so it
   stays visible while the transcript scrolls. It wraps in a narrow window.
3. **Seal's own one-line notes show in Readable** (a model change, a
   repository set up) — one line, and they explain why later answers differ.
4. **Failed step rows are hidden in Readable**, like every other step row.
   Only the final reply and a failed turn's card report failures there;
   debugging a turn means switching to Everything.

## Amendments (2026-12-05, operator — scope changes, approved)

Three changes the operator made after reading the design review:

**A1. A turn never reduces to nothing.** If the turn's final agent message has
no prose — it thought and called tools but wrote nothing — Readable shows that
message **with its thinking expanded**. This replaces "A reply whose only
content is thinking is not shown" below, and means thinking is *not* always
absent in Readable: it is absent except on the final message of a turn that
produced no prose. A turn therefore always carries at least one visible row.

**A3. Only the newest thinking is expanded, and it slides.** At most **one**
thinking block is expanded in Readable: the newest one there is. When a new
thinking block appears below, the previous one collapses and the new one
expands — so a long session is a moving window of thought, not an ever-growing
wall of it. Everything is unaffected: every thinking block is expanded there.

**A2. `SHOW_HUMAN` messages are always kept.** The agent's own direct messages
to the reader are never hidden by Readable, however many a turn has and
wherever they fall in it. They are the one kind of agent prose written *to* a
person rather than about the work.

Everything else stands unchanged.

> **What this document is.** The operator's review surface: complete
> user-facing behaviour, nothing else. ~2 minutes to review.

## The problem

A tool-heavy session renders as a long column of one-line, collapsed rows:
"Thinking", "1 step", "Thinking", "2 steps", … Because every one of them is
closed by default, a screenful of the transcript can carry no readable
content at all — the reader learns nothing from it without clicking.

Opening everything by default is not enough, because the two needs pull in
opposite directions: while watching work happen you want all of it; while
reading back through a long session you want only the parts a person wrote.

## Behaviour

**A view control at the top of the transcript** offers exactly two positions:

- **Readable** — the conversation as a reader's outline.
- **Everything** — all of it, expanded.

The control names both positions, shows which one is on, and takes one click
to change. It occupies a fixed part of the page (`PageHead`), so it stays
visible while the transcript scrolls. In a narrow window it wraps with the
other page controls rather than disappearing.

### Readable

Shown, in transcript order:

1. **Every message you wrote** — full text, attachments, timestamps.
2. **The last agent message before each of your messages**, when there is one.
   (The reply that closed the previous turn: usually the summary of what got
   done.)
3. **The newest agent message** — the reply being written now, or the last
   reply when the session is idle.
4. **Failure cards** — with their *Continue* and *Send again* controls intact.
5. **Answered questions and approval decisions** — one line each, as today.
6. **Seal's own one-line notes** — a model change, a repository set up. They
   are rare, one line, and they explain why later answers look different.

Not shown at all (not collapsed — absent):

- thinking output;
- step rows (tool calls), including their counts, durations and failures;
- the setup preambles (system prompt, tools, loaded skills).

Readable renders no empty rows. A reply whose only content is thinking is not
shown. A session with no messages of yours still shows its newest agent
message, so Readable is never a blank page.

While a turn runs, the existing line under the transcript ("*seal-coder* is
running `SHELL_EXEC: …`") keeps naming what is happening. Readable hides
detail; it never hides the fact that work is in progress.

### Everything

Every row, and every row open:

- thinking blocks open, showing their text;
- each step row open, listing its tools with each one's one-line input and
  first line of result;
- the setup preambles (system prompt, tools, loaded skills) open.

A single step's whole input and whole result stay behind that step's own
"Show input" / "Show result" buttons: they can be arbitrarily large, and
opening them all would stall the page — which defeats the purpose.

### What stays the same in both views

Reading keys, permalinks, branch-from-here, copy link, "Show raw", attachments,
the question dock and the message box behave identically. The transcript's
line about what a running turn is doing stays.

## What the user sees

A session of two turns — your prompt, three tool calls, a reply, your
follow-up, one tool call, a reply.

**Readable:**

```
You · 08:22
Fix the failing NewSpec

seal-coder · 08:24 · 12.3k tokens
The five new tests fail as expected. Next I will make the range check
reject a step of zero.

You · 08:26
Go ahead

seal-coder · 08:31 · 14.1k tokens
Done. make check is green: 5989 examples, 0 failures.
```

**Everything:** the same page, with `Thinking` open above each reply showing
its text, a `3 steps · 1 min 12 s` row listed out between the first reply and
your follow-up (and `1 step` after the second), and the system prompt and
tools open at the top.

## Constraints

- **Switching the view never loses the reader's place.** The row being read
  stays on screen when it is visible in both views; otherwise the nearest
  visible row above it takes its place. Switching while at the end stays at
  the end and keeps following a growing reply.
- **A link always shows what it names.** Opening a permalink to a step, a
  thinking block or any other row hidden in Readable reveals that row, opened,
  without changing the view.
- **Nothing actionable is ever hidden.** Failure cards and their buttons,
  answered questions, approval decisions, and the question dock are present in
  both views.
- **The choice is remembered in this browser**, across sessions, reloads and
  its tabs: changing it in one tab changes it in the others.
- **A long session stays usable in both views.** Scrolling, Go to start, and
  jumping to the latest reply work with the same responsiveness as today.
- Keyboard reading (↑/↓, Home/End, Y) stops only on rows that are shown, and
  "Go to start" goes to the first row shown.
- The "New since you last looked" line appears before the first shown row that
  follows the last entry seen.

## Out of scope

- A third, intermediate position. Today's all-visible-but-all-collapsed view is
  replaced by these two, not kept beside them. (Flag 5.)
- Remembering a separate choice per session, or a different default for
  sessions started from a chat channel.
- Auto-expanding a *failed* step's detail, or collapsing very long replies.
- A keyboard shortcut for the view control.
- Rendering tool calls as anything other than the current step rows.
- The previous app at `?ui=old`, which keeps its own behaviour.

## Done when

1. A two-position view control is at the top of the transcript in both window
   widths, naming both positions and showing which is on.
2. With **Readable** on, the page shows exactly: your messages; the last agent
   message before each of your messages; the newest agent message; failure
   cards; answered questions and approval decisions; Seal's notes. Thinking,
   step rows and setup preambles are absent.
3. With **Everything** on, every row is present and open: thinking text
   visible, each step row listing its tools with a one-line input and result
   per step, preambles open.
4. Toggling keeps the row being read on screen (or the nearest shown row above
   it), and at the end keeps the reader at the end, following a growing reply.
5. A permalink to a step shows that step, opened, from either view.
6. A failed turn's *Continue* and *Send again* are reachable in Readable.
7. Readable shows no empty rows and is never blank for a session that has any
   agent message.
8. The choice survives a reload and is shared with the browser's other tabs.
9. Keyboard reading and Go to start stop only at rows that are shown.
10. `make check` and `make coverage` pass, with unit tests for the filtering
    rule, the row-open defaults, and the remembered choice, and browser tests
    for "toggling keeps your place" and "a link reveals a hidden step".

## Notes for the design phase

Not requirements — facts the design should not have to rediscover.

- Rows are produced by `messageRows` (`frontend/src/core/transcript/messages.ts`)
  as `MessageRow | DecisionRow | StepsRow | PreambleRow`. Thinking is a field on
  `MessageRow`; step rows are separate rows. A view filter is therefore a pure
  function over `TranscriptRow[]`, and belongs in `core/` beside `messages.ts`.
- Only rows near the view are mounted (`core/transcript/window.ts`, keyed by
  `row.key`); the reading place is a row key plus offset
  (`core/scroll/position.ts`). Hiding rows shortens the page and can make the
  remembered key absent — `Transcript.tsx`'s `goToPlace` already treats a
  missing key as "load earlier messages", which is the wrong move when the key
  exists but is hidden.
- Open/closed state lives inside `Disclosure` and `StepsRow` (`useState`), not
  in the row. A view-wide default needs to reach them without breaking the
  per-step "Show input"/"Show result" state that `StepsRow` already owns.
- A preference kept across tabs is `createRowFields`
  (`core/sessions/rowFields.ts`) shaped: `ports.sharedStore`, parse-with-default,
  a `createStore` wrapper. `seal.transcriptViewMode` in `lib/` is the old app's
  raw-markdown toggle and is unrelated.
- `Transcript` is also mounted by `ForkDraftPage`; the view control is the
  session page's, not the fork page's.
