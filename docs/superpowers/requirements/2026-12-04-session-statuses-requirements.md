# Session statuses in the left session bar — Requirements

**Status**: approved (2026-12-04, operator — corrected the model across four
rounds: Archived dropped, Idle dropped, read-only and Restore dropped, status
named Active).
**Frozen**: 2026-12-04. Changing a requirement from here is a scope change
request, not a review fix.
**Defaults taken at approval**: (1) the window control defaults to `All`, so no
existing user's bar changes until they touch it; (2) status is stored in its own
small file beside `session.json`, not inside it; (3) the previous app is not
modified at all.

**Amended 2026-12-04** (operator approved, four additions from the design review;
see the design's §5.1): (A1) marking a session Done or Canceled does **not** close
its tab — the tab set is never mutated by a status change; (A2) the window filters
by `lastActive`, so a session finished today but last touched last month drops out
at `This week`, accepted as the crude stopgap's cost; (A3) the status control is
invisible until hover or keyboard focus — touch devices are out of scope; (A4)
automatic turns are unchanged in *what they run*, and a parked session running one
renders in its own section with its tab badge. **Amended 2026-12-04**: any message
whose text a person sent — from the web app, a chat channel, or as the answer to a
pending question — promotes that session to `Active` (requirement 8 wins over
A4's original "chat channels unchanged" wording, which was written before the
promotion point was known to be the funnel every send reaches). **A5 (restored)**: the
`Harnesses` group stays exactly as it is — it is live, tested code and the only
in-app link to the harness page.

**Branch**: `session/sidebar-statuses`
**Supersedes**: PR #379 (`feat/session-statuses`), abandoned by the operator.
**Scope**: the new web app's left session bar and the session status it reads.
Nothing in the previous app (`?ui=old`) changes.

> **What this document is.** The operator's review surface: complete
> user-facing behaviour, nothing else. ~2 minutes to review.

## Behaviour

A session has exactly one status. There are four:

| Status | Meaning to the person |
|---|---|
| **Active** | The default. The working set. |
| **Backlog** | Parked on purpose. I intend to come back to this. |
| **Done** | Finished. |
| **Canceled** | Deliberately abandoned. |

`Archived` is gone. `Idle` is gone as a section.

### The left bar

```
  New session

  ACTIVE
    ●  Fix the login redirect bug          web · seal-harness   ⌄
    ○  Migrate the vault to age            web · seal-harness   ⌄  2m
  HARNESSES
    ●  build-watch                         running              ⌄
  BACKLOG (4)                                                     ▸
  DONE (12)                                                       ▸
  CANCELED (2)                                                    ▸

  Show history: Today · This week · This month · All
  Row details ▾
```

`Active` replaces today's `Active Tabs` and `Idle` sections, which become one.
`Active` replaces today's `Active Tabs` and `Idle` sections, which become one.
The `Harnesses` section is unchanged. A session sits in the section named by its
status. Only `Active` is expanded by default.

### The status control

Every session row in the bar carries a small control at its right edge, where
the `✕` sits today. It appears on hover or keyboard focus and opens a menu of
the statuses that row can be moved to.

- On an **Active** row the menu offers **Backlog**, **Done**, **Canceled**.
- On a **Backlog / Done / Canceled** row the menu offers **Active** plus the
  other two.

A row never offers the status it is already in. Choosing a status moves the
session to that status's section immediately.

There is no longer any notion of closing a session, and no `✕`. The status menu
is the only control: a session leaves `Active` when the person gives it another
status.

Harness rows and raw-shell rows are not sessions. They keep the controls they
have today and carry no status menu.

### The session header

The `Archive` button at the top right of a session's page becomes a status
control showing the session's current status, opening the same menu. The
`Archived` pill and the "This session is archived" notice are gone.

There is no read-only state and no Restore. A session in `Backlog`, `Done`, or
`Canceled` is used exactly like any other: its transcript reads, its files open,
and its message box accepts a message.

### Sending a message

Sending a message to a session sets its status to `Active`, so it appears under
`Active` straight away and is no longer parked. The one exception is a `/bg`
session, which never appears in the bar.

### Show history

The archive flag is replaced by a window control at the foot of the bar:
**Today**, **This week**, **This month**, **All**. It is remembered per browser
and defaults to **All**, so nothing changes for anyone who does not touch it.

It governs which **`Active` sessions without a tab**, **`Done`** sessions, and
**`Canceled`** sessions are listed. It never governs `Backlog` — not decaying is
what Backlog is for — and it never hides a session that has an open tab or is
waiting for you.

A section with no sessions shows no header.

## Constraints

- **No session is lost.** Every session is reachable in exactly one section, or
  by widening the window. No session is in two sections at once, and none in
  zero.
- **A status survives a reload and a `seal serve` restart.**
- **Setting a status never blocks on the session being idle.** It succeeds on a
  session mid-turn and does not stop or cancel the turn.
- **An unrecognised status on disk never breaks the bar.** Such a session is
  shown as `Active`.
- **No secrets, no new network destinations.** A status change is a local
  metadata write against this gateway.
- **Sessions archived before this change remain reachable.** A legacy `archived`
  marker is read as `Done`, so nobody's archived work reappears as active.

## Out of scope

Each is a real gap; none is *this* gap.

- **A real history view.** Browsing, searching, and filtering every past session
  wants a page of its own, not the left bar. The window control is deliberately
  the crude stopgap.
- **No drag and drop, no columns, no kanban board, no bulk changes.**
- **No status history or timestamps.** The bar does not record when a session
  entered its status.
- **No custom or user-defined statuses.** The four are fixed.
- **No status on harness or shell rows.** They are not sessions, and the
  `Harnesses` group keeps its current controls unchanged.
- **No automatic status transitions.** Nothing marks a session Done because a
  turn ended, or Canceled because it failed.
- **No cascade to child sessions.**
- **No change to the previous app** (`?ui=old`). It is not touched at all by
  this work; it keeps its own sections and its `✕` and will be removed
  separately later.
- **No CLI, TUI, or chat-channel surface** for status.

## Done when

1. The bar shows `Active`, `Harnesses`, `Backlog`, `Done`, `Canceled` — no
   `Idle` and no `Archived` section.
2. `Active` holds a session with status `Active`, whether or not it has a tab.
3. Every session row offers a status control on hover and on keyboard focus,
   and the menu lists only statuses other than the row's own.
4. Choosing a status moves the session to that section straight away.
5. A row in `Active` offers Backlog/Done/Canceled; a row in Backlog, Done, or
   Canceled offers Active plus the others.
6. The session header offers the same status control, and the `Archive` button,
   the `Archived` pill, and the archived notice are gone.
7. No session page is read-only: a session in Backlog, Done, or Canceled accepts
   a message like any other, and there is no Restore control anywhere.
8. Sending a message to a session with any status puts it under `Active`, and a
   `/bg` session never appears there.
9. The window control filters `Active`-without-a-tab, `Done`, and `Canceled`;
   changing it survives a reload; `Backlog` is unaffected; a session with an open
   tab or waiting for you stays visible at every setting.
10. A status set in the browser is still there after a reload and after a
    `seal serve` restart.
11. A session whose status file is missing or unreadable appears under `Active`,
    and one with a legacy `archived` marker appears under `Done`.
12. Setting a status on a mid-turn session succeeds and the turn continues.
13. `make check` is green, and each of 1–12 is asserted by a test that fails
    without the change.

## Notes for the design phase

Facts a designer should not have to rediscover — explicitly **not** requirements.

- Requirements, design and plan for the abandoned #379 are on
  `origin/feat/session-statuses`. They are a starting point for the vocabulary
  and the storage hazard, **not** a patch to apply: the operator judged porting
  it more work than reimplementing, and its frontend is in the previous app.
- Today's sections are derived, not stored: `frontend/src/core/sessions/list.ts`
  (`groupSessions`) splits `tabSessions` from `recentSessions` and lists
  `archivedSessions` separately. There is no status enum in the new app at all.
- `archived` on disk is a marker file, `sessionArchivedMarkerPath` in
  `src/Seal/Config/Paths.hs`, written by `updateSessionArchived` in
  `src/Seal/Session/Store.hs`. `session.json` is rewritten whole every turn, so
  a status written there would race the turn engine — a separate small file has
  one writer. #379's `Seal.Session.Status` documents this hazard.
- The partition is `Seal.Tabs.Partition.partitionSessions`, pure and directly
  testable. The wire is `ListsSnapshotWire` plus
  `frontend/src/core/wire/session.ts` (`lists`).
- The bar is `frontend/src/ui/shell/SessionRail.tsx`; session rows are
  `SessionRow` in that file; the header is `frontend/src/ui/session/PageHead.tsx`;
  today's read-only state is `archived` threaded into `Composer` as `readOnly`
  in `frontend/src/ui/session/SessionPage.tsx`, and it is **removed** by this
  work rather than generalised.
- `frontend/src/core/sessions/archive.ts` (the optimistic `createArchive` store)
  is the shape the status control's optimistic update should follow, and is
  deleted by this work.
- Routes are declared three times over: `Route.hs` GADT plus `routeMeta` plus
  `allRoutes`, the `OpenApi.hs` mirror, and the runtime `dispatchApi` arm in
  `API.hs`. Missing the fourth is a silent 404.
- `sessionIdCapture` does not validate; the handler must call `mkSessionId`
  itself.
- `frontend/oxlint.config.ts` forbids `setInterval`; persistence goes through the
  `Ports` in `frontend/src/core/ports.ts`.
