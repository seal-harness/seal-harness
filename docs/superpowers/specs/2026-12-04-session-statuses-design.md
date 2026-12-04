## 6. Testing

### 6.1 The QuickCheck claim was wrong, and this is what replaces it

An earlier draft said the partition properties were "as in the existing spec".
They are not: `test/Seal/Tabs/PartitionSpec.hs` imports no `Test.QuickCheck` and
contains examples only, and `test/Seal/TestHelpers/Arbitrary.hs` has no
`SessionMeta`, `TabList`, `SessionId` or `TabRef` instance. **There is no
precedent to copy** — the generators are new work, and they must be bounded:

- `genSessionStatus` over the four constructors (trivial, bounded).
- `genSessionMeta`: a `SessionId` from a small fixed pool (so collisions are
  reachable), a `smLastActive` drawn from a bounded list of instants, and
  `smChannel` drawn from `["cli", "web", "bg"]` — `bg` matters because it is
  filtered.
- `genTabList`: 0–4 tabs over the same `SessionId` pool, with `BoundSession` and
  `BoundHarness` mixed.

**Non-vacuity is asserted, not assumed.** Every property carries a companion
example with at least one session, because a property over an empty session list
holds trivially and would pass forever while the rail rendered nothing. The
mutual-exclusion property additionally asserts that its own generated case
includes at least one tabbed-and-parked session — the case the earlier draft got
wrong — and fails loudly if the generator stops producing one.

The properties: (1) no `SessionMeta` appears in two buckets; (2) the union of the
buckets is exactly the input, minus `/bg`; (3) `psByStatus` follows
`settableStatuses` order and omits empty groups.

### 6.2 Backend

`test/Seal/Session/StatusSpec.hs` (new): wire round-trip over the bounded enum;
exact-lowercase rejection (`"Backlog"`, `"backlog "`, `""`, `"icebox"`, `"done "`);
`settableStatuses` covers every constructor exactly once in declared order.

`StoreSpec.hs` (extend): every read-total row of §1.4; the marker-removal
invariant of §2.2 step 4; 0600/0700 modes proven by overwriting a pre-existing
0644 inode (the existing "0700 dir, 0600 file" idiom at `StoreSpec.hs:49`);
and "no `session.json` → no directory, no file". **That last test must not call
`seedSession`**, or it asserts against a directory that already exists and passes
vacuously.

`PartitionSpec.hs`: §6.1's properties, plus the examples the properties cannot
express — a `done` session **with** a tab lands in `psByStatus` (the showstopper
this design exists to avoid); a `/bg` session lands in no bucket; the input is
`listSessions <> listArchivedSessions` so a legacy-marker session is present.

`ApiSpec.hs`: each word round-trips; `active`/unknown/missing/wrong-type → 400;
unknown session → 404; traversal → 400 **and nothing written anywhere**; mid-turn
set succeeds and the turn still completes; `GET /api/lists` carries
`statusSections` and per-session `sessionStatus`; a legacy marker session appears
under `done`; `archivedSessions` still carries the `done` group so the previous
app keeps rendering. The mid-turn case **cannot** use `SendSpec`'s
`BlockingProvider` — it is defined in `SendSpec.hs:212-215` and that module
exports only `(spec, turnFailureSpec)`. It moves to
`test/Seal/TestHelpers/` and both specs import it.

`OpenApiSpec.hs`: `/api/sessions/{id}/status` is present in `paths`. Without
this, a missed `OpenApi.hs` arm passes every count-based test.

`SendSpec.hs`: a send to a parked session promotes it to `active` **before the
turn ends** — asserted while `BlockingProvider`'s MVar is still empty, because
`handleSend` returns before the forked turn starts and asserting straight after
it races the fork rather than the turn end. The test polls with a bounded
`waitFor` while blocked, then releases the MVar and waits for idle. `rpGate`'s
`RecordingProvider` (which gates only the first call and records requests) is the
better instrument where it fits.

### 6.3 Frontend

Pure functions: `parkingChoices`, `parseWindow`, `windowStart` (local midnight,
Monday-start week, month start), `withinWindow`, `visible` — including "backlog
never thins", "a tabbed or needs-you `done` stays visible", and "`all` is the
identity" — plus the new grouping and the new `listOrder`.

Components: `StatusMenu` (keyboard open/arrows/select/Escape, outside-click,
focus returns to the trigger, no item for the current status, trigger reachable
by keyboard and never `display: none`); the rail (four sections, no Idle, no
Archived, no Harnesses, collapsed by default, one open at a time, every session
row has a menu, **no session id rendered twice**, no harness rows at all);
`SessionPage` (no read-only state, no Restore); `PageHead` (parking control, no
Archive button). `findSession` over `statusSections`.

`list.test.ts` and `navigation.test.ts` are **rewritten**, not trimmed (§3.2).

**What `make check` does not run.** `make check` is build + test + lint +
`frontend-test`, and `frontend-test` runs `--project core --project ui --project
old`. It does **not** run `--project browser` (that is `npm run test:browser`,
CI-only) and does not enforce coverage (that is `make coverage`). So:
hover-dependent and portal/layout assertions are browser-project tests and are
marked **CI-only**, and the coverage claim is tied to `make coverage`, not to
`make check`.

### 6.4 E2E

One Playwright journey: park a session from Active → it leaves Active and appears
under Backlog; **narrow the window to `Today` and it still shows** (the earlier
draft said "widen", which was vacuous — Backlog is never filtered, so it shows at
every setting); promote it back to Active; reload and the status holds.

### 6.5 The regression test the reviewers asked for

Mark a **tabbed** Active session Done and assert it appears under Done — not
nowhere. That single assertion catches the showstopper, and it belongs in both
`PartitionSpec` (backend) and `SessionRail.test.tsx` (frontend).

---

## 7. Risks

| Risk | Mitigation |
|---|---|
| A session vanishes from the rail | Status wins over the tab (§2.4) so a parked-but-tabbed session is always in its section; mutual exclusion + completeness are properties with a non-vacuity companion; `all` is the default window; backlog is never filtered; tabbed/needs-you rows are never filtered. |
| A parked session disappears when marked Done | §6.5, in both specs. |
| Keyboard user cannot change status | Trigger is `opacity:0` at rest but in the tab order; asserted before any removal reasoning. |
| Keyboard navigation silently truncated | `listOrder` is rewritten with the groups and gets a named test (§3.2). |
| Status write races the turn engine | Separate file, single writer; `session.json`'s writer is not touched (§2.2). |
| Legacy archived session reappears as active | `done` fallback; the partition input includes `listArchivedSessions`; both tested. |
| Previous app breaks | Its routes stay; `archivedSessions` is populated from `done`; a test asserts the old shapes still decode. |
| Silent 404 from a missed dispatch arm | Five named edits (§2.5); `expectedRouteCount` 93 → 94; `OpenApiSpec` asserts the path. |
| `/bg` sessions newly surfacing in Active | Filtered in the partition; tested. |
| `cabal` / `test/Main.hs` merge hotspots | Keep edits minimal; rebase before the PR. |
