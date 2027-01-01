# Implementation plan — a schedule that runs a program

<!-- requirements: docs/superpowers/requirements/2026-12-30-cron-run-program-requirements.md (frozen 2026-12-30) -->
<!-- design: docs/superpowers/specs/2026-12-30-cron-run-program-design.md (rev 7, design gate PASSED) -->
<!-- branch: feat/cron-run-program -->
<!-- drafted: 2026-12-30 (rev 6 — plan gate rounds 1-5 triage applied) -->

## Gate status

**Design review gate: PASSED 2026-12-31** on design rev 5 (rev 6 pins the drain signature only) (rounds 1–3 →
findings fixed; round 4 → architect APPROVED, security APPROVED).

**Operator sign-off: 2026-12-31, "defaults"** — all five design §6 items
taken with their defaults; the "Recorded operator sign-off" block below uses
the design's own numbering and is the authority.

**Plan review gate**: round 1 — feasibility FAIL, completeness FAIL, scope
FAIL (triaged below, rev 2). Round 2 — **scope PASS**, feasibility FAIL (1
blocker), completeness FAIL (3 blockers) → triaged, rev 3. Round 3 — **scope
PASS** again, feasibility FAIL (1 blocker), completeness FAIL (3 blockers) →
triaged, rev 4. Round 4 — **scope PASS**, feasibility FAIL (2 blockers),
completeness FAIL (4 blockers) → triaged, rev 5. Round 5 — **scope PASS**
(4th time), feasibility FAIL (1 blocker), completeness FAIL (4 blockers) →
triaged below, rev 6. **Gate budget spent (5 rounds against a 3-round
budget).** Round 5's findings were ownership/consistency only — no design
defect — and rev 6 applies them. The plan is presented to the operator with
this history; no round 6 is run.

## Plan-gate triage (rev 5 → rev 6)

| # | Finding | Reviewer | Rev 6 change |
|---|---|---|---|
| 1 | WU-1's `CronFireDelegate` retype left production sites unowned (`Scheduler.hs:168,176`; `Serve.hs:522-523`; `Ops/Cron.hs:202`) and WU-1's scope could not fix them | Feasibility r5 (1) | **the delegate change moves wholly to WU-6**, with the scheduler wiring it belongs to: WU-1 touches no delegate type — only `CronTask`/`CronProgram`/`cjTask`/`CronRun` fields and their construction sites. WU-6 owns the type move to `Seal.Cron.Types`, the 3 production sites, the 15 test lambdas and `Backends.hs:30` |
| 2 | Header mis-cited design §6 numbering (item 1 gate, 2 facts, 3 hint) | Completeness r5 (1) | the header points at the corrected block instead of re-numbering |
| 3 | Delegate-lambda ownership self-contradicted (WU-1 DoD 1 vs DoD 5 vs WU-6 DoD 7); `Backends.hs` in WU-1's DoD but only WU-6's scope | Completeness r5 (2) | all delegate-lambda edits and `Backends.hs` are WU-6's; WU-1's scope drops the delegate note |
| 4 | 15th `CronUpdate` literal `API.hs:1436-1440` (`parseCronUpdateInput`) unowned | Completeness r5 (3) | WU-6 DoD 4 names 15 literals: 13 `OperationsSpec`, `Ops/Cron.hs:156-165`, `API.hs:1436-1440` |
| 5 | stale "design rev 5" in two places; `Proc.hs:222`/`Ops/Cron.hs:164` drifts | Completeness r5 (4), Feasibility r5 minor | fixed to rev 7, `Proc.hs:222`, `Ops/Cron.hs:156-165` |


## Plan-gate triage (rev 4 → rev 5)

| # | Finding | Reviewer | Rev 5 change |
|---|---|---|---|
| 1 | **Import cycle**: `Schedule.hs:39` imports `CronFireDelegate` from `Seal.ISA.Ops.Cron`, and WU-6 makes `ISA.Ops.Cron` import `Seal.Cron.Scheduler` (for `fireGuarded`/`cronGuardsPass`) | Feasibility r4 (1) | **design rev 7 + WU-1/WU-6**: `CronFireOutcome` and `CronFireDelegate` move to `Seal.Cron.Types` (a shared leaf); `ISA.Ops.Cron` re-exports them; `Scheduler` imports from `Types`; `Backends`'s import moves too. `ISA.Ops.Cron → Scheduler` is then acyclic |
| 2 | WU-5 leaves the tree red: `SecurityConfig`'s new `scCron` breaks three full-field literals in `SecuritySpec.hs:39,88,531` (`genSecurityConfig`) | Feasibility r4 (2) | WU-5 DoD 4 names those three literals (plus `TemplatesSpec.hs:373`, already named) |
| 3 | `handleUpdate`'s `CronUpdate` literal (`Ops/Cron.hs:156-164`) owned by no WU | Completeness r4 (1) | WU-6 DoD 4 names it (14 `CronUpdate` literals: 13 in `OperationsSpec` + 1 in `Ops/Cron.hs:156-164`) |
| 4 | `HardenedBuildSpec`'s three assertions are in WU-6's file scope but no DoD owns them; plan mis-cites "DoD 7" | Completeness r4 (2) | WU-6 DoD 7 now states the three assertions explicitly |
| 5 | Constraints map row 6 cites a `ProgramRunSpec` assertion absent from WU-3 DoD 4 | Completeness r4 (3) | WU-3 DoD 4 gains the case: "a program whose stdout is arbitrary text — nothing in the run parses it (no `ASK_HUMAN`, no reply reader)" |
| 6 | Sign-off numbering wrong in two places (plan:13-17, plan:600) | Completeness r4 (4) | both places use design §6's numbering, as the corrected block does |


## Plan-gate triage (rev 3 → rev 4)

| # | Finding | Reviewer | Rev 4 change |
|---|---|---|---|
| 1 | WU-2's `programFailureText :: ProgramExit -> Text` forward-references `ProgramExit`, which WU-3 introduces in another module — WU-2 cannot compile as scoped | Feasibility r3 (1) | **`ProgramExit` (and `ProgramOutcome`) move to WU-2's `Seal.Cron.Program`** (pure data, no executor import); WU-3's `UntrustedIO` imports them from `Seal.Cron.Program`. WU-2 no longer names a type that arrives later; the dependency runs WU-2 → WU-3 only |
| 2 | The rollback statement is false: `ToJSON` always writes `prompt` and the old decoder reads it (`.:` accepts `""`), so after a rollback a program schedule loads silently as a message schedule with an empty message (not a load error) | Completeness r3 (1) | §Rollback rewritten: a program job loads as a **message schedule with an empty prompt** and would open blank-message sessions; the safeguard is the instruction to delete/re-create program schedules on rollback; message schedules are unaffected |
| 3 | The sign-off block mis-cites design §6: item 1 is the declined form hint, item 2 is the gate + three facts, item 3 is the text-not-in-requirements list (missing) | Completeness r3 (2) | the "Recorded operator sign-off" block now uses design §6's **actual numbering and wording** (1 declined hint; 2 gate + three facts; 3 the text list; 4 the counter divergence; 5 the empty-state sentence) |
| 4 | Two sets of record-construction sites unowned: nine test `CronRun` literals (`StoreSpec.hs:45`; `SchedulerSpec.hs:51,182,233,326,359,416,480,492`) and the 13 `CronUpdate` literals (`OperationsSpec.hs:217,228,249,258,267,276,285,294,313,326,341,354,371`) | Completeness r3 (3) | WU-1 DoD 5 names the nine test `CronRun` literals; WU-6 DoD 4 names the 13 `CronUpdate` literals; both files are already in those WUs' scopes |
| 5 | two user-visible strings not in the frozen list and not in WU-9 DoD 6's enumeration: `Off: the program runs without a session.` and the `The program is running.` row state | Scope r3 (non-blocking) | WU-9 DoD 6 names both, so they reach the PR body |


**Recorded operator sign-off — design §6 items, defaults taken 2026-12-31
("defaults")**, numbered as the design numbers them:

1. **NEW REQUIREMENT declined** — the form hint naming the allow-list is not
   built.
2. **Gate surface accepted** — `[cron] allowed_programs` in `security.toml`,
   fail-closed, as designed; plus the three accepted facts: (a) program output
   is a cron session's first message under the gateway's autonomy,
   `cronSpawnBlocklist` unwired; (b) stdout is stored and git-committed into
   `~/.seal/config`, a tree an agent may commit to; (c) an allow-list entry
   lets an agent run that binary with agent-chosen arguments, workdir and
   cadence.
3. **Text not in the requirements, recorded for the PR body / CHANGELOG** —
   the `The scheduled program printed:` lead-in; the `… cut off (N characters
   in all)` line in the session prompt; `arguments ≤ 1,000 chars`; the
   `~/.seal/` refusal; stderr not stored; run-row output is git-committed;
   and (rev 4 additions from the scope reviewer) `Off: the program runs
   without a session.` and `The program is running.`.
4. **Divergence accepted** — a program job advances `cjLastFire`/`cjRunCount`
   on a failed fire; a message job keeps today's no-advance behaviour (the fix
   for the re-fire-every-tick pathology; the frozen text says runs count
   alike).
5. **Empty-state sentence as frozen** — the message-schedule reading drops
   "Each run opens its own session.".

## Plan-gate triage (rev 2 → rev 3)

| # | Finding | Reviewer | Rev 3 change |
|---|---|---|---|
| 1 | WU-1 leaves the tree red: `src/Seal/Cron/Scheduler.hs:153-159` constructs `CronRun` with all six fields (`-Wmissing-fields` under `-Werror`), and WU-1's scope omits `Scheduler.hs` | Feasibility r2 (1) | WU-1 file scope **gains `src/Seal/Cron/Scheduler.hs`** (the `pendingRun` construction only: `crOutput = Nothing, crOutputChars = Nothing`); DoD 5 names it |
| 2 | WU-1's `NewCronJob` refactor leaves `handleCreate`'s `"create requires {prompt:string}"` arm (`Ops/Cron.hs:93`) unowned | Completeness r2 | WU-1 DoD 4: `handleCreate` builds `NewCronJob` from today's fields (the prompt arm stays, message jobs only); the arm's program branch is **WU-6 DoD 1** (the three arms named) |
| 3 | Two design deviations (§6 items 4 and 5) not in the plan's recorded sign-off list | Completeness r2, Scope r2 (CONSTRAINT CORRECTION) | the "Recorded operator sign-off" block above lists all five items |
| 4 | line drift: `createJob` call at `Ops/Cron.hs:103` (not `:100`); `CaCreate` arm `248-257`; plan says design "rev 5" | Feasibility r2 minor | corrected in WU-1 and WU-6 |


## Plan-gate triage (rev 1 → rev 2)

| # | Finding | Reviewer | Rev 2 change |
|---|---|---|---|
| 1 | `BroadcastSpec.hs:221,228` call `createJob` positionally and `:233` has a `csFireDelegate` lambda; the file is in no WU's scope, so WU-6 leaves the tree red | Feasibility 1, Completeness 3 | WU-1 DoD 5 owns `BroadcastSpec.hs`'s `createJob` call sites (they compile against WU-1's types, not WU-6's `NewCronJob` — see #2); **`createJob`'s signature change moves to WU-1** (where `CronJob` already changes) so WU-1 fixes every `createJob` caller in one place: `OperationsSpec` (~35 calls), `BroadcastSpec:221,228`, `Ops/Cron.hs:100`, `API.hs:1260`. `BroadcastSpec:233` is a delegate lambda → WU-6 scope |
| 2 | WU-1 DoD 5 lists `test/Seal/ISA/Ops/CronSpec.hs:214` as "a test that builds a `CronJob`" — it is a `CronFireDelegate` lambda | Feasibility 2 | DoD 5 split: the `CronJob`-construction sites (WU-1) from the delegate-lambda sites (WU-6): `CronSpec.hs:214` and `BroadcastSpec.hs:233` move to WU-6 |
| 3 | WU-6 DoD 7 says 11 `csFireDelegate` lambdas in `SchedulerSpec`; there are 13 (`:98,120,138,157,194,216,245,265,283,302,340,367,392`) plus `BroadcastSpec:233` and `CronSpec:214` — and the two latter are in no scope | Feasibility 3, Completeness 2 | DoD 7 names the 13 lines and both other files; `BroadcastSpec.hs` and `CronSpec.hs` are in WU-6's file scope |
| 4 | WU-3 DoD 2 prescribes an `IORef`-first `drainCharsBounded` while design :298 pins `Int -> Handle -> IO (Text, Int)` | Feasibility 4, Completeness 4 | one shape: `drainCharsBounded :: IORef (Text, Int) -> Int -> Handle -> IO ()` (the `IORef` is how the timeout arm sees the partial output — design D3's own sentence); the design's §D3 is corrected in the same rev (design rev 6, one line) |
| 5 | `Seal.Cron.Backends` is not a module — it is `Seal.Core.Backends` | Completeness 1 | DoD 7 corrected |
| 6 | Constraint 6 ("a program run cannot ask a person anything") has no plan item | Completeness 5 | §"Constraints map" below: constraint 6 is satisfied by there being **no session and no ASK_HUMAN path** in a program run (a program's stdout is argv-level text, never routed to the human); a `RunnerSpec` case asserts no `rdOpenSession` call happens when `cpMessageAfter` is false, and `ProgramRunSpec` asserts the drain never interprets output |
| 7 | Done-when 9 ("tests that fail against the code before this change") has no red-first item | Completeness 5 | §"TDD rule" below: each WU's new tests are written first and shown red against the pre-WU tree (the plan's DoD items are the red tests) |
| 8 | Rollback is not mentioned | Completeness 5 | §"Rollback" below |
| 9 | No backend kind-switch test | Completeness 6 | WU-6 DoD 6 adds `OperationsSpec` cases: message→program without a program is refused; program→message without a prompt is refused; a valid switch persists `kind` |
| 10 | Scope: WU-3's new capability method vs reusing `uioBinExec`/`CaptureSpec`; the plan never states what `CaptureSpec` cannot express | Scope 1 | §"Why not `uioBinExec`" below restates design D3's two facts (plain path caps at 50,000 bytes with no total; `readBounded` closes the pipe → SIGPIPE) and names the rejected alternative (`CaptureOutput` variant + `crTotalChars`) — both are design text; the plan now carries them so the reviewer need not re-derive them |


## Constraints map (requirements → plan)

| Requirement constraint | Where it is met |
|---|---|
| 1. nothing interpreted by a shell | WU-2 (`splitProgramArgs` + `mkBinArg`), WU-3 (`proc` RawCommand, `ProgramRunSpec` argv-literal cases) |
| 2. only an operator-allowed program runs | WU-5 (`[cron] allowed_programs`), WU-4 (`rdAllowed` + `pathInside`), WU-6 (fire-time gate) |
| 3. runs on the machine Seal runs on | WU-3 (local arm only; remote arm `UeExec ExecNotImplemented`); WU-6 (CPP refusal under `remote-only-untrusted`) |
| 4. a program cannot run forever | WU-3 (`race` vs `threadDelay psLimit`, process-group kill); WU-4 (`PeTimedOut` → `stopped after N seconds`) |
| 5. output never silently cut | WU-2 (`renderOutputPrefix` + cut line), WU-3 (code-point count), WU-8 (`… cut off (N characters in all)`) |
| 6. a program run cannot ask a person anything | **by construction**: a program run has no session, no `ASK_HUMAN` path, and no reader of its stdout except the run row. `RunnerSpec`: no `rdOpenSession` call when `cpMessageAfter` is false; `ProgramRunSpec`: output is text only, never parsed. Nothing in the programme reads a reply |
| 7. failure rules unchanged | WU-6 (`fireGuarded`, `checkAutoDisable`, one-shot on `Right` only, overlap + budget); WU-4 (`rdOnFailed` on all five failure sources) |
| 8. a message schedule is untouched | WU-1 (decode compat), WU-6 (`renderJob`, `handleTrigger` message path, `cronFireDelegate` message branch), WU-8 (figures note, no `Last output` row) |

## Rollback

The whole feature is additive behind the `kind` discriminator, and each WU
is independently revertible; the only cross-WU coupling is `cjTask` (WU-1).

**What a rollback does to data** (stated correctly — `ToJSON` always writes
`prompt`, and the old `FromJSON` reads it with `.:`, which accepts `""`):

- **A message schedule** written by this branch carries `kind: "message"` and
  `prompt`; the old codec ignores `kind` and reads `prompt` — it loads and
  fires unchanged.
- **A program schedule** written by this branch carries `kind: "program"`,
  `prompt: ""` (when no message was written), and the four program fields the
  old codec ignores. After a rollback it **loads without error as a message
  schedule with an empty prompt** — and would then fire on its schedule and
  open blank-message sessions (the old delegate's leading-`/` guard passes on
  `""`). So the rollback procedure is: **delete or re-create every program
  schedule before reverting the branch**, and check `kind` in the stored job
  files (`~/.seal/config/cron/jobs/*.json`) first. The new run-row fields
  (`crOutput`, `crOutputChars`) are `.:?` and decode to `Nothing` on the old
  code — harmless.

## Why not `uioBinExec` (the simpler alternative, rejected)

`uioBinExec` (`UntrustedIO.hs:150`) already carries the exit code (`eoCode`)
and a `CaptureSpec` for file capture. Two facts stop it meeting Done-when 3
and 5 unchanged (design D3): its plain path caps at 50,000 **bytes** with no
count of the total, and `readBounded` closes the pipe at the cap, SIGPIPEing
the child (`Proc.hs:222`) — a program printing more than its output buffer
would be killed by its own output. The rejected alternative was a new
`CaptureOutput` variant plus a `crTotalChars` on `CaptureResult`; that
changes `BIN_EXEC`'s capture semantics for every live session. The new
method is smaller in blast radius. The cron runner's `rdRun` is injected, so
the seam is also the test point.

## TDD rule

Each WU's new test cases are written first and **shown red against the tree
before that WU's implementation** (Done-when 9). The DoD test bullets are
that red set. The final WU records in the PR body which tests were seen red
and, for the manual-only path (design §5), that it was run by hand.

## What this builds

A second kind of cron schedule — **run a program** — that runs a program with
literal argv on its schedule, writes no session unless the program printed
something and the person asked for one, and shows the last run's output on the
schedule's page. Per the design (rev 5):

- `CronJob.cjTask :: CronTask` (`CtMessage Text | CtProgram CronProgram`), flat
  JSON, existing job files decode unchanged (D1).
- Operator gate `[cron] allowed_programs` in `security.toml`, boot-only,
  fail-closed, matched on canonical paths, with three warnings in the
  commented template (D2).
- `uioProgramRun` on the local executor + a code-point drain in `Proc.hs`,
  single-attempt timeout, concurrent stderr drain, `IORef` partial output (D3).
- `CronFireOutcome`; `fireGuarded`/`cronGuardsPass` (budget
  `defaultMaxConcurrent`); program jobs advance counters on `Left`; message
  trigger unchanged; program trigger guarded (D4).
- `Seal.Cron.Runner` — the gate, fork and completion, testable with fakes (D5).
- `CronRun.crOutput`/`crOutputChars`; `last_run` in the detail JSON;
  completion announces `ChangedSchedules` (D6).
- REST + `CRON_MANAGE` carry `kind`, `program`, `args`, `workdir`,
  `message_after`; `validateJob` whole-job check; `NewCronJob` record (D7).
- Web form: What-it-runs radiogroup, program fields, conditional message
  fields, program-only `Last output` block row, kind-aware `fieldProblems`,
  `NewScheduleEditor` reachable for a program schedule (D8).

## Order

`WU-1 → WU-2 → WU-3 → WU-4 → WU-5 → WU-6 → WU-7 → WU-8 → WU-9` — **each WU
leaves the tree compiling and its own tests green.**

- **Types first (WU-1)**, because every later WU reads `cjTask`; the whole
  tree is fixed in that one WU (the mechanical call sites the design names).
- **Pure core before IO (WU-2)**, so the runner has honest pure pieces to
  test against.
- **The executor seam (WU-3)** before the runner (WU-4) that uses it.
- **The gate config (WU-5)** before the gateway wiring (WU-6) that reads it.
- **Backend behaviour before the web form (WU-7)** so the page has a working
  API; **WU-8** the form; **WU-9** docs, gates, the manual run, PR.

---

## WU-1 — `CronTask`/`CronProgram` types, run-row output fields, JSON, call sites

**Depends on**: none
**DoD**
1. `src/Seal/Cron/Types.hs`: adds `CronTask (CtMessage !Text | CtProgram !CronProgram)`,
   `CronProgram { cpProgram, cpArgs, cpWorkdir, cpMessageAfter }`;
   `CronJob` replaces `cjPrompt` with `cjTask :: !CronTask`; `CronRun` gains
   `crOutput :: !(Maybe Text)` and `crOutputChars :: !(Maybe Int)`.
   **`CronFireDelegate` is NOT touched in this WU** — the delegate type change
   and its move to `Seal.Cron.Types` are WU-6's, with the scheduler wiring
   they belong to, so the tree compiles after WU-1 with today's delegate
   untouched.
2. `ToJSON`/`FromJSON` as design D1: `kind` absent → `CtMessage`; `kind =
   "program"` → `CtProgram`; `prompt` is `.:?` on decode with `""` default and
   always written; `program`, `args`, `workdir`, `message_after` always
   written; `crOutput`/`crOutputChars` are `.:?`.
3. `TypesSpec`: a message job and a program job round-trip; a pre-change job
   JSON (no `kind`, `prompt` present) decodes to `CtMessage`; a run row
   without the output fields decodes.
4. `Operations.hs`'s `CronJob` construction site (`createJob`, `applyUpdate`)
   maps today's `prompt` to `CtMessage`; `cjPrompt` reads in
   `Operations.hs` become a small `jobPrompt :: CronJob -> Text` helper
   (message text or the program schedule's optional message). **`createJob`
   takes a `NewCronJob` record in this WU** (not WU-6), so every positional
   caller is fixed in the one WU that changes `CronJob`: `OperationsSpec`
   (~35 calls), `BroadcastSpec.hs:221,228`, `Ops/Cron.hs:103`, `API.hs:1260`.
   **`handleCreate`** (`Ops/Cron.hs:93-103`) builds `NewCronJob` from today's
   fields; its `"create requires {prompt:string}"` arm stays message-only in
   this WU — the program branch is WU-6 DoD 1.
   `validateJob` is a thin whole-job wrapper over today's rules in this WU
   (the program rules arrive with the fields in WU-6).
5. The `CronJob`-construction call sites compile: `Ops/Cron.hs` (`renderJob`),
   `Gateway/API.hs` (`cronEditableJson`, `cronJobSummaryJson`,
   `cronJobDetailJson`), `Serve.hs` (`cjPrompt` read → `CtMessage` branch),
   and the tests that construct a `CronJob`: `TypesSpec.hs:244`,
   `StoreSpec.hs:31`, `SchedulerSpec.hs:37`, `OperationsSpec.hs` (`cjPrompt`
   assertions), `ApiPreambleSpec.hs:235,243`, `BroadcastSpec.hs:221,228`.
   (`CronSpec.hs:214` and `BroadcastSpec.hs:233` are `CronFireDelegate`
   lambdas, not `CronJob` constructions → WU-6.) **`CronRun` is constructed
   in `src/Seal/Cron/Scheduler.hs:153-159`** (`pendingRun`) and in **nine
   test literals** (`StoreSpec.hs:45`; `SchedulerSpec.hs:51,182,233,326,359,
   416,480,492`): WU-1 adds `crOutput = Nothing, crOutputChars = Nothing` to
   all ten, else `-Wmissing-fields` fails the build. (`CronRun` has no other
   construction in `src/`.)
6. A new message job's behaviour is unchanged: `OperationsSpec` +
   `CronSpec` message cases pass untouched (same assertions, `prompt` field).

**File scope**
- `src/Seal/Cron/Types.hs`
- `src/Seal/Cron/Operations.hs`
- `src/Seal/Cron/Scheduler.hs` (`pendingRun` construction only)
- `src/Seal/ISA/Ops/Cron.hs`
- `src/Seal/Gateway/API.hs`
- `src/Seal/Command/Serve.hs`
- `test/Seal/Cron/TypesSpec.hs`
- `test/Seal/Cron/StoreSpec.hs`
- `test/Seal/Cron/SchedulerSpec.hs`
- `test/Seal/Cron/OperationsSpec.hs`
- `test/Seal/Gateway/ApiPreambleSpec.hs`
- `test/Seal/Gateway/BroadcastSpec.hs` (`createJob` call sites only — its
  `csFireDelegate` lambda at `:233` is WU-6's)

---

## WU-2 — `Seal.Cron.Program` (pure): argv split, path shape, allow match, output prefix, prompt

**Depends on**: WU-1 (types for `CronProgram`)
**DoD**
1. `src/Seal/Cron/Program.hs` exports — **including the executor's outcome
   types** (`ProgramExit (PeExited !Int | PeTimedOut !Int)`, `ProgramOutcome
   { poExit, poStdout, poStdoutChars }` — pure data, no executor import; WU-3
   imports them from here, so the dependency runs WU-2 → WU-3 and WU-2 needs
   nothing from WU-3):
   `splitProgramArgs :: Text -> Either Text [BinArg]`,
   `isAllowedProgram :: Set FilePath -> FilePath -> Bool`,
   `pathInside :: FilePath -> FilePath -> Bool` (segment-wise, on canonical
   paths — shaped on `Seal.Security.Path`'s post-canonicalization re-check),
   `renderOutputPrefix :: Text -> Int -> (Text, Bool)` (prefix ≤ 4,000 code
   points, was-cut),
   `renderSessionPrompt :: Text -> Text -> Bool -> Text` (lead-in, output,
   cut line, message),
   `programFailureText :: ProgramExit -> Text` (`exited with status N` /
   `stopped after N seconds`) and `programPathShape :: Text -> Either Text ()`
   (name | `/abs` | `~/…` | `./…`, no NUL/newline, 1–255).
2. `splitProgramArgs`: splits on whitespace **without** quoting; `a;b`, `&&`,
   `$HOME`, `*`, quotes are single words passed through; empty/whitespace →
   `[]`; a NUL word is refused via `mkBinArg`.
3. `pathInside`: pure segment containment; a `..`-bearing input is **not**
   silently normalised here — the caller canonicalizes first (D2/D5).
4. `renderOutputPrefix`: 3,999 → as-is no cut; 4,000 → as-is no cut; 4,001 →
   4,000 + cut; `prop`: length ≤ 4,000 and the given total is preserved.
5. `renderSessionPrompt`: never starts with `/` for any output (`prop` over
   outputs beginning `/`, `#`, whitespace); cut line only when cut, ending
   `… cut off (N characters in all)` with the number grouped
   (`toLocaleString`-style `12,340`); message omitted when empty.
6. `programFailureText`: `exited with status 2`, `stopped after 120 seconds`.
7. New test module `test/Seal/Cron/ProgramSpec.hs`, hspec + QuickCheck: all
   the above, including `isAllowedProgram` membership and the empty-set
   property ("empty set refuses everything").
8. Wired: `Seal.Cron.Program` in `seal-harness.cabal` `exposed-modules:` and
   `Seal.Cron.ProgramSpec` in the test-suite `other-modules:` +
   `test/Main.hs`.

**File scope**
- `src/Seal/Cron/Program.hs` (new)
- `test/Seal/Cron/ProgramSpec.hs` (new)
- `seal-harness.cabal`
- `test/Main.hs`

---

## WU-3 — executor seam: `ProgramSpec`/`ProgramExit`/`ProgramOutcome`, `uioProgramRun`, the drain

**Depends on**: WU-2 (`splitProgramArgs`, pure helpers)
**DoD**
1. `Seal.Tools.Exec.UntrustedIO` + `UIO.hs` + `UIO/Internal.hs`:
   `ProgramSpec { psProgram :: BinName, psArgs :: [BinArg], psWorkdir ::
   FilePath, psLimit :: Int }` (defined here, next to `BinName`/`BinArg`
   reuse), `ProgramExit` and `ProgramOutcome` **imported from
   `Seal.Cron.Program` (WU-2)**,
   `uioProgramRun :: Maybe OutputSink -> ProgramSpec -> IO (Either UntrustedErr ProgramOutcome)`.
   **No new `UntrustedErr` constructor** — spawn failure is `UeIo`, no local
   executor is `UeExec ExecNotImplemented`; `renderUntrustedErr` and
   `WorkdirFs`'s match are untouched.
2. `Seal.Tools.Exec.Proc.drainCharsBounded :: IORef (Text, Int) -> Int ->
   Handle -> IO ()` (design D3's shape, with the `IORef` as the partial-output
   channel the timeout arm reads; design §D3 is corrected to this signature in
   rev 6): reads chunks to EOF, counts code points (multi-byte straddling a
   chunk boundary counted once), keeps the first N code points, discards
   leading whitespace before keeping, never closes the pipe, writes its kept
   prefix + running count into the `IORef` as it goes. stderr drained
   chunk-by-chunk on its own thread and dropped.
3. The local arm (`mkLocalUntrustedIO`): `withManagedProcess` + `proc`
   (RawCommand, no shell), `cwd = psWorkdir`, inherited environment,
   `std_in = NoStream`, `race` run vs `threadDelay psLimit`, loser cancelled
   (bracket cleanup kills the process group); on timeout the arm reads the
   `IORef` for the partial output and returns `PeTimedOut psLimit`; no retry.
   The remote arm and the stub return `UeExec ExecNotImplemented`.
4. Tests (`test/Seal/Tools/Exec/ProgramRunSpec.hs`, new): a program printing
   5,000 spaces then `hi` → prefix `hi`, total 5,002; a multi-byte character
   straddling the 4,000 boundary counted once; a program printing 100 KB does
   not fail with a broken pipe; **a program writing 1 MB to stderr and exiting
   0 completes and does not time out**; a program that never exits returns
   `PeTimedOut` within the limit and the partial output is preserved; argv is
   literal (`a;b`, `$HOME`, `*` reach the program as typed); a missing binary
   is `UeIo`/`UeExec`, never a shell.
5. `ProgramRunSpec` also asserts **constraint 6**: the program's stdout is
   arbitrary text — nothing in the run parses it, routes it to a human, or
   answers anything (no `ASK_HUMAN`, no reply reader); the value is
   `Text` in and `Text` out.
6. `Seal.Tools.Exec.ProgramRunSpec` wired in `seal-harness.cabal` +
   `test/Main.hs`.

**File scope**
- `src/Seal/Tools/Exec/UntrustedIO.hs`
- `src/Seal/Tools/Exec/UIO.hs`
- `src/Seal/Tools/Exec/UIO/Internal.hs`
- `src/Seal/Tools/Exec/Proc.hs`
- `test/Seal/Tools/Exec/ProgramRunSpec.hs` (new)
- `seal-harness.cabal`
- `test/Main.hs`

---

## WU-4 — `Seal.Cron.Runner` (IO, fakes) + `CronRun` output fields on write

**Depends on**: WU-2, WU-3
**DoD**
1. `src/Seal/Cron/Runner.hs` (new, IO): `RunnerDeps` record exactly as design
   D5 (`rdAllowed`, `rdHome`, `rdSealHome`, `rdPathEnv`, `rdLimitSecs`,
   `rdResolve`, `rdRun`, `rdWriteRun`, `rdAnnounce`, `rdOpenSession`,
   `rdOnFailed`), `startProgram :: RunnerDeps -> CronJob -> UTCTime -> IO
   (Either Text ())`, and the completion path in the forked thread.
2. Start (design D5 steps 1–6, **workdir first**): workdir (`Nothing` →
   `rdHome`; `~/…`; `rdResolve` + `doesDirectoryExist`; `pathInside
   rdSealHome`), then program (`~/`; `./…` joined to the workdir; bare name
   searched in `rdPathEnv`; `rdResolve` + `doesFileExist`), then `pathInside`
   + `rdAllowed`, then `splitProgramArgs`; every refusal is `Left text`;
   `Right ()` after `forkIO`.
3. Completion: `rdRun`; `PeTimedOut n` → `CrFailed` `stopped after n
   seconds`; `PeExited n≠0` → `CrFailed` `exited with status n`; `PeExited 0`
   with `cpMessageAfter` and a non-blank kept prefix → `rdOpenSession` with
   `renderSessionPrompt` (row stays `Running` with `crSessionId`, or
   `CrFailed` on `Left`); otherwise `CrCompleted` with output fields.
4. Every `CrFailed` write (timeout, non-zero exit, `rdRun` `Left`,
   session-open `Left`) is followed by `rdOnFailed`; the completion write is
   guarded by `crStartedAt == startedAt` (deliberately **not** terminal-
   guarded — design D5), then `rdAnnounce`.
5. `test/Seal/Cron/RunnerSpec.hs` (new, fakes): refusal cases (`not found`,
   `not allowed`, workdir missing, workdir `~/x/../.seal/keys` refused
   **canonically**, program that is a directory → `not found`); success with
   no message → `CrCompleted`, no session callback, output fields set;
   success + output + box on → session callback receives the composed prompt;
   `PeTimedOut` → Failed `stopped after N seconds`; `PeExited 1` → Failed
   `exited with status 1`; one case per failure source that `rdOnFailed` is
   called; completion for an older start time leaves a newer row alone;
   completion announces; **a slow fake `rdRun` returns from `startProgram`
   before the completion** (tick does not block).
6. Wired: `Seal.Cron.Runner` in `exposed-modules:`, `Seal.Cron.RunnerSpec` in
   the test suite + `test/Main.hs`.

**File scope**
- `src/Seal/Cron/Runner.hs` (new)
- `test/Seal/Cron/RunnerSpec.hs` (new)
- `seal-harness.cabal`
- `test/Main.hs`

---

## WU-5 — operator gate: `[cron] allowed_programs` in `security.toml`

**Depends on**: WU-2 (`pathInside`)
**DoD**
1. `src/Seal/Config/Security.hs`: `CronFileConfig { cfcAllowedPrograms :: ![Text] }`,
   `scCron :: !(Maybe CronFileConfig)` on `SecurityConfig`, codec
   `Toml.dioptional (Toml.table cronConfigCodec "cron")`, and
   `allowedProgramsFromSecurity :: SecurityConfig -> [Text]` (raw entries; the
   canonicalisation is IO in WU-6). An absent `[cron]` table or an empty list
   → `[]`.
2. The three narrow writers gain a `scCron` unchanged-assertion (D2):
   `updateAccessControlSection`, `updateVaultKeySection`,
   `updateAllowLocalhostSection` — a codec regression that drops `[cron]` is
   refused, not committed.
3. `config/templates/security.toml`: a commented `[cron] allowed_programs`
   block with the **three warnings** (D2): (a) fail-closed default (absent or
   empty = nothing runs); (b) an interpreter/shell entry grants unattended
   code execution; (c) an entry lets an agent run that binary with
   agent-chosen arguments and workdir on an agent-chosen cadence; and (d) the
   output is stored and git-committed into `~/.seal/config`, a tree an agent
   may commit to. (Count as the design: three warnings plus the storage note.)
4. A `SecuritySpec` round-trip test with `[cron] allowed_programs`, and a
   decode-failure test for a malformed entry type; **the three full-field
   `SecurityConfig` literals `SecuritySpec.hs:39,88,531` (`genSecurityConfig`)
   gain `scCron = Nothing`** (else `-Wmissing-fields`); `TemplatesSpec`: the
   `sampleSecurityConfig` (`:373`) gains `scCron` so the "every leaf key" gate
   covers the new section, and the commented-header list gains `# [cron]`.
5. `Seal.Config.Security` exports `allowedProgramsFromSecurity` and the new
   types; `SecuritySpec` + `TemplatesSpec` pass.

**File scope**
- `src/Seal/Config/Security.hs`
- `config/templates/security.toml`
- `test/Seal/Config/SecuritySpec.hs`
- `test/Seal/Config/TemplatesSpec.hs`

---

## WU-6 — scheduler, delegate, gateway wiring, `CRON_MANAGE` fields, REST fields

**Depends on**: WU-1, WU-4, WU-5
**DoD**
1. **The delegate type** (design rev 7): `CronFireOutcome (CronSessionStarted
   !SessionId | CronProgramStarted)` and `CronFireDelegate = CronJob -> UTCTime
   -> IO (Either Text CronFireOutcome)` move to **`Seal.Cron.Types`** (the
   shared leaf — `Scheduler.hs:39` imports the delegate from `ISA.Ops.Cron`
   today, and `ISA.Ops.Cron` must import the scheduler's guards, so leaving it
   in the opcode module is an import cycle). `ISA.Ops.Cron` re-exports both;
   `Scheduler.hs:39` and `Backends.hs:30` import from `Seal.Cron.Types`.
   **This WU retypes every delegate site**: the 3 production sites
   (`Scheduler.hs:168` `csFireDelegate scheduler job` and `:176-181` the
   `Right sessionId` arm; `Serve.hs:522-523` the delegate; `Ops/Cron.hs:202`
   `fire job`) and the 15 test lambdas — 13 in `SchedulerSpec`
   (`:98,120,138,157,194,216,245,265,283,302,340,367,392`),
   `BroadcastSpec.hs:233`, `CronSpec.hs:214`. `Seal.ISA.Ops.Cron`: the `CRON_MANAGE` schema gains `kind`,
   `program`, `args`, `workdir`, `message_after`; **`authorizeCronManage`'s two arms** and `handleCreate`'s third arm
   (`Ops/Cron.hs:248-257` `CaCreate`, `:262-263` `CaUpdate`'s `hasField`,
   `:93-95` `handleCreate`'s prompt arm) accept a program-only create/update; `renderJob` renders the
   program lines for a program job and leaves a message job byte-identical;
   `handleList` adds `— runs a program` for program rows and a `kinds` map in
   its JSON; `handleTrigger` routes a **program** job through the guarded
   fire and leaves a **message** job's path unchanged.
2. `Seal.Cron.Scheduler`: `fireNow :: CronStore -> CronFireDelegate -> UTCTime
   -> CronJob -> IO (Either Text CronFireOutcome)`; exported
   `cronGuardsPass :: CronStore -> Int -> UTCTime -> CronJob -> IO Bool` (the
   overlap check on the newest row + the active-runs budget) and `fireGuarded
   :: CronStore -> Int -> CronFireDelegate -> UTCTime -> CronJob -> IO
   (Either Text CronFireOutcome)`; `fireIfDue` calls `fireGuarded` with
   `csMaxConcurrent` (no duplicated check); program jobs advance
   `cjLastFire`/`cjRunCount` on `Left`; a one-shot switches off on the
   `Right` branch only (`SchedulerSpec`: a one-shot refused at the gate stays
   enabled).
3. `Seal.Command.Serve.cronFireDelegate`: for a message job, today's body
   unchanged returning `Right (CronSessionStarted sid)`; for a program job,
   `startProgram deps job startedAt` → `Left e` ↦ `Left e`, `Right ()` ↦
   `Right CronProgramStarted`; `RunnerDeps` built from the gateway's refs
   (`secRef` + `allowedProgramsFromSecurity` canonicalised once at boot,
   `toolTimeoutConfig`, `paths`, the local executor, `csUpdateRun`,
   `broadcastChanged broker ChangedSchedules`, `checkAutoDisable`); the
   whole program branch CPP-gated so under `REMOTE_ONLY_UNTRUSTED` it returns
   `Left "cron programs run on the machine Seal runs on, which this build
   does not have"` without forking.
4. `Seal.Cron.Operations`: `validateJob :: CronJob -> Either Text CronJob`
   (pure, the whole-job rules of design D7); `validateUpdate` ends in
   `validateJob`; `CronUpdate` gains the four program fields and a `kind`
   field — **15 `CronUpdate` literals gain the new fields** (else
   `-Wmissing-fields`): the 13 in `OperationsSpec`
   (`:217,228,249,258,267,276,285,294,313,326,341,354,371`),
   **`handleUpdate`'s** (`Ops/Cron.hs:156-165`) and
   **`parseCronUpdateInput`'s** (`API.hs:1436-1440`). (`createJob` took the
   `NewCronJob` record in WU-1.)
5. `Gateway/API.hs`: `cronEditableJson`/`cronJobSummaryJson`/
   `cronJobDetailJson` gain `kind`, `program`, `args`, `workdir`,
   `message_after`; detail gains `last_run` (from `csListRuns jid 1`;
   `cronJobDetailJson`'s signature takes the newest run; its four call sites
   `API.hs:1276,1290,1311,1314` update); create/update parsers accept the
   same keys; the `createJob` call site becomes the record.
6. Tests: `SchedulerSpec` (`fireNow`/`fireGuarded`, guards, counters on
   `Left`, one-shot, five failures → disabled); `CronSpec` (create/read/list/
   update/trigger with kind program, `read` lines, `list` prose + `kinds`,
   program trigger guarded, message trigger unchanged); **`ApiCronSpec`**
   (`test/Seal/Gateway/ApiCronSpec.hs`, the existing `/api/cron` suite) POST/
   PUT with program fields + `last_run`; `ApiPreambleSpec` still passes;
   **`OperationsSpec` kind-switch cases** (message→program with no program is
   refused; program→message with no prompt is refused; a valid switch persists
   `kind`).
7. `Seal.Cron.Scheduler`'s export list, its delegate sites (`:168`,
   `:176-181`), `Serve.hs:522-523`, `Ops/Cron.hs:202`, `Seal.Core.Backends`'s
   `bCronFire` and the 15 test lambdas all compile against the delegate type
   in `Seal.Cron.Types` (WU-6 owns all of them); `HardenedBuildSpec` carries
   **the three source assertions**: (a) the program-run entry is CPP-gated under
   `REMOTE_ONLY_UNTRUSTED`; (b) `uioProgramRun` is called only from
   `Seal.Cron.Runner`; (c) `pathInside` is applied to both the program path
   and the workdir in `Runner.hs`.

**File scope**
- `src/Seal/ISA/Ops/Cron.hs`
- `src/Seal/Cron/Scheduler.hs`
- `src/Seal/Cron/Operations.hs`
- `src/Seal/Command/Serve.hs`
- `src/Seal/Gateway/API.hs`
- `src/Seal/Core/Backends.hs`
- `test/Seal/Cron/SchedulerSpec.hs`
- `test/Seal/Cron/OperationsSpec.hs`
- `test/Seal/ISA/Ops/CronSpec.hs`
- `test/Seal/Gateway/ApiCronSpec.hs`
- `test/Seal/Gateway/ApiPreambleSpec.hs`
- `test/Seal/Gateway/BroadcastSpec.hs` (`csFireDelegate` lambda only)
- `test/Seal/Tools/Exec/HardenedBuildSpec.hs` (the three source assertions: the
  CPP gate, the single caller of `uioProgramRun`, `pathInside` on both paths)

---

## WU-7 — web wire + core: `Schedule` type, kind-aware problems, fields, latestRun

**Depends on**: WU-6 (API shape)
**DoD**
1. `frontend/src/core/api/schedules.ts`: `Schedule` gains `kind: 'message' |
   'program'`, `program`, `args`, `workdir: string | null`, `messageAfter`,
   and `latestRun?: { status, error, output, outputChars, endedAt } | null`
   (**not** `lastRun` — that is the last-fire timestamp); decoder reads the
   flat wire keys with backward-compatible defaults (`kind` absent →
   `'message'`); `NewSchedule` and the encoders carry the five fields.
2. `frontend/src/core/automation/schedules.ts`: `ScheduleFields`, `EMPTY_NEW`
   (`kind: 'message'`), `fieldsOf`, `changeFrom`, **`KEYS`/`same`**,
   `scheduleFields`/`newScheduleFields` decoders all gain the five;
   `scheduleWords` widens to `Pick<Schedule, 'schedule' | 'kind'>` and appends
   ` · runs a program` for a program schedule; `fieldProblems(f)` becomes
   kind-aware with the exact messages (design D8): `Add a program to run.`,
   program length (255), `A program can't be in Seal's own folder (~/.seal).`,
   `Use a name, an absolute path, or one starting with ~/.`, args length
   (1,000), workdir shape + `~/.seal` lines, message rules only where a
   message is required.
3. vitest: `fieldProblems` per kind (each new message); `changeFrom` +
   `KEYS`/`same` for a kind-only edit produces a draft; the decoder on a
   program job and on one without `kind`; `latestRun` wiring; `scheduleWords`
   suffix.

**File scope**
- `frontend/src/core/api/schedules.ts`
- `frontend/src/core/automation/schedules.ts`
- `frontend/src/core/automation/schedules.test.ts`

---

## WU-8 — web form: What-it-runs, program fields, Last output, list + new editor

**Depends on**: WU-7
**DoD**
1. `ScheduleFormFields.tsx`: a labelled `role="radiogroup"` of the house
   `label.option` tiles (`Message an agent` / `Run a program`); for program:
   Program (placeholder `~/bin/check-mail`), Arguments, Working directory
   (hint verbatim `Empty: your home directory. The program runs on the machine
   Seal runs on.`), *Message the agent after the run* checkbox (its own
   `aria-describedby` hint; unticked hint `Off: the program runs without a
   session.`; ticked hint verbatim from the requirements); Agent/Provider/
   Model/Message show for message schedules always and for program schedules
   only when ticked; fields keep typed values across a kind switch. Each new
   field has its id and `aria-invalid`/`aria-describedby` like the existing
   fields.
2. `ScheduleEditor.tsx`: head line `Runs a program on a schedule` for a
   program job (the blocked-draft note keeps precedence); the "Not saved. Fix
   the …" reason list gains `program`/`args`/`workdir`; `ConflictNotice` rows
   gain What it runs, Program, Arguments, Working directory, Message-after.
3. `NewScheduleEditor.tsx`: `typed`, `missing`, `why` are kind-aware;
   `Add a name, schedule and program.`; Create reachable for a program
   schedule.
4. `ScheduleFigures.tsx`: note kind-conditional (`Each run runs this program.
   Times are in this browser's time zone.` vs today's sentence); **program
   schedules only** a `Last output` **block row** (label line + `pre-wrap`,
   `overflowWrap: 'anywhere'`, bounded `maxHeight`, `overflow: 'auto'`); all
   states from the design D8 table; the cut-off line ends `… cut off (12,340
   characters in all)` with `toLocaleString('en')`, never `output.length`;
   a blank kept prefix → `The last run printed nothing`.
5. `SchedulesPage.tsx`: widened `scheduleWords`; frozen empty-state text.
6. vitest/component tests: `Last output` each state; message schedule renders
   no `Last output` row and keeps today's figures note.

**File scope**
- `frontend/src/ui/automation/ScheduleFormFields.tsx`
- `frontend/src/ui/automation/ScheduleEditor.tsx`
- `frontend/src/ui/automation/NewScheduleEditor.tsx`
- `frontend/src/ui/automation/ScheduleFigures.tsx`
- `frontend/src/ui/automation/SchedulesPage.tsx`
- `frontend/src/ui/automation/ScheduleFigures.test.tsx` (new — the `Last
  output` states; the one new frontend test file)

---

## WU-9 — docs, gates, manual run, PR

**Depends on**: WU-1..WU-8
**DoD**
1. Requirements, design (rev 7), this plan committed on the branch.
2. `make check` green (Haskell build + tests + hlint; frontend vitest + lint;
   agent-copy drift) **and** `make hardened` green (the hardened build is not
   in `make check`).
3. `make coverage` meets `.coverage-thresholds.json`.
4. **The manual run from design §5**, performed and recorded in the PR body:
   allow-list a program (`printf`) in `security.toml` + restart; create a
   program schedule in the Schedules page on `* * * * *`; watch: no session
   appears; `Last output` shows the text without a reload; an empty-output
   program shows `The last run printed nothing` and opens no session; a
   program exiting 1 shows `The program failed: exited with status 1`; with
   *Message the agent after the run* ticked, a printing program opens one
   session whose first message is the lead-in + output; a `CRON_MANAGE`
   create/read/list/trigger from the TUI. Anything not run is named in *How
   this was verified*.
5. self-reflect learnings committed (if any).
6. Draft PR #504 updated to ready with the template: User impact first, the
   five defaults listed **by design §6 number** (1 declined form hint; 2
   `[cron] allowed_programs` accepted + the three accepted facts; 3 the
   text-not-in-the-requirements list below; 4 the counter divergence; 5 the
   empty-state sentence as frozen), the user-visible text not in the
   requirements listed (the lead-in; the cut-off line; `arguments ≤ 1,000`;
   the `~/.seal/` refusal; stderr not stored; output git-committed;
   `Off: the program runs without a session.`; `The program is running.`),
   and the
   pre-existing issues linked (csNotifyHuman no-op; binAllowList Nothing;
   message-trigger recording gap; csUpdateRun cross-talk; non-atomic
   check-then-exec).

**File scope**
- `docs/superpowers/requirements/2026-12-30-cron-run-program-requirements.md`
- `docs/superpowers/specs/2026-12-30-cron-run-program-design.md`
- `docs/superpowers/plans/2026-12-30-cron-run-program-plan.md`
- PR body (via the PR)

---

## Risks and mitigations

| Risk | Mitigation |
|---|---|
| Removing `cjPrompt` breaks many call sites at once (`-Werror`) | WU-1 fixes every site the design names in the same WU; the list is enumerated in DoD 5 |
| A completion writes over a newer run row | Guarded transformation by `crStartedAt == startedAt` (WU-4 DoD 4) |
| Trigger skips the overlap/concurrency guards | `cronGuardsPass` inside `fireGuarded`, budget `defaultMaxConcurrent`; message path untouched (WU-6 DoD 2) |
| `~/.seal/` refused only lexically | `pathInside` on canonical paths for program and workdir; `RunnerSpec` case with `~/x/../.seal/keys` (WU-4 DoD 5) |
| stderr deadlock → false timeout | concurrent stderr drain + 1 MB stderr test (WU-3 DoD 4) |
| A timed-out run loses its output | the `IORef` partial output (WU-3 DoD 2/3) |
| New `SecurityConfig` field dropped by a codec round-trip | the three writers' `scCron` assertions + `TemplatesSpec` sample (WU-5) |
| A program schedule uncreatable from the page | WU-8 DoD 3 (`NewScheduleEditor`) |
| A kind-only edit is not a draft | `KEYS`/`same` in WU-7 DoD 2 |
| Hardened build broken but `make check` green | `make hardened` in WU-9 DoD 2 + three source assertions (WU-6 DoD 7) |
| A message schedule changes | DoD in each WU: message path byte-identical (`renderJob`, `handleTrigger`, `cronFireDelegate` message branch, form note, no `Last output` row) |
| The manual run (output, session, no-session) is not unit-testable | WU-9 DoD 4 records it; design §4 names it |
