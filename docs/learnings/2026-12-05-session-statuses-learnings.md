# Session statuses in the left session bar — learnings

**Date**: 2026-12-05
**Branch**: `session/sidebar-statuses`
**Scope**: 8 work units, 60 files, ~3900 insertions. Two of the eight units were
implemented by the orchestrator rather than a coder subagent; six went through
the 4-phase loop.

## What the adversarial reviews actually caught

Every one of the first six units FAILED its first adversarial review. That is
the headline: a review that never fails is not doing anything, and this run is
the evidence. Each finding below was a real defect, not a style opinion, and
each was RED-verified by mutating the code back before being accepted as fixed.

| Unit | The finding | Why targeted tests missed it |
|---|---|---|
| WU1 | `doesFileExist` is FALSE for a directory, so a directory at the status path fell through to the legacy marker instead of shadowing it | The test naming that row planted no marker, so it passed via the marker-absent path and asserted nothing about precedence |
| WU2 | Nothing pinned the `routeMeta` arm's METHOD | The runtime dispatches on path segments and OpenAPI pins only the path, so a wrong verb compiles, ships, and 404s silently |
| WU3 | The new test for the archived-id subtraction was exercised by NO unit test — all ten call sites passed `Set.empty` | The behaviour was only guarded by a slower API test in a different file |
| WU4 | The write-failure test was VACUOUS: a directory at the status path reads as `StActive`, so the already-active short-circuit meant the write never ran and the `Left` arm was unreachable | The test planted a directory and asserted "still sent", which is true whether or not the failure path works |
| WU4 | That test's `WarningS` claim was asserted only as non-throwing | A silent `Left _ -> pure ()` passed it |
| WU5 | The rail's view model was computed in a component that never subscribed to the optimistic store, while a child subscribed and read a stale prop — **the row did not move at once**, requirement 4's core promise | No test clicked a menu item and asserted the destination section |
| WU7 | The `PageHead` "accepts a change" test only asserted the menu OPENED | Selection could do nothing and the test passed |

**The pattern**: a test that asserts the *shape* of an interaction (the menu
opened, the page still sent) rather than its *effect* (the write happened, the
row moved, the log line was emitted) passes against a completely broken
implementation. Every one of these is that mistake in a different costume.

## The gate that caught what the unit tests could not

WU3 passed its targeted specs and then **broke two pre-existing API tests in the
full suite**: feeding the partition `listSessions <> listArchivedSessions`
(necessary, so a marker-archived session lands under Done) made marker-archived
sessions leak into `recentSessions`, because `listSessions` excludes them and the
concatenation does not. That would have duplicated every archived session in the
previous app's Recent and Archived lists at once.

Targeted specs cannot see this: the leak is in a *different* caller's
expectations. Run the full gate on every unit, even when the targeted specs are
green.

## Cross-app hazard: "the previous app is untouched" is a claim about behaviour

`?ui=old` shares `core/wire/session.ts`, `list.ts` and the API surface, so "no
shared file changes" was never achievable. What was achievable, and what the
plan correctly demanded instead, is that **no behaviour the previous app relies
on changes**, enforced by tests: the three legacy wire fields decode to exactly
today's shape, `archivedSessions` stays marker-derived and is unchanged by the
feature in both directions, and a legacy-marker session still appears there.

This also produced the one adjudication: a reviewer flagged
`components/Sidebar.tsx`'s `ArchiveButton` against a DoD line that said "no
Archive UI anywhere". That file IS the previous app, which the frozen
requirements forbid touching. **The DoD line was wrong, not the code.** A grep
for "gone" needs its scope stated, or it will demand a requirement violation.

## Process lessons

- **`cabal build all` does not build the test suite.** An import error in
  `SendSpec` survived a green `build all` and only surfaced in `make check`. Use
  `cabal build test:tests` for a test-side compile check.
- **`make check` does not run `--project browser`** and does not enforce
  coverage. A browser-only assertion (`opacity: 0` at rest, `1` on hover) is
  invisible to the local gate; so is a coverage regression.
- **Coder subagents hit 90-turn and 1200 s limits on compile-coupled multi-file
  units.** Two of eight timed out mid-flight (one leaving a compile error); both
  affected units still had their edits landed and were verified rather than
  re-run. Units that are one type change across seven files should be done
  directly, not delegated.
- **`/tmp` debris poisons reruns.** `NewSpec.tempSealPaths` builds its directory
  from a per-process counter that restarts at 0, so `$TMPDIR/seal-new-spec-0`
  left by an earlier run is reused with its old sessions still on disk. Always
  run the suite with a fresh `TMPDIR`.
- **`FreePort` picks a random port and hopes it is free** — no reservation — and
  `StreamSpec`'s helper catches only `IOException`/`ConnectionException`, not
  `HandshakeException`. Under full-suite load this surfaces as a 404 WebSocket
  handshake in whichever port test loses the race. Pre-existing, and worth
  fixing rather than retrying.

## Verification discipline that paid off

- **Mutate the code back and watch the test fail.** For every load-bearing
  claim: the tabbed-Done showstopper fails against "a tab forces Active";
  `parkingChoices` fails against "a parked row never offers Active";
  `noSessions` fails against counting only the legacy buckets; `visible()` fails
  when Backlog is filtered or the tabbed half of `keep` is dropped; the
  `WarningS` assertion fails with `predicate failed on: []`; the "accepts a
  change" case fails with `expected [] to deeply equal [{id:'s1', to:'active'}]`.
- **Prove a flake is pre-existing before blaming the branch.** Every E2E and
  browser failure that survived was re-run with the branch's frontend stashed on
  the parent commit. Three Files-view tests and a Transcript scroll test fail
  identically there; they are not this change.
- **Do the manual run against the real artifact.** The live run is what
  confirmed the showstopper: a *tabbed* session marked Done moved to `Done (1)`
  and did not vanish, and a full reload kept it there. That is a claim no unit
  test can make.

## One mistake worth recording

While cleaning up after the manual run I used
`pkill -f "seal...serve"`, a broad pattern that also matched the operator's own
gateway on port 9090 and killed it. **Kill by explicit PID.** A pattern broad
enough to be convenient is broad enough to hit a process you do not own.
