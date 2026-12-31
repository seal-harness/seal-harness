# Implementation plan — a schedule that runs a program

<!-- requirements: docs/superpowers/requirements/2026-12-30-cron-run-program-requirements.md (frozen 2026-12-30) -->
<!-- design: docs/superpowers/specs/2026-12-30-cron-run-program-design.md (rev 5, design gate PASSED) -->
<!-- branch: feat/cron-run-program -->
<!-- drafted: 2026-12-30 (rev 1) -->

## Gate status

**Design review gate: PASSED 2026-12-31** on design rev 5 (rounds 1–3 →
findings fixed; round 4 → architect APPROVED, security APPROVED).

**Operator sign-off: 2026-12-31, "defaults"** — the three open items in design
§6 taken with their defaults: (1) `[cron] allowed_programs` in
`security.toml` accepted as designed (fail-closed); (2) the three accepted
facts: program output as a cron session's first message under gateway
autonomy, stdout git-committed into `~/.seal/config`, an allow-list entry
letting an agent compose argv/workdir/cadence for that binary; (3) the form
hint naming the allow-list is **declined**.

**Plan review gate**: see the triage section appended by each revision.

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
   (message text or the program schedule's optional message).
5. The mechanical call sites named in the design compile:
   `Ops/Cron.hs` (`renderJob`), `Gateway/API.hs` (`cronEditableJson`,
   `cronJobSummaryJson`, `cronJobDetailJson`), `Serve.hs` (`cjPrompt` read →
   `CtMessage` branch), and the tests that build a `CronJob`:
   `TypesSpec.hs:244`, `StoreSpec.hs:31`, `SchedulerSpec.hs:37`,
   `OperationsSpec.hs:242,364`, `ApiPreambleSpec.hs:235,243`,
   `BroadcastSpec.hs:233`, `CronSpec.hs:214`.
6. A new message job's behaviour is unchanged: `OperationsSpec` +
   `CronSpec` message cases pass untouched (same assertions, `prompt` field).

**File scope**
- `src/Seal/Cron/Types.hs`
- `src/Seal/Cron/Operations.hs`
- `src/Seal/ISA/Ops/Cron.hs`
- `src/Seal/Gateway/API.hs`
- `src/Seal/Command/Serve.hs`
- `test/Seal/Cron/TypesSpec.hs`
- `test/Seal/Cron/StoreSpec.hs`
- `test/Seal/Cron/SchedulerSpec.hs`
- `test/Seal/Cron/OperationsSpec.hs`
- `test/Seal/Gateway/ApiPreambleSpec.hs`
- `test/Seal/Gateway/BroadcastSpec.hs`
- `test/Seal/ISA/Ops/CronSpec.hs`

---

## WU-2 — `Seal.Cron.Program` (pure): argv split, path shape, allow match, output prefix, prompt

**Depends on**: WU-1 (types for `CronProgram`)
**DoD**
1. `src/Seal/Cron/Program.hs` exports:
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
   FilePath, psLimit :: Int }`, `ProgramExit (PeExited !Int | PeTimedOut !Int)`,
   `ProgramOutcome { poExit, poStdout, poStdoutChars }`,
   `uioProgramRun :: Maybe OutputSink -> ProgramSpec -> IO (Either UntrustedErr ProgramOutcome)`.
   **No new `UntrustedErr` constructor** — spawn failure is `UeIo`, no local
   executor is `UeExec ExecNotImplemented`; `renderUntrustedErr` and
   `WorkdirFs`'s match are untouched.
2. `Seal.Tools.Exec.Proc.drainCharsBounded :: Int -> Handle -> IO ()` is not
   the right shape: it is `drainCharsBounded :: IORef (Text, Int) -> Int ->
   Handle -> IO (Text, Int)`-style so the caller keeps the `IORef`; **implement
   exactly what the design says (D3)**: reads chunks to EOF, counts code
   points (multi-byte straddling a chunk boundary counted once), keeps the
   first N code points, discards leading whitespace before keeping, never
   closes the pipe, writes its kept prefix + running count into the `IORef`
   as it goes. stderr drained chunk-by-chunk on its own thread and dropped.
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
5. `Seal.Tools.Exec.ProgramRunSpec` wired in `seal-harness.cabal` +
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
   decode-failure test for a malformed entry type; `TemplatesSpec`: the
   `sampleSecurityConfig` gains `scCron` so the "every leaf key" gate covers
   the new section, and the commented-header list gains `# [cron]`.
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
1. `Seal.ISA.Ops.Cron`: `CronFireOutcome (CronSessionStarted !SessionId |
   CronProgramStarted)`, `CronFireDelegate = CronJob -> UTCTime -> IO
   (Either Text CronFireOutcome)`; the `CRON_MANAGE` schema gains `kind`,
   `program`, `args`, `workdir`, `message_after`; **`authorizeCronManage`'s
   two arms** (`Ops/Cron.hs:248-258` `CaCreate` and `:262-263` `CaUpdate`'s
   `hasField`) accept a program-only create/update; `renderJob` renders the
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
   (pure, the whole-job rules of design D7); `createJob` takes a
   `NewCronJob` record instead of ten positional arguments; `validateUpdate`
   ends in `validateJob`; `CronUpdate` gains the four program fields and a
   `kind` field.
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
   PUT with program fields + `last_run`; `ApiPreambleSpec` still passes.
7. `Seal.Cron.Scheduler`'s export list, `Seal.Cron.Backends`'s `bCronFire`
   signature, and every `csFireDelegate` lambda in tests (11 in
   `SchedulerSpec`) compile.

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
1. Requirements, design (rev 5), this plan committed on the branch.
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
   defaults taken listed (design §6 items 1–3: allow-list accepted, three
   accepted facts, form hint declined), the user-visible text not in the
   requirements listed (the lead-in; the cut-off line; `arguments ≤ 1,000`;
   the `~/.seal/` refusal; stderr not stored; output git-committed), and the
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
