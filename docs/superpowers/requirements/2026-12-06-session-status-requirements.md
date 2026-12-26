# Session status — Active, On hold, Done, Abandoned — Requirements

**Status**: approved 2026-12-06 (operator accepted all seven flagged defaults).
**Branch**: `feat/session-status-<NN>` (to be cut from `main` once the issue exists)
**Scope**: the session rail in the web app (the left session list, new app at
`?ui=new`), and the gateway that decides what the rail shows.

**Frozen**: 2026-12-06. Changes from here are scope-change requests requiring
human sign-off, not review fixes.

**Amended 2026-12-06 by the operator**: the control moved from the LEFT of the
age to the RIGHT of it (decision 8). Everything else in this document stands.

**Amended by the operator (2026-12-17)**: the control is no longer Active tabs
only. **On hold** rows carry the same chevron and the same drop-down, except
that **On hold** is not one of its items — a row already in On hold offers
**Done** and **Abandoned** only (decision 5, restated below). Everything else
in this document stands.

### Decisions taken at approval (all defaults, accepted by the operator)

1. The **Idle** heading is renamed **Recent**; each row's own idle state mark is
   unchanged. Done and Abandoned rows join it, marked with their own label.
2. Marking a session **does not stop** a running turn.
3. **On hold** sits directly after Active tabs, before Harnesses; collapsible;
   expanded on first load.
4. The menu also opens on keyboard focus, and a tap opens it rather than
   navigating.
5. The control is on **Active tabs and On hold rows only**; the On hold
   row's menu lists Done and Abandoned (On hold is where the row already is).
   *(Amended by the operator, 2026-12-17.)*
6. Done and Abandoned differ only in their label.
7. Stored words: `active`, `on_hold`, `done`, `abandoned`.
8. *(Amended after implementation)* The control sits to the **right** of the age,
   not the left. Originally requested on the left; the operator changed it once
   they had seen it.

> **What this document is.** The operator's review surface: the complete
> user-facing behaviour, and nothing else. It is the baseline every later design
> and plan is measured against. If a person cannot see it in the rail, it does
> not belong here.
>
> **Review cost**: ~2 minutes.

---

## The problem

The Active tabs section is a list of everything not yet put away. It grows
without bound: a session that is finished, abandoned, or waiting on someone
else stays in it, because today the only ways out are "wait until it goes idle
and unremarkable" or "archive it" — and archiving is the wrong tool for a
session that is finished but whose transcript you still want in the working
list.

A person needs to say, in one gesture, what a session's fate is, and have the
rail respect it: **On hold** ("not now, but it is still mine"), **Done**, and
**Abandoned**.

## What the user sees

### Four statuses, three of them new

Every session has a status. A session that has never been marked is **Active**.

| Status | What it means | Where its row lives |
|---|---|---|
| **Active** | In play. | Active tabs (under today's rules: it has a tab, or is working, waiting on you, or failed) |
| **On hold** | Parked deliberately. Needs attention again later, not now. | **On hold** |
| **Done** | Finished successfully. | **Recent** |
| **Abandoned** | Given up on. | **Recent** |

**Done** and **Abandoned** are the same behaviour with different labels: both
are finished, both leave the working list.

### The control

In the **Active tabs** and **On hold** sections, immediately to the **right of the
age** on each row, there is a small chevron control.

- It sits right of the age, on the age's own line; the unread count and the tab
  character keep their places below. Because the control is the rightmost thing
  on that line, the age now sits one control width further from the row's right
  edge than it did — an accepted consequence of the control's side.
- Hovering it opens a small drop-down menu listing **On hold**, **Done** and
  **Abandoned**. On an **On hold** row the same control opens the same menu
  minus **On hold** — the row is already there — so it lists **Done** and
  **Abandoned**.
- **Choosing one sets that session's status.** The menu closes.
- The control appears on Active tabs and On hold rows. Harness rows, Recent
  rows and Archived rows do not carry it.

### What choosing a status does

For **all three** statuses:

1. **The session's tab is closed.** This is the point of the feature: the tab
   slot is freed and the row leaves Active tabs. A closed tab's chat address
   (`/a`, `/3`) goes with it.
2. **The row leaves Active tabs immediately** — not on the next refresh, and not
   "once it goes idle". A session that was working, waiting on you, or failed
   leaves too: its status outranks those signals.
3. **The status is remembered by Seal, not by the browser.** Reloading the page,
   opening the rail on another machine, or restarting Seal shows the same place
   for that session.
4. **Other open windows and clients update** without a reload.

Then:

- **On hold** → the row appears in the **On hold** section.
- **Done** / **Abandoned** → the row appears in the **Recent** section, carrying
  a small mark that says which it is, so a finished session is not mistaken for
  one that merely went idle.

### On hold

A section of its own, between **Active tabs** and **Harnesses**, holding the
sessions parked for later. It has a heading with the count, it can be collapsed
and opened again like the other groups, and it starts **expanded** — parking a
session must not make it feel lost.

### Recent

The section that already exists under the name **Idle** holds the sessions with
no open tab; it is where the old app's "Recent Sessions" moved to. It gains the
Done and Abandoned rows, marked as such.

### Coming back

**There is nothing to click to bring a session back.** A parked or finished
session returns to Active tabs when a message is sent to it — from the web app,
or from a chat channel. That applies to all three statuses:

- Sending a message to an On hold, Done or Abandoned session sets its status
  back to **Active**, opens its tab, and puts it in Active tabs immediately.
- This is the same path a never-marked session takes, so a message from
  Telegram reopens a parked session exactly as a message typed in the browser
  does.

### Nothing else moves

- Archiving keeps working as it does today, and a session that is both archived
  and marked keeps its place in **Archived**.
- Reading a session, opening it, or a turn ending does **not** change its
  status.
- An idle session that has never been marked is untouched: it still falls to
  Recent on its own, as today.

## Constraints

These are invariants a person would notice being violated.

1. **The rail never disagrees with itself.** A session appears in exactly one
   section, including while the change is in flight.
2. **A status change is not lost.** If the request fails, the row goes back to
   where it was and the person is told; it never silently stays where it looks
   like it moved from.
3. **Nothing is destructive.** Closing the tab and setting a status remove
   nothing: the transcript, `session.json`, and the workdir are untouched, and a
   message brings the session back.
4. **The status survives a restart** and is visible to every client.
5. **A message always wins.** No status may keep a session out of Active tabs
   once a message has been sent to it.
6. **The chevron never navigates.** Hovering or choosing from the menu does not
   open the session; the row keeps behaving as one link (Ctrl/Cmd-click and
   "Open in new tab" included).

## Out of scope

Stated so they are not re-litigated during design review.

- **Automatic status.** Nothing becomes Done or Abandoned on its own — not a
  finished turn, not a failed one, not a closed tab.
- **Filtering, sorting or counting by status** beyond the On hold heading's
  count.
- **Status on the session page, in search, or in `SESSION_MANAGE`.** This change
  is the rail.
- **Stopping a running turn** when a status is chosen. Stop stays its own
  control (see the flagged decision below).
- **Bulk status changes** ("mark all Done").
- **The old app at `?ui=old`.**

## Done when

1. Hovering the control right of a row's age in Active tabs shows On hold, Done
   and Abandoned, and on an On hold row shows Done and Abandoned; choosing one
   closes the menu and applies it.
2. Choosing any of the three closes the session's tab and removes the row from
   Active tabs, including when the session was working, waiting on a person, or
   failed.
3. On hold rows appear under an On hold heading between Active tabs and
   Harnesses; Done and Abandoned rows appear in Recent, each marked with its own
   label.
4. The status survives a page reload and a restart of Seal, and a second client
   shows the same placement.
5. Sending a message to an On hold, Done or Abandoned session — from the web app
   and from a chat channel — sets it back to Active and returns it to Active
   tabs with a tab open.
6. A failed status change returns the row to where it was and says what went
   wrong.
7. A session that is both archived and marked still shows under Archived.
8. The row is still one link: Ctrl/Cmd-click opens it in a new tab, and using
   the menu never navigates.
9. `make check` passes, and the new behaviour is covered by tests that fail
   against the code before this change.

## Flagged decisions (each taken with a default)

1. **The Recent section's heading.** You called it "Recent Tabs"; it is labelled
   **Idle** today. → *Default: rename the heading to **Recent**, leaving each
   row's own "idle" state mark alone.* Say if you would rather keep "Idle".
2. **Marking a session does not stop its turn.** → *Default: no. Status decides
   where a session lives; Stop stays the separate control that ends a turn. A
   Done session's running turn finishes in the background and its reply is
   still recorded.*
3. **On hold placement and default.** → *Default: directly after Active tabs,
   before Harnesses; collapsible; expanded on first load.*
4. **Keyboard and touch.** Hover alone is unreachable without a mouse. →
   *Default: the menu also opens when the control is focused from the keyboard,
   and tapping the control on a touch screen opens it instead of opening the
   session.*
5. **Which rows get the control.** → *Default: Active tabs rows only — that is
   the section the feature exists to shorten.* *(Amended by the operator,
   2026-12-17: On hold rows carry it too, without the On hold item.)*
6. **Done and Abandoned differ only in their label** — same tab closure, same
   destination, same way back. → *Default: yes.*
7. **The stored words.** → *Default: `on_hold`, `done`, `abandoned`, with
   `active` for a session never marked; shown as "On hold", "Done",
   "Abandoned".*
