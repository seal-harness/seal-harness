# `BIN_EXEC` output capture — Implementation Plan

**Design**: `docs/superpowers/specs/2026-12-14-bin-exec-output-capture-design.md` (Rev 6)
**Requirements**: `docs/superpowers/requirements/2026-12-14-bin-exec-stdio-redirect-requirements.md` (frozen, Rev 4 + amendment A1)
**Amendment**: `...-requirements-amendments.md` — A1 (collision is refused, not retried), operator-approved 2026-12-14
**Branch**: `exec/bin-exec-stdio-redirect`
**Date**: 2026-12-14
**Plan Review Gate**: round 1 found 11 defects across the three reviewers, all fixed; see "What changed after round 1".

Method: strict TDD per unit. Each unit's RED test is written and **run against the
pre-unit tree, with the failure recorded in the commit message**, before its
implementation. A unit's commit is green: any unit that widens a signature also
updates every call site in the same commit, and its Files list names them.

## What changed after Plan Review Gate round 1

All three reviewers FAILed. Every blocking finding was verified and fixed:

**Round 2** (fresh reviewers, after the fixes above) found one blocking defect
that all three independently caught: the call-site table claimed to be exhaustive
but omitted `test/Seal/ISA/Ops/BinSpec.hs`, whose five fakes the widening breaks —
so U2 could not be a green commit. Fixed (the table now lists ten files, verified
with `rg -l`), along with four Completeness gaps: the design's committed
`fstat` fd-identity check had no work item; local `cwd:`+capture, local
symlinked `stdin_file`, and local symlinked `tmp/` had no tests. One reviewer also
showed my `.gitignore` risk note was factually wrong (`*.log` is already
ignored) and it is corrected below.

1. **The plan contradicted the frozen requirements on collisions** (Scope). The
   requirements said a collision "yields a new name"; the design refused instead.
   That decision was mine and should not have been. Operator approved amendment
   **A1**, now recorded in the requirements file and its amendments file; the plan
   follows A1.
2. **`withManagedProcess` was not actually untouched for combined mode**
   (Feasibility). `Proc.hs:88-90` `error`s unless both streams are pipes, and a
   `UseHandle` makes `createProcess` return `Nothing` — and `CreateProcess` has
   no `dup2`, so a shared stream *must* be caller-supplied. Combined therefore
   needs the `Maybe Handle` generalization, and U2 now owns `Proc.hs`,
   `Local.hs`, `Remote.hs` and `AgentMetaCache.hs`. Verified end to end:
   `"A\nB\nC\nD\n"`, `counted=8`, exit 0. The bracket — and process-group kill
   — survives for every mode.
3. **File scope was incomplete and internally contradictory** (all three). The
   signature widening breaks 6 test modules and `Browser.hs`; U2 needed U3's
   widening before it could assert anything; and `seal-harness.cabal` /
   `test/Main.hs` were declared single-unit while three units need them. Each is
   fixed below: the call-site lists are explicit, the unit order changed, and the
   hotspot rule now says "one *edit* per module **registration**, in the unit that
   introduces the module".
4. **Requirement 12 was only tested with capture OFF** (Completeness + Scope).
   The new test asserts a capture with `capture_output: "stdout"` through
   `uioBinExecEnv`/`uioBinExecGitEnv` **and** asserts the credential env is
   present. Requirement 13's "same truncation / same errors" gets a test too.
5. **Requirement 6 lacked a combined-mode size check** (Completeness). Added: the
   combined file's reported size is asserted against its on-disk length.
6. **A FIFO/device `stdin_file` refusal and `umask 077` go beyond the
   requirements** (Scope, WARNING). Both are kept — they are hardening, not
   behaviour the requirements forbid — but they are named as such here so a
   reviewer sees them as deliberate additions rather than creep.

## Starting facts, verified during design (not assumptions)

Each was reproduced with a live experiment. Do not "correct" these from memory.

| Fact | Verification |
|---|---|
| `process` closes a `UseHandle` **inside** `createProcess`; `hFileSize` then throws | GHC 9.12.4 probe |
| One pipe + `hDuplicate`d write end to both streams interleaves in the child's order; counting the read end gives 8 for 8 bytes | probe: `"A\nB\nC\nD\n"`, `counted=8`, `on-disk=8` |
| `wc -c -- file` prints `5 file`; only `wc -c < file` prints a bare integer | shell |
| `set -C` refuses an existing file **and** a dangling symlink, in `sh`/`bash`/`dash`/`zsh`/`ksh` | five-shell matrix |
| `set -C` does **not** cross a nested `sh -c` | shell |
| `mkdir -p` does **not** refuse a symlinked `tmp/` | shell |
| default umask `-rw-r--r--`; `umask 077` `-rw-------` | shell |
| the success path returns bare stdout with no `[exit code: N]` | `UntrustedIO.hs:612`, `Local.hs:131`, `Remote.hs:295` |
| `renderCapture` reproduces all five frozen examples | executable model |
| `runLocalFixedArgvEnv` is **not exported**, so it is not a usable test seam | `UntrustedIO.hs:29-48` |

## File-scope discipline

Each unit declares every file it may touch, including the call sites a signature
change forces. Anything outside is a scope violation.

`seal-harness.cabal` and `test/Main.hs` are merge hotspots. Each gets **one edit
per module registration**, in the unit that introduces that module (U1, U2, U5) —
one line each. They are rebased before the PR.

The signature widening in U2 breaks every construction and call of the three exec
methods. Those are, exhaustively — `rg -l 'uioBinExec|uioBinExecEnv|uioBinExecGitEnv'
src/ test/` returns exactly these plus `UIO.hs`/`UIO/Internal.hs`/`UntrustedIO.hs`
(the definitions) and `Repo.hs`, which mentions `uioBinExecEnv` only in a comment:

| file | what breaks |
|---|---|
| `src/Seal/ISA/Ops/Browser.hs:97` | `uioBinExec` call |
| `src/Seal/ISA/Ops/Bin.hs` (11 sites: 152, 207, 222, 236-248, 275, 290, 304, 319, 333, 365) | all three |
| `test/Seal/ISA/Ops/BinSpec.hs:58,70,98,106,111` | record-update fakes (3/4/5-arg lambdas) |
| `test/Seal/ISA/Ops/BinGitSpec.hs:69,77,82` | record-update fakes |
| `test/Seal/ISA/Ops/BinGhSpec.hs` | record-update fakes |
| `test/Seal/Gateway/PatIngestionSpec.hs:129,137,142` | fakes (3/4/5-arg lambdas) |
| `test/Seal/ISA/IntegrationSpec.hs:186` | fake (`\_ \_ \_`) |
| `test/Seal/Tools/Exec/LocalSpec.hs:159` | direct call |
| `test/Seal/Tools/Exec/LogRedactionSpec.hs:112` | direct call |
| `test/Seal/Tools/Exec/UntrustedIORemoteSpec.hs:262,337` | direct calls |

---

## U1 — the capture vocabulary (pure)

**STATUS: DONE** (`e351121`). 28 examples, 0 failures; `make check` green
(6557 examples); hlint clean. Mutation-checked: the unknown-`capture_output`
coercion, the payload-equality mode inference, and the naive prefix check each
turn the suite red. Two real bugs were caught by the RED phase —
`relativizeCapturePath` assembled segments in reverse, and an earlier version
of the combined-mode guard was vacuous (it compared `crOut` to `crErr`, which
can never be equal when the paths differ).

**Files**: `src/Seal/Tools/Exec/Capture.hs` (new),
`test/Seal/Tools/Exec/CaptureSpec.hs` (new), `seal-harness.cabal`
(`exposed-modules`, `other-modules` — one line each), `test/Main.hs` (one line)

**RED**: `CaptureSpec`
- `parseCaptureOutput` maps `"none"`/`"stdout"`/`"stderr"`/`"both"`/`"combined"`
  to the five constructors; `Nothing` ⇒ `CaptureNone`.
- It **rejects** with `Left`: `"all"`, `""`, `"Stdout"`, `"stdout "`, `"both "`,
  and a value containing a newline. Assert the message names the legal set and
  the offending value — never that it silently became `CaptureNone` (requirement 9).
- QuickCheck (bounded to the five wire strings):
  `parseCaptureOutput (Just (captureOutputWire o)) === Right o`; `captureOutputWire` total.
- `relativizeCapturePath "/ws" "/ws/tmp/out-a.log" === "tmp/out-a.log"`.
- **Fallback**: `"/other/tmp/x.log"` returns the absolute path unchanged — never a
  synthesised wrong relative one.
- **Segment boundary**: `relativizeCapturePath "/ws" "/wsx/a"` does **not** treat
  `/wsx` as under `/ws`. Assert it, since a naive `T.isPrefixOf` passes.

**GREEN**: `CaptureOutput`, `captureOutputWire`, `parseCaptureOutput`,
`CaptureSpec`/`noCapture`, `CaptureResult`/`emptyCaptureResult`, `ExecOutput`,
`relativizeCapturePath`. No IO, no process.

**`renderCapture` is U1's too** (round-4 finding — the function producing every
user-visible string in Done-when 2-5 and 8 had no owner, so U3's render test
would have asserted a fake's canned text). It lives in `Capture.hs` beside the
types it consumes:

```haskell
renderCapture :: CaptureResult -> Text -> Text -> Int -> Text
-- replaces each captured stream's slot inside formatExitResult's shape (§6)
```

RED: the five frozen examples as exact strings, **plus the equal-sizes
two-file guard** — a `CaptureBoth` whose two files happen to be the same size
must render **two** lines, which an implementation inferring "combined" from
`crOut == crErr` gets wrong. Its callers are the executors (U2 local, U4
remote); neither may edit `Capture.hs`.

**The generated-name scheme is also U1's** (round-3 finding — it had no owner,
which left Done-when 10 and amendment A1 untestable). `CaptureRole`
(`RoleOut`/`RoleErr`/`RoleCombined`) plus
`captureBaseName :: CaptureRole -> Text -> Text` rendering `out-<t>.log`,
`err-<t>.log`, `output-<t>.log`. RED: each prefix as the requirements' examples
show; one token produces the three names; and the token is `generateToken 4`
asserted **by shape** (length 8, all `[0-9a-f]`), which catches an accidental
width change.

**A token seam is required, not optional.** `CaptureSpec` gains
`csToken :: Maybe Text` — `Nothing` means the executor calls `generateToken 4`;
`Just t` injects a deterministic token for tests. It is a **plain field, not an
`IO` action**, because a record field of type `IO Text` has no `Eq` or `Show`
instance and would break `deriving stock (Eq, Show)` (verified: GHC rejects it).
Without it neither the collision test (which must pre-create *the exact
generated name*) nor the pair test is writable — the token is random by
definition, and `runLocalFixedArgvEnv` is unexported so nothing else can inject
one.

**DoD**: `make check` green; `CaptureSpec` fails on the pre-change tree (module
absent); module registered in cabal and `test/Main.hs`.

---

## U2 — the three exec methods carry `CaptureSpec`, and local capture by streaming

**STATUS: DONE** (`ec97b12`). 18 new examples; the full suite reports 6575
examples with the same 24 pre-existing failures as the pre-change tree (verified
by stashing), so zero new failures. hlint clean.

**Files**: `src/Seal/Tools/Exec/UntrustedIO.hs`, `src/Seal/Tools/Exec/UIO/Internal.hs`,
`src/Seal/Tools/Exec/UIO.hs`, `src/Seal/ISA/Ops/Browser.hs`,
**`src/Seal/Tools/Exec/Proc.hs`** (the `Maybe Handle` generalization — combined
mode only, design §4), **`src/Seal/Tools/Exec/Local.hs`**,
**`src/Seal/Tools/Exec/Remote.hs`** and **`src/Seal/Session/AgentMetaCache.hs`**
(their `withManagedProcess` call sites adopt the `Just` pattern; `Remote.hs` also
needs the `runRealStream` adapter),
**all TEN call-site files in the table above** (including `BinSpec.hs`, whose
`fakeUio`/`fakeUioFlat`/`ghFakeUio` are the fakes `Bin.hs` is tested through),
`test/Seal/Tools/Exec/CaptureLocalSpec.hs` (new), `seal-harness.cabal`
(`other-modules`, one line), `test/Main.hs` (one line)

**Why `Proc.hs` is here.** Combined capture needs one shared stream, and
`CreateProcess` has no `dup2`, so the child must be handed a caller-opened handle
— which the current `withManagedProcess` `error`s on (`Proc.hs:88-90`). Measured
twice; see the starting-facts table. Streamed modes keep `CreatePipe` and need no
signature change; combined needs the `Maybe`.

U2 is deliberately the *widening plus the local implementation* in one commit:
round 1 showed they cannot be split (U2's assertions need the widened return
type, and a widening alone breaks ten files).

**RED** (`CaptureLocalSpec`, real processes)
- `printf hello` with `CaptureStdout` ⇒ `crOut = Just ("tmp/out-….log", 5)` **and
  the file's `BS.length` is 5**. Assert against the file on disk, so a size read
  from a constant cannot pass.
- > 50 KB with no newline (`head -c 200000 /dev/zero`) ⇒ reported size is exactly
  that count and the file is that long (requirement 6; the case the old cap
  truncated).
- `CaptureStderr`: `printf oops >&2` lands in `crErr`; `crOut = Nothing` and the
  inline stdout **is still present** (flagged issue 1).
- `CaptureBoth`: two paths, two sizes, **contents not swapped**.
- `CaptureBothCombined`: `A` on stdout, `B` on stderr ⇒ one file containing both
  in the child's write order, `crOut`/`crErr` sharing one path and one size, and
  **the reported size equals the file's on-disk length** (round-1 finding 5).
  Second assertion: the file is not truncated to the stderr-only content.
- Empty stream: `true` with `CaptureStderr` ⇒ file exists, size 0, `Just`.
- **Collision (amendment A1)**: pre-create the exact generated name, then capture
  ⇒ the call returns an error naming the capture file, the pre-existing file's
  bytes are **unchanged**, and it is **not** retried (assert exactly one attempt:
  the file's mtime/contents unchanged and no second file appeared in `tmp/`).
- **`CaptureNone` truncation unchanged (requirement 13)**: a 200 KB output with
  no `capture_output` still yields the 50 KB cap plus the
  `[output truncated at 50000 bytes …]` marker, byte-identical to today.
- **`CaptureNone` errors unchanged**: a non-existent binary still yields the
  `ExecNotImplemented` text.
- `stdin_file`: `cat` with a fixture returns its contents; a **missing** file
  reports "does not exist" and specifically **not** "not implemented"; a FIFO is
  refused.
- **`stdin_file` symlinks, local arm** (a Completeness round-2 finding): a
  symlinked **final component** is refused, and a **symlinked parent directory**
  pointing outside the workdir is refused. The local validator canonicalizes and
  prefix-checks (`Path.hs:249-261`), so these must already fail — assert them so
  a future switch to a lexical validator is caught.
- **`cwd:` with capture, local arm** (same finding): `capture_output: "stdout"`
  with `cwd: "sub"` writes into `<workdir>/tmp/`, **not** `<cwd>/tmp/`. Assert
  the file's absolute path, since this is the defect design §5.2 names.
- **Local symlinked `tmp/`** (requirement 10, local half): with `tmp/` replaced
  by a symlink to a directory outside the workdir, the call is refused and
  nothing is created outside. Without this, requirement 10 is only tested
  remotely.
- **No `tmp/` at all** (round-3 finding): in a fresh workdir with no `tmp/`
  directory, the first capture **succeeds** and creates `tmp/`. Every other
  fixture would mask a missing create step by pre-creating the directory.
- **Local file mode**: the created file's mode is `0600`, read back from the
  filesystem rather than assumed from the `openFd` flags.
- **Local `CaptureBoth` rollback** (round-4 finding): the second create
  failing removes the first, so no orphan is left. Pre-create only the `err-`
  name (the token seam makes it exact), capture `both`, and assert the call
  errors **and** that no `out-` file for that token exists afterwards. Without
  this the design's "the first is removed" is unverified on the local arm.
- Each of `uioBinExec`, `uioBinExecEnv`, `uioBinExecGitEnv` threads a
  `CaptureSpec` through to the local path — including `uioBinExecGitEnv`, whose
  local arm delegates to the env arm (assert the spec survives the delegation).

**GREEN**: widen the three record fields, and **the fd-identity check the design
commits to (design §3) lands here.** After
`openFd`, `fstat` the descriptor and compare its `(device, inode)` against the
resolved directory entry; on a mismatch `unlink` and fail. Without it the
"nothing is written outside `<workdir>/tmp/`" constraint is best-effort under a
concurrent write. It needs a test: plant a real directory, capture, and assert
the file's own inode matches the one the check saw — plus the failure path
(swap `tmp/` for a symlink between resolve and open) refused, which can be
driven by a seam that makes the swap deterministic rather than by racing.

Also in U2's GREEN: thread `CaptureSpec` through `UIO/Internal.hs` and the
`UIO.hs` facade; update all ten call-site files plus `Browser.hs` to pass
`noCapture`; `streamToFile :: Handle -> Handle -> IO Integer`
(`BS.hGetSome`/`BS.hPut`, strict accumulator, 32 KB); create `<workdir>/tmp` with
`createDirectoryIfMissing` + `lstat` (refuse a planted symlink) *before*
resolving the file path, mirroring `writeUploadLocal` (`UntrustedIO.hs:473-478`);
capture branches in `runLocalFixedArgvEnv`; `O_CREAT|O_EXCL|O_NOFOLLOW` at `0o600`
via the `unix` bindings already used for uploads; the **one-pipe + `hDuplicate`**
path for combined (§4.1); `std_in = UseHandle` for `stdin_file`.

`Proc.hs`'s change is the *smallest* one that makes combined capture possible: the
three handle parameters become `Maybe Handle`, and cleanup closes only the `Just`s.
No other behaviour changes — `create_group = True`, the SIGTERM→grace→SIGKILL
group kill and the bounded reap all stay, and the streamed modes exercise the
unchanged `Just`-with-`CreatePipe` path.

**DoD**: `make check` green; `CaptureLocalSpec` fails on the pre-change tree; the
existing `Proc`-dependent specs (`LocalSpec`, `TimeoutSpec`, `AbortSpec`,
`RemoteSpec`, `AgentMetaCacheSpec`) pass unchanged, proving the `Maybe`
generalization is behaviour-preserving for pipes.

**Plus one capture-specific case** (round-3 finding — design §11 item 17 was in
the design and absent here): a captured command that exceeds its timeout returns
an error and does **not** advertise a partially-written file as a result. Assert
only the error and that nothing is reported as captured; the design fixes no
report format for a timed-out capture, so the test must not lock one in. The
orphaned file itself is documented, not cleaned (out of scope).

---

## U3 — the opcode: schema, authorize, render

**STATUS: DONE** (`5460f61`). 10 RED failures became 0; `Seal.ISA.Ops.Bin` 95
examples, `DispatchSpec` 21, `BinGitSpec` 13, `BinGhSpec` 23 — all passing.
`make check` green. Mutation-checked three ways, each after confirming the
mutant was present: rendering in `plainResult` (26 failures, the doubled exit
line), dropping `combined` from the enum, and coercing an unknown
`capture_output` to `none`.

**Files**: `src/Seal/ISA/Ops/Bin.hs`, `test/Seal/ISA/Ops/BinSpec.hs`,
`test/Seal/ISA/Ops/BinGitSpec.hs`, `test/Seal/ISA/Ops/BinGhSpec.hs`,
`test/Seal/ISA/DispatchSpec.hs`

**RED**
- **Schema** (requirement 1): `binExecSchema` declares `capture_output` and
  `stdin_file`; `capture_output` carries `"enum"` with exactly the five values.
  Assert on decoded JSON, not a substring of `show`.
- **Authorize**: unknown `capture_output` ⇒ `Left` naming the legal set; a
  `stdin_file` of `"../x"` or `".seal/x"` ⇒ `Left`. Both with **zero exec calls
  recorded**.
- **Render**: all five frozen examples, exact string equality, each ending
  `[exit code: N]` including `0`.
- **Requirement 13 (both halves)**: `capture_output` absent with no `stdin_file`
  ⇒ byte-identical to the pre-change opcode for a *succeeding* command (bare
  stdout, no exit line) and a *failing* one; and `stdin_file` with
  `capture_output: none` likewise.
- **Requirement 12 (capture ON)**: `binary: "git"` against a registered
  credential repo with `capture_output: "stdout"` still reaches
  `uioBinExecGitEnv` (`reUsedGitEnv` in `BinGitSpec`'s fake, which gains the
  `CaptureSpec` field) **and** the recorded env extras still carry the injected
  credential. This is the assertion round 1 found missing: it must be a captured
  call, not `none`.
- **Routing unchanged with `none`** (requirement 13): the same call with
  `capture_output: none` also reaches the credentialed arm.

**GREEN**: schema entries with descriptions (§2.2, including "read the file with
`FILE_READ`; pass the same `machine`"); the `uoAuthorize` clause; `uoRun` builds a
`CaptureSpec`, calls the existing routing functions unchanged, and renders
`eoInline` from the executor — it does **not** re-render a successful reply, so
there is no doubled exit-code line.

**DoD**: `make check` green; `BinSpec` fails on the pre-change tree; no behaviour
change for any existing `BinSpec`/`BinGitSpec`/`BinGhSpec` case.

---

## U4 — the remote arm: one SSH call

**STATUS: DONE** (`c363b6f`). 30 RED failures became 0; `CaptureRemoteSpec`
92 examples. Full suite 6634 examples, 0 failures, 44 pending; hlint No hints.
Mutation-checked six ways — and one of them found a **vacuous test**, the exact
trap the plan names: the first `set -C` assertion searched for the string
before the redirect and PASSED on the mutant that moved `set -C` into the
subshell (textually still "before"). It now asserts position relative to the
subshell opening. The others: a constant size, no collision guard, a zero
count reported as not-captured, a no-op stdin guard (the FIFO case then hangs —
an unbounded read, confirming the guard is load-bearing), and dropping the
`pwd -P` identity checks.

**Two design details settled during implementation, worth recording:**

1. **An uncaptured stream is not redirected**, so its bytes arrive on the outer
   stdout and the status line is the last thing there. The blob belongs in the
   slot of whichever stream was NOT captured (`(Just _, Nothing)` ⇒ stderr), and
   `parseRemoteStatus` reads the status from the END of the output, which is
   why a command printing the same literal cannot confuse it.
2. **`stdin_file` and the credential payload do not compete for stdin**: the
   `read -r K` prologue runs OUTSIDE the command's subshell, and the command's
   stdin is always explicit (`< file`, or `</dev/null`).

**Files**: `src/Seal/Tools/Exec/UntrustedIO.hs` (remote constructor),
`test/Seal/Tools/Exec/CaptureRemoteSpec.hs` (new), `seal-harness.cabal`
(`other-modules`, one line), `test/Main.hs` (one line)

**RED** (recording `RemoteRunner`; exact composed string, design §5.2)
- The composed command for `CaptureStdout` with a `stdin_file` is asserted **byte
  for byte**, and contains, in order: `mkdir -p`; `cd` to the workdir with the
  `pwd -P` check; `stdin_ok`; `cd` to `tmp` with its check; `umask 077`;
  `set -C`; the credential prologue when applicable; the command in a **subshell**
  so `cwd:` survives; the `seal-capture status=…` printf.
- `set -C` is in the **same** shell as the redirection. A companion assertion
  fails if it appears only on an outer `sh -c` — the broken form verified in
  design §5.3.
- Redirect order `> out 2> err`, and `> f 2>&1` for combined. A **negative**
  assertion rejects `2>&1 > f`.
- `cwd: "sub"` survives: the composed string contains the subshell `cd` to `sub`,
  and a real local process shows the command ran there (design §5.2).
- Parsing `seal-capture status=ok code=0 out=46 err=-1\n` ⇒ `(0, Just 46, Nothing)`,
  and `out=-1 err=12` ⇒ `(0, Nothing, Just 12)` — the `err` half is what
  Done-when 3/4 need and what a one-count protocol cannot express;
  `status=collision` ⇒ a collision error, **never** a size (the stale-file defect
  of design rev 4). This is amendment A1's remote half.
- **Size fidelity on a real run** (round-2 finding): execute the composed string
  locally against a fixture directory and assert the reported byte count equals
  the captured file's on-disk length — two reviewers noted the plan only pinned
  the composition, which makes the number true by construction rather than
  observed.
- **Two counts in one reply** (round-3 finding): `CaptureStderr` and
  `CaptureBoth` need their own sizes, which a single `bytes=` could not
  express. `CaptureBoth` must parse two distinct counts; `CaptureStderr` an err
  count with out absent; `CaptureStdout` the reverse.
- **`CaptureBoth` partial failure** (round-3 finding): if `<err>` is refused
  after `<out>` was created, the reply must name the collision and **not**
  advertise a pair. The in-shell guard therefore checks **both** names before
  creating either, and a test pre-creates only `<err>` to prove it.
- **Hostile `stdin_file`, credential arm** (round-4 finding — the design calls
  this the fatal class and the plan had no case): with a registered credential
  repo and a `stdin_file` of `x; $(…)`, an unbalanced quote, and a newline, the
  composed string is asserted byte for byte (both quoting boundaries) and the
  captured reply contains **no token**. Dropping the inner `shellQuote` is what
  the design's §5.1 reproduction shows leaking the PAT, so this guards it.
- **Remote path form**: `crOut`/`crErr` from a remote capture carry
  workdir-relative `tmp/out-…` paths, so the reply's path is directly usable by
  `FILE_READ` — the remote half of design §11.18, previously left to the manual
  step.
- A command whose own output contains the literal `seal-capture status=ok` does
  not confuse the parse: the status is matched from the **end** of the outer
  stdout, and the command's output is redirected away from that stream.
- `StrictHostKeyChecking=yes` and `UserKnownHostsFile=` are still in the argv.
- `stdin_ok` refuses, as separate cases: a symlinked final component, a symlinked
  parent, a FIFO, a missing file, and `../../etc/passwd`; and accepts a real file
  at the workdir root.
- A symlinked `tmp/` is refused before exec, and nothing is created outside.
- A remote capture file is mode `0600`, not the umask default.

**GREEN**: one `sshExecArgv` call per capture; the status protocol; in-shell
`stdin_ok`; `mkdir -p`; `umask 077`; `set -C`; the subshell. On failure the
message is rendered **locally** from the validated argument with control
characters stripped (design §5.4).

**DoD**: `make check` green; `CaptureRemoteSpec` fails on the pre-change tree;
exactly one `runRemote*` call recorded per captured exec.

---

## U5 — docs and the usage skill

**STATUS: DONE** (`37bccab`). The `BIN_EXEC` section gained a "Large output"
section documenting both arguments, the `FILE_READ` round trip with the
`machine:` reminder, and when to prefer `SHELL_EXEC`. Hand-verified against
shipped behaviour with real runs rather than from the design: a 48893-byte
capture at mode `0600`, a failing capture that keeps its diagnostic inline, and
an invalid `capture_output` refused before dispatch.

**Files**: `config/skills/core/seal-usage.md`

**RED**: n/a (docs); hand-checked against shipped behaviour before the PR.

**GREEN**: document `capture_output` and `stdin_file` in the `BIN_EXEC` section,
with the guidance the frozen reply has no room for: `SHELL_EXEC` already does
`> file`, so reach for capture on `git`/`gh` (where `SHELL_EXEC` gets no
credentials); and when reading a captured file on a `machine:` call, pass the
same `machine:` to `FILE_READ`.

**DoD**: the skill text matches the implemented schema and reply format.

---

## Final verification

- `make check` green (build + test + lint + frontend-test + check-agents).
- The **full** suite, not only the new specs — several prior units looked done
  until the 5000-example suite disagreed.
- **Mutation check** (from the multiple-execution-machines learnings): after each
  spec goes green, break the implementation and confirm the spec goes red. Four
  that must be checked because each passes vacuously if written naively: the size
  assertion (reading a constant cannot fail), the empty-stream test (a helper
  returning `Just []` passes whether the file exists), the `set -C` assertion (a
  prefix substring passes on the broken nested-shell form), and the collision test
  (a `wc -c` probe passes on a stale file — how design rev 4 broke).
- **Human runs it** before the PR is marked ready: a `git` call with
  `capture_output: "stdout"`, read the file back with `FILE_READ`, plus one
  remote-machine capture confirming the path is on that machine.

## Risks carried from the design

- **`tmp/` itself is not gitignored, but capture files are**: `.gitignore:26,43`
  already carry `*.log`, so the generated `tmp/out-<token>.log` names are ignored
  (verified with `git check-ignore`). The earlier note in this plan said they
  would appear as untracked files — that was **wrong** (my own scratch files that
  got swept in were `.py`/`.sh`, not `.log`). No `.gitignore` change is needed and
  none is made.
- **A capture file is durable**: nothing deletes it, and a child that prints its
  environment can persist a credential into it (design §5.6). Documented, `0600`,
  out of scope to fix.

## Deliberately not done

- No change to `SHELL_EXEC`, `SETUP_REPO` or `PROCESS_MANAGE`.
- No change to the 50 KB inline cap for non-captured output.
- No `tmp/` cleanup, no `.gitignore` change.
- No caller-chosen output filename, no retry on collision (amendment A1), no
  head/tail preview, no UI change.
- The `Proc.hs` change is confined to `Maybe Handle` on the three stream
  parameters; `create_group`, the group kill and the bounded reap are untouched.
