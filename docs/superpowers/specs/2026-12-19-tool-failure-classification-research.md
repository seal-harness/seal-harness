# Feature Research: how harnesses decide a tool call failed

**Date**: 2026-12-19
**Question**: a tool call's exit status is not its success. `grep` exits 1 on
"no matches", `diff` exits 1 on "files differ", `git diff` exits 1 when there
are changes, `test` exits 1 when the condition is false. How do the major
harnesses turn a result into a *failure*, and what should Seal do?
**Method**: direct source reading of local clones
(`~/code/{openclaw,hermes-agent,opencode,zeroclaw,pureclaw}`,
`~/claude-code/src`), the Gemini CLI shell tool at `main` (fetched), and Codex
at `main` (fetched). Every claim carries a `file:line`. Seal's own behaviour
was measured, not assumed — see §7.
**Companion**: `2026-12-16-tool-output-limits-research.md` (same tier of
harnesses, different axis).

---

## 0. TL;DR

| Harness | What decides "failed" | Non-zero exit is | Per-command exceptions |
|---|---|---|---|
| **Claude Code** | `is_error` computed *in the tool*, from a per-command semantic table | **a failure** unless the table says otherwise | `grep`/`rg`, `find`, `diff`, `test`, `[`; PowerShell adds `findstr`, `robocopy` |
| **Codex** | the handler's `success` flag — **always `Some(true)`** for shell | **never** a failure; the code is text in the header | none needed |
| **Gemini CLI** | `error` field on `ToolResult`, **not** the exit code | **not** a failure; code is in `llmContent` + `data.isError` | none needed |
| **Hermes** | `_detect_tool_failure` → `exit_code != 0` on a `terminal` result | **a failure** | `grep`-family, `diff`, `find`, `test`, `curl`, `git` — as a *note*, not a verdict change |
| **OpenClaw** | `status === "failed"` from the runtime | **not** a failure except **126/127** | hardcoded shell-failure set |
| **OpenCode** | thrown error = failed; a returned result is success | **never** a failure | none needed |
| **ZeroClaw** | `ToolResult.success = output.status.success()` | **always** a failure | search tool special-cases `>= 2` |
| **PureClaw** | `isError = exit /= 0` | **always** a failure | none |
| **Seal (today)** | `is_error` OR the text ends `[exit code: N]`, `N /= 0` | **always** a failure | **none** |

**The two camps.** The harnesses split cleanly:

1. **Exit code is the verdict** (Seal, ZeroClaw, PureClaw, Hermes' detector,
   Claude Code's default) — they must then carry a per-command exception
   table, or they are wrong about `grep`.
2. **Exit code is data** (Codex, Gemini CLI, OpenCode, OpenClaw) — the tool
   *ran*; what it printed is the model's problem. No exception table is
   needed, and no false failures are possible.

**Recommendation for Seal** (§8): move the *failure* decision off the exit
code and onto the opcode's own `orIsError`, and keep the exit code as text the
model reads. Then the only opcodes that need a semantic rule are the ones Seal
itself shells out to — today exactly one: `SEARCH_FILES`, which is running
`rg` and reporting "no matches" as a failure.

---

## 1. Claude Code — a per-command exception table

The most explicit design, and the one that names the problem.

`tools/BashTool/commandSemantics.ts:1-6`:

> Many commands use exit codes to convey information other than just
> success/failure. For example, grep returns 1 when no matches are found,
> which is not an error condition.

A `CommandSemantic = (exitCode, stdout, stderr) => {isError, message}`
(`:11-18`), a `Map` of per-command entries (`:33-79`), a
`DEFAULT_SEMANTIC` of `exitCode !== 0` (`:22-28`), and:

| Command | Rule | `message` when benign |
|---|---|---|
| `grep` (`:34`), `rg` (`:43`) | `isError: exitCode >= 2` | `No matches found` |
| `find` (`:52`) | `>= 2` | `Some directories were inaccessible` |
| `diff` (`:62`) | `>= 2` | `Files differ` |
| `test` (`:71`), `[` | `>= 2` | `Condition is false` |
| everything else | `exitCode !== 0` | `Command failed with exit code N` |

Which command's semantics apply is decided by
`heuristicallyExtractBaseCommand` (`:112`): split the command line, take the
**last** segment (that is what sets `$?`), take its first word. The comment
is candid — *"May get it super wrong - don't depend on this for security"*.

The verdict then decides control flow, not just display: `isError` and not
interrupted → **throw `ShellError`** (`BashTool.tsx:714-716`), and the
`Exit code N` line is appended only when it *is* an error (`:696-700`). So a
benign code is silently re-labelled and an error becomes a thrown tool error.
The benign case still tells the model something: `returnCodeInterpretation`
(`BashTool.tsx:808`, `:289`) is on the `Out` object and rendered when there is
no output (`BashToolResultMessage.tsx:156`).

`PowerShellTool/commandSemantics.ts` is the same idea, and its header
(`:1-16`) records **why the table is not needed for native cmdlets**:
`Select-String` exits 0 on no-match, `Compare-Object` exits 0 regardless —
only *external* executables have the problem. Its table adds `findstr`
(`:64`) and, best of all, `robocopy` (`:76-96`), whose exit codes are a
**bitfield** (0–7 success, 8+ error) — *"the single most common 'CI failed but
nothing's wrong' Windows gotcha"*. `diff`, `fc`, `find`, `test` are
**deliberately omitted** (`:49-58`) because PowerShell aliases them to
cmdlets, so the name is ambiguous. That omission is the honest limit of the
approach: a name-keyed table cannot resolve an aliased or wrapped command.

**Read:** correct where it applies, but it is a maintained allow-list of
exceptions against a default that is wrong. Any command not on the list is
judged by its exit code, which is the bug this whole document is about.

---

## 2. Codex — the exit code is never the verdict

Codex deletes the problem at the source. Every shell call returns
`FunctionToolOutput { ..., success: Some(true) }` — in
`codex-rs/core/src/tools/handlers/shell.rs`, in the shell handler path
(`run_exec_like`, and again in `ShellCommandHandler::handle`, which has its
own copy). The value is **hardcoded `true`**; the exit code is not consulted.

Where the exit code goes instead: into the *text* the model reads. Two
renderers carry it:

- `format_exec_output_for_model` → `Exit code: {n}` / `Wall time:` /
  `Output:` (`codex-rs/core/src/tools/mod.rs`);
- the unified-exec `response_header` → `Process exited with code {n}`
  (`codex-rs/core/src/tools/context.rs`), plus `exit_code` as a JSON field in
  code mode (`.../process_manager.rs`, `.../shell_spec.rs`).

So Codex's rule is: **the tool call succeeded because the tool ran.** Whether
the command it ran did what the model hoped is information, not status. The
`success: Some(false)` path exists but is for `FunctionCallError` —
`RespondToModel`, aborts, denials — not for a command that exited non-zero.

The cost Codex pays: `codex exec` exits 0 even when a command inside failed
(openai/codex#15536, and the maintainer's answer that a non-zero command
*"can be expected during a test or a retry. We can't infer from that exit code
whether the overall task failed."*) That is the same judgement, applied to
the CLI exit code.

---

## 3. Gemini CLI — same as Codex, plus a data field

`packages/core/src/tools/shell.ts` (at `main`). The `ToolResult` `error` field
— the thing that makes it a *failure* — is set from `result.error` only:

```ts
const executionError = result.error
  ? { error: { message: result.error.message, type: ToolErrorType.SHELL_EXECUTE_ERROR } }
  : {};
```

A non-zero exit does **not** set it. Instead (`executeInternal`, shell branch):

```ts
if (result.exitCode !== null && result.exitCode !== 0) {
  llmContentParts.push(`Exit Code: ${result.exitCode}`);
  data = { exitCode: result.exitCode, isError: true };
}
```

`llmContent` is what the model sees; `data.isError` is a metadata flag that
**does not flow into `error`** — a deliberate split. The git history explains
it: PR #24475 *"Hide errors from the user if they are intended mostly for the
model"* — *"the tool did its job running the command"*. `returnDisplay` for a
non-zero exit is just `Command exited with code: N`.

Gemini also had to *add* the non-zero report after the fact: PR #30846
*"report nonzero shell exits in stream-json tool results"* and PR #30521 — the
headless consumer had been told `status: "success"` with no exit code. So
Gemini's answer is: keep the verdict at success, make the exit code visible in
*every* output channel (model content, `data`, stream-json event).

---

## 4. Hermes — the exit code decides, and a note softens it

Two separate mechanisms, and the split is instructive.

**The verdict** — `agent/display.py:811` `_detect_tool_failure(tool_name, result)`:

```py
if tool_name == "terminal":
    exit_code = data.get("exit_code")
    if exit_code is not None and exit_code != 0:
        ... return True, f" [exit {exit_code}]"
```

Non-zero is a failure, full stop, for the `terminal` tool. (Other tools are
judged from structured `{"error": ...}` / `{"success": false}`, then a text
heuristic — `'"error"' in lower or result.startswith("Error")`.)

**The note** — `tools/terminal_tool.py:1387` `_interpret_exit_code(command,
exit_code)` returns a *string*, never a bool. Its header states the goal:
*"The model sees a raw exit_code=1 from `grep` and wastes a turn
investigating something that just means 'no matches'."* The table (`:1416-1443`)
is broader than Claude Code's — `grep`/`egrep`/`fgrep`/`rg`/`ag`/`ack`,
`diff`/`colordiff`, `find`, `test`/`[`, plus `curl` codes (6 unresolved host,
7 failed connect, 22 HTTP error, 28 timeout) and `git` 1 (*"often normal — e.g.
`git diff` returns 1 when files differ"*). It is attached as
`result_dict["exit_code_meaning"]` (`:2157`) beside `exit_code` (`:2151`).

Note this is the *opposite* resolution from Claude Code: Hermes keeps exit 1
as a failure in its own tally and adds a sentence for the model. It fixes the
*wasted turn*, not the *miscount*. It also base-command-extracts the same
heuristic way (`re.split(r'\s*(?:\|\||&&|[|;])\s*', command)`, take last,
strip `VAR=val`, strip path — `:1405-1413`).

---

## 5. OpenClaw — only 126/127 are failures

`src/agents/bash-tools.exec-runtime.ts:525-547`. On process exit:

```ts
const isShellFailure = exitCode === 126 || exitCode === 127;
const status = isNormalExit && !isShellFailure ? "completed" : "failed";
```

Anything else — including 1, including a failing test suite — is
**`status: "completed"`**, and the text gets
`` `\n\n(Command exited with code ${exitCode})` `` (`:540`). Only when status is
`failed` does the host `reject(new Error(outcome.reason))`
(`bash-tools.exec.ts:564-567`). 126/127 are singled out because they mean the
*tool* could not run (`Command not found` / `Command not executable`,
`:550-555`) — an infrastructure failure, not a command result.

The same rule on the consumer side: `isToolResultError`
(`pi-embedded-subscribe.tools.ts:243-258`) reads a `details.status` string
and returns true for `"error"` or `"timeout"` — never for an exit code.

**Read:** the cleanest statement of the principle in the corpus. The
distinction they encode is *the shell failed* vs *the command failed*, and
only the former is a tool-call failure.

---

## 6. OpenCode and the rest

**OpenCode**: a tool call fails iff it *throws*. `ExecuteResult` carries
`{title, metadata, output, attachments}` (`tool/tool.ts:48-53`) — there is no
success field at all, so the return path cannot express a failure;
`tool-error` in the processor is a thrown error (`session/processor.ts:416-419`).
Shell deliberately returns `exit: code` as **`metadata`** (`tool/shell.ts:589`)
— and *never* throws for a non-zero exit. It also keeps output even on abort
or timeout, appending a `<shell_metadata>` block instead. Its `grep` tool
does not invoke the exit code at all: the ripgrep service converts it —
`code === 1 ? [] : rows` (`packages/core/src/ripgrep.ts:141`), with
`code === 2` reported as `partial` rather than an error, and only an
unexpected code raising. Same for the glob path (`:266-273`).

**ZeroClaw** (Rust): `ToolResult { success, output, error }`
(`src/tools/traits.rs:6-10`) and shell sets `success: output.status.success()`
(`tools/shell.rs:184`) — exit code is the verdict, no exceptions. Its content
search is the hand-rolled exception: `if exit_code >= 2 { … "Search error" }`
(`tools/content_search.rs:304-311`), with the comment *"0 = matches found,
1 = no matches (grep/rg), 2 = error"*. Note it *does* treat `>= 2` as an error
— right, whereas `find` and `diff` are missing from its model.

**PureClaw** (Seal's sibling): `shapeResult` (`Tools/Shell.hs:31-40`) —
`ExitFailure n -> isError = True`, and the tool handler returns `(Text, Bool)`
so the bool *is* the error flag. No exception table.

**NanoClaw**: not a harness at this layer — it drives the Claude Agent SDK
(`container/agent-runner/src/`), so it inherits Claude Code's semantics
wholesale. Worth noting as the "delegate" answer.

---

## 7. What Seal does today, measured

Seal has **no** per-command exception table, and its rule lives in *three*
places that must agree:

- `Seal.Tools.Exec.Types.formatExitResult` (`:369-373`) folds a non-zero exit
  into the text as `[exit code: N]`, and the dispatcher records
  `is_error = False` — explicitly, with a comment saying the command *ran*
  (`:355-364`);
- `Seal.Transcript.ToolTally.count` (`:81-83`):
  `isErr || maybe False (/= 0) (exitCodeAt text)`;
- the frontend, `frontend/src/core/transcript/tools.ts:110-111` (regex
  `/\[exit code:\s*(\d+)\]\s*$/`) and `:140`
  (`failed: b.is_error === true || (code !== null && code !== 0)`).

So Seal is in camp 1, with Claude Code's problem and none of its mitigation.
Three concrete defects:

### 7.1 `SEARCH_FILES` reports "no matches" as a failure

`Seal.ISA.Ops.Search.searchFilesOp` (`:57-72`) runs `rg` through
`uioSearchFiles`. Verified by running it (ghci, 2026-12-19):

```
op = searchFilesOp ws (SecurityPolicy AllowAll Full) 100 []
input = {"pattern":"zzzznomatchhere","path":"."}   -- a directory with no match
→ orIsError   = False
  orParts     = [TrpText "\n[exit code: 1]"]
  orTail      = "\n[exit code: 1]"
  orRecorded  = {"path":".","pattern":"zzzznomatchhere","result_count":2}
```

Three things wrong in one result:

1. **It reads as a failure** to the tally and the transcript: the text ends
   `[exit code: 1]`, `N /= 0`, so `exitCodeAt` returns `Just 1` and the call
   is counted as failed. `rg` exits 1 because there were no matches — the
   search *succeeded*.
2. **The model gets nothing but the code.** `orParts` is the bare annotation;
   the body is empty. Compare Claude Code, which returns the string
   `No matches found`, and Gemini, which always includes an `Output:` line. A
   model that reads `[exit code: 1]` has to know `rg`'s exit convention to
   interpret it — exactly the wasted turn Hermes' `_interpret_exit_code`
   exists to prevent.
3. **`result_count` is 2, not 0.** `ls = take limit (T.lines out)` where `out`
   is `"\n[exit code: 1]"` — two lines (`""` and the annotation), so the
   recorded count is the number of lines in the *error tail*. `result_count`
   is the number the transcript records for the operator.

Same shape for `SHELL_EXEC` (`Seal.ISA.Ops.Shell:83`) and `BIN_EXEC`
(`Bin.hs:177`, `:303-306`): all three fold the exit tail through
`trailingExitTail` and return `orIsError = False`.

### 7.2 The scale of it in real transcripts

Measured across Mighty's 460 local sessions
(`~/.seal/state/sessions/*/conversation.jsonl`, 103 709 tool results):

| | count |
|---|---|
| `is_error = True` | 4 078 |
| non-zero exit, `is_error = False` | 4 316 |
| **counted failures today** | **8 394** |
| — of which a benign exit code | **999 (11.9 %)** |

The benign 999, by source:

| | count |
|---|---|
| `BIN_EXEC` `grep` exit 1 | 394 |
| `SEARCH_FILES` exit 1 (no match) | 295 |
| `BIN_EXEC` `rg` exit 1 | 237 |
| `SHELL_EXEC` `grep` exit 1 | 67 |
| `SHELL_EXEC` `rg` exit 1 | 6 |

So **one in eight "failed" tool calls was not a failure.** `grep` and `rg`
account for 704 of the 999 — and every one of those is a `BIN_EXEC`/`SHELL_EXEC`
call where *Seal has no way to know what the command was*, because `BIN_EXEC`
takes an arbitrary binary. That is the argument against Claude Code's approach
for Seal: a name-keyed table over Seal's generic exec opcodes would have to
cover every binary a user might name.

### 7.3 Which of the 4 316 are actually benign?

Not all are `grep`. Classifying the non-zero exits by the invoking binary:
`grep` 394, `gh` 257, `rg` 237, `git` 199, `sh` 94, `python3` 88, `codegraph`
48, `bash` 38, `npm` 35, `find` 26 … and by `git` subcommand: `-C` 121,
`grep` 14, `push` 12 (a failed push **is** a failure), `merge-base` 5
(exit 1 with no common ancestor — arguably data), `commit` 5 (a rejected
commit is a failure). `gh`: `pr` 115, `api` 57 (a 404 is a real failure).

**Read:** the benign codes are a *minority* of non-zero exits and are
**command-specific in a way no static table gets right** — `git` is benign on
`diff`/`grep` and a genuine failure on `push`, and the subcommand is not the
first word. Claude Code has the same problem (its extractor takes the *last*
segment's first word, so `git -C repo diff` resolves to `git`).

---

## 8. What Seal should do

Two designs are defensible; they differ in what Seal gives up.

### Option A — exit code is data (Codex/Gemini/OpenCode/OpenClaw)

A call fails iff the opcode sets `orIsError` — the field Seal already has
(`Seal.ISA.Opcode:49-54`). The dispatcher stops folding the exit status into
the verdict; the exit code stays *in the text* the model reads, and is
available in `orRecorded` as a number for the transcript.

- **Upside**: no exception table, no false failures, and it fixes §7.1 for
  free — `SEARCH_FILES` gets its text back and reports `orIsError = False`
  because it succeeded. A `git push` that fails is still caught, because the
  model reads the code. Matches the majority of the corpus (Codex, Gemini,
  OpenCode, OpenClaw).
- **Downside**: the *status bar* tally stops reflecting "did the work
  succeed". The requirement (`2026-12-16-tool-call-status-requirements.md`,
  "Failed means … the command exited non-zero") would need an amendment —
  and it is precisely the requirement that encoded the bug.
- **Open question**: what does a shell failure look like? OpenClaw's
  `126/127` rule is the model to copy — 126/127 mean the *tool* could not run,
  and that is a tool-call failure, not a command result.

### Option B — keep the exit code as the verdict, add rules (Claude Code/Hermes)

Add a `CommandSemantic`-style table for the opcodes where Seal *knows* the
command: `SEARCH_FILES` (it runs `rg`) and `BIN_EXEC` when the binary basename
is unambiguous. Add Hermes' `_interpret_exit_code` note so the model is never
stranded on `[exit code: 1]`.

- **Upside**: the status bar keeps meaning "the work failed".
- **Downside**: it is the table that is wrong by default. It cannot cover
  `SHELL_EXEC` (whose command is a whole shell line, where the exit code is
  the *last* command's — Claude Code's extractor is admittedly heuristic),
  and it cannot cover `BIN_EXEC` on an arbitrary binary. Measured, a table
  over the observed data would have to encode 25+ binaries and, for `git`,
  per-subcommand rules. That is a maintenance surface with a wrong default.

### Recommendation

**Option A, with one narrow exception.** Concretely:

1. **`orIsError` is the only verdict.** `Seal.Transcript.ToolTally.count`
   drops the `exitCodeAt` term; the frontend drops `(code !== null && code
   !== 0)`. Both rules currently exist to *agree* with each other
   (`ToolTally.hs:11-15` says so) — they become trivially identical.
2. **The exit code stays visible and becomes structured.** `formatExitResult`
   keeps the `[exit code: N]` tail (the model reads it), and the opcode may
   put `exit_code` in `orRecorded` so the transcript has it as a number. This
   is Gemini's `data.isError`/`llmContent` split: one channel for the model,
   one for the operator.
3. **A tool that could not run is still a failure.** Adopt OpenClaw's rule:
   `126`/`127` (and Seal's existing `Left ExecNotImplemented`, which covers
   a missing binary) are tool-call failures; a command's own exit code is
   not.
4. **Fix `SEARCH_FILES`** (§7.1): `orIsError = False`, body
   `No matches found` when `rg` exited 1, `result_count = 0`. This is the one
   place Seal *does* know its command, so it is the one place a semantic rule
   belongs.
5. **Add Hermes' note** for the exec opcodes' common benign codes as a
   *model-facing sentence*, not a verdict change — the `exit_code_meaning`
   mechanism. Cheap, and it is the thing that stops the wasted turn.

**What this costs.** The status bar changes meaning: `Tools ✓ 33, ✗ 1` becomes
"33 calls ran, 1 tool broke". That is the honest number — a command that
returned "no matches" did not fail — and it needs a requirements amendment,
which is Mighty's call, not a design decision I should slip in. The
alternative is to keep two numbers: *calls that ran* (from `orIsError`) and
*calls whose command exited non-zero* (from the code) — which is what the data
in §7.2 naturally splits into, and what Codex exposes as `success` vs
`exit_code`.

**Open questions for the operator:**

1. Does "failed" in the status bar mean "the tool broke" or "the work did not
   succeed"? They are different numbers (999 apart in the local corpus) and the
   frozen requirement currently says the second, implemented as the first.
2. Should the benign-code note be added to the *result text* (Hermes) or to a
   metadata field the UI renders (Claude Code's `returnCodeInterpretation`)?
3. `git push` failing and `git diff` returning 1 are the same exit code from
   the same binary — is per-subcommand classification worth having at all, or
   is that exactly the work the model should do?

---

## 9. Corpus

| Harness | Path / ref | Read at |
|---|---|---|
| Claude Code | `~/claude-code/src` | `tools/BashTool/commandSemantics.ts`, `PowerShellTool/commandSemantics.ts`, `BashTool.tsx`, `services/tools/toolExecution.ts` |
| Codex | `openai/codex` @ main, `rust-v0.144.0` | `core/src/tools/handlers/shell.rs`, `core/src/tools/mod.rs`, `core/src/tools/context.rs`, `core/src/unified_exec/process_manager.rs` |
| Gemini CLI | `google-gemini/gemini-cli` @ main | `packages/core/src/tools/shell.ts`; PRs #24475, #30521, #30846; issues #30542, #30553 |
| Hermes | `~/code/hermes-agent` | `tools/terminal_tool.py:1387,2150-2157`, `agent/display.py:811` |
| OpenClaw | `~/code/openclaw` | `src/agents/bash-tools.exec-runtime.ts:525-570`, `bash-tools.exec.ts:564`, `pi-embedded-subscribe.tools.ts:243` |
| OpenCode | `~/code/opencode` | `packages/opencode/src/tool/tool.ts:48`, `tool/shell.ts:589`, `session/processor.ts:416`, `packages/core/src/ripgrep.ts:141` |
| ZeroClaw | `~/code/zeroclaw` | `src/tools/traits.rs:6`, `src/tools/shell.rs:184`, `src/tools/content_search.rs:304` |
| PureClaw | `~/code/pureclaw` | `src/PureClaw/Tools/Shell.hs:31-40` |
| Seal | `~/code/seal-harness` @ `feat/tool-output-logs` | `Seal/Tools/Exec/Types.hs:355-373`, `Seal/Transcript/ToolTally.hs:81-93`, `Seal/ISA/Ops/Search.hs:57-72`, `frontend/src/core/transcript/tools.ts:110-140` |
