# Session statuses in the left session bar — Design

**Date**: 2026-12-04
**Branch**: `session/sidebar-statuses`
**Requirements**: [`2026-12-04-session-statuses-requirements.md`](../requirements/2026-12-04-session-statuses-requirements.md)
(approved and frozen 2026-12-04)
**Supersedes**: PR #379 `feat/session-statuses` (abandoned — its frontend is in
the previous app and it conflicts with `main`).

> This design is measured against the frozen requirements. A finding that
> contradicts a stated constraint or an out-of-scope item is a **CONSTRAINT
> CORRECTION**, not a blocker. A finding that would change user-facing behaviour
> is a **NEW REQUIREMENT** and needs human sign-off.

---

## 1. The model

### 1.1 Four statuses, one of them derived-in-name-only

| Status | Wire word | Meaning |
|---|---|---|
| Active | `active` | The default. The working set. |
| Backlog | `backlog` | Parked on purpose. |
| Done | `done` | Finished. |
| Canceled | `canceled` | Deliberately abandoned. |

`active` is a real stored status, unlike #379's design where Active was derived
from tab presence. The reason is the requirements: an Active section that
contains a session with no tab (constraint "`Active` holds a session with status
`Active`, whether or not it has a tab") cannot be derived from tabs alone.

A tab is orthogonal and still derived: `tabSessions` says which sessions have an
open tab, and the row shows a tab badge. **Section membership is the status;
the badge is the tab.** That is what makes the dropdown coherent — setting a
status never has to reason about tabs.

### 1.2 Why the marker file, not `session.json`

`session.json` is rewritten whole on every turn by the turn engine
(`writeMetaFileAtomic`), so a status written into it by read-modify-write would
either clobber a concurrent turn's `last_active` or be clobbered by it. A
separate file has exactly one writer: the gateway's status handler.

`<sessionDir>/status`, one lowercase word, newline-terminated. #379 is the
precedent for this hazard; this design reimplements it rather than porting the
branch. Unlike #379 there is no `archived` word in the vocabulary.

### 1.3 The legacy marker

`sessionArchivedMarkerPath` (`<sessionDir>/archived`) is read as `Done` when no
`status` file exists. Requirements constraint: *"Sessions archived before this
change remain reachable."* Mapping to `Done` rather than a fifth `Archived`
status is the operator's decision: archived is "unnecessary complexity", and
`Done` is the closest honest meaning for "I put this away".

A legacy marker is never written again and never deleted. It is shadowed the
moment a `status` file exists, so the read order is: `status` file → legacy
marker → `active`.

### 1.4 Read is total

`readSessionStatus` never throws and never fails:

| On disk | Result |
|---|---|
| `status` file, a known word | that status |
| `status` file, unknown word (`"icebox"`, `"ARCHIVED"`, `""`) | `active` |
| `status` file unreadable (permissions, is a directory, invalid UTF-8) | `active` |
| no `status` file, legacy `archived` marker | `done` |
| neither | `active` |

Requirements constraint: *"An unrecognised status on disk never breaks the bar."*

---

## 2. Backend

### 2.1 `Seal.Session.Status` (new module)

```haskell
data SessionStatus = StActive | StBacklog | StDone | StCanceled
  deriving stock (Eq, Ord, Show, Enum, Bounded)

sessionStatusWire    :: SessionStatus -> Text
parseSessionStatus   :: Text -> Maybe SessionStatus   -- exact, lowercase
settableStatuses     :: [SessionStatus]               -- menu order
isParked             :: SessionStatus -> Bool         -- /= StActive
```

`settableStatuses = [StActive, StBacklog, StDone, StCanceled]` — an explicit
list, because order is a product decision, not a `Bounded` accident. Note it
includes `StActive` here: the menu for a parked row must offer Active, unlike
#379 where `recent` was excluded. Filtering out the row's own status is the
*frontend's* job (`5.2`), not the vocabulary's.

Hand-written wire codec, not derived from `Show` (house rule: `Show` is for
debugging, not serialization).

### 2.2 Storage — `src/Seal/Config/Paths.hs`, `src/Seal/Session/Store.hs`

`sessionStatusPath :: SealPaths -> SessionId -> FilePath` →
`<sessionDir>/status`.

```haskell
readSessionStatus   :: SealPaths -> SessionId -> IO SessionStatus   -- total, never throws
updateSessionStatus :: SealPaths -> SessionId -> SessionStatus -> IO Bool
```

`readSessionStatus` wraps its whole body in `catch` on `IOException`. That is
deliberate and is the one place this design accepts a broad catch: the function
is on the list-render path for every session, and one unreadable directory must
not take the sidebar down.

`updateSessionStatus` ordering is load-bearing:

1. Check `session.json` exists → `False` if not (caller surfaces 404). **Before**
   any `createDirectoryIfMissing`, so an unknown session creates no directory
   and no file.
2. `StActive` → remove the status file if present. This is the only status that
   deletes; it also **deletes a legacy marker**, so choosing Active on a
   legacy-archived session actually un-parks it rather than being re-read as
   `done` forever.
3. Any other status → write via a shared `writeFileAtomic0600` (0600 file, 0700
   dir, unique temp, `chmod`, `rename`), factored out of the existing
   `writeMetaFileAtomic` so both use one implementation.
4. A non-`Active` write also removes any legacy marker. Otherwise a legacy
   marker would resurface as `done` after a later Active write removed the
   status file. This is the invariant #379 got right and is worth keeping.

**`listSessions` / `listArchivedSessions` are not deleted.** The previous app
(`?ui=old`) still calls them through `GET /api/sessions` and
`GET /api/sessions/archived`, and the requirements forbid touching that app. They
stay as thin filters, exactly as they are today. Removing them is a separate
change once the previous app is deleted.

### 2.3 Wire

`SessionInfo` gains `sessionStatus: SessionStatus` (never null; a decoder default
of `active` covers an older server). The key is **`sessionStatus`, not `status`**:
the same `lists` document already carries `tabs[].status` meaning harness
liveness (`running|idle|exited|orphaned`). Two vocabularies under one key is a
trap.

`ListsSnapshotWire` gains **`statusSections`**: `[{status, sessions}]` for
`backlog`, `done`, `canceled` — non-recent statuses only, empty groups omitted,
in `settableStatuses` order. Active sessions stay in `tabSessions` and
`recentSessions` as today, so the rail can keep using them; `statusSections`
only needs to carry what today's wire cannot express.

**`archivedSessions` is kept on the wire but emptied.** The previous app reads
it; leaving the field present (empty) means that app degrades to "no archived
sessions" rather than a decode error. It is not part of this design's behaviour.

### 2.4 Partition — `Seal.Tabs.Partition`

Signature changes from `(TabList, [SessionMeta], [SessionMeta])` to
`(TabList, [(SessionStatus, SessionMeta)])`. Rules, by construction, in one
traversal:

- `psTabSessions` — has a `BoundSession` tab. Carries its status, so the row
  renders correctly.
- `psActiveSessions` — no tab, status `active`. Replaces today's
  `psRecentSessions` as the section the rail's Active group reads; the wire keeps
  `recentSessions` pointing here so the previous app is unaffected.
- `psByStatus` — no tab, status `backlog`/`done`/`canceled`, in
  `settableStatuses` order, empty groups omitted.

Mutual exclusion and completeness are QuickCheck properties over bounded
generators of status × tab list, as in the existing spec.

### 2.5 Route — `PUT /api/sessions/:id/status`

Body `{"status": "backlog"|"done"|"canceled"|"active"}`; answer
`200 {"ok":true,"sessionStatus":"backlog"}`, `400` for an unknown word or a
missing/wrong-typed field, `404` for an unknown session.

Four edits, all required — the runtime does **not** use the typed route table, so
missing the fourth is a silent 404:

1. `src-gateway-types/.../Route.hs` — GADT constructor
2. `src-gateway-types/.../Route.hs` — `routeMeta` arm
3. `src-gateway-types/.../Route.hs` — `allRoutes` entry
4. `src/Seal/Gateway/API.hs` — `dispatchApi` arm
5. `src/Seal/Gateway/OpenApi.hs` — mirror arm

`test/Seal/Gateway/ApiRouteSpec.hs` asserts the route count, currently **93**;
this change makes it 94.

`sessionIdCapture` does **not** validate (its decode arm is `Right`
unconditionally), and WAI splits the path before percent-decoding, so a segment
can contain `../../`. The handler calls `mkSessionId` itself and returns 400 on
`Left`, exactly as the existing archived arm does. A traversal test pins it:
`PUT /api/sessions/..%2f..%2fetc/status` is a 400 and writes nothing.

**The endpoint does not touch tabs.** Under this model a status change is not a
tab operation. `/archived` today closes the tab; the new route has no such
behaviour, and `PUT /archived` keeps its current behaviour untouched so the
previous app is unaffected.

**Status is settable mid-turn.** Nothing in the handler consults turn state, and
there is no `cancelSession` call. Requirement: *"Setting a status never blocks on
the session being idle."*

### 2.6 Send promotes to Active — `src/Seal/Gateway/Send.hs`

In the `Plain` branch, at the dispatch point **before** `startPlainTurn` forks, so
the promotion is synchronous with the send rather than racing the turn end:

```haskell
when (not isBg) $ updateSessionStatus paths sid StActive >> triggerBroadcast deps
```

`/bg` sessions are excluded — a background session must not be dragged into the
rail. The status write is unconditional rather than conditional on the current
status, so a send to an already-Active session costs one `doesFileExist`.

`ensureTabUnlessArchived` (`src/Seal/Tabs.hs`) currently consults the legacy
marker to decide whether to auto-tab. It is redefined in terms of the status and
becomes `ensureTabForStatus`: no tab when the status is `backlog`. `done` and
`canceled` still get a tab from an automatic turn — they record an end state
rather than suppressing the tab — and `archived` no longer exists as a status.
This keeps the operator-visible behaviour that parking suppresses auto-tabbing,
via the status rather than via the marker.

**Every auto-tab site must change, not just the send path.** There are five, and
three of them go through the guard:

| Site | Today | Change |
|---|---|---|
| `Send.hs` slash-command branch (`/tab`, `/new`) | `ensureTabUnlessArchived` | `ensureTabForStatus` |
| `Send.hs` turn-completion branch | `ensureTabUnlessArchived` | `ensureTabForStatus` |
| `Core/TurnEngine.hs` post-turn | `ensureTabUnlessArchived` | `ensureTabForStatus` |
| `Core/TurnEngine.hs:888,1405` handoff deps | `ensureTabForSession` **unguarded** | `ensureTabForStatus` |
| `Ops/Agent.hs:1131` handoff `ahdEnsureTab` | via the deps above | inherits the change |

The handoff rows are the subtle ones: they call `ensureTabForSession` (the
unguarded version) today, so a sub-agent's session acquires a tab regardless of
status. Left alone, a handoff started from a Backlog session would drag work
back into the rail — the exact clobbering Backlog exists to prevent. Since this
reaches `TurnEngine` and `Ops/Agent`, it is wider than "the send path" and is
planned as its own work unit.

---

## 3. Frontend — core

### 3.1 `core/sessions/status.ts` (new)

```ts
export type SessionStatus = 'active' | 'backlog' | 'done' | 'canceled'
export const STATUSES: readonly SessionStatus[]   // menu order
export const STATUS_LABELS: Record<SessionStatus, string>
export function statusChoices(current: SessionStatus): SessionStatus[]  // all but current
export function createStatus(put: (s: SessionStatus) => Promise<Result<unknown>>): Store<StatusState>
```

`statusChoices` is where requirement 3 ("a row never offers the status it is
already in") and requirement 5 live, and it is why `settableStatuses` on the
Haskell side includes `active`: the vocabulary is complete, the filter is one
pure function, and it is directly testable without a DOM.

`createStatus` follows the shape of today's `createArchive`: optimistic, with
`pending`/`done`/`refused`/`failed`/`unknown` phases and a `listed()` handshake
that drops the override once the server's list agrees. It is a new file, and
`core/sessions/archive.ts` is deleted.

### 3.2 Grouping — `core/sessions/list.ts`

`SessionGroups` becomes:

```ts
{ active, needsYou, backlog, done, canceled }
```

`idle` is deleted (requirements: Idle goes away). `archived` is deleted.

`active` is every session whose status is `active`, tab or not, **minus** those a
harness works in (they are listed under their harness, as today). Ordering keeps
today's `RANK` (needs-you → failed → unread → idle → working), which is
independent of status and still useful inside Active.

**The Harnesses group is removed, and with it the harness-session exclusion.**
The operator's instruction: the group is not implemented, so it goes. Two edits,
and they must happen together:

1. `HarnessGroup` is dropped from the rail (`SessionRail.tsx:217`).
2. The `harnessSessionIds` exclusion in `groupSessions` goes with it
   (`list.ts:42-43`).

Removing only the first would leave `groupSessions` still filtering out every
session a harness works in, with nowhere left to list them — those sessions
would vanish from the rail entirely. Dropping both means such a session is
listed under its status like any other, which also removes the only exception to
"choosing a status moves the session to that section" (requirement 4).

`core/harness/tabs.ts` and `core/api/tabs.ts` stay: `sessionTab` and the
harness control API are used elsewhere, and harness tabs created by the CLI or
the previous app still arrive on the wire. They are simply no longer listed in
the rail. That is a deliberate regression on a surface the operator is
retiring, recorded here rather than left to be discovered.

**`core/sessions/list.test.ts` needs real rewriting, not a rename.**
`groupSessions` currently returns `idle` and `archived`, and those are asserted
directly (`:16-17`, `:45`, `:48`, `:61`). Those assertions must be *replaced* by
status-based ones, not deleted: the cases they cover — a session that is neither
tabbed nor busy, and one that was archived — are exactly the cases the new
grouping must get right. Deleting them would remove coverage of the behaviour
being changed, which the frontend rules forbid ("tests are not weakened").

### 3.3 The window — `core/sessions/window.ts` (new)

```ts
export type Window = 'today' | 'week' | 'month' | 'all'
export const WINDOWS: readonly Window[]                  // control order
export function parseWindow(raw: string | null): Window   // 'all' when absent/broken
export function createWindow(storage: KeyValuePort): WritableStore<Window>
export function withinWindow(w: Window, now: number, s: SessionInfo): boolean
```

`withinWindow` is pure and takes `now`, so it is tested without freezing the
clock. Persistence is a `KeyValuePort` write, modelled on `createRowFields`
(`core/sessions/rowFields.ts`) — that also satisfies the "no polling" rule, since
nothing re-reads on a timer.

Filtering (requirement 9) is one pure function in `list.ts` that takes the window
and the needs-you set:

```ts
export function visible(g: SessionGroups, w: Window, now: number, needsYou: Set<string>): SessionGroups
```

- `active` is filtered **only** for sessions with no tab and not in `needsYou`.
  A tabbed or needs-you session is always visible.
- `backlog` is **never** filtered.
- `done` and `canceled` are filtered.
- `needsYou` is a separate group used for ordering only, not a section.

`all` is the identity, and is the default, so requirement 9's "nothing changes for
anyone who does not touch it" holds by construction rather than by a special case.

### 3.4 Wire — `core/wire/session.ts`

`SessionInfo` gains `sessionStatus: SessionStatus`, decoded with a default of
`'active'`; `Lists` gains `statusSections`, decoded with a default of `[]`. Both
defaults mean an older server renders rather than failing to decode — the
existing decoder style (`archivedSessions` is already required, so `tabSessions`'
optional-with-default idiom is the one to copy).

`findSession` must also search `statusSections`, or selecting a Backlog session
loses its title, agent, model and token count — a real regression the abandoned
#379's plan called out explicitly. It gets a test.

---

## 4. Frontend — UI

### 4.1 `ui/kit/StatusMenu.tsx` (new)

A menu, not a native `<select>`: the trigger must be a small icon that appears on
hover, and a native select cannot be styled to do that or to sit at the row's
right edge without shifting the row.

- Trigger: always `display: flex` (never `display: none`, which would remove it
  from the tab order), `opacity: 0` at rest, `1` on row `:hover`, on
  `:focus-within`, and on its own `:focus-visible`. That is the "appears on hover"
  requirement, while keeping it reachable by keyboard — the alternative,
  hover-only, strands keyboard users.
- `aria-haspopup="menu"`, `aria-expanded`, `role="menu"` / `role="menuitemradio"`,
  `aria-checked` on the current one. Since the current status is filtered out,
  no item is checked; the trigger's accessible name carries the current status
  instead.
- Escape closes without acting; a `mousedown` outside closes without acting;
  focus returns to the trigger on close.
- Rendered in a portal with `position: fixed`, because the rail scrolls and a
  menu inside `overflow-y: auto` would be clipped.

Styles go in `src/styles/app.css` (`src/styles/seal.css` is not edited).

### 4.2 Rows — `ui/shell/SessionRail.tsx`

`SessionRow` gains the menu at its right edge. There is no ✕ in this file today;
the ✕ the operator remembers is the previous app's. The `Group` component takes
a `status` so rows know their own status.

**The row must be restructured, not merely extended.** Today the whole row *is*
an anchor (`AppLink` renders an `<a>`). A `<button>` inside an `<a>` is invalid
HTML and gives nested interactive content that screen readers and click
handling both get wrong. So the row becomes:

```
<div class="srow-wrap">              ← position: relative; carries :hover / :focus-within
  <AppLink class="srow">…</AppLink>  ← unchanged, still fills the row
  <StatusMenu class="srow-status" /> ← absolute at the right edge; SIBLING of the anchor
</div>
```

The anchor keeps its `srow` class and its whole-row click area, so navigating to
a session is unchanged; the menu is positioned over the row's right edge.
`:hover` and `:focus-within` move to the wrapper, which is what lets the trigger
fade in on hover *and* stay reachable by keyboard.

Sections, in order: **Active**, **Harnesses** (unchanged), **Backlog**,
**Done**, **Canceled** — each of the last three a collapsible header showing name
and count, collapsed by default, reusing the `rail-group` button idiom the
Harnesses group already uses. Only one may be open at a time (accordion), which
keeps the rail's height bounded.

The Archived section, the `archivedOpen` state and the `archived`/`idle` groups
are deleted. `none` (the empty-state test) drops the deleted groups and adds the
new ones.

### 4.3 The window control

At the rail foot, beside `RowFieldsChooser`, a `Show history` segmented control
(Today / This week / This month / All). Same file, so it sits with the other
foot controls.

### 4.4 Header — `ui/session/PageHead.tsx`

`ArchiveControl` / `archiveProblem` are replaced by a `StatusControl`
`{ status, state, set(s) }`. The `Archive` button, the `stopThenArchive` flow and
the `Archived` pill branch are removed.

**`StopArchiveDialog` is deleted outright.** Read it and the reason is plain: it
exists solely to warn that archiving a working session stops its turn
("Stop before archiving?", "Stop and archive"), and every button in it is about
archiving. A status change stops nothing, so there is nothing left for it to
warn about — offering "Stop this turn" from a status menu would invent a
destructive action the menu has no business performing. `Stop this turn` stays
available on its own as the existing `btn-danger` in `PageHead` for a working
session, which is exactly where it belongs.

### 4.5 Read-only removed — `ui/session/SessionPage.tsx`

`archived`, `isArchived`, `createArchive`, `ArchivedNotice` and the
`readOnly={archived}` / `sendAgain={archived ? null : sendAgain}` /
`cont={archived || ... }` plumbing are all deleted. `ArchivedNotice.tsx` is
deleted. Requirement 7: no page is read-only, no Restore anywhere.

---

## 5. Behavioural edges worth stating

1. **Setting the current status is a no-op.** The UI cannot produce it (filtered
   out of the menu), but the endpoint accepts it and writes the same bytes.
2. **Two browsers, one session.** Status lives on disk, so the second browser
   learns of a change on the next `lists` broadcast. No new event type.
3. **A status change during a turn.** Allowed, does not stop the turn. The
   section the row is in may change mid-turn; that is intended.
4. **Optimistic move.** The row moves immediately; a failed write rolls it back
   and shows the error via the existing `ArchiveState`-style problem line, now
   `StatusState`. At no point is a session in two sections or none — the rollback
   restores the previous grouping wholesale rather than patching it.
5. **Harness rows** keep their current controls and carry no status menu
   (requirement: no status on harness or shell rows).
6. **`/bg` sessions** never appear in the rail, so their status is
   unobservable in this surface; send still sets `active` harmlessly.

---

## 6. Testing

**Backend.** `test/Seal/Session/StatusSpec.hs` (new): QuickCheck wire round-trip
over the bounded enum; exact-lowercase rejection (`"Backlog"`, `"backlog "`,
`""`, `"icebox"`); `settableStatuses` covers every constructor exactly once in
declared order; `statusChoices`-equivalent membership. `StoreSpec.hs` (extend):
every read-total row of §1.4, the marker-removal invariant of §2.2 step 4, 0600 /
0700 modes proven by overwriting a pre-existing 0644 inode, and
"no `session.json` → no directory and no file". `PartitionSpec.hs`: mutual
exclusion + completeness properties, tab-wins, group order, empty groups omitted.
`ApiSpec.hs`: each word round-trips; `active`/unknown/missing/wrong-type → 400;
unknown session → 404; traversal → 400 with nothing written; mid-turn set
succeeds and the turn still completes (using the existing `BlockingProvider`
idiom so the race is deterministic); `GET /api/lists` carries `statusSections` and
per-session `sessionStatus`; a legacy marker session lands in `done`.
`SendSpec.hs`: a send to a parked session promotes it to `active` **synchronously**
— asserted with `BlockingProvider` holding the turn open, because with the
instantly-returning fixture provider a turn-end implementation wins the race and
the test passes vacuously.

**Frontend.** Pure-function tests for `statusChoices`, `parseWindow`,
`withinWindow`, `visible` (including "backlog never thins", "tabbed and needs-you
always visible", "`all` is the identity") and grouping. Component tests for
`StatusMenu` (keyboard open/arrows/select/Escape, outside-click, focus return,
trigger in the tab order and not `display: none`, no item for the current status)
and the rail (5 sections, no Idle, no Archived, collapsed by default, accordion,
every session row has a menu, no session id rendered twice, harness rows have
none). `findSession` over `statusSections`. `SessionPage`: no read-only state and
no Restore. `PageHead`: status control, no Archive button.

**E2E.** One Playwright journey: park a session from Active → it leaves Active
and appears under Backlog; widen the window and it stays; promote it back to
Active; reload and the status holds. Reuse `e2e/fixtures.ts`.

**Coverage gate.** `.coverage-thresholds.json` and the frontend threshold must
both still pass; new pure modules are fully unit-tested so the average does not
fall.

---

## 7. Risks

| Risk | Mitigation |
|---|---|
| A session vanishes from the rail | Mutual exclusion + completeness are QuickCheck properties, not examples; `all` is the default window; backlog is never filtered; tabbed/needs-you rows are never filtered. |
| Keyboard user cannot change status | Trigger is `opacity:0`-at-rest but present in the tab order; asserted in a test, before any ✕-removal reasoning. |
| Status write races the turn engine | Separate file, single writer. |
| Legacy archived session reappears as active | `done` fallback, with a test. |
| Previous app breaks | Its routes and `archivedSessions` field are left intact and untouched; a test asserts the old fields still decode. |
| Silent 404 from a missed dispatch arm | The route table is edited in five places by name in §2.5; `ApiRouteSpec`'s `expectedRouteCount` catches the count, `ApiSpec` catches the behaviour. |
| `cabal` / `test/Main.hs` merge hotspots | Keep edits minimal; rebase before the PR. |
