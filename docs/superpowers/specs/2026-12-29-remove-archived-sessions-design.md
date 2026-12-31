# Remove the Archived session state — Design

**Status**: rev 3 (design review gate round 2 triage applied)
**Branch**: feat/remove-archived-sessions
**Requirements**: `docs/superpowers/requirements/2026-12-29-remove-archived-sessions-requirements.md` (frozen)

## 0. Triage log

### Round 1 (design rev 1 → rev 2)

| # | Finding | Reviewer | Bucket | Action |
|---|---|---|---|---|
| 1 | `oxlint.config.ts:118` names `src/core/sessions/archive.ts` in the exact-file allow-list | PM, CTO | IN SCOPE | §1 + §2.7 |
| 2 | `e2e/sameFacts.ts:218` keeps an `Archived` pill arm; `styles/app.css:164` says "archived sessions" | PM | IN SCOPE | §1 comment row |
| 3 | "unread coverage is in 29-session-mark" was false | PM, CTO | IN SCOPE | §2.10 corrected + one new test |
| 4 | "an archived-only rail was never reachable" unargued | PM | CONSTRAINT CORRECTION | §2.8 says why |
| 5 | `core/sessions/mark.ts:11,14` comment dangles | PM | IN SCOPE | §1 comment row |
| 6 | §2.6 misstated what a stale `archived` caller gets (inversion) | Security | IN SCOPE | §2.6 rewritten to refuse |
| 7 | visual gate left as an unowned "CI step" | Security | IN SCOPE | §2.9 |
| 8 | Done-when 6 (stale marker ignored) had no test | CTO | IN SCOPE | §2.10 |
| 9 | `core/sessions/navigation.ts:3,10,30` comments | CTO | IN SCOPE | §1 comment row |
| 10 | darwin block is `reference/<platform>`, not `setup.ts` | CTO | IN SCOPE | §2.9 |

### Round 2 (design rev 2 → rev 3)

| # | Finding | Reviewer | Bucket | Action |
|---|---|---|---|---|
| 11 | `list` refusal rule (`boolField … == Just True`) lets a non-boolean `archived` (`"both"`, `null`) through → still an inversion | Security | IN SCOPE | §2.6: presence on the raw object via `lookupKey`; test with a non-boolean value |
| 12 | Refusal text "…every session is listed" contradicts `orIsError = True` with an empty body | Security | IN SCOPE | §2.6: "list: the archived option was removed; re-run without it to list every session" |
| 13 | `differences.md` is not in the CI artifact, so "fetch it from the run" is not performable | Security | IN SCOPE | §2.9: add the file to the artifact's `path:` in `gate.yml` |
| 14 | e2e specs change with no automated gate (e2e job is `if: false`; `make check` runs neither visual nor e2e) | Security, Completeness | IN SCOPE | §2.10 names `make e2e` as a manual run to record in the PR; unverified is stated, never implied |
| 15 | §1 comment row incomplete (Store/Tabs/API/Broadcast/TurnEngine haddocks; `AgentsPanel.tsx:18-19`; `PageHead.tsx:41,130`; `SessionRail.tsx:62,304`) | Security, Designer | IN SCOPE | §1 comment row extended |
| 16 | Destroy-harness hint: replacement wording unspecified, no test | Designer | IN SCOPE | §2.7: literal sentence + assertion in `HarnessPage.test.tsx` |
| 17 | Removing the Archived pill leaves `Ring` (`PageHead.tsx:114`) unused → `tsc` fails under `noUnusedLocals` | Designer | IN SCOPE | §2.7: delete `Ring`; §2.8: delete `headRef` prop and the `Ref` import |
| 18 | 100-row recent cap now covers the formerly-archived population | Designer | PRE-EXISTING | §3 note; the cap is unchanged and `/api/sessions` still lists everything |
| 19 | WU/partition order: definitions must go last (see plan) | Completeness, Feasibility | IN SCOPE | applied to the plan, not here |

## 1. What is being removed

The Archived state is a marker file `<sessionDir>/archived` with plumbing in
five layers. Every piece below goes; nothing replaces it. The session mark
(`active` / `on_hold` / `done` / `abandoned`, `<sessionDir>/mark`) is the only
per-session filing state and is unchanged.

| Layer | Piece | File |
|---|---|---|
| Paths | `sessionArchivedMarkerPath` | `src/Seal/Config/Paths.hs:296` |
| Store | marker check in `listSessions` | `src/Seal/Session/Store.hs:220-223` |
| Store | `listArchivedSessions` | `src/Seal/Session/Store.hs:231-246` |
| Store | `updateSessionArchived` | `src/Seal/Session/Store.hs:286-298` |
| Tabs | archived half of `ensureTabUnlessClosed` | `src/Seal/Tabs.hs:180-186` |
| Partition | `psArchivedSessions` field + 3rd param | `src/Seal/Tabs/Partition.hs:29,49-56` |
| Wire | `lswArchivedSessions` + `"archivedSessions"` key | `src-gateway-types/Seal/Gateway/Types/ListsSnapshot.hs:30,45` |
| Snapshot | `listArchivedSessions` call + archived JSON + keep-limit | `src/Seal/Gateway/ListsSnapshot.hs:65-97` |
| Broadcast | `"archivedSessions"` in `listsStatusFrame` | `src/Seal/Gateway/Broadcast.hs:145` |
| Route spec | `RouteSessionsArchived`, `RouteSessionArchived` (ctor, `routeMeta`, `Constructed`) | `src-gateway-types/Seal/Gateway/Types/Route.hs:98,106,220,228,323,331` |
| OpenAPI | two `openApiMeta` arms | `src/Seal/Gateway/OpenApi.hs:93,101` |
| Dispatch | `GET /api/sessions/archived`, `PUT /api/sessions/:id/archived` | `src/Seal/Gateway/API.hs:554-559,739-745` |
| Dispatch | `handleSessionArchived`, `parseArchivedFlag` | `src/Seal/Gateway/API.hs:3151-3161,3486-3493` |
| Dispatch table | two rows | `src/Seal/Gateway/DispatchRoutes.hs:103,114` |
| Session ops | `archived` field in `handleList` / `handleSearch`, `enumerateScope`, legacy shim schemas/descs, `SESSION_SEND`'s "unless it is archived" | `src/Seal/ISA/Ops/Session.hs:424-439,556-563,1367-1404,1762,1772` |
| Search schema | `ArchivedScope`, `ssiArchived`, `parseArchived`, `"archived"` property, echo/recorded keys | `src/Seal/ISA/Ops/Session/SearchSchema.hs` |
| Route count | `expectedRouteCount` 97 → 95 | `test/Seal/Gateway/ApiRouteSpec.hs:17` |
| Frontend core | `createArchive` (`core/sessions/archive.ts` + test) | delete |
| Frontend core | `isArchived`, `SessionGroups.archived`, `groupSessions` archived arm, `noSessions` | `core/sessions/list.ts` |
| Frontend core | `setArchived` | `core/api/sessions.ts:63` |
| Frontend core | `Lists.archivedSessions`, decoder, `findSession` | `core/wire/session.ts` |
| Frontend core | `archivedSessions` in the stream decoder + `applyMarks` | `core/wire/stream.ts`, `core/sessions/mark.ts` |
| Frontend UI | `ArchivedNotice.tsx`, `StopArchiveDialog.tsx` | delete |
| Frontend UI | Archive button, Archive pill, `Ring`, `ArchiveControl`, dialog wiring | `ui/session/PageHead.tsx:114,151,201` |
| Frontend UI | `createArchive`, `archived`, read-only/`sendAgain`/`cont`/setup gating, `ArchivedNotice` | `ui/session/SessionPage.tsx` |
| Frontend UI | `archived` prop → Stop/Send again always offered | `ui/session/AgentsPanel.tsx` |
| Frontend UI | `readOnly` prop + archived copy | `ui/session/Composer.tsx` |
| Frontend UI | Archived group + `Archived (n)` footer row + `archivedHead` + `Group`'s `headRef` prop | `ui/shell/SessionRail.tsx:115-131,243-344` |
| Frontend UI | hint wording "archives its session" → §2.7's sentence | `ui/harness/HarnessPage.tsx:168` |
| Frontend lint | `oxlint.config.ts:118` names `src/core/sessions/archive.ts` in the exact-file allow-list | drop the dead filename (keep `status.ts`, `load.ts`) |

**Comments and Haddocks that name the removed state** (comment-only; every
one is a false statement once the code goes):

- `src/Seal/Session/Store.hs:204-208` (`listSessions` Haddock: "non-archived",
  "returned by `listArchivedSessions`"), `:306` ("the same property
  `updateSessionArchived` has")
- `src/Seal/Session/Mark.hs:5,11` ("beside `archived`"), `Seal.Config.Paths.sessionMarkPath`'s
  "Beside 'sessionArchivedMarkerPath'"
- `src/Seal/Gateway/API.hs:505,541-545,748,3165,3178`; `src/Seal/Gateway/Broadcast.hs:6,177`;
  `src/Seal/Gateway/ListsSnapshot.hs:68`; `src/Seal/Tabs.hs:171-173`
- `src/Seal/Core/TurnEngine.hs:700,807` ("archived/mark check", "archived, or marked")
- `src/Seal/ISA/Ops/Session.hs:576` ("would hide a genuinely-archived child's state")
- `frontend/src/ui/session/FailureRow.tsx:36,38`, `core/transcript/origin.ts:51`,
  `core/api/tabs.ts:26`, `core/sessions/mark.ts:11,14` ("shaped like `createArchive`"),
  `core/sessions/navigation.ts:3,10,30`, `styles/app.css:164`, `e2e/sameFacts.ts:32,42`
  and `:218`'s `pill.startsWith('Archived')` arm
- `frontend/src/ui/session/PageHead.tsx:41` ("Whether the session is archived…"),
  `:130` ("even in an archived session"); `ui/session/AgentsPanel.tsx:18-19`;
  `ui/shell/SessionRail.tsx:62` ("Recent, Archived"), `:304` ("the Archived button below them")

## 2. Decisions

### 2.1 An old `archived` marker file on disk is ignored, never deleted

`listSessions` stops reading `<sessionDir>/archived`; nothing else looks at it.
A session directory left over from before this change simply lists as an
unmarked (`active`) session. The file is not removed by any code path
(requirements: out of scope). `listSessions` keeps its `doesFileExist
session.json` check.

### 2.2 `ensureTabUnlessClosed` keeps the mark half only

`Seal.Tabs.ensureTabUnlessClosed` drops its `doesFileExist
sessionArchivedMarkerPath` and the `Seal.Config.Paths` / `System.Directory`
imports it needed only for that; it becomes `if not (markAllowsTab mark) then
pure () else ensureTabForSession tabsH kind sid`. The function name stays (16
call sites) and its Haddock says "marked on_hold / done / abandoned".
`Seal.TabsSpec.hs:47-51`'s "opens no tab for an archived session" case goes;
the mark cases stay.

### 2.3 `partitionSessions` loses its third argument and third output

```haskell
partitionSessions :: TabList -> [SessionMeta] -> PartitionedSessions
```
`PartitionedSessions` has two fields (`psTabSessions`, `psRecentSessions`).
`limitSessions` is unchanged. Its only callers are `ListsSnapshot.hs:66` and
`PartitionSpec.hs`.

### 2.4 The lists snapshot has no `archivedSessions` key

`ListsSnapshotWire` drops `lswArchivedSessions`; `toJSON` drops the key;
`listsStatusFrame` drops `"archivedSessions"`; the `[lists]` log line drops
`archived=`. The frontend `Lists` type drops `archivedSessions` and the decoder
stops requiring it — a **newer frontend against an older server** ignores the
extra key (decode is field-driven), and an **older frontend against a newer
server** fails `lists` decode. That is the same direction the repo takes for
every removed key, and the frontend is embedded in the binary
(`Seal.Gateway.Embedded`), so a split pair exists only mid-development.

### 2.5 The two HTTP routes are deleted, not stubbed

`GET /api/sessions/archived` and `PUT /api/sessions/:id/archived` go from
`dispatchApi`, from `Route.hs` (ctor + `routeMeta` + `Constructed`),
`OpenApi.hs`, and `DispatchRoutes.dispatchRoutes`. Neither shape is shadowed by
any surviving arm (no other 3-segment `GET api/sessions/…`; every
`PUT api/sessions/:id/…` arm has a literal 4th segment), so both fall to the
gateway's 404 catch-all. `ApiRouteSpec.expectedRouteCount` goes `97 → 95`.

`handleSessionArchived` and `parseArchivedFlag` are deleted; `parseEnabledFlag`'s
"Mirrors 'parseArchivedFlag'" comment is reworded. `knownUndeclared` in
`DispatchRoutesSpec` contains neither route and stays untouched.

### 2.6 `SESSION_MANAGE list` / `search` lose the `archived` option, and a caller that still sends it is told

Dropping the filter is not neutral: today `search` with `archived: true`
returns only archived sessions; afterwards it would return every session, and
`list` with `archived: true` would return the *unarchived* list. A caller
asking for "archived only" would silently receive the opposite — the
dishonesty `SearchSchema`'s own header ("Reject versus clamp") exists to
prevent. So the option is removed **and refused**:

- **Presence, not truthiness.** The rule is "the input carries an `archived`
  key", read from the raw object (`lookupKey v "archived"`). Not
  `boolField … == Just True`: a model echoing the old enum
  (`{"archived":"both"}`, `{"archived":null}`) must be refused too, and
  `boolField` returns `Nothing` for a non-boolean.
- `SearchSchema.parseSearchInput`: after the existing parsing, a present
  `archived` key → `Left "search: the archived option was removed — every
  session is searched"`. `authorizeSearchInput` calls `parseSearchInput`, so
  `SESSION_MANAGE search` and `SESSION_SEARCH` both refuse it.
- `Session.handleList`: a present `archived` key → `OpResult [TrpText "list:
  the archived option was removed; re-run without it to list every session"]
  True (object [])` — the shape every other validation refusal in that module
  uses. `SESSION_LIST` shares `handleList`.
- Everything else archived goes: `ArchivedScope`, `ssiArchived`,
  `parseArchived`, the `"archived"` entries in `searchInputProperties` and
  `expectedShape`, `renderArchived` and its echo/recorded pairs,
  `enumerateScope` (inlined as `listSessions paths`), the `"archived"` key in
  `handleList`'s `orRecorded`, the `archived` property in the legacy
  `SESSION_LIST`/`SESSION_SEARCH` schemas and their descriptions, and
  `manageDescription`'s `" archived is active|archived|both."`.
- `SESSION_SEND`'s description loses "unless it is archived"
  (`Session.hs:1762,1772`).
- `matchesFilters` is untouched (it never saw archived).

### 2.7 Frontend: the archive state machine, the notice and the dialog are deleted

`core/sessions/archive.ts` and its test are deleted; `oxlint.config.ts:118`
loses the filename.

`PageHead`: `ArchiveControl`, the Archive pill, the Archive button, the
`StopArchiveDialog`, `archiveProblem`, the `archiveButton`/`asking` state and
`Ring` (used only by the Archived pill — leaving it would fail `tsc` under
`noUnusedLocals`) all go; the pill expression begins at `offlineSince && …`.

`SessionPage`: `createArchive`/`archiveState`/`archived` go, so `sendAgain`,
`cont`, the setup panel, the model-picker `extra` and `AgentsPanel.archived`
are unconditional and `Composer` gets no `readOnly`.

`Composer`: the `readOnly` prop and the archived copy go (`drop.zone`'s drag
flag is `true`). `AgentsPanel`: the `archived` prop goes; Stop / Send again are
offered whenever the row is running/failed.

`ui/session/ArchivedNotice.tsx` and `ui/session/StopArchiveDialog.tsx` are
deleted (`archiveProblem` leaves with `PageHead`).

**Destroy-harness hint** (`ui/harness/HarnessPage.tsx:168`): `handleTabDestroy`
only removes the tab, so the new sentence must not claim another effect either:

> Ends the harness's processes. The session and its transcript stay on disk and
> remain in the session list.

`HarnessPage.test.tsx` asserts that sentence and the absence of "archive".

### 2.8 The rail loses the Archived group and its footer row

`SessionRail.tsx`: `archivedOpen`, `archivedHead` + its scroll effect, the
`archivedOpen && <Group label="Archived" …>` line, the `Archived (n)` button,
and `g.archived.length` in `none` go. `Group`'s `headRef` prop (only the
Archived group passed it) and the `Ref` import go with it. `groupSessions`
drops `archived` from `SessionGroups` and the `archived:` arm; `listOrder` is
unchanged (it never included archived).

`noSessions` becomes a two-list check (`tabSessions` + `recentSessions`). It
cannot be wrong for a stale marker: after §2.1 a session dir with an `archived`
marker is in `recentSessions` (`listSessions` returns every top-level session;
`groupSessions` only re-buckets them), and Done/Abandoned/On-hold sessions are
in `recentSessions` too, so the only way `noSessions` says true is no session
directory at all. `isArchived` is deleted. The rail's sections are Active tabs,
On hold, Harnesses, Recent.

CSS: `seal.css:191,203` comments mention "closed Archived row" / "the Archived
button". **Decision: leave `seal.css` and its `e2e/fixtures/seal.css` copy
untouched** — the rule is explicit that `seal.css` is not edited, and CI
`cmp`s the two. `.composer.is-off` (`seal.css:223,267`) becomes unreferenced
CSS for the same reason.

### 2.9 The visual check

`WorkArchived.light` and `WorkEndSessionConfirm.light` are the design's
reference pages; no scene in `scene-list.ts` draws them, so nothing fails and
they stay untouched.

`e2e/visual/fixtures.ts` drops `archivedSessions` (the `Lists` type no longer
has it) and the `s-arch*` sessions; `NO_SESSIONS` drops the key. The drawn
scenes change pixels (the page head loses the Archive button, the rail footer
loses the Archived row), so CI rewrites `differences.md` and fails on drift
(`gate.yml:343-345`).

**This machine is darwin and `e2e/visual/scene.ts` reads
`reference/${process.platform}` — only `reference/linux` exists — so the visual
run cannot be done here.** The `Visual check` job also aborts on any Chromium
other than the references' (`setup.ts:14-20`). So the step is: push, let the
`Visual check` job regenerate the file and fail on drift, download the run's
artifact, commit the file. **The artifact does not currently carry
`differences.md`** (`gate.yml:362-369` uploads only
`frontend/test-results/visual-report`), so one line is added to that job's
artifact `path:` — `frontend/e2e/visual/differences.md` — making the file
retrievable. Blocking PR step; if no Linux run can be obtained the PR stays
draft and says so.

### 2.10 e2e specs and unit tests

- `e2e/03-new-app.spec.ts` — the two archive tests are deleted (they are the
  only tests of the dialog; the dialog is gone).
- `e2e/10-same-facts.spec.ts` — `headButtons` expectations drop `'Archive'`;
  the `archived:` test is deleted.
- `e2e/12-claims.spec.ts` — the "Archived goes once restored" test and its
  claim-table row are deleted.
- `e2e/28-shell.spec.ts` — the "archived and restored … no unread dot" test is
  deleted. The fact it pinned (a session read, filed away and brought back shows
  no unread dot) is **re-asserted in `29-session-mark.spec.ts`** with the
  surviving mechanism: read a session → mark it Done (its tab closes) → send it
  a message (it reactivates) → its rail row is `Idle`, not `Idle, unread`.
- `e2e/sameFacts.ts` — `markForPill`'s `Archived` arm and the doc mentions go.
- **e2e has no automated gate**: the real-gateway e2e job is `if: false`
  (`gate.yml:330-334`) and `make check` runs neither `test:visual` nor
  `test:e2e`. The changed specs are run by hand with `make e2e` where a gateway
  binary can be built, and the PR's *How this was verified* says what ran and
  what did not.
- Unit tests updated: `core/sessions/list.test.ts` (archived groups go),
  `core/sessions/mark.test.ts` (`archivedSessions` fixture + assertion go),
  `core/sessions/navigation.test.ts` (fixture + comments),
  `core/wire/session.test.ts`, `core/wire/stream.test.ts`,
  `core/sessions/liveLists.test.ts`, `core/harness/tabs.test.ts`,
  `ui/shell/SessionRail.test.tsx`, `ui/shell/SessionRail.browser.test.tsx`
  (the Archived-button tests point at the Row details button; "two other .srow
  buttons" keeps one), `ui/session/AgentsPanel.test.tsx` (`archived` prop cases
  go), `ui/harness/HarnessPage.test.tsx` (the hint sentence, §2.7).
- Haskell specs:
  - `ApiListsSpec`: the two archived tests and the `archivedSessions` key
    assertion go.
  - `ApiSessionsSpec`: the **six** archived-route tests go (`:371,466,504,527,553,560`);
    **new**: `GET /api/sessions` lists a session dir carrying an `archived`
    marker file; **new**: `GET /api/sessions/archived` and
    `PUT /api/sessions/:id/archived` answer 404 (unknown route).
  - `ApiPreambleSpec`: the "already-archived session … mark" test becomes "a
    marked session".
  - `TabsSpec`: archived case goes; mark cases stay.
  - `Tabs/PartitionSpec`: archived cases go; partition property over two lists.
  - `Session/StoreSpec`: **new** — a session dir with an `archived` marker file
    is returned by `listSessions`, and the file still exists afterwards.
  - `ISA/Ops/Session/Wu5Spec`: the `archived=true` search test becomes a
    refusal test (**including a non-boolean value**, e.g. `"both"`); the desc
    assertion loses the `archived` clause; **new**: `SESSION_MANAGE list` with
    an `archived` key is refused (`orIsError = True`) and with no such key lists
    every session.
  - `ISA/Ops/Session/SearchFilterSpec`: the `ArchivedScope`/`parseArchived`
    cases become "an `archived` key is rejected".
  - `test/fixtures/session-search/seed.sh`: the `archived` session class 101
    becomes an ordinary session (keep the dir, drop `touch archived` and the
    `archived=both` line in the report), so the fixture stays truthful.
  - `Wu5Spec`/`Wu6Spec`: any fixture-script assertion naming archived updated
    with the script.

### 2.11 What is NOT touched

- `Seal.Memory.Store` / `Seal.ISA.Ops.Memory` / `MEMORY_ARCHIVE` (memory's own
  active/archived directories).
- `Seal.Session.Mark`'s behaviour (`markAllowsTab`, `readSessionMark`, …) — only
  its two Haddock sentences change.
- `docs/` (design records describing the old state), `CHANGELOG.md`.
- `frontend/src/styles/seal.css` and `frontend/e2e/fixtures/seal.css` (§2.8).

## 3. Failure modes checked

- **A stale marker file** → ignored by `listSessions`, so the session lists as
  unmarked; pinned by `StoreSpec` and `ApiSessionsSpec` tests.
- **A caller sending `archived`** → a named refusal, for any value type, on
  both `list` and `search` (§2.6).
- **An old `lists` body with `archivedSessions`** → the decoder is
  field-driven and ignores unknown keys; `findSession` no longer reads it.
- **`DispatchRoutesSpec` / `ApiRouteSpec`** — both tables and the count move
  together (§2.5).
- **Unused local after the pill removal** → `Ring` and `Group.headRef` are
  deleted, not left (§2.7, §2.8); `tsc` with `noUnusedLocals` stays clean.
- **`Seal.Gateway.API` / `ListsSnapshot` imports** — removed with their last
  use; `-Werror` catches leftovers.
- **`SessionPage`** — after `archived` goes, `sendAgain`/`cont`/`extra` are no
  longer conditionals; `blocked` / `running` logic untouched.
- **`noSessions`** — cannot say true while any session exists (§2.8).
- **Visual** — `differences.md` drift is a CI gate; §2.9 names how the
  regenerated file is obtained and committed.
- **PRE-EXISTING, not fixed here**: the rail's `recentSessions` cap
  (`sentSessionLimit = 100`, `ListsSnapshot.hs:72`) now also covers the
  formerly-archived population, so a store with >100 recent sessions can hide
  an old session from the rail (it stays reachable by URL and in
  `/api/sessions`). The cap is unchanged by this work.
