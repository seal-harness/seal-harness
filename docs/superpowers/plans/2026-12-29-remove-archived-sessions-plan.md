# Implementation plan — remove the Archived session state

<!-- requirements: docs/superpowers/requirements/2026-12-29-remove-archived-sessions-requirements.md (frozen) -->
<!-- design: docs/superpowers/specs/2026-12-29-remove-archived-sessions-design.md (rev 3, design gate PASSED) -->
<!-- branch: feat/remove-archived-sessions -->
<!-- drafted: 2026-12-29 (rev 9 — plan gate rounds 1-8 triage applied) -->

## Gate status

**Design review gate: PASSED 2026-12-29** on design rev 3 (round 1 → 10
findings, round 2 → 6 findings; all triaged and applied — design §0).

**Plan review gate**: rounds 1–8. Feasibility PASS at round 5 on rev 5;
Scope PASS at round 2; Completeness FAIL through round 8 on comment-line
enumerations only. Rounds 5–8 produced **only** comment-line citations (no
substantive defect), which is the gate's stop signal (proportionality check):
the loop stops at rev 9 and implementation begins. Every finding raised in
rounds 1–8 is triaged below.

## Plan-gate triage (rev 8 → rev 9)

| # | Finding | Reviewer | Rev 9 change |
|---|---|---|---|
| 1 | Catch-all `rg` still hits `API.hs:3168` ("exactly as archiving does") and `ListsSnapshot.hs:68` ("recent and archived sessions"); neither was named | Completeness r8 | WU-2 DoD 8 names `:3168`; DoD 3 names `ListsSnapshot.hs:68`; WU-4 DoD 6 notes `Mark.hs:11` is DoD 4's |

## Plan-gate triage (rev 7 → rev 8)

| # | Finding | Reviewer | Rev 8 change |
|---|---|---|---|
| 1 | The catch-all `rg` still hits `src-gateway-types/.../ListsSnapshot.hs:25` (wire-key Haddock lists `@archivedSessions@`); that file was in no scope | Completeness r7 | WU-2 DoD 3 names `:25`; file is in WU-2's scope (already listed) |
| 2 | `TurnEngine.hs` has four memory-archive lines, not two | Completeness r7 | WU-4 DoD 6 text corrected |

## Plan-gate triage (rev 6 → rev 7)

| # | Finding | Reviewer | Rev 7 change |
|---|---|---|---|
| 1 | WU-4 DoD 6's catch-all `rg` can never be empty: `TurnEngine.hs` keeps four memory-archive hits | Completeness r6 | `--glob '!**/Core/TurnEngine.hs'` added (its two archived-state comments are WU-3 DoD 6's) |
| 2 | `Partition.hs`'s archived prose (`:2,7,26,28,35,44-45`) was owned by no DoD and the file was in no scope | Completeness r6 | WU-2 DoD 4 names those lines; `Partition.hs` is already in WU-2's scope |

## Plan-gate triage (rev 5 → rev 6)

| # | Finding | Reviewer | Rev 6 change |
|---|---|---|---|
| 1 | Four `archived` prose sites (`SearchSchema.hs:20,31-38,292`, `Session.hs:454`) unowned by any DoD | Completeness r5 | WU-3 DoD 1 names them; WU-3 DoD 10 and WU-4 DoD 6 add a Haskell catch-all `rg -i archiv` gate |

## Plan-gate triage (rev 4 → rev 5)

| # | Finding | Reviewer | Rev 5 change |
|---|---|---|---|
| 1 | Deleting the six `ApiSessionsSpec` archived tests in WU-1 leaves `doesFileExist`/`insertTabH`/`snapshotTabs`/`BoundSession`/`Tab` unused → `-Werror` | Feasibility r4 | WU-1 DoD 3 says the imports go too |
| 2 | `Session.hs:74` imports `ArchivedScope (..)` (only `enumerateScope`/`renderArchived` use it), and `renderArchived` lives in `Session.hs:817`, not `SearchSchema` | Feasibility r4 | WU-3 DoD 1 corrected |
| 3 | WU-4's grep still finds `API.hs:544` (`listArchivedSessions`) and `:735` (`updateSessionArchived`) in comments | Feasibility r4 | WU-2 DoD 8 names `:735-736`, and `:541-545` covers `:544` |
| 4 | `API.hs:505,541-545,3178` comments, `Broadcast.hs:145` literal, `fixtures.ts:20` "four archived" not cited by number | Completeness r4 | WU-2 DoD 8, WU-2 DoD 3 (`:145`), WU-6 DoD 7 |

## Plan-gate triage (rev 3 → rev 4)

| # | Finding | Reviewer | Rev 4 change |
|---|---|---|---|
| 1 | `ApiSessionsSpec.hs:466-502` asserts `/api/sessions` is `[]` after a session carries the marker — fails the moment WU-1 stops filtering, but the test was only deleted in WU-2 (and `ApiSessionsSpec` was not in WU-1's file scope) | Feasibility r3 | **WU-1 owns `test/Seal/Gateway/ApiSessionsSpec.hs`**: the six archived-route tests are deleted there and the "marker session is listed by `/api/sessions`" test is added there |
| 2 | `TabsSpec.hs:13`'s `sessionArchivedMarkerPath` import becomes unused as soon as WU-1 deletes the archived case → `-Werror` build failure at WU-1, deferred to WU-4 | Feasibility r3 | WU-1 DoD 2 removes the import from `TabsSpec.hs` in the same WU |
| 3 | `SESSION_MANAGE`'s own `toInSchema` `archived` property (`Session.hs:1127-1130`) is hand-written and separate from `searchInputProperties` — no plan item named it, so Done-when 5 would still fail | Completeness r3 | WU-3 DoD 1 now names `:1127-1130`; DoD 7 adds a test that `sessionManageOp`'s `toInSchema` has no `archived` property |

Earlier triage (still in force, rev 1–3): behaviour before definitions (defs
deleted last, WU-4); frontend core + UI in one WU (WU-5, because `tsconfig`
includes all of `src`); verification commands that run the tests they claim
(`npm run test`, `test:browser`, `make check`, `make coverage`, `cabal test`);
the `rg` DoD narrowed with `--glob '!**/styles/seal.css'`; the `handleList`
refusal, non-boolean `archived`, the 404 routes and the stale-marker survival
each have a named test; `make e2e` is a hand-run recorded in the PR.

## What this builds

Delete the Archived session state everywhere: the `<sessionDir>/archived`
marker file and its store helpers, the two HTTP routes, the `archivedSessions`
wire key, the rail's Archived group and footer row, the transcript viewer's
Archive button / Archived pill / read-only notice / stop-before-archiving
dialog, and the `archived` option on `SESSION_MANAGE list` / `search`. A
caller that still sends `archived` (any value type) gets a named refusal, never
a silent inversion. Old marker files on disk are ignored, never deleted.

## Order

`WU-1 → WU-2 → WU-3 → WU-4 → WU-5 → WU-6 → WU-7` — **each WU leaves the tree
compiling and its own tests green.**

Why this order:

- **Behaviour before definitions.** WU-1 changes what `listSessions` and
  `ensureTabUnlessClosed` do while `listArchivedSessions` /
  `updateSessionArchived` / `sessionArchivedMarkerPath` still exist (an
  exported unused function is not a `-Werror` error; an unused *import* is, so
  each WU removes its own imports). WU-2 drops the gateway callers, WU-3 the
  opcode callers, and WU-4 then deletes the definitions. After WU-4 a
  `grep` over `src test src-test-harness` finds none of the three.
- **The frontend is one WU.** `tsconfig.json` includes all of `src`, so a
  half-removed `Lists.archivedSessions` or a deleted `archive.ts` breaks `tsc`
  for files the same change has not reached. Core + UI land together (WU-5).
- **A test that would go red moves with the change that makes it red**: the
  `ApiSessionsSpec` archived-route tests and the `TabsSpec` archived case are
  WU-1's, not WU-2's.

---

## WU-1 — Store + tabs: the marker is no longer read or honoured

**Depends on**: none
**DoD**
1. `listSessions` no longer checks for `<sessionDir>/archived`; a session dir
   carrying one is returned. New `StoreSpec` test: valid `session.json` + an
   `archived` marker file → `listSessions` includes it, and `doesFileExist`
   of the marker is still `True` afterwards.
2. `Seal.Tabs.ensureTabUnlessClosed` consults only `readSessionMark` /
   `markAllowsTab`; the `sessionArchivedMarkerPath` import and any import only
   it needed go. `TabsSpec`'s "opens no tab for an archived session" case is
   gone **and `sessionArchivedMarkerPath` leaves `TabsSpec.hs:13`'s import
   list in this WU**; the mark cases stay.
3. `ApiSessionsSpec`'s six archived-route tests (`:371,466,504,527,553,560`)
   are deleted (they assert the removed behaviour) and one new test is added:
   `GET /api/sessions` lists a session dir carrying an `archived` marker file.
   (The two routes still exist in this WU; WU-2 removes them and adds the 404
   test.) The imports those tests were the only users of come out too
   (`doesFileExist`, `insertTabH`, `snapshotTabs`, `BoundSession`, `Tab` — check
   each against the remaining file under `-Werror`).
4. `listSessions`' Haddock (`Store.hs:204-208`) no longer says "non-archived"
   or "returned by `listArchivedSessions`"; `Tabs.hs:171-173` likewise.
5. `listArchivedSessions` / `updateSessionArchived` / `sessionArchivedMarkerPath`
   **still exist** (callers remain until WU-2..WU-4).
6. `cabal build all` and `cabal test` green; `hlint` no hints.

**File scope**
- `src/Seal/Session/Store.hs`
- `src/Seal/Tabs.hs`
- `test/Seal/Session/StoreSpec.hs`
- `test/Seal/TabsSpec.hs`
- `test/Seal/Gateway/ApiSessionsSpec.hs`

---

## WU-2 — Gateway + wire: routes, snapshot key, partition field

**Depends on**: WU-1
**DoD**
1. `GET /api/sessions/archived` and `PUT /api/sessions/:id/archived` are gone
   from `dispatchApi`, from `Seal.Gateway.Types.Route` (ctors, `routeMeta`,
   `Constructed`), from `OpenApi.openApiMeta` and from `DispatchRoutes`; a new
   test asserts both answer **404**.
2. `handleSessionArchived` and `parseArchivedFlag` are gone; `parseEnabledFlag`'s
   "Mirrors 'parseArchivedFlag'" comment is reworded; `API.hs` no longer
   imports `listArchivedSessions` / `updateSessionArchived`.
3. `ListsSnapshotWire` has no `lswArchivedSessions`; its record Haddock and
   wire-key comment (`src-gateway-types/Seal/Gateway/Types/ListsSnapshot.hs:25`)
   no longer list `@archivedSessions@`; `buildListsSnapshot` emits no
   `archivedSessions`, no longer calls `listArchivedSessions`, and its log line
   drops `archived=` (and its comment at `ListsSnapshot.hs:68`, "at most
   'sentSessionLimit' recent and archived sessions"); `listsStatusFrame` emits
   no `archivedSessions` (`Broadcast.hs:145`); `Broadcast.hs:6,177` comments
   fixed.
4. `PartitionedSessions` has no `psArchivedSessions`; `partitionSessions ::
   TabList -> [SessionMeta] -> PartitionedSessions`; `ListsSnapshot` and
   `PartitionSpec` use two args; the property test is over two outputs. The
   module header and field Haddocks (`Partition.hs:2,7,26,28,35,44-45`) are
   rewritten to describe two lists.
5. `ApiRouteSpec.expectedRouteCount` is 95 and passes; `DispatchRoutesSpec`
   passes.
6. `ApiListsSpec`: the two archived-partition tests and the
   `archivedSessions` key assertion go.
7. `ApiPreambleSpec`: "already-archived session … mark" becomes "a marked
   session"; its `updateSessionArchived` import goes.
8. `API.hs`'s comments that name archived or the deleted symbols are
   rewritten: `:505` (the `/api/lists` description), `:541-545` (`GET
   /api/sessions` is not "non-archived"; no `listArchivedSessions`), `:735-736`
   ("Persists via 'updateSessionArchived'"), `:748` ("beside `archived`"),
   `:3165`, `:3168` ("exactly as archiving does") and `:3178` (the mark
   handler's `{"archived": false}` comparison).
9. `cabal build all` and `cabal test` green; `hlint` no hints.

**File scope**
- `src-gateway-types/Seal/Gateway/Types/Route.hs`
- `src-gateway-types/Seal/Gateway/Types/ListsSnapshot.hs`
- `src/Seal/Gateway/API.hs`
- `src/Seal/Gateway/OpenApi.hs`
- `src/Seal/Gateway/DispatchRoutes.hs`
- `src/Seal/Gateway/ListsSnapshot.hs`
- `src/Seal/Gateway/Broadcast.hs`
- `src/Seal/Tabs/Partition.hs`
- `test/Seal/Gateway/ApiRouteSpec.hs`
- `test/Seal/Gateway/ApiListsSpec.hs`
- `test/Seal/Gateway/ApiSessionsSpec.hs`
- `test/Seal/Gateway/ApiPreambleSpec.hs`
- `test/Seal/Tabs/PartitionSpec.hs`

---

## WU-3 — Session opcodes: drop the archived option, refuse it, fix descriptions

**Depends on**: WU-1 (the `archived` marker no longer filters anything)
**DoD**
1. `ArchivedScope`, `ssiArchived`, `parseArchived`, the `archived`
   echo/recorded pairs, the `"archived"` entry in `searchInputProperties` and
   in `expectedShape` are gone from `Seal.ISA.Ops.Session.SearchSchema`;
   `renderArchived` (`Session.hs:817-820`) and the `ArchivedScope (..)` import
   in `Session.hs:74` go from `Seal.ISA.Ops.Session`; and the hand-written
   `fromText "archived"` property in `sessionManageOp`'s own `toInSchema`
   (`Session.hs:1127-1130`) is removed. The module-header and comment prose
   in the same two files goes with them: `SearchSchema.hs:20,31-38,101-110,265-292`
   and `Session.hs:454,556`.
2. `parseSearchInput` refuses **any presence** of an `archived` key
   (`lookupKey v "archived"`, not truthiness — a non-boolean value too) with
   `Left "search: the archived option was removed — every session is
   searched"`. `authorizeSearchInput` → `parseSearchInput`, so `SESSION_MANAGE
   search` and `SESSION_SEARCH` both refuse.
3. `handleList` refuses a present `archived` key with `OpResult [TrpText "list:
   the archived option was removed; re-run without it to list every session"]
   True (object [])`; with no `archived` key it lists `listSessions paths` and
   records no `"archived"` key.
4. `enumerateScope` is inlined to `listSessions paths`; `handleSearch` records
   no archived filter; `Session.hs` no longer imports `listArchivedSessions`.
5. Legacy `SESSION_LIST`/`SESSION_SEARCH` schemas and descriptions,
   `manageDescription`, and `sessionSendOp`'s description no longer mention
   `archived` (`Session.hs:1217,1367-1373,1403,1762,1772`); `Session.hs:576`'s
   "genuinely-archived child" clause is reworded.
6. `Seal.Core.TurnEngine.hs:700,807` comments describe only the mark.
7. `Wu5Spec`: the `archived=true` search test becomes a refusal test, **plus a
   non-boolean value (`"both"`)**; the desc assertion loses `archived`; **new**
   tests for `SESSION_MANAGE list` with `archived` (refused, `orIsError = True`)
   and without (lists every session), and for `sessionManageOp`'s `toInSchema`
   having no `archived` property.
   `SearchFilterSpec`: the `ArchivedScope`/`parseArchived` cases become "an
   `archived` key is rejected".
8. `test/fixtures/session-search/seed.sh`: class 101 is an ordinary session
   (no `touch archived`, no `archived=both` line); `Wu6Spec` passes.
9. `cabal build all` and `cabal test` green; `hlint` no hints.
10. `rg -n -i archiv src/Seal/ISA/Ops/Session.hs src/Seal/ISA/Ops/Session/SearchSchema.hs`
    returns nothing.

**File scope**
- `src/Seal/ISA/Ops/Session/SearchSchema.hs`
- `src/Seal/ISA/Ops/Session.hs`
- `src/Seal/Core/TurnEngine.hs` (comments only)
- `test/Seal/ISA/Ops/Session/SearchFilterSpec.hs`
- `test/Seal/ISA/Ops/Session/Wu5Spec.hs`
- `test/Seal/ISA/Ops/Session/Wu6Spec.hs`
- `test/fixtures/session-search/seed.sh`

---

## WU-4 — Delete the definitions (last)

**Depends on**: WU-2, WU-3 (no callers left)
**DoD**
1. `grep -rn "listArchivedSessions\|updateSessionArchived\|sessionArchivedMarkerPath" src test src-test-harness`
   returns nothing after this WU.
2. `sessionArchivedMarkerPath` is gone from `Seal.Config.Paths` and from
   `Seal.Session.Store`'s import/re-export list.
3. `listArchivedSessions` and `updateSessionArchived` are gone from
   `Seal.Session.Store`.
4. `Seal.Session.Mark`'s Haddock ("beside `archived`") and
   `Seal.Config.Paths.sessionMarkPath`'s ("Beside 'sessionArchivedMarkerPath'")
   no longer mention the removed marker; `Store.hs:306`'s
   "`updateSessionArchived`" line goes.
5. `cabal build all` and `cabal test` green; `hlint` no hints.
6. Catch-all: `rg -n -i archiv src src-gateway-types src-chat-channels src-test-harness --glob '!**/Memory/**' --glob '!**/Ops/Memory.hs' --glob '!**/Channels/Chat/ToolRender.hs' --glob '!**/Audit/Predicate.hs' --glob '!**/Agent/Loop.hs' --glob '!**/Ops/Agent.hs' --glob '!**/Core/Backends.hs' --glob '!**/Core/TurnEngine.hs'`
   returns nothing — only the memory system's own archive remains.
   `Seal.Session.Mark`'s "exactly how @archived@ works" (`Mark.hs:11`) is
   WU-4 DoD 4's.
   `TurnEngine.hs` is excluded because its four memory-archive lines
   (`memoryArchiveOp` at `:339,:1903`, `OpName "MEMORY_ARCHIVE"` at `:383,:2006`)
   stay; its two archived-state comments are WU-3 DoD 6's. (The
   chat-channel client's `GET /api/sessions` Haddock at
   `src-chat-channels/Seal/Channels/Chat/HttpClient.hs:269` ("non-archived")
   is in this sweep and is fixed here.)

**File scope**
- `src/Seal/Config/Paths.hs`
- `src/Seal/Session/Store.hs`
- `src/Seal/Session/Mark.hs` (Haddock only)
- `src-chat-channels/Seal/Channels/Chat/HttpClient.hs` (Haddock, `:269`)
- `test/Seal/Session/StoreSpec.hs` (only if the import list needs it)

---

## WU-5 — Frontend (core + UI together): no archive state, no archive UI

**Depends on**: WU-2 (the wire key is gone from the gateway)
**DoD**
1. `frontend/src/core/sessions/archive.ts`, `archive.test.ts`,
   `ui/session/ArchivedNotice.tsx`, `ui/session/StopArchiveDialog.tsx` are
   deleted; `oxlint.config.ts:118` no longer names `archive.ts`.
2. `core/sessions/list.ts`: `isArchived`, `SessionGroups.archived`, the
   `archived:` arm and the archived arm of `noSessions` go.
   `core/api/sessions.ts`: `setArchived` gone.
   `core/wire/session.ts`: `Lists` has no `archivedSessions`, decoder, and
   `findSession` over two lists. `core/wire/stream.ts`: no `archivedSessions`.
   `core/sessions/mark.ts`: `applyMarks` over two lists; the
   "shaped like `createArchive`" comment rewritten.
   `core/sessions/navigation.ts`: comments fixed.
3. `PageHead`: no Archive button, pill, `Ring`, `ArchiveControl`, dialog,
   `archiveProblem`, `archiveButton`/`asking`; the pill starts at
   `offlineSince && …`; comments at `:41,:130` fixed.
4. `SessionPage`: no `createArchive`/`archiveState`/`archived`; `sendAgain`,
   `cont`, the setup panel, the model-picker `extra` and `AgentsPanel.archived`
   unconditional; `Composer` gets no `readOnly`.
5. `Composer`: `readOnly` prop and archived copy gone. `AgentsPanel`: `archived`
   prop gone; comments at `:18-19` fixed.
6. `SessionRail`: no Archived group, no `Archived (n)` button, no
   `archivedOpen`/`archivedHead`; `Group`'s `headRef` prop and the `Ref` import
   gone; `none` counts four lists; comments at `:62,:304` fixed.
7. `HarnessPage.tsx:168` hint becomes "Ends the harness's processes. The
   session and its transcript stay on disk and remain in the session list.";
   `HarnessPage.test.tsx` asserts it and that "archive" is absent.
8. Stale comments dropped: `FailureRow.tsx:36,38`, `core/transcript/origin.ts:51`,
   `core/api/tabs.ts:26`, `styles/app.css:164`.
9. Unit tests updated: `core/sessions/{list,mark,navigation,liveLists}.test.ts`,
   `core/wire/{session,stream}.test.ts`, `core/harness/tabs.test.ts`,
   `ui/shell/{SessionRail,SessionRail.browser}.test.tsx`,
   `ui/session/AgentsPanel.test.tsx`, `ui/harness/HarnessPage.test.tsx`.
   Green: `npm --prefix frontend run test` (core + ui),
   `npm --prefix frontend run test:browser` (Chromium + WebKit),
   `npm --prefix frontend run lint`, `npx tsc --noEmit` from `frontend/`.
10. `rg -n -i archiv frontend/src --glob '!**/styles/seal.css'` returns only the
    file-archive copy (`ui/files/DownloadConfirm.tsx:52`,
    `ui/files/FileView.test.tsx:91`, `core/files/preview.test.ts:17`).

**File scope**
- `frontend/src/core/sessions/archive.ts` (delete)
- `frontend/src/core/sessions/archive.test.ts` (delete)
- `frontend/src/ui/session/ArchivedNotice.tsx` (delete)
- `frontend/src/ui/session/StopArchiveDialog.tsx` (delete)
- `frontend/src/core/sessions/list.ts`, `list.test.ts`, `mark.ts`, `mark.test.ts`,
  `navigation.ts`, `navigation.test.ts`, `liveLists.test.ts`
- `frontend/src/core/api/sessions.ts`, `tabs.ts`
- `frontend/src/core/wire/session.ts`, `session.test.ts`, `stream.ts`, `stream.test.ts`
- `frontend/src/core/harness/tabs.test.ts`
- `frontend/src/core/transcript/origin.ts`
- `frontend/src/ui/session/PageHead.tsx`, `SessionPage.tsx`, `Composer.tsx`,
  `AgentsPanel.tsx`, `AgentsPanel.test.tsx`, `FailureRow.tsx`
- `frontend/src/ui/shell/SessionRail.tsx`, `SessionRail.test.tsx`,
  `SessionRail.browser.test.tsx`
- `frontend/src/ui/harness/HarnessPage.tsx`, `HarnessPage.test.tsx`
- `frontend/src/styles/app.css`
- `frontend/oxlint.config.ts`

---

## WU-6 — e2e specs and visual fixtures

**Depends on**: WU-5
**DoD**
1. `e2e/03-new-app.spec.ts`: both archive tests gone, nothing else changed.
2. `e2e/10-same-facts.spec.ts`: `headButtons` drop `'Archive'`; the
   `archived:` test gone.
3. `e2e/12-claims.spec.ts`: the "Archived goes once restored" test and its
   claim-table row gone.
4. `e2e/28-shell.spec.ts`: the archived-and-restored unread test gone.
5. `e2e/29-session-mark.spec.ts`: new test — read a session, mark it Done (its
   tab closes), send it a message (it reactivates), its rail row shows `Idle`
   and not `Idle, unread`.
6. `e2e/sameFacts.ts`: no `Archived` arm in `markForPill`; doc mentions fixed.
7. `e2e/visual/fixtures.ts`: no `archivedSessions`, no `s-arch*` sessions;
   `NO_SESSIONS` has no key; the "four archived" comment (`:20`) fixed.
8. `npm --prefix frontend run lint` clean over `e2e`; `npx tsc --noEmit` does
   not cover `e2e` (`tsconfig.json` includes `src` only), and the e2e job is
   disabled in CI (`gate.yml:330`), so the changed specs are run **by hand**
   with `make e2e` where a gateway binary can be built, and the PR records what
   ran and what did not.

**File scope**
- `frontend/e2e/03-new-app.spec.ts`
- `frontend/e2e/10-same-facts.spec.ts`
- `frontend/e2e/12-claims.spec.ts`
- `frontend/e2e/28-shell.spec.ts`
- `frontend/e2e/29-session-mark.spec.ts`
- `frontend/e2e/sameFacts.ts`
- `frontend/e2e/visual/fixtures.ts`

---

## WU-7 — Docs, gates, PR

**Depends on**: WU-1..WU-6
**DoD**
1. The requirements, design and plan documents are committed.
2. `make check` green (Haskell build + tests + hlint; frontend lint + vitest;
   agent-copy drift) **and** `npm --prefix frontend run test:browser` green.
3. `make coverage` meets `.coverage-thresholds.json` (deleting the fully
   covered `archive.ts` must not drop `frontend-core` below 90/76/86/86 or
   `frontend-ui` lines below 17; add tests rather than lower a threshold).
4. `frontend/e2e/visual/differences.md` is regenerated by a **Linux**
   `npm run test:visual` and committed. This machine is darwin and the run
   aborts on any Chromium but the references'. Route: add
   `frontend/e2e/visual/differences.md` to the `Visual check` job's artifact
   `path:` (`gate.yml:362-369`) so the file is retrievable; push; let the job
   regenerate and fail on drift; download the artifact; commit. If no Linux run
   can be obtained the PR stays draft and says so in *How this was verified*.
5. Self-reflect learnings committed (if any).
6. Draft PR opened with the template, `Closes #<issue>`, and the defaults
   taken from the requirements' flagged-issues block listed in the body.

**File scope**
- `docs/superpowers/requirements/2026-12-29-remove-archived-sessions-requirements.md`
- `docs/superpowers/specs/2026-12-29-remove-archived-sessions-design.md`
- `docs/superpowers/plans/2026-12-29-remove-archived-sessions-plan.md`
- `.github/workflows/gate.yml` (the artifact `path:` line)
- `frontend/e2e/visual/differences.md`

---

## Risks and mitigations

| Risk | Mitigation |
|---|---|
| A caller silently gets the wrong session set when `archived` is dropped | WU-3 refuses any presence of the key (non-boolean included) on `list` and `search`, with a test for each |
| A stray `archived` marker file on disk is lost or still filters a session | Never deleted; WU-1's `StoreSpec` test + `ApiSessionsSpec` `/api/sessions` test pin it |
| A WU leaves the tree uncompilable (`-Werror`, unused imports, `tsc`) | Behaviour before definitions (WU-4 last); each WU removes its own imports (`TabsSpec.hs:13` in WU-1); frontend core+UI in one WU (WU-5); `Ring` / `headRef` deleted with their last users |
| A test goes red at the WU before its subject is deleted | A test that asserts the removed behaviour moves with the change that breaks it (WU-1 owns the `ApiSessionsSpec` archived tests and the `TabsSpec` case) |
| `DispatchRoutesSpec` / `ApiRouteSpec` drift | WU-2 moves both tables and the 97→95 count together |
| `differences.md` drift fails CI | WU-7 DoD 4; the artifact line makes the regenerated file retrievable |
| Coverage thresholds drop when a covered file is deleted | WU-7 DoD 3 runs `make coverage`; add tests, never lower a threshold |
| e2e changes unverified | WU-6 DoD 8 says `make e2e` is a hand-run and the PR records what ran |
| `seal.css` comment drift | Left untouched (design §2.8); the `cmp` gate with the fixture stays green |
