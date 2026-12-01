# Session Statuses — Implementation Plan

**Date:** 2026-12-01
**Branch:** `feat/session-statuses`
**Design:** [`2026-12-01-session-statuses-design.md`](../specs/2026-12-01-session-statuses-design.md) (approved, Design Review Gate 2026-12-01)
**Requirements:** [`2026-12-01-session-statuses-requirements.md`](../requirements/2026-12-01-session-statuses-requirements.md) (frozen; amendment A1)

**Invariant for every commit:** no session is unreachable from the sidebar, and
no session tab is unclosable. The unit order below is chosen to keep that true.

**Coverage map — all 13 "Done when" items.** No item is manual-only except 7,
which is a persistence property verified both by WU2's IO round-trip and WU9's
restart.

| # | Covered by |
|---|---|
| 1 | WU8 |
| 2 | WU3 (wire end-to-end: PUT → `GET /api/lists` destination) + WU8 |
| 3 | WU7 (menu on every session row incl. Recent) + WU6 (`onSetStatus` fires) |
| 4 | WU7 (header + count; empty hidden) |
| 5 | WU7 (accordion; all collapsed) |
| 6 | WU7 (status pill on each row) |
| 7 | WU2 (IO round-trip) + WU9 (reload / `seal serve` restart) |
| 8 | WU3 (mid-turn: 200, turn not stopped, `BlockingProvider`) |
| 9 | WU2 (no file → Recent; marker → Archived) |
| 10 | WU1 + WU2 + WU7 (renders) |
| 11 | WU3 (round-trip, unarchive → Recent) + WU2 (verify) |
| 12 | WU5 (both clauses: send-start tab; close re-parks with status unchanged) |
| 13 | WU5 (`/bg` never auto-tabs) |

Also covered outside the 13: the same-status no-op (WU3), the optimistic
override / no-vanishing-row property (WU6), and `statusSections ?? []` for an
older server (WU6).

---

## Pre-flight (before WU1)

1. **Branch.** `git switch main && git pull && git switch -c feat/session-statuses`
   (AGENTS.md: new feature ⇒ new branch off `main`).
2. **Issue.** Create it with `create-issue` if none exists. Body carries: the
   requirements link, the design link, the 13 "Done when" items, the file scope
   from the design's §8, and the human checkpoint (after WU7).
3. **Draft PR immediately.** Per CONTRIBUTING: never `--fill`, always
   `--body-file .github/pull_request_template.md`. Write the **User impact**
   section first — a person can now park a session in Backlog/Icebox/Finished/
   Canceled from a dropdown where the ✕ used to be, and see it under its own
   collapsible section instead of sinking down the Recent list.
4. **Confirm the baseline is green.** `make check` on a clean
   `feat/session-statuses`. If it is red before WU1, stop — that is a
   pre-existing defect, not this work.

**Baseline facts the plan relies on (verified):**
`expectedRouteCount = 87`; `sessionInfoJson` has exactly 2 call sites in
`API.hs:389,397` and 5 in `MachineDisplaySpec.hs:37,44,49,57,63`;
`handleTabRemove`/`handleTabDestroy` are index-keyed with no `SessionId` in
scope; `.session-archive` is `display:none` until hover
(`App.css:884-887`); `--bottombar-height: 36px`.

**Cabal wiring — three places, every new module** (AGENTS.md "Adding a new
module"; `seal-harness.cabal` and `test/Main.hs` are the repo's declared merge
hotspots, so rebase before opening the PR):
1. library `exposed-modules:`
2. test-suite `other-modules:`
3. `test/Main.hs` — import + add to the `spec` list

---

## WU1 — The status type

**RED.** `test/Seal/Session/StatusSpec.hs`:
- `parseSessionStatus (sessionStatusWire s) == Just s` for every constructor
  (QuickCheck over a bounded `genSessionStatus`).
- `parseSessionStatus` returns `Nothing` for `""`, `"Backlog"`, `"backlog "`,
  `"active"`, `"Recent"`, `"RECENT"` (explicit list — the wire vocabulary is
  lowercase-exact).
- `settableStatuses` covers every constructor exactly once, head is
  `StRecent`, last is `StArchived`.
- `sessionStatusWire` produces the exact six words the requirements fix
  (`recent`, `backlog`, `icebox`, `finished`, `canceled`, `archived`).

**GREEN.** `src/Seal/Session/Status.hs` — `SessionStatus` ADT (`Eq, Ord, Show,
Enum, Bounded`), `sessionStatusWire`, `parseSessionStatus`, `settableStatuses`.
No `Show`-based serialisation (house rule); no partial functions.

**Verify.** Wire cabal + `test/Main.hs`, then `make check`.

**Files.** `src/Seal/Session/Status.hs` (new), `test/Seal/Session/StatusSpec.hs`
(new), `seal-harness.cabal`, `test/Main.hs`.

---

## WU2 — Storage

**RED.** `test/Seal/Session/StatusSpec.hs` (extend) and
`test/Seal/Session/StoreSpec.hs` (extend), on a temp `SealPaths`:
- Round-trip all six statuses through `updateSessionStatus` /
  `readSessionStatus`.
- No `status` file → `StRecent`.
- Legacy `archived` marker, no `status` file → `StArchived`.
- Garbage `status` file (`"nonsense"`) → `StRecent`.
- **Unreadable** path → `StRecent`, **no throw** (design §3.2's
  `catch IOException`). Two cases: `status` as a **directory** (portable), and
  `chmod 000` — the latter skipped with `pendingWith` when running as root,
  where it is vacuous. There is no existing `0o000` test to copy; the mode
  assertions below do reuse the portable idiom at
  `AgentMetaCacheSpec.hs:105-106`.
- `StRecent` removes **both** the status file and a legacy marker.
- **Non-recent after a legacy marker also removes the marker** (design §3.3
  step 3 — the invariant).
- **Modes:** status file `0600`, session dir `0700`; write over a pre-existing
  `0644` inode yields `0600` (proves `renameFile`, not `writeFile`).
- `updateSessionStatus` for a session with no `session.json` → `False`, **and
  creates no directory and no file** (the check-before-mkdir ordering).
- `listSessionsWithStatus` skips a corrupt `session.json` (existing `StoreSpec`
  behaviour preserved).
- `listSessions` includes backlog/icebox/finished/canceled, excludes only
  archived; `listArchivedSessions` returns only archived; ordering is
  `lastActive` desc.

**GREEN.**
- `src/Seal/Config/Paths.hs` — `sessionStatusPath` (no `assert`, design §3);
  legacy haddock note on `sessionArchivedMarkerPath`.
- `src/Seal/Session/Store.hs` — generalise `writeMetaFileAtomic`'s body into
  `writeFileAtomic0600 :: FilePath -> ByteString -> IO ()` (both callers use
  it); `readSessionStatus` (status → legacy marker → `StRecent`, wrapped in
  `catch`); `updateSessionStatus` (existence check **first**, then write/delete);
  `listSessionsWithStatus`; `listSessions`/`listArchivedSessions` as filters;
  `updateSessionArchived` delegating to `updateSessionStatus`.
- **Rewrite** the `test/Seal/Gateway/ApiSpec.hs:2174` assertion from "marker
  exists" to "status file says `archived`, no marker" (design §3.4). The three
  direct-marker fixtures (`:2274,2299,2325`) stay untouched — they are the
  compatibility test.

**Verify.** `make check`. The existing archive *behaviour* tests must be green:
200, hidden from `/api/sessions`, unarchive restores.

**Files.** `src/Seal/Config/Paths.hs`, `src/Seal/Session/Store.hs`,
`test/Seal/Session/StatusSpec.hs`, `test/Seal/Session/StoreSpec.hs`,
`test/Seal/Gateway/ApiSpec.hs`.

---

## WU3 — Route, handler, and the two tab primitives

**RED.** `test/Seal/Gateway/ApiRouteSpec.hs`:
- `expectedRouteCount` → **88**, and the count comment's source list gains
  "1 session-status route".
- `it "RouteSessionStatus maps to PUT"` alongside the existing method cases.

`test/Seal/Gateway/ApiSpec.hs`:
- `PUT /api/sessions/:id/status` for each of the six words → 200, file updated,
  `sessionStatus` echoed.
- `active` / unknown word / missing field / wrong type → 400.
- Unknown session → 404.
- **Traversal:** `PUT /api/sessions/..%2f..%2fetc/status` → 400, nothing written
  anywhere (design §5.1).
- Status set on a **tab-bound** session removes the tab and fires the close
  notifier, broadcast **then** notify.
- Status set on a session with **no `session.json` still closes the tab** and
  returns 404 (design §5.2 — the constraint-5 fix).
- **Mid-turn (requirement 8, constraint "never blocks on idle"):** a status set
  on a session with a turn in flight → 200, the turn is neither stopped nor
  `cancelSession` called, and the turn still completes. Use the existing
  `BlockingProvider`/`rpGate` idiom (`SendSpec.hs:142-155,197-199`) to hold the
  turn open deterministically.
- **Same status (requirement: "a no-op that succeeds"):** setting a session to
  the status it already has → 200, the file byte-identical afterwards.
- **End-to-end destination (requirement 2, "moves the session to that
  status's section"):** after the `PUT`, a `GET /api/lists` places the session
  in the chosen group and **not** in `tabSessions`. This is the design §9 row-2
  test; it needs the sidebar untouched, so it asserts the *wire*, not the UI.
- Legacy `PUT /archived` true/false round-trips through the new writer **and**
  closes the tab.

`test/Seal/TabsSpec.hs`:
- `removeTabForSession` removes the right tab when a lower index was removed
  concurrently; returns `Nothing` when nothing is bound; persists on success.
- `removeTabAt` returns the removed `TabRef`; `Left` on out-of-range.

`test/Seal/Gateway/OpenApiSpec.hs`:
- `PUT /api/sessions/{capture}/status` appears in the published document.

**GREEN.**
- `src-gateway-types/.../Route.hs` — **three** edits: GADT constructor,
  `routeMeta` arm, `allRoutes` entry. Plus a haddock on `sessionIdCapture`:
  *"this capture does NOT validate — callers MUST `mkSessionId`"*.
- `src/Seal/Gateway/OpenApi.hs` — mirror arm.
- `src/Seal/Gateway/API.hs` — `dispatchApi` arm (**fourth** edit — the runtime
  dispatch does not use the typed table) that calls `mkSessionId` first, 400 on
  `Left`, exactly as the archived arm (`:526-530`); `handleSessionStatus`
  (remove tab unconditionally → broadcast → notify → write → 2nd broadcast,
  design §5.2); `parseStatusField`; `handleSessionArchived` as a thin adapter
  onto the same core.
- `src/Seal/Tabs.hs` — `removeTabForSession` and `removeTabAt`, both single-STM
  over `lookupByRef`/`slotOf`/`lookupTab`; migrate
  `handleTabRemove`/`handleTabDestroy` to `removeTabAt`.

**Verify.** `make check`. Sidebar untouched — a status can be set but is not yet
displayed.

**Files.** `src-gateway-types/Seal/Gateway/Types/Route.hs`,
`src/Seal/Gateway/OpenApi.hs`, `src/Seal/Gateway/API.hs`, `src/Seal/Tabs.hs`,
`test/Seal/Gateway/ApiRouteSpec.hs`, `test/Seal/Gateway/ApiSpec.hs`,
`test/Seal/TabsSpec.hs`, `test/Seal/Gateway/OpenApiSpec.hs`.

---

## WU4 — Partition, wire, and the sessionStatus field

**RED.** `test/Seal/Tabs/PartitionSpec.hs` (rewrite for the new signature):
- **Mutual exclusion:** no `SessionMeta` in two of
  `psTabSessions`/`psRecentSessions`/`concat psByStatus` (QuickCheck, bounded
  generators over both status and tab list).
- **Completeness:** union of outputs is exactly the input set.
- **Tab wins:** a `BoundSession` input is never in `psByStatus` or
  `psRecentSessions` — **and it still carries its own status** (the §4.2
  information-loss property that makes `sessionStatus` constructible).
- `psRecentSessions` holds only `StRecent`; `psByStatus` never holds `StRecent`,
  never an empty group, and follows `settableStatuses` order.

`test/Seal/Gateway/MachineDisplaySpec.hs` — 5 call sites gain the new
`SessionStatus` argument.

`test/Seal/Gateway/ApiSpec.hs`:
- `GET /api/lists` carries `statusSections` and per-session `sessionStatus`.
- **Step A redundancy asserted deliberately:** a backlog session appears in
  **both** `recentSessions` and its group. Written as an explicit test with a
  comment naming design §4.4, so it is not later mistaken for a bug.
- **An archived session is NOT in `recentSessions`** — `stepARecent` excludes
  `StArchived`. This is the case the first draft got wrong; it is also what
  `ApiSpec.hs:2283` already asserts, so that existing test is the guard.
- `lswArchivedSessions` still carries the archived group (both steps), so
  `ApiSpec.hs:2281` stays green.

**GREEN.**
- `src/Seal/Gateway/SessionJson.hs` — `sessionInfoJson` **and**
  `sessionInfoJsonWithSnippet` (the one `buildListsSnapshot` calls) gain a
  `SessionStatus` parameter; emit **`sessionStatus`** (not `status` — §2.3).
- `src/Seal/Gateway/API.hs:389,397` — the two `/api/sessions` handlers switch
  from `listSessions`/`listArchivedSessions` to `listSessionsWithStatus` and
  pass the status through.
- `src/Seal/Tabs/Partition.hs` — `[(SessionStatus, SessionMeta)]` in every
  bucket, `psByStatus`, new signature.
- `src-gateway-types/.../ListsSnapshot.hs` — `lswStatusSections :: [A.Value]`.
- `src/Seal/Gateway/ListsSnapshot.hs` — build the groups; `lswRecentSessions =
  stepARecent ps` where
  `stepARecent ps = psRecentSessions ps <> concatMap snd
  [ g | g@(s, _) <- psByStatus ps, s /= StArchived ]` — **archived excluded**,
  with a comment marking the whole thing **temporary, removed in WU7**. The
  naive `concatMap snd psByStatus` would fold archived sessions into Recent,
  contradict design §4.3 and decision 8, and turn `ApiSpec.hs:2283` red.

**Verify.** `make check`. Existing frontend tests pass untouched — the new field
is optional and `recentSessions` is a superset.

**Files.** `src/Seal/Gateway/SessionJson.hs`, `src/Seal/Gateway/API.hs`,
`src/Seal/Tabs/Partition.hs`,
`src-gateway-types/Seal/Gateway/Types/ListsSnapshot.hs`,
`src/Seal/Gateway/ListsSnapshot.hs`, `test/Seal/Tabs/PartitionSpec.hs`,
`test/Seal/Gateway/MachineDisplaySpec.hs`, `test/Seal/Gateway/ApiSpec.hs`.

---

## WU5 — Amendment A1: send brings a parked session back

**Nothing new is built.** This unit *tests* the operator's A1 rule and removes
the one block that violates it.

**RED.** `test/Seal/Gateway/SendSpec.hs`:
- A `StBacklog` session has a tab **before the turn completes** (send-start
  call, design §2.2) — assert immediately after the send returns, not after
  `sdTurnComplete`. **Must use the existing `BlockingProvider`/`rpGate`**
  (`SendSpec.hs:142-155,197-199`) to hold the turn open; with the default
  instantly-returning provider a turn-end-only implementation can win the race
  and the test passes vacuously.
- Same for `StArchived`.
- A `/bg` session does **not** auto-tab, whatever its status.
- The existing post-turn auto-tab still works (regression guard).

`test/Seal/Gateway/ApiSpec.hs`:
- Send to a parked session → in `tabSessions`, `sessionStatus` **unchanged**.
- **Close its tab → back in its status group, `sessionStatus` still unchanged**
  (requirement 12's second clause — the case round 2 found untested).

`frontend/src/__tests__/App.test.tsx`:
- A send to an `archived` session does **not** call `setSessionArchived`.

**GREEN.**
- `src/Seal/Gateway/Send.hs` — `when (shouldAutoTab meta) $ ensureTabForSession
  … ` + `triggerBroadcast deps` at the **`Plain` branch** dispatch point, before
  `startPlainTurn`. `Plain` only: `NewSession` can return `SendError 400`
  (`:898,902`) and starts no turn, so its existing post-turn call stays.
- `frontend/src/App.tsx` — **delete** the unarchive-on-send block
  (`:808-811`), with a comment pointing at amendment A1.

**Verify.** `make check` + `cd frontend && npx vitest run src/__tests__/App.test.tsx`.

**Files.** `src/Seal/Gateway/Send.hs`, `frontend/src/App.tsx`,
`test/Seal/Gateway/SendSpec.hs`, `test/Seal/Gateway/ApiSpec.hs`,
`frontend/src/__tests__/App.test.tsx`.

**Checkpoint.** This is the human review point: backend is complete and
behaviourally correct; the sidebar is still the old three-section layout with
the ✕. Good place to pause if the operator wants to review the API before the
UI changes.

---

## WU6 — StatusMenu and the plumbing

**RED.** `frontend/src/components/__tests__/StatusMenu.test.tsx`:
- Renders six items in `SETTABLE_STATUSES` order, `Recent` first.
- Selecting an item fires `onSetStatus` with that status.
- `Escape` closes without firing; outside `mousedown` closes without firing.
- Keyboard: `Enter`/`Space`/`ArrowDown` opens, arrows move (Home/End/
  wrap-around), `Enter` selects, focus returns to the trigger on close.
- **The trigger is reachable by Tab** — the regression guard for
  `App.css:884-887`. Assert it is in the tab order, i.e. not
  `display:none`/`visibility:hidden`.
- `current = undefined` renders **no** `aria-selected` item (design §6.3 —
  "don't report a fact the server never stated"); `current = 'backlog'` marks
  Backlog.

`frontend/src/__tests__/types.test.ts`:
- `findSession` with the new `statusSessions` argument (5 existing call sites
  updated).

`frontend/src/hooks/__tests__/useApi.test.ts`:
- `useListsPoll` passes `statusSections` through; `setSessionStatus` PUTs.

`frontend/src/hooks/__tests__/useStreams.test.ts`:
- `useListsStream` applies `statusSections` from a `lists` frame.

`frontend/src/__tests__/App.test.tsx`:
- `statusSections ?? []` — an older server omitting the field renders.
- A parked session selected from a group resolves `selectedSession`, agent and
  model (the §6.2 regression guard — the design's "blocker that would have
  shipped broken"). This is a RED test here, not only a manual check.
- **Optimistic override (§6.6):** selecting a status moves the row
  immediately; on a confirming snapshot the override is **dropped**; on a
  failed write it is rolled back; at no point is the session rendered in zero
  or two sections.

**GREEN.**
- `frontend/src/components/StatusMenu.tsx` — `createPortal`, `position: fixed`,
  `role="listbox"`, `aria-haspopup`/`aria-expanded`/`aria-activedescendant`,
  no `blur` close trigger.
- `frontend/src/App.css` — `.status-menu-trigger`: **always**
  `display: inline-flex`; `opacity: 0` at rest, `1` on row hover /
  `:focus-within` / own `:focus-visible`. Never `display:none`.
- `frontend/src/types.ts` — `SessionStatus`, `SETTABLE_STATUSES`,
  `sessionStatusLabel`, `SessionInfo.sessionStatus?`, `findSession`'s 5th
  parameter.
- `frontend/src/types/stream.ts` — `ListsSnapshot.statusSections?`.
- `frontend/src/hooks/useListsStream.ts`, `frontend/src/hooks/useApi.ts`.
- `frontend/src/App.tsx` — `statusSections`, `statusSessions`, and **every**
  lookup in design §6.2: `:1029-1035` `selectedSession`, `:1026`
  `deriveAgent`, `:1027` `sessionModel`, `:814-816` per-send model, `:825-827`
  `existingSession`, `:727` `thinkingAgentName`, `:1145-1146` harness-tab
  lookup. `handleSetSessionStatus` with the **drop-on-confirm** override
  (§6.6) and optimistic destination insert.

**Verify.** `make check` + `cd frontend && npx vitest run`.

**Files.** `frontend/src/components/StatusMenu.tsx` (new),
`frontend/src/components/__tests__/StatusMenu.test.tsx` (new),
`frontend/src/App.css`, `frontend/src/types.ts`,
`frontend/src/types/stream.ts`, `frontend/src/hooks/useListsStream.ts`,
`frontend/src/hooks/useApi.ts`, `frontend/src/App.tsx`,
`frontend/src/__tests__/types.test.ts`,
`frontend/src/hooks/__tests__/useApi.test.ts`,
`frontend/src/hooks/__tests__/useStreams.test.ts`,
`frontend/src/lib/__tests__/streamClient.test.ts` (3 `lists` fixtures;
bodies unchanged — verified, not edited), `frontend/src/__tests__/App.test.tsx`.

---

## WU7 — StatusSections accordion (and Step B)

**RED.** `frontend/src/components/__tests__/StatusSections.test.tsx`:
- One header per **non-empty** section, showing name and count; empty sections
  render no header.
- Five sections max (`recent` is the existing Recent Sessions header, not an
  accordion section) — the height-budget assumption, asserted.
- Opening one collapses the other; all collapsed initially.
- `openStatus` resets to `null` when its group disappears.
- Every rendered session row carries a `StatusMenu` **and** its
  `sessionStatusLabel` pill.
- Section `status` agrees with each row's `sessionStatus`.
- **No session id renders twice anywhere in the sidebar** (the uniqueness
  assertion that makes duplicate-rendering a test failure, not a visual bug).

`frontend/src/components/__tests__/Sidebar.test.tsx` (extend — it houses the
`ArchivedSection` tests):
- `ArchiveButton`/`UnarchiveButton` are gone.
- A **Recent** row offers the status menu (requirement 3, design §6.5).

`test/Seal/Gateway/ApiSpec.hs` (backend half of Step B):
- `recentSessions` **no longer** holds statused sessions; they are only in
  their groups.
- **The positive replacement for the removed Step A test:** one session in each
  of the five non-recent statuses appears in exactly one place — its group, or
  `archivedSessions` — and in no other list. This is what keeps "no session is
  ever lost from the sidebar" verified *after* the redundancy is gone; deleting
  the WU4 test without adding this one leaves the property unproven.

**GREEN.**
- `frontend/src/components/StatusSections.tsx` — replaces `ArchivedSection`;
  **one** wrapper with `maxHeight: 50%`, `overflow-y: auto`, `position: sticky`
  headers (not a per-section cap). Rows reuse `SessionRow`.
- `frontend/src/components/Sidebar.tsx` — render `StatusSections` where
  `ArchivedSection` was; Recent rows gain the menu; delete `ArchiveButton` /
  `UnarchiveButton`; extend the existing tab-dedupe safety net to the groups.

  **Why this is not scope creep.** The frozen requirements never name those two
  buttons, but requirement 3 ("a session can be moved between statuses from
  wherever it is shown") plus decision 3 make them strictly redundant:
  `UnarchiveButton` did exactly what choosing `Recent` does, and `Archived` is
  the sixth menu item. Removing them deletes a duplicate affordance; every
  capability they had is reachable through the menu. Both behaviours are
  asserted in WU7's RED step, so the capability cannot be lost silently.
- `src/Seal/Gateway/ListsSnapshot.hs` — **Step B**: drop `stepARecent`,
  `lswRecentSessions = psRecentSessions` only; delete the temporary comment.

**Verify.** `make check` + `cd frontend && npx vitest run`.

**Files.** `frontend/src/components/StatusSections.tsx` (new),
`frontend/src/components/__tests__/StatusSections.test.tsx` (new),
`frontend/src/components/Sidebar.tsx`,
`frontend/src/components/__tests__/Sidebar.test.tsx`,
`src/Seal/Gateway/ListsSnapshot.hs`, `test/Seal/Gateway/ApiSpec.hs`.

---

## WU8 — Replace the ✕ (kept last so no tab is ever unclosable)

**RED.** `frontend/src/components/__tests__/Sidebar.test.tsx` / `ProviderBadge.test.tsx`:
- A **session** tab row renders `StatusMenu` and **no** `✕`.
- A **harness** tab row renders the `✕` and **no** menu (decision 6).
- A dead/orphaned session tab still offers both the menu **and** `Dismiss`.
- An adopted harness tab still offers `Release`.

**GREEN.** `frontend/src/components/ActiveTabs.tsx` — replace the trailing ✕ in
`TabRow`, branching on `tab.session_id`; thread the required `onSetStatus`
prop through `ActiveTabs` and `RunningHarnesses.tsx`; update the three
`ProviderBadge.test.tsx` renders.

**Verify.** `make check` + `cd frontend && npx vitest run`.

**Files.** `frontend/src/components/ActiveTabs.tsx`,
`frontend/src/components/RunningHarnesses.tsx`,
`frontend/src/components/__tests__/ProviderBadge.test.tsx`,
`frontend/src/components/__tests__/Sidebar.test.tsx`,
`frontend/src/components/__tests__/HarnessControls.test.tsx` (if the liveness
`statusLabel` import moves).

---

## WU9 — Manual run, self-reflect, PR

1. **Manual run — mandatory before the PR is marked ready** (CONTRIBUTING: a
   human must have *run* the change). `make serve`, then:
   - Park a session from a tab row → leaves Active, appears under Backlog.
   - Select it from Backlog → title, agent, model, token count all render
     (the §6.2 regression).
   - Send it a message → appears in Active Tabs **immediately**; `sessionStatus`
     unchanged; on close, back in Backlog (amendment A1).
   - Reload the page → still parked. Restart `seal serve` → still parked.
   - Set it back to Recent → returns to Recent Sessions.
   - An archived session with a legacy marker → appears under Archived.
   - A `/bg` session → never appears in Active Tabs.
   - Keyboard only: Tab to a row's menu, open, pick a status, confirm focus
     returns.
   - **Cross-unit integration check** (the design's final review): a statused
     session that *also* has a tab; an archived session with a legacy marker;
     a **harness-tab-backed session that stays in Recent** (the intentional
     harness dual-listing — it must not acquire a status menu or move).
   Screenshots in the PR.
2. `self-reflect` — extract learnings, commit knowledge-base updates.
3. `make check` green; `hlint` clean.
4. `gh pr ready` with the **User impact** section written first, `Closes #NN`,
   and — if any default from the flagged-issues block was taken without the
   operator's explicit word — that default listed in the body.

---

## Risks this plan is built around

| Risk | Structural mitigation |
|---|---|
| A session disappears from the sidebar mid-series | WU4 Step A keeps `recentSessions` a superset (**excluding archived**); Step B lands only in WU7, after the frontend reads `statusSections`. Asserted positively in WU4 (redundancy) **and** in WU7 (exactly-one-place) — not merely negated. |
| A session tab cannot be closed | Tab removal is unconditional and first (WU3), and the ✕ is not removed until WU8, after the menu exists and is tested. |
| Keyboard users lose the ability to close a tab | WU6 asserts the trigger is in the tab order before WU8 removes the ✕. |
| `cabal`/`test/Main.hs` merge conflicts | Rebase on `main` before the PR; keep edits there minimal (AGENTS.md calls them merge hotspots). |
| A status write clobbers a concurrent turn's `session.json` | Separate file, single writer (design §3.1); the check-before-mkdir and `renameFile` proofs are in WU2's tests. |
