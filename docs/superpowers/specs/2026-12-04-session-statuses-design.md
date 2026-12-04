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
3. Any other status → write via a new `writeFileAtomic0600` (0600 file, 0700
   dir, unique temp, `chmod`, `rename`).
4. A non-`Active` write also removes any legacy marker. Otherwise a legacy
   marker would resurface as `done` after a later Active write removed the
   status file. This is the invariant #379 got right and is worth keeping.

**`writeFileAtomic0600` is a new function; `session.json`'s writer is not
touched.** `writeMetaFileAtomic` is typed `FilePath -> SessionMeta -> IO ()` and
`A.encode`s its argument, so it cannot be "factored out" without editing the
writer of the one file this design exists to stay away from.
`Seal.Util.AtomicJson` additionally documents consolidation as **deliberately
declined** (its `saveJsonAtomic` uses a fixed `.tmp` plus a module MVar;
`writeMetaFileAtomic` uses a unique temp file and no lock). The status file takes
the *unique temp* strategy, since concurrent handlers write it, and gets its own
small helper rather than reopening that decision.

`writeMetaFileAtomic` also runs `setFileMode dir 0o700` on **every** write, so an
operator-widened session directory is narrowed on each save. The status writer
does the same for consistency; the consequence is that a status change narrows
the session directory, which is already true of every turn.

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
`backlog`, `done`, `canceled`, empty groups omitted, in `settableStatuses` order.

**`archivedSessions` is populated from status `done`, not emptied.** Emptying it
would leave the field decoding but always empty, silently blanking the previous
app's Archived section — a change to an app the requirements say is not touched.
Populating it from `done` keeps that app showing something true, and it is also
what makes a legacy-archived session reachable in both apps.

**The partition input is `listSessions <> listArchivedSessions`.** Load-bearing
and easy to miss: `listSessions` skips any session carrying an `archived` marker
(`Store.hs:177`), and `listArchivedSessions` returns only those (`Store.hs:199`).
Feeding the partition only `listSessions` — which the old two-argument signature
made natural — would drop every pre-change archived session, violating "sessions
archived before this change remain reachable". The concatenation is written in
the code, not inferred.

**`sessionInfoJson` gains a `SessionStatus` parameter.** It is currently pure,
`Maybe MachineName -> Maybe Text -> SessionEntryFacts -> SessionMeta -> Value`
(`SessionJson.hs:89`), and a pure function cannot read a status file. It takes
the already-read status (see §2.4) rather than `SealPaths`, so it stays pure.
Call sites: `ListsSnapshot.hs:61-63`, `API.hs:445,453`, and the five fixtures in
`MachineDisplaySpec.hs`.

### 2.4 Partition — `Seal.Tabs.Partition`

Signature changes from `(TabList, [SessionMeta], [SessionMeta])` to
`(TabList, [(SessionStatus, SessionMeta)])`.

**Status wins; the tab is only a badge.** This reverses today's precedence, and
it is the single most important rule in the change:

- `psTabSessions` — has a `BoundSession` tab **and** status `active`. Wire key
  `tabSessions`; feeds the Active section.
- `psActiveSessions` — status `active` (tab or not, minus `/bg`), so a tab-less
  active session still lists. Wire key `recentSessions`, so the previous app is
  unaffected.
- `psByStatus` — status `backlog`/`done`/`canceled`, **with or without a tab**,
  in `settableStatuses` order, empty groups omitted. Wire key `statusSections`.

The alternative — "tab wins", which is what `partitionSessions` does today via
archive-wins — sends a parked-but-tabbed session into `tabSessions`, where the
Active group (status `active` only) will not take it, and `statusSections`
(which would hold only tab-less parked sessions) cannot either. The session is
then in **zero** sections. That is not an edge case: every send auto-tabs
(`Send.hs:852,861,916`) and §2.5 deliberately does not touch tabs, so "Done with
a tab" is the ordinary path — which is exactly why today's code needs the
archive-wins rule, and why removing it without a replacement would have hidden
every session the operator marked Done.

`/bg` sessions (`smChannel == "bg"`) are excluded from all three buckets. They
are real sessions on disk but must never surface in the rail (requirement 8).
No such filter exists today — they currently land in Idle — so this is added
here rather than assumed.

Mutual exclusion and completeness are QuickCheck properties; §6.1 says why they
have to be written from scratch.

### 2.5 Route — `PUT /api/sessions/:id/status`

Body `{"status": "backlog"|"done"|"canceled"|"active"}`; answer
`200 {"ok":true,"sessionStatus":"backlog"}`, `400` for an unknown word or a
missing/wrong-typed field, `404` for an unknown session.

**Five** edits, all required — the runtime does **not** use the typed route
table, so missing the fourth is a silent 404:

1. `src-gateway-types/.../Route.hs` — GADT constructor
2. `src-gateway-types/.../Route.hs` — `routeMeta` arm
3. `src-gateway-types/.../Route.hs` — `allRoutes` entry
4. `src/Seal/Gateway/API.hs` — `dispatchApi` arm
5. `src/Seal/Gateway/OpenApi.hs` — mirror arm

`test/Seal/Gateway/ApiRouteSpec.hs` asserts the route count, currently **93**;
this change makes it 94. `OpenApiSpec` only asserts the route list is non-empty,
so a missed `OpenApi.hs` arm passes every count-based test — it gains an
assertion that `/api/sessions/{id}/status` is present in `paths`.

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

**The write goes in `startPlainTurnWith`**, not in the `Plain` branch of
`handleSendTurnWithAttachments`. That branch is only one of three ways a real
message reaches the turn:

| Path | Goes through `Plain`? | Why it matters |
|---|---|---|
| Plain text | yes | |
| Plain text with attachments | **no** — returns via `startPlainTurnWith` at ~`:811`, before the `Plain` branch | A message with a file attached would never promote |
| An answer to a pending question | **no** — `SendAnswer`, starts no turn | An answer is a message the person sent |

`startPlainTurn`/`startPlainTurnWith` is the single funnel covering both plain
variants, so the write goes there, immediately before the `forkIOLogged`:

```haskell
when (shouldAutoTab meta) $ do        -- false for /bg: no write, no broadcast
  st <- readSessionStatus paths sid'
  when (st /= StActive) $ do          -- already active: no write, no broadcast
    void (updateSessionStatus paths sid' StActive)
    triggerBroadcast deps
```

`shouldAutoTab` is reused as the `/bg` test rather than adding a second
`smChannel == "bg"` check, so "headless" keeps one definition. The already-active
short-circuit matters because `startPlainTurnWith` runs on **every** plain send;
without it every message in every session rewrites a file and fires a broadcast.

**The answer path is promoted too, and separately.** Answering a pending question
runs `SendAnswer` and starts no turn, so it never reaches `startPlainTurnWith`.
It is still a message the person sent, so the same write goes in that branch.
Stated because it is easy to omit and impossible to notice.

**`ensureTabForStatus` is dropped.** An earlier draft redefined
`ensureTabUnlessArchived` across five auto-tab sites, including the two unguarded
handoff closures in `TurnEngine` and the `ahdEnsureTab` dependency in
`Ops/Agent`. That work is **justified by no Done-when item** and is removed:

* With the §2.4 partition fix, a tabbed Backlog session renders *in Backlog*, so
  suppressing its tab buys nothing a user can see.
* Requirement 8 already promotes on send, so on the send path the guard would be
  dead code — the status is `active` by the time a turn ends.
* It would newly make a cron- or channel-driven turn on a parked session run
  invisibly and never reach the rail. Nobody asked for that.

Leaving the auto-tab paths untouched keeps `TurnEngine` and `Ops/Agent` out of
this change entirely.

---

## 3. Frontend — core

### 3.1 `core/sessions/parking.ts` (new) — **not** `status.ts`

**`core/sessions/status.ts` already exists and owns that name.** It exports
`type SessionStatus = { state: SessionState; waiting: number; since: string | null }`
— what a session is *doing* (idle/working/stopping/failed) — plus
`createSessionStatus` and `stopTurn`, and is imported by `SessionPage.tsx`,
`PageHead.tsx`, `StatusBar.tsx`, `sending.ts`, `list.ts` and four specs. A second
`SessionStatus` export there is a compile error; even renamed in place, two
unrelated meanings of "status" would sit side by side on one page — a "Working"
pill next to a control reading "Active". That is exactly the collision §2.3
avoids on the wire (`sessionStatus` vs `tabs[].status`); the frontend must avoid
it too.

So the new vocabulary lives in `core/sessions/parking.ts`, and its name is never
bare: **`ParkingStatus`** in TypeScript, `SessionStatus` in Haskell (where no
collision exists). The `PageHead` prop is `parking`, so its two props cannot be
confused.

```ts
export type ParkingStatus = 'active' | 'backlog' | 'done' | 'canceled'
export const PARKING: readonly ParkingStatus[]            // menu and section order
export const PARKING_LABELS: Record<ParkingStatus, string>
export function parkingChoices(current: ParkingStatus): ParkingStatus[]   // all but current
export function createParking(put: (s: ParkingStatus) => Promise<Result<unknown>>): Store<ParkingState>
```

`parkingChoices` is where requirement 3 ("a row never offers the status it is
already in") and requirement 5 live, and it is why `settableStatuses` on the
Haskell side includes `active`: the vocabulary is complete, the filter is one
pure function, and it is directly testable without a DOM.

`createParking` follows the shape of today's `createArchive`: optimistic, with
`pending`/`done`/`refused`/`failed`/`unknown` phases and a `listed()` handshake
that drops the override once the server's list agrees. `core/sessions/archive.ts`
is deleted.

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

**Keyboard navigation is rewritten with the groups.** `listOrder`
(`navigation.ts:14`) is `[...g.active, ...g.idle].map((s) => s.id)`. Deleting
`idle` silently truncates Alt-↓/↑ to the Active group only, and
`navigation.test.ts` asserts the old order at `:33-35`, `:41` and `:61`. It
becomes Active followed by the parked groups that are currently **visible**
(after the window filter) and **expanded**, so the keyboard reaches exactly what
the rail shows. Collapsed sections are not traversed — that is what collapsed
means — a deliberate change from today's walking into Archived, and it gets a
named test.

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
export function createWindow(storage: SharedKeyValuePort): WritableStore<Window>
export function withinWindow(w: Window, now: number, lastActive: string): boolean
export function windowStart(w: Window, now: number): number | null   // null for 'all'
```

**Which timestamp, pinned.** The filter reads **`lastActive`** and nothing else.
It is the only field meaning "when something last happened here", it is what the
rail already sorts by, and it is what the age pill already shows — so the window
and the visible ordering agree. `lastEntryAt` is null for a session with no
entries; `createdAt` never moves; either would contradict the label a person
reads.

A consequence, stated because it is real rather than a bug: finish a session
today that you last touched last month, and it drops out at `This week`. The
requirements put status timestamps out of scope, so stamping the status file's
mtime is not available. This is the crude stopgap's honest cost.

**Boundaries are local.** "Today" starts at local midnight; "This week" at the
most recent local Monday 00:00; "This month" at local midnight on the 1st.
`lastActive` is ISO-8601 and `Date.parse` yields an instant; the boundary is
computed with local `Date` fields, so a person at UTC−4 gets their own midnight.
`windowStart` returns `null` for `all`, which is the identity.

`withinWindow` and `windowStart` are pure and take `now`, so both are tested
without freezing the clock. Persistence is a **`SharedKeyValuePort`** write under
`sharedStore`: the requirement is "remembered per browser", and `sharedStore` is
the per-browser store that survives a restart, whereas `tabStore` is per tab.
`createRowFields` is the model, and its caller already passes `ports.sharedStore`
(`SessionRail.tsx:173`).

Filtering (requirement 9) is one pure function in `list.ts`:

```ts
export function visible(g: SessionGroups, w: Window, now: number, keep: Set<string>): SessionGroups
```

`keep` holds the ids shown whatever the window: **tabbed**, plus **waiting for
you**. The rule is identical in every group, and that uniformity is the point —
an earlier draft exempted them from `active` only, which contradicted "a session
with an open tab or waiting for you stays visible at every setting" for `done`
and `canceled`, and would have failed its own test.

- `active`, `done`, `canceled` — filtered by `withinWindow`, except ids in `keep`.
- `backlog` — **never** filtered, `keep` or not. Not decaying is what Backlog is
  for.
- `needsYou` is an ordering aid, not a section.

A tabbed Done session therefore stays listed under Done at every setting, which
is coherent: its tab badge says it is still open, its section says where it is
parked.

`all` is the identity and is the default, so requirement 9's "nothing changes for
anyone who does not touch it" holds by construction rather than by a special case.

### 3.4 Wire — `core/wire/session.ts`

`SessionInfo` gains `sessionStatus: ParkingStatus`, decoded with a default of
`'active'`; `Lists` gains `statusSections`, decoded with a default of `[]`. Both
defaults mean an older server renders rather than failing to decode — the
existing decoder style (`archivedSessions` is already required, so `tabSessions`'
optional-with-default idiom is the one to copy).

`findSession` must also search `statusSections`, or selecting a Backlog session
loses its title, agent, model and token count — a real regression the abandoned
#379's plan called out explicitly. It gets a test.

---

## 4. Frontend — UI

### 4.1 `ui/kit/ParkingMenu.tsx` (new)

A menu, not a native `<select>`: the trigger must be a small icon that appears on
hover, and a native select cannot be styled to do that or to sit at the row's
right edge without shifting the row.

- Trigger: always `display: flex` (never `display: none`, which would remove it
  from the tab order), `opacity: 0` at rest, `1` on row `:hover`, on
  `:focus-within`, and on its own `:focus-visible`. That is the "appears on hover"
  requirement, while keeping it reachable by keyboard — the alternative,
  hover-only, strands keyboard users.
- `aria-haspopup="menu"`, `aria-expanded`, `role="menu"` with `role="menuitem"` on
  each item. **Not `menuitemradio`**: the current status is filtered out of the
  menu (requirement 3), so a radio group would have no selected radio, which is
  invalid. This is a command menu, and the trigger's accessible name carries the
  current status.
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
  <ParkingMenu class="srow-parking" /> ← absolute at the right edge; SIBLING of the anchor
</div>
```

The anchor keeps its `srow` class and its whole-row click area, so navigating to
a session is unchanged; the menu is positioned over the row's right edge.
`:hover` and `:focus-within` move to the wrapper, which is what lets the trigger
fade in on hover *and* stay reachable by keyboard.

Sections, in order: **Active**, **Backlog**, **Done**, **Canceled** — each of the
last three a collapsible header showing name and count, collapsed by default,
reusing the `rail-group` button idiom the Harnesses group uses today. Only one
may be open at a time (accordion), which keeps the rail's height bounded.

**The accordion is a stated choice, not an inherited accident.** Today's rail has
one `archivedOpen` boolean, so one-at-a-time is what it happens to do; the
requirements say only "collapsed by default". It is kept because four
independently expanded sections in a narrow rail can push Active off screen — but
it is a product decision, recorded as one rather than presented as a constraint.

The Archived section, the `archivedOpen` state and the `archived`/`idle` groups
are deleted. `none` (the empty-state test) drops the deleted groups and adds the
new ones.

### 4.3 The window control

At the rail foot, beside `RowFieldsChooser`, a `Show history` segmented control
(Today / This week / This month / All). Same file, so it sits with the other
foot controls.

### 4.4 Header — `ui/session/PageHead.tsx`

`ArchiveControl` / `archiveProblem` are replaced by a `ParkingControl`
`{ parking, state, set(next) }` — the prop is `parking`, never `status`, because
`PageHead` already has a `status` prop of type `SessionStatus` meaning what the
session is *doing* (§3.1). The `Archive` button, the `stopThenArchive` flow and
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

**`Composer`'s `readOnly` prop is deleted too**, along with the two strings it
guards — "Archived sessions are read-only. Restore it to send." and "Restore this
session to write a message" (`Composer.tsx:18,81,100`). Removing the call site but
leaving the prop would leave dead UI copy saying "Restore", which requirement 7
forbids in the visible product.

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
   `ParkingState`. At no point is a session in two sections or none — the rollback
   restores the previous grouping wholesale rather than patching it.
5. **Harness and raw-shell rows are not listed at all** (§3.2 removes the
   group), so they carry no status menu by construction.
6. **`/bg` sessions are filtered out of the rail** by `smChannel == "bg"` in the
   partition (§2.4). This is new behaviour — they currently appear in Idle — and
   it is what makes requirement 8's second clause true rather than assumed.

### 5.1 Open questions for the operator (NEW REQUIREMENTS)

The reviewers raised behaviour questions the frozen requirements do not answer.
Each is recorded with the decision this design takes. Per the triage rule these
are **not** blockers; they need human sign-off, and the default is to decline
the change and keep the design as written.

| # | Question | Decision taken here |
|---|---|---|
| 1 | Should marking a session Done also close its tab? (`/archived` does today.) | **No.** §2.5 keeps the tab. A Done row shows its tab badge; the tab set is not silently mutated by a status write. If the operator wants Done to close tabs, that is a one-line addition in the handler. |
| 2 | The window filters by `lastActive`, so a session finished today but last touched last month disappears at `This week`. Acceptable? | **Yes, accepted and documented** (§3.3). The alternative is stamping the status file's mtime, which is the status-timestamp feature the requirements put out of scope. |
| 3 | The trigger is invisible until hover. On a touch device there is no visible affordance. | **Out of scope**, consistent with requirement 3's wording ("hover and keyboard focus"). The rail is a desktop surface today. |
| 4 | Should a Backlog session still receive automatic turns (cron, chat channel), and would it then be invisible? | **Automatic turns are unchanged** and the session renders in Backlog with its tab badge (§2.4). No invisibility, because status wins over the tab. |

---

## 6. Testing

### 6.1 The QuickCheck claim was wrong; this is what replaces it

An earlier draft said the partition properties were "as in the existing spec".
They are not. `test/Seal/Tabs/PartitionSpec.hs` imports no `Test.QuickCheck` and
contains examples only, and `test/Seal/TestHelpers/Arbitrary.hs` has no
`SessionMeta`, `TabList`, `SessionId` or `TabRef` instance. **There is no
precedent to copy**: the generators are new work, and they must be bounded.

- `genSessionStatus` over the four constructors.
- `genSessionMeta`: a `SessionId` from a small fixed pool, so collisions are
  reachable; `smLastActive` from a bounded list of instants; `smChannel` from
  `["cli", "web", "bg"]` — `bg` matters because it is filtered.
- `genTabList`: 0–4 tabs over the same id pool, mixing `BoundSession` and
  `BoundHarness`.

**Non-vacuity is asserted, not assumed.** A property over an empty session list
holds trivially and would pass forever while the rail rendered nothing, so every
property carries a companion example with at least one session. The
mutual-exclusion property additionally asserts that its own generated case
includes a **tabbed-and-parked** session — the case the earlier draft got wrong —
and fails loudly if the generator stops producing one.

The properties: no session in two buckets; the union is exactly the input minus
`/bg`; `psByStatus` follows `settableStatuses` order and omits empty groups.

### 6.2 Backend

`test/Seal/Session/StatusSpec.hs` (new): wire round-trip over the bounded enum;
exact-lowercase rejection (`"Backlog"`, `"backlog "`, `"done "`, `"icebox"`,
`""`); `settableStatuses` covers every constructor exactly once, in declared
order.

`StoreSpec.hs` (extend): every read-total row of §1.4; the marker-removal
invariant of §2.2 step 4; 0600/0700 modes proven by overwriting a pre-existing
0644 inode (the existing idiom at `StoreSpec.hs:49`); and "no `session.json` → no
directory, no file". That last test **must not call `seedSession`**, or it
asserts against a directory that already exists and passes vacuously.

`PartitionSpec.hs`: §6.1's properties plus the examples a property cannot state —
a `done` session **with** a tab lands in `psByStatus`; a `/bg` session lands in no
bucket; the input is `listSessions <> listArchivedSessions`, so a legacy-marker
session is present.

`ApiSpec.hs`: each word round-trips; `active`/unknown/missing/wrong-type → 400;
unknown session → 404; traversal → 400 **and nothing written anywhere**; mid-turn
set succeeds and the turn still completes; `GET /api/lists` carries
`statusSections` and per-session `sessionStatus`; a legacy-marker session appears
under `done`; `archivedSessions` still carries the `done` group so the previous
app keeps rendering.

The mid-turn case **cannot** use `SendSpec`'s `BlockingProvider`: it is defined at
`SendSpec.hs:212-215` and that module exports only `(spec, turnFailureSpec)`. It
moves to `test/Seal/TestHelpers/` and both specs import it.

`OpenApiSpec.hs`: `/api/sessions/{id}/status` is present in `paths`. Without it, a
missed `OpenApi.hs` arm passes every count-based test.

`SendSpec.hs`: a send to a parked session promotes it to `active` before the turn
ends — asserted while `BlockingProvider`'s MVar is still empty, because
`handleSend` returns before the forked turn runs and asserting straight after it
races the fork rather than the turn end. The test polls with a bounded `waitFor`
while blocked, then releases the MVar and waits for idle. `rpGate`'s
`RecordingProvider`, which gates only the first call and records requests, is the
better instrument where it fits.

### 6.3 Frontend

Pure functions: `parkingChoices`, `parseWindow`, `windowStart` (local midnight,
Monday-start week, month start), `withinWindow`, `visible` — including "backlog
never thins", "a tabbed or needs-you `done` stays visible", "`all` is the
identity" — plus the new grouping and the new `listOrder`.

Components: `ParkingMenu` (keyboard open/arrows/select/Escape, outside-click,
focus returns to the trigger, no item for the current status, trigger reachable by
keyboard and never `display: none`); the rail (four sections, no Idle, no
Archived, no Harnesses, collapsed by default, one open at a time, every session
row has a menu, **no session id rendered twice**, no harness rows); `SessionPage`
(no read-only state, no Restore); `PageHead` (parking control, no Archive button).
`findSession` over `statusSections`.

`list.test.ts` and `navigation.test.ts` are **rewritten**, not trimmed (§3.2).

**What `make check` does not run.** `make check` is build + test + lint +
`frontend-test`, and `frontend-test` runs `--project core --project ui --project
old`. It does **not** run `--project browser` (that is `npm run test:browser`,
CI-only) and does not enforce coverage (that is `make coverage`). Hover-dependent
and portal/layout assertions are therefore browser-project tests, marked
**CI-only**, and the coverage claim is tied to `make coverage`, not `make check`.

### 6.4 E2E

One Playwright journey: park a session from Active → it leaves Active and appears
under Backlog; **narrow the window to `Today` and it still shows** (the earlier
draft said "widen", which was vacuous: Backlog is never filtered, so it shows at
every setting); promote it back to Active; reload and the status holds.

### 6.5 The regression test the reviewers asked for

Mark a **tabbed** Active session Done and assert it appears under Done — not
nowhere. That single assertion catches the showstopper, and it belongs in both
`PartitionSpec` (backend) and `SessionRail.test.tsx` (frontend).

---

## 7. Risks

| Risk | Mitigation |
|---|---|
| A session vanishes from the rail | Status wins over the tab (§2.4), so a parked-but-tabbed session is always in its section; exclusion and completeness are properties with a non-vacuity companion; `all` is the default window; backlog is never filtered; tabbed/needs-you rows are never filtered. |
| Marking a session Done hides it | §6.5, asserted in both specs. |
| Keyboard user cannot change status | Trigger is `opacity:0` at rest but in the tab order; asserted before any removal reasoning. |
| Keyboard navigation silently truncated | `listOrder` is rewritten with the groups and gets a named test (§3.2). |
| Status write races the turn engine | Separate file, single writer; `session.json`'s writer is untouched (§2.2). |
| Legacy archived session unreachable | `done` fallback; the partition input includes `listArchivedSessions`; both tested. |
| Previous app breaks | Its routes stay; `archivedSessions` is populated from `done`; a test asserts the old shapes still decode. |
| Silent 404 from a missed dispatch arm | Five named edits (§2.5); `expectedRouteCount` 93 → 94; `OpenApiSpec` asserts the path. |
| `/bg` sessions newly surfacing in Active | Filtered in the partition (§2.4); tested. |
| `cabal` / `test/Main.hs` merge hotspots | Keep edits minimal; rebase before the PR. |
