# Transcript level of detail — Requirements

**Status**: approved 2026-12-06 (operator accepted all five flagged defaults by
replying "defaults"). Amended 2026-12-07 by operator sign-off (see *Amendment 1*
below). **Frozen.**
**Branch**: `feat/transcript-level-of-detail`
**Scope**: the web session transcript viewer (the new app, `?ui=new`). The CLI/TUI
and the chat channels are out of scope.

> **What this document is.** The operator's review surface: the complete
> user-facing behaviour, and nothing else. ~2 minutes to review.

> **Frozen**: 2026-12-06. Changes from here are scope-change requests requiring
> human sign-off, not review fixes.

### Decisions taken at approval (all five defaults, accepted by the operator)

1. **One level for every session** — a single level for the reader, applying to
   every session and remembered across reloads and restarts. Consequence
   accepted: you cannot keep one session chat-shaped while another is fully
   expanded.
2. **Individual expansions do not survive a level change** — changing the level
   clears them, so each position is exactly what its position says.
   Consequence accepted: expanding three turns, moving the level up and back
   down, loses those three expansions.
3. **The control is a row of numbered positions (1 2 3) whose ends are labelled
   "Less detail" and "More detail"** — position buttons, not a drag slider,
   because a position must be reachable exactly by keyboard and touch.
4. **No position carries a name.** Each has a one-line hint of what it shows,
   on hover and to assistive technology, never permanently on screen.
5. **A session opens at position 1 (least detail)** before anyone has chosen —
   for everyone, including sessions opened before this change.

### Amendment 1 — 2026-12-07 (operator sign-off, after the transcript design overhaul)

Two decisions taken at approval no longer state what the control does. The
change is smaller, not larger: nothing shows more, and one thing stops being
drawn.

1. **Decision 3 is superseded: the end labels are no longer drawn.** The
   control is the three numbered positions in one hairline box — about 56 × 22 px,
   where "Less detail [1] [2] [3] More detail" was about 250 px of the page
   head. The operator's words: *"the level of detail control in the transcript
   header takes up way too much space… the smallest possible control that still
   clearly communicates the purpose via existing metaphors."*
   **What is not lost:** the direction of the scale (`Position 1 shows the least
   detail, position 3 shows the most.`) is the group's description and its
   hover title; each position keeps its own hint as its description and its
   `N of 3` name; every position stays a real button, so keyboard and touch
   reach it exactly. Nothing is conveyed by colour or position alone to
   someone who cannot see it — only the printed words are gone.
   Consequence accepted: a sighted reader learns "which way is more" from the
   digits' order and from hovering, not from two words on screen.
2. **Metadata moves for the reader's own messages.** Their label line ("You")
   is no longer drawn either, because it cost a whole row: the row's time and
   its three tools end the message instead, right-justified after the text. A
   *named* sender from a chat channel (a Telegram or Signal user) keeps its
   label, because that name says which person wrote, which is not a repeat of
   anything. **Timestamps for these rows appear at every position**, not only at
   a turn's start at positions 1–2 — they always open a turn, and keeping the
   row's content fixed is also what stops a level change moving it.

   The other three items of the same overhaul need no amendment, being new
   behaviour rather than a change to a frozen decision: a turn's work line now
   wears the transcript's own box so its chevron lines up with the thinking
   boxes, and an answer to a question stands right-justified with a one-line
   preview at positions 1–2.

### Earlier flags, superseded

Two rounds of flagged decisions preceded this one. Recorded so the reasoning is
not rediscovered:

- **The level is a control the person drives, not an automatic behaviour.**
  An earlier proposal folded turns automatically as a turn advanced; the
  operator rejected it — the reader decides.
- **English characterisations of the positions were dropped.** Earlier
  candidates were "Conversation / Work / Everything"; the operator judged them
  fuzzy and asked for a linear presentation whose direction ("more or less
  detail") is what a person actually cares about. No position is named.

---

## The problem this fixes

The transcript today is a list of **model calls**, not a conversation. One
"fix the failing test" produces five assistant rows — reply, steps, reply,
steps, reply — and every one of them carries its own sender, time, model name,
token count and three tool buttons. Verbose model reasoning makes it longer
still (`MessageRow.tsx` renders one disclosure per thinking block).

The result is that a person's own previous message scrolls off screen, pushed
out by detail they never asked to see, and the session does not read like a
conversation.

## Behaviour

### A turn is the unit

A **turn** is one of your messages plus everything the agent did before it went
quiet again. This is the unit the viewer groups by, and the unit each level
folds.

### One linear control

A single control on the session page sets how much detail the whole transcript
shows. It reads as **one axis, from less detail to more detail**, with numbered
positions along it. There are three positions now; the axis takes more without
a redesign.

- The control shows **which position it is on**, and **which way is more
  detail**. That is all it says permanently on screen.
- The positions are **numbered ordinals on one scale** — not named modes. A
  person's question is "will this show me more or less?", and the control
  answers that question directly.
- **The scale is monotone.** Position n+1 shows everything position n shows,
  plus more. Moving up never removes detail that was visible below it, and
  moving down never adds detail. A control that says "more detail" but hides
  something it showed before is a control that lies; this is the property the
  linear presentation rests on, and it is testable.
- Each position's exact contents are available as a hint on the control and to
  assistive technology, so the numbers are never the only explanation.

### What each position shows

| Position | What is open |
|---|---|
| **1** | your message, and each turn's final reply, as text. Each turn's work is one line. |
| **2** | everything at 1, plus every reply of the turn as text, and its tool steps as one line each. |
| **3** | everything at 2, plus thinking text, each step's full input and full result, the system prompt / tools / loaded skills, and per-row model, token and timestamp detail. |

**Position 3 shows everything the transcript can show** — at least everything it
shows today, and more. No row, block or entry is deleted by this feature; every
folded thing is one control — or one level — away.

### The level sets everything; individual controls still exist

- **The level sets the default state of every disclosure in the transcript** —
  turns, replies, steps, thinking, inputs, results, preambles. One control moves
  them all.
- **Every row also keeps its own expand/collapse control, at every position.** A
  turn, a thinking block, a step's input, a step's result: each can be opened or
  closed on its own, overriding the level for that item alone. Opening one thing
  never changes the level, and never changes anything else's state.

### What position 1 reads like

```
You                                                     14:02
Fix the failing test.

  ▸ seal-coder worked 44 s · 6 steps · ran make check, read 2 files
seal-coder
Fixed it: the range check now allows a single step.

You                                                     13:20
Why is the build slow?

  ▸ seal-coder worked 2 min · 8 steps · ran make check, read 5 files
seal-coder
The parser rebuilds the index on every file.
```

**The line standing in for a turn's work must say what happened.** It carries
at least: how long the turn took, how many steps ran, and what ran. A folded
turn never reduces to "Done." or to a repeat of its own reply — agentic
sessions would then collapse into a column of identical sentences, which is
shorter *and* less informative, and that is a net loss rather than a
simplification.

**A turn whose reply is empty or absent still shows its line** — a turn that
ended on a tool call, asked a question, failed, or was stopped shows the line
and whatever ended it.

### While a turn is running

The reply being written shows in a **bounded window**: a fixed few lines that
follow the newest text, scrolling within themselves.

- This bound holds at **every position, including 3**. The bound is about a
  reply that grows without limit in time, not about depth: your previous
  message must not leave the screen no matter how long the answer runs.
- Also shown while running: the tool running now, and how long the turn has
  been working.
- **A finished response inside a running turn stays on screen as it was
  shown.** Text a person watched arrive does not vanish when the model moves on
  to a tool call.
- When the turn ends it **settles into the position's shape** — at position 1,
  the turn's work gathers into its one line and the final reply stays in full;
  at 2 and 3 nothing moves, because everything was already shown.

### Not shown while running

The model's own reasoning, as it is written. Seal does not send it: the gateway
collects thinking chunks and delivers them only with the finished entry, so
there is nothing on the wire for the viewer to show. See *Out of scope*.

### Never folded, at any position

These stay as their own rows, one line each, at every position:

- **Questions and approvals** — whether they are still open or already answered.
- **Turn failures** — the failure row with its cause and reference.
- **Notes from Seal** — a model change, a stop.
- **A stopped reply's note** — that it was stopped, and when.
- **The repository setup row** and **loaded-skill rows**.

Hiding any of these would hide an event the person is a party to, rather than
detail they did not ask for.

### Following a link

A link into the transcript (`#…`) that names a row or step inside folded
content **expands exactly enough to show it** — that item and no more. The
level does not change.

### Metadata

- **Timestamps** appear at each turn's start and whenever the day changes —
  not on every row at positions 1 and 2.
- **The model name** appears when it changes (which Seal already records as its
  own note), not on every row.
- **Token counts** appear in the line under the message box (where they already
  are) and on rows at position 3.

### Keyboard reading

Up and Down move between what is actually on the page at the current position.
A folded turn's hidden contents are not stops; the turn itself is. The
transcript's own description of its keys stays accurate at every position.

### Changing the level, and the reader's place

- Changing the level **keeps the reader where they are**: the row they were
  reading stays under their eye.
- If they were following the end of a running session, they stay at the end.
- The remembered reading place of a session (reopening it returns to the same
  spot) keeps working exactly as it does today.

## Constraints

These are invariants a person would notice being violated. They are not
negotiable as part of this change.

1. **More detail means more.** For every row, whatever is visible at position n
   is visible at position n+1. Moving the control up never hides anything;
   moving it down never reveals anything new. No row, block or entry is ever
   removed from the transcript by this feature.
2. **Nothing moves under the reader.** While a reply grows, while rows arrive,
   while earlier messages load: no row they are looking at shifts. A row's
   height changes only by the reader's own action.
3. **Focus and selected text are never dropped.** A row holding keyboard focus
   or either end of a text selection is never folded away, virtualised out, or
   re-parented out from under them.
4. **The scrollbar keeps standing for the whole session**, not just the part on
   the page.
5. **Jump to latest and "new since you last looked" keep working** at every
   position.
6. **Nothing is reachable only by hovering.** Every affordance this feature
   touches — moving the level, expanding a turn, forking a session from a row —
   is reachable by keyboard and by touch.
7. **The control is labelled and operable by keyboard**, and states its current
   position, its direction (less detail / more detail) and what each position
   shows to assistive technology. Its position is not conveyed by colour or
   shape alone.
8. **No secrets, and no new data.** The levels are a view over data the page
   already holds; nothing is fetched, and nothing new is sent to the browser.

**One accepted limitation, stated so it is not a surprise.** Folded content is
not in the page, so the browser's own find-in-page does not see it — already
true today of thinking, steps and the system prompt, and more visible once
position 1 is the default. The mitigation is part of the design above: at
position 1 each turn's **final reply is shown in full**, so the conversation's
own text is searchable; only the work behind it is not.

## Out of scope

Stated explicitly so they are not re-litigated during design. Each is a real
gap; none is *this* problem.

- **Live reasoning text.** Needs a gateway change: thinking chunks are
  aggregated server-side and only reach any channel with the finished entry.
  Until then, "in progress" means the reply text, the running tool and the
  elapsed time.
- **A search or "find in transcript" feature.** Its own problem.
- **Persisting individual expansions** across reloads or across sessions.
- **Remembered level per session** (flag 1), if the default is taken.
- **CLI/TUI and chat-channel parity.** The transcript viewer is web-only.
- **Typography, spacing and colour changes.** This is about which detail is
  shown, not how it looks. `src/styles/seal.css` is not edited.
- **Collapsing the message box, the dock or the page head.** Only the
  transcript's own rows are in scope.
- **Repairing or re-flowing old sessions on disk.** The levels are a view; the
  transcript files are untouched.

## Done when

1. A control on the session page sets one of three numbered positions on one
   scale, from less detail to more, and the setting is remembered after a
   reload. (Amended: the scale's direction is stated to assistive technology
   and on hover rather than printed — see *Amendment 1*.)
2. **A test asserts the scale is monotone**: for a session containing every row
   kind the viewer can draw, everything visible at position n is visible at
   position n+1, and nothing is visible at n+1 that was hidden at n *for a
   reason* — i.e. no row or block is removed when the level rises, and none is
   added when it falls.
3. At position 1, a turn whose work ran six tool steps reads as: your message,
   one line saying how long and how much ran and what ran, then the turn's
   final reply — verified on a real session with a multi-step turn.
4. At position 2, the same turn also shows each of its replies and one line per
   tool step.
5. At position 3, the same turn also shows the thinking text, each step's input
   and full result, and per-row model/token/timestamp detail.
6. Individual expand/collapse controls work on a turn, a thinking block, a
   step's input and a step's result, at every position, without changing the
   level.
7. While a long reply streams, the reply occupies a bounded height, and the
   person's previous message stays on screen; when the turn ends, the turn
   settles into the position's shape.
8. Questions, approvals, turn failures, Seal's notes and stop notices are
   visible at every position.
9. A deep link to a row or step inside folded content opens exactly that item.
10. Changing the level keeps the row the reader was reading in place, and keeps
    a reader who was following the end at the end.
11. The existing browser tests for the transcript still pass: no drift of the
    row under the reader, focus and selection preserved, scrollbar faithful,
    jump to latest and new-since working, reading place remembered.
12. `make check` passes, and the frontend's browser component tests and
    screenshot check are green.
13. A human has opened a real session in a browser at each of the three
    positions and confirmed it reads as described here.

## Notes for the design phase

Facts the design should not have to rediscover. **Not requirements.**

- **The rows already carry turn information.** `MessageRow` has `convLen`
  (the branch anchor) and `from: 'you'`, so turn boundaries are derivable
  without a backend change; the grouping simply does not exist yet
  (`frontend/src/core/transcript/messages.ts`).
- **The disclosure machinery exists.** `ui/session/Disclosure.tsx` renders
  children only while open; `StepsRow` already has per-step "Show input" /
  "Show result" toggles and opens a targeted step; `PreambleRow` already opens
  when a link names it.
- **Folding must be driven by a prop, not by internal state.** `Disclosure`
  keeps its own `useState`, so a level change cannot reach it today. The
  individual override and the level have to be one piece of resolved state per
  item (level default + override), owned above.
- **Monotonicity is easiest to hold if the level is an ordinal and each item
  has a `minLevel`** — the lowest position at which it is open by default. Then
  "visible at n ⇒ visible at n+1" is arithmetic rather than a table to keep in
  sync, and adding a fourth position needs no re-derivation.
- **The reader's position is protected by machinery that already works**:
  `core/scroll/controller.ts` (following vs reading), `platform/scrollDom.ts`
  (`keepScroll`, `pinnedKeys`, `rowHeights`, `measureEdges`),
  `core/transcript/window.ts` (the virtual window). A level change is a large
  height change and must go through the same path a row coming and going does.
- **The virtual window bounds how many rows are on the page** (`INITIAL = 40`,
  `GUESS = 120` for a row never yet measured). Most rows becoming one line tall
  makes that guess far more accurate — the scrollbar should get *more* faithful,
  not less.
- **Keyboard reading** is `core/transcript/keys.ts` + `READING_KEYS_HELP`; the
  tab-stop rule is in `Transcript.tsx`. Both are user-facing text.
- **The setting's storage**: `ports.tabStore` (this tab) and
  `ports.sharedStore` (every tab of this browser, kept across restarts).
  `core/scroll/position.ts` is the existing example of a small persisted view
  preference.
- **Live state**: `LiveReply` (`core/stream/reduce.ts`) already carries the
  streaming text and a stable key; `followCurrentTool`
  (`core/sessions/currentTool.ts`) already names the running tool, and
  `WorkingLine` already renders it.
- **Where the control goes**: `ui/session/PageHead.tsx` owns the session's
  controls (Files, Copy ID, Archive) and `StatusBar`/`WorkingLine` sit under
  the message box.
- **The precedent for the whole thing is `core/appearance/theme.ts`**: a tiny
  persisted preference in `sharedStore` with a `CHOICES` list of
  `{ choice, label, about }`, a `kept: false` state for when the browser
  refuses storage, cross-tab `onChange`, and one shared instance per storage
  (`appearanceFor`). `ui/settings/AppearancePage.tsx` renders it as radios;
  `ui/files/FileView.tsx` renders an adjacent choice as `aria-pressed` chips
  (`Rendered` / `Source`) — the closest precedent for the control's markup.
- **A slider is the one precedent to avoid** unless it handles arrow keys,
  Home/End and a label for each stop itself: the positions must be exactly
  reachable by keyboard and touch, which numbered buttons give for free.
- **`?ui=old` is out of scope.** New work never goes into
  `frontend/src/components`, `hooks` or `lib`.
