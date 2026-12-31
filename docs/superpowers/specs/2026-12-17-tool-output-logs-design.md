# Tool output logs — Design

**Status**: revision 1, for the design review gate.
**Requirements**: `docs/superpowers/requirements/2026-12-17-tool-output-logs-requirements.md`
(approved 2026-12-17, **frozen**, revision 5).
**Branch**: `feat/tool-output-logs`

> Every decision below is measured against the frozen requirements. A finding
> that contradicts a stated constraint or an out-of-scope item is a
> CONSTRAINT CORRECTION, not a blocker. A finding that would change user-facing
> behaviour is a NEW REQUIREMENT and needs human sign-off; the default is to
> decline it.

---

## 1. The problem, restated as a type problem

The requirement is: *every* tool call's **complete** output goes to a file on
the harness machine, the model gets a reference line plus a *transform* of the
raw output, and the model can read or summarise the file later.

Today the output is already gone by the time an `OpResult` is assembled:

* `Seal.Tools.Exec.Proc.readBounded` (Proc.hs:205-217) reads at most
  `maxBytes`, **appends a truncation marker**, and **closes the pipe**
  (`hClose h` at :214) so the child dies of `EPIPE`. The bytes past the cap
  never existed anywhere.
* `Seal.Tools.Timeout.ttcMaxOutputBytes` (default `50_000`) is the inline cap;
  `Seal.Tools.Exec.Local.defaultMaxOutputBytes`, `Seal.Tools.Exec.Remote`
  (`maxOutput = 50_000` in `runReal`/`runRealBytes`) and
  `Seal.Tools.Exec.UntrustedIO` (`readBoundedMaybe … 50_000`) all repeat it.
* `Seal.ISA.Opcode.OpResult` (Opcode.hs:41-47) carries only the rendered
  `orParts` text — already capped, already annotated (`[exit code: N]`).

So the complete output cannot be recovered from `OpResult`. It has to be
captured **where the bytes are read**, and the file has to live on the harness
— for a remote call (`Seal.Tools.Exec.Remote.runReal`) the child is `ssh`, and
its stdout pipe delivers the remote command's output to the harness anyway, so
streaming it to a harness-side file costs one read loop, not a protocol.

Three facts constrain where the capture can sit:

1. An opcode body is `UIO` (`Seal.Tools.Exec.UIO`): a `ReaderT UIOEnv IO` with
   **no `MonadIO`**. It cannot open a file.
2. `UntrustedIO` (UntrustedIO.hs:121-231) is a record of closures built per
   machine (`mkLocalUntrustedIO`, `mkRemoteUntrustedIOFromRunner`) — the
   closures know only `wsRoot` / `sshCfg`, so a sibling field cannot carry the
   per-call file.
3. `dispatchOn` (Dispatch.hs:93) builds a **per-call** `UIOEnv`
   (`callEnv = uioEnv { uieUntrustedIO = handle', uieCloneDeps = deps' }`),
   which is the one place a per-call value can be injected without a shared
   mutable slot.

## 2. The shape of the change

```
Seal.Agent.Loop.dispatchOne
   ├─ allocate the log file           (Seal.Tools.OutputLog)      ── NEW
   ├─ put the sink in the per-call UIOEnv (uieOutputSink)         ── UIOEnv +1 field
   ├─ dispatch  ── exec layer streams raw bytes into the sink
   │              (Proc.readToSink; Local + Remote; read to EOF)  ── NEW
   ├─ write the opcode's text to the sink when nothing streamed
   ├─ apply the transform chain to the file                       ── NEW
   │     config [tool_output] transform = ["truncate"|"agr"|[argv…]]
   └─ model text = "[output → 00000N.log, S bytes]"
                 <> transformed <> orTail
```

and, for later reads:

```
SESSION_MANAGE { action = "summarize_output" | "read_output", file = "00000N.log", … }
   └─ <sessionDir>/tool-output/<file>       (harness side, trusted opcode)
```

`<sessionDir>` is `<state>/sessions/<sid>` — already the home of
`conversation.jsonl`, `entries.jsonl`, `seal.log` (`Seal.Config.Paths.sessionDir`,
Paths.hs:287). The log directory is `<sessionDir>/tool-output/`.

## 3. The vocabulary: `Seal.Tools.OutputLog`

New trusted module (harness-side, no opcode imports it — the loop and
`SESSION_MANAGE` do).

```haskell
-- | The per-session directory holding one call's output per file.
newtype OutputLogDir = OutputLogDir FilePath

-- | A log file that has been allocated, open for writing.
data CallLog = CallLog
  { clName   :: !Text          -- ^ "000007.log"
  , clPath   :: !FilePath      -- ^ <sessionDir>/tool-output/000007.log
  , clWrite  :: BS.ByteString -> IO ()
  , clFinish :: IO Integer     -- ^ close and return the bytes actually written
  }

-- | A sink an executor can stream into. Same action as 'clWrite'.
newtype OutputSink = OutputSink { sinkWrite :: BS.ByteString -> IO () }

allocateCallLog :: OutputLogDir -> IO (Either Text CallLog)
callLogName     :: Int -> Text          -- ^ 7 ↦ "000007.log" (6 digits, zero padded)
referenceLine   :: Text -> Integer -> Text
                                        -- ^ "[output → 000007.log, 212 bytes]"
loggedOpcode    :: OpName -> Value -> Bool
```

### 3.1 Numbering: scan, exclusive create, retry

`allocateCallLog`:

1. `createDirectoryIfMissing True dir` with mode `0700` (dir), then
   `getSymbolicLinkStatus dir` → refuse if it is not a directory (symlink
   swap, the `ensureTmpDir` idiom, UntrustedIO.hs:918-929).
2. `listDirectory dir`, keep `^\d{6}\.log$`, take `max + 1` (`1` when none).
3. Open `dir </> name` with `O_CREAT|O_EXCL|O_NOFOLLOW`, mode `0600`
   (`openFd … flags`; `exclusive = True, nofollow = True, creat = Just 0o600`
   — the `openCaptureFile` idiom, UntrustedIO.hs:932-946).
4. `EEXIST` → rescan from step 2 and retry (bounded to 8 attempts, then
   `Left`).

No global counter, so numbering survives a restart: it is derived from the
files that exist, and files are never deleted. "Never reused": files are never
removed and `O_EXCL` refuses an existing name. "Never skipped": a number is
only consumed by a file that exists; a loser of a race retries with the next
number and leaves none behind. A call that writes no file takes no number
because allocation happens only inside the logged path.

### 3.2 The exceptions table

`loggedOpcode` is the one place the exceptions are stated:

| opcode | logged? | why |
|---|---|---|
| `SECRET_MANAGE` | no | its `orParts` can hold a vault secret; a secret must never be persisted (the existing `secretOpcodes`, Registry.hs:99-100) |
| `ASK_HUMAN`, `SHOW_HUMAN` | no | the result is a person's answer, not data |
| `SKILL_MANAGE` with `action="load"`, legacy `SKILL_LOAD` | no | the body must reach the model whole; a reference would not load the skill |
| everything else | yes | |

The predicate takes the input value because `SKILL_MANAGE` is action-keyed —
the same reason `isSkillLoadOp` (Dispatch.hs:311-315) takes `Value`.

### 3.3 The reference line

```
[output → 000007.log, 212 bytes]
```

`→` is U+2192, the arrow `Capture.renderCapture` already uses for a capture
line (Capture.hs:226). Size is `clFinish`'s count — the bytes written, not a
`stat` (a later writer cannot make the number disagree with the file).

## 4. Streaming the raw output

### 4.1 The sink reaches the executor through `UIOEnv`

`UIOEnv` (UIO/Internal.hs:80-90) gains one field:

```haskell
  , uieOutputSink :: !(Maybe OutputSink)   -- Nothing: no log for this call
```

`dispatchOn` passes `uioEnv` through unchanged apart from its existing two
fields, so the sink set by the loop survives machine routing
(`callEnv = uioEnv { uieUntrustedIO = …, uieCloneDeps = … }`).

The `UIO`-level wrappers (`UIO.Internal.uioShellExec` …) read `uieOutputSink`
from `ask` and pass it to the record field. **The opcode-facing signatures do
not change** — `uioShellExec :: ShellCommand -> Maybe RemotePath -> UIO …`
stays; opcodes are untouched.

The `UntrustedIO` record fields that can produce unbounded output gain a
leading `Maybe OutputSink`:

| method | why |
|---|---|
| `uioShellExec`, `uioShellExecEnv`, `uioShellExecGitEnv` | `/bin/sh -c`, `rg` |
| `uioBinExec`, `uioBinExecEnv`, `uioBinExecGitEnv` | `BIN_EXEC` |
| `uioSearchFiles`, `uioProcessList`, `uioProcessKill` | delegate to `uioShellExec` |

`uioReadFile` keeps its signature: `FILE_READ`'s output *is* its window
(its own paging contract), so dispatch's fallback (§5.2) logs the rendered
window exactly as today.

`mkLocalUntrustedIO`/`mkRemoteUntrustedIOFromRunner` ignore the parameter's
absence (`\mSink` threaded to `runLocalFixedArgvEnv` / `runReal`). ~20 test
lambdas that override a method gain one `_sink` parameter; record updates on
`mkRemoteUntrustedIOStub { uioShellExec = … }` keep compiling after that.

### 4.2 `Proc.readBounded` becomes "copy to the sink, keep the head"

New:

```haskell
-- | Copy @h@ to EOF into @sink@ (when present), keeping at most @maxBytes@
-- in memory. Returns the head text plus, when a sink was given, whether it
-- was used.
readToSink :: Maybe OutputSink -> Maybe Handle -> Int -> IO (Text, Bool)
```

* Reads in 32 KiB chunks (`BS.hGetSome`, the `streamToFile` idiom,
  UntrustedIO.hs:1002-1013).
* Writes **every** chunk to the sink (raw bytes, before decoding), keeps the
  first `maxBytes`, counts the rest without keeping it.
* **Reads to EOF; it does not close the pipe at the cap.** Today's early
  `hClose` was what made the output unrecoverable. The child no longer gets
  `EPIPE` at 50 KB; the bound is the dispatch timeout (`runWithTimeoutAbortRetry`
  cancels the worker thread and `withManagedProcess` kills the process group)
  and the abort flag.
* The returned head text is capped exactly as today: when the total exceeds
  `maxBytes`, append the same truncation marker (`readBounded`'s text,
  Proc.hs:216-217). With `mSink = Nothing` and total ≤ cap the result is
  byte-identical to `readBounded`.
* `Maybe Handle = Nothing` → `("", False)` (the `readBoundedMaybe` shape).

Consequence to state plainly: **the truncation marker is still what the
opcode renders inline** — `truncate` and the opcode agree on the text, so
default-config output is unchanged apart from the reference line (§6).

### 4.3 The two arms

* **Local**: `runLocalFixedArgvEnv`'s plain and capturing paths and
  `runLocalStdin` swap `readBoundedMaybe` for `readToSink`. In the capturing
  path the *captured* stream goes to its workdir file as today; the sink gets
  the streams the executor reads (stdout, then stderr) in read order, so the
  log is still the call's complete output.
* **Remote**: `Remote.runReal` (and `runRemoteStdin`/`runRemoteEnv`, which are
  the same closure) swap `readBoundedMaybe mOut maxOutput` for
  `readToSink`. The `ssh` child's stdout is the remote command's output, so the
  bytes land on the harness with no protocol change. `runRealBytes` (file
  explorer downloads) is not a tool call and is left alone.
* **Combined capture**: the one shared pipe is read once; that same read feeds
  the sink.

### 4.4 What the file holds

The raw stream bytes the executor read (or the opcode's rendered text, §5.2).
Not the reference line, not a truncation marker, not `[exit code: N]`.

## 5. Assembling the model's result

Done in `Seal.Agent.Loop.dispatchOne` (Loop.hs:747-790) — the single place the
model's tool result becomes a `CbToolResult`. It already has `aeSession`,
`aeTranscript`, `name`, `input`, and both the `Right` and the `Left` outcome.
`/call` (`TurnEngine.webCallDispatcher`) and the delegation worker's
`SETUP_REPO` call `dispatch` directly but are not model tool calls; they keep
today's behaviour (no log).

### 5.1 `OpResult.orTail`

The opcode's trailing annotation must survive a transform that replaces the
body (an exit code inside a 4.8 MB cut is lost otherwise — requirement 8/14).
`OpResult` (Opcode.hs:41-47) gains:

```haskell
  , orTail :: !Text    -- ^ appended after the transformed body, never cut
```

To avoid touching ~180 positional `OpResult [p] err rec` constructions, a
bidirectional pattern synonym keeps the 3-argument form as the constructor
default (`orTail = ""`), the `pattern Message` idiom (Providers/Class.hs):

```haskell
pattern OpResult :: [ToolResultPart] -> Bool -> Value -> OpResult
pattern OpResult ps e r <- OpResult' ps e r t where
  OpResult ps e r = OpResult' ps e r ""
```

The exec opcodes set `orTail` (`Seal.ISA.Ops.Shell`, `Bin`, `Search`,
`Process`, `Repo`): the `[exit code: N]` line `formatExitResult` adds
(Types.hs:369), and for a capturing `BIN_EXEC` call the capture lines
`renderCapture` adds (Capture.hs:215-230). `orParts` keeps today's
`body <> orTail` so every existing opcode spec passes unchanged.

### 5.2 The rule

For a logged call, with `opText` = the joined `orParts` text:

```
if the sink was written   → raw = the file's bytes
otherwise                 → raw = opText with the trailing orTail removed
                            (written into the file now)

modelText = referenceLine name size <> "\n" <> transform raw <> orTail
```

* A **streaming** call (shell/bin/search/process): the sink holds the raw body;
  `transform` reads the file.
* A **non-streaming** call (trusted opcodes, `FILE_READ`): `raw` is the text the
  opcode produced; the loop writes it to the file and transforms it. With
  `truncate` and `raw ≤ 50 000`, `transform raw = raw` — identical to today.
* A **streaming call that wrote nothing**: the sink wrote 0 bytes, `opText`
  is `orTail` (empty body), `raw` is `""` → the file exists, size 0, and the
  result is the reference line (requirement 10).
* The **exceptions** (§3.2): no file, no reference line, `orParts` unchanged.
* A **failed call** keeps `orIsError`; a dispatch `Left (ExecFailed …)` is
  logged too (the error text becomes `raw`), a `Denied` / `OpNotFound` is not
  (the call never ran).

### 5.3 What this does to a trusted opcode over 50 KB

Uniformly applying the transform means a trusted opcode whose rendered text
exceeds the inline cap (e.g. a big `SESSION_MANAGE get` page) is now cut at
`max_output_bytes` with the marker, where today it was returned whole. That is
the requirements' point (5, 6: "an output over the cap" with no carve-out), and
it is the same cap the config already names. Called out here so it is a
decision, not a surprise.

## 6. The transform

New module `Seal.Tools.OutputTransform` (trusted, harness-side).

```haskell
data Processor
  = PTruncate          -- ^ built-in "truncate"
  | PAgr               -- ^ built-in "agr"
  | PCommand [Text]    -- ^ an argv list from config

data TransformConfig = TransformConfig { tcProcessors :: [Processor] }
defaultTransform :: TransformConfig
defaultTransform = TransformConfig [PTruncate]
```

### 6.1 Config shape

`config.toml` (via `Seal.Config.File`, sibling of `[tool_timeout]`,
File.hs:556):

```toml
[tool_output]
transform = ["truncate"]                      # default
# transform = ["agr"]
# transform = ["agr", ["head", "-n", "200"]]
```

An entry is a **string** (a built-in name) or an **array** (an argv list).
tomland decodes a heterogeneous array with `Toml.arrayOf` over a custom
`TomlBiMap Processor AnyValue` (a string → `PTruncate`/`PAgr`, an array of
text → `PCommand`; anything else is a decode error naming the setting). An
unknown built-in name is **not** a decode error: it decodes to a processor that
is always skipped (§6.3), because the requirement says an unknown name is
skipped, not fatal.

`~/.seal` is agent-immutable (AGENTS.md rule 3), so the agent cannot change
the chain; no opcode writes `config.toml`.

### 6.2 Applying the chain

```haskell
applyTransform
  :: TransformConfig -> Int            -- ^ the inline cap (ttcMaxOutputBytes)
  -> FilePath                          -- ^ the log file
  -> Integer                           -- ^ its size
  -> IO Text
```

The input to the chain is the log file, not an in-memory value: a 4.8 MB log
must not be read into memory to be truncated. A stage input is either the
file (`head` = its first `cap` bytes, read lazily on demand) or the previous
stage's text:

```haskell
data StageInput = FromFile FilePath Integer | FromText Text
```

| processor | when input is the file | when input is text |
|---|---|---|
| `PTruncate` | `size ≤ cap` → the head as text; else head + marker | `capText cap t` (marker when cut) |
| `PAgr` | `size ≤ cap` → unchanged; else run `agr <file>` | `byteLength t ≤ cap` → unchanged; else run `agr -` with `t` on stdin |
| `PCommand argv` | stream the file to the command's stdin, read its stdout | pipe `t` to its stdin, read its stdout |

After the chain, the final text is **cut at `cap` with the existing marker**
(`capText`). That last step is what makes "a skipped processor passes its
input through unchanged" safe: a failed `agr` on a 4.8 MB log yields the capped
result the `truncate` processor would have produced, not 4.8 MB into the model.
It is invisible for every well-behaved transform (a summary is smaller than
the cap).

### 6.3 Failure is skip, never loss

A processor fails — and is **skipped** (its input passes to the next stage
unchanged) — when:

* it is an unknown built-in name;
* the executable is not found (`IOException` on spawn);
* it exits non-zero;
* it produces no output (empty stdout);
* it exceeds the **time limit**, default 30 s, per processor.

`runProcessor` returns `Maybe Text`: `Nothing` means "skipped". The timeout
uses `System.Timeout`-style cancellation of the child process group
(`withManagedProcess`, Proc.hs:84-124 — SIGTERM → grace → SIGKILL), so a
processor that hangs leaves no orphan.

### 6.4 The `agr` built-in

Runs `agr` (looked up on `PATH`) with a fixed argv, no shell:

```
agr <file>            -- first in the chain: the log file itself
agr -                 -- after another processor: its output on stdin
```

and, when `agr` returns a summary (stdout starts with `agr-summary: v1`), appends the **hints** the requirements ask for:

```
Dig deeper: SESSION_MANAGE {action: "summarize_output", file: "000008.log", find: "..."}
         or SESSION_MANAGE {action: "read_output", file: "000008.log", offset: 0, limit: 500}
```

`agr` is on the host PATH (`/Users/zoe/.cargo/bin/agr` in the operator's
environment; `agr 0.1.0`) and is **not** in the flake dev shell's
`buildInputs` today. Consequences, both required by the skip rule:

* an environment without `agr` and `transform = ["agr"]` falls back to the
  capped text — never an error, never an empty result;
* the flake's `shell.buildInputs` gains `agr` if it is available in nixpkgs
  (it is not there today; adding it is a build-file change for the PR, not a
  runtime dependency: the design does not require it).

A probe of `agr` on a 16 KB synthetic build log returned `format: ci-log`,
`total_items: 0`; on a Haskell source file it returned a real item list. The
design does not depend on the quality of a particular summary — a summary
that says "0 items" is one `read_output` away from the content. Worth
measuring on real logs before writing the usage docs.

Invariant 1 permits a Trusted-path fixed-argv invocation of a specific trusted
binary (`age`, `ssh`, `tmux`, …). `agr` joins that list; the operator's
`PCommand` argv is the same shape, from operator config only, with no value
from the model or the transcript in its argv.

### 6.5 An operator command

`PCommand argv`: the argv is used verbatim, no shell, `std_in` = the stage
input, stdout = the replacement text (read **streaming** into a bounded buffer
is not needed — the final `capText` bounds what reaches the model, but the
read itself is bounded to `cap` bytes + 1 to know whether it was cut, and the
child is killed when the cap is reached so a `yes` command cannot run
forever). stderr is drained and discarded (bounded), so the child cannot block
on a full pipe.

## 7. `SESSION_MANAGE`: `summarize_output` and `read_output`

`sessionManageOp` (Ops/Session.hs:980-1065) is `TrustedOpcode`. Both new
actions read the **current** session's log directory — the head of `lineage`
(self) — never another session's and never a path:

```
SESSION_MANAGE { action: "summarize_output", file: "000008.log",
                 find?, kind?, extract?, max_items? }
SESSION_MANAGE { action: "read_output", file: "000008.log", offset?, limit? }
```

* **`file` is validated**: it must match `^\d{6}\.log$` exactly
  (`isLogFileName`). No separator, no `..`, no absolute path — a rejection
  before any filesystem call (`authorizeManage`, Session.hs:963-971). Defence
  in depth: the resolved path is `canonicalizePath`-checked to be under the
  session's `tool-output/` before the open.
* **`summarize_output`** runs `agr` on the file with the narrowed flags —
  `-s <find>`, `-k <kind>`, `-x <extract>`, `-n <max_items>` — each a single
  argv element, values bounded (max 500 chars, no NUL). Output is returned
  capped at the inline cap with the marker (`capText`), in `orParts`;
  `orRecorded` carries `{action, file, size}` only.
* **`read_output`** returns the file's text by `offset`/`limit` using the
  existing `Seal.Core.Paging` windowing and `renderWindow` (File.hs:198) — the
  same pager `FILE_READ` uses — with `max_scan_bytes` semantics replaced by
  the operator ceiling for log reads. A missing file is a clean error
  (`tool output not found: 000008.log`).
* Both go through `authorizeManage` **and** the narrowed child gate
  (`sessionSearchOnlyOp`, Session.hs:1093-1160), which gains the two actions;
  `manageDescription` and the schema enum gain them too.
* `repeatScope` (RepeatDetect.hs:93) already covers `SESSION_MANAGE`, so a
  model that re-reads the same slice is warned and then blocked — no change.
* Both are logged like any other tool call (their own output gets a
  `00000N.log`) — harmless and consistent.

## 8. Lifecycle: delete, branch, sub-agents

* **Delete**: the session delete route removes `sessionDir` recursively
  (Gateway/API.hs:1678), which takes `tool-output/` with it.
* **Sub-agent**: each child session has its own `sessionDir`
  (`Seal.Config.Paths.agentSessionDir`), so it has its own `tool-output/` and
  its own numbering from 1. A child's reference lines never name a parent file.
* **Branch/fork**: `branchSession` (Session/Branch.hs:88-146) copies
  `conversation.jsonl` + the `entries.jsonl` prefix only. The child starts
  with no `tool-output/`, numbering from 1. A reference line inherited from
  the parent names a file the child does not have, and answers
  `tool output not found: 000005.log` — honest, and the child cannot read the
  parent's logs.

## 9. The web transcript

* The tool result's text now starts with the reference line, so the existing
  preview/slice machinery (`Seal.Gateway.ToolResultPreview`, the
  `transcript/tool-result` route, `StepResult.tsx`) keeps working unchanged.
* **Following the reference line** opens the *file*, which is not the
  transcript's text (a transformed result does not contain the raw output).
  New route, behind the same access control as the transcript route:

  ```
  GET /api/sessions/:id/tool-output?file=000008.log&offset=&limit=
  → { text, offset, nextOffset, totalBytes }
  ```

  the same `ResultSlice` shape as `getResultSlice`
  (frontend `core/transcript/load.ts:54-64`) so the frontend reuses the paging
  store. It reads through the same validated-name rule as §7 (no path, six
  digits), and is capped per slice at `maxSliceBytes` (256 KiB).
* Frontend (`core/`, no React): parse the first line of a tool result for
  `[output → <name>, <n> bytes]`; render it as a button that opens the
  existing full-result paging view against the new route. `StepResult.tsx`
  renders the parts; no HTML strings, no polling.

## 10. Security

| # | Concern | Answer |
|---|---|---|
| 1 | Can a tool read or write a log file as a workspace path? | No. The log dir is under `~/.seal`, and `.seal` is in `Seal.Security.Path.blockedNames` (Path.hs:53-54), so every `SafePath` (`FILE_READ`/`FILE_WRITE`/`FILE_PATCH`/`SEARCH_FILES`) refuses. Shell/`BIN_EXEC` run against the workdir on the execution machine (which is a different machine in remote mode); the harness path is not a workdir path. |
| 2 | Can a request name a file outside the session's log dir? | No — `^\d{6}\.log$` is validated before any IO, and the resolved path is canonicalize-checked under `tool-output/` (§7, §9). |
| 3 | Does a secret reach a log file? | `SECRET_MANAGE` is excluded (§3.2) and the harness adds nothing of its own. A command that prints a secret itself is the command's own output — the same bytes it already puts in the transcript. |
| 4 | Can the model influence a processor's argv? | No. The transform is operator config in `~/.seal` (agent-immutable); the model supplies nothing. `summarize_output`'s narrowed flags are single argv elements after a fixed flag. |
| 5 | A processor process | fixed argv, no shell, own process group, killed at the time limit, stdout bounded to `cap`+1, stderr drained. `agr` is looked up on PATH by name (operator-controlled PATH). |
| 6 | Log file permissions | dir `0700`, file `0600`, `O_EXCL|O_NOFOLLOW`. |
| 7 | Disk exhaustion | a runaway command streams to disk until the per-call timeout (default 120 s, max 600 s) kills it. **Accepted risk**: the requirement is "no size limit"; the timeout and the operator's own disk are the bound. Noted here so it is a decision. |
| 8 | A symlink planted at `tool-output/` | refused (`getSymbolicLinkStatus` is not a directory → error, no write). |

## 11. Risks / consequences to accept

1. **Read-to-EOF replaces early close.** A command that prints without end now
   fills the disk (until the timeout) instead of dying of `EPIPE` at 50 KB.
   This is the price of "the file has no size limit".
2. **A trusted opcode over the cap is now cut** (§5.3) — a deliberate,
   uniform consequence of the transform.
3. **`agr` is not in the dev shell.** `transform = ["agr"]` on a machine
   without `agr` silently degrades to the capped text (per the skip rule). The
   usage docs must say so.
4. **`agr`'s summary quality** on an arbitrary log is unproven beyond a
   probe; the `read_output` route is the fallback and the hints say so.
5. **Every tool call now does one file create + transform.** For the default
   `truncate` that is one write and one `hGet` of the head; for `agr` it is a
   process spawn per over-cap call.

## 12. Test plan (TDD order)

| WU | what | key tests |
|---|---|---|
| U1 | `Seal.Tools.OutputLog`: naming, allocation, reference line, exceptions | 6-digit padding and lexicographic order; exclusive create refuses an existing file; a concurrent allocation leaves no gap; a new call after restart continues from max+1; `loggedOpcode` table (all four exception shapes + a normal opcode) |
| U2 | `Seal.Tools.OutputTransform`: config decode, chain, built-ins, command, timeout, skip | heterogeneous array decodes; unknown name skipped; missing exe skipped; non-zero exit skipped; empty stdout skipped; 30 s timeout skipped; output cut at cap; `agr` argv/ stdin forms; a command sees the file's bytes on stdin; order is applied |
| U3 | `OpResult.orTail` + the exec opcodes | the 3-arg construction still compiles and yields `""`; `BIN_EXEC`/`SHELL_EXEC` set the exit line; the existing specs pass unchanged |
| U4 | the sink through `UIOEnv` → `UntrustedIO` → `Proc.readToSink`, Local + Remote | 100 KB output: file bytes == what the command wrote; inline head == cap + marker; `EPIPE` no longer at the cap; remote arm writes the same bytes on the harness; no sink → byte-identical to today |
| U5 | loop wiring | reference line first; file holds raw; `orTail` survives; empty output → 0-byte file; exceptions write no file; failure keeps `orIsError`; sub-agent has its own counter |
| U6 | `SESSION_MANAGE` actions | both authorized; a bad `file` rejected before IO; `../` and `/abs` rejected; `summarize_output` narrows; `read_output` pages; child gate accepts them; missing file error |
| U7 | gateway route + frontend | slice route returns `{text, offset, nextOffset, totalBytes}`; a bad name is 400; the transcript shows the reference line; following it opens the file |
| U8 | docs: `config/skills/core/seal-usage.md`, `config/templates/config.toml` | the reference line, the transform setting, the two actions, the `agr` degradation |
