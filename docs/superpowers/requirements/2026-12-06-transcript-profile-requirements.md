# Transcript profile (`seal profile`) — Requirements

**Status**: approved 2026-12-06 (operator accepted all six flagged defaults).
**Scope**: a new `seal` subcommand that reads transcript files the operator
names and reports where a session spent its time.

**Frozen**: 2026-12-06. Changes from here are scope-change requests requiring
human sign-off, not review fixes.

### Decisions taken at approval (all defaults, accepted by the operator)

1. **CSV is opt-in** — `--csv FILE` or `--csv -`. Without it, the text report
   only.
2. **Sub-agent time is never added into parent totals** — it overlaps the
   parent's wall clock. Own section, marked in the CSV, stated in one line.
3. **`--session FILE` is optional** — absent, provider/model/channel are
   "unknown" and repo comes from `SETUP_REPO` entries alone.
4. **Missing file exits 2**; a file with no parseable events prints that fact
   and exits 0.
5. **The subcommand is `seal profile`.**
6. **Out of scope**: `--all-sessions`, SQLite, cost in currency, TTFB.

### Operator ruling 2026-12-06 — AGENTS.md rule 3 scope

Security review raised that rule 3 ("No opcode may ever read or write files
under `~/.seal/`") is literally already exceeded by `SESSION_GET`, a Trusted
opcode that reads `entries.jsonl` via `sessionDir`. The operator's ruling:

> The main motivation behind that rule is that we don't want agents to have
> unrestricted write capabilities to that directory that it could use to make
> changes to sensitive config files that are not supposed to be modifiable by
> agents. This is different. As long as we limit the behavior to the creation
> of session profiling data, I think we should be fine. After all, opcodes do
> result in things being written in many locations underneath `.seal` all the
> time.

**Consequences for this change** (binding, not review-suggested):

- `seal profile` may read operator-named transcript paths under `~/.seal/`.
  It is a human-driven CLI subcommand, not an opcode, and it writes only the
  `--csv` output path.
- Its write capability is **limited to the creation of profiling data**. It
  never creates, moves, repairs, or deletes a session artifact, and it refuses
  to write its output over any of its own inputs.
- It must never become an opcode, and no opcode-driven code path may reach it.
  This is enforced structurally, not by convention: a source-grep test asserts
  that no module under `src/Seal/ISA/`, `src/Seal/Gateway/`, or
  `src/Seal/Agent/` imports `Seal.Command.Profile` or any `Seal.Profile.*`
  module.

> **What this document is.** The operator's review surface: the complete
> user-facing behaviour, and nothing else. It is the baseline the design and
> plan are measured against.

### Amendment 2026-12-06 — the exec label omits the program

§"The text report" §5 said the exec label is *"its program plus a truncated
first line of its command"*. The slowest-events table has a **program column
immediately beside the label**, so that wording printed the program twice on
every exec row. Operator sign-off 2026-12-06: **the label carries the
command's first line only**; the adjacent program column carries the program.
The 60-character bound and the truncation marker are unchanged.

### Erratum 2026-12-06 — "wall-clock span" means the reported span

This document says numbers are "a share of the session's wall-clock span" and
describes §1's span as "first to last event". For **multiple sources** the
literal union reading (`max end − min start`) is arithmetically incompatible
with constraint 5, because the CSV holds one row per interval per source and
therefore sums to the **sum** of per-source spans, not to their union. Measured
on real transcripts, the two differ by up to 13 %.

The union reading also produces the failure constraint 5 exists to prevent:
profiling two sessions a day apart would report every category as `0.0 %`.

So, binding for the design and plan:

- **reported span** = the sum, over non-sub-agent sources, of
  `(last event − first event)`. This is the denominator for every percentage
  and the number the CSV reconciles to (after filtering
  `parent_session_id = ""`).
- **wall clock covered** = `max end − min start` across all sources. Reported
  as its own line; never a denominator.

> **Review cost**: ~2 minutes.

---

## Why

A session can run for hours and report nothing but a final answer. The operator
cannot see whether the time went into the model, into `make check`, into a
sub-agent, or into waiting for themselves to answer a question. Without that,
there is no way to decide whether to change the prompt, change the build, or
change how often the agent stops to ask.

The data is already on disk (`entries.jsonl` carries a microsecond timestamp on
every event), so this is a *reading* problem, not a *recording* problem. No new
instrumentation, no change to the agent loop, no schema change.

## What the user gets

A new subcommand, `seal profile`, that turns transcript files into a profile of
where the time went. Two outputs from one analysis:

- **a text report on stdout**, for reading now;
- **a CSV file**, for `duckdb`, `q`, a spreadsheet, or anything else later.

The tool is **generic**: it knows nothing about `~/.seal`, session directories,
or the layout of a session. The operator names the files. This is deliberate —
the same analysis works on a session, on a sub-agent's transcript, on a
transcript copied off another machine, or on a set of them at once.

## Command line

```
seal profile --entries FILE [--entries FILE ...]
             [--session FILE]
             [--csv FILE|-]
             [--top N]
```

- `--entries FILE` — an `entries.jsonl`. **Repeatable.** Each file is a
  "source"; rows carry the source they came from.
- `--session FILE` — an optional `session.json`, used only to learn the
  session's repo, provider, model, and channel. Repeatable, matched to an
  `--entries` file by directory.
- `--csv FILE` — also write the CSV. `-` means stdout. Absent means text
  report only.
- `--top N` — how many slowest individual events the text report lists
  (default 15).

Anything the files cannot supply is reported as unknown rather than guessed.
A missing or unreadable file is a usage error (exit 2) naming the path. An
`entries.jsonl` with no parseable events prints that fact and exits 0.

## The text report

Sections, in this order. Numbers in seconds and as a share of the session's
wall-clock span.

**1. Header** — the sources read, the span covered (first to last event), how
many turns, how many model calls, how many tool calls, how many sub-agent
transcripts, and the provider/model/channel/repo when known.

**2. Where the time went** — one line per category, largest first:

| Category | Means |
|---|---|
| `model` | from a request to its response — wall time spent waiting on the provider |
| `tool` | an opcode running; broken out by opcode in §3 |
| `human-wait` | `ASK_HUMAN`, and time spent at an approval prompt |
| `between turns` | the gap after one turn ends before the next begins — the operator thinking, or the session parked |
| `unaccounted` | anything the derivation cannot attribute |

`human-wait` is a category of its own on purpose. Waiting for a person is not
tool work and not model latency, and collapsing it into `tool` hides the single
largest cost in some sessions.

The categories plus `unaccounted` sum to the span exactly, by construction.

**3. By opcode** — count, total, mean, p50, p95, and max for every opcode that
ran, slowest total first.

**4. By program** — the same table, for the program an exec call ran, derived
from what the call itself recorded (a `BIN_EXEC`'s binary name; a
`SHELL_EXEC`'s command after any leading `cd …` / `VAR=…` / subshell). This is
the "build times" view: `make`, `npm`, `cargo`, `git`, `nix` each get their own
row. Calls that are not exec calls are grouped as `(not exec)`.

**5. Slowest individual events** — the `--top N` longest, each with its
category, opcode, program, duration, and a short one-line label. The label for
an exec call is its program plus a truncated first line of its command. Labels
are drawn from a fixed vocabulary and truncated — **raw opcode input is never
printed or written**.

**6. By repo** — only when a source used more than one repo. A session that
cloned a second repo gets a row per repo, with the time that ran under each, so
"time in the wrong repo" is visible.

**7. By sub-agent** — only when sub-agent transcripts were among the sources.
Each child appears by id with its own model/tool/time totals. Sub-agent time
**overlaps** the parent's wall clock while it runs in the background, so it is
reported separately and never added into the parent's category totals. The
report says so in one line rather than leaving the reader to assume either way.

**8. Data quality** — stated plainly, because the numbers are derived rather
than recorded: that all timings are derived by differencing event timestamps;
how many events could not be attributed; how many requests had no response;
how many sub-agent transcripts were read; whether a `seal.log` was present (it
is never required).

## The CSV

One row per timed event, including `model`, `tool`, `human-wait`, `between
turns`, and `unaccounted` rows, so the file's `duration_ms` column sums to the
span and nothing is lost by not pre-aggregating. Written with a header row.

| Column | Content |
|---|---|
| `source` | the `--entries` path this row came from |
| `session_id` | from `session.json` when given, else the source's directory name |
| `parent_session_id` | when the source is a sub-agent transcript, else empty |
| `turn` | 1-based turn index within the source |
| `seq` | 1-based row order within the source |
| `category` | `model`, `tool`, `human-wait`, `between-turns`, `unaccounted` |
| `opcode` | opcode name for tool rows, else empty |
| `program` | derived program for exec rows, else empty |
| `repo` | repo in effect for this row, else empty |
| `machine` | execution machine recorded for this call, else empty |
| `model` | model id for model rows, else empty |
| `start_ts` | ISO-8601, UTC |
| `end_ts` | ISO-8601, UTC |
| `duration_ms` | integer milliseconds |
| `ok` | `false` for a call recorded as failed, else `true` |
| `tokens_in` / `tokens_out` | for model rows, else empty |
| `stop_reason` | for model rows, else empty |

CSV quoting follows RFC 4180 so a spreadsheet opens it without a fight.

## Constraints

Invariants a user would notice being violated. Not negotiable as part of this
change.

1. **The tool is read-only.** It opens the files the operator names and writes
   nothing except the `--csv` output path. It never creates, moves, or touches
   a session directory.
2. **The tool knows no Seal layout.** No default paths, no `~/.seal`, no
   session-id resolution, no env-var-driven discovery. Given the same file
   contents in a different directory it produces the same output. This is what
   makes it work on a transcript copied off another machine.
3. **It never runs a shell, and never executes anything it reads.** The files
   are data.
4. **No secrets, ever.** Opcode input is read for two derived values only — the
   program name for exec calls, and a truncated label for the slowest-events
   list — and is otherwise discarded. Raw input is never printed and never
   written to the CSV. A `SECRET_MANAGE` call contributes its name and
   duration and nothing else.
5. **The categories reconcile.** The sum of `duration_ms` in the CSV equals the
   span the header reports, to within rounding. If it does not, that is a bug,
   not a caveat.
6. **A degraded input degrades the report, never fails it.** Unpaired
   requests, absent `session.json`, absent `seal.log`, a child transcript with
   no parent — each is reported in §8 and the rest of the analysis proceeds.
7. **The tool is deterministic.** Same inputs, same output, byte for byte, so
   two profiles can be diffed.
8. **No polling, no network.** It reads files and exits.

## Out of scope

Stated so they are not re-litigated during design.

- **Recording durations.** Derivation is accurate enough to ship: on the
  reference session, derived active time is 12 029 s against `seal.log`'s own
  turn totals of 12 063 s — 0.3 % apart. Writing `durationMs` into the
  transcript is a separate change.
- **Time-to-first-token / provider queueing.** Not recorded anywhere, so it
  cannot be derived. `model` time is request-to-response wall time.
  Splitting it into queue-vs-generation needs new instrumentation.
- **Cost in currency.** The repo carries no pricing table. Tokens are reported;
  money is not.
- **Cross-session trends, a database, a UI.** `duckdb` over the CSV is the
  intended answer. There is no `--all-sessions`, no SQLite, no web view.
- **Repairing or rewriting transcripts.** Read-only.
- **Sessions in the legacy `transcript.jsonl`-only format.** There are none in
  the wild; if one is passed it is reported as unreadable rather than
  half-parsed.
- **Attributing the `unaccounted` bucket.** Its size is reported honestly and
  left at that.

## Done when

1. `seal profile --entries <one real session's entries.jsonl>` prints the
   sectioned report on a real multi-hour session, and the category lines sum to
   the reported span.
2. The same command with `--csv out.csv` writes a CSV whose `duration_ms`
   column sums to that same span, and which opens cleanly in `duckdb` with a
   `GROUP BY category` giving the same numbers as the text report.
3. `--csv -` streams the CSV to stdout with no other text mixed in.
4. `--entries` given twice aggregates both sources, and each row's `source`
   and `session_id` say which file it came from.
5. A sub-agent transcript passed as an additional `--entries` appears in §7
   with its own totals, is marked as a sub-agent in the CSV, and is **not**
   added into the parent's category totals (§7's stated behaviour).
6. On a session that cloned two repos, §6 shows both with the time split
   between them.
7. The slowest-events list shows a real `make check` call by name, and grepping
   the report and the CSV for the input of a `SECRET_MANAGE get` call finds
   nothing (constraint 4).
8. Running the same command twice produces byte-identical output
   (constraint 7).
9. Pointing the tool at a path that does not exist exits 2 with the path in the
   message; pointing it at a file with no events prints so and exits 0
   (constraint 6).
10. Run in a directory with no `.seal` anywhere on the path, with `SEAL_HOME`
    set to nonsense, the tool behaves identically (constraint 2).
11. `make check` passes, and the new behaviour has tests that fail against the
    pre-change tree.

## Notes for the design phase

Facts the design should not have to rediscover. **Not** requirements.

- `entries.jsonl` is the only timing source and needs no new field: every event
  carries `ts` (UTC, microsecond precision). Across 190 418 events in 278
  sessions, timestamps are strictly monotonic — no reordering, no duplicates.
- Event kinds in the wild: 60 552 `request`, 60 377 `response`, 69 360
  `harness`. `compaction` exists in the type but appears in zero sessions.
- **Turn boundaries**: a `request` carrying an `envelope` key is the first
  request of a turn; continuation requests omit it. Verified on all 278
  sessions — envelope-carrying requests never exceed total requests, and
  envelope counts match turn counts.
- **Tool durations**: tool dispatch is sequential (`mapM dispatchOne` in
  `Agent/Loop.hs`), so a call's window is its own `ts` to the next event's
  `ts`. The window includes the next call's setup — measured at 0.3 % of total
  active time, which is why it is acceptable.
- **`erDurationMs` is never written.** Zero of 190 418 entries carry it. The
  derivation is the only option, by the operator's decision.
- **`ASK_HUMAN` and approval gates** are the human-wait signal: an
  `EKHarness` entry whose `op.name` is `ASK_HUMAN`, or whose meta carries an
  `approval` key. The latter appears zero times in the current corpus (all
  sessions ran autonomous), so this path is currently untested against real
  data and needs a synthetic test.
- **Sub-agent transcripts** are ordinary `entries.jsonl` files under a
  parent's `agents/` directory (1 333 exist), each with its own
  `session.json` whose `parent` field names the parent. They have no
  `seal.log`. The generic path interface means they need no special handling —
  they are just more `--entries` files.
- **Repo**: `session.json`'s `repo_url` covers 198 of 299 sessions;
  `SETUP_REPO` entries cover 210, including 12 with no `session.json`. Seven
  sessions genuinely switched repos mid-session (distinct host/owner/name after
  normalising `.git` and `git@host:` forms). Ten more appeared multi-repo only
  because the same repo was spelled two ways — normalise before deciding a
  switch happened.
- **Program derivation**: `BIN_EXEC` records `{binary, args}`, so the program is
  the `binary` field. `SHELL_EXEC` records a command string; the program is the
  first token after stripping leading `(`, `cd … &&`, `cd … ;`, and `VAR=…`
  prefixes. Top tokens across the corpus: `python3`, `grep`, `sed`, `git`,
  `bash`, `echo`, `timeout`, `rg`, `sh`, `ls`, `gh`, `nix`, `make`.
- **Failure signal**: an `EKHarness` entry whose meta carries `error` (91 in the
  corpus, all `retries_exhausted`) or `timeout_s`. Model outcomes live in
  `response` entries' `meta.outcome` (`completed` 16 299, `stopped` 14,
  `max_turns` 16, absent 44 075).
- **Secret safety**: the on-disk writer redacts secret-opcode *results*
  (`redactMessages`), not inputs. `SECRET_MANAGE` inputs in the corpus carry
  only `{action, name}` — names, never values. Still, the design must treat all
  input as untrusted and emit only derived scalars, per constraint 4.
- **Percentiles**: no existing helper in the tree; a sorted list and index
  selection is enough (max ~10⁴ rows per session).
