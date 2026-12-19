# Tool output logs — Requirements

**Status**: approved 2026-12-17 by the operator (revision 5, approved as written). FROZEN — changing a requirement now needs an explicit scope-change request.
**Revision**: 5 (a processor entry is the command's own argv; transform is a list of built-in names or argv lists; padded `000001.log` names; log reads folded into `SESSION_MANAGE`).

**Branch**: `feat/tool-output-logs`
**Scope**: every tool call a session makes — its complete output is kept on the
harness machine, the model is told where, and the model can read or summarise
it.

> **What this document is.** The operator's review surface: the complete
> user-facing behaviour of the feature, and nothing else. ~2 minutes to
> review.

## Behaviour

### Every tool result is written to a log file on the harness machine

A tool call's **complete** output is written to a file before the result is
handed back. The file is on the **harness machine** — never on the execution
machine, even when the call ran on another one — in a per-session directory
beside the session's transcript, named with a per-session auto-incrementing
number: the first logged call of a session is `000001.log`, the second
`000002.log`, and so on. The name is **zero-padded**, so sorting the directory's
names lexicographically gives chronological order. A number is never reused and
never skipped; a call that writes no file takes no number.

There is **no size limit** on the file: it holds the call's whole output,
however large — the inline cap never stops the log being complete, and no
truncation marker is ever written into it.

A call that produced nothing still gets a file (empty), so "produced nothing"
is distinguishable from "was not logged".

### What the model receives: one reference line

Every logged call's result gets one **reference line** at its top, naming the
file and its size in bytes:

```
[output → 000007.log, 212 bytes]
```

Under that line is what the **transform** (below) produced from the raw output.
The file name in the reference line is the name the model uses to ask for the
file's content (see *Digging into a log file*).

### How the raw output becomes what the model sees: a chain of processors

What is configured is a **transform**: an ordered list of **processors**, each
a function from bytes to bytes, applied to a tool call's raw output to produce
what the model sees. The log file always holds the raw output, untouched.

Two processors are built in:

| processor | bytes → bytes |
|---|---|
| `truncate` | Over the inline cap: the output's first cap bytes, plus the truncation marker today's cap writes. At or under the cap: unchanged. |
| `agr` | Always run `agr` on the log file (it has its own small-file gating and passes small files through verbatim); when it returns a summary, append hints for digging further. |

**An operator can also supply their own processor**: a **command** — an
executable with its arguments, written as a plain argv list — run with the log
file's bytes on standard input and its standard output taken as the replacement
bytes. An entry is either a built-in name (a string) or an argv list (a list of
strings) — there is no wrapper object and no shell.

- Processors are applied **in the order listed**; each receives the previous
  one's output.
- The default transform is the single processor `truncate` — today's behaviour,
  unchanged.
- A processor that **fails** — an unknown built-in name, an executable not
  found, a non-zero exit, empty output, or over its time limit — is **skipped**:
  the bytes pass through that step unchanged, and the next processor (if any)
  receives them. The model is never given an empty result by a processor.
- Each processor has a **time limit** (default 30 seconds); exceeding it skips
  that processor like any other failure.
- Whatever the transform produces, the **reference line is always there** and
  the log file is always the complete raw output.
- The transform is **operator configuration** — written by a person in
  `config.toml`, never derived from anything in a session, and never writable
  by an agent.

### Digging into a log file

The model has two ways to get at a log file's content, both chosen by the model
per result, neither needing a person to approve or trigger anything:

- **A summary from `agr`** — `SESSION_MANAGE { action: "summarize_output" }`
  runs the agent-reader summariser on the log file and returns its summary.
  It can be narrowed: a content pattern to match, a kind of item to keep, a
  byte range to extract, a limit on items.
- **The text itself** — `SESSION_MANAGE { action: "read_output" }` returns the
  file's text by offset and limit, in pages.

Both take the log file's name as it appears in the reference line. No new
opcode is added: the session is the container of everything a session owns —
its transcript, its metadata, and now the raw output of its tool calls — so
reading a session's own log is one more action on the opcode that already
reads the session's files. A log file is therefore never reachable by a
workspace-path call. The `agr` processor's output carries **hints** naming
these two routes, so the model knows how to see more without being told.

### What the person sees

The web transcript shows the tool result as the model received it: the
reference line, then what the transform produced. The reference line opens the
log file so a person can read all of it.

### Exceptions

A few calls are **not** written to a log file, because writing their output
down would defeat the call or persist a secret:

- `SECRET_MANAGE` — its output can hold a vault secret, and a secret must never
  be persisted.
- `ASK_HUMAN` / `SHOW_HUMAN` — the result is a person's answer, not data.
- `SKILL_MANAGE` (load) — its output is a skill body that must reach the
  model's context whole; a reference would not load the skill.

Every other opcode, trusted and untrusted alike, is logged.

## What the user sees

**A small output** — the default transform leaves it alone, with the reference
line above it:

```
[output → 000007.log, 212 bytes]
Build complete. 14 tests passed.
```

**A large output, default `truncate` transform** — today's capped result, plus
the reference:

```
[output → 000008.log, 4812304 bytes]
Compiling Seal.ISA.Ops.Bin ...
[... today's truncation marker ...]
```

**A large output, `agr` transform** — the summary, the size, and how to dig in:

```
[output → 000008.log, 4812304 bytes — agr summary]
000008.log (ci-log) 12045 lines, 4812304 bytes
  errors=2  warnings=14  sections=6
  1  [Error] src/Bar.hs:12:5: Variable not in scope: baz
  2  [Error] src/Quux.hs:88:1: Could not find module Qux
Dig deeper: SESSION_MANAGE {action: "summarize_output", file: "000008.log", find: "..."}
         or SESSION_MANAGE {action: "read_output", file: "000008.log", offset: 0, limit: 500}
```

**An operator's own processor** — say `["head", "-n", "200"]` — its output
appears where the raw output would have:

```
[output → 000008.log, 4812304 bytes]
[... the first 200 lines of the raw output ...]
```

**A call that produced nothing** — a file exists and is empty:

```
[output → 000009.log, 0 bytes]
```

**An exception** — unchanged from today: no reference line, no file, the answer
inline as it is now.

## Constraints

- **The file is never truncated and never deleted.** It survives the call and
  the session's end; nothing prunes it on a schedule.
- **The file is the raw output** — never what a processor produced, never the
  arguments, never the harness's own annotations, never a truncation marker.
- **A log file can never be reached as a workspace path.** `FILE_READ`,
  `FILE_WRITE`, `FILE_PATCH`, `SEARCH_FILES`, `BIN_EXEC` and `SHELL_EXEC`
  cannot read or write it — only the harness-side routes can.
- **Secrets are never written to a log file.** `SECRET_MANAGE` is excluded, and
  the harness adds nothing of its own to a logged file.
- **A logged result never loses its error status.** A failing call is still a
  failure to the model and to the transcript, and its error text is logged like
  any other output.
- **A log file written for a call on another machine is on the harness
  machine**, so reading it never needs that machine to be reachable.
- **Every logged call gets its own number**, including two calls of the same
  opcode with the same arguments.
- **The log file's name never depends on the opcode, arguments or outcome** —
  only on the number.
- **A processor never loses output**: the transform chooses what the model sees
  inline, the file always holds the rest, and a processor that fails is skipped
  rather than emptying the result.
- **A processor is a fixed-argv executable, never a shell.** The argv is exactly
  what is written in the config file; the model supplies no part of a
  processor's command line, and a processor cannot be named or configured by
  anything in a session.
- **A log file is addressed only by its name**, never by a path — the model
  names the file it was shown, and the harness resolves it inside the session's
  own log directory. No request can name a file outside that directory.
- **`SESSION_MANAGE`'s existing actions keep working unchanged**, and its
  existing actions' behaviour is not affected by a log existing.

## Out of scope

- Changing any opcode's own output or page size other than what the reference
  line and the transform replace.
- Pruning, rotating, or compressing log files.
- Streaming a log's output live while the call is still running.
- Letting the model choose a log file's name or location.
- Letting the model choose the transform (an operator setting, not a per-call
  or per-session one).
- A per-session or per-opcode transform.
- A new human-facing button for running `agr`.
- Changing the web transcript's rendering beyond the reference line and its
  link to the file.

## Done when

1. A tool call's complete output is written to a file on the harness machine
   before the result is handed back, for a local and for a remote call.
2. Files are named `000001.log`, `000002.log`, … per session, with no reuse and
   no gaps, and the number in the reference line is the number of the file
   written; sorting the names lexicographically gives chronological order.
3. A file holds the entire output of a call whose output exceeded the inline
   cap — on a local call and on a remote one — with no truncation marker in it.
4. The reference line names the file and its size in bytes, and the file is the
   raw output even when the transform changed what the model saw.
5. With the transform `["truncate"]` (the default), an output under the cap
   comes back inline in full, and one over the cap comes back as today's capped
   result with its truncation marker.
6. With the transform `["agr"]`, `agr` is run on every output regardless of the
   inline cap — `agr` does its own size gating, passing small files through
   verbatim; when it returns a summary, hints to dig further follow.
7. The transform is a list in a config setting: an entry is either a built-in
   name (`truncate`, `agr`) or an argv list naming a command; the entries are
   applied in order, each receiving the previous one's output.
8. An operator-supplied command receives the log file's bytes on standard input
   and its standard output replaces the bytes the model sees; it runs with no
   shell and no model-supplied arguments.
9. A processor that fails (an unknown name, executable missing, non-zero exit,
   empty output, or over its time limit) is skipped: its input passes through
   unchanged and the model still receives the rest of the chain's output.
10. A call that produced no output still gets a numbered file, and its reference
    line says 0 bytes.
11. Each of the three exceptions writes no file, takes no number, and returns
    its output inline as it does today.
12. `SESSION_MANAGE` gains `summarize_output` (accepting a content pattern, a
    kind, an extract and a limit) and `read_output` (accepting an offset and a
    limit); the first returns an `agr` summary of the named log file, the
    second its text.
13. No workspace-path tool call can read or write a log file, and no
    `SESSION_MANAGE` request can name a file outside the session's own log
    directory.
14. A failing call is still a failure, gets a reference line, and its error text
    is in the log.
15. The web transcript shows the reference line, and following it opens the
    whole file.

## Notes for the design phase

Facts the design should not have to rediscover — **not** requirements.

- `SealPaths` is `~/.seal` (`spHome`), `spState = <home>/state`,
  `sessionDir = <state>/sessions/<sid>`, which already holds
  `conversation.jsonl`, `entries.jsonl`, `requests.jsonl`, `seal.log`.
  `TurnEngine` creates the directory per session; the session delete route
  removes it. `Seal.Session.Branch` copies a session's files to a child — a
  decision exists for whether a child inherits a counter or starts at 1.
- `.seal` is in `Seal.Security.Path.blockedNames`, so a workspace-relative
  `SafePath` cannot reach the log dir. A read of a log must be a harness-side
  (trusted) path — as `SESSION_MANAGE get` already reads the session store.
  `FILE_READ` is `UntrustedOpcode` and confined to the workdir on the execution
  machine, which is why it cannot reach a log file.
- `SESSION_MANAGE` (`Seal.ISA.Ops.Session.sessionManageOp`) is a
  `TrustedOpcode` with `authorizeManage` accepting `action` in
  `["new", "list", "search", "get"]`; a narrowed child registry
  (`sessionSearchOnlyOp`) accepts only `["list", "search", "get"]`. Adding an
  action means touching both authorize gates, the schema enum, the tool
  description, and `Seal.Agent.Loop`'s `repeatScope`.
- `ToolResultPart` is a newtype over `Text`; `OpResult.orParts` is what the
  model sees, `orRecorded` is the secret-free transcript payload.
- `Seal.Agent.Loop.dispatchOne` is the single place the model's tool result
  becomes a `CbToolResult` appended to `conversation.jsonl` (which is also the
  model's replayed context). Sub-agents run through
  `Seal.Agent.Runtime.Delegation.Worker` and are their own sessions.
- The inline cap: `Seal.Tools.Timeout.ttcMaxOutputBytes` (config
  `max_output_bytes`, default 50 000), `Seal.Tools.Exec.Local.defaultMaxOutputBytes`,
  `Seal.Tools.Exec.Remote` (`maxOutput = 50_000` in `runReal`/`runRealBytes`),
  `Seal.Tools.Exec.UntrustedIO` (`readBoundedMaybe … 50_000`), and
  `Seal.Tools.Exec.FileExplorer`. `Proc.readBounded` **closes the pipe** after
  the cap (the child gets EPIPE) and appends the truncation marker — so a
  logged call's whole output cannot come from the existing bounded read.
- The remote arm streams nothing: `runReal` reads up to `maxOutput` from the
  `ssh` child's stdout. Whole remote output on the harness machine means the
  stream is drained to the harness-side file (never held in memory whole).
- `Seal.Gateway.ToolResultPreview` shortens tool-result text for the web at
  read time (`preview_bytes` query, `tool-result` slice route); `StepResult.tsx`
  renders `ResultPart`s and loads slices. It is display-side only.
- `agr` is on the host PATH (`/Users/zoe/.cargo/bin/agr`), not in the flake dev
  shell's `buildInputs`. No opcode wraps it today. Its flags: `-o
  json|text|labels|offsets`, `-s <regex>`, `-k <kinds>`, `-x <selector>`, `-n
  <max-items>`, `-b <bytes>`. It auto-detects a format (ci-log, haskell, text,
  …). A probe on a 16 KB synthetic build log returned `format: ci-log`,
  `total_items: 0` — worth measuring on real logs before relying on it.
- `config.toml` is read from `spConfig` (`~/.seal/config/config.toml`) by
  `Seal.Config.File`; `[tool_timeout]` already has `max_output_bytes` (the
  inline cap) and `kill_grace_micros`, so a sibling section for the transform
  fits. `~/.seal` is agent-immutable (AGENTS.md rule 3), so a transform the
  operator writes there cannot be changed by the agent.
- A TOML array is heterogeneous, so `transform = ["agr", ["head", "-n", "200"]]`
  is valid: a string entry is always a built-in name, an array entry always a
  command argv. That keeps the two unambiguous with no wrapper object.
- Invariant 1 permits a Trusted opcode or harness path to run a fixed-argv
  invocation of a specific trusted binary; an operator-supplied processor
  command is the same shape (argv from operator config, no shell, no values
  from the model or the transcript).
- `SECRET_MANAGE` is the sole member of `Seal.ISA.Registry.secretOpcodes`;
  `Seal.Session.Search` and `Seal.ISA.Ops.Session` use it to redact.
- Consolidated opcode idiom: one opcode with an `action`/`mode` field
  (`SESSION_MANAGE`, `SKILL_MANAGE`, `MEMORY_MANAGE`, `SECRET_MANAGE`, …).
- Two builds must not run at once in one workdir; `make check` / `make lint`
  wrap `nix develop` (bare `cabal` reports false failures off-Nix).
