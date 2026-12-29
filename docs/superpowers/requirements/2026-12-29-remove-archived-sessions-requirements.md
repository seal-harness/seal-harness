# Remove the Archived session state — Requirements

**Status**: approved (2026-12-29, operator via flagged-issues defaults)
**Branch**: feat/remove-archived-sessions
**Scope**: delete the Archived session state everywhere; a session's states are `active`, `on_hold`, `done`, `abandoned` (its mark).

> **What this document is.** The operator's review surface: complete
> user-facing behaviour, nothing else. ~2 minutes to review.

## Behaviour

- A session has **one** state: its mark — `active` (the default), `on_hold`,
  `done`, or `abandoned`. These four are sufficient; there is no Archived.
- The transcript viewer's **Archive** button is gone, and so is the
  *Stop before archiving?* dialog it opened while a turn was running.
- A session is never read-only for being "archived": its message box, Send,
  attach, model picker, sub-agent Stop / Send again and setup panel are always
  offered as they are for any active, unmarked session. (Sending is still
  blocked for the ordinary reasons: a running turn, a waiting question, live
  updates down.)
- The session rail has no **Archived (n)** row and no Archived group. Its
  sections are Active tabs, On hold, Harnesses, Recent.
- A session's mark is changed only from the rail's mark control (existing) —
  no other path files it.
- `SESSION_MANAGE` `list` and `search` (and the legacy `SESSION_LIST` /
  `SESSION_SEARCH`) have no `archived` option. `list` lists every session on
  disk; `search` searches every session on disk (lineage and `children` rules
  unchanged).
- Sessions already on disk that carry an old `archived` marker file are listed
  as ordinary sessions (unmarked → `active`). Their transcript and metadata are
  untouched; the stray file is ignored, not deleted.

## What the user sees

- The page head has **no Archive button** and **no Archived pill**. A working
  session shows its Working pill as before.
- The message box reads `Message <agent>…` and is enabled (no
  "Archived sessions are read-only. Restore it to send." line, no "Restore
  this session to write a message" placeholder).
- No "This session is archived." notice above the transcript.
- The rail footer has the Row details control only; there is no
  `Archived (n)` toggle.
- Sending a message to a session marked `done` or `abandoned` still reopens it
  in Active tabs (existing behaviour, unchanged).

## Constraints

- **Nothing in the web UI reads, writes or renders "archived".**
- **No gateway route serves archiving**: `GET /api/sessions/archived` and
  `PUT /api/sessions/:id/archived` are gone (404 as unknown routes).
- The lists snapshot carries no `archivedSessions` key.
- A session's mark stays a marker file `<sessionDir>/mark`, and `active` stays
  the absence of a file (unchanged design).
- Existing mark behaviour is unchanged: On hold / Done / Abandoned chosen from
  the rail close the session's tab; a message reopens it.
- The Memory system's own archive (`MEMORY_MANAGE` `archive`, `active/` vs
  `archived/`) is a different concept and is **not** touched.
- Harness *Destroy* keeps working; its hint no longer claims it archives the
  session.

## Out of scope

- Any search or filter UI for the rail (the replacement for archiving named by
  the operator) — a separate feature.
- Deleting stray `archived` marker files already on disk.
- The Memory store's active/archived directories and `MEMORY_ARCHIVE`.
- Migrating or rewriting existing `docs/` design records that mention the old
  state.

## Done when

1. The transcript viewer shows no Archive button, no Archived pill, no
   archived notice; the composer is never disabled for being archived.
2. The rail shows no Archived row/group for a snapshot that lists no archived
   sessions, and no code path asks the snapshot for one.
3. `GET /api/sessions/archived` and `PUT /api/sessions/:id/archived` are absent
   from the dispatch table, the route spec and the OpenAPI document.
4. The `lists` snapshot JSON has no `archivedSessions` field.
5. `SESSION_MANAGE` (list/search) rejects/ignores no archived option; neither
   `archived` property nor the ArchivedScope parser exists.
6. A pre-existing session dir with an `archived` marker file is listed by
   `listSessions` and by `/api/sessions`.
7. `make check` green (Haskell build + tests + hlint, frontend lint + vitest,
   coverage thresholds); visual/e2e suites updated for the removed controls.

## Notes for the design phase

- The archived state today is: `<sessionDir>/archived` marker file
  (`Seal.Config.Paths.sessionArchivedMarkerPath`), `Seal.Session.Store`'s
  `listArchivedSessions` / `updateSessionArchived` / the marker check in
  `listSessions`, `Seal.Tabs.ensureTabUnlessClosed`'s archived check,
  `Seal.Tabs.Partition`'s `psArchivedSessions`, `ListsSnapshotWire.lswArchivedSessions`,
  `Seal.Gateway.API`'s two routes + `handleSessionArchived` + `parseArchivedFlag`,
  `Seal.Gateway.ListsSnapshot`'s archived list, `Seal.Gateway.Broadcast`'s
  `listsStatusFrame`, `Seal.Gateway.Types.Route` `RouteSessionsArchived` /
  `RouteSessionArchived`, `Seal.Gateway.OpenApi` arms, `Seal.Gateway.DispatchRoutes`
  rows, `Seal.ISA.Ops.Session`'s `archived` field in list/search and the legacy
  shims, `Seal.ISA.Ops.Session.SearchSchema.ArchivedScope` & `parseArchived`,
  and frontend `core/sessions/archive.ts`, `isArchived`, `ArchivedNotice.tsx`,
  `StopArchiveDialog.tsx`, `SessionRail`'s Archived group, `setArchived`,
  `archivedSessions` on the `Lists` type, `Archived` visual scene, and the e2e
  specs that drive it.
- `Seal.Session.Mark.markAllowsTab` still keeps a marked session from
  re-opening a tab; the "archived" half of `ensureTabUnlessClosed` goes, the
  mark half stays.
