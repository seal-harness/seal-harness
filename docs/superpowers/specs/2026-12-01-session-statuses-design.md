# Session Statuses — Design

**Date:** 2026-12-01
**Branch:** `feat/session-statuses`
**Status:** Approved — Design Review Gate: all 5 reviewers APPROVED (2026-12-01, iteration 4)
**Requirements:** [`2026-12-01-session-statuses-requirements.md`](../requirements/2026-12-01-session-statuses-requirements.md)
(frozen 2026-12-01; approved with all nine decisions)

> **Reviewers:** the requirements document is the frozen baseline. A finding
> that contradicts a stated constraint or an out-of-scope item is a
> CONSTRAINT CORRECTION, not a blocker. A finding that would change
> user-facing behaviour is a NEW REQUIREMENT and defaults to decline.

### Round 3 triage summary

Architecture **APPROVED** (4/4 items verified with file:line). Security
**APPROVED** (0 high, 0 medium risk; 3 non-blocking suggestions folded in).
PM and Designer: 5 blockers, all IN SCOPE, all verified against code.

| # | Finding | Reviewer | Fix |
|---|---|---|---|
| 28 | A1's "immediately" not met: every auto-tab call site fires at turn *end*, so a parked session stays parked for the whole turn | PM | `ensureTabForSession` at send **start** on `Plain`/`NewSession` + broadcast (§2.2) |
| 29 | `App.tsx:808-811` unarchive-on-send **rewrites stored status**, so an Archived session returns to Recent, not Archived — contradicting A1 and Done-when 12. Its rationale was also false (sendability never depended on the marker) | PM | Delete the block in WU5; add a test (§7) |
| 30 | The §6.3 fix re-shipped blocker #4: trigger's default visibility never stated, and `:focus-visible`/`:focus-within` in the reveal rule are self-defeating under `display: none` | Designer | State `display: inline-flex` always + `opacity` for hiding; explain `:focus-within` needs no row `tabIndex` (§6.3) |
| 31 | §6.3's "REST path carries no `sessionStatus`" contradicts WU4, which adds it to `sessionInfoJson` and its `/api/sessions` callers | Designer | Reword: optional means *older server*, not REST route; `undefined` renders as "nothing selected", not as Recent (§6.3) |
| 32 | §6.2 enumeration missed `App.tsx:826-828` (`existingSession`, a full 3-way chain), `App.tsx:727`, and mis-cited `types.ts:206`→`211`, `App.tsx:1149`→`1145-1146` | Designer | All added with consequences (§6.2) |

Also folded in: §8 said `handleTabRemove`/`handleTabDestroy` were "switched to
`removeTabForSession`" — the exact defect #23 fixed; corrected to
`removeTabAt`. Height arithmetic written out (5 × 36px = 180px, and why five
not six). Security's three suggestions: rule-3 wording now covers *reads*,
`API.hs:526-530` citation, and a `sessionIdCapture` haddock obligation.

### Round 2 triage summary

5 blockers, all IN SCOPE, all contradictions between the design and the code it
described rather than design errors:

| # | Contradiction | Fix |
|---|---|---|
| 23 | `removeTabForSession` (session-keyed) was claimed to replace `handleTabRemove`/`handleTabDestroy` (index-keyed, no `SessionId` in scope) | Two primitives: `removeTabAt` + `removeTabForSession` (§5.3); handler migration assigned to WU3 |
| 24 | WU2 promised existing archive tests green, but delegating `updateSessionArchived` invalidates `ApiSpec.hs:2174`'s on-disk marker assertion | §3.4 states the assertion is rewritten; WU2's DoD reworded to behaviour |
| 25 | §4.2 said `psRecentSessions` is `StRecent`-only; §4.4 Step A required `recentSessions` to hold statused sessions | `stepARecent` projection stated explicitly in §4.4, removed in WU7 |
| 26 | §10 claimed archived sessions "are never rewritten" so they survive downgrade — false for post-upgrade archives | §10 corrected: marker path is one-way, archived-ness lost on downgrade, dual-write declined |
| 27 | §9 claimed all "Done when" items were covered but listed only 1-11, and item 12's close→re-park clause was untested | Rows 12/13 added; the re-park assertion named and assigned to WU5 |

Plus: `/api/sessions` keeps `[SessionMeta]` so a REST-path row has no
`sessionStatus` (mapped to `recent`, §6.3); corrupt-skip stated; `assert`
dropped from `sessionStatusPath` (§3, house rule against partial functions); 5
more test files listed; `OpenApiSpec` named.

### Round 1 triage summary

22 blockers, 2 constraint corrections, 0 new requirements. No finding
contradicted a frozen requirement, so the model in §2 is unchanged. Two
blockers (`#9` wire key, `#20` auto-tab) **reverse** statements made in
iteration 1; both are marked *REVERSED* where they appear. `#20` was then
reversed again by the operator's A1 amendment — see §2.2.

The three that mattered most:

1. **A parked session would have rendered headerless.** Every session lookup
   in the SPA is a fixed 3-way chain. A fourth list needs to be threaded
   through all of them or selecting a Backlog session loses its title, agent,
   model, token count and branch button. This is the requirement "rows …
   select the session the same way", failing.
2. **A parked session's tab behaviour was unspecified.** The turn engine
   auto-tabs at the end of *every* turn, so a parked session that runs one
   reappears in Active Tabs. Iteration 1 dismissed this as a self-healing race;
   iteration 2 first suppressed it and added an opcode to compensate. Neither
   was right — see the A1 amendment in §2.2, which settles it as intended
   behaviour with `/bg` the sole exception.
3. **The menu could not be reached, or could not close the tab.** Rows are
   plain `<div>`s inside an `overflow-y: auto` container, and the control class
   it reused is `display: none` until hover. Both are direct violations of
   constraint 5.

---

## 1. Problem

The sidebar has three areas: **Active Tabs**, **Recent Sessions**, **Archived**.
Only one is something the user chooses:

| Section | What actually determines it |
|---|---|
| Active | a `TabList` entry with `tRef == BoundSession sid` exists |
| Recent | no tab, and no `archived` marker file |
| Archived | an `archived` marker file exists |

There is **no status enum to expand** — no stored status at all. "Recent" is
the absence of two things. The user's only moves are *close the tab* (→ Recent,
ordered by recency, so the thing they meant to return to sinks) and *archive*
(→ gone). Parking work is impossible.

This design introduces one stored attribute — a session's **status** — and
derives the sidebar sections from it.

## 2. Core model

```
today:   sections = f(hasTab, archivedMarker)
after:   sections = f(hasTab, status)          -- 1 derived + 1 stored
```

`active` stays **derived** (decision 2).

### 2.1 The type

```haskell
-- | A session's parking status — the operator's intent for it, not its
-- liveness. Distinct from 'TabStatus' (harness liveness).
data SessionStatus
  = StRecent     -- ^ the default; no explicit choice made
  | StBacklog
  | StIcebox
  | StFinished
  | StCanceled
  | StArchived
  deriving stock (Eq, Ord, Show, Enum, Bounded)
```

Wire vocabulary (stable, part of the public API): `recent`, `backlog`,
`icebox`, `finished`, `canceled`, `archived`.

```haskell
sessionStatusWire  :: SessionStatus -> Text
parseSessionStatus :: Text -> Maybe SessionStatus   -- exact, lowercase
settableStatuses   :: [SessionStatus]               -- display order
```

`settableStatuses = [StRecent, StBacklog, StIcebox, StFinished, StCanceled, StArchived]`
— the menu order the requirements fix. `StRecent` is settable: it is how a
session returns to the ordinary recent list.

### 2.2 A send brings a parked session back into Active Tabs

Iteration 1 claimed a parked session returning to Active Tabs on send was "a
race that self-heals". It is neither: `ensureTabForSession` fires at the end of
**every** turn (`Seal/Gateway/Send.hs:717,726,764`;
`Seal/Core/TurnEngine.hs:680,801,1282`), gated only on `shouldAutoTab meta` —
i.e. on `smChannel /= "bg"`.

Iteration 2 (this revision) first "fixed" that by *suppressing* auto-tab for
parked sessions, which needed a new agent-facing opcode so the user could still
un-park. **The operator rejected that**: requirement amendment A1 states that a
send to a session of *any* status brings it back into Active Tabs immediately,
with `/bg` the only exception.

So the engine's existing behaviour is **correct and unchanged**, and the fix is
deleted rather than added:

- No `shouldAutoTabForStatus`. `shouldAutoTab` keeps its sole `bg` gate.
- No `status:set` opcode. No new agent surface.
- Setting a status does **not** write anything that would block a future tab.

The consequence is the one A1 accepts: a parked session that runs a turn has a
tab, so it is in Active Tabs; its stored status is untouched, so closing that
tab returns it to its parked section. A session is in exactly one place at a
time, and parking survives being worked on.

This also unifies with the pre-existing archived behaviour
(`App.tsx:809-812` unarchives on send) rather than leaving two policies for the
same question. **`/bg` is the single exception**, and it already is one — the
existing `shouldAutoTab` is `False` for `smChannel == "bg"`, so a `/bg` session
never enters Active Tabs and a send cannot pull it back.

**One thing *is* needed: the tab must appear at send start, not turn end.**
Amendment A1 and Done-when 12 both say "immediately / straight away", but every
existing call site fires at the *end* of a turn:
`TurnEngine.hs:679-680` (post-turn), and `Send.hs:717-718,726-727,763-764`
(after `runSlash` returns; `startPlainTurn` at `:751` forks the turn, so its
call at `:763` runs when the turn *finishes*). A user who selects a Backlog
session and sends a message would watch it sit in Backlog — the tab-wins rule
cannot fire without a tab — for the entire turn, then jump to Active.

So the send entry point calls `ensureTabForSession` **before** dispatching, on
the `Plain` / `NewSession` paths, then broadcasts:

```haskell
when (shouldAutoTab meta) $                            -- /bg stays headless
  ensureTabForSession (sdTabsHandle deps) KindProvider (smId meta)
triggerBroadcast deps                                  -- row moves now
-- ... existing dispatch (startPlainTurn / runSlash) ...
```

`ensureTabForSession` is already idempotent (`Seal/Tabs.hs:155-165`: snapshot,
no-op when bound), so keeping the existing post-turn calls is harmless and
requires no change to them. The start-of-send call is the only addition.
`/tab` commands still skip it (`isTabCommand`), and `shouldAutoTab` still
excludes `/bg`. §9 asserts the tab exists **before** the turn completes.

Two placement details, both verified against the dispatch code:

- **`Plain` only.** `route` returns `Plain` only for non-`/` input
  (`Routing/Route.hs:64-65`), so `/tab` can never reach it (`isTabCommand`'s
  reason for existing does not arise here). The only `Plain`-reachable error is
  the 404 at `Send.hs:679`, which is before the branch opens — so no tab can be
  created for a send that failed.
- **`NewSession` is excluded from the start call.** `runSlash` can return
  `SendError 400` for a rejected `/new` (`Send.hs:898,902`), so a call placed
  before it would leave a tab on a session that was never messaged. `NewSession`
  starts no turn, so it gains nothing from send-start; its existing post-turn
  call (`Send.hs:726-727`) stays.
- **One extra broadcast per plain send**, not coalesced
  (`Broadcast.hs:13-16` records the debounce as deferred). Correctness-neutral —
  the snapshot is idempotent — and it is the price of "immediately".

### 2.3 Naming: three collisions, all real

| Kind of collision | Handling |
|---|---|
| `TabInfo.status` (liveness) vs `SessionInfo.status` (parking) | Accepted in-process. Different objects, distinct types, commented at both definitions. Renaming `TabInfo.status` would churn ~15 files for no user-visible gain. |
| **Same key, two vocabularies, one JSON document** *(blocker #9)* | **Reversed.** The new **wire** key is `sessionStatus`, not `status`. `sessionInfoJson` is the only encoder, so this is a one-line change with zero client churn — and it keeps `tabToJson`'s existing `"status" : TabStatus` unambiguous. A JSON comment cannot carry the distinction; the key must. |
| `statusLabel` identifier — already declared twice (`ActiveTabs.tsx:183`, `HarnessControls.tsx:6`) | **Reversed.** The new map is `sessionStatusLabel`. Picking the wrong import would silently render "running" as a parking status. |

## 3. Storage

A `status` file in the session directory:
`<state>/sessions/<sid>/status` — one line, the wire word.

```haskell
sessionStatusPath :: SealPaths -> SessionId -> FilePath
sessionStatusPath paths sid = sessionDir paths sid </> "status"
```

No `assert`. `sessionWorkdir` uses `error` for this, but it is the only helper
in the file that does, and the closest sibling —
`sessionArchivedMarkerPath`, one line away — has none. Adding an untested,
unreachable `error` to a new path would violate the house rule against partial
functions for no gain. The guarantee comes from the single construction point
instead: the **handler** re-validates through `mkSessionId` before this is ever
called (§5.1), and `isValidSessionId` rejects `.`-leading and any character
outside `[A-Za-z0-9_-]`, which excludes `/`, `..`, and NUL. That is the
guarantee §9's traversal test actually exercises.

### 3.1 Why a marker file, not a `session.json` field (decision 1)

`session.json` is rewritten whole on every turn (`saveSessionMeta` →
`writeMetaFileAtomic`). A status written by read-modify-write into it would be
clobbered by the next turn's write of a stale in-memory `meta`, and a status
write would clobber a concurrent `smLastActive` bump. A separate file has
exactly one writer, so there is no read-modify-write to lose. The `archived`
marker is the working precedent.

### 3.2 Read — never fails

```haskell
readSessionStatus :: SealPaths -> SessionId -> IO SessionStatus
```

1. `status` file readable and parses → that status.
2. No `status` file, legacy `archived` marker present → `StArchived`.
3. Otherwise → `StRecent`.

"Never fails" means **catches `IOException`** — not merely
`doesFileExist` returning `False`. An unreadable session directory, a
permission error, or `status` being a directory all yield `StRecent`
(constraint 4: an unknown status never breaks the sidebar). The read does not
follow symlinks out of the session tree in any way that matters: the tree is
under `<state>/sessions` with `0700` directories, which no untrusted file
opcode can write.

### 3.3 Write — atomic, 0600, one shared helper

```haskell
updateSessionStatus :: SealPaths -> SessionId -> SessionStatus -> IO Bool
```

Order is load-bearing:

1. `doesFileExist (sessionMetaPath …)` → `False` ⇒ return `False`, **before
   creating the directory**. Otherwise an authenticated client could mint empty
   session directories by naming arbitrary ids.
2. `StRecent` → `removeFile statusFile` if present, **and** `removeFile
   archivedMarker` if present. Anything else → atomic write of the wire word.
3. **Every** write — including non-recent ones — deletes a legacy `archived`
   marker if present *(blocker #11)*.

Step 3 matters because iteration 1 only cleared the marker for `StRecent`,
which left both representations on disk after e.g. `archived → finished`,
falsifying the invariant below and breaking the rollback analysis in §10.

**The atomic write is one shared helper, not a second hand-rolled one.**

```haskell
-- | The temp-write-chmod-rename body shared by 'writeMetaFileAtomic' and the
-- status writer. Generalized from the 'SessionMeta'-typed original.
writeFileAtomic0600 :: FilePath -> ByteString -> IO ()
```

`createDirectoryIfMissing True dir` → `setFileMode dir 0o700` →
`openBinaryTempFile dir (takeBaseName path <> ".tmp")` (unique per call, so two
browser tabs cannot collide on a fixed `.tmp`) → `hPut` → `hClose` →
**`setFileMode tmp 0o600` *before* the rename** → `renameFile`.

`renameFile` is mandatory: a plain `writeFile` over an existing `0644` inode
would preserve `0644` and pass every functional test. Hence §9 asserts the
actual modes.

**Invariant.** After any write, **at most one representation exists**: a
`status` file for a non-recent status, or nothing for Recent. A legacy marker
can therefore only exist on a session that has not been written since the
upgrade.

### 3.4 The old marker becomes legacy read-only

`sessionArchivedMarkerPath` gains a haddock note: read for compatibility, never
written. `updateSessionArchived` (kept for the legacy endpoint, decision 7)
delegates to `updateSessionStatus`.

**One existing assertion must change, and it is not a behaviour change.**
`test/Seal/Gateway/ApiSpec.hs:2174` asserts that after `PUT
/api/sessions/:id/archived {"archived":true}` the marker file exists on disk.
After delegation it does not — the status file does. That assertion is about the
*representation*, not the behaviour, so it is rewritten in the same commit to
assert `status` contains `archived` **and** that no marker remains. The other
three marker fixtures (`ApiSpec.hs:2274,2299,2325`) write the marker directly
and keep working unchanged via the legacy read in §3.2 — they are the
compatibility test.

## 4. Listing and the partition

### 4.1 One scan, not six

`buildListsSnapshot` currently walks and decodes every session directory twice.
With a status dimension there would be five or six walks. Replace the pair with
one grouped lister:

```haskell
listSessionsWithStatus :: SealPaths -> IO [(SessionStatus, SessionMeta)]
```

It preserves today's corrupt-file behaviour: a session directory whose
`session.json` is missing or undecodable is **skipped silently** (`Store.hs`
does this today and `StoreSpec` asserts it). The status read happens after the
decode succeeds, so a corrupt session never surfaces as a status group entry.

`listSessions` and `listArchivedSessions` keep their signatures and become
filters over it:

```haskell
listSessions paths         = [ m | (s, m) <- grouped, s /= StArchived ]
listArchivedSessions paths = [ m | (s, m) <- grouped, s ==  StArchived ]
```

That keeps the ISA session opcode (`ISA/Ops/Session.hs:363,399`) and
`Seal.Session.Search` (`:89,:199`) unchanged, and makes requirement 8 true by
construction: **only `StArchived` is filtered out**, so backlog / icebox /
finished / canceled sessions stay searchable and listable. The ripgrep search
tier over-collects and then narrows through these two functions, so it inherits
the same rule for free.

### 4.2 The partition carries status, not just sessions *(blocker #1)*

`sessionInfoJson` is **pure** — it cannot read a status file. And a tab-bound
session has an *arbitrary* status, so a `[SessionMeta]` bucket destroys the
information needed to emit `sessionStatus` for it. Every bucket therefore
carries the pair:

```haskell
data PartitionedSessions = PartitionedSessions
  { psTabSessions    :: [(SessionStatus, SessionMeta)]  -- has an open tab
  , psRecentSessions :: [(SessionStatus, SessionMeta)]  -- no tab, StRecent
  , psByStatus       :: [(SessionStatus, [SessionMeta])] -- no tab, not StRecent
  } deriving stock (Eq, Show)

partitionSessions :: TabList -> [(SessionStatus, SessionMeta)] -> PartitionedSessions
```

Rules, preserving both invariants from
`2026-07-25-session-partition-invariants-design.md`:

- **Tab wins.** A session with a `BoundSession` tab goes to `psTabSessions`
  whatever its status — the existing archived+tab-bound rule, generalised. It
  still carries its status, so the row renders correctly.
- **Mutual exclusion** by construction: one traversal, three-way case.
- **Completeness**: every input lands in exactly one bucket.
- **Harness tabs** pull nothing in; the harness dual-listing is preserved.
- `psByStatus` omits empty groups so the wire carries no empty sections.
- Groups appear in `settableStatuses` order; within each, input order
  (`smLastActive` descending) is preserved, no re-sort.

**Client-side safety net.** `Sidebar.tsx` already filters `sessions` against
`tabs[].session_id` and documents why. The same filter is applied to the status
groups, so a buggy frame cannot render one session twice — the belt-and-braces
`partitionSessions` provides server-side is mirrored where §9 can assert it.

### 4.3 Wire

`ListsSnapshotWire` gains **one** field:

```json
"statusSections": [
  { "status": "backlog",  "sessions": [ … ] },
  { "status": "finished", "sessions": [ … ] },
  { "status": "archived", "sessions": [ … ] }
]
```

- An **array**, not an object keyed by status: it encodes `settableStatuses`
  order explicitly (JSON objects are formally unordered), cannot silently
  collapse duplicates, and needs `.map()` for the accordion anyway.
- `lswStatusSections :: [A.Value]` — pre-rendered, matching `lswTabs`'s existing
  shape, so the `seal-gateway-types` stanza stays dependency-free. The section
  objects are built in the server-side builder.
- `archivedSessions` **stays** on the wire, projected from the archived group,
  so an older client keeps the Archived section it knows.
- Each session object gains **`sessionStatus`** (§2.3), emitted from the pair.

`recentSessions` continues to mean "no tab, not archived" — it is *not* narrowed
to `StRecent` *(blocker #12)*. See §4.4.

### 4.4 Staging: the wire change is additive *(blocker #12)*

Iteration 1 claimed the change was additive while simultaneously narrowing
`recentSessions` to `StRecent`. It cannot be both: narrowing it means a client
that ignores `statusSections` — an already-open browser tab running pre-upgrade
JS across a `seal serve` restart, which is one of the scenarios requirement 7
names — loses every backlog/icebox/finished/canceled session. That is the
constraint "no session is ever lost from the sidebar".

So the partition change lands in **two steps**, both with the whole build green:

- **Step A (backend).** `recentSessions` keeps its current meaning — *no tab,
  not archived*. `statusSections` is added alongside. A statused session is
  therefore in `recentSessions` *and* in its status section: redundant for a
  new client (which renders `statusSections` and never reads the other), and
  harmless for an old one (which renders Recent and never reads the new field).
  Nothing is unreachable from either client.

  §4.2's `psRecentSessions` is strictly `StRecent`, so the Step A superset
  cannot come from that bucket alone. The builder states it explicitly and
  marks it temporary — and it **must exclude `StArchived`**, because
  `psByStatus` holds every non-`StRecent` group including archived:

  ```haskell
  -- Step A only (removed in WU7, §4.4). A PARKED (non-recent, non-archived)
  -- session is ALSO in recentSessions so a pre-upgrade client cannot lose it.
  -- Archived is excluded: it has its own section, and folding it in would
  -- both violate decision 8 and break ApiSpec:2283.
  stepARecent ps = psRecentSessions ps
                <> concatMap snd [ g | g@(s, _) <- psByStatus ps, s /= StArchived ]

  lswRecentSessions = map render (stepARecent ps)      -- Step A
  lswRecentSessions = map render (psRecentSessions ps)  -- Step B
  ```

  `lswArchivedSessions` keeps being projected from the archived group in
  **both** steps, so the Archived section never depends on `statusSections`
  (§4.3).

  Getting this wrong is not cosmetic: the naive
  `psRecentSessions <> concatMap snd psByStatus` folds archived sessions back
  into Recent, which violates decision 8 (only `archived` hides) for exactly
  the pre-upgrade client Step A exists to protect, and turns the existing
  `ApiSpec:2283` (`recentSessions` empty for an archived session) red.
- **Step B (frontend + the projection).** The new client renders
  `statusSections`, and `lswRecentSessions` narrows to `psRecentSessions`. The
  redundancy disappears, so the "nothing lost" property must be re-asserted in
  its *new* form: a positive `ApiSpec` case that a session of every one of the
  five non-recent statuses is present in exactly one place — its group or
  `archivedSessions` — and in **no** other list. Removing the Step A
  redundancy test without adding this one would leave "no session is ever lost
  from the sidebar" unverified after Step B.

The invariant "no session lost from the sidebar" therefore holds **at every
commit**, not just at the end. It is *not* "mutual exclusion on the wire" — that
weaker property is what `partitionSessions` computes (§4.2) and what the
frontend renders; the wire carries a superset during Step A specifically so no
client is stranded. This is recorded in §10 as a deliberate, temporary
redundancy rather than left to be rediscovered as a bug.

Wire versioning is *not* used: a version bump would force a reload on every
connected client for a purely additive field, and Step A already removes the
hazard.

## 5. API

### 5.1 New route — three edits, not one

`src-gateway-types/Seal/Gateway/Types/Route.hs` needs **three** edits. Only two
are forced by `-Werror` (`-Wincomplete-patterns`); the third is silent:

1. the GADT constructor,
2. the `routeMeta` arm,
3. the `allRoutes` list entry.

Plus `Seal.Gateway.OpenApi`'s mirror arm. The gateway's runtime dispatch
(`dispatchApi`, `API.hs:303+`) matches literal `pathInfo` lists, so the new
route also needs an arm **there** — the typed table is documentation and
OpenAPI generation, not the dispatcher. That is the fourth edit and iteration 1
missed it.

```
RouteSessionStatus -> Meta (match "sessions" ./ capture sessionIdCapture ./ match "status" ./ end)
                          qend (body (one reqCodec)) (resp (one respCodec)) M.put
```

`PUT /api/sessions/:id/status`, body `{"status":"backlog"}`.

Also add a haddock line to `sessionIdCapture` in
`src-gateway-types/.../Route.hs`: *"this capture does NOT validate — callers
MUST `mkSessionId`"*. The invariant currently lives only in prose, and the type
carries `Text`, not `SessionId`, which invites exactly the mistake §5.1
describes.

| Outcome | Response |
|---|---|
| valid status, session exists | `200 {"ok":true,"sessionStatus":"backlog"}` |
| unknown/missing `status`, or `active` | `400 missing or invalid 'status' field` |
| invalid session id | `400 invalid session id: …` |
| no `session.json` | `404 session not found` |

**The capture does not validate.** `sessionIdCapture`'s decode arm is
`Just . SessionIdOrErr . Right` (`Route.hs:394-397`) — it always succeeds and
carries raw `Text`. And WAI splits the path on `/` *before* percent-decoding
each segment, so a segment can contain `../../`. The handler must therefore do
what the existing archive arm does (`API.hs:526-530`):

```haskell
handleSessionStatus deps sidRaw body =
  case mkSessionId sidRaw of
    Left e -> pure (errJson status400 ("invalid session id: " <> e))
    Right sId -> …
```

Security and idempotence:

- **No handler-level authorization check.** Consistent with the existing
  archive endpoint: `accessControlMiddleware` gates every non-`/api/auth/*`
  path, and `apiApp`'s mutation guard runs `sameOriginVerdict` for `PUT` before
  the route table. Both are path-agnostic, so the new route inherits them.
  Adding a route-level check would be novel and inconsistent.
- **No IDOR.** This is a single-operator gateway; authorization is binary. Any
  authenticated operator can already read any transcript and archive any
  session, so setting a status grants strictly weaker authority.
- **No free-text reaches the filesystem.** The body is parsed to the ADT
  (`parseSessionStatus`) and re-serialised from the constructor
  (`sessionStatusWire`); the client string is never echoed.

### 5.2 Setting a status closes the tab — write second *(blocker #5)*

Iteration 1 wrote first and stopped on 404, leaving a session tab that could
never be closed (the menu is its only close affordance) — a direct violation of
constraint 5, reachable exactly on the orphaned/dead tabs that keep their
`session_id`.

```haskell
handleSessionStatus deps sidRaw body =
  case mkSessionId sidRaw of
    Left e            -> 400
    Right sId         -> case parseStatusField body of
      Nothing         -> 400
      Just status     -> do
        mRef <- removeTabForSession (adTabsHandle deps) sId   -- 1. unconditionally
        case mRef of
          Just ref -> triggerBroadcast deps >> adTabCloseNotifier deps ref  -- 2.
          Nothing  -> pure ()
        ok <- updateSessionStatus (srPaths …) sId status       -- 3.
        if ok then triggerBroadcast deps >> 200 ({"ok":true,"sessionStatus":…})
              else 404
```

- The tab is removed **first and unconditionally**, so a session whose
  `session.json` has gone missing is still closable.
- Broadcast-then-notify matches the existing `handleTabRemove`
  (`API.hs:3180-3181`), so "the same notification" is literally true.
- A `False` from the write still yields 404 — the honest answer — but the tab
  is gone, which is the safe direction.

**Idempotent and same-status.** Setting the status a session already has
succeeds and still closes the tab. Closing the tab on a same-status set is what
decision 9 says, and it is the only coherent behaviour: a statused session is
not in the active area.

### 5.3 Two atomic primitives, one per lookup key *(blocker #21)*

Iteration 1's snapshot-then-`removeTabH`-at-index is two transactions: a
concurrent removal of a lower-indexed tab shifts the target, so it can remove
the **wrong** tab and notify the wrong conversation's cursors. That pattern
exists today in `handleTabRemove`/`handleTabDestroy`
(`API.hs:3175-3176` via `tabRefAt` at `:3728-3731`).

There are two callers with two different keys, so there are two primitives —
not one keyed by session id pretending to serve both:

```haskell
-- | Find and remove the tab bound to @sid@ in ONE STM transaction.
-- Returns the removed 'TabRef' (for the caller's close notification).
removeTabForSession :: TabsHandle -> SessionId -> IO (Maybe TabRef)

-- | Remove the tab at @idx@ in ONE STM transaction, returning the removed
-- 'TabRef' so the caller can notify. 'Left' when the index is out of range.
-- Folds today's 'tabRefAt' + 'removeTabH' pair into one transaction.
removeTabAt :: TabsHandle -> TabIndex -> IO (Either Text (Maybe TabRef))
```

`handleTabRemove` and `handleTabDestroy` are index-keyed and have no
`SessionId` in scope, so they migrate to `removeTabAt`; resolving index→session
first would be a second transaction and reintroduce the race. `removeTabForSession`
is the session-keyed one and is what §5.2 uses. Both persist via `thSave`, like
every other mutation, and both are built over `lookupByRef`/`slotOf` and
`lookupTab` (already exported by `Seal.Tabs.Types`; `Seal.Tabs`'s import list
gains them).

The `/api/tabs/:index/close` race is therefore fixed as a side effect, but that
fix is assigned work (WU3), not a drive-by.

### 5.4 Legacy `PUT /api/sessions/:id/archived` (decision 7)

Kept, same request/response shape, implemented by delegation:
`{"archived": true}` → `StArchived`, `false` → `StRecent`.

It **also** closes the tab, by routing through the same handler body. Two paths
to `StArchived` with different tab behaviour would be a defect waiting to be
filed; the requirements' "Done when" #11 needs only the round-trip, and
decision 9 says setting a status closes the tab. `handleSessionArchived` becomes
a thin adapter that maps the boolean to a `SessionStatus` and calls
`handleSessionStatus`'s core.

## 6. Frontend

### 6.1 Types and plumbing

| File | Change |
|---|---|
| `types.ts` | `SessionStatus` union; `SETTABLE_STATUSES`; `sessionStatusLabel`; `SessionInfo.sessionStatus?: SessionStatus` (optional — tolerates an older server); **`findSession` gains a `statusSessions` argument** |
| `types/stream.ts` | `ListsSnapshot.statusSections?: StatusSection[]` |
| `hooks/useListsStream.ts` | state + `applySnapshot` passthrough |
| `hooks/useApi.ts` | `ListsWire.statusSections?`; `useListsPoll` passthrough; `setSessionStatus(id, status)` → `PUT …/status` |
| `App.tsx` | thread `statusSections`; `statusSessions = flatten(statusSections)`; widen every lookup; `handleSetSessionStatus` |

### 6.2 Session resolution — the blocker that would have shipped broken

Every lookup is a fixed 3-way chain, and a fourth list needs threading through
**all** of them *(blocker #2)*:

```ts
const statusSessions = useMemo(
  () => (statusSections ?? []).flatMap((s) => s.sessions), [statusSections])
```

Then:

| Site | Change |
|---|---|
| `types.ts:211` `findSession` (body `:218-220`) | add a 5th parameter `statusSessions = []`, append to the `??` chain |
| `types.ts:211` all call sites (`Sidebar.tsx:283,290,299,307,313,321,329,338,352`; `App.tsx:140`) | pass `statusSessions` |
| `App.tsx:1029-1035` `selectedSession` | extend the `??` chain |
| `App.tsx:1026` `deriveAgent(…)` | add the list |
| `App.tsx:1027` `sessionModel` | extend |
| `App.tsx:814-816` per-send model lookup | extend |
| **`App.tsx:825-827` `existingSession`** | a full 3-way chain incl. `tabSessions`; without it a send into a parked session loses its `firstMessageSnippet` override, so the tab label stays stale until the next frame |
| **`App.tsx:727`** `thinkingAgentName`'s `rawSessions.find(...)?.model ?? 'Assistant'` | extend, else a parked session's pending-thinking row is labelled "Assistant" |
| **`App.tsx:1145-1146`** harness-tab session lookup | an *inline 2-way* chain that lacks `tabSessions` **today**; widen it to include `statusSessions` while here |

Without this, selecting a Backlog session loads its transcript by id but
resolves to `null`: no header title, no agent, no model dropdown, no token
count, no branch button. The requirement is explicit that status-section rows
"select the session the same way".

`findSession`'s signature change is why `types.ts` appears in §8 for a second
reason beyond the type alias.

### 6.3 `StatusMenu`

`frontend/src/components/StatusMenu.tsx` — the one control, used by tab rows and
every session row.

```
props: { current: SessionStatus | null; onSetStatus: (s: SessionStatus) => void;
         label: string }
```

- **Visual:** a chevron `⌄` trigger with the `.session-archive` **metrics**
  (`18×18`, `border-radius: var(--radius-sm)`, `color: var(--text-faint)`,
  `flex-shrink: 0`) under its own class `.status-menu-trigger` — **not** the
  `.session-archive` class itself *(blocker #4)*. That class is
  `display: none` until row hover (`App.css:884-887`, reveal at `:902-905`),
  and `display: none` removes an element from the tab order and the
  accessibility tree, so `:focus-visible` can never fire from tabbing.
- **Default visibility, stated explicitly.** The trigger is **always in the
  layout** — `display: inline-flex` unconditionally. Hidden-ness is expressed
  as `opacity: 0` at rest, `opacity: 1` on row hover / `:focus-within` /
  own `:focus-visible`. `opacity: 0` keeps it focusable and in the a11y tree,
  which `display: none` and `visibility: hidden` do not. This is the one place
  iteration 3 could have re-shipped blocker #4: a reveal rule listing
  `.status-menu-trigger:focus-visible` is self-defeating if the base state is
  `display: none`.
- **Rows must be focusable for `:focus-within` to work.** Today rows are plain
  `<div onClick>` (`Sidebar.tsx:99`, `ActiveTabs.tsx:311`) with no `tabIndex`.
  A `<button>` child is independently tabbable, so the trigger is reachable
  regardless — but `:focus-within` on the row only fires if the row can contain
  focus, which it can (the button is a descendant). No `tabIndex` is added to
  the row itself: that would create a second, redundant tab stop per row and
  change existing keyboard behaviour beyond this feature.
- **Rendered via `createPortal`** with `position: fixed`, anchored to the
  trigger's `getBoundingClientRect()` *(blocker #8)*. Rows live inside
  `.flex-1.overflow-y-auto.sidebar-scroll`, which clips absolutely-positioned
  descendants; flipping upward only clips the other end. `ProviderModelFields`,
  `ChatArea` and `DownloadConfirmDialog` already use `createPortal` —
  `TabLineConfigBar` avoids it only because it sits *outside* the scroll
  container, which rows do not. Reposition on scroll/resize; close if the
  trigger leaves the viewport.
- **Menu:** a `role="listbox"` of `SETTABLE_STATUSES`, `Recent` first, current
  one marked `aria-selected`.
- **Accessibility:** trigger is a `<button>` with `aria-haspopup="listbox"`
  and `aria-expanded`; options are `role="option"` with
  `aria-activedescendant` on the trigger. `Enter`/`Space`/`ArrowDown` opens,
  arrows move (with Home/End and wrap-around), `Enter` selects, `Escape`
  closes and returns focus to the trigger.
- **Close triggers:** selection, `Escape`, outside `mousedown`. **No `blur`** —
  `blur` fires before a menu item's click, losing the selection; that is why
  the in-repo `TabLineConfigBar` precedent uses `mousedown` only.
- **`current`** resolves on a tab row via
  `findSession(tab.session_id, …)?.sessionStatus ?? null`; on a session row
  from its own `sessionStatus`. `null` renders the trigger with no
  `aria-selected` item.

  `undefined` is **not** the same as `null`, and the reason is *server
  version*, not route. After WU4, `sessionInfoJson` emits `sessionStatus` for
  every session, so both `GET /api/sessions` (`API.hs:389`) and the WS frame
  carry it. The field is optional solely to tolerate an **older** server (the
  same reason `tabSessions` and `thinkingSessionIds` are `?? []`), and
  `StatusMenu` treats a missing value as `'recent'` for display only.

  Display-only is load-bearing: a row whose status was merely *unknown* must
  never be read back as if the server had said `recent`. The menu renders
  `current = undefined` as "no item selected" (`aria-selected` on nothing), not
  as Recent-selected — so the user is not told a fact the server never stated.
  §9 asserts the WS and REST paths agree on the same rows.

### 6.4 `ActiveTabs.tsx` — the ✕ becomes the menu

In `TabRow`, the trailing `✕` is replaced, branching on `tab.session_id`:

- `session_id` present → `<StatusMenu …/>`. Requirement 1/2.
- `session_id` null (harness tab) → the existing `✕` unchanged. Decision 6.

No other row control is touched: `acknowledge`, `release`, `restart` and
`dismiss` are harness-only or orthogonal. `dismiss` remains for dead tabs, so no
tab loses an escape hatch even before the menu opens.

`statusIcon` / `statusLabel` (liveness) and `kindIcon` / `kindLabel` are
unchanged; the new label map is `sessionStatusLabel` in `types.ts` (§2.3).

`onSetStatus` is **required** on `TabRow` and `ActiveTabs` (the control has no
useful absent state), so `RunningHarnesses.tsx` and
`__tests__/ProviderBadge.test.tsx` are updated — both listed in §8.

### 6.5 `StatusSections.tsx` — the accordion

`ArchivedSection` generalises into
`frontend/src/components/StatusSections.tsx`, rendered where it is today
(bottom of the sidebar, above `TabLineConfigBar`).

- One header per non-empty section: `Backlog (3)` — `sessionStatusLabel` plus
  `sessions.length`. **Five** sections, not six: `SETTABLE_STATUSES` has six
  entries but `recent` renders as the existing "Recent Sessions" header rather
  than an accordion section, which is what the height budget below assumes. Header styling is today's `ArchivedSection` header, so
  Archived looks unchanged and stays last (it is last in `SETTABLE_STATUSES`).
- **Accordion**, `openStatus: SessionStatus | null`, initially `null` (all
  collapsed, Archived's current default). Opening one closes the other.
- **Bounded as a whole, not per section** *(blocker #7)*. A single wrapper with
  `maxHeight: 50%` and `overflow-y: auto`, with `position: sticky` headers, so
  five collapsed headers (**5 × 36px = 180px**, not the 28px
  iteration 1 guessed) plus an open section cannot overflow the sidebar and
  collapse the `flex-1 min-h-0` scroll region that holds Active Tabs and Recent.
- **`openStatus` invalidation:** reset to `null` when its group disappears from
  the snapshot, so the accordion never renders an open, empty box.
- Rows are `SessionRow` with a `sessionStatusLabel` pill before the age pill
  (requirement 6) and a `StatusMenu` (requirement 3).
- **Recent Sessions rows get the menu too** *(blocker #10)*. Their status is
  `recent`, and requirement 3 says a session can be moved "from wherever it is
  shown". `handleSelectSession` does not create a tab, so without this there is
  no way to park a Recent session except by sending it a message first — the
  exact trap the feature exists to remove.
- **Duplicate affordances removed.** With `Archived` one of the six choices, the
  existing `ArchiveButton` (Recent rows) and `UnarchiveButton` (Archived rows)
  are deleted. Keeping them would re-create the "two ways to do it, one of them
  a surprise" problem the ✕ replacement targets.

### 6.6 Optimistic update *(blocker #6)*

`handleSetSessionStatus` uses the **drop-on-confirm** pattern already in
`App.tsx` for `frontMatterOverrides` — *not* `handleArchiveSession`'s, whose
override is cleared only on failure.

```
pending: Map<sessionId, SessionStatus>
  on select:  pending.set(id, status)
              POST; on failure pending.delete(id)
  on snapshot arrives: for each (id, want) in pending,
                       if the snapshot reports the session at `want`,
                       pending.delete(id)         -- confirmed, stop overriding
```

Iteration 1's subtractive-only approach had two failures:

1. **Vanishing.** Once a successful override sticks, any later divergence
   (second client, restart, rollback) leaves the client subtracting the session
   from Recent while the server places it in Backlog — rendered in **no**
   section. Drop-on-confirm bounds the override's lifetime to one round trip.
2. **A gap between frames.** Subtracting from the source while the destination
   list is still the stale snapshot leaves the session in no section until the
   next frame or poll (up to 3s). The override therefore also **inserts** into
   the destination group optimistically, so the row appears to move rather than
   disappear-then-reappear — which is what "the row moves immediately" was
   supposed to mean.

`pending` is keyed by session id and consulted at render, so it cannot
duplicate a row.

**Two frames are emitted, deliberately.** §5.2 broadcasts after the tab removal
and again after the status write, so there is one frame in which the session has
no tab and its old status. The optimistic insert covers that frame; it is
intended sequencing, not a bug to file.

## 7. Consequences worth stating

**The existing unarchive-on-send block must be deleted**
(`App.tsx:808-811`):

```ts
// Unarchive on send into an archived session (mirrors reference behavior).
if (archivedSessions.some((s) => s.id === currentSessionId)) {
  void setSessionArchived(currentSessionId, false)
}
```

That is a `PUT /archived false` — it **rewrites the stored status**, so an
Archived session sent a message would come back as `recent` and, on closing the
tab, land in Recent rather than Archived. Requirement 12 names Archived
explicitly, and amendment A1 says a send restores a *tab* and not the status.

Its stated rationale does not hold either: sendability never depended on the
marker. `readSessionMeta` (`Session/Meta.hs:35-39`) never consults it, and the
marker is a pure UI hint. Removing the block loses nothing and makes every
status behave the same way as amendment A1 requires. **WU5 owns the deletion**
plus a test that a send to an Archived session leaves `sessionStatus` at
`archived`.

**CLI and chat channels show no status** (requirement, out of scope). A
consequence worth recording: `seal sessions` / `/session`
(`Seal/Command/Session.hs:54`) and `SESSION_MANAGE list` now surface
finished/canceled/backlog sessions with no status indicator, because
requirement 8 says only `archived` hides. That is compliant, and it is the
opposite of a leak: `sessionInfoJson` is gateway-only and the
session-listing opcode builds its own JSON, so the status word is not exposed
to the agent at all, and there is no opcode that sets a status (§2.2). Status
is operator-only in both directions.

**`~/.seal/` and the opcode rule** *(constraint correction)*. The status file
is written under `<state>/sessions/<sid>/`, and `<state>` **is**
`~/.seal/state` (`spState = home </> "state"`, `home = ~/.seal`). Iteration 1's
"no `~/.seal/` path is involved" was simply wrong. The correct statement: the
gateway handler is not an opcode, and the file sits beside `session.json` and
the `archived` marker in the session tree — which is neither in nor adjacent to
the immutable set (`security.toml`, `exec-known-hosts`, `keys/`,
`config/vault/`, `ssh-mux/`). **No opcode writes it** — the only writer is the
gateway handler (§5.1), which is not an opcode and re-validates the session id
through `mkSessionId`. **No opcode reads it either except through
`listSessionsWithStatus`**, which reads `session.json` from the same directory
already (`ISA/Ops/Session.hs`), and neither file is in the immutable set. That
read is pre-existing practice; the status file joins it, and the status *word*
is never emitted to the agent (§ above).

**A status change is not purely local.** Closing the tab fires
`adTabCloseNotifier` → reply fan-out, so a synthetic message can reach that
session's chat channels. Requirement's constraint "no new network calls" means
no new *outbound request types*; this is the existing close notification.

**No status history is stored** (out of scope), so nothing here creates a
timestamped record of operator intent.

## 8. Files touched

**Haskell — new**
- `src/Seal/Session/Status.hs` (`SessionStatus`, wire codec, `settableStatuses`)
- `test/Seal/Session/StatusSpec.hs`

**Haskell — changed**
- `src/Seal/Config/Paths.hs` — `sessionStatusPath` (+ assertion); legacy note
- `src/Seal/Session/Store.hs` — `updateSessionStatus`,
  `listSessionsWithStatus`, filter-based `listSessions`/`listArchivedSessions`,
  `updateSessionArchived` as delegate, and `writeMetaFileAtomic` generalised
  into a shared `writeFileAtomic0600`
- `src/Seal/Tabs/Partition.hs` — new signature, status-carrying buckets,
  `psByStatus`
- `src/Seal/Tabs.hs` — `removeTabForSession` **and** `removeTabAt` (both single
  STM, §5.3); `handleTabRemove`/`handleTabDestroy` migrate to `removeTabAt`
  (they are index-keyed and never have a `SessionId`)
- `src/Seal/Core/TurnEngine.hs` — **no change**: the post-turn auto-tab stays
  as-is (§2.2). Listed as explicitly not-touched so the plan does not
  "helpfully" add a status gate.
- `src/Seal/Gateway/Send.hs` — **one addition**: send-start
  `ensureTabForSession` + `triggerBroadcast` on the `Plain`/`NewSession` paths
  (§2.2). Existing post-turn calls unchanged.
- `frontend/src/App.tsx` — also **delete** the unarchive-on-send block
  (`:808-811`, §7)
- `src-gateway-types/Seal/Gateway/Types/Route.hs` — **three** edits (§5.1)
- `src-gateway-types/Seal/Gateway/Types/ListsSnapshot.hs` — `lswStatusSections`
- `src/Seal/Gateway/ListsSnapshot.hs` — build the sections (§4.4 Step A)
- `src/Seal/Gateway/SessionJson.hs` — `sessionStatus` field; `sessionInfoJson`
  **and** `sessionInfoJsonWithSnippet` (the one `buildListsSnapshot` actually
  calls, `SessionJson.hs:127-131`) both gain a `SessionStatus` parameter
- `src/Seal/Gateway/API.hs` — the `/api/sessions` and `/api/sessions/archived`
  handlers (`:389,397`) move from `listSessions`/`listArchivedSessions` to
  `listSessionsWithStatus`, so those responses carry `sessionStatus` too
  (`ListSnapshot` is not the only producer)
- `src/Seal/Gateway/API.hs` — `dispatchApi` arm, `handleSessionStatus`,
  `parseStatusField`, legacy delegate, `handleTabRemove`/`handleTabDestroy`
  switched to `removeTabAt`, send-start `ensureTabForSession` (§2.2)
- `src/Seal/Gateway/OpenApi.hs` — route mirror
- `seal-harness.cabal` — library `exposed-modules:`, test-suite
  `other-modules:` (all three wiring places per CONTRIBUTING; this file and
  `test/Main.hs` are the documented merge hotspots)
- `test/Main.hs`

**Haskell — tests changed** *(complete; iteration 1 listed one of these)*
- `test/Seal/Gateway/ApiRouteSpec.hs` — `expectedRouteCount` 87 → **88**,
  `RouteSessionStatus → PUT` method case, and the count comment's source list
- `test/Seal/Gateway/MachineDisplaySpec.hs` — 5 `sessionInfoJson` call sites
- `test/Seal/Tabs/PartitionSpec.hs` — new signature, status generators
- `test/Seal/Session/StoreSpec.hs` — status write/read/legacy
- `test/Seal/Gateway/ApiSpec.hs` — status route, legacy archive delegation,
  tab-close-on-status
- `test/Seal/Gateway/SendSpec.hs` — amendment A1 in both directions
- `test/Seal/TabsSpec.hs` — `removeTabForSession` **and** `removeTabAt`,
  incl. the concurrent-shift case
- `test/Seal/Gateway/OpenApiSpec.hs` — `PUT /api/sessions/{id}/status` appears
  in the published document (decision 7's rationale depends on it)

**Frontend — new**
- `frontend/src/components/StatusMenu.tsx`
- `frontend/src/components/StatusSections.tsx`
- `frontend/src/components/__tests__/StatusMenu.test.tsx`
- `frontend/src/components/__tests__/StatusSections.test.tsx`

**Frontend — changed**
- `frontend/src/types.ts` — type, `SETTABLE_STATUSES`,
  `sessionStatusLabel`, `SessionInfo.sessionStatus`, `findSession` signature
- `frontend/src/types/stream.ts`
- `frontend/src/hooks/useListsStream.ts`
- `frontend/src/hooks/useApi.ts`
- `frontend/src/App.tsx`
- `frontend/src/components/ActiveTabs.tsx`
- `frontend/src/components/Sidebar.tsx`
- `frontend/src/components/RunningHarnesses.tsx` — `TabRow`/`ActiveTabs` prop
- `frontend/src/App.css` — `.status-menu-trigger` (incl. `:focus-within`)

**Frontend — tests changed**
- `frontend/src/components/__tests__/Sidebar.test.tsx` — houses the
  `ActiveTabs`/`TabRow` tests; Archive/Unarchive button removal; new section
  behaviour
- `frontend/src/components/__tests__/ProviderBadge.test.tsx` — 3 `ActiveTabs`
  renders need `onSetStatus`
- `frontend/src/components/__tests__/HarnessControls.test.tsx` — if the
  liveness `statusLabel` import moves
- `frontend/src/__tests__/App.test.tsx` — `statusSections ?? []`; parked
  session resolves via `findSession`
- `frontend/src/__tests__/types.test.ts` — `findSession`'s new
  `statusSessions` argument (5 existing call sites)
- `frontend/src/hooks/__tests__/useApi.test.ts` — `useListsPoll` passthrough,
  `setSessionStatus`
- `frontend/src/hooks/__tests__/useStreams.test.ts` — `useListsStream`
  passthrough
- `frontend/src/lib/__tests__/streamClient.test.ts` — 3 `lists` fixtures
  (unchanged bodies; the new field is optional)

## 9. Testing

Every requirement's "Done when" maps to a named test. Items 2, 3, 6, 8 and 11
had **no** named test in iteration 1; those rows are marked **NEW**.

| Done when | Test |
|---|---|
| 1 ✕ replaced | `ActiveTabs`: session tab renders menu, no ✕; harness tab renders ✕, no menu |
| 2 choose status → closes tab + moves | **NEW** `ApiSpec` end-to-end: PUT then `GET /api/lists` shows the session in the chosen section and its tab gone |
| 3 rows offer control; Recent returns it | **NEW** `StatusSections`: every rendered session row has a menu; **NEW** `StatusMenu` on a Recent row selects `recent` |
| 4 header name + count; empty hidden | `StatusSections` header/count/empty assertions |
| 5 accordion, all collapsed | `StatusSections` open-one-closes-other, initial `null` |
| 6 rows display status | **NEW** `StatusSections`: row renders its `sessionStatusLabel` pill |
| 7 survives reload + restart | IO round-trip + `listSessionsWithStatus` after re-read |
| 8 mid-turn succeeds, turn continues | **NEW** `ApiSpec`: status set on a session with an in-flight turn → 200, and the turn is neither stopped nor `cancelSession` called |
| 9 legacy `session.json` / marker | `StatusSpec`/`StoreSpec`: no file → Recent; marker only → Archived |
| 10 unrecognised → Recent, renders | `StatusSpec` (pure): `parseSessionStatus` rejects garbage/`"Backlog"`/`""`; `StoreSpec` (IO): the stored mapping yields `StRecent`; `StatusSections` renders |
| 11 archive endpoint round-trips | **NEW** `ApiSpec`: `archived:true` → under Archived; `archived:false` → **in Recent** |
| 12 send brings a parked session to Active, close re-parks it | **NEW** `SendSpec` (part 1: auto-tab for backlog/icebox/finished/canceled/archived); **NEW** `ApiSpec` (part 2: send → in `tabSessions` with `sessionStatus` unchanged; close its tab → back in its group, `sessionStatus` still unchanged) |
| 13 `/bg` never enters Active Tabs | **NEW** `SendSpec`: a `/bg` session does not auto-tab, whatever its status |

**Pure, property-based** (`Seal.Session.Status`)
- `parseSessionStatus . sessionStatusWire == Just` for every constructor.
- Rejects every near-miss: `""`, `"Backlog"`, `"backlog "`, `"active"`,
  `"Recent"`.
- `settableStatuses` covers every constructor exactly once, `StRecent` first,
  `StArchived` last.

**Pure, property-based** (`Seal.Tabs.Partition`), bounded generators
- **Mutual exclusion**: no `SessionMeta` in two of
  `psTabSessions`/`psRecentSessions`/`concat psByStatus`.
- **Completeness**: the union of outputs is exactly the input set.
- **Tab wins**: a `BoundSession` input is never in `psByStatus` or
  `psRecentSessions`, whatever its status — **and it still carries its own
  status** (the §4.2 information-loss property).
- `psRecentSessions` holds only `StRecent`; `psByStatus` never holds `StRecent`
  and never an empty group; groups follow `settableStatuses` order.

**IO** (`StatusSpec` / `StoreSpec`), on a temp `SealPaths`
- Round-trip all six statuses.
- No file → `StRecent`. Legacy marker only → `StArchived`.
- Garbage status file → `StRecent`.
- **Unreadable** status path (permission denied; status is a directory) →
  `StRecent`, no throw (§3.2's `catch`).
- `StRecent` removes **both** the status file and a legacy marker.
- **Non-recent after legacy marker removes the marker too** (§3.3 step 3).
- **Mode assertions**: the status file is `0600`, its session dir `0700`; a
  write over an existing `0644` inode yields `0600` (the `renameFile` proof).
- `updateSessionStatus` on a session with no `session.json` → `False`, **and
  creates no directory and no file**.
- A corrupt `session.json` is skipped by `listSessionsWithStatus` (existing
  `StoreSpec` behaviour preserved).
- `listSessions` includes finished/canceled/backlog/icebox, excludes only
  archived; `listArchivedSessions` returns only archived; ordering is
  `lastActive` desc across the grouped lister.

**Gateway** (`ApiSpec`)
- `PUT /status` for each valid word → 200, file updated, `sessionStatus` echoed.
- Rejects `active`, unknown, missing, wrong type → 400.
- Unknown session → 404.
- **Traversal negative test**: `PUT /api/sessions/..%2f..%2fetc/status` → 400
  and nothing written anywhere (§5.1).
- Status set on a tab-bound session removes the tab and fires the close
  notifier (order: broadcast then notify).
- Status set on a session with no `session.json` **still closes the tab** and
  returns 404.
- Legacy `/archived` true/false round-trips through the new writer and closes
  the tab.
- `GET /api/lists` carries `statusSections` and per-session `sessionStatus`;
  during Step A a statused session appears in both `recentSessions` and its
  group (the §4.4 redundancy is asserted, so it is not mistaken for a bug).

**Tab handle**
- `removeTabForSession` removes the right tab when a lower index was removed
  concurrently (the §5.3 race).
- Returns `Nothing` when no tab is bound; persists on success.

**Turn engine / send** (amendment A1, both directions)
- `SendSpec`: a `StBacklog` session has a tab **before** the turn completes
  (§2.2's send-start call), not merely at turn end. Same for `StArchived`.
- `SendSpec`: the existing post-turn auto-tab still works (regression guard).
- `App.test.tsx`: a send to an `archived` session does **not** call
  `setSessionArchived` (§7 — the block is gone).
- `SendSpec`: a `/bg` session does **not** auto-tab, whatever its status.
- `ApiSpec`: after a send to a parked session, `GET /api/lists` shows it in
  `tabSessions`, and its `sessionStatus` is unchanged.

**Frontend**
- `StatusMenu`: six items in order; selection fires `onSetStatus`; `Escape` and
  outside-`mousedown` close without firing; keyboard open/move/select; focus
  returns to the trigger; the trigger is reachable by Tab (the §6.3
  `focus-within` regression guard).
- `StatusSections`: headers and counts; empty hidden; open-one-closes-other;
  collapse-on-empty; **no session id renders twice anywhere in the sidebar**;
  section `status` agrees with each row's `sessionStatus`.
- `App`/hooks: `statusSections` defaults to `[]`; a parked session selected
  from a group resolves `selectedSession`, agent, and model (the §6.2
  regression guard).

**Manual, required before the PR is marked ready** (CONTRIBUTING: a human must
have *run* the change). There is no Playwright suite for this surface, so this
is the plan's step, not an omission: park a session from a tab row, confirm it
leaves Active and appears under Backlog; select it and confirm title/agent/model
render; reload; restart `seal serve` and confirm it is still parked; set it back
to Recent and confirm it returns; repeat with a legacy `archived` session.
Screenshots in the PR.

## 10. Migration and rollback

**No migration pass.** §3.2 reads every existing session correctly.

**Rollback loses archived-ness, and nothing else.** An older binary ignores
`status` files and reads only the `archived` marker. Because §3.3 deletes that
marker on *every* write (including non-recent ones):

- A session archived **before** the upgrade still has its marker and survives a
  downgrade intact.
- A session archived **after** the upgrade has only a `status` file, so a
  downgrade shows it as **Recent** — not Archived.
- A session parked at `finished`/`backlog`/`icebox`/`canceled` likewise shows as
  Recent. That is the correct degradation: it is visible, not hidden.

So the marker path is one-way, and the archived-ness of anything archived after
the upgrade is lost on downgrade. Iteration 2's claim that "archived sessions
keep their marker, they are never rewritten" was false for post-upgrade
archives. Nothing else is lost: no transcripts, no tabs, no metadata, and no
session disappears. The alternative — writing the marker *as well as* the
status file for `StArchived` — would preserve downgrade fidelity at the cost of
the dual representation §3.3's invariant exists to eliminate. **Declined**: the
invariant is worth more than downgrade fidelity for a UI hint that one click
restores.

**The Step A redundancy (§4.4) is temporary**, ends when Step B lands, and is a
superset on the wire rather than a loss.

## 11. Risks

| Risk | Mitigation |
|---|---|
| Five collapsed headers (180px) plus an open section squeeze the scroll region | One bounded wrapper with `maxHeight: 50%` + inner scroll + sticky headers (§6.5), not a per-section cap. |
| `createPortal` menu desyncs from a scrolling row | Reposition on scroll/resize; close when the trigger leaves the viewport (§6.3). |
| Parked and active overlap while a turn runs | Amendment A1 makes this the intended behaviour: a send moves the session into Active Tabs and leaves its status alone, so closing the tab re-parks it. Only `/bg` is exempt. |
| `StatusMenu` is the only close affordance for session tabs | Tab removal happens **first and unconditionally** (§5.2); keyboard-operable (§6.3). |
| Three `status`-ish names (`TabInfo.status`, `SessionInfo.sessionStatus`, `sessionStatusLabel`) | Distinct types/keys/identifiers; wire key renamed; both definitions commented (§2.3). |
| Pre-existing: no rate limiting on any gateway route, so the new PUT is loopable, and each call triggers a full session scan + broadcast | Recorded, not fixed here — matches every other route; filed as a follow-up (§12). |

## 12. Work units

Each unit is independently committable with `make check` green. The ordering is
chosen so that **no commit ever leaves a session unreachable or a tab
unclosable**.

| WU | Content | DoD |
|---|---|---|
| **WU1** | `Seal.Session.Status` + `StatusSpec` pure tests; cabal/test-Main wiring | `make check` green; three properties (`wire∘parse`, rejects near-misses, `settableStatuses` order) pass |
| **WU2** | `Path.sessionStatusPath`; shared `writeFileAtomic0600`; `readSessionStatus`/`updateSessionStatus`; Store grouped lister (preserving corrupt-skip) + filters + archived delegate; rewrite the `ApiSpec.hs:2174` disk assertion (§3.4) | New IO tests green; existing archive **behaviour** green (200, hides from `/api/sessions`, unarchive restores); the three direct-marker fixtures still green via legacy read |
| **WU3** | `RouteSessionStatus` (3 edits) + `dispatchApi` arm + OpenAPI mirror + `ApiRouteSpec` 88; `removeTabAt` + `removeTabForSession`; migrate `handleTabRemove`/`handleTabDestroy` to `removeTabAt` | `PUT /status` works; traversal test 400; count test green; **both** primitives' concurrency tests pass; existing close/destroy behaviour unchanged; sidebar untouched |
| **WU4** | `sessionInfoJson` `SessionStatus` param + wire key; its callers `API.hs:389,397` + `MachineDisplaySpec` (5 sites); partition new signature + `PartitionSpec`; `statusSections` + `stepARecent` (§4.4 Step A) | `GET /api/lists` carries `statusSections` **and** `recentSessions` still holds statused sessions; partition properties pass; existing frontend tests pass |
| **WU5** | **Nothing to build** (§2.2). Add the `SendSpec`/`ApiSpec` guards for amendment A1 | Send to a parked session auto-tabs it; `/bg` does not; status unchanged; **closing that tab re-parks it in its section** (requirement 12's second clause) |
| **WU6** | `StatusMenu` + CSS class; frontend types/hooks/App plumbing incl. **all** `findSession` call sites; `statusSessions` | Menu tests incl. keyboard/Tab reachability; parked session selected → title/agent/model resolve |
| **WU7** | §4.4 Step B (stop projecting `stepARecent`) + `StatusSections` accordion + rows (pill + menu) + Recent rows get the menu; delete `ArchiveButton`/`UnarchiveButton` | Accordion tests; no-duplicate-row test; header count; empty hidden; `recentSessions` no longer holds statused sessions |
| **WU8** | Replace ✕ on session tab rows with `StatusMenu`; `RunningHarnesses`/`ActiveTabs` prop threading | Session tab: menu, no ✕. Harness tab: ✕, no menu. No tab unclosable |
| **WU9** | Optimistic override (§6.6) + tests; manual run + screenshots; PR | Override dropped on confirm; no vanishing row; manual checklist in §9 done |

WU8 comes after WU6/WU7, so the ✕ survives until the menu exists and is
tested. At no commit is there a session tab with no close path.

**Final review** after WU9: cross-unit integration check (a statused session
that also has a tab, an archived session with a legacy marker, a
harness-tab-backed session that stays in Recent), then `self-reflect`, then PR.
