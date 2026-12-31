# A schedule that runs a program — Requirements

**Status**: approved 2026-12-30 (operator, via the web app: "This requirements document looks good").
**Branch**: `feat/cron-run-program` (to be cut from `main`)
**Scope**: a cron schedule that runs a program on each run instead of
starting a session.

> **What this document is.** The operator's review surface: the complete
> user-facing behaviour, and nothing else. It is the baseline every later
> design and plan is measured against. If a person cannot see it — in the
> Schedules page, in the sessions list, in the run figures, or in what
> `CRON_MANAGE` takes and answers — it does not belong here.
>
> **Review cost**: ~2 minutes.

---

## The problem

Every schedule does one thing today: when the time comes, it opens a new
session and sends it a message. For work that is not a conversation this is
the expensive way round. The model has to wake, be told what to check, run
the check, and reply — when all that was wanted was that the check ran. And
when a session *is* wanted, the check's answer is usually the first thing it
should be told, and today it is told only after asking for it.

So a schedule needs to be able to run a piece of work directly, and to hand
what that work printed to a session when a session is actually needed.

## Behaviour

### A schedule does one of two things

Every schedule names what it does on each run:

- **Message an agent** — today's behaviour, unchanged. The run opens a
  session and sends it the message.
- **Run a program** — the run runs a program with its arguments. No session
  opens, unless the person asked for one.

A schedule already saved stays a message schedule; nothing about it changes.

### Run a program

A program schedule has:

- **Program** — the name or path of the program to run, such as
  `~/bin/check-mail` or `/usr/local/bin/rotate-logs`. Required.
- **Arguments** — words handed to the program, separated by spaces.
  Optional. Nothing is interpreted by a shell: no quotes, no variable
  expansion, no pipes, globs or redirection. Each word reaches the program
  exactly as typed, so `a;b` is one argument and not two commands.
- **Working directory** — where the program runs. Optional; empty means the
  person's home directory.
- **Message the agent after the run** — a checkbox, off by default.
- Its name, times, time zone, on/off switch and *Run once, then switch off*,
  exactly as today.

A program schedule has no **Agent**, **Provider** or **Model** field and no
**Message** field, unless *Message the agent after the run* is ticked — then
those fields appear and work as they do for a message schedule.

### Handing the output to an agent

With **Message the agent after the run** ticked:

1. the program runs first;
2. if it succeeded **and printed something**, the run opens a session (on
   the usual agent, provider and model rules) and sends it one message: what
   the program printed, then the message the person wrote. The written
   message may be left empty — the output alone is message enough;
3. if the program printed nothing (nothing at all, or only whitespace), no
   session opens. The run still succeeded; only the program ran.

That is the "nothing new today" case: the check runs, finds nothing to say,
and costs no session.

### The same thing from `CRON_MANAGE`

`CRON_MANAGE` can create, read, list, update and trigger a program schedule
too: the program, its arguments, its working directory, and whether to
message the agent after the run. `read` and `list` say which kind a schedule
is. `trigger` fires a program schedule exactly as the clock would.

### What counts as a run

| What happened | Run | Session |
|---|---|---|
| Program exited with status 0 | succeeded | none, unless *message the agent* printed something |
| Program exited with any other status | failed — `exited with status 2` | none |
| Program not found, or not allowed to run | failed — `not found: …` / `not allowed: …` | none |
| Program still running at the time limit | failed — `stopped after N seconds` | none |
| Program could not be started (`Message the agent` on, session failed) | failed, as a message schedule's failed session is today | attempted |

Five failed runs in a row switch the schedule off and tell the operator, as
today. *Run once, then switch off* behaves as today. *Last run*, *Runs* and
*Failures in a row* count a program run as they count a message run. A
schedule whose previous run is still going is skipped rather than started
twice, and the limit on runs at once still applies.

## What the user sees

**The schedule's page**, for a program schedule:

- The head line reads `Runs a program on a schedule` (a message schedule
  still reads `Sends a message to an agent on a schedule`).
- A `Working directory` field whose hint reads `Empty: your home directory.
  The program runs on the machine Seal runs on.`
- Save is refused, beside the field, with `Add a program to run.` while
  Program is empty.
- In the figures card, the note reads `Each run runs this program. Times
  are in this browser's time zone.`
- A new row in the figures card: `Last output`, showing what the last run
  printed — up to 4,000 characters, and when there was more, the line ends
  `… cut off (12,340 characters in all)`. Otherwise it reads `The last run
  printed nothing`, `The program failed: exited with status 2`, or
  `Not run yet`.

**The schedules list**: a program schedule's row says so beside its times
(`Every day at 03:00 · runs a program`), so the two kinds are told apart at
a glance.

**The empty Schedules page**: `A schedule sends a message to an agent, or
runs a program, at set times, such as every morning at 08:00.`

**A program schedule with *Message the agent after the run* ticked**: the
message fields appear with the hint `A run that prints something starts a
session with what was printed, then your message. A run that prints nothing
starts no session.`

**Sessions**: a program run that does not message the agent leaves the
sessions list and the rail exactly as they were — no row, no tab, no unread
count. A run that does message opens an ordinary session, as a message
schedule's does.

## Constraints

These are invariants a person would notice being violated.

1. **Nothing is ever interpreted by a shell.** The program is run with the
   arguments typed and nothing else: no pipes, globs, quotes, variable
   expansion or `;`. The only way to reach a shell is to name one as the
   program — and then the operator's allow-list decides whether it may run
   at all.
2. **A schedule can only run a program the operator allows.** Whether a
   person made the schedule in the web page or an agent made it through
   `CRON_MANAGE`, a program the operator has not permitted does not run: the
   run fails naming the program, and counts as a failure like any other.
3. **A program runs on the machine Seal runs on**, never on a session's
   remote machine.
4. **A program cannot run forever.** At the operator's per-command time
   limit it is stopped and the run fails saying it was stopped.
5. **Output is never silently cut.** What is shown is bounded, and when it
   is cut the person is told so and how much there was.
6. **A program run cannot ask a person anything.** There is no session to
   ask in, so nothing a program prints is treated as a question, an
   approval, or a request.
7. **Failure rules are unchanged.** Five failed runs in a row switch the
   schedule off and notify the operator; *Run once, then switch off* stays
   as it is; overlap protection and the limit on concurrent runs stay as
   they are.
8. **A message schedule is touched by none of this.** It loads, looks and
   fires exactly as before.

## Out of scope

Stated so they are not re-litigated during design review.

- **A history of past runs** — a page or list of every run with its time
  and output. Only the **last** run's output is kept and shown.
- **Running a schedule's program on a remote machine** (a machine other
  than the one Seal runs on).
- **Shell command lines** — pipes, redirection, variables, quoting, `&&`,
  globs. (See constraint 1.)
- **More than one step per schedule**: one program, and at most one message
  after it.
- **Stopping a running program from the page.** Stopping means switching
  the schedule off and letting the current run end or fail on its limit.
- **Live progress** from a running program — nothing streams while it runs.
- **Triggers other than the clock** — webhooks, file watches.
- **Anything about a message schedule.**

## Done when

1. A schedule can be created and edited as **Run a program** — program,
   arguments, working directory, and *Message the agent after the run* — from
   the Schedules page and through `CRON_MANAGE`; an empty Program is refused
   with `Add a program to run.`
2. When a program schedule falls due, the program runs with exactly the
   typed arguments and no shell, and no session appears in the sessions list
   or the rail.
3. Exit status 0 is a succeeded run; any other exit status, a missing
   program, a refused program, or the time limit is a failed run showing the
   status or reason, and counts towards auto-disable after five in a row and
   its notification.
4. With *Message the agent after the run* ticked, a successful run that
   printed something opens one session whose message is the printed output
   followed by the schedule's message; a successful run that printed nothing
   opens no session.
5. The schedule's page shows `Last output` — the printed text up to 4,000
   characters with the cut-off line when longer, or `The last run printed
   nothing`, or why the run failed, or `Not run yet`.
6. A pre-existing message schedule loads, shows and fires as before; a
   program schedule's row in the list reads its times and `runs a program`,
   and its form has no Agent, Provider, Model or Message field unless
   *Message the agent after the run* is ticked.
7. Arguments are passed literally: `;`, `&&`, `$HOME`, `*` and quotes in an
   argument reach the program as typed and start nothing else.
8. A program the operator has not allowed never runs, whether the schedule
   came from the web page or `CRON_MANAGE`; `CRON_MANAGE read` and `list`
   render the program schedule's fields and kind.
9. `make check` passes, and the new behaviour is covered by tests that fail
   against the code before this change.

## Flagged decisions (each taken with a default)

1. **One schedule, two kinds — not a separate schedule type.** → *Default:
   a "What it runs" choice in the one schedule form: Message an agent /
   Run a program. Existing schedules are message schedules and are
   untouched.*
2. **The output can be handed to an agent, and an empty output opens no
   session.** This is what covers both halves of the request — the check
   that finds nothing costs no session, and the check that finds something
   says it at the start of a session. → *Default: an optional "Message the
   agent after the run" checkbox on a program schedule; when on, a
   successful run that printed something opens one session with the output
   first, the person's message after it; a run that printed nothing opens
   none.*
3. **Where the output is seen when no session opens.** → *Default: the
   schedule's own page shows the last run's output (up to 4,000
   characters, saying when it was cut off). No runs-history page.*
4. **Which programs may run, from where, and in which directory.** →
   *Default: the operator's existing command allow-list gates the program;
   the program runs on the machine Seal runs on; the working directory is a
   field, and empty means the person's home directory.*
5. **How long a program may run.** → *Default: the operator's per-command
   time limit (2 minutes unless the operator changed it); a program that
   overruns is stopped and its run fails saying so.*

## Notes for the design phase

Facts the design should not have to rediscover — **not** requirements:

- `CronJob` (`src/Seal/Cron/Types.hs`) has a required `cjPrompt` that the
  JSON codec reads with `.:`, so a program schedule written without it
  would fail to load; existing job files and `FromJSON` compatibility must
  keep working. `cjAgentDefId`, `cjProvider`, `cjModel` exist already.
- `CronFireDelegate = CronJob -> IO (Either Text SessionId)`
  (`src/Seal/ISA/Ops/Cron.hs`) and the gateway's delegate
  (`src/Seal/Command/Serve.hs`) are built around returning a session id; a
  program run has none.
- `CronRun.crSessionId` is a `Text` stamped from the session; a program run
  has no session to stamp. Run rows are matched by job id (`csUpdateRun`),
  and completion is recorded through `applyRunOutcome`; the stale window is
  `cronStaleAfterSeconds` (6 h) and startup `reconcileStaleRuns` repairs
  active rows.
- The scheduler (`src/Seal/Cron/Scheduler.hs`) holds overlap protection,
  the 5-run concurrency budget, `checkAutoDisable` and one-shot
  switch-off; all of them key on run rows, so a program run must write rows
  the same way.
- The web form is `frontend/src/ui/automation/ScheduleFormFields.tsx` +
  `ScheduleEditor.tsx` + `ScheduleFigures.tsx`; the core logic is
  `frontend/src/core/automation/schedules.ts`, the wire type
  `frontend/src/core/api/schedules.ts`; gateway JSON is
  `cronJobSummaryJson` / `cronJobDetailJson` / `cronEditableJson` in
  `src/Seal/Gateway/API.hs` (version hashing included — a new editable field
  belongs in `cronEditableJson`).
- The opcode is `src/Seal/ISA/Ops/Cron.hs` (+ `Seal.Cron.Operations` for
  validation shared by the opcode and the REST routes).
- Execution must go through the harness's capability seams, not
  `System.Process` in a Trusted/Audited path: the two global invariants
  (no shell-wrapping; type-guaranteed argument sanitization) and the
  `SecurityPolicy` / `AllowList` in `src/Seal/Security/Policy.hs` +
  `Command.hs`, with the per-command bounds in `Seal.Tools.Timeout`
  (`ttcDefaultSeconds` 120, `ttcMaxSeconds` 600). `BIN_EXEC`'s allow-list
  (`mAllowList :: Maybe (Set Text)`) is the existing precedent for gating
  a binary name.
- There is no run-history UI at all today: the Schedules page shows only
  `last_fire`, `run_count` and `consecutive_failures`, and no route serves
  `csListRuns`.
