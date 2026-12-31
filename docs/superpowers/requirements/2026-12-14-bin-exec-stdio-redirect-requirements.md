# `BIN_EXEC` file redirection — Requirements

**Status**: approved 2026-12-14 by the operator. FROZEN — changing a
requirement now needs an explicit scope-change request.
**Revision**: 3 (output names generated, not supplied; `capture_output` enum).
**Branch**: `exec/bin-exec-stdio-redirect`
**Scope**: the `BIN_EXEC` opcode only, on both the local and the remote
execution machine.

> **What this document is.** The operator's review surface: the complete
> user-facing behaviour of the feature, and nothing else. It is the baseline
> every later design and plan is measured against. If it is not something a
> person using `BIN_EXEC` can do or see, it belongs in the design, not here.
>
> **Review cost**: ~2 minutes. That is the point.

---

## Behaviour

One new optional argument on `BIN_EXEC`, plus one for input:

```
BIN_EXEC { binary, args, cwd?, timeout?, machine?,
           stdin_file?, capture_output? }
```

**Input is named; output is not.** `stdin_file` names the file to read.
`capture_output` says *where output goes*; the harness names the files, so a
caller can never collide with an existing file. Each file is created fresh and
exclusively, and its name is reported back.

| argument | type | meaning |
|---|---|---|
| `stdin_file` | string | File whose contents become the command's standard input. |
| `capture_output` | enum | Which streams to write to files instead of returning. One of `"none"` (default), `"stdout"`, `"stderr"`, `"both"`, `"combined"`. |

The four capturing values mean:

| value | stdout | stderr |
|---|---|---|
| `"stdout"` | file | returned inline |
| `"stderr"` | returned inline | file |
| `"both"` | its own file | its own separate file |
| `"combined"` | one shared file, with stderr interleaved in order |  |

Because every value is a single choice, no combination is contradictory —
there is no invalid input to detect, and nothing has to win.

The output files live in `<workdir>/tmp/` on the machine that runs the command
— with `machine:` set, that machine's workdir. Omitting both arguments is
exactly today's behaviour.

## What the user sees

**Stdout captured** — the output is not in the reply; its name and size are:

```
[stdout → tmp/out-3f9a2b1c.log, 48123 bytes]
[exit code: 0]
```

**Stdout and stderr captured separately** — two files, one shared token so they
pair up visually:

```
[stdout → tmp/out-3f9a2b1c.log, 48123 bytes]
[stderr → tmp/err-3f9a2b1c.log, 312 bytes]
[exit code: 0]
```

**Combined**, like a shell's `2>&1` — one file, one size covering both streams:

```
[output → tmp/output-3f9a2b1c.log, 48435 bytes]
[exit code: 0]
```

**Only stderr captured** — stdout is small, so it is still returned inline:

```
Build complete.
[stderr → tmp/err-3f9a2b1c.log, 312 bytes]
[exit code: 1]
```

**A failing command, stderr not captured** — the diagnostic stays inline as it
is today, next to the size of the captured stdout:

```
[stdout → tmp/out-3f9a2b1c.log, 48123 bytes]
error: cannot find symbol
[exit code: 1]
```

**Stdin from a file** — nothing extra is rendered; the command reads it.

**A captured stream that produced nothing** — the file exists and is empty, so
"produced nothing" is visible and distinct from "was not captured":

```
[stderr → tmp/err-3f9a2b1c.log, 0 bytes]
```

**An invalid argument** — the call fails before running anything, and says why:

```
BIN_EXEC: capture_output must be one of none, stdout, stderr, both, combined
```

## Constraints

- **Nothing is written outside `<workdir>/tmp/`.** There is no way for a caller
  to name an output file at all, so no output path can escape it. This keeps
  `~/.seal/` — the harness's security-critical state — untouchable, as no
  opcode may ever read or write there. The same applies to `stdin_file`, which
  is confined by the same rule (flagged issue 2).
- **An existing file is never overwritten.** Generated names are created
  exclusively, so a collision can never clobber a file. **Amended 2026-12-14
  (operator approval; see Amendments):** a collision is *refused* with a clear
  error naming the argument, not retried under a new name. At 8 hex characters
  a collision cannot be an accident, and retrying would give a racing process
  repeated attempts within one call.
- **Captured output is never truncated.** The existing 50 KB inline cap does not
  apply: the file holds the command's whole output, however large. This is the
  entire point of the feature.
- **The reported size is the number of bytes actually written**, measured on the
  machine that ran the command.
- **The files are ordinary workdir files.** `FILE_READ` (with pagination),
  `FILE_PATCH` and `rg` can read them. They survive the call; nothing deletes
  them on any schedule.
- **Redirecting does not weaken credential injection.** `BIN_EXEC` with `git` or
  `gh` on a registered repo still authenticates; the capture applies to the
  command's output, not to the harness's own credential pre-flight.
- **The harness writes no secret into a captured file.** Whatever the command
  itself writes is the command's business; the harness adds nothing.
- **A rejected argument never runs the command.** Validation happens before
  execution.

## Out of scope

- `SHELL_EXEC`, `SETUP_REPO`, `PROCESS_MANAGE` — the request is `BIN_EXEC` only.
  Shell redirection (`> file`) already works in `SHELL_EXEC` because it runs a
  shell; this exists because `BIN_EXEC` deliberately does not.
- Letting the caller choose an output filename, or the write mode.
- Streaming, tailing, or partially returning a captured file.
- Reading a head/tail preview of a captured file into the reply automatically.
- Cleaning up `tmp/` on any schedule.
- Any change to how `BIN_EXEC` output is rendered in the web UI or chat channels.
- The pre-existing 50 KB inline cap for non-captured output.

## Done when

1. `BIN_EXEC` accepts `stdin_file` and `capture_output` with all five values,
   and the tool schema offered to the model declares both, enumerating the
   values.
2. With `"stdout"`, standard output is absent from the reply, which states the
   generated file's name and its size in bytes.
3. With `"stderr"`, standard error is likewise absent and its own file's name
   and size are stated.
4. With `"both"`, two distinct files are named, each with its own size.
5. With `"combined"`, both streams land in one file, interleaved in order, with
   one size, and the reply names only that file.
6. A reported size equals the byte length of the file written — for output both
   smaller and larger than 50 KB.
7. With `stdin_file`, the command receives that file's contents on standard
   input.
8. The exit code is still reported when any stream is captured, and a non-zero
   exit is still visible as a failure.
9. An invalid `capture_output` value is refused before the command runs, and
   the value is not silently coerced to `"none"`.
10. Generated names never overwrite an existing file (a collision is refused
    with a clear error — see Amendments), and always resolve inside
    `<workdir>/tmp/`.
11. The behaviour is identical when the call is routed to a remote machine: the
    file is created in that machine's workdir `tmp/`, and the size reported is
    its size there.
12. `git`/`gh` calls that resolve a credential still inject it when a stream is
    captured.
13. Calls that pass neither argument behave exactly as today — same output,
    same truncation, same errors.

## Needs your call (4)

1. **`capture_output` value that names only one stream, on a command whose
   other stream then fails.** With `"stdout"`, a failure's stderr comes back
   inline as today. Default: **yes, inline** — the diagnostic is the part a
   reader needs, so it stays in the reply where it cannot be missed.
   *Consequence:* a failing build still shows why at the top level, and the
   model is not forced into a `FILE_READ` to find out it failed. This is why
   `"stdout"` alone is genuinely useful and not just the default.
2. **How freely may `stdin_file` point?** Default: **any workdir-relative path,
   or an absolute one** — the same confinement rule `cwd` already uses, with
   blocked locations (`.env`, `.ssh`, `.gnupg`, `.netrc`, `.seal`) refused, and
   the file must exist on the execution machine. *Consequence:* the agent can
   feed an existing repo file to a command without copying it into `tmp/`
   first, and can read nothing that `FILE_READ` cannot already read.
3. **A captured stream that produces no output.** Default: **create the file
   anyway, empty, and report 0 bytes**. *Consequence:* "the command wrote
   nothing to stderr" is distinguishable from "stderr was not captured", at the
   cost of a zero-length file per call that used the argument.
4. **Capturing output while also needing the tail of it.** Default: **out of
   scope** — no automatic preview; the model does a `FILE_READ`. *Consequence:*
   two calls instead of one for "capture a 200 KB log, show me the last 20
   lines"; in exchange the reply stays small, which is the point of the feature.

The generated-name scheme — `tmp/out-3f9a2b1c.log`, `tmp/err-3f9a2b1c.log`,
`tmp/output-3f9a2b1c.log`; role prefix, one shared token, so a pair visibly
belongs together — is settled per your instruction and is not a question.

Reply with corrections, or "defaults" to accept all four.

## Amendments

**A1 — a name collision is refused, not retried** (approved 2026-12-14 by the
operator). The Constraints text above and Done-when 10 are updated to match.
Full reasoning and scope of the change:
`2026-12-14-bin-exec-stdio-redirect-requirements-amendments.md`.
