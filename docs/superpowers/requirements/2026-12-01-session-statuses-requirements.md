# Session statuses — Requirements

**Status**: approved 2026-12-01 (operator accepted all nine flagged defaults).
**Amended**: 2026-12-01 (one amendment, operator sign-off — see Amendments).
**Branch**: `feat/session-statuses`
**Scope**: the web frontend's left sidebar, and the session status it reads.

**Frozen**: 2026-12-01. Changes from here are scope-change requests requiring
human sign-off, not review fixes.

> **What this document is.** The operator's review surface: the complete
> user-facing behaviour, and nothing else. It is the baseline every later
> design and plan is measured against. If it is not visible to a person using
> the sidebar, it does not belong here.
>
> **Review cost**: ~2 minutes.

### Decisions taken at approval (all defaults, accepted by the operator)

1. **Status is stored as its own small marker file in the session directory**,
   not as a field in `session.json` — setting a status must never race the turn
   engine's metadata writes. Today's `archived` marker is read as a legacy
   alias for status `archived`.
2. **Five statuses**: `recent`, `backlog`, `finished`, `canceled`, `archived`.
   `active` remains derived from having an open tab and is never settable.
   *(Amended by A2: `icebox` removed; `recent` demoted to the default value.)*
3. **The X control is replaced by a status dropdown**, with `Recent` as the
   first item. Consequence accepted: moving a tab to Recent costs two clicks
   where it used to cost one.
4. **One collapsible header per non-empty status** at the bottom of the
   sidebar, in an accordion (only one open at a time), all collapsed by
   default. `Archived` keeps its current position and look.
5. **Statuses are display-only.** Setting a session to `finished` or
   `canceled` mid-turn does not stop the turn.
6. **Harness tabs have no status.** They keep their existing
   close / dismiss / release controls unchanged.
7. **A new endpoint sets the status**; the existing archive endpoint keeps
   working as a legacy alias, because it is in the published OpenAPI document.
8. **Only `archived` hides a session.** Backlog, finished, and canceled
   sessions remain visible to session search and to the session-listing
   opcode.
9. **Setting a status closes the session's tab**, if one is open — a statused
   session is not in the active area.

### Amendments (operator sign-off required, recorded here)

**A1 — 2026-12-01, operator-approved.** *Sending a message to a session brings
it back into Active Tabs immediately, whatever its status. The only exception
is a session created with `/bg`, which is one-shot fire-and-forget.*

Why this is an amendment and not a review fix: decision 9 means a parked
session has no tab, and the original text left open whether a later send
restores one. It is user-facing behaviour, so it needed sign-off rather than a
designer's judgement. Consequence accepted: a Backlog/Finished/Canceled session
that receives a message becomes Active, and its stored status is untouched —
closing that tab returns it to its parked section. A session therefore shows in
exactly one place at a time, and parking is not destroyed by being worked on.

**A2 — 2026-12-01, operator-approved.** *`icebox` is removed. `recent` stops
being a status the user picks: it becomes the default "no decision yet" value,
and Recent Sessions is the union of finished + canceled + undecided. Rows there
show a finished/canceled icon so the two end states are distinguishable.*

Why: `icebox` earned nothing that `backlog` did not already do — two flavours of
"parked" is a distinction the operator did not want to maintain. And `recent`
never carried meaning of its own: it was the absence of a decision, so offering
it as a menu choice was offering nothing. Consequence accepted: a session marked
finished or canceled stays in Recent Sessions (it does not move to a section of
its own), which also means a decided session can never be lost between
statuses. The settable menu is therefore Backlog, Finished, Canceled,
Archived.

---

## Behaviour

Today the sidebar has three areas, and moving a session between them is a
one-way trip the user does not control: closing a tab drops the session into
Recent, and from there the only onward move is Archive. A session the user
means to return to has no resting place other than the recent list, which is
ordered by recency and therefore pushes it away.

This document gives the user a status they set explicitly, with named resting
places for work that is parked rather than finished.

### Statuses

A session is in exactly one of six statuses:

| Status | Meaning to the user |
|---|---|
| Active | Has an open tab. Derived — not settable. |
| Recent | The default. No explicit status chosen. |
| Backlog | I intend to work on this. |
| Finished | Done. |
| Canceled | Deliberately abandoned. |
| Archived | Hidden. |

Setting a status on a session that has an open tab closes the tab as part of
the same action.

### Working on a parked session

Sending a message to a session brings it into Active Tabs immediately, whatever
its status — Backlog, Finished, Canceled, or Archived. Its stored status
is not changed by the send. Closing the tab returns it to the section it was
parked in.

The single exception is a session created with `/bg`: that session never appears
in Active Tabs and never comes back into it, whatever is sent to it.

Setting a session's status to the status it already has is a no-op that
succeeds.

### Moving a session out of Active

The ✕ at the right edge of each Active tab row is replaced by a status control
with the same visual weight. Activating it opens a menu listing the six
settable statuses, in the order Recent, Backlog, Finished, Canceled,
Archived.

Choosing a status closes the tab and moves the session to that status's
section. The menu closes without acting if the user dismisses it.

### Moving a session between sections

Every row in a status section carries its own status control offering the same
six choices, so a session can be moved between statuses from wherever it is
shown, not only from Active.

A session can be returned to Recent this way, which is how a user un-parks
something they want back in the ordinary recent list.

### Looking at what is parked

Below Recent Sessions the sidebar shows one header per status that has at
least one session: `Backlog (3)`, `Finished (12)`,
`Canceled (2)`, `Archived (5)`. Each shows its count. A status with no
sessions shows no header.

Clicking a header expands that section and collapses any other. All sections
start collapsed, including Archived's current behaviour.

Rows inside an expanded section look like Recent Sessions rows and select the
session the same way.

Ordering within every section is by `lastActive`, newest first — the same
ordering Recent Sessions uses today.

### Status is visible at a glance

A row in a status section shows its status without the user having to
remember which header it is under, so a scrolled or partially expanded list
still reads correctly.

---

## What the user sees

An active tab row, with the status control where the ✕ used to be:

```
  1  ●  Fix the login redirect bug              [repo · web]   ⌄
  2  ○  Migrate the vault to age                [repo · web]   ⌄  2m
  3  ○  Investigate flaky CI                     [repo · cli] ⌄  1h
```

The menu, opened from row 1:

```
      ┌──────────────────┐
      │  Recent          │
      │  Backlog         │
      │  Finished        │
      │  Canceled        │
      │  Archived        │
      └──────────────────┘
```

The sidebar bottom after parking two sessions:

```
  Recent Sessions
  ○  Migrate the vault to age            [repo · web]  2m
  ○  Investigate flaky CI                 [repo · cli]  1h

  Backlog (2)                                                        ▸
  Archived (5)                                                       ▾
```

`Backlog` expanded:

```
  Backlog (2)                                                        ▾
  ○  Rewrite the README quickstart        [repo · web]  backlog  3d
  ○  Add a Tauri desktop shell            [repo · web]  backlog  1w
```

---

## Constraints

- **No session is ever lost from the sidebar.** Every session is reachable in
  exactly one section, under exactly one header (or is Active, or is listed in
  Recent).
- **A status change is durable.** It survives a page reload and a
  `seal serve` restart.
- **Setting a status never blocks on the session being idle.** It succeeds on
  a session that is mid-turn, and does not stop or cancel the turn.
- **An unknown status on disk never breaks the sidebar.** A session carrying a
  status this build does not recognise is shown in Recent.
- **The status control never loses the ability to close a tab.** There is no
  reachable state where a tab cannot be closed.
- **No secrets, no new network calls.** A status change is a local metadata
  write, visible in the transcript's audit trail like the existing archive
  action.

---

## Out of scope

Explicitly not this feature. Each is a real gap; none is *this* gap.

- **No kanban board.** No drag and drop, no columns, no multi-select, no bulk
  status changes.
- **No status history or timestamps.** The sidebar does not record or show
  when a session entered its status.
- **No per-status ordering, grouping, or filtering controls.** Every section
  sorts by `lastActive`.
- **No custom or user-defined statuses.** The six are fixed.
- **No status on harness tabs** (decision 6), because they are not sessions.
- **No status in the CLI/TUI or the chat channels.** The web sidebar is the
  only surface. Chat channels continue to show no notion of status.
- **No automatic status transitions.** Nothing moves a session to `finished`
  because a turn ended, or to `canceled` because it failed.
- **No cascade to child sessions.** A parent's status does not change its
  sub-agent sessions' statuses.
- **No confirmation on `Archived`.** It behaved this way before and still
  does.

---

## Done when

1. An Active tab row shows a status control in place of the ✕, and the ✕ is
   gone.
2. Choosing any of the six statuses from that control closes the tab and moves
   the session to the chosen section.
3. A session in Backlog, Finished, Canceled, or Archived offers the
   same six-choice control on its row, and choosing Recent returns it to the
   Recent Sessions list.
4. Each non-empty status has one header showing its name and count; empty
   statuses have no header.
5. Expanding one header collapses the others; all start collapsed.
6. Rows in a status section display the session's status.
7. A status set in the browser is still there after a reload and after a
   `seal serve` restart.
8. Setting a status on a mid-turn session succeeds and the turn continues.
9. A `session.json` written before this change appears in Recent Sessions,
   and one with a legacy `archived` marker appears under Archived.
10. A session with an unrecognised status value appears in Recent Sessions and
    the sidebar renders.
11. The existing archive endpoint still archives and unarchives, and unarchive
    lands the session in Recent.
12. Sending a message to a Backlog, Finished, Canceled, or Archived
    session puts it in Active Tabs straight away, and closing that tab returns
    it to the section it was parked in.
13. Sending a message to a `/bg` session does not put it in Active Tabs.

---

## Notes for the design phase

Facts the design should not have to rediscover. **Not requirements** — no
reviewer should raise these as behaviour.

- The three sections are *derived*, not stored: Active is "has a `TabList`
  entry", and Recent vs Archived is the presence of an `archived` marker file
  (`sessionArchivedMarkerPath`). There is no status enum to expand; this
  document introduces one.
- The partition lives in `Seal.Tabs.Partition.partitionSessions`, and it takes
  two session lists today. It will need to take the status dimension without
  breaking the two documented invariants in
  `2026-07-25-session-partition-invariants-design.md` — in particular that the
  three (now more) lists stay mutually exclusive by construction.
- `Seal.Gateway.ListsSnapshot.buildListsSnapshot` and
  `ListsSnapshotWire` are the wire surface; adding a section means adding a
  list there and a matching field in `frontend/src/hooks/useListsStream.ts`.
- `PUT /api/sessions/:id/status` is a new route; the route table is in
  `src-gateway-types/Seal/Gateway/Types/Route.hs` with the OpenAPI mirror in
  `Seal.Gateway.OpenApi`.
- The tab row's controls are in `frontend/src/components/ActiveTabs.tsx`
  (`TabRow`); session rows are `frontend/src/components/Sidebar.tsx`
  (`SessionRow`). Both need the control.
- `Seal.Tabs.Partition` is pure and directly testable; the existing spec is
  the model for the extended one.
