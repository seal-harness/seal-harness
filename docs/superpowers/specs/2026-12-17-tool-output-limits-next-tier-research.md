# Feature Research: large-input handling in the next tier of harnesses

**Date**: 2026-12-17
**Seals**: the ten most-popular open-source harnesses outside the first tier,
plus the OpenHands Python agent SDK.
**Method**: direct source reading of shallow clones taken 2026-12-16/17 (one
sub-agent per repo, every claim carries a `file:line` in the raw reports).
**Companion**: `2026-12-16-tool-output-limits-research.md` (Hermes, OpenClaw,
OpenCode at source level; Claude Code, Codex, Gemini CLI from docs).

| # | Harness | Stars (Dec 2026) | Language | Clone |
|---|---|---|---|---|
| 1 | Codex CLI | 139K | Rust (+TS SDK) | `openai/codex` |
| 2 | Gemini CLI | 110K | TypeScript | `google-gemini/gemini-cli` |
| 3 | OpenHands (+ agent SDK) | 96K | TS canvas / Python core | `OpenHands/OpenHands`, `OpenHands/software-agent-sdk` |
| 4 | Cline | 72K | TypeScript | `cline/cline` |
| 5 | Goose | 58K | Rust | `aaif-goose/goose` |
| 6 | Aider | 50K | Python | `Aider-AI/aider` (frozen 2026-05-22) |
| 7 | Qwen Code | 31K | TypeScript (gemini-cli fork) | `QwenLM/qwen-code` |
| 8 | Crush | 30K | Go | `charmbracelet/crush` |
| 9 | Pi | 127K | TypeScript | `earendil-works/pi` |
| 10 | DeepSeek Harness (`dsh`) | ~296K | TypeScript | `deepseek-ai/deepseek-harness` |

This is a much larger and more varied sample than the first tier was. Three of
them (Codex, Gemini, OpenHands) were previously only read from docs — the doc
notes held up, with two corrections recorded in §9.

---

## 0. TL;DR

| Axis | What the tier says |
|---|---|
| **Cap** | Values cluster at 30–50 K chars/bytes and 10 K tokens. Units are a mess: chars (Gemini, Cline, Qwen, OpenHands), bytes (Crush, dsh, Pi, Goose, Codex's capture), tokens (Codex's model policy), **display cells** (Crush's 30 000), lines. |
| **Shape** | **Head+tail with a middle marker is now the consensus** (8 of 9 that cap). Only dsh's subprocess capture and Pi's bash retention are tail-only. Every one of them states *how much* is missing, in bytes/chars/tokens — not just "truncated". |
| **Label** | **Correction to the first-tier finding**: streams are no longer universally merged-and-unlabelled. Cline labels `[stderr]`, dsh renders `[stderr]`, Goose keeps `stdout`/`stderr` as structured fields, OpenHands keeps them as separate events. Crush captures separately per stream and budgets each independently. |
| **Recovery** | Spill-to-file is table stakes at this tier: 7 of 10 do it (Gemini, Qwen, Cline, Crush, Goose, Pi, dsh, OpenHands). Codex and Aider do not. The spill path is handed to the model in **text and structured metadata** by Gemini, Pi, Cline, dsh. |
| **Aggregate budget** | Still almost nobody: only **Qwen** (200 000-char batch budget, tightened under context pressure) and **Cline** (6 MB byte budget, deliberately loose). Seven of ten have none. |
| **File read** | 2000 lines is the modal default (Gemini, Cline, Pi, dsh, Goose, Codex's read budget). Nobody adapts the read window to the model's context size. Gemini's *shell* cap does adapt (`min(4 × remaining_tokens, threshold)`). |

---

## 1. Codex CLI (`~/code/codex`, Rust)

- **Cap**: model-side policy only, in **tokens**: every bundled model ships
  `"truncation_policy": {"mode":"tokens","limit":10000}`; tokens→bytes is
  `n*4`. Per-call `max_output_tokens` (default 10 000) is *min'd* with the
  policy, so a raised knob is defeated twice over. Underneath sits a silent
  **1 MiB byte capture cap** (`EXEC_OUTPUT_MAX_BYTES`) and a 1 MiB
  `HeadTailBuffer` for unified exec that emits `... N bytes omitted ...`.
- **Shape**: head+tail, `budget/2` each side. Marker
  `…{n} tokens truncated…`, plus header
  `Warning: truncated output (original token count: N)\nTotal output lines: L`.
- **Spill**: **none for shell**. The only spill in the tree is hook output
  (`<temp>/hook_outputs/<thread>/<uuid>.txt`, 2 500-token budget). No TTL.
- **Aggregate**: none.
- **File read**: *there is no read tool in core* — the shell is the read path.
  The memories extension has a `read` at 20 000 tokens, no continuation hint.
- **Pressure**: summarizing compaction (`compact.rs`) at **90 % of the window**,
  hard window 95 %; whole-item drops only on an overflow *during* compaction.
- **Ideas worth taking**: (a) truncation applied **twice with different
  budgets** — at tool return and again at history record with a ×1.2
  serialization allowance, so replayed history can never re-truncate;
  (b) model-callable `get_context_remaining` / `new_context` tools.

## 2. Gemini CLI (`~/code/gemini-cli`, TypeScript)

- **Cap**: `DEFAULT_TRUNCATE_TOOL_OUTPUT_THRESHOLD = 40_000` **chars**, and it
  **self-shrinks**: `Math.min(4 * (tokenLimit - lastPromptTokens), threshold)`
  (`config.ts:3898-3905`). A hard 64 KB byte ceiling re-cuts to head-only with a
  *second* marker. Separate 16 MB ring buffer at the pipe, tail-only, warning
  `[GEMINI_CLI_WARNING: Output truncated...]`.
- **Shape**: **head 20 % / tail 80 %**, `... [N characters omitted] ...`.
- **Spill**: yes, always — `<projectTempDir>/tool-outputs/session-<sid>/<tool>_<callid>.txt`;
  path in the marker text **and** as `outputFile` structured metadata; the
  project temp dir is allowlisted for `read`, so the model can page it. No TTL;
  swept only on session delete.
- **Aggregate**: none.
- **File read**: 2000 lines (`DEFAULT_MAX_LINES_TEXT_FILE`), 2000 chars/line,
  `start_line`/`end_line`. Continuation block names the next line verbatim.
- **Pressure**: the richest of the tier —
  `ToolOutputMaskingService` (protect newest **50 000** tool tokens, fire only
  once ≥**30 000** prunable have accumulated, spill + 250/250-char preview) →
  `collapseOlderFunctionResponses` (protect 3 turns, 2048 B collapse, retrieval
  tools exempt to 64 KB) → LLM summarization at 0.5 of the window.
- **Ideas worth taking**: the **self-shrinking cap** (`min(remaining-context,
  threshold)`) is the single best idea in this tier — the cap moves with the
  window instead of being a constant that only makes sense on a 200 K model.
  Also the protect/fire pair, and the retrieval-tool exemption.

## 3. OpenHands (`software-agent-sdk`, Python — the policy lives here)

- **Cap**: `MAX_CMD_OUTPUT_SIZE = 30_000` chars (`terminal/constants.py:17`,
  "matches the default `max_message_chars` in LLM class",
  `llm.py:457`: `default=30_000, ge=1`, *"approx max chars in each event/content
  sent to the LLM"*). Per-event, not per-turn.
- **Shape**: middle-elided with a real **head/tail split computed against the
  notice length** — `maybe_truncate()` (`sdk/utils/truncate.py`) reserves the
  notice, splits the rest `ceil` to head, and keeps the tail.
- **Spill**: yes, when `save_dir` is set — `<save_dir>/<tool_prefix>_output_<sha256[:8]>.txt`
  (dedup by content hash), and the notice names **the file and the line number
  where the gap starts**: `...The complete output has been saved to {file_path} -
  you can use other tools to view the full content (truncated part starts around
  line {line_num}).`
- **Aggregate**: none.
- **File read**: `file_editor` with `view_range: [start, end]`, and a
  **16 000-char** `MAX_RESPONSE_LEN_CHAR` with a tool-specific notice —
  the text-file variant explicitly says *"retry this tool after you have
  searched inside the file with `grep -n`"*.
- **Pressure**: `LLMSummarizingCondenser`, `max_size` **240 events** (not
  tokens), `keep_first` 2, optional `max_tokens`, and on summarization failure
  a **hard context reset** that retries 5× while **scaling the event text down
  by 0.8** each time.
- **Ideas worth taking**: the line-number-in-the-notice detail, the tool-specific
  notices (text vs binary vs directory each get their own hint), and the
  hard-reset-with-scaling failure path. `maybe_truncate` is the closest existing
  implementation to what Seal's design calls a "reference + transform".

## 4. Cline (`~/code/cline`, TypeScript)

- **Cap**: `MAX_COMMAND_OUTPUT_CHARS = 48_000`, explicitly documented as
  **characters (UTF-16 units)**; rolling head/tail collector bounds memory.
  Marker: `[... output truncated: N chars total. Refine the command (grep,
  head, tail) to view the elided middle ...]`.
- **Streams**: separate collectors, joined as `out.text +
  (err.text ? "\n[stderr]\n" + err.text : "")` — **labelled**.
- **Spill**: two mechanisms. (a) detached commands → real tmp log, 10 MB cap,
  24 h retention, path printed in-band; (b) a tool-result **cache URI**
  `cline://cache/<sessionId>/<uuid>.result.txt`, in memory, 16 MB LRU, dropped
  after 5 iterations, readable only through `read_files` with a line range.
  A miss returns an explicit *"DO NOT repeat side-effecting actions to recover
  output"*.
- **Aggregate**: **yes** — `DEFAULT_MAX_TOTAL_TEXT_BYTES = 6_000_000`, measured
  in **UTF-8 bytes**, waterfalled behind per-block caps (8 000 token result /
  50 000 file content / 200 000 assistant). The comment states the rationale:
  rewriting history invalidates provider prefix caches, so the aggregate budget
  must stay a rare overflow valve. A separate
  `MIN_OUTDATED_REWRITE_BYTES = 65_536` batches stale-read rewrites for the same
  reason.
- **File read**: `MAX_READ_LINES = 2000`, `MAX_LINE_CHARS = 2000`, window
  48 000 chars, `start_line`/`end_line`.
- **Ideas worth taking**: the in-memory `cline://` cache URI + line-ranged read
  (no disk, no leak, real TTL); the cache-preserving aggregate philosophy.

## 5. Crush (`~/code/crush`, Go)

- **Cap**: two layers. A **1 MiB/stream** capture buffer (head half in a slice,
  tail half in a ring; marker `\n\n... [N bytes truncated] ...\n\n`), then the
  tool-facing cap `MaxOutputLength = 30000` measured in **display cells**
  (`stringWidth`, ANSI-aware) — the only harness in the tier whose unit is
  screen width. Marker: `... [N lines truncated, full output: <path>] ...`.
- **Streams**: separate buffers, each budgeted independently, merged at render.
- **Spill**: project data dir → `shell-output/output-*.log`, **7-day** TTL,
  256 MiB directory cap with pruning; inside the data dir specifically so the
  `view` tool can read it without an out-of-workdir prompt.
- **Aggregate**: none. A generic `cappedTool` backstop keeps the first 256 KiB
  **head-only** of any oversized tool result.
- **File read**: `MaxViewSize = 200 KiB`, `DefaultReadLimit = 200` lines,
  `MaxLineLength = 2000`, 0-based `offset`/`limit`; over-budget is an **error**
  ("Content section is too large"), not a silent trim.
- **Pressure**: a genuine **prune → checkpoint** split.
  `compaction.Prune` is view-only, starts at 0.6 of the window, protects 40 000
  tokens / 2 turns, and reclaims in ≥20 000-token batches **so the prompt-cache
  prefix stays intact**; the replacement is a one-line skeleton
  `[tool output pruned: <tool>; ~N tokens, M lines; full output: <path>]`, and
  `spillPointerPattern` keeps the path alive through pruning. Summarization
  (checkpoint) is the expensive fallback, plus a one-shot overflow retry.
- **Ideas worth taking**: prune-vs-compact separation, window-relative
  thresholds everywhere, **spill pointers that survive pruning**, cache-stable
  batching, ANSI/rune-safe cutting.

## 6. Pi (`~/code/pi`, TypeScript)

- **Cap**: `DEFAULT_MAX_LINES = 2000`, `DEFAULT_MAX_BYTES = 50 K`, whichever
  hits first, never a partial line, applied **centrally in the harness** rather
  than in each tool. Per-tool override `outputLimits: {maxBytes, maxLines,
  retain: "head"|"tail"}` — **bash opts into `retain: "tail"`**, everything else
  is head-only.
- **Marker**: out-of-band, in a `<harness>` diagnostics block, and it carries
  **exact counts both ways**: `Output truncated to its end: N lines, M bytes
  dropped`.
- **Spill**: opens as soon as the threshold is crossed, so an abort or timeout
  still leaves a complete file at `<tmpdir>/pi-output-<uuid>.log` (0o600, `wx`).
  Path given twice — in the diagnostics block and as `fullOutputPath` metadata.
  **No TTL, no sweep.**
- **Aggregate**: none.
- **File read**: 2000 lines / 50 KB, 1-based `offset`; a single oversized line
  is cut on a char boundary with a **working escape hatch**:
  `Line N is 62KB, exceeds the 50KB limit; showing its first 50KB. Use bash:
  sed -n 'Np' path | tail -c +50001`.
- **Pressure**: compaction only — `reserveTokens 16384`, `keepRecentTokens
  20000`, `backgroundTokens 32768`, blocking vs background tiers, overflow is
  **never retried directly** ("only a compaction can make the next request fit").
- **Ideas worth taking**: the diagnostics-with-counts block, spill-on-threshold
  (so failures keep their output), `outputWindow` for remote environments (the
  far end omits what the caller would discard anyway), and the exact `sed`/`tail`
  recovery command.

## 7. DeepSeek Harness (`dsh`, TypeScript)

- **Cap**: 64 000 **bytes per stream** tail-only capture (`bash-local`), but the
  *real* model-facing cap is a generic `spill-policy`:
  `maxInlineTokens: 12500` (estimated tokens), head+tail with a `\n\n[...]\n\n`
  gap, `read` exempt. Persistent-shell variant is chars (16 000) — an internal
  inconsistency.
- **Spill**: yes — `spill-local` writes `<root>/session-<sha256(sid)[:12]>/<rand6>-<name>`
  under a 0o700 dir, `wx`+0600, **30-day** cleanup sweep (`cleanupPeriodDays`).
  Subprocess logs are separate and have **no TTL**. Notice:
  `(Omitted N bytes. Full formatted result stored at: <path>. Use read with
  offset/limit, or grep this path to search within it.)` — and it says in its
  own limitations that the notice is *a text convention, not authentication*.
- **Aggregate**: none.
- **File read**: 2000 lines / 50 KB / 2000 chars per line, configurable
  (`readLimit`, `readMaxBytes`, `readMaxLineLength`); markers
  `(Output capped. Showing lines A-B. Use offset=B+1 to continue.)`.
- **Pressure**: three stages — `compaction-tool-result-pruner` (8 192 chars:
  4 096 head / 1 024 tail, `[... tool result middle pruned ...]`) → `compaction-basic`
  (0.8 threshold, 65 536 headroom, 0.16 retain) → image offload.
- **Ideas worth taking**: the documented stage separation *with each stage's
  failure mode written down*, `wx`+0600+random names to defeat symlink planting,
  surrogate-pair-safe slicing, and a cleanup that refuses roots it doesn't own.

## 8. Goose (`~/code/goose`, Rust)

- **Cap**: 10 MB capture buffer (`GOOSE_SHELL_CAPTURE_LIMIT_BYTES`), **2000 lines
  / 50 000 bytes** model-visible, of which the model sees a **tail-only** preview
  (last 50 lines / 10 000 bytes). Live streaming capped separately at 256 KB.
  Marker: `[Output exceeded 2000 line limit (N lines total). Full output saved
  to <path>. Read it with shell commands like head, tail, or sed -n '100,200p'
  up to 2000 lines at a time.]` — the hint names the actual pager.
- **Spill**: `<private tmpdir>/output-{slot}` with `OUTPUT_SLOTS = 8`
  **round-robin overwrite** — the path handed to the model in message #3 can
  point at message #11's output. Plus a universal 200 000-**char** spill
  (`GOOSE_MAX_TOOL_RESPONSE_SIZE`) that `file.keep()`s a temp file forever.
- **Aggregate**: none.
- **File read**: **no read tool exists** — `cat` through the shell is the read
  path, so every read costs a 2000-line/50 KB shell cap with no pagination.
- **Pressure**: compaction at 0.8 / `DEFAULT_AUTO_COMPACT_TOKEN_LIMIT = 225_000`,
  in-band and standalone modes, 2 retries on context errors; tool-pair
  summarization is opt-in and off by default.
- **Worth taking**: the *honest* degradation notice — when the capture limit is
  hit the notice says the middle is dropped **and unrecoverable** (there is a
  test asserting the notice never promises the beginning). Also the byte-budgeted
  head+tail capture buffer with per-record overhead accounting.
- **Worth avoiding**: the 8-slot round-robin, the leaky 200 K spill, no read tool.

## 9. Aider (`~/code/aider`, Python — frozen 2026-05-22)

The outlier, and it is the shape rather than the constants: **Aider never gives
the model a shell tool.** `/run` and `/test` are user-invoked.

- **Cap**: **none.** `run_cmd_subprocess` returns the whole stream.
  `/run` asks the human `"Add 8.3k tokens of command output to the chat?"`.
- **Spill**: none.
- **Aggregate**: soft only — `check_tokens` asks `"Try to proceed anyway?"`.
  Three independent budgets (`map_tokens = max_in / 8`, history
  `min(max_in/16, 8192)`, chat files) never summed.
- **File read**: whole file, uncapped, no ranges.
- **Pressure**: background summarizer (`history.py`), keep a tail under
  `max_tokens // 2`, recurse to depth 3; files are never auto-dropped.
- **Worth taking**: the **repo map** — a ranked, budget-spent artifact, binary
  searched until the rendered tree lands within 15 % of the token target.
  That is a better answer to "large input" than any truncation constant.
- **Worth avoiding**: everything about its shell-output path.

---

## 10. Cross-section: what changed since the first tier

**10.1 Head+tail is now the consensus.** In the first tier the split was
head-only (OpenClaw, Seal), tail-only (OpenCode's shell), or 40/60 (Hermes).
This tier converged: Gemini 20/80, Qwen 20/80, Cline half/half, Crush
half/half, Pi tail for bash, OpenHands ceil-to-head, dsh head+tail. **Seal's
head-only cap is now an outlier against 8 harnesses.**

**10.2 The count of what's missing is universal.** Every harness in this tier
that truncates states the quantity (`…N tokens truncated…`, `[N characters
omitted]`, `N lines, M bytes dropped`, `Omitted N bytes`). Seal's marker says
only *where* it truncated. The count is free and it is what lets the model
decide whether to spend a turn recovering.

**10.3 Nobody in this tier reads the whole window into every call.** Every one
of them has a 30–50 KB per-result cap *and* a compaction path, and most have a
middle layer (Gemini masking, Crush prune, dsh pruner, Clipper projection). The
"aggregate budget" gap is real but the *layering* is the more important
structure: per-result cap → cheap trim of old results → summarization.

**10.4 The recovery hint has become an actual instruction.** Gemini: *"Page in
with read_file using the absolute file_path above, offset and limit."* Goose:
*"Read it with head, tail, or sed -n '100,200p'."* Pi: *"Use bash: sed -n
'Np' path | tail -c +50001."* Cline: *"Only read_files can access this cache
URI."* Seal's current marker tells the model to re-run the command with a
redirect — advice, not a handle.

**10.5 Streams are being separated again.** Four of ten (Cline, dsh, Goose,
OpenHands) keep stdout and stderr distinguishable to the model, and Crush
budgets them separately even while merging. The first-tier finding that
"nobody labels them" no longer holds. Seal's separate-stream design is
**aligned with the tier, not exceptional** — but it has to actually render
stderr, which today it does not on success.

**10.6 Cache-awareness is now an explicit design constraint.** Crush batches
prunes to keep the prefix stable; Cline keeps its aggregate budget deliberately
loose (6 MB) *because* rewriting history invalidates the provider cache and
gates rewrites at 65 536 bytes; Gemini's masking keeps a low watermark. This
tier treats "don't thrash the prompt cache" as a first-class cost.

**10.7 Spill hygiene is the most common bug.** Four of the ten spill with **no
TTL** (Gemini, Pi, Goose, dsh subprocess). One overwrites its own spill files
(Goose, 8 slots). One saves before checking whether the notice fits (dsh).
Only Crush (7 d + 256 MiB cap) and Qwen (24 h + 500 MB/session) have a complete
budget story.

---

## 11. Ranked: what Seal should take

| Rank | From | Idea | Why |
|---|---|---|---|
| 1 | Gemini | `cap = min(4 × remaining_tokens, threshold)` | the cap moves with the window; a constant 50 000 bytes is wrong on a 1 M model and wrong on an 8 K one |
| 2 | OpenHands | notice names the file **and the line where the gap starts** | turns a file path into a resumable cursor |
| 3 | Gemini + Qwen + Cline + dsh | spill path in **structured metadata** alongside the text | the harness knows which results are recoverable; a text-only convention can be forged and cannot be enumerated |
| 4 | Cline + Qwen | a real **aggregate budget** (Qwen 200 K chars, tightened under pressure; Cline 6 MB bytes, loose by design) | ten 50 KB results is 500 KB in one turn; Seal has nothing here |
| 5 | Crush | prune-vs-compact split, prune is view-only and cache-stable | cheap to run on every turn; summarization only when it fails |
| 6 | Gemini | protect/fire pair (50 K protected, ≥30 K prunable) | avoids re-trimming on every single request |
| 7 | Hermes (tier 1) + Pi | `read_file` never persists — pinned `inf` | Seal sits closer to the ladder: its spill file is read by `FILE_READ` |
| 8 | Crush | spill pointers survive pruning | the path must outlive the message it arrived in |
| 9 | Codex | history-side re-budget at ×1.2 | replayed history can never re-truncate a payload that was already truncated |
| 10 | OpenHands | hard-context-reset with text scaling 0.8 on summarizer failure | the failure path nobody else has |
| 11 | Pi | spill opens before the cap is crossed | aborted/timed-out commands still leave their output |
| 12 | Goose | the notice tells the truth when bytes are *unrecoverable* | most harnesses lie here |

**What not to copy**: Goose's 8-slot round-robin, no-TTL spills, Codex's
head+tail-with-no-recovery (#14206's critique is confirmed by its source),
Cline's duplicated cap layers (48 K executor, 8 K per-result, 50 K read, 6 MB
aggregate), Gemini's double truncation with two different markers, Crush's
head-only 256 KiB generic backstop, and Aider's nothing-at-all.

---

## 12. Corrections to the 2026-12-16 doc

1. **Gemini CLI's shape is not "shortened text"** — it is head 20 % / tail
   80 % with `[N characters omitted]`, and it *does* spill to a temp file that
   `read_file` is allowlisted to reach. The doc's §6 row understates both.
2. **Codex's "three stacked 10 K budgets" is stronger than stated** — the
   budgets are `min`'d, and above them sit two independent 1 MiB byte caps (one
   silent). Raising `tool_output_token_limit` alone changes nothing.
3. **"Nobody labels stdout/stderr" is no longer true** — see §10.5.
4. **Hermes' per-turn aggregate is no longer unique** — Qwen and Cline have one.
