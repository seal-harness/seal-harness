# Execution State
<!-- updated: 2026-12-05 -->

## Current Position
- Active work unit: WU8 (Manual run, self-reflect, PR)
- Current phase: IMPLEMENT
- Retry count: 0

## Pre-flight
- Branch `session/sidebar-statuses` at 6ecb932, cut from main. Confirmed.
- Baseline green: `make check` passes on the branch tip. Two pre-existing
  test-isolation flakes found and characterised (see Blocked/Notes), neither
  caused by this branch:
  - `Seal.Command.New` WU-10 cases: `NewSpec.tempSealPaths` builds its dir from
    a per-process counter (`uniqueCounter`, starts at 0), so a
    `$TMPDIR/seal-new-spec-0` left by an earlier run is reused with its old
    sessions still on disk. Fails on a re-run in the same TMPDIR; passes with a
    fresh TMPDIR. Use a fresh TMPDIR for every full run.
  - `Seal.Gateway.Stream` "broadcastLists delivers to a connected client":
    10 s WebSocket timeout hit under full-suite load. Passes in isolation.
- `expectedRouteCount` is 93 (`test/Seal/Gateway/ApiRouteSpec.hs:17`). WU2 → 94.

## Work Unit Status
| WU | Status | Phase | Retries |
|----|--------|-------|---------|
| WU1 | COMPLETE | COMMITTED 79ccf88 | 1 |
| WU2 | COMPLETE | COMMITTED a43d1dd | 1 |
| WU3 | COMPLETE | COMMITTED 53a297f | 1 |
| WU4 | COMPLETE | COMMITTED e32633a | 1 |
| WU5 | COMPLETE | COMMITTED 9c88392 + 6868997 | 1 |
| WU6 | COMPLETE | COMMITTED 237b49c | 0 |
| WU7 | COMPLETE | COMMITTED 93e7ef6 | 1 |
| WU8 | IN-PROGRESS | IMPLEMENT | 0 |

## Blocked / Escalated
None.

## WU1 notes
- Adversarial review found a real defect on pass 1: `readSessionStatus` gated on
  `doesFileExist`, which is FALSE for a directory, so a directory at the status
  path fell through to the legacy marker (StDone) instead of shadowing it
  (StActive). Fixed with `doesPathExist`. The test that named that row was
  vacuous (no marker planted); it now plants one and was observed failing
  `expected StActive, but got StDone` against the old gate.
- Also strengthened the 0644->0600 case to assert inode identity, because the
  mode change alone would also pass an in-place write + chmod.
- Follow-up, outside the DoD and not fixed: `doesPathExist` follows symlinks, so
  a DANGLING symlink at the status path reports absent and would consult the
  marker. Fails in the same fail-open direction; worth a regression test when
  someone next touches this read.

## WU2 notes
- Adversarial review found two issues on pass 1, both real and both fixed:
  (a) `ApiRouteSpec` asserted the route COUNT (94) but nothing pinned the
  `routeMeta` arm's METHOD — a wrong verb there compiles and ships silently,
  because the runtime dispatches on path segments and OpenApi pins only the
  path. Added a case pinning `routeMeta RouteSessionStatus` to `M.put`, and
  verified it fails `expected "PUT", but got "POST"` when the arm is changed.
  (b) an orphaned haddock (a polling doc) sat directly above `snapshotTree`,
  so the function it belonged to was documented by the wrong paragraph. Moved.
- The coder subagent timed out at 1200 s without writing its report, but all
  five wiring edits and the tests had already landed; I verified the tree
  rather than re-running the unit.
- Whole-suite flake seen once: `Seal.Gateway.Stream` "puts the session event
  number..." failed with a 404 WebSocket HandshakeException. Root cause is
  `Seal.TestHelpers.FreePort.withFreePort`, which picks a RANDOM port and hopes
  it is free (no reservation), and `StreamSpec`'s helper catches only
  IOException/ConnectionException, not HandshakeException. Pre-existing: neither
  file is in this branch's diff. WU2's new tests bind no port. Recorded, not
  fixed here.

## WU3 notes
- **The whole-suite gate caught a real regression that the targeted specs did
  not**: feeding the partition `listSessions <> listArchivedSessions` (necessary
  so a marker-archived session lands under Done) made marker-archived sessions
  leak into `recentSessions`, because `listSessions` excludes them but the
  concatenation does not. Two pre-existing `ApiSpec` cases failed. Fixed by
  giving `partitionSessions` the archived id set and subtracting it from the
  two LEGACY buckets. This is the argument for running the full gate rather
  than trusting targeted specs.
- Adversarial review found that the subtraction was then exercised by NO unit
  test (all ten `partitionSessions` call sites passed `Set.empty`); only the
  slower ApiSpec case guarded it. Added three cases, including a non-vacuity
  companion that reproduces the exact bug by passing `Set.empty`, and verified
  all three fail with `expected [s1] / but got [arch1, s1]` when the filter is
  removed.
- Frontend: `decodeLists` rebuilds the frame from an explicit key list, so
  `statusSections` had to be added there or a WS frame would drop it silently.
- Whole-suite flake seen once more (a different `Seal.Gateway.Stream` case, 10 s
  WebSocket timeout). Same pre-existing `FreePort` random-port race; passes on
  re-run.

## WU4 notes
- Adversarial review found the write-failure test was VACUOUS: it planted a
  directory at the status path, but `readSessionStatus` resolves a directory to
  `StActive` (WU1's deliberate rule), so the already-active short-circuit meant
  `updateSessionStatus` was never called and the `Left` arm never ran. Fixed by
  extracting `handlePromotionResult` and driving the arm directly against a
  `Left`. The directory case is kept but re-labelled for what it really shows.
- A second pass found the failure test only asserted non-throwing, so a silent
  `Left _ -> pure ()` would have passed. It now installs a capture logger and
  asserts the `WarningS` line is emitted; verified RED with
  `predicate failed on: []` when the log call is removed.
- Process lesson: `cabal build all` does NOT build the test suite. An import
  error in `SendSpec` survived a green `build all` and only surfaced in the
  full gate. Use `cabal build test:tests` for a test-side compile check.

## WU5 notes
- The highest-risk unit. Implemented by the orchestrator rather than a coder
  subagent, because it is compile-coupled across seven files and both earlier
  coders hit limits on exactly that shape.
- Adversarial review found a real ARCHITECTURE bug: the rail's view model was
  computed in `SessionRail` (which never subscribed to the optimistic parking
  store) while `RailList` subscribed and read a stale prop. So the row did not
  move at once — requirement 4's core promise — and the refusal line was
  unreachable. No test could catch it, because none clicked a menu item.
  Fixed by subscribing where the model is computed, plus a rendered test that
  clicks a menu item against a request that never settles; verified RED by
  removing the subscription.
- Also fixed: `listed()` was dead code (the override never dropped), the foot
  controls were gated on the empty state (a filter that emptied the rail could
  never be widened), and `sessionKeyTarget` re-derived groups instead of taking
  the rail's view model (keyboard could walk a different order than the screen).
- Follow-up from re-review: the `listed()` handshake lived in `RailList`, which
  unmounts when the narrow panel closes; lifted to `SessionRail` (6868997).
- RED evidence for the three load-bearing claims, each verified by mutating the
  code back: the tabbed-Done showstopper fails against "a tab forces Active";
  `parkingChoices` fails against "a parked row never offers Active"; `noSessions`
  fails against counting only the legacy buckets.
- Pre-existing, NOT caused by this branch: `Transcript.browser.test.tsx >
  remembers the reading place` fails in the browser project. Confirmed by
  stashing all frontend changes and re-running.

## WU6 notes
- Clean pass: adversarial review found nothing on the first attempt. The coder
  subagent completed within budget.
- RED-verified by mutation: filtering backlog (fails "backlog never thins"),
  dropping the tabbed half of `keep` (fails "a tabbed or waiting Done session
  stays"), and the Sunday->Monday week start (verified the fixture dates
  independently: 2026-11-29 really is a Sunday).

## WU7 notes
- Large unit, done in one commit with the 7a/7b split as an ordering rather than
  a two-commit split (add the control, then delete — briefly two controls, never
  zero; the plan says this is a size choice, not a correctness one).
- Adversarial review raised four findings. Three were real and fixed:
  (1) the PageHead "accepts a change" test only asserted the menu OPENED, so a
  menu that wrote nothing passed; it now records the write and fails
  `expected [] to deeply equal [{id:'s1', to:'active'}]`;
  (2) the portal menu documented a scroll hazard but only listened for `resize`;
  it now closes on `scroll` in the CAPTURE phase, because the rail scrolls an
  inner element and `scroll` does not bubble;
  (3) a dead duplicate `.parking-menu` CSS block from WU5 (its class no longer
  existed) competed with WU7's with a different min-width; removed.
- The fourth finding was ADJUDICATED AS A CONSTRAINT CORRECTION: the reviewer's
  "no Archive UI anywhere" grep hit `components/Sidebar.tsx`, which is the
  PREVIOUS app (?ui=old). The frozen requirements say it is not touched at all
  by this work. The DoD line was over-broad; the requirement wins. Recorded here
  so the decision is on the record rather than inferred from silence.
- e2e: reconciled 8 specs' worth of removed behaviour (Active tabs -> Active,
  Idle -> activity labels, archived/read-only/Restore journeys -> status
  journeys), added 41-rail-statuses.spec.ts, and added the Today-window step the
  new spec had first skipped. 299 pass; all 9 failures reproduce on the parent
  commit with this branch's frontend stashed (Files view + timing flakes).
- The visual screenshot check CANNOT run on this macOS host: only
  `e2e/visual/reference/linux` is committed. It is a Linux CI gate.

## Gate History
- Design Review Gate: closed 2026-12-04. PM + Security APPROVED; Architect 4,
  Designer 3, CTO 1 blockers — all fixed.
- Plan Review Gate: closed 2026-12-04. Feasibility FAIL (6), Completeness FAIL
  (5), Scope FAIL (3) — all 14 findings fixed.
