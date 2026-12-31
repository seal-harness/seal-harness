# A schedule that runs a program — Design (rev 7)

**Date**: 2026-12-30 (rev 7: 2026-12-31, plan-gate round 4: delegate type moved to Seal.Cron.Types — breaks an import cycle)
**Requirements**: `docs/superpowers/requirements/2026-12-30-cron-run-program-requirements.md` (frozen 2026-12-30)
**Branch**: `feat/cron-run-program`
**Status**: **design review gate closed** — round 4: architect APPROVED, security APPROVED. Rev 6 (drain signature) and rev 7 (delegate type in `Seal.Cron.Types`, no module cycle) are mechanical corrections from the plan gate; no reviewed decision changes.
**Prior art**: Hermes Agent (the only one of three harnesses surveyed with a
non-agent cron job — `no_agent=True` + `script` path, stdout is the output,
empty stdout = silent success, mandatory timeout). OpenClaw's cron payload is
a closed `systemEvent | agentTurn` union; OpenCode has no scheduler.

> **This document is the design, not the requirements.** User-facing behaviour
> is fixed by the requirements document; this design says how it is built and
> what bounds it.

### What changed in rev 5 (round-4 confirmation; both approved)

Rev 4 was approved by both reviewers. Rev 5 applies only their non-blocking notes:
the `rdResolve` field comment no longer pins two predicates to one field (step 1
uses `doesFileExist`, step 4 `doesDirectoryExist`, and the workdir is resolved
**before** the program so a `./…` program joins a known directory); the stale
counts are fixed ("three warnings", "three facts"); and the `rdOnFailed`
sentence notes the gate-refusal source reaches the same `checkAutoDisable`
through `fireNow`.

### What changed in rev 4 (review round 3)


| # | Finding | Fix in this revision |
|---|---|---|
| S3-B1 | the operator grant understates what an allow-list entry authorizes: **an agent can compose argv and the workdir for any allow-listed binary** (CRON_MANAGE is Audited, no confirmation gate) | D10 gains that threat row; D2 template warning (c); §6 item 2 extended so the operator signs off on the actual grant |
| A3-N1 | `RunnerDeps` has no seam for the `checkAutoDisable` the design says it calls | D5: `rdOnFailed :: UTCTime -> CronRun -> IO ()` field, wired to `checkAutoDisable`; the runner calls it on every `CrFailed` |
| A3-N2 | output on a timed-out run unspecified (the cancelled drain loses what it read) | D3: the drain writes its kept prefix + count into an `IORef` as it goes; the timeout arm reads it, so a timed-out run still stores what it printed |
| A3-N3 | two stale citations | fixed (`Agent/Loop.hs:1134-1144`; `Ops/Cron.hs:248-258`, `:262-263`) |
| A3-Q1 | one-shot + a failed fire | D4: a one-shot switches off after its first **started** run only (today's behaviour); a fire refused at the gate stays enabled and re-fires — stated |
| A3-Q2 | workdir "existing directory" not in `rdResolve`'s contract | D5: `rdResolve` is `doesFileExist` for the program, `doesDirectoryExist` for the workdir |
| S3-sugg | `pathInside` regression; stderr drain wording; program must be a file; duplicate §6 numbering; relative-join | D9 assertion; D3 chunk wording; D5 step 1 requires an existing file; §6 renumbered; D7 shape says the runner's relative join is authoritative |
| A4/A4-sec | rev-4 non-blocking notes | rev 5: workdir resolved before the program (a `./…` program joins a known directory); `rdResolve` comment split by call site; counts fixed to three |

### What changed in rev 3 (review round 2)

| # | Finding | Fix in this revision |
|---|---|---|
| S-F1 | the `~/.seal/` refusal for the **workdir** was lexical, bypassable via `..` | D2/D5: the workdir is canonicalized exactly like the program path; one shared `pathInside` reusing `Seal.Security.Path`'s post-canonicalization re-check |
| S-F2 | the threat table cited a nonexistent "cron blocklist" | D10: the claim is deleted; the real facts stated (`cronSpawnBlocklist` defined but **not wired**; cron sessions inherit the gateway autonomy including `Full`); the risk is a sign-off item in §6 |
| S-F3 | stderr drained sequentially → deadlock until timeout on a chatty-stderr program | D3: stderr drained on its own thread concurrently; drain test with 1 MB of stderr |
| S-F4 | output committed into an agent-writable git repo, not said on the sign-off surface | D6/D2: stated in the `[cron]` template comment and §6 |
| S-F5 | the template comment must warn that allow-listing an interpreter = unattended code execution | D2/D9 |
| S-F6 | `uioProgramRun` has a non-SafePath cwd and one caller | D3: the invariant "called only by `Seal.Cron.Runner`", a source assertion in `HardenedBuildSpec`, stdin `NoStream`, the TOCTOU named as residual |
| S-F10 | whitespace-only output fell between `Last output` rows | D8: a blank kept prefix → `The last run printed nothing`, whatever `output_chars` is |
| A-B1 | `StartOutcome` mis-typed; a refusal could wedge a `Running` row | D5: `startProgram` returns `Either Text ()`; every refusal is `Left`; the delegate's mapping is written out |
| A-B2 | trigger's concurrency budget has no source | D4: one exported `cronGuardsPass`/`fireGuarded`; budget is `defaultMaxConcurrent`, the value `Serve.hs` passes |
| A-B3 | session-open failure outside failure accounting | D5: every `CrFailed` write is followed by the auto-disable check; RunnerSpec case per source |
| A-sugg | terminal-regression deliberate; output on failed runs; tick-does-not-block test; `authorizeCronManage`'s two places | D5, D6, §4, D7 |

### What changed in rev 2 (review round 1)


| # | Finding | Fix in this revision |
|---|---|---|
| P-B1 / D-B1 | `Last output` never refreshes after a run (run rows announce nothing) | D6c: the program completion write announces `ChangedSchedules`; the row gains an in-flight reading |
| P-B2 / D-B3 | `Schedule.lastRun` is already the last-fire timestamp | renamed `latestRun` |
| P-B3 | `trigger` via `fireNow` skips overlap/concurrency | D4: trigger-for-program goes through the guards |
| P-B4 / C-B1 | routing message `trigger` through `fireNow` changes message schedules (constraint 8) | D4: message trigger path byte-identical; recording gap filed as pre-existing |
| P-B5 | session message built from the truncated prefix | D5: the prompt says the output was cut (same rule as the page) |
| P-B6 | "printed nothing" decided on the prefix | D3: the drain skips leading whitespace; emptiness is decided from the total |
| D-B2 | `Last output` states not enumerated over the status space | D8 enumerates every `last_run` state; row is program-only |
| D-B4 | `KEYS`/`same`, draft decoders not in D8 | D8 |
| D-B5 / C-B2 | `NewScheduleEditor.tsx` missing; program schedule uncreatable from the page | D8, D9 |
| D-B6 | "What it runs" left undecided; kind-switch unspecified | D8: house `role="radiogroup"` tiles; fields kept across a switch |
| D-B7 | no aria wiring / hint owner for new fields | D8 |
| D-B8 | `Last output` has no layout | D8: block row, `pre-wrap`, bounded height — not a `KV` cell |
| D-B9 | `CRON_MANAGE list` wording + machine-readable kind missing | D7 |
| D-B10 | client-side wording for `arguments`/`workdir` missing | D8 |
| D-B11 | figures note / head line not stated kind-conditional | D8 |
| C-B3 | `Seal.Cron.Program` declared pure but does `HOME`/`PATH`/`canonicalizePath` | D2/D9: pure core takes PATH + resolved paths; resolution is IO in the runner |
| C-B4 | `UeTimeout` does not exist; chars-vs-bytes; `readBounded` closes the pipe | D3: timeout is a `ProgramExit` value (no new `UntrustedErr`); new streaming drain helper, code-point bound; `WorkdirFs` untouched |
| C-B5 | `Last output` must be program-only | D8 |
| C-B6 | new `SecurityConfig` field outside the round-trip verifiers; `TemplatesSpec` sample | D2, D9 |
| C-nonblocking | run rows are git-committed; hardened-build gate not asserted; blast radius; `createJob` arity; lead-in not in requirements; cut-off wording; stderr | D10, D11, D5, D7, D8, §5, §6 |
| C-small | extract the completion path from `Serve.hs` so it is testable | D5: `Seal.Cron.Runner` (IO, fake runner in tests) |
| D-new | hint under Program naming the allow-list | **NEW REQUIREMENT — flagged for the operator, default decline** (§6) |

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
2. **A fire with an outcome ADT.** `CronFireDelegate` stops returning a
   session id and returns `Either Text CronFireOutcome`
   (`CronSessionStarted SessionId | CronProgramStarted`). The program runs on
   a forked thread so the scheduler tick never blocks on it; the completion
   (in a new testable `Seal.Cron.Runner`) writes the outcome and the output
   into the run row.
3. **One execution seam.** Program execution is a new capability method on
   `UntrustedIO` (local arm only), taking a validated `ProgramSpec`
   (`BinName` + `[BinArg]` + an absolute cwd) and returning bounded output +
   an exit outcome. No shell, ever.
4. **Operator gate in `security.toml`.** A new boot-only, human-edited key
   `[cron] allowed_programs`. Absent or empty = nothing may run (fail-closed).
   Checked at fire time, so it holds for jobs created from the web page and
   from `CRON_MANAGE` alike.
5. **The output lives on the run row.** Two optional fields on `CronRun`
   (`crOutput`, `crOutputChars`); the detail JSON carries a `last_run` object
   for the page's `Last output` row.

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
  REST body are flat today. Nesting would add a second representation to keep
  in sync for no gain.
- **`version`** (`itemVersion (cronEditableJson j)`): the five new keys join
  `cronEditableJson`. Side effect, accepted and stated: every stored job's
  version hash changes once when this ships, so a draft open across the
  upgrade is refused as stale and offered the conflict chooser.
- **A stored `prompt` on a program schedule stays stored.** Ticking *Message
  the agent after the run* off hides the message field; the text remains in
  the record and comes back when the box is ticked again. Nothing is erased by
  toggling.

### D2 — The operator gate: `[cron] allowed_programs` in `security.toml`

**Fact the design states plainly**: the requirements' "operator's existing
command allow-list" has a *type* but no *configuration* today. `SecurityPolicy
{ spAllowedCommands :: AllowList CommandName, spAutonomy }` exists
(`src/Seal/Security/Policy.hs`) and `isCommandAllowed` reads it, but the only
production construction is `SecurityPolicy AllowAll autonomy`
(`TurnEngine.hs:417`, `:1949`), and `binExecOp`'s `binAllowList` is wired
`Nothing` (`TurnEngine.hs:418` = "permit any binary"). A gate must therefore
be introduced, operator-owned.

```toml
# ~/.seal/security.toml — boot-only, agent-immutable, human-edited
[cron]
allowed_programs = ["/Users/zoe/bin/check-mail", "~/bin/rotate-logs"]
```

- **Where it lives**: `security.toml` (`SecurityConfig`), beside
  `untrusted_execution` and `[gateway]`. Boot-only; no opcode or route can
  read or write it. Hand edit + restart, exactly like `allow_localhost`.
- **Default**: no `[cron]` table, or an empty list → **nothing may run**.
  Every program run fails `not allowed: <program>` (a failed run; counts
  towards auto-disable).
- **Entry grammar**: each entry is an absolute path or `~/…`. Anything else
  (a bare name, a relative path) is **ignored** — ignoring narrows the list —
  and the gateway logs one warning at boot naming the entry.
- **Match rule** (pure, in `Seal.Cron.Program`): both sides are compared as
  canonical absolute paths. The *runner* (§D5) resolves the candidate: `~/`
  expansion, join a relative-with-slash to the working directory, search the
  inherited `PATH` for a bare name (first hit), then `canonicalizePath`
  (symlinks resolved). The entries are canonicalized the same way once at
  boot (IO) into `Set FilePath`. `isAllowedProgram :: Set FilePath ->
  FilePath -> Bool` is then a pure membership test. Consequences: a symlink
  whose target is allow-listed passes, one pointing elsewhere does not, and
  `PATH` order cannot change what is allowed.
- **Also refused, always**: a program path, or a working directory, that is
  or resolves inside the Seal home (`~/.seal/`) — the project rule that no
  agent-driven path may touch `~/.seal/`. A cron job can be created by an
  agent through `CRON_MANAGE`; this keeps that path closed even if the
  operator allow-listed something under it. **The test is canonical, for
  both**: the candidate is `canonicalizePath`-ed and the containment check
  runs on the resolved path, reusing the shape of
  `Seal.Security.Path`'s post-canonicalization re-check (`Path.hs:91-121`),
  through one shared helper `pathInside :: FilePath -> FilePath -> Bool`
  used for the program path **and** the working directory. A lexical
  prefix test is not enough: `~/x/../.seal/keys` is not a prefix match but
  the kernel resolves it into the Seal home when it becomes the child's
  cwd.
- **The `[cron]` comment in `security.toml` carries three warnings** the
  operator reads once, at the place the decision is made: (a) listing an
  interpreter or shell (`sh`, `python3`, `awk`) grants unattended code
  execution on a timer with the operator's privileges — the requirements'
  own constraint 1 in other words; (b) anything a program prints to stdout
  is stored in the run record and **committed to `~/.seal/config`'s git
  history**, a tree an agent may also commit to, so a program that prints a
  secret leaves it there; and (c) **every entry allows an agent to run that
  binary with arguments and in a directory of its choosing, on a schedule of
  its choosing** — `CRON_MANAGE` is Audited and skips the human-confirmation
  gate, so once a binary is listed, what it may be asked to do is bounded by
  the binary, not by the entry. List only programs whose full argument surface
  is safe to grant.
- **Checked at fire time only.** Write time validates shape, not permission:
  the list can change between write and fire, and an agent creating a job via
  `CRON_MANAGE` hits the same gate.
- **Round-trip verifiers**: the three narrow writers in `Seal.Config.Security`
  (`updateAccessControlSection`, `updateVaultKeySection`,
  `updateAllowLocalhostSection`) re-decode and assert the *other* sections
  unchanged. Each gains a `scCron` comparison, so a codec regression that drops
  the new section is refused, not committed. `TemplatesSpec`'s
  "security.toml mentions every leaf key" gate derives its key list from
  `sampleSecurityConfig` — that sample gains the `scCron` field, and the
  commented-header list gains `# [cron]`.
- **Sign-off needed (flagged, §6)**: the name and shape of this new
  human-edited surface, and the three warnings above.

### D3 — Where the program runs, and through which seam

- **This machine only** (requirements exclude remote machines). The run uses
  the **local** arm and ignores machines.
- **A new capability method**, not an opcode:

  ```haskell
  -- Seal.Tools.Exec.UntrustedIO (record field) / Seal.Tools.Exec.UIO (uioProgramRun)
  uioProgramRun :: Maybe OutputSink -> ProgramSpec -> IO (Either UntrustedErr ProgramOutcome)

  data ProgramSpec = ProgramSpec
    { psProgram :: !BinName    -- ^ validated, never raw Text
    , psArgs    :: ![BinArg]   -- ^ validated argv words
    , psWorkdir :: !FilePath   -- ^ canonical, exists, not inside ~/.seal (D2)
    , psLimit   :: !Int        -- ^ seconds, from ToolTimeoutConfig
    }

  data ProgramExit
    = PeExited  !Int   -- ^ 0 = success
    | PeTimedOut !Int  -- ^ seconds it was given; it was stopped
    deriving stock (Eq, Show)

  data ProgramOutcome = ProgramOutcome
    { poExit        :: !ProgramExit
    , poStdout      :: !Text   -- ^ first 4,000 code points of what it printed
    , poStdoutChars :: !Int    -- ^ code points printed in all
    }
  ```

  **No new `UntrustedErr` constructor**: a timeout is an outcome, not an
  executor error, so `renderUntrustedErr` and `WorkdirFs`'s match are
  untouched. `UntrustedErr` is only for "could not run it at all" (spawn
  failed → `UeIo`; no local executor → `UeExec ExecNotImplemented`).

  The **local arm** runs it with `withManagedProcess` (process group +
  kill-on-cleanup, the house pattern in `Seal.Tools.Exec.Proc`), `proc`
  (RawCommand, no shell), the working directory, the inherited environment,
  and a **single-attempt** timeout: `race` the run against `threadDelay
  psLimit`; the loser is cancelled, which trips the bracket cleanup's
  process-group kill. **No retry** — `runWithTimeoutAbortRetry` retries on
  `ToolTimeout`, the opposite of requirement constraint 4. One attempt.

  The **remote arm** and the stub return
  `UeExec ExecNotImplemented`; the gateway additionally refuses before
  forking under `-f remote-only-untrusted` (D5).

- **Why a new method and not `uioBinExec`** (the rejected alternative is
  recorded here so it is not re-litigated): `uioBinExec` does carry the exit
  code (`eoCode`), but (a) its plain path caps at 50,000 **bytes** with no
  count of the total, and (b) `readBounded` closes the pipe at the cap,
  SIGPIPEing the child (`Proc.hs:220`). Done-when 5 needs *prefix **and** exact
  total*, and Done-when 3 needs the child not killed by its own output. The
  alternative — a new `CaptureOutput` variant plus a `crTotalChars` on
  `CaptureResult` — would change `BIN_EXEC`'s capture semantics for every
  live session. Rejected: strictly larger.
- **The drain** (`Seal.Tools.Exec.Proc`, new `drainCharsBounded :: IORef
  (Text, Int) -> Int -> Handle -> IO ()`): reads chunks to EOF; counts **code points**
  (decode each chunk leniently; a multi-byte character split across a chunk
  boundary is carried over, not counted twice); keeps the first N code
  points; **discards leading whitespace before keeping** (so a program that
  prints 5,000 spaces then text still reports the text, and `poStdoutChars`
  stays the true total); never closes the pipe (the child is not
  SIGPIPEed). Memory is O(N); time is bounded by the timeout. **stderr is
  drained concurrently, on its own thread, and discarded** (not stored —
  §D6): the stdout drain reads to EOF without closing the pipe, so a
  sequential stderr read would block on a full pipe (64 KB) while the child
  blocks writing stderr, and the run would die as `stopped after N seconds`
  instead of succeeding. stderr is read chunk-by-chunk to EOF and dropped — no
  accumulation. `std_in` is `NoStream` (a program that reads stdin gets EOF).
  **A timed-out run still stores what it printed**: the stdout drain writes
  its kept prefix and running count into an `IORef` as it reads, and the
  timeout arm reads that `IORef` after cancelling the run — so the cancelled
  thread's partial output is not lost.
- **One caller, stated as an invariant**: `uioProgramRun` is called only by
  `Seal.Cron.Runner`. No opcode reaches it, and it is the first
  `UntrustedIO` method whose cwd is not `SafePath`-confined to a workspace
  root (it is a canonical absolute directory the operator chose). A source
  assertion in `HardenedBuildSpec` pins the single-caller rule, beside the
  CPP assertion.
- **Residual, named**: canonicalize-then-exec is a TOCTOU window (a symlink
  swapped between `rdResolve` and `proc`). Inherent to path allow-listing;
  the operator's own filesystem, and the program is allow-listed by canonical
  path. Recorded so it is not implicit.
- **Arguments**: `CronProgram.cpArgs` is split on whitespace by a pure
  `splitProgramArgs :: Text -> Either Text [BinArg]`, each word through
  `mkBinArg` (rejects NUL). No quoting, no shell; `a;b`, `$HOME`, `*` are
  argv bytes like any other. Split at **fire time** from the stored text, so
  what the person typed round-trips exactly. Stored text limit: 1,000 chars.
- **Timeout**: `ToolTimeoutConfig.ttcDefaultSeconds` (`[tool_timeout]
  default_seconds`, 120 unless the operator changed it), clamped to
  `ttcMaxSeconds`. A cron run has no model to pick a per-call timeout.

### D4 — The fire path: one outcome ADT; the clock and trigger share the guards

```haskell
-- src/Seal/Cron/Types.hs — NOT Seal.ISA.Ops.Cron: Seal.Cron.Scheduler already
-- imports this module and Seal.ISA.Ops.Cron must import the scheduler's guards
-- (D4 table), so a delegate type living in the opcode module would be an
-- import cycle. Types is the shared leaf.
data CronFireOutcome
  = CronSessionStarted !SessionId   -- ^ a turn is in flight; completion arrives later
  | CronProgramStarted              -- ^ a program is running; completion arrives later

type CronFireDelegate = CronJob -> UTCTime -> IO (Either Text CronFireOutcome)
```
`Seal.ISA.Ops.Cron` re-exports both for its callers (`Backends.hs:30`,
`Serve.hs:184`, `Scheduler.hs:39` unchanged).

`UTCTime` is the **start time**, i.e. the `crStartedAt` of the pending row.
Everything downstream identifies the run by (job id, start time).

`Seal.Cron.Scheduler` gains:

```haskell
fireNow :: CronStore -> CronFireDelegate -> UTCTime -> CronJob
        -> IO (Either Text CronFireOutcome)
```

It does what `fireJob` does today — record the Pending row, call the delegate,
then on `Right` stamp `markRunning`, advance `cjLastFire`/`cjRunCount` and
switch a one-shot off; on `Left` move the pending row to Failed and run
`checkAutoDisable` — plus two program-only changes:

- **`CronProgramStarted`** → `markRunning "" now`: the row stays `Running`
  while the program runs, so `isRunActive` holds and the existing overlap
  protection and the concurrency budget cover it with no new code.
- **A one-shot program job switches off only after its first *started* run**
  (today's rule: the switch lives in the `Right` branch). A fire refused at
  the gate leaves it enabled and it re-fires at its next time — intended and
  stated so it is not "fixed" by accident.
- **A program job advances `cjLastFire`/`cjRunCount` on `Left` too.** A
  failing program is the normal case; not advancing would fire it again on
  the very next tick, burning the five-failure budget in five minutes instead
  of five scheduled runs. (A message job keeps today's behaviour: `Left`
  leaves `lastFire` alone.)

**Who calls what**

| Path | Behaviour |
|---|---|
| Scheduler `tick` → `fireIfDue` → `fireJob` | unchanged flow; `fireJob` body becomes `fireNow` (with today's overlap + concurrency checks staying in `fireIfDue`) |
| `CRON_MANAGE trigger`, **program** job | runs the same guards `fireIfDue` applies, through one exported `cronGuardsPass :: CronStore -> Int -> UTCTime -> CronJob -> IO Bool` (overlap check on the newest run row + active runs across jobs < budget), then `fireNow` — the requirements say trigger fires a program schedule "exactly as the clock would". `handleTrigger` holds no `CronScheduler`, so the budget is passed in: **`defaultMaxConcurrent`**, the value `Serve.hs` actually uses. `fireGuarded store budget fire now job` is the entry that checks then fires; `fireIfDue` calls it too, so tick and trigger cannot drift |
| `CRON_MANAGE trigger`, **message** job | **unchanged**: calls the delegate directly, writes no run row, advances nothing. Constraint 8 ("a message schedule is touched by none of this") outranks the pre-existing gap that trigger records nothing for message jobs (filed as an issue, §D11). |

The guard check is inside `fireGuarded`, not a caller precondition, so a
caller cannot skip it. `fireNow` (no guard) serves `fireIfDue`'s already
guarded path and stays internal. The message and program trigger paths share
no code. The delegate **forks** (`tick` iterates jobs with `mapM_`; a delegate
that waited for a program would stall every other job for up to the time
limit) and returns `Right CronProgramStarted` as soon as the gate has passed
and the run is forked.

### D5 — The runner: gate, fork, completion — testable (`Seal.Cron.Runner`)

The gate + fork + completion logic is **moved out of `Serve.hs`** into a new
IO module `Seal.Cron.Runner`, so the whole path can be driven in a test with a
fake program runner and a fake "open a session" callback. `Serve.hs` keeps
only wiring (build the record, pass it in), matching what `ServeWiringSpec`
documents.

```haskell
data RunnerDeps = RunnerDeps
  { rdAllowed   :: !(Set FilePath)             -- ^ canonical allow-list (D2)
  , rdHome      :: !FilePath                   -- ^ user home (for ~/ and default cwd)
  , rdSealHome  :: !FilePath                   -- ^ refusal root (D2)
  , rdPathEnv   :: ![FilePath]                 -- ^ the PATH to search
  , rdLimitSecs :: !Int                        -- ^ from ToolTimeoutConfig
  , rdResolve   :: !(FilePath -> IO (Maybe FilePath))   -- ^ canonicalize, when it exists; step 1 also requires doesFileExist, step 4 doesDirectoryExist
  , rdRun       :: !(ProgramSpec -> IO (Either Text ProgramOutcome))  -- ^ local executor
  , rdWriteRun  :: !(CronJobId -> (CronRun -> CronRun) -> IO ())       -- ^ csUpdateRun
  , rdAnnounce  :: !(IO ())                    -- ^ ChangedSchedules broadcast
  , rdOpenSession :: !(CronJob -> Text -> IO (Either Text SessionId))  -- ^ today's session start + handleSend
  , rdOnFailed  :: !UTCTime -> CronRun -> IO ()   -- ^ wired to checkAutoDisable (the runner holds no CronStore)
  }

```

**Program start** (`startProgram :: RunnerDeps -> CronJob -> UTCTime -> IO
(Either Text ())`), synchronous, before any fork. Every refusal is a `Left`
— there is one channel, so nothing can be half-started. **The workdir is
resolved first** (step 1), because a `./…`-shaped program is joined to it:

1. workdir: `Nothing` → `rdHome`; `~/…` expand; `rdResolve` it (canonical)
   and require `doesDirectoryExist`, else `Left "working directory not found:
   <dir>"`; `pathInside rdSealHome canonicalWorkdir` → `Left "working
   directory not allowed: <dir>"`.
2. resolve the program path (D2): `~/` expand; relative-with-slash join the
   workdir from step 1; bare name search `rdPathEnv`; then `rdResolve` and
   require `doesFileExist`. missing, or a directory → `Left "not found:
   <program>"`.
3. `pathInside rdSealHome canonicalProgram` → `Left "not allowed: <program>"`.
4. `rdAllowed` membership → `Left "not allowed: <program>"`.
5. `splitProgramArgs` → `Left` on a bad word.
6. `forkIO` the completion; return `Right ()`.

**The delegate's mapping** (`Serve.hs`, program job only):
`startProgram deps job startedAt` → `Left e` ↦ `Left e` (so `fireNow` records
a `CrFailed` row with `e`, advances the counters and runs `checkAutoDisable`);
`Right ()` ↦ `Right CronProgramStarted` (so `fireNow` stamps
`markRunning "" now`). **Every `Left` from the delegate on a program job
records a failed run, advances the counters and runs `checkAutoDisable`** —
one rule, used by all five failure sources below.

**Completion** (on the forked thread):

- run `rdRun spec`.
- `PeTimedOut n` → row `CrFailed`, error `stopped after N seconds`.
- `PeExited 0` → remember the output; decide whether a session opens.
- `PeExited n` (n ≠ 0) → row `CrFailed`, error `exited with status n`.
- `PeExited 0` and **`cpMessageAfter` and something was printed**
  (`poStdoutChars > 0` and the kept prefix is non-blank): build the prompt
  (`renderSessionPrompt`, below), `rdOpenSession`. On `Right sid` the row
  stays `Running` with `crSessionId` set and the existing turn-complete
  handler ends it; on `Left e` the row is `CrFailed` with `e`.
- `PeExited 0` and **nothing printed, or the box is off**: row `CrCompleted`,
  output fields set, `crSessionId` stays `""`.
- **Every `CrFailed` write — gate refusal (via `fireNow`), timeout, non-zero
  exit, `Left` from `rdRun`, and session-open failure — is followed by
  `rdOnFailed`** (wired to `checkAutoDisable`; its notify callback is today a
  no-op — §D10), as the requirements say ("as a message schedule's failed
  session is today"). One sentence, five sources; `RunnerSpec` has one case
  per source. `rdOnFailed` is the seam because the runner holds no
  `CronStore`; the gate-refusal source reaches the same `checkAutoDisable`
  from `fireNow`'s `Left` branch instead (D4).
- The output fields (`crOutput`, `crOutputChars`) are set on **every** run
  where the program ran, whatever the exit — `Nothing` only for a message
  run, or a refusal that never forked. The page shows them only for a
  successful run (D8).
- Every completion write goes through the guarded transformation:
  `\r -> if crStartedAt r == startedAt then <change> else r`, then
  `rdAnnounce` — so the open page re-reads the detail and `Last output`
  refreshes (the round-1 finding). **Deliberately not terminal-guarded**
  (unlike `applyRunOutcome`): this is the authoritative write for its own
  start time, and it must be able to correct a row another fire wrongly
  terminalized (the pre-existing cross-talk §D10.4).
- The stored output is `renderOutputPrefix` (pure, `Seal.Cron.Program`)
  applied to `(poStdout, poStdoutChars)`: up to 4,000 code points and a
  boolean "was cut".

**Session prompt** (`renderSessionPrompt :: Text -> Text -> Text`, pure):

```
The scheduled program printed:

<kept prefix>
… cut off (12,340 characters in all)      <- only when it was cut

<the written message, if any>
```

- The fixed lead-in matters mechanically, not cosmetically: a bare `/cmd` at
  the start of a prompt is routed by `handleSend` to the slash-command path,
  which never starts a turn — the existing delegate refuses `/`-leading
  prompts, and program output beginning with `/` would hit that. The lead-in
  makes the composed prompt unable to start with `/` whatever the program
  printed. (The written message is still refused a `/` start at write time,
  as today: one rule, two kinds.)
- **The session is told when the output was cut**, with the same line the
  page shows — the session must not mistake a prefix for the whole output.
- The written message may be empty: output alone is message enough.
- User-visible text not in the frozen requirements → recorded in the PR body
  and CHANGELOG (§6).

### D6 — Run rows carry the output

```haskell
data CronRun = CronRun
  { ... today's fields ...
  , crOutput      :: !(Maybe Text)  -- ^ first 4,000 code points of what the program printed
  , crOutputChars :: !(Maybe Int)   -- ^ code points printed in all
  }
```

- Both optional (`.:?`): existing `runs/<job>.jsonl` rows decode unchanged; a
  message run leaves them `Nothing`.
- **stderr is not stored** (D3) — only the exit status or timeout reason.
- Stored on the newest row only; the store's 100-row cap trims as today.
- **Accepted consequence, stated on the operator's sign-off surface**: run
  rows are git-committed on each write (`Store.hs:143-159`), so up to 4 KB of
  program output per fire accumulates in the config git history. The 100-row
  cap bounds the JSONL file, not the history. And that repo —
  `~/.seal/config` — is **a tree an agent may commit to** (its own header in
  `security.toml` says so), so a program that prints a secret leaves it in
  history. This is stated in the `[cron]` template comment (D2) and in §6,
  not only in the PR body. Moving run rows out of the committed tree is a
  change to the existing cron store, out of scope here; flagged.
- **UI sees it via the detail JSON**: `GET /api/cron/:id` gains a `last_run`
  object from `csListRuns jid 1`:

  ```json
  "last_run": { "status": "completed", "error": null,
                "output": "…", "output_chars": 12340, "ended_at": "…" }
  ```

  (`null` when the job never ran.) `last_fire` is unchanged — a different
  fact (the job's last start time) and stays where it is.
- **Announcement**: the completion write calls `broadcastChanged broker
  ChangedSchedules`, so an open Schedules page re-reads the detail. The
  broadcast is a no-op when no page is open.

### D7 — REST and `CRON_MANAGE` carry the program fields

- `cronJobSummaryJson` / `cronJobDetailJson` / `cronEditableJson` add `kind`,
  `program`, `args`, `workdir`, `message_after`; detail adds `last_run`
  (its type changes from pure in `(job, nextFire)` to take the newest run;
  its four call sites in `API.hs` update).
- `parseCronCreateInput` / `parseCronUpdateInput` accept the same keys into
  `CronCreateInput` / `CronUpdate`; `created_at`, `run_count`, `last_fire`
  remain non-inputs (as today).
- `CRON_MANAGE`: `kind`, `program`, `args`, `workdir`, `message_after` join
  the input schema. `create` requires `{name, schedule}` plus `prompt` (kind
  message) or `program` (kind program). `update` accepts them. **Both places
  in `authorizeCronManage` must change**: `CaCreate`'s
  `"create requires {name, schedule, prompt}"` arm (`Ops/Cron.hs:257`, in the arm at `:248-258`) and
  `CaUpdate`'s `hasField` list (`:262-263`) — otherwise a program-only
  create/update is refused at authorization before `validateJob` ever runs.
  - `read` renders (program job):
    ```
    id: <id>
    name: <name>
    kind: program
    schedule: <expr>
    timezone: (host local)|<tz>
    program: <program>
    args: <args, or (none)>
    workdir: <dir, or (home directory)>
    message_after: true|false
    provider: … | model: …
    prompt: <message, or (none)>
    enabled: … / one_shot: … / run_count: … / consecutive_failures: …
    ```
    A message job keeps today's `renderJob` exactly (no new lines).
  - `list` prose line gains the kind for program jobs:
    `id [enabled] — name — expr — runs a program` (message rows unchanged);
    the structured half gains `"kinds": {"<id>": "program"|"message"}` (all
    jobs) so an agent reading the JSON can tell.
  - `trigger` reply: `triggered job '<id>', program '<program>'` for a
    program job; today's `triggered job '<id>', session: <sid>` unchanged for
    message jobs.
- **Validation moves to a whole-job check.** `Seal.Cron.Operations` gains
  `validateJob :: CronJob -> Either Text CronJob` (pure); `createJob` and
  `validateUpdate` both end in it. `createJob` stops taking ten positional
  arguments and takes a `NewCronJob` record (the call sites are `API.hs:1260`
  and `Ops/Cron.hs:100`). Rules that need the whole job:
  - kind message → `prompt` 1–4000 chars, not starting with `/` (today's rule);
  - kind program → `program` 1–255 chars, no NUL/newline, shape name | `/abs` | `~/…` (or `./…`, joined to the workdir by the runner — the runner's resolution is authoritative);
    `args` ≤ 1000 chars; `workdir`, if set, `/abs` or `~/…`, not under
    `~/.seal/`; `prompt` may be empty; if non-empty, 1–4000 and not `/`-leading;
    `program` not under `~/.seal/` (shape check only — the fire-time canonical
    check is authoritative);
  - switching kind through an update is validated on the resulting job, so
    message→program needs a program and program→message needs a prompt.

### D8 — Web form (`frontend/src/{core,ui}/automation`)

**Core** — `core/api/schedules.ts`:
- `Schedule` gains `kind: 'message' | 'program'`, `program`, `args`,
  `workdir: string | null`, `messageAfter`, and `latestRun?: { status,
  error, output, outputChars, endedAt } | null` — **named `latestRun`**:
  `lastRun` already holds the last-fire timestamp and is untouched.
- `NewSchedule` and the wire encoders carry the same five fields
  (`kind`, `program`, `args`, `workdir` → `workdir`, `messageAfter` →
  `message_after`).

`core/automation/schedules.ts`:
- `ScheduleFields` gains `kind`, `program`, `args`, `workdir`, `messageAfter`;
  `EMPTY_NEW` has `kind: 'message'`; `fieldsOf`, `changeFrom`, `KEYS`, `same`,
  `scheduleFields` and `newScheduleFields` (the strict `obj` decoders that
  re-read drafts from tab storage) all gain the five. **`KEYS`/`same` is what
  makes a kind-only edit a draft** — omitting it would leave *Save changes*
  disabled with no explanation.
- `fieldProblems(f)` becomes kind-aware and returns problems for:
  - `program`: `Add a program to run.` when empty; `Up to 255 characters. This
    has N.`; `A program can't be in Seal's own folder (~/.seal).`; and a
    shape line — `Use a name, an absolute path, or one starting with ~/.`
  - `args`: `Up to 1,000 characters. This has N.`
  - `workdir`: `Use an absolute path or one starting with ~/.` and
    `Seal's own folder can't be used.` (same `~/.seal` rule)
  - `message`: only where a message is required — kind message (existing
    rules verbatim) or kind program with `messageAfter` ticked (may be empty;
    when non-empty the ≤4000 and no-`/` rules).
- `scheduleWords(s)` takes `Pick<Schedule, 'schedule' | 'kind'>` and returns
  `${described or text} · runs a program` for a program schedule, unchanged
  for a message one.

**Form** — `ScheduleFormFields.tsx`:
- **What it runs**: a labelled `role="radiogroup"` of the house
  `label.option` tiles (`Message an agent` / `Run a program`), matching
  `NewChannelEditor.tsx` / `AgentForm.tsx`. Not a bare `<select>`.
- Kind program shows: **Program** (placeholder `~/bin/check-mail`),
  **Arguments**, **Working directory** (hint verbatim: `Empty: your home
  directory. The program runs on the machine Seal runs on.`), and the
  *Message the agent after the run* checkbox. Ids `scProgram`,
  `scArgs`, `scWorkdir`, `scMsgAfter`, each with `aria-invalid` /
  `aria-describedby` on its error/hint id like the existing fields.
- **Who owns the message-fields hint**: the checkbox — `aria-describedby`
  points at it, and it shows whenever the box is ticked (verbatim: `A run
  that prints something starts a session with what was printed, then your
  message. A run that prints nothing starts no session.`). The unticked
  checkbox carries its own short hint, `Off: the program runs without a
  session.` — the off state must not be unexplained.
- Agent / Provider / Model / Message show for a message schedule always, and
  for a program schedule only when the box is ticked. Fields keep their typed
  values across a kind switch; toggling the box off hides, never erases.
- `ScheduleEditor.tsx`: head line uses the program sentence when kind is
  program and no blocked-draft note; the existing blocked-draft note keeps
  precedence as today. The "Not saved. Fix the …" reason list gains the
  `program` / `args` / `workdir` arms. `ConflictNotice` rows gain Program,
  Arguments, Working directory, What it runs, Message-after (message row
  shows `(none)` rather than an empty cell when empty).
- `NewScheduleEditor.tsx`: `typed`, `missing` and `why` become kind-aware —
  program schedules need a **program**, not a message
  (`Add a name, schedule and program.`), so Create is reachable.
- `ScheduleFigures.tsx`:
  - note is kind-conditional: program → `Each run runs this program. Times
    are in this browser's time zone.`; message → today's sentence verbatim.
  - a **`Last output` block row** (not a `KV` cell — 4,000 characters do not
    fit one `1fr` and the odd/even label rule breaks): the label on its own
    line, the text below in a `whiteSpace: 'pre-wrap', overflowWrap:
    'anywhere'` block with a bounded `maxHeight` and `overflow: 'auto'` (the
    house constant from `ConflictNotice.tsx`). **Program schedules only** —
    a message schedule renders no such row.
  - every state, enumerated over `status`:
    | `latestRun` | Row reads |
    |---|---|
    | absent/null | `Not run yet` |
    | `pending` or `running` | `The program is running.` |
    | `completed`, the kept prefix is blank (whatever `output_chars` says) | `The last run printed nothing` |
    | `completed`, not cut | the text |
    | `completed`, cut | the text, then a line ending `… cut off (12,340 characters in all)` — the number is `outputChars.toLocaleString('en')`, never `output.length` |
    | `failed` | `The program failed: <error>` (the printed text, if any, is not shown for a failed run) |
- `SchedulesPage.tsx`: row meta uses the widened `scheduleWords`; empty-state
  text is the frozen sentence verbatim (`A schedule sends a message to an
  agent, or runs a program, at set times, such as every morning at 08:00.`).

### D9 — Files and wiring

| File | Change |
|---|---|
| `src/Seal/Cron/Types.hs` | `CronTask`, `CronProgram`; `CronJob.cjTask`; `CronRun.crOutput`,`crOutputChars`; JSON encode/decode (flat, backward compatible); `CronFireOutcome`, `CronFireDelegate` (moved here from `ISA.Ops.Cron`, rev 7) |
| `src/Seal/Cron/Program.hs` (new, **pure**) | `splitProgramArgs`, `isAllowedProgram :: Set FilePath -> FilePath -> Bool`, `pathInside :: FilePath -> FilePath -> Bool` (lexical segment-wise, applied to canonical paths), `renderOutputPrefix`, `renderSessionPrompt`, `programFailureText`, `programPathShape` |
| `src/Seal/Cron/Runner.hs` (new, **IO**) | `RunnerDeps`, `startProgram :: … -> IO (Either Text ())`, the completion path (D5) — testable with fakes; the only caller of `uioProgramRun` |
| `src/Seal/Cron/Operations.hs` | `validateJob`; `NewCronJob` record for `createJob`; `CronUpdate` gains the program fields |
| `src/Seal/Cron/Scheduler.hs` | imports `CronFireDelegate` from `Seal.Cron.Types` (not `ISA.Ops.Cron`); `cronGuardsPass` + `fireGuarded` exported (budget = `defaultMaxConcurrent`), `fireNow` exported for tests; program jobs advance counters on `Left` |
| `src/Seal/ISA/Ops/Cron.hs` | re-exports `CronFireOutcome`/`CronFireDelegate` from `Seal.Cron.Types`; imports `Seal.Cron.Scheduler` for the guards; schema/parse/render; `handleTrigger` (program → guarded `fireNow`; message → unchanged); create/update validation; the `CronUpdate` literal in `handleUpdate` |
| `src/Seal/Tools/Exec/UntrustedIO.hs`, `UIO.hs`, `UIO/Internal.hs` | `ProgramSpec`, `ProgramExit`, `ProgramOutcome`, `uioProgramRun` (local arm real, remote/stub `UeExec ExecNotImplemented`) |
| `src/Seal/Tools/Exec/Proc.hs` | `drainCharsBounded` (D3) |
| `src/Seal/Config/Security.hs` | `[cron] allowed_programs` codec, `allowedProgramsFromSecurity`, and the three round-trip verifiers gain `scCron` |
| `config/templates/security.toml` | commented `[cron] allowed_programs` with the fail-closed note |
| `src/Seal/Command/Serve.hs` | wires `RunnerDeps` into `cronFireDelegate` (program branch → `startProgram`); CPP-gated refusal under `-f remote-only-untrusted`; `secRef`, `toolTimeoutConfig`, the allow-list canonicalized at boot |
| `src/Seal/Gateway/API.hs` | the five wire keys in the three JSON builders; `last_run`; `cronJobDetailJson` signature; create/update parsers; `createJob` call site |
| `src/Seal/Core/Backends.hs` | `bCronFire :: Maybe CronFireDelegate` — the import moves from `Seal.ISA.Ops.Cron` to `Seal.Cron.Types` |
| `frontend/src/core/api/schedules.ts`, `core/automation/schedules.ts`, `ui/automation/{ScheduleFormFields,NewScheduleEditor,ScheduleEditor,ScheduleFigures,SchedulesPage}.tsx` | D8 |
| tests | §4 |
| `seal-harness.cabal`, `test/Main.hs` | `Seal.Cron.Program`, `Seal.Cron.Runner`, `test/Seal/Cron/ProgramSpec.hs`, `test/Seal/Cron/RunnerSpec.hs` |
| `test/Seal/Config/TemplatesSpec.hs` | `sampleSecurityConfig` gains `scCron`; commented-header list gains `# [cron]` |
| `test/Seal/Tools/Exec/HardenedBuildSpec.hs` | three source assertions: the program-run entry is CPP-gated under `REMOTE_ONLY_UNTRUSTED`; `uioProgramRun` is called only from `Seal.Cron.Runner`; `pathInside` is applied to both the program path and the workdir in `Runner.hs` |
| existing tests that construct `CronJob` / `csFireDelegate` | mechanical: `TypesSpec.hs:244`, `StoreSpec.hs:31`, `SchedulerSpec.hs:37` + 11 delegate lambdas, `OperationsSpec.hs:242,364`, `ApiPreambleSpec.hs:235,243`, `BroadcastSpec.hs:233`, `CronSpec.hs:214` |

### D10 — Security analysis

The trust boundary this feature adds: **an unattended process started by the
gateway, with no per-call human approval**. What bounds it:

| Threat | Bound |
|---|---|
| Command injection through arguments | argv-only `proc`; `splitProgramArgs` + `mkBinArg`; no shell, no quoting, no expansion — `a;b`, `$HOME`, `*` are literal bytes |
| Running an arbitrary program | operator allow-list in `security.toml` (boot-only, agent-immutable), matched on the canonical absolute path; empty list = nothing runs |
| An agent creating a job to run something | same fire-time gate as the web page; program path and workdir refused inside `~/.seal/` on the **canonical** path (`pathInside`, D2) |
| **An agent composing argv and workdir for an allow-listed binary** | `CRON_MANAGE` is Audited, so an agent can create a program schedule with arguments and a working directory of its choosing (any absolute path not inside `~/.seal/`) and any cadence, unattended. The gate bounds *which* program, not *what it is asked to do* or *where*: listing `curl` grants unattended egress to any URL, `rsync` exfiltration, `git` history rewrites. Not mitigated — a grant the operator makes per entry; warning (c) in the template comment (D2) and §6 item 2 say so. Restricting agent-created jobs' argv/workdir would be a NEW REQUIREMENT (declined by default: the requirements put the gate on the program, not on arguments) |
| PATH/symlink confusion | PATH searched to an absolute path by us, then `canonicalizePath`; entries canonicalized once at boot |
| Runaway process | single-attempt timeout from `ttcDefaultSeconds`; process-group kill on cancel (the `withManagedProcess` bracket) |
| Output explosion / SIGPIPE | first 4,000 code points kept; the drain counts without keeping; the pipe is never closed on the child |
| stderr deadlock | stderr drained on its own thread concurrently (D3) |
| Secrets in output | nothing extra is injected into the environment (the inherited env, as any subprocess); output is the program's own output, stored in `~/.seal/config/cron/runs/` and **git-committed into `~/.seal/config`, a tree an agent may also commit to** (D6) — stated on the sign-off surface (§6) |
| Prompt injection into the session | **the program's output is not operator-authored** (mail bodies, HTTP responses, log lines), and it becomes a session's first user message. The session runs the same opcode registry and the gateway's autonomy as any cron session; **`cronSpawnBlocklist` is defined (`Scheduler.hs:44`) but not wired anywhere**, and under `Full` (`--yolo`) autonomy the human-confirmation gate is bypassed (`Agent/Loop.hs:1134-1144`) — so a cron session can run untrusted opcodes without asking. This risk is **new** for program schedules (a message schedule's prompt is operator-written) and is a sign-off item (§6, item 2), not a mitigated one. The fixed lead-in at least makes the composed message unable to start with `/` |
| Allow-listing an interpreter | listing `sh`/`python3`/`awk` grants unattended execution of arbitrary code; the `[cron]` comment says so (D2) and the operator signs off on it (§6, item 1) |

Stated and **not** fixed here (pre-existing, each filed as an issue):

1. `csNotifyHuman` in `Serve.hs` is `\_ -> pure ()` and the turn-complete
   failure path passes `(\_ -> pure ())`, so "tell the operator" on
   auto-disable is a no-op for message jobs too. The program path calls the
   same `checkAutoDisable` and inherits it.
2. `binExecOp`'s `binAllowList` is `Nothing` in production, so the operator
   allow-list the requirements named existed in `SecurityPolicy` but is
   configured nowhere for `BIN_EXEC` either.
3. `CRON_MANAGE trigger` records no run row for message jobs (unchanged by
   this design, per D4).
4. `csUpdateRun` maps the transformation over the whole history and
   `applyRunOutcome` is terminal-guarded but not start-time-guarded: a turn
   (or a program run that opened a session) outliving `cronStaleAfterSeconds`
   lets a second fire start, and the older completion then terminalizes the
   newer row. The program completion's start-time guard (D5) narrows this.
5. Check-then-record is not atomic across fire sources: the guards read run
   rows, `csRecordRun` writes later, so a trigger racing a tick can
   double-fire. Today's message trigger has no guards at all; this design
   adds them for program jobs (strictly narrower).

### D11 — Out of scope restated

Run history beyond the newest row's output; remote machines; shell command
lines; more than one step; stopping a running program from the page; streaming
output; non-clock triggers; message schedules.

---

## 3. Behavioural notes the implementation must not get wrong

1. **The tick must not block** on a program (fork in the runner; `tick` stays
   a fast loop).
2. **The pending row is written before the fork** — ACK-before-execute, so a
   crash mid-program leaves a `Pending` row that `reconcileStaleRuns` repairs
   at startup.
3. **A program job advances `cjLastFire` and `cjRunCount` whether the program
   succeeded or failed** (D4); the failure text is the requirements' reason
   (`exited with status 2`, `not found: …`, `not allowed: …`, `stopped after
   N seconds`).
4. **One-shot** switches off after its first *started* run, as today.
5. **The session opens only when `cpMessageAfter` is on, the exit is
   `PeExited 0`, and something was printed** (D5). The row then stays
   `Running` with the session id and the existing turn-complete handler ends
   it — so a failed session makes the run `Failed`.
6. **A pre-existing message schedule** loads, shows, fires, triggers and
   validates exactly as before.
7. **Every completion write announces `ChangedSchedules`** so an open page
   shows the new `Last output` without a reload.

---

## 4. Testing strategy

TDD per work unit; the red test first.

- **Pure (`Seal.Cron.Program`, hspec + QuickCheck)**
  - `splitProgramArgs`: spaces/tabs split; `a;b`, `&&`, `$HOME`, `*`, quotes
    are single words passed through; empty/whitespace → `[]`; a word with NUL
    is refused; `prop`: no word changes when joined and re-split.
  - `isAllowedProgram`: membership of canonical paths; empty set refuses
    everything (`prop`); a `..`-containing path is refused unless it
    canonicalizes to an allowed entry.
  - `renderOutputPrefix`: 3,999 → as-is; 4,000 → as-is; 4,001 → 4,000 + cut
    with total 4,001; `prop`: length ≤ 4,000 and the total is preserved.
  - `renderSessionPrompt`: never starts with `/` for any output (QuickCheck
    with outputs beginning `/`, `#`, whitespace); cut line present only when
    cut; message omitted when empty.
  - `programFailureText`: `exited with status 2`, `stopped after 120
    seconds`.
- **Drain (`Seal.Tools.Exec.Proc`, IO with a pipe)**: a program printing
  5,000 spaces then `hi` → prefix `hi`, total 5,002; a multi-byte character
  straddling the 4,000 boundary is counted once; a program printing 100 KB
  does not fail with a broken pipe; **a program writing 1 MB to stderr and
  exiting 0 completes and does not time out** (concurrent drain).
- **Runner (`Seal.Cron.Runner`, fakes)**: refusal cases (`not found`, `not
  allowed`, workdir missing, **workdir `~/x/../.seal/keys` refused as
  canonical**) each recorded as a failed fire; success with no message →
  Completed, no session callback; success with output + box on → session
  callback receives the composed prompt, row stays Running; `PeTimedOut` →
  Failed `stopped after N seconds`; `PeExited 1` → Failed `exited with status
  1`-shaped text; **session-open `Left` → Failed and `checkAutoDisable`
  called** (one case per failure source: gate refusal, timeout, non-zero
  exit, `rdRun` `Left`, session-open `Left`); completion for an older start
  time leaves a newer row alone; completion announces; **a slow fake `rdRun`
  returns from `startProgram` before the completion** (tick does not block).
- **Types (`TypesSpec`)**: round-trip a message job and a program job; decode
  a pre-change job file (no `kind`, `prompt` present) as `CtMessage`; decode
  a run row without the output fields.
- **Operations (`OperationsSpec`)**: `validateJob` matrix — empty program,
  bad workdir, workdir under `~/.seal`, program under `~/.seal`, kind
  switch without the required field, args over the limit.
- **Scheduler (`SchedulerSpec`)**: `fireNow`/`fireGuarded` with a program
  delegate — pending row recorded, `Running` after `CronProgramStarted`,
  counters advanced on success and on `Left`; five failures → disabled;
  one-shot off; overlap protection while `Running`; concurrency budget.
- **Opcode (`CronSpec`)**: create/read/list/update/trigger with kind
  program; `read` renders the program lines and a message job renders none
  of them; `list` prose + `kinds` JSON; program trigger is guarded; message
  trigger unchanged.
- **API**: POST/PUT with the program fields; `last_run` in the detail JSON;
  refused bodies; `TemplatesSpec` gate with the new `scCron` leaf;
  `SecuritySpec` round-trip.
- **Frontend (vitest)**: `fieldProblems` per kind (each new message);
  `changeFrom` + `KEYS`/`same` for a kind-only edit; the schedule decoder on
  a program job and on one without `kind`; `latestRun` wiring; every
  `Last output` state; the list meta suffix; `NewScheduleEditor` allows a
  program schedule; a message schedule renders no `Last output` row and its
  figures note is unchanged.
- **Not unit-testable**: the `Serve.hs` wiring itself (building `RunnerDeps`
  from the gateway's refs). Its cover is `RunnerSpec` plus the manual run
  (§5); the design says so rather than implying coverage.
- **`make hardened`** joins the gate for this change (it is not part of
  `make check`), with the `HardenedBuildSpec` assertion.

## 5. Verification (a human must run it)

On this machine: allow-list `printf` in `security.toml` and restart; create a
program schedule in the Schedules page (`printf` with an argument, `* * * *
*`), and watch: no session appears; `Last output` shows the text **without a
reload**; an empty-output program shows `The last run printed nothing` and
opens no session; a program exiting 1 shows `The program failed: exited with
status 1`; with *Message the agent after the run* ticked a printing program
opens one session whose first message is the lead-in + output. Also a
`CRON_MANAGE` create, read, list and trigger from the TUI. Plus `make check`
and `make hardened`.

## 6. Open items for the operator (not reviewers)

*Nothing here is a blocker for implementation planning of the design's shape;
these are decisions the operator makes, each with a default.*

1. **NEW REQUIREMENT (designer round 1) — default DECLINE**: a hint under
   Program on the form saying the program must be listed in
   `[cron] allowed_programs` in `security.toml` (boot-only, hand-edited).
   Without it a schedule saved without the entry fails `not allowed: …` at
   each scheduled time up to five runs, then switches itself off, and the
   first explanation the person sees is `Last output` days later. Accepting
   changes user-facing copy the frozen requirements do not contain.
2. **Sign-off on the gate surface and the new injection risk (CTO round 1,
   Security round 2, Security round 3)**: the name and shape of `[cron]
   allowed_programs` in `security.toml` — a new human-edited security surface
   that flagged decision 4 assumed would not be needed (the "existing
   allow-list" is not configured anywhere today, D2) — and, with it, three
   facts the operator is accepting: (a) a cron session's first message becomes **program output**
   rather than operator-written text, in a session that runs with the
   gateway's autonomy (which under `--yolo`/`Full` skips the confirmation
   gate, and `cronSpawnBlocklist` is not wired — D10); (b) stdout is stored
   and git-committed into `~/.seal/config`, a tree an agent may commit to.
   **and (c) every `allowed_programs` entry lets an agent run that binary
   with arguments and in a working directory it chooses, on a cadence it
   chooses** (`CRON_MANAGE` is Audited; it skips the confirmation gate) — so
   the operator lists programs whose whole argument surface is safe to grant,
   not just programs safe to run.
   The operator's options: accept all three (default), or (structural
   mitigation, a separate change) restrict cron-opened sessions' autonomy,
   or frame the composed message as harness data in the transcript.
3. **Text not in the requirements, recorded for the PR body / CHANGELOG**:
   the `The scheduled program printed:` lead-in; the `… cut off (N characters
   in all)` line in the session prompt; `arguments ≤ 1,000 chars`; the
   `~/.seal/` refusal; stderr not stored; run-row output is git-committed.
4. **Divergence from the frozen wording (Security round 2, question 1)**: a
   program job advances `cjLastFire`/`cjRunCount` on a failed fire while a
   message job keeps today's no-advance behaviour, although the requirements
   say runs "count a program run as they count a message run". The divergence
   fixes a real pathology (a failing program would re-fire every tick and
   auto-disable in five minutes). Confirm acceptable; the alternative is to
   give message jobs the same fix in a separate change.
5. **Empty-state sentence**: the frozen copy drops "Each run opens its own
   session." from the message-schedule reading — implemented as frozen, noted
   so it is a seen consequence.
