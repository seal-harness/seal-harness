# A schedule that runs a program — Design

**Date**: 2026-12-30
**Requirements**: `docs/superpowers/requirements/2026-12-30-cron-run-program-requirements.md` (frozen 2026-12-30)
**Branch**: `feat/cron-run-program`
**Prior art**: Hermes Agent (the only one of three harnesses surveyed with a
non-agent cron job — `no_agent=True` + `script` path, stdout is the output,
empty stdout = silent success, mandatory timeout) — see the research synthesis
in the PR conversation. OpenClaw's cron payload is a closed
`systemEvent | agentTurn` union; OpenCode has no scheduler.

> **This document is the design, not the requirements.** User-facing behaviour
> is fixed by the requirements document; this design says how it is built and
> what bounds it.

---

## 1. Problem and approach

Today every `CronJob` is one thing: at its time, the gateway opens a session
and sends it `cjPrompt` (`Seal.Command.Serve.cronFireDelegate`). The
requirements add a second kind of schedule — run a program — that does not
open a session unless the program printed something and the person asked for
a session, and that carries its own operator gate because an unattended
program has no per-call human approval.

The approach:

1. **One job record, a variant for what it runs.** `CronJob` keeps its fields
   and gains a `CronTask` variant (`CtMessage Text | CtProgram CronProgram`),
   encoded flat in JSON so existing job files decode unchanged.
2. **A synchronous-ish fire with an outcome ADT.** `CronFireDelegate` stops
   returning a session id and returns `Either Text CronFireOutcome`
   (`CronSessionStarted SessionId | CronProgramStarted`). The program itself
   runs on a forked thread so the scheduler tick is never blocked by a
   2-minute program; the completion callback (the gateway's, like the turn
   completion handler already is) writes the outcome and the output into the
   run row.
3. **One execution seam.** Program execution is a new capability method on
   `UntrustedIO` (local arm only), taking a validated `ProgramSpec`
   (`BinName` + `[BinArg]` + an absolute cwd) and returning bounded output +
   an exit status. No shell, ever.
4. **Operator gate in `security.toml`.** A new boot-only, human-edited key
   `[cron] allowed_programs`. Absent or empty = nothing may run (fail-closed).
   The gate is checked at fire time, so it holds for jobs created from the
   web page and from `CRON_MANAGE` alike.
5. **The output lives on the run row.** Two optional fields on `CronRun`
   (`crOutput`, `crOutputChars`) keep it with the record of the run, and the
   detail JSON carries a `last_run` object for the page's `Last output` row.

---

## 2. Decisions

### D1 — `CronTask` variant, flat JSON, existing jobs unchanged

```haskell
-- src/Seal/Cron/Types.hs
data CronTask
  = CtMessage !Text          -- ^ the message to send on each run
  | CtProgram !CronProgram   -- ^ run a program on each run
  deriving stock (Eq, Show, Generic)

data CronProgram = CronProgram
  { cpProgram      :: !Text            -- ^ name, /abs/path, or ~/… (1-255 chars)
  , cpArgs         :: !Text            -- ^ words separated by whitespace, no quoting
  , cpWorkdir      :: !(Maybe Text)    -- ^ /abs/path or ~/…; Nothing = home directory
  , cpMessageAfter :: !Bool            -- ^ open a session with the output when it printed
  } deriving stock (Eq, Show, Generic)
```

`CronJob` drops `cjPrompt :: Text` and gains `cjTask :: !CronTask`. Agent,
provider and model overrides (`cjAgentDefId`, `cjProvider`, `cjModel`) stay on
the job: they apply to a message schedule and to a program schedule whose
`cpMessageAfter` is on.

**Wire shape** (job file, `CRON_MANAGE`, REST — one shape, flat):

| JSON key | Meaning |
|---|---|
| `kind` | `"message"` (absent = message) or `"program"` |
| `prompt` | the message — `""` for a program schedule with no message |
| `program`, `args`, `workdir`, `message_after` | program fields; written for every job, read only when `kind = "program"` |

- **Decode**: `kind` absent → `CtMessage` (every job file written before this
  change). `kind = "program"` → `CtProgram` from the four fields; `prompt` is
  `.:?` with `""` default. `ToJSON` always writes `kind` and `prompt`, so a
  round-trip is stable in both directions.
- **Why flat, not nested**: `cronEditableJson` (the `version` hash) and the
  REST body are flat today, and the web form already sends flat keys. Nesting
  would add a second representation to keep in sync for no gain.
- **`version`** (`itemVersion (cronEditableJson j)`): the four new keys join
  `cronEditableJson`, so changing kind or program makes an open edit stale, as
  should be. (Side effect, accepted: every stored job's version hash changes
  once when this ships, so a draft open across the upgrade is refused as
  stale and offered the conflict chooser.)

### D2 — The operator gate: `[cron] allowed_programs` in `security.toml`

**Fact the design must state plainly**: the requirements' "operator's existing
command allow-list" has a *type* but no *configuration* today. `SecurityPolicy
{ spAllowedCommands :: AllowList CommandName, spAutonomy }` exists
(`src/Seal/Security/Policy.hs`) and `isCommandAllowed` reads it, but the only
construction in production is `SecurityPolicy AllowAll autonomy`
(`TurnEngine.hs:417`, `:1949`), and `binExecOp`'s `binAllowList` is wired
`Nothing` (`TurnEngine.hs:418` = "permit any binary"). So a gate must be
introduced, and it must be operator-owned.

```toml
# ~/.seal/security.toml — boot-only, agent-immutable, human-edited
[cron]
allowed_programs = ["/Users/zoe/bin/check-mail", "~/bin/rotate-logs"]
```

- **Where it lives**: `security.toml` (`SecurityConfig`), beside
  `untrusted_execution` and `[gateway]`. It is boot-only and no opcode or
  route can read or write it — the same file that decides where untrusted
  code may run. Hand edit + restart, exactly like `allow_localhost`.
- **Default**: no `[cron]` table, or an empty list → **nothing may run**.
  Every program run fails `not allowed: <program>`, which is a failed run in
  the requirements' sense (counts towards auto-disable). Fail-closed is the
  only safe default for an unattended executable.
- **Entry grammar**: each entry is an absolute path or `~/…`. Anything else
  (a bare name, a relative path) is **ignored** — ignoring narrows the list —
  and the gateway logs one warning at boot naming the entry.
- **Match rule**: the fire-time check canonicalizes the candidate (resolve
  `~/`, join a relative-with-slash to the working directory, search `PATH`
  for a bare name, then `canonicalizePath` — symlinks resolved) to an
  absolute path and tests membership against the entries canonicalized the
  same way at boot. So a symlink whose target is allow-listed passes and a
  symlink pointing elsewhere does not, and `PATH` order cannot change what is
  allowed.
- **Also refused, always**: a program path, or a working directory, that is
  or resolves inside the Seal home (`~/.seal/`) — the project rule that no
  agent-driven path may touch `~/.seal/`. A cron job can be created by an
  agent through `CRON_MANAGE`; this keeps that path closed even if the
  operator allow-listed something under it.
- **Checked at fire time only.** Write time validates shape, not permission:
  the list can change between write and fire (or the file can be replaced),
  and an agent creating a job via `CRON_MANAGE` must hit the same gate.

### D3 — Where the program runs, and through which seam

- **This machine only.** The program runs on the machine `seal serve` runs
  on; the requirements exclude remote machines. So the run uses the **local**
  arm of the executor and ignores machines entirely.
- **A new capability method**, not an opcode:

  ```haskell
  -- Seal.Tools.Exec.UntrustedIO (record field) / Seal.Tools.Exec.UIO (uioProgramRun)
  uioProgramRun :: Maybe OutputSink -> ProgramSpec -> IO (Either UntrustedErr ProgramOutcome)

  data ProgramSpec = ProgramSpec
    { psProgram :: !BinName      -- ^ validated, never raw Text
    , psArgs    :: ![BinArg]     -- ^ validated argv words
    , psWorkdir :: !FilePath     -- ^ absolute, exists, not under ~/.seal
    , psLimit   :: !Int          -- ^ seconds, from ToolTimeoutConfig
    }

  data ProgramOutcome = ProgramOutcome
    { poExit      :: !Int          -- ^ 0 = success
    , poStdout    :: !Text         -- ^ first 4,000 characters printed
    , poStdoutLen :: !Int          -- ^ characters printed in all
    }
  ```

  The **local arm** implements it with `withManagedProcess` (process group +
  kill-on-cleanup, already the house pattern in `Seal.Tools.Exec.Proc`),
  `proc` (RawCommand, no shell), the working directory, the inherited
  environment, and a **single-attempt** timeout: `race` the run against a
  `threadDelay`; the loser is cancelled, which trips the bracket cleanup's
  process-group kill. It returns `UeTimeout` when the clock wins.
  **No retry** — `runWithTimeoutAbortRetry` retries on `ToolTimeout`, which
  is the opposite of what requirement constraint 4 wants ("at the time limit
  it is stopped and the run fails"). One attempt.

  The **remote arm** and the stub return a reason
  (`"cron programs run on the machine Seal runs on, which this executor does
  not have"`); under `-f remote-only-untrusted` the local arm does not exist
  and the gateway's fire path is CPP-gated to return a `Left` with that
  message, like the other `REMOTE_ONLY_UNTRUSTED` arms.

- **Why a capability method and not `uioBinExec`**: `uioBinExec` folds exit
  status into formatted text (`formatExitResult`), discards stderr on
  success, and offers file capture instead of a bounded in-memory prefix —
  none of which gives "exit status N" + "the first 4,000 chars and the total"
  cleanly. A typed outcome is what the run row needs.
- **Arguments**: `CronProgram.cpArgs` is split on whitespace by a pure
  `splitProgramArgs :: Text -> Either Text [BinArg]`, each word through
  `mkBinArg` (rejects NUL). No quoting, no shell; `a;b`, `$HOME`, `*` are
  argv bytes like any other. The split is done at **fire time** from the
  stored text, so the text the person typed round-trips exactly.
- **Timeout**: `ToolTimeoutConfig.ttcDefaultSeconds` from
  `[tool_timeout] default_seconds` (120 unless the operator changed it),
  clamped to `ttcMaxSeconds`. A cron run has no model to pick a
  per-call `timeout`, so there is no per-call choice.
- **Output bound**: the drain counts characters to EOF (so `poStdoutLen` is
  exact) while keeping only the first 4,000. Memory is O(4,000) regardless of
  how much the program prints; time is bounded by the timeout. The stored
  prefix is `renderOutputPrefix` (pure, in `Seal.Cron.Program`): 4,000 chars
  and a boolean "was cut".

### D4 — The fire path: one function, an outcome ADT, a forked program

The signature moves:

```haskell
-- src/Seal/ISA/Ops/Cron.hs
data CronFireOutcome
  = CronSessionStarted !SessionId   -- ^ a turn is in flight; completion arrives later
  | CronProgramStarted              -- ^ a program is running; completion arrives later

type CronFireDelegate = CronJob -> UTCTime -> IO (Either Text CronFireOutcome)
```

`UTCTime` is the **start time** of the run, i.e. the `crStartedAt` of the
pending row. Everything downstream identifies the run by (job id, start
time).

`Seal.Cron.Scheduler` exports one function that both the clock and
`CRON_MANAGE trigger` call:

```haskell
fireNow :: CronStore -> CronFireDelegate -> UTCTime -> CronJob -> IO (Either Text CronFireOutcome)
```

It does what `fireJob` does today — record the Pending row, call the delegate,
then on `Right` stamp `markRunning`, advance `cjLastFire`/`cjRunCount` and
switch a one-shot off; on `Left` move the pending row to Failed and run
`checkAutoDisable` — plus two changes a program job needs:

- **`CronSessionStarted sid`** → `markRunning sid now` (unchanged).
- **`CronProgramStarted`** → `markRunning "" now` — the row stays `Running`
  while the program runs, so `isRunActive` holds and the existing overlap
  protection and concurrency budget cover it with no new code.
- **A program job advances `cjLastFire`/`cjRunCount` on `Left` too.** For a
  message job a fire-time failure leaves `lastFire` alone (the next tick
  retries it, which is today's behaviour and out of scope). For a program
  job a failing program is the normal case, and not advancing `lastFire`
  would fire it again on the very next tick, burning the five-failure budget
  in five minutes instead of five scheduled runs.
- **`CRON_MANAGE trigger` now writes a run row.** Today `handleTrigger` calls
  the delegate directly and records nothing, so its completions vanish
  (the 2026-11-15 lifecycle fix noted it but only for sessions). Routing
  trigger through `fireNow` fixes that for both kinds and is a one-call
  change in `src/Seal/ISA/Ops/Cron.hs`.

**The delegate forks; the scheduler does not block.** `tick` iterates jobs
with `mapM_`, so a delegate that waited for a program would stall every other
job for up to the time limit. The delegate returns `Right CronProgramStarted`
as soon as the gate has passed and the run is forked.

### D5 — The gateway delegate (`Seal.Command.Serve.cronFireDelegate`)

```
cronFireDelegate job startedAt
  | message job   ->  today's body, unchanged, returning Right (CronSessionStarted sid)
  | program job   ->  1. resolve program path (D2): ~/, PATH search, relative join; canonicalize
                     2. refuse under ~/.seal; refuse missing workdir
                     3. check the allow-list (security.toml, boot-loaded ref)
                     4. any refusal -> Left "<reason>"        (fireNow records the refusal)
                     5. parse args (splitProgramArgs); on error -> Left
                     6. forkIO: run uioProgramRun; on completion:
                          - stamp the row (start time match) with outcome + output
                          - if exit /= 0: CrFailed, error "exited with status N",
                            checkAutoDisable
                          - if exit == 0 and no session will open: CrCompleted
                          - if exit == 0 and messageAfter and output non-blank:
                            open the session (today's agent/provider/model resolution,
                            channel "cron"), stamp crSessionId, leave the row Running —
                            the existing turn-complete handler finishes it
                     7. return Right CronProgramStarted
```

- **A refusal the delegate answers synchronously** (`not allowed: …`, `not
  found: …`, `working directory not found: …`) is a `Left` from the delegate:
  `fireNow` records Failed with that text, advances the counters and runs
  `checkAutoDisable`. No session, no fork.
- **The completion write is a guarded `csUpdateRun`**: the transformation
  returns the row untouched unless `crStartedAt r == startedAt`. That makes a
  late callback unable to touch a later run and keeps `applyRunOutcome`'s
  terminal-respect rule intact.
- **Session prompt** when `cpMessageAfter` and the output is non-blank
  (`renderSessionPrompt :: Text -> Text -> Text`, pure):

  ```
  The scheduled program printed:

  <output>

  <the written message, if any>
  ```

  The fixed lead-in matters mechanically, not cosmetically: a bare `/cmd` at
  the start of a prompt is routed by `handleSend` to the slash-command path,
  which never starts a turn — so the existing delegate refuses `/`-leading
  prompts, and program output beginning with `/` would hit that. The lead-in
  makes the composed prompt unable to start with `/` whatever the program
  printed. (The written message is still refused a `/` start at write time,
  as today; one rule, two kinds.)
- **Empty output** means `T.null (T.strip out)` → no session; the run is
  Completed with `crOutput = Just ""`, `crOutputChars = Just 0`.
- **`crSessionId`** stays `""` for a program run that opened no session.

### D6 — Run rows carry the output

```haskell
data CronRun = CronRun
  { ... today's fields ...
  , crOutput      :: !(Maybe Text)  -- ^ first 4,000 chars of what the program printed
  , crOutputChars :: !(Maybe Int)   -- ^ characters printed in all
  }
```

- Both optional (`.:?`) so existing `runs/<job>.jsonl` rows decode unchanged;
  a message run leaves them `Nothing`.
- Stored on the newest row only (each run writes its own row; the store's
  100-row cap trims as today). The job file does not grow by 4 KB per fire.
- **UI sees it via the detail JSON** (D7): `GET /api/cron/:id` gains a
  `last_run` object built from `csListRuns jid 1`:

  ```json
  "last_run": { "status": "completed", "error": null,
                "output": "…", "output_chars": 12340, "ended_at": "…" }
  ```

  (`null` when the job never ran.) The list summary is unchanged except for
  the kind fields — it has no run rows.

### D7 — REST and `CRON_MANAGE` carry the four program fields

- `cronJobSummaryJson` / `cronJobDetailJson` / `cronEditableJson` add `kind`,
  `program`, `args`, `workdir`, `message_after`; detail adds `last_run`.
- `parseCronCreateInput` / `parseCronUpdateInput` accept the same keys into
  `CronCreateInput` / `CronUpdate`; nothing new is mass-assignable
  (`created_at`, `run_count`, `last_run` are still not inputs).
- `CRON_MANAGE`: `kind`, `program`, `args`, `workdir`, `message_after` join
  the input schema; `create` requires `{name, schedule}` plus `prompt` (kind
  message) or `program` (kind program); `update` accepts them; `read` and
  `list` render the kind (`runs a program` / `message`) and program fields;
  `trigger` reports the session id for a session, or
  `triggered job 'x' — program …` for a program job.
- **Validation moves to a whole-job check.** `Seal.Cron.Operations` gains
  `validateJob :: CronJob -> Either Text CronJob` (pure), and `createJob`
  and `validateUpdate` both end in it, instead of validating each supplied
  field in isolation. Rules that need the whole job:
  - kind message → `prompt` 1–4000 chars, not starting with `/` (today's rule);
  - kind program → `program` 1–255 chars, no NUL/newline, shape name | `/abs` | `~/…`;
    `args` ≤ 1000 chars; `workdir`, if set, `/abs` or `~/…`, not under
    `~/.seal/`; `prompt` may be empty; if non-empty, 1–4000 and not `/`-leading;
  - switching kind through an update is validated on the resulting job, so
    message→program needs a program and program→message needs a prompt.

### D8 — Web form (`frontend/src/{core,ui}/automation`)

- **Core** (`core/api/schedules.ts`, `core/automation/schedules.ts`):
  `Schedule` gains `kind: 'message' | 'program'`, `program`, `args`,
  `workdir: string | null`, `messageAfter`, and
  `lastRun?: { status, error, output, outputChars, endedAt } | null`;
  `ScheduleFields`, `EMPTY_NEW`, `changeFrom` and the wire encoders carry
  them. `fieldProblems` becomes kind-aware: `Add a program to run.` when
  Program is empty, the message rules only where a message is required.
- **Form** (`ScheduleFormFields.tsx`): a **What it runs** control (two radio
  options or a select — `Message an agent` / `Run a program`); when program:
  Program, Arguments, Working directory (hint `Empty: your home directory.
  The program runs on the machine Seal runs on.`), and the *Message the agent
  after the run* checkbox; Agent, Provider, Model and Message show only for
  a message schedule or when the checkbox is ticked (hint text from the
  requirements).
- **Editor** (`ScheduleEditor.tsx`): head line `Runs a program on a schedule`
  vs today's; `ConflictNotice` rows for the new fields; the "Not saved. Fix
  the …" reason list.
- **Figures** (`ScheduleFigures.tsx`): note `Each run runs this program. Times
  are in this browser's time zone.`; a `Last output` row with the three
  states from the requirements (`Not run yet`, `The last run printed nothing`,
  the cut-off prefix, `The program failed: <error>`).
- **List** (`SchedulesPage.tsx`): row meta `${scheduleWords} · runs a
  program`; empty-state text from the requirements.

### D9 — Files and wiring

| File | Change |
|---|---|
| `src/Seal/Cron/Types.hs` | `CronTask`, `CronProgram`; `CronJob.cjTask`; `CronRun.crOutput`,`crOutputChars`; JSON encode/decode (flat, backward compatible) |
| `src/Seal/Cron/Program.hs` (new) | pure: `splitProgramArgs`, program-path resolution, `isAllowedProgram`, `renderOutputPrefix`, `renderSessionPrompt`, `programFailureText` |
| `src/Seal/Cron/Operations.hs` | `validateJob`; `createJob`/`validateUpdate` accept the program fields; `CronUpdate` gains them |
| `src/Seal/Cron/Scheduler.hs` | `csFireDelegate` new signature; `fireNow` exported; `fireJob` delegates to it; program jobs advance counters on `Left` |
| `src/Seal/ISA/Ops/Cron.hs` | `CronFireOutcome`; schema/parse/render the new fields; `handleTrigger` through `fireNow`; create/update validation |
| `src/Seal/Tools/Exec/UntrustedIO.hs`, `UIO.hs`, `UIO/Internal.hs` | `ProgramSpec`, `ProgramOutcome`, `uioProgramRun` (local arm real, remote/stub reason) |
| `src/Seal/Config/Security.hs` | `[cron] allowed_programs` codec + accessor (`allowedProgramsFromSecurity`) |
| `config/templates/security.toml` | commented `[cron] allowed_programs` with the fail-closed note |
| `src/Seal/Command/Serve.hs` | `cronFireDelegate` program branch (gate, fork, completion), CPP-gated for `remote-only-untrusted`; reads `secRef` + `toolTimeoutConfig` |
| `src/Seal/Gateway/API.hs` | the five wire keys in the three JSON builders; `last_run`; create/update parsers |
| `src/Seal/Core/Backends.hs` | `bCronFire :: Maybe CronFireDelegate` (signature only) |
| `frontend/src/core/api/schedules.ts`, `core/automation/schedules.ts`, `ui/automation/{ScheduleFormFields,ScheduleEditor,ScheduleFigures,SchedulesPage}.tsx` | D8 |
| tests | see §4 |
| `seal-harness.cabal`, `test/Main.hs` | `Seal.Cron.Program`, `test/Seal/Cron/ProgramSpec.hs` |

### D10 — Security analysis

The trust boundary this feature adds: **an unattended process started by the
gateway, with no per-call human approval**. What bounds it:

| Threat | Bound |
|---|---|
| Command injection through arguments | argv-only `proc`; `splitProgramArgs` + `mkBinArg`; no shell, no quoting, no expansion — `a;b`, `$HOME`, `*` are literal bytes |
| Running an arbitrary program | operator allow-list in `security.toml` (boot-only, agent-immutable), matched on the canonical absolute path; empty list = nothing runs |
| An agent creating a job to run something | same fire-time gate as the web page; program path and workdir refused under `~/.seal/` |
| PATH/symlink confusion | PATH searched by us to an absolute path, then `canonicalizePath`; entries canonicalized at boot |
| Runaway process | single-attempt timeout from `ttcDefaultSeconds`, process-group kill on cancel (the `withManagedProcess` bracket) |
| Output explosion in the run store | only the first 4,000 chars stored; the drain counts without keeping |
| Secrets in output | nothing extra is injected into the environment (the inherited env, as any subprocess); the run's output is stored in `~/.seal/config/cron/runs/`, the same store as job metadata — the operator's own program's output, not a vault value |
| Prompt injection into the session | the composed message is the operator's own program's output plus the operator's own message; the session runs the same opcode registry, approvals and cron blocklist as any cron session today |

Stated and **not** fixed here (pre-existing): `csNotifyHuman` in `Serve.hs` is
`\_ -> pure ()` and the turn-complete failure path passes `(\_ -> pure ())`,
so "tell the operator" on auto-disable is a no-op for message jobs too. The
program path calls the same `checkAutoDisable` and inherits that gap; it is
not this feature's to close.

Also pre-existing and worth an issue, not a fix here: `binExecOp`'s
`binAllowList` is `Nothing` in production, so the operator allow-list the
requirements name exists in `SecurityPolicy` but is configured nowhere for
`BIN_EXEC` either.

### D11 — Out of scope restated

Run history beyond the newest row's output; remote machines; shell command
lines; more than one step; stopping a running program from the page; streaming
output; non-clock triggers; message schedules.

---

## 3. Behavioural notes the implementation must not get wrong

1. **The tick must not block** on a program (fork in the delegate; `tick`
   stays a fast loop).
2. **The pending row is written before the fork** — the ACK-before-execute
   principle the existing fire path follows, so a crash mid-program leaves a
   `Pending` row that `reconcileStaleRuns` repairs at startup.
3. **A program job advances `cjLastFire` and `cjRunCount` whether the program
   succeeded or failed** (D4); a failed fire records `CrFailed`, whose error
   text is the requirements' reason (`exited with status 2`, `not found: …`,
   `not allowed: …`, `stopped after N seconds`).
4. **One-shot** switches off after its first *started* run, as today.
5. **The session opens only when `cpMessageAfter` is on, the exit status is
   0, and the stripped output is non-empty.** The run row then stays
   `Running` with the session id and the existing turn-complete handler ends
   it — so a failed session makes the run `Failed`, as the requirements'
   table says.
6. **A pre-existing message schedule** loads, shows, fires and validates
   exactly as before.

---

## 4. Testing strategy

TDD per work unit; the red test first.

- **Pure (`Seal.Cron.Program`, hspec + QuickCheck)**
  - `splitProgramArgs`: spaces/tabs split; `a;b`, `&&`, `$HOME`, `*`, quotes
    are single words passed through; empty/whitespace → `[]`; a word with NUL
    is refused; `prop`: no word changes when joined and re-split.
  - path resolution: `~/x` expands; bare name searched on a test `PATH`;
    relative-with-slash joins the workdir; missing → `not found`.
  - `isAllowedProgram`: exact canonical match; symlink to an allow-listed
    target passes; symlink elsewhere refused; `..` cannot escape; empty set
    refuses everything (`prop`: never allowed without a matching entry).
  - `renderOutputPrefix`: 3,999 chars → as-is, `wasCut = False`; 4,000 →
    as-is; 4,001 → 4,000 + cut, total 4,001.
  - `renderSessionPrompt`: never starts with `/` for any output (QuickCheck
    with outputs beginning `/`, `#`, whitespace); output then message; empty
    message → output only.
- **Types (`TypesSpec`)**: round-trip a message job and a program job; decode
  a pre-change job file (no `kind`, `prompt` present) as `CtMessage`; decode
  a run row without the output fields.
- **Operations (`OperationsSpec`)**: `validateJob` matrix — empty program,
  bad workdir, workdir under `~/.seal`, program under `~/.seal`, kind
  switch without the required field.
- **Scheduler (`SchedulerSpec`)**: `fireNow` with a program delegate —
  pending row recorded, `Running` after `CronProgramStarted`, counters
  advanced on success and on `Left`; completion matching by `crStartedAt`;
  five failures → disabled; one-shot off; overlap protection while `Running`.
- **API (`ApiPreambleSpec` or a new `CronApiSpec`)**: POST/PUT with the
  program fields; `last_run` in the detail JSON; refusal text.
- **Opcode (`CronSpec`)**: create/read/list/update/trigger with kind
  program; `read` renders the program fields; trigger writes a run row.
- **Frontend (vitest)**: `fieldProblems` per kind; `changeFrom`; the
  schedule decoder on a program job and on one without `kind`; `lastRun`
  wiring; `ScheduleFigures` output states; list meta suffix.
- **Not unit-testable**: the fork-and-complete path in `Serve.hs`. Its
  cover is the scheduler/completion tests plus a manual run (below); the
  design says so rather than implying coverage.

## 5. Verification (a human must run it)

After implementation, on this machine: create a program schedule in the
Schedules page whose program is `printf` with an argument (allow-listed in
`security.toml`), set it to `* * * * *`, and watch: no session appears;
`Last output` shows the text; an empty-output program shows nothing-printed
and opens no session; a program exiting 1 shows the failed line; with
*Message the agent after the run* ticked a printing program opens one session
whose first message is the lead-in + output. Also a `CRON_MANAGE` create and
trigger from the TUI.
