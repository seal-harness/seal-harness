# Feature Research: tool-call output limits, stream handling, and spill-to-file

**Date**: 2026-12-16
**Scope**: how major harnesses cap, label, and recover oversized stdout/stderr
— and the analogous large-file-read strategy, since the mechanisms are shared.
**Method**: direct source reading of the three local clones (Hermes, OpenClaw,
OpenCode) plus vendor docs for Claude Code / Codex / Gemini CLI.

---

## 0. TL;DR — the four axes

Every harness answers the same four questions. Almost nobody gets all four right.

| Axis | Question | Who does it well |
|---|---|---|
| **Cap** | where does the cutoff live, in what unit, and can it be configured? | OpenCode (central service), Claude Code (per-tool-class) |
| **Shape** | head-only, tail-only, or head+tail with a middle marker? | OpenClaw (content heuristic), Hermes (40/60 by default) |
| **Label** | are stdout and stderr distinguishable to the model? | **Nobody.** Every harness merges them by default |
| **Recovery** | when it's cut, is the full text reachable? | OpenCode, Hermes, Gemini CLI, Claude Code. **Not** Codex or OpenClaw |

Seal harness sits in the middle of the pack: it has the *cap* and the *marker*
but not the *spill-with-preview* tier, drops stderr on success, and has no
turn-level aggregate budget.

---

## 1. Hermes (`~/code/hermes-agent`)

### 1.1 exec output — merged at the spawn, head+tail at the tool

- **Merge point**: `tools/environments/local.py:528` and
  `tools/environments/base.py:147` both pass `stderr=subprocess.STDOUT`. SSH
  goes through the same `_popen_bash` helper (`tools/environments/ssh.py:281`).
  **stdout and stderr are one text stream as soon as the child starts** —
  interleaved in kernel write order, with no label. There is no separate
  stderr buffer anywhere in the terminal path.
- **Cap**: `tools/terminal_tool.py:2125-2134`
  ```python
  MAX_OUTPUT_CHARS = get_max_bytes()        # default 50_000 CHARS
  if len(output) > MAX_OUTPUT_CHARS:
      head_chars = int(MAX_OUTPUT_CHARS * 0.4)   # 40% head
      tail_chars = MAX_OUTPUT_CHARS - head_chars # 60% tail
      output = output[:head_chars] + truncated_notice + output[-tail_chars:]
  ```
  Notice: `... [OUTPUT TRUNCATED - {omitted} chars omitted out of {total} total] ...`
  **Head 40 / tail 60** — the only harness that weights the *tail* heavier by
  default. Comment says so: "error messages often appear early", "most
  recent/relevant output".
- **Unit**: characters (`len()`), not bytes.
- **Config**: `tools/tool_output_limits.py` — `tool_output.{max_bytes, max_lines,
  max_line_length}`, defaults 50_000 / 2000 / 2000. The module's docstring says
  it was *"Ported from anomalyco/opencode PR #23770"* — i.e. Hermes copied
  OpenCode's config surface.
- **Post-processing order** (terminal_tool.py:2120-2160): plugin hook
  `transform_terminal_output` (fail-open, first string return wins, sees the
  **full** output before truncation) → truncate → strip ANSI → `redact_sensitive_text`
  → `_interpret_exit_code`.
- **Exit code**: a structured JSON field, not an inline annotation:
  `{"output": ..., "exit_code": N, "error": null, "exit_code_meaning": "..."}`.
  `_interpret_exit_code` special-cases grep=1 / diff=1. **No spill to file
  for terminal output.**

### 1.2 The other two layers — per-result and per-turn spill

Hermes is the only harness with a **three-layer** model
(`tools/tool_result_storage.py`, `tools/budget_config.py`):

1. **Per-tool cap** (the tool truncates itself — terminal_tool above, search_files).
2. **Per-result persistence** (`maybe_persist_tool_result`, called from
   `agent/tool_executor.py:422` and `:845`):
   - threshold `DEFAULT_RESULT_SIZE_CHARS = 100_000` chars, overridable per
     tool via `registry.get_max_result_size`.
   - writes the **full** text into the sandbox at
     `{temp_dir}/hermes-results/{tool_use_id}.txt` — via `env.execute` through
     **stdin**, not a heredoc, because `MAX_ARG_STRLEN` (128 KB) silently
     broke the heredoc version. Good detail: the persistence path exists
     precisely for results larger than argv can carry.
   - replacement is a `<persisted-output>` block: original size in chars and KB/MB,
     the path, *"Use the read_file tool with offset and limit to access specific
     sections"*, then a preview of **1_500 chars** cut at the last newline.
   - **`PINNED_THRESHOLDS = {"read_file": inf}`** — read_file is never persisted,
     to prevent a persist → read → persist loop. That is the single most
     important safety rule in the file and Seal should copy it verbatim.
   - fallback when the sandbox write fails: inline truncation plus
     `[Truncated: tool response was N chars. Full output could not be saved to sandbox.]`
3. **Per-turn aggregate budget** (`enforce_turn_budget`, `tool_executor.py:458`):
   `DEFAULT_TURN_BUDGET_CHARS = 200_000` across all tool results in one turn.
   Sorts candidates **largest first** and persists until under budget.

### 1.3 Large-file read

`tools/file_operations.py` — `MAX_LINES = 2000`, `MAX_LINE_LENGTH = 2000`
(a long line gets `... [truncated]` appended, line 695). `normalize_read_pagination`
clamps `offset` (1-indexed, default 1) and `limit` (default 500). Continuation
hint: *"Use offset={end_line + 1} to continue reading (showing {offset}-{end_line}
of {total_lines} lines)"*. `truncated: bool` is a field on `ReadResult`.

---

## 2. OpenClaw (`~/code/openclaw`)

### 2.1 exec output — buffered separately, aggregated merged, tail-biased

Three constants (`src/agents/bash-tools.exec-runtime.ts:77-88`,
`src/agents/bash-process-registry.ts:7`):

| Constant | Value | Unit | Note |
|---|---|---|---|
| `DEFAULT_MAX_OUTPUT` | **200_000** | chars | env `PI_BASH_MAX_OUTPUT_CHARS`, clamped 1_000..200_000 |
| `DEFAULT_PENDING_MAX_OUTPUT` | 30_000 | chars | env `OPENCLAW_BASH_PENDING_MAX_OUTPUT_CHARS` |
| `DEFAULT_PENDING_OUTPUT_CHARS` | 30_000 | chars | registry fallback |
| `DEFAULT_NOTIFY_TAIL_CHARS` | 400 | chars | exit-notification snippet |

- **Streams are tracked separately, then merged.**
  `appendOutput(session, "stdout" | "stderr", chunk)` keeps
  `pendingStdout`/`pendingStderr` as separate chunk arrays with separate char
  counts, each capped at `min(pendingMaxOutputChars, maxOutputChars)` via
  `capPendingBuffer`. But **both streams also append to one `session.aggregated`
  string**, and the stream tag is dropped there:
  `trimWithCap(session.aggregated + chunk, session.maxOutputChars)` where
  `trimWithCap` is `text.slice(text.length - max)` — **keeps the tail**.
  So the model's view is the last 200 K chars of stdout+stderr interleaved,
  unlabeled. `session.truncated` is set when the aggregation dropped anything.
- **`drainSession` returns `{stdout, stderr}` separately** — used by the
  background `process` tool (`bash-tools.process.ts:338`), which rejoins them
  as `[stdout.trimEnd(), stderr.trimEnd()].filter(Boolean).join("\n")` — merged,
  still unlabeled, stdout first regardless of when stderr was written.
- **`session.tail = tail(session.aggregated, 2000)`** — a 2 000-char tail kept
  for streaming updates and exit notifications.
- **Exit code**: `exitCode !== 0` appends `\n\n(Command exited with code N)` to
  the text for a "completed" outcome. **126/127 are reclassified as
  infrastructure failure** and the tool **rejects** with
  `new Error(outcome.reason)` (bash-tools.exec.ts:565) so the model sees a real
  error, not exit-code text. Timeouts and `no-output-timeout` produce prose
  reasons with a retry hint.
- **No spill-to-file for exec output.** The full text is simply gone past the cap.

### 2.2 Tool-result truncation — a separate, context-aware layer

`src/agents/pi-embedded-runner/tool-result-truncation.ts` — this is the most
interesting truncation code in the ecosystem:

- `MAX_TOOL_RESULT_CONTEXT_SHARE = 0.3`, `HARD_MAX_TOOL_RESULT_CHARS = 400_000`,
  `MIN_KEEP_CHARS = 2_000`. Budget:
  `min(contextWindowTokens * 0.3 * 4, 400_000)` chars.
- **`hasImportantTail(text)`** — sniffs the last 2 000 chars for
  `error|exception|failed|fatal|traceback|panic|stack trace|errno|exit code`,
  a JSON closing `}`, or `total|summary|result|complete|finished|done`.
  If it looks important, the budget splits **head + tail** with
  `tailBudget = min(floor(budget * 0.3), 4_000)` and a
  `⚠️ [... middle content omitted — showing head and tail ...]` marker.
  Otherwise head-only, cut at a newline if one exists past 80 % of budget.
- Both cuts carry `⚠️ [Content truncated — original was too large for the
  model's context window. ... use offset/limit parameters to read smaller chunks.]`
- `truncateOversizedToolResultsInSession` **rewrites the session file**: walks
  the branch, finds oversized `toolResult` entries, branches from before the
  first one and re-appends truncations. A retroactive fix for sessions that
  already blew up.
- `session-tool-result-guard.ts` applies the same function at persistence time
  with a different prefix (`Content truncated during persistence — original
  exceeded size limit`), so history never stores more than the hard cap.

The heuristic is clever but it is *guessing*. It buys tail-preservation for
error logs and pays with a regex that a healthy log ending in "done" will
also trigger.

### 2.3 Large-file read

`src/agents/pi-tools.read.ts`: `DEFAULT_READ_PAGE_MAX_BYTES = 50 * 1024`,
**adaptive** up to `512 * 1024` = 20 % of the model's context window in chars
(`ADAPTIVE_READ_CONTEXT_SHARE = 0.2`, `CHARS_PER_TOKEN_ESTIMATE = 4`), up to
`MAX_ADAPTIVE_READ_PAGES = 8` pages auto-stitched before returning. Continuation
notice matched by regex `\[(Showing lines ... Use offset=\d+ to continue\.)\]`.
Seal's FILE_READ is already in this family; the adaptive-context-size idea is
the one worth stealing.

---

## 3. OpenCode (`~/code/opencode`)

### 3.1 One truncation service for every tool

`packages/opencode/src/tool/truncate.ts` — the cleanest architecture of the
three. Constants: `MAX_LINES = 2000`, `MAX_BYTES = 50 * 1024`. Config:
`tool_output.{max_lines, max_bytes}`.

`Truncate.output(text, {maxLines, maxBytes, direction}, agent)`:
1. Fits (both line count and UTF-8 bytes) → returned unchanged.
2. Otherwise: **write the full text to
   `<Global.Path.data>/tool-output/<ToolID.ascending()>`** (prefix `tool_`,
   7-day retention, `cleanup` hourly, forked background fiber).
3. Return head (or tail, per `direction`, default `"head"`) preview + marker
   `...N bytes truncated...` (or `...N lines truncated...`) + a hint. **The hint
   is agent-aware**: if the agent has a `task` tool it says *"Use the Task tool
   to have explore agent process this file... Do NOT read the full file
   yourself - delegate to save context."*; otherwise *"Use Grep to search the
   full content or Read with offset/limit"*. That is a genuinely good idea —
   the recovery instruction adapts to what the agent can actually do.

`packages/opencode/src/tool/tool.ts:135` — **every** tool's output goes through
`truncate.output` centrally, unless the tool already set `metadata.truncated`
(shell and read opt out because they truncate themselves). So the cap is
enforced at *one* place for all tools, and `metadata` carries
`{truncated, outputPath}` as structured fields.

### 3.2 shell — merge at the stream, rolling tail window, spill while streaming

`packages/opencode/src/tool/shell.ts`:

- **Merge point**: the child's `handle.all` is
  `Stream.merge(stdout, stderr)` (`packages/core/src/cross-spawn-spawner.ts:264`)
  — stdout and stderr are **merged at the stream level**, unlabeled, no
  ordering guarantee.
- **Rolling window**: chunks accumulate in `list` with a running byte count;
  `keep = limits.maxBytes * 2`; once `used > keep` the oldest chunk is shifted
  off (tail-biased) and `cut = true`. So live memory is bounded at 2× the cap.
- **Spill**: the same loop keeps a `full` string; when it passes
  `limits.maxBytes` it calls `trunc.write(full)` once, sets `file`, and from
  then on appends every incoming chunk to a `createWriteStream(next, {flags:"a"})`.
  Truncation happens **while the command is still running** — the file is the
  authority, memory is a window. Hermes and OpenClaw both only see the full text
  after the fact.
- **Final render**: `tail(raw, limits.maxLines, limits.maxBytes)` keeps the
  **last** `maxLines`/`maxBytes` (UTF-8-boundary-safe). If cut:
  `...output truncated...\n\nFull output saved to: {file}\n\n` + the tail.
- Streaming preview to the UI is capped separately at
  `MAX_METADATA_LENGTH = 30_000` chars (last 30 K).
- **Exit code**: a structured field `metadata.exit = code`. The text output
  gets **no** `[exit code: N]` line. Timeouts/aborts add a
  `<shell_metadata>` block.

### 3.3 Large-file read

`packages/opencode/src/tool/read.ts`: `DEFAULT_READ_LIMIT = 2000` lines,
`MAX_LINE_LENGTH = 2000` (suffix `... (line truncated to 2000 chars)`),
`MAX_BYTES = 50 * 1024`. 1-indexed `offset`, lines prefixed `${n}: `. Two
distinct footers: `(Output capped at 50 KB. Showing lines X-Y. Use offset=N to
continue.)` when the byte cap hit, `(Showing lines X-Y of N. Use offset=N to
continue.)` when it's line count. `offset` past EOF is an explicit Error.
Note the prompt also tells the model *"Avoid tiny repeated slices (30 line
chunks)"* — an anti-pattern guard in the tool description.

---

## 4. Claude Code (docs, verified via the settings/tools references)

The most **layered** design, and the only one where failure vs success changes
the shape of the answer.

- Bash streams to a working file while it runs; **output past 5 GB kills the
  command**; the file on disk is cut at **64 MiB**.
- On completion it reads back a **read-back window**: `BASH_MAX_OUTPUT_LENGTH`
  (default 30 000, max 150 000 chars).
- **Success**: inline up to ~**30 000 chars** (`bashOutputMaxChars`, clamp
  4 000–128 000, unset by default). Past that → the saved path + a preview of
  up to **2 000 chars**. The model reads or greps the file.
- **Failure**: inline up to ~**10 000 chars**, then a **head-and-tail excerpt
  of that size, with no file path**. A failing command does *not* get a spill
  file — a deliberate asymmetry, and the one I'd argue with.
- Exit code 1 is treated as **valid** for `grep/rg/egrep/fgrep/find/diff/test/[`
  and `git diff`/`git grep`; every other command's exit 1 is a failure. (This
  is the same problem Hermes solves with `_interpret_exit_code` and OpenClaw
  with its 126/127 special case — three harnesses, three ad-hoc allowlists.)
- Per-tool-class caps: Grep 20 000 chars, WebFetch 50 000 chars, MCP results
  25 000 tokens with `MAX_MCP_OUTPUT_TOKENS` (warning above 10 000),
  per-tool `anthropic/maxResultSizeChars` up to 500 000 chars.
- `TaskOutput` / `taskOutputMaxChars` were **removed** in v2.1.277 — background
  task output is now just a file the model `Read`s. Simplification by deletion.

## 5. Codex (docs + issues)

- **Token budget, per model, from the catalog**: `tool_output_token_limit`
  (every bundled model ships `{"mode":"tokens","limit":10000}`). Token estimate
  is `bytes / 4`.
- **Three independent 10 000-token budgets** stack on a shell command
  (per-call `max_output_tokens` in `exec_command`, code-mode cell budget, and
  the model's truncation policy) — raising the documented knob alone changes
  nothing. That is a bug report worth reading
  (`openai/codex#64408`) as a warning about config that looks reachable and
  isn't.
- **Shape: head+tail, middle removed**, marker `…N tokens truncated…`,
  prefixed `Warning: truncated output (original token count: N)` and
  `Total output lines: L`.
- History gets its own cut at `policy × 1.2` (serialization allowance).
- **No spill-to-file** — open feature requests `#14206` and `#49907` ask for
  exactly what OpenCode already does. The critique in #14206 is the best
  argument against head+tail: *"preserves neither exactness nor recoverability"*,
  and a middle-elided JSON array still parses, so it reads as authoritative.

## 6. Others, briefly

| Harness | Cap | Unit | Shape | Recovery |
|---|---|---|---|---|
| Gemini CLI | 40 000 (`tools.truncateToolOutputThreshold`; 0 disables) | chars | shortened text | **temp file path returned**. Also a distillation path: 10 000 tokens, summarize above 20 000 |
| OpenHands SDK | 30 000 (`max_message_chars`, `MAX_CMD_OUTPUT_SIZE`) | chars | head+tail + `<response clipped>` note | note names the file + approx line |
| smolagents | 20 000 (`MAX_LENGTH_TRUNCATE_CONTENT`) | chars | head+tail + inline notice | none |
| OpenAI Agents SDK (sandbox) | `None` default | tokens | caller's choice | — |
| LangGraph ToolNode | none | — | — | — |

---

## 7. What the cross-section says

**7.1 Cap unit is arbitrary and inconsistent.** Hermes/OpenClaw/OpenCode/
Claude Code/Gemini all count **characters**; Codex counts **tokens**
(bytes/4); Seal counts **bytes**. Bytes is the only unit that maps to what
actually goes over the wire, and it is also the only unit where a multi-byte
character can be split — Seal already handles that (`decodeUtf8With
lenientDecode`). Keep bytes; make the unit explicit in the marker.

**7.2 Merging stdout and stderr is universal and is a real loss.** Hermes merges
at the spawn (`stderr=STDOUT`), OpenCode merges at the stream
(`Stream.merge(stdout, stderr)`), OpenClaw merges into `aggregated` while
buffering separately, Claude Code and Codex merge (shell semantics). Nobody
labels them. The cost: you cannot tell a warning printed on stderr from part of
stdout, and interleaving order is the kernel's, not the program's. Seal is the
**only** one of the six that keeps them as separate `Text` values into the
renderer (`formatExitResult` puts stdout then stderr then `[exit code: N]`).
That is a real differentiator — and it should be protected, not merged away.
Seal's bug is elsewhere: on success stderr is discarded
(`Local.hs:135: Right (ExitSuccess, out, _) -> pure (Right out)`).

**7.3 Tail-preservation matters more than head-preservation, and everyone
knows it.** Hermes weights 40/60 toward the tail. OpenClaw has
`hasImportantTail` and a tail budget. OpenCode's shell keeps the *last* N lines
and its rolling window evicts from the front. Claude Code's failure path is a
head-and-tail excerpt. Seal is **head-only** with a marker telling the model to
go read a file — which is fine *if the file exists*, and Seal is the one
harness where it does not (nothing is spilled; the pointer is a suggestion to
re-run with a redirect).

**7.4 The spill-with-preview tier is what separates the good from the adequate.**
OpenCode (auto, `tool-output/`, 7-day TTL), Hermes (`/tmp/hermes-results/`,
per-turn aggregate budget), Gemini CLI (temp file), Claude Code (session
`tool-results/`, 64 MiB) all hand back a *path*. Codex and OpenClaw do not, and
both have open issues asking for it. The preview size converges on ~1.5–2 KB
(Hermes 1 500 chars, Claude Code 2 000 chars). The hint text converges on
"read with offset/limit, or grep".

**7.5 Aggregate budgets are rare and clearly correct.** Only Hermes enforces a
per-turn total (200 000 chars). Everyone else caps *per result* and leaves the
turn to grow — Claude Code's own docs say so: *"It's per command, not a total.
Ten commands can still put 300k characters in the context."* Seal has no
aggregate budget at all: `ContextTruncation.truncateMessages` relieves pressure
by dropping **whole messages** (keep 20 most recent, min 2), which throws away
an entire tool result to save the window rather than trimming the one that
caused it.

**7.6 The read_file-never-persists rule is load-bearing.** Hermes pins
`read_file` to `inf`. Without it, a persisted result's preview tells the model
to `read_file` the spill file, and if *that* read is itself persisted you get an
infinite ladder. Seal's shape makes this sharper, because Seal's spill file is
in the workdir and readable by the same `FILE_READ` that would trigger it.

**7.7 Exit-code semantics are ad-hoc everywhere.** Hermes `_interpret_exit_code`
(grep=1, diff=1), OpenClaw 126/127 → real error, Claude Code an allowlist of
nine commands whose exit 1 is "valid". There is no standard. Seal currently
treats every non-zero the same (`formatExitResult` + `is_error = False`,
frontend reads the annotation) — simple, and arguably better than an allowlist.

---

## 8. Where Seal Harness stands today

| Item | Seal | File |
|---|---|---|
| exec cap | 50 000 **bytes per stream** | `Seal/Tools/Exec/Proc.hs:206` `readBounded` |
| call sites | `readBoundedMaybe mOut 50_000` / `mErr 50_000` | `Local.hs:128-129`, `UntrustedIO.hs:708-709,748-749`, `Remote.hs:278,336,399` |
| effective per-result max | **100 000** (stdout + stderr each capped) | — |
| shape | **head-only** | `Proc.hs:216` |
| marker | `[output truncated at N bytes — redirect to a file and FILE_READ with pagination for full output]` | `Proc.hs:217` |
| SIGPIPE | truncation closes the handle so the child dies | `Proc.hs:213` |
| merge | separate `Text`s; merged only on failure | `Types.hs:369` `formatExitResult` |
| **stderr on success** | **dropped silently** | `Local.hs:135` |
| exit code | appended `[exit code: N]`, `is_error = False` | `Types.hs:369` |
| config | `ttcMaxOutputBytes` (50 000) exists in `Tools/Timeout.hs:51,64` and `Config/File.hs:508` — **but every exec call site hardcodes `50_000`**. The knob is unwired | — |
| spill | none. `capture_output` (merged 65c0740c) is **opt-in and caller-chosen** | `Exec/Capture.hs`, design `2026-12-14-bin-exec-output-capture-design.md` |
| FILE_READ | 100 000-char ceiling → reject if not paginating; 500-line default window (floor 500 / ceiling 2000); 128 KiB scan cap | `Text/LineFile.hs`, `ISA/Ops/File.hs` |
| FILE_READ footer | guard-ordered: empty / past-EOF / truncated / more-remains / final, with `read with offset=N` | `LineFile.hs:250-282` |
| turn budget | **none** | — |
| context relief | drop oldest whole messages (keep 20, min 2) | `Agent/ContextTruncation.hs` |
| UI preview | 256 KiB slices by byte offset, `truncated` flag | `Gateway/ToolResultPreview.hs` |

---

## 9. Gaps, ranked

1. **`ttcMaxOutputBytes` is dead config.** `Config/File.hs:508` parses it;
   nothing reads it. Every call site has a literal `50_000`. An operator sets it
   and nothing changes — the exact trap Codex's issue #64408 documents. Fix is
   small: thread the resolved value into the exec capability.
2. **stderr is dropped on a successful exit.** `Local.hs:135`
   (`Right (ExitSuccess, out, _) -> pure (Right out)`), and the same shape in
   `RunLocalFixedArgvEnv`'s non-capturing branch. `gcc` warnings, `git` hints,
   `curl` progress all vanish. Every other harness merges precisely so this
   cannot happen. Seal keeps the streams separate — it should *render* stderr
   when non-empty rather than discard it.
3. **No spill-with-preview tier.** The truncation marker tells the model to
   "redirect to a file and FILE_READ with pagination" — advice, not a
   capability. OpenCode and Hermes both make this automatic. 50 000 bytes is
   small enough that a normal build log hits it, so this gap fires often.
4. **Head-only truncation.** For a failing build or test run the interesting
   line is the last one. The marker says so implicitly (it names what's
   missing) but the model cannot see it. Hermes 40/60, OpenClaw's tail
   heuristic, OpenCode's tail-first window, Claude Code's head+tail failure
   excerpt — all four chose tail preservation.
5. **No turn-level aggregate budget.** Ten 50 KB results = 500 KB in context
   with one turn's relief: dropping a whole message.
6. **`capture_output` is opt-in**, so it does not solve the default case. It is
   the right *primitive* (exclusive create, `0600`, workdir-relative paths,
   `[stdout → tmp/out-<tok>.log, N bytes]` slots) and the auto-spill layer
   should be built on top of it, not in parallel.

## 10. What to copy, concretely

| From | Idea | Why |
|---|---|---|
| OpenCode `truncate.ts` | One truncation service every tool passes through; tools that truncate themselves set `metadata.truncated` to opt out | one place to hold the cap, one place to change it |
| OpenCode `truncate.ts` | Write the full text to a managed dir with a TTL and prefix, return preview + `outputPath` as **structured metadata** | the model gets a real handle, and the harness knows which results are recoverable |
| OpenCode `truncate.ts` | Hint text adapts to whether the agent can delegate | cheap, and it is the difference between a good and a great hint |
| Hermes `budget_config.py` | `PINNED_THRESHOLDS = {read_file: inf}` | prevents the persist → read → persist ladder |
| Hermes `tool_result_storage.py` | Per-turn aggregate budget, largest-first eviction | the only defence against ten medium results |
| Hermes `tool_result_storage.py` | Persist through **stdin**, not argv/heredoc | 128 KB argv cap silently breaks the large case |
| Hermes `terminal_tool.py` | head 40 / tail 60 | the default that matches where errors live |
| OpenClaw `pi-tools.read.ts` | Adaptive read window = 20 % of the model's context window | Seal's window is a fixed 500 lines regardless of model |
| OpenClaw `tool-result-truncation.ts` | Retroactive session rewrite | repairs sessions that already blew up |
| Claude Code docs | Success spills to a file; **failure gets a head+tail excerpt** | a failure's diagnostic is in its tail — Seal currently gives neither |
| Claude Code v2.1.277 | Deleting `TaskOutput` in favour of "it's just a file the model reads" | when a spill tier exists, the special case can go |

**What not to copy**: Codex's head+tail-with-no-spill (the shape survives, the
values don't, and nothing is recoverable); Claude Code's "no file path on
failure" asymmetry; OpenClaw's `hasImportantTail` regex (a guess where a
guarantee is available).

## 11. Open questions for the design

1. Does the auto-spill go through `capture_output`'s machinery (`tmp/out-<tok>.log`,
   `O_EXCL|O_NOFOLLOW`, `0600`) or a separate managed dir like OpenCode's
   `tool-output/`? The `tmp/` route reuses `Capture.hs` and its tested path
   handling; a managed dir needs its own TTL and confinement story.
2. What is `read_file` in Seal? `FILE_READ`'s 100 000-char ceiling rejects
   before truncating, so it cannot be persisted into a loop — but the *preview*
   is what the model is told to read. If the spill file is large, `FILE_READ`
   will hit its own ceiling and refuse. Verify the loop is impossible.
3. Per-turn budget: `ContextTruncation.truncateMessages` already runs before
   each completion request. Does the aggregate budget belong there (as a
   *trim-the-result* pass before *drop-the-message*), or at the turn engine
   where results are appended?
4. Byte or char for the new cap? Everything else in Seal counts bytes; the
   marker should say which.
5. Does stderr-on-success get a label (`[stderr]`) or go inline after stdout as
   `formatExitResult` already does? Labelling is cheap and Seal is the only
   harness positioned to do it.
