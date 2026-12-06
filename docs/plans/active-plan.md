# Active Plan
<!-- approved: 2026-12-04 -->
<!-- gate-iterations: 1 -->
<!-- user-approved: true -->
<!-- status: in-progress -->

# Session statuses in the left session bar — Implementation Plan

**Date**: 2026-12-04
**Branch**: `session/sidebar-statuses`
**Requirements**: [`2026-12-04-session-statuses-requirements.md`](../requirements/2026-12-04-session-statuses-requirements.md)
(frozen; amendments A1–A5)
**Design**: [`2026-12-04-session-statuses-design.md`](../specs/2026-12-04-session-statuses-design.md)
(Design Review Gate closed 2026-12-04: PM and Security APPROVED; Architect 4,
Designer 3, CTO 1 blockers — all fixed)

**Invariant for every commit**: no session is unreachable from the rail, and no
session tab is unclosable. §6.6 of the design is the authority on how each unit
preserves it.

---

## Pre-flight (before WU1)

1. **Branch.** Already `session/sidebar-statuses`, cut from `main`. Draft PR #393
   is open; #379 is closed as superseded.
2. **Baseline green.** `make check` on the current branch tip. If it is red
   before WU1, stop — that is a pre-existing defect, not this work.
3. **`expectedRouteCount` is 93** (`test/Seal/Gateway/ApiRouteSpec.hs:17`). WU2
   makes it 94.
4. **Cabal wiring, three places, every new Haskell module** — the repo's declared
   merge hotspots, so keep edits minimal and rebase before the PR:
   - `seal-harness.cabal` library `exposed-modules:` (alphabetical, near
     `Seal.Session.Meta` at `:222`)
   - `seal-harness.cabal` test-suite `other-modules:` (near `Seal.Session.MetaSpec`
     at `:692`)
   - `test/Main.hs` — `import qualified …` (near `:50`) and the entry in `spec`
     (near `:322`)

**Baseline facts the plan relies on (verified against `186625d`):**

- `Partition.hs:44-52` (the body; `:31-41` is the haddock) takes archived sessions
  from a **separate input list**;
  that is why "the archive flag wins" today, and why `archivedSessions` must not
  become status-derived.
- `OpenApi.hs` renders every session route through `capture oaSessionId`, which
  emits the literal placeholder `capture0` — not `{id}`. `OpenApiSpec.hs:23-24`
  already pins `"/api/sessions/{capture0}/send"`.
- `Core.hs:57-68` (`src-gateway-types/…`) admits only `[A-Za-z0-9_-]` with a
  non-`.` head, so `..` is unrepresentable in a `SessionId`.
- `store.hs` writers: `writeMetaFileAtomic` is `FilePath -> SessionMeta -> IO ()`
  and `A.encode`s; it is **not** touched.
- `Send.hs` `startPlainTurnWith` is the funnel for plain and plain+attachments;
  the `SendAnswer` branch starts no turn.
- `ports.sharedStore` is passed at `SessionRail.tsx:174` (not `:173`).
- `frontend/src/core/sessions/status.ts` **already exists** and owns
  `SessionStatus` (the run state). The new vocabulary is `parking.ts` /
  `ParkingStatus`.
- `.seal` is on an inner div (`AppShell.tsx:24`); every token is
  `.seal-light`/`.seal-dark`-scoped.
- `collectBodyLimited` already exists and is imported by `API.hs`.
- `make check` does **not** run `--project browser` and does not enforce coverage
  (`make coverage` does, and blocks PR creation).

---

## WU1 — Status vocabulary and storage

**RED.** `test/Seal/Session/StatusSpec.hs` (new) and `StoreSpec.hs` (extend):

- Round-trip: `parseSessionStatus (sessionStatusWire s) == Just s` over a bounded
  generator of the four constructors.
- Exact-lowercase rejection: `"Backlog"`, `"BACKLOG"`, `" backlog"`, `"icebox"`,
  `""` → `Nothing`. (Note `"backlog "` is **valid** — see the stripEnd row.)
- `stripEnd` tolerance: `"backlog\n"`, `"done\n\n"` parse to their status. This is
  the contract that keeps the feature working; an "assumed" version is silently
  wrong.
- `settableStatuses` covers every constructor exactly once, in declared order,
  and **includes** `StActive`.
- Storage, on a temp `SealPaths`: every row of design §1.4; the writer appends one
  `\n` and the reader reads it back; **marker preservation** (a legacy `archived`
  marker is untouched by any status write); a pre-existing 0644 inode becomes 0600
  (proves `renameFile`); a pre-planted **symlink** at `status` leaves the target
  untouched and `status` a regular file with mode 0600; `session.json` absent →
  `Right False` **and no directory and no file** (the test must not call
  `seedSession`); a write failure → `Left`; and **requirement 10's restart
  clause**: write, discard every in-memory value, read back from disk.

**GREEN.**

- `src/Seal/Session/Status.hs` — `SessionStatus = StActive | StBacklog | StDone |
  StCanceled`, `sessionStatusWire`, `parseSessionStatus`, `settableStatuses`.
  Hand-written codec; `Show` is for debugging. Haddock states the **presentation-only
  invariant**: status must never gate authorization, egress, cost or retention,
  which is why the fail-open read is safe.
- `src/Seal/Config/Paths.hs` — `sessionStatusPath`.
- `src/Seal/Session/Store.hs` — `writeFileAtomic0600` (new, `O_EXCL` temp +
  rename-no-follow, both properties documented), `readSessionStatus` (**no throw
  path**: `ByteString` + lenient decode), `updateSessionStatus :: … -> IO (Either
  Text Bool)` (existence check first; `active` is *written*, not deleted; no branch
  deletes a marker).

**Verify.** `make check`. Nothing reads a status yet.

**Files.** `src/Seal/Session/Status.hs` (new), `test/Seal/Session/StatusSpec.hs`
(new), `src/Seal/Config/Paths.hs`, `src/Seal/Session/Store.hs`,
`test/Seal/Session/StoreSpec.hs`, `seal-harness.cabal`, `test/Main.hs`.

---

## WU2 — The route

**RED.** `ApiRouteSpec.hs`: `expectedRouteCount` → **94**, plus the comment's
source list. `OpenApiSpec.hs`: `/api/sessions/{capture0}/status` in `paths`
(**`capture0`**, and this spec already pins two concrete paths, so this is a
third). `ApiSpec.hs`:

- Each of the four words round-trips; **`active` is valid** (200), and `active`
  on a parked session writes `active`.
- `icebox` / unknown / missing / wrong-type → 400.
- Unknown session → 404; **write failure → 500, not 404**.
- Traversal → 400 with the seal-home tree **snapshotted byte-identical** before
  and after, covering `..%2f..%2f..%2fetc`, `../../etc` (404 at route match —
  asserted separately so the two modes stay distinguishable), `..`, `.`, an
  absolute-looking id, and `%00`.
- **Canary**: a 256-byte `status` value is absent from both the response body and
  the captured log.
- Mid-turn set succeeds and the turn still completes (with a `BlockingProvider`
  moved into `test/Seal/TestHelpers/`, since `SendSpec` exports only
  `(spec, turnFailureSpec)`).

**GREEN.** Five edits, all required (the runtime does not use the typed table):

1. `src-gateway-types/…/Route.hs` — GADT constructor
2. same — `routeMeta` arm
3. same — `allRoutes` entry
4. `src/Seal/Gateway/API.hs` — `dispatchApi` arm: **id validated before the body
   is read**, body via `collectBodyLimited` (~256 B, 413), precedence id → body →
   session, fixed message never echoing the word
5. `src/Seal/Gateway/OpenApi.hs` — mirror arm
6. `test/Seal/TestHelpers/` — the moved `BlockingProvider` + cabal wiring

`PUT /archived` is untouched and keeps writing/deleting the marker.

**Verify.** `make check`. Sidebar untouched: a status can be set, not shown.

**Files.** `Route.hs`, `OpenApi.hs`, `API.hs`, `ApiRouteSpec.hs`, `ApiSpec.hs`,
`OpenApiSpec.hs`, `test/Seal/TestHelpers/*`, `seal-harness.cabal`, `test/Main.hs`.

---

## WU3 — Additive wire

**RED.** `PartitionSpec.hs`: mutual exclusion of the **two** buckets the
partition now returns (`psTabSessions`, `psRecentSessions`) plus `psByStatus`, with
a non-vacuity companion, since a property over an empty list passes forever. Note
that the *legacy* mutual-exclusion property already passes today
(`PartitionSpec.hs:88-98`) — asserting it as new would be a vacuous RED, so it is
kept as a regression guard, not counted as this unit's failing test. The real RED
is the new examples: a `done` + tabbed session is in `tabSessions` **and** its
status group; a `/bg` session is in no status group; and in `ApiSpec`, a
legacy-marker session is in `archivedSessions` **and** its status group.
`ApiSpec.hs`: `GET /api/lists` carries `statusSections` (all four statuses) and
per-session `sessionStatus`; `archivedSessions` is **unchanged by this feature**
(both directions).

**GREEN.**

- `Seal.Tabs.Partition` — `(TabList, [(SessionStatus, SessionMeta)])` yields
  **`psTabSessions` and `psRecentSessions` only**, plus `psByStatus` (a **total
  projection by status over all four statuses**, minus `/bg`, tab or no tab).
  **`psArchivedSessions` comes out of the partition entirely.** It cannot be
  derived there: after mapping to `(status, meta)` a legacy-marker session and a
  status-file-`done` session are both `(StDone, meta)`, and the marker is no longer
  visible to the pure function. Keeping it in the partition would make the plan's
  own RED cases unsatisfiable.
- `ListsSnapshot.hs` — it already holds both `listSessions` and
  `listArchivedSessions`, so it assembles `lswArchivedSessions` **directly from the
  `listArchivedSessions` result** (marker-derived, unchanged), feeds the partition
  `listSessions <> listArchivedSessions` for `statusSections`, and adds
  `lswStatusSections`.
- `src-gateway-types/…/ListsSnapshot.hs` — the wire field.
- `SessionJson.hs` — `sessionInfoJson` / `sessionInfoJsonWithSnippet` gain a
  `SessionStatus` parameter (staying pure). **Six real call sites**, verified by
  grep: `ListsSnapshot.hs:61,62,63` and `API.hs:445,453`; plus the import lines at
  `ListsSnapshot.hs:31` and `API.hs:139`, which are not call sites but must stay
  in step. `MachineDisplaySpec.hs` has 8 `sessionInfoJson` occurrences (fixtures
  and helpers) — update all of them, not "five". Grep `sessionInfoJson` and treat
  every hit as needing a decision.
- Frontend `core/wire/session.ts` — decode `sessionStatus` (default `'active'`) and
  `statusSections` (default `[]`), and **ignore both**. Legacy three fields
  byte-identical, so the previous app is untouched.
- Frontend `core/wire/stream.ts` — **required, and easy to miss**: `decodeLists`
  (`:312-327`) rebuilds the `lists` frame from an explicit key list and
  `ListsFrame` (`:28-38`) has no `statusSections`, so a frame arriving over the WS
  would silently drop it. `createLiveLists` then replaces the whole list state from
  that frame (`liveLists.ts:88`), and a rail grouping from `statusSections` only
  would render **empty** after the first frame. Add the field to `ListsFrame` and to
  `decodeLists`, with a decode test in `core/wire/stream.test.ts`. The same unit
  gains `core/wire/session.test.ts` cases for the **backward-compatibility
  defaults** design §3.4 requires: a payload with no `sessionStatus` decodes as
  `'active'`, and one with no `statusSections` decodes as `[]`, so an older server
  renders rather than failing to decode.

**A test guards the previous app, not just a claim.** "The previous app is
untouched" is currently an assertion in prose; the plan has to *enforce* it. It
cannot be fully enforced — WU3 edits `core/wire/session.ts` and `core/sessions/list.ts`,
files the previous app reads (`SessionPage.tsx:15`, `main.tsx:7`) — so the guard is:
the three legacy wire fields decode to exactly today's shape, and a legacy-marker
session still appears in `archivedSessions`. Assert both in `ApiSpec`, and add a
`core/wire/session.test.ts` case that a payload matching today's server (no
`sessionStatus`, no `statusSections`) still yields the same `tabSessions` /
`recentSessions` / `archivedSessions` arrays. What the plan must *not* claim is that
no shared file changes; it claims instead that no *behaviour* the previous app
relies on changes, and tests it.

**Verify.** `make check`; existing frontend tests pass untouched.

**Files.** `Partition.hs`, `ListsSnapshot.hs` (both), `SessionJson.hs`, `API.hs`,
`core/wire/session.ts`, `PartitionSpec.hs`, `MachineDisplaySpec.hs`, `ApiSpec.hs`.

---

## WU4 — Send promotes to Active

**RED.** `SendSpec.hs`: a send to a parked session promotes it to `active`
**before the turn ends** — asserted while `BlockingProvider`'s MVar is still empty,
then released, because `handleSend` returns before the forked turn runs. A message
**with attachments** promotes. An **answer** to a pending question promotes. A
`/bg` session does not.

**A4 reaches a third entry point the first draft missed.** Amended A4 says *any
message whose text a person sent* promotes — web, chat channel, **or the answer to
a pending question**. The web app answers through `POST
/api/sessions/:id/questions/:qid/answer`, which goes to `handleAnswerDelivery` /
`handleAnswerTextDelivery` (`API.hs:687,692` → `Send.hs:1367,1386`) and **never
reaches `startPlainTurnWith` and never returns `SendAnswer`**. Those are chat-channel
paths only. So the promotion has **three** call sites, not two, and WU4's RED must
cover all three:

| Entry point | Path | Covered by |
|---|---|---|
| Plain text, and plain + attachments | `startPlainTurnWith` | the snippet below |
| Answer on a chat channel | the `SendAnswer` branch of `handleSendTurnWithAttachments` | same write |
| **Answer in the web app** | `handleAnswerDelivery` / `handleAnswerTextDelivery` | **same write, separate call site** |

**RED (in addition to the cases above):** answering a question from the web
endpoint on a parked session promotes it to `active`.

**GREEN.** `Send.hs` — in `startPlainTurnWith`, before `forkIOLogged`:
`when (shouldAutoTab meta)` (the `/bg` test, reused rather than duplicated), read
first and skip when already `active` so an ordinary send writes nothing and fires
no broadcast; on `Left` log at `WarningS` and carry on, so a status failure never
rejects a message the person already sent. The `SendAnswer` branch gets the same
write, because it starts no turn.

**Verify.** `make check`. Nothing groups by status yet, so no row moves.

**Files.** `src/Seal/Gateway/Send.hs`, `test/Seal/Gateway/SendSpec.hs`.

---

## WU5 — The grouping switch *(one commit — compile-coupled)*

**RED.** `core/sessions/parking.test.ts` (new), `core/sessions/list.test.ts`,
`core/sessions/navigation.test.ts`, `ui/shell/SessionRail.test.tsx`:

- **Requirement 4**: choosing a status moves the row at once (first assertion in
  `parking.test.ts`); a second row changes while the first is pending; a refusal
  rolls back **only that row** and shows copy in the rail's `role="status"` line;
  `listed()` drops the override.
- **Requirement 5** (the one that was missing): `parkingChoices('active')` is
  exactly `['backlog','done','canceled']` **and** `parkingChoices('done')` is
  `['active','backlog','canceled']`. The second half is the load-bearing one: an
  implementation that never offers `active` on a parked row — precisely #379's
  model, which the design rejects — passes every other test in this plan. Asserted
  as a pure function case, not only through the rendered menu.
- **Requirement 2**: a status-`active` session **with no tab** appears under Active.
- A **harness-held** session leaves the status grouping and appears under its
  harness; a `/bg` session is absent.
- Four sections, no Idle, no Archived, Harnesses unchanged; collapsed by default;
  one open at a time; a section holding a needs-you session opens itself.
- **`findSession` finds a session held only in `statusSections`** (design §3.4:
  "it gets a test") — otherwise selecting a Backlog row loses its title, agent,
  model and token count. And **`noSessions` counts `statusSections`**, so a
  parked-only account is not told "Setup is complete" (design §4.2 trap 3).
- `listOrder` walks Active then the visible+expanded parked groups;
  `navigation.test.ts`'s three old-order assertions are **replaced**.
- `list.test.ts`'s `idle`/`archived` assertions are **replaced**, not deleted.

**GREEN.**

- `core/sessions/parking.ts` — `ParkingStatus`, `PARKING`, `PARKING_LABELS`,
  `parkingChoices`, `createParking` **keyed per session** (`Record<sessionId,
  ParkingState>`), following `createArchive`'s optimistic shape.
- `core/sessions/list.ts` — `SessionGroups { active, needsYou, backlog, done,
  canceled }`; grouping from `statusSections` only, through the **effective status
  map**; `findSession` searches `statusSections`; `noSessions` counts them.
- `core/sessions/navigation.ts` — all **three** `groupSessions` call sites; `listOrder`
  takes the computed view model, not `Lists`.
- `ui/shell/SessionRail.tsx` — four sections plus Harnesses; scroll-into-view moves
  to the accordion's open section; the empty-state traps (`none` computed
  *unfiltered*; the window control never gated).
- Delete `core/sessions/archive.ts`'s consumers' `isArchived` use; keep the file
  until WU7.

**Verify.** `make check`. `statusSections` is already populated and total, so no
session can vanish.

**Files — and this unit's scope is wider than it looks.** Deleting
`SessionGroups.archived` breaks `isArchived` (`list.ts:90-92`) and its **only**
consumer, `ui/session/SessionPage.tsx:66`; leaving either out fails `tsc` in
`make check`, so the unit is not self-contained without them.

- `core/sessions/{parking,list,navigation}.ts`, `core/wire/session.ts`
- `ui/shell/SessionRail.tsx` — and **`ui/shell/useSessionKeys.ts`**: `listOrder` is
  reached via `stepSession` (`navigation.ts:34`) → `sessionKeyTarget` (`:57`) from
  the **outer** `SessionRail` (`:175`), while the view model is computed inside
  `RailList` (`:198`). The view model must be lifted and the hook given it, or
  "`listOrder` takes the computed view model" cannot be wired.
- `ui/session/SessionPage.tsx` — drop `archived`/`isArchived` use (the full
  removal lands in WU7; here it only has to stop referencing the deleted field).
- **`ui/shell/SessionRail.browser.test.tsx`** — asserts `button "Archived (12)"`
  (`:66`) and a `.rail-group` matching `/Idle/` (`:117`), both removed here. It is
  CI-only, so `make check` will not catch it — rewrite it in this unit.
- Tests: `parking.test.ts` (new), `list.test.ts`, `navigation.test.ts`,
  `ui/shell/SessionRail.test.tsx`, `SessionRail.browser.test.tsx`.

---

## WU6 — The window

**RED.** `core/sessions/history.test.ts` (new): `parseHistoryWindow` defaults to
`all` for `null`/garbage; `createHistoryWindow` round-trips through a fake
`SharedKeyValuePort` (requirement 9's "survives a reload"); `historyStart`
boundaries at local midnight, Monday week start, month start; `visible` —
"backlog never thins", "a tabbed or needs-you `done` stays visible", "`all` is the
identity".

**GREEN.** `core/sessions/history.ts` (`HistoryWindow`, `parseHistoryWindow`,
`createHistoryWindow`, `withinWindow`, `historyStart`), `visible()` in
`list.ts` taking a `tabbed` set — **and only that one extra input**, because the
needs-you half of "never hides a session that is waiting for you" needs no new data
path: `SessionGroups` already carries `needsYou`, built from
`Lists.needsYouSessionIds` (`wire/session.ts:101,113`). Tab presence is the only
half that is *not* derivable, because it lives on `Lists.tabs` rather than on
`SessionInfo`. Stating which half needs a parameter and which does not is the
difference between a signature an implementer can satisfy and one they cannot.

The rail-foot control: a `radiogroup` named `Show history`, persisted under
`sharedStore`, defaulting to `all`.

**Verify.** `make check`.

**Files.** `core/sessions/history.ts` (new), `history.test.ts` (new),
`core/sessions/list.ts`, `ui/shell/SessionRail.tsx`, `src/styles/app.css`.

---

## WU7 — Controls swap and deletions

**May be split into 7a/7b, and that is the recommended order if the unit is
large.** An earlier draft claimed a split would leave a window with no parking
control; that is false — adding `ParkingMenu` and `ParkingControl` **first**,
then deleting in a later commit, briefly leaves **two** controls, never zero.
Splitting is a size choice, not a correctness one:

- **7a** — add `ParkingMenu`, the row control and `ParkingControl`; delete nothing.
- **7b** — delete `ArchiveControl`, the Archived pill, `ArchivedNotice`,
  `StopArchiveDialog`, `archive.ts`/`createArchive`, and `Composer`'s `readOnly`.

**RED.** `ui/kit/ParkingMenu.test.tsx` (new), `ParkingMenu.browser.test.tsx`
(new, CI-only), and **new** component tests `ui/session/PageHead.test.tsx` and
`ui/session/SessionPage.test.tsx` (neither exists today; the rail's own tests live
at `ui/shell/SessionRail.test.tsx`, **not** `ui/session/`):

- Menu: opens on Enter/Space/ArrowDown, **initial focus on the first item**, arrows,
  Enter selects, Escape closes without acting, outside click closes, focus returns
  to the trigger, **no item for the current status**, items `tabIndex={-1}`,
  `aria-controls` set.
- Trigger: reachable by keyboard, never `display: none`, still visible with focus
  inside the open menu, accessible name = `Change status for <title> (currently
  Active)`.
- **Hover half (browser project, CI-only)**: `opacity: 0` at rest but in the tab
  order; `opacity: 1` on row hover.
- Header (requirement 6): the parking control renders and **accepts a change**;
  **no** Archive button; **no** `Archived` pill; **no** "This session is archived"
  notice. Each absence is paired with the presence assertion in the *same* case, or
  it passes against an empty render.
- Page (requirement 7), **and this must be non-vacuous**: seed a session with a
  **legacy `archived` marker**, open it, and assert the composer **accepts text**.
  Without the marker the assertion passes before the change — a status-`done`
  session is not marker-archived, so `readOnly` is already `false` today
  (`SessionPage.tsx:66` → `isArchived` → `list.ts:91` → `Partition.hs`). The marker
  is what makes it fail without the change. Also assert **no** Restore copy
  anywhere, and that no `ArchivedNotice` heading renders.
- The rail: every session row has a menu; **no session id rendered twice**; and
  a harness or raw-shell row carries **no** status menu (design §5.5).
- `Idle` labels: `"No activity"` / `"Unread reply"`.

**GREEN.**

- `ui/kit/ParkingMenu.tsx` — portal into an **overlay root inside `AppShell`**
  (never `document.body`: `.seal` is an inner div and every token is
  `.seal-light`/`.seal-dark`-scoped), container derived from the **trigger's ref**
  (`ref.current.closest('dialog[open]') ?? overlayRoot`), never
  `document.activeElement`.
- Row restructure: `.srow-wrap` (positioned, owns `:hover`/`:focus-within`)
  containing the `AppLink` and the menu as **siblings**; reserved right gutter on
  the anchor; `pointer-events: none` at rest; opaque background.
- `PageHead.tsx` — `ParkingControl { parking, state, set }` replaces
  `ArchiveControl`; Archive button, `stopThenArchive`, Archived pill removed;
  `StopArchiveDialog` deleted.
- `SessionPage.tsx`/`Composer.tsx` — `archived`, `isArchived`, `createArchive`,
  `ArchivedNotice`, `readOnly` and its two Restore strings all deleted;
  `ArchivedNotice.tsx` and `core/sessions/archive.ts` deleted.
- `SessionRail.tsx` — drop `archivedOpen` and the Archived button.
- `src/styles/app.css` — one owner for row hover, computed specificity stated;
  reuse the Harnesses header's classes for the fold headers.

**RED (E2E).** A **new** `frontend/e2e/41-rail-statuses.spec.ts` — design §6.4.1's
journey, which had no home in any unit: park a session from Active → it leaves
Active and appears under Backlog; **narrow the window to `Today` and it still
shows**; promote it back to Active; reload and the status holds. This is the only
automated browser-level proof of requirement 10's reload clause, and requirement 13
needs it for items 4, 8 and 10.

**Verify.** `make check`, then `make coverage`, then **`make e2e`**, then
**`npm run test:visual`** plus `git diff --exit-code --
frontend/e2e/visual/differences.md` (CI runs both: `gate.yml:243-245`, and
`CONTRIBUTING.md:365-366` makes the screenshot check a merge gate). The rail
restructure moves pixels — `.srow-wrap`, hover ownership, fold headers, the portal
menu — and `e2e/visual/reference/manifest.json:475` carries an "Archived session,
read-only" reference that this change removes. Also reconcile the existing specs
that assert removed behaviour (`03-new-app.spec.ts` including
its archive-read-only journey, `10-same-facts`, `12-claims`,
`40-rail-status`, `02-capstone`, `07-health`, `09-lifecycle`, `28-shell`).
`27-harness.spec.ts` stays green unchanged.

**Files.** `ui/kit/ParkingMenu.tsx` (new), `ParkingMenu.test.tsx` (new),
`ParkingMenu.browser.test.tsx` (new), `ui/shell/SessionRail.tsx`,
`ui/session/{PageHead,SessionPage,Composer}.tsx`,
`src/styles/app.css`, `core/sessions/archive.ts` (deleted),
`ui/session/ArchivedNotice.tsx` (deleted), the specs above.

---

## WU8 — Manual run, self-reflect, PR

1. **Manual run — mandatory before `gh pr ready`** (CONTRIBUTING: a human must
   have *run* the change). `make serve`, then:
   - Park a session from a row menu → it leaves Active, appears under Backlog.
   - Select it from Backlog → title, agent, model and token count render.
   - Send it a message → appears under **Active** at once; reload → status holds;
     restart `seal serve` → still holds.
   - Mark a **tabbed** Active session **Done** → it appears under Done **with its
     tab badge**, not nowhere. *(This is the showstopper assertion, run by hand.)*
   - Narrow the window to `Today` → a Done session whose `lastActive` is old
     disappears; a Backlog session does not.
   - Set a session Active → it returns to Active and its message box accepts text.
   - A legacy-archived session → appears under Done.
   - A `/bg` session → absent from the rail.
   - A harness-held session → still under Harnesses, unchanged.
   - Keyboard only: Tab to a row's menu, open, pick, confirm focus returns.
   - Narrow window: open the rail panel, open a row's menu — it is **styled and
     clickable** (the portal-in-dialog check, done by eye).
   - **Filtered-empty rail**: narrow to `Today` until nothing shows. The copy says
     "Nothing in this window. Show all history." (not "No sessions yet"), and the
     window control is **still reachable** to widen it again — the dead end the
     design flags in §4.2 traps 1–2.
   - **Needs-you in a collapsed section**: a parked session mid-turn asks a
     question → its section opens itself (or its collapsed header carries the
     marker) rather than hiding the question.
   - **Previous app still works**: `?ui=old` lists sessions as before, and its
     Archived section still shows a marker-archived session.
2. `self-reflect`, commit knowledge-base updates.
3. `make check` green, `make coverage` green, `hlint` clean.
4. `gh pr ready` with **User impact** written first, `Closes #NN`, and every default
   taken without the operator's explicit word listed.

---

## Risks this plan is built around

| Risk | Structural mitigation |
|---|---|
| A session vanishes from the rail | `statusSections` is a total projection landing in **WU3**, before any reader (**WU5**). The two holes (`/bg`, harness-held) are stated and asserted. |
| Marking Done hides a tabbed session | WU5's and §6.5's regression assertion, in both specs **and** the manual run. |
| `archivedSessions` regresses for the previous app | It stays marker-derived (WU3); the test asserts both directions. |
| A failed status write says "session not found" | `Either Text Bool` (WU1); 500-vs-404 asserted (WU2). |
| The feature is silently a no-op | The `\n` writer/reader contract is pinned by a real-file round-trip (WU1). |
| A portal menu is invisible or inert | Overlay root inside `.seal`, from the trigger ref (WU7); checked by eye in WU8. |
| Keyboard navigation skips or lands on a hidden row | `listOrder` takes the computed view model (WU5), with a named test. |
| CI-only gates fail after a green local run | WU7 runs `make coverage` **and** `make e2e`, and reconciles the existing specs. |
| `cabal` / `test/Main.hs` merge conflicts | Three named wiring places, minimal edits, rebase before the PR. |
