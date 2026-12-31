# `seal analyze` — transcript analysis — Requirements

**Status**: approved 2026-12-22 by the operator, with one amendment
(`--session-dir` is the only input path, short form `-s`; `--entries`,
`--conversation` and `--session` are gone). FROZEN — changing a requirement needs explicit human
approval (a scope change request), not a review fix.

**Branch**: `feat/analyze-subcommand`

**Supersedes**: `docs/superpowers/requirements/2026-12-06-transcript-profile-requirements.md`
(the `seal profile` baseline). That document's time-profiling behaviour is
carried forward unchanged; its subcommand name and its "out of scope" list are
replaced by this one.

**Scope**: the existing `seal profile` subcommand is renamed `seal analyze` and
extended from *where the time went* to *what the session did*: how its context
grew, whether the loop truncated its requests, and whether the loop behaved.
Still one command, one analysis, one output.

> **What this document is.** The operator's review surface: complete
> user-facing behaviour, nothing else. ~3 minutes to review.

## Why

`seal profile` answers one question well: where did the wall-clock time go.
It cannot answer the questions that decide whether a session was healthy.

Session `20261219-225206-751` ran 2 681 messages and produced nothing. Every
fact needed to explain it is already in the transcript files:

- 82 % of the conversation's bytes were thinking blocks (770 k of 954 k
  estimated tokens at the point of failure);
- the loop truncated the request from 200 messages to 20 because it had
  **estimated** 954 k tokens of a 1 M window — while the provider recorded
  218 k input tokens for the request that actually arrived;
- from message 198 onward, **1 241 of 1 341 requests (93 %)** were truncated;
- the model then spent the session re-deriving a task it could no longer see:
  26 `SESSION_MANAGE` calls, and 228 calls that were exact repeats of an
  earlier call;
- 6 turns hit the 200-turn cap.

A person with that report would have stopped the session after ten minutes,
and would have known which knob to turn. Today they must either read 11.6 MB
of JSONL or ask a model to read it for them. The point of this change is that
they need neither.

## Decisions taken (2026-12-22, operator)

1. **The subcommand is `seal analyze`.** The `profile` spelling is **removed**
   — no alias is kept.
2. **One combined output.** The time profile and the context/usage analysis are
   one report and one CSV, not two commands or two outputs.
3. **The truncation replay runs the loop's own code.** The analysis must not
   re-implement or mirror the loop's arithmetic — it calls the same function
   the agent loop calls, so the numbers cannot drift as the truncation code
   changes.
4. **A session is analysed whole, from its directory** — see the amendment
   below, which supersedes the original wording of this decision.
5. **Loop health is in scope** — turns that hit the turn cap, repeated
   identical calls, and failed calls are part of this report.

### Amendment 2026-12-22 — `--session-dir` is the only input

Supersedes decision 4 and the flag list below. A session is analysed in its
entirety, not as a loose file: `--session-dir DIR` is the single way a session
is named, and the tool derives everything else from it. `--entries`,
`--conversation` and `--session` are **removed** (operator sign-off
2026-12-22). `--session-dir` is repeatable, so several sessions can still be
analysed at once. Its short form is `-s` (operator sign-off 2026-12-22) —
unused elsewhere in the CLI, so no existing flag collides with it.

## Command line

```
seal analyze --session-dir DIR [--session-dir DIR ...]
             [--csv FILE|-]
             [--top N]

seal analyze -s DIR [-s DIR ...] [--csv FILE|-] [--top N]
```

- `-s DIR`, `--session-dir DIR` — a session directory, and the only way a
  session is named. `-s` is its short form. The tool reads the
  `entries.jsonl`, `conversation.jsonl` and `session.json` inside it: the
  entries for the event stream, the conversation for the context analysis, the
  session metadata for repo / provider / model / channel. Naming a directory
  that has no `entries.jsonl` is a usage error naming the directory.
  **Repeatable** — one session, or several at once (a session and a sub-agent's
  transcript are each a directory).
- `--csv FILE` — also write the CSV. `-` means stdout. Unchanged.
- `--top N` — how many items each top-N table lists (default 15). Applies to
  the existing slowest-events table and to the new largest-messages table.

A missing or unreadable directory, or one that is not a session directory,
is a usage error (exit 2) naming the path. A session directory whose
`conversation.jsonl` is absent still produces the time report, and the
data-quality block says the context sections were omitted.

## The text report

The eight existing sections (header, where the time went, by opcode, by
program, slowest events, by repo, by sub-agent, data quality) keep their
content and order. Three sections are added **before** data quality. Every
number below is derived from the files; nothing is recorded by the agent loop
for this purpose.

### 9. Context — how the conversation grew

One line per block kind across the session: `thinking`, `text`, `tool_use`,
`tool_result`, `attachment`, `system`, `tool definitions`. Bytes and the
estimated token count for each, largest first, plus each kind's share of the
total. The single line that names this failure is the share line — *thinking
blocks are 81 % of the estimated context*.

Then the growth: the estimated token count of the conversation as it stood at
each turn, and the largest messages in the conversation — index, role, block
kinds, estimated tokens — with the `--top N` bound.

Then the calibration: the loop's **estimate** against the provider's
**recorded** input tokens for the same request. One line per turn at most:
request number, estimated, recorded, and the ratio.

- The recorded figure is what the provider itself counted for the request that
  arrived. It is the only recorded token count in the transcript; everything
  else is an estimate and is labelled as one.
- Where no response carries a usage figure, the comparison is omitted for that
  request rather than guessed.

### 10. Truncation — what the loop did to its requests

The number of requests that were truncated, out of how many, as a count and a
percentage, and the index of the first message at which truncation began.

For the first truncated request, the decision's own figures: the model, its
context window, the output cap, the resulting budget, the estimate, and the
message count kept of how many.

If truncation happened more than once, each occurrence's index and the number
of messages dropped, so the saw-tooth is visible in one screen — a session
that was truncated once is not the same problem as a session truncated 1 241
times.

### 11. Loop health — whether the loop behaved

- **Turns that hit the turn cap** — how many turns ended because the cap was
  reached, and at which message indices.
- **Repeated identical calls** — calls that were issued more than once with
  identical opcode and identical input, with the counts and the number of
  calls beyond the first. The top few are listed, by opcode and how many times
  each was repeated.
- **Failed calls** — the number of tool calls recorded as failed, by opcode.

An absent fact is omitted: a session with no repeated calls does not get a
"repeated calls: 0" line.

### Data quality

Adds: which session directories had no `conversation.jsonl` (context sections
omitted for them), and how many requests could not be replayed because their
envelope was absent.

## The CSV

**One file, one row per timed event**, as today: the same columns, plus the
message the event created and, on model rows, the request's context figures.
A row is still one interval, so `duration_ms` still sums to the reported span.

The existing `source` column now carries the **session directory** rather than
an `entries.jsonl` path, since the directory is what the operator named. A
sub-agent's directory is a source like any other.

New columns, blank where they do not apply:

| Column | On | Content |
|---|---|---|
| `message_index` | rows that created a message | 0-based index into `conversation.jsonl` |
| `message_role` | same | `User` / `Assistant` |
| `message_blocks` | same | comma-joined block kinds, e.g. `thinking,text,tool_use` |
| `msg_bytes` | same | total bytes of the message's content |
| `msg_est_tokens` | same | estimate for that message alone |
| `ctx_est_tokens` | every row | estimate for the whole conversation at that point |
| `ctx_window` | model rows | the model's context window |
| `ctx_budget` | model rows | the budget the request was cut to |
| `ctx_truncated` | model rows | `true` / `false` — did the loop truncate this request |
| `ctx_kept` | model rows | messages kept of the conversation length |

**No secrets, still.** Message bytes are counted, never emitted: no message
text, no tool output, no field of a message reaches the report or the CSV.

## Constraints

Carried forward unchanged from the 2026-12-06 baseline: read-only (writes only
the `--csv` path and refuses to write over its own inputs); never runs a shell
or executes what it reads; no secrets ever; the categories reconcile with the
span; a degraded input degrades the report and never fails it; deterministic
byte-for-byte for the same inputs; no polling, no network.

Changed by this document:

- **It knows one layout now — the one you name.** `--session-dir` reads a
  session's files by their known names inside a directory the operator names.
  There is still no default path, no `~/.seal` discovery, and no session-id
  resolution: the directory is always given explicitly.
- **A session is the unit of analysis.** There is no way to pass a lone
  `entries.jsonl` or `conversation.jsonl`; a session directory is the input,
  and everything inside it is derived from that one argument.
- **The analysis is not self-contained.** The truncation replay calls the
  agent loop's own decision function. That is decision 3, and it means the
  report is bound to the loop's current arithmetic by construction.

Two invariants that must not weaken:

- **`seal analyze` is never an opcode.** No module under `src/Seal/ISA/`,
  `src/Seal/Gateway/` or `src/Seal/Agent/` may import it. (The loop's
  truncation *decision* is imported by the analysis; the dependency runs one
  way only, and the existing source-grep guard is extended to hold that line.)
- **The estimate and the decision are the loop's.** If the analysis and the
  loop ever disagree about a request, that is a bug in the analysis, not a
  caveat in the report.

## Out of scope

- **Recording anything.** No new field in the transcript, no new event kind,
  no change to `conversation.jsonl`, `entries.jsonl` or `seal.log`.
- **Changing the truncation behaviour** — this reports what the loop did,
  it does not change what the loop does. (The loop's own fixes are separate
  work.)
- **Replaying requests exactly as sent** — the report replays the *decision*
  the loop made, from the recorded envelope and conversation. The exact
  serialized request is not recorded unless the debug flag is on, and that
  file is not a required input.
- **Cost in currency, cross-session trends, a database, a UI** — unchanged
  from the baseline.
- **Attributing the unaccounted bucket**, repairing transcripts, TTFT —
  unchanged from the baseline.

## Done when

1. `seal analyze --session-dir <a real session>` prints the full report from
   one directory, with all three new sections populated, on session
   `20261219-225206-751` (or any session of comparable size).
2. On that session the report states that thinking is the majority of the
   estimated context, and shows the estimate-versus-recorded ratio for the
   requests that have a recorded usage figure.
3. The truncation section reports 1 241 of 1 341 requests truncated on that
   session, with the first truncation's window, output cap, budget, estimate
   and kept count.
4. The loop-health section reports the 6 turns that hit the turn cap and the
   repeated identical calls.
5. `--csv out.csv` writes one file whose `duration_ms` still sums to the
   reported span, and whose new columns are populated per the table above.
6. `seal profile` is gone: `seal analyze` is the subcommand, with no alias.
   `-s DIR` is accepted as the short form of `--session-dir DIR`.
7. A session directory with no `conversation.jsonl` still produces the time
   report, and says in the data-quality block that the context sections were
   omitted.
8. `make check` is green, and the existing opcode-scoping guard still fails if
   a module under `src/Seal/ISA/`, `src/Seal/Gateway/` or `src/Seal/Agent/`
   imports the analysis.
