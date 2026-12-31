# Handoff: `BIN_EXEC` output capture — U1 + U2 done, U3–U5 remain

**Date**: 2026-12-14
**Branch**: `exec/bin-exec-stdio-redirect` (off `main` @ `b8fee2c`)
**Requirements**: `docs/superpowers/requirements/2026-12-14-bin-exec-stdio-redirect-requirements.md` (frozen, + amendment A1)
**Design**: `docs/superpowers/specs/2026-12-14-bin-exec-output-capture-design.md` (rev 8)
**Plan**: `docs/superpowers/plans/2026-12-14-bin-exec-output-capture-plan.md` (rev 5)

## 0. TL;DR

| Fact | State |
|---|---|
| Branch | `exec/bin-exec-stdio-redirect`, tree clean |
| Commits | 9 (4 code/docs, 5 gate revisions) |
| U1, U2 | **done and committed** |
| U3, U4, U5 | **not started** |
| `make check` | **green — 6575 examples, 0 failures, 44 pending; hlint No hints** |
| PR | none opened |

The feature: `BIN_EXEC` can write a command's stdout/stderr to a generated file
in `<workdir>/tmp/` and report the file's name and size, instead of returning
output inline and consuming the context window.

**Important correction to an earlier verbal report.** I reported "24
pre-existing failures" mid-session. That was `cabal test` run *outside* the Nix
shell. Inside `nix develop`, `make check` is **0 failures**. Also, `nix develop`
briefly failed with `the group 'nixbld' does not exist`; that was transient — it
works now. Always use `make check` / `make lint`, never bare `cabal`, or you
will measure the wrong thing.

## 1. What is committed

### The documents (the review trail is the valuable part)

`c89740a` requirements + design → then five revisions, each recording what a
review round caught:

| commit | what it fixed |
|---|---|
| `b7bc238` | plan rev 2 + **amendment A1** (operator-approved) |
| `297b1ee` | plan rev 3 (call-site table was missing `BinSpec.hs`) |
| `542ac7c` | plan rev 4 + design rev 7 (name scheme had no owner; local `tmp/` creation absent) |
| `06bad04` | plan rev 5 + design rev 8 (`renderCapture` had no owner; `Eq`/`Show` over `IO Text` cannot compile) |

### `e351121` — U1, the pure capture vocabulary

`src/Seal/Tools/Exec/Capture.hs`: `CaptureOutput` (five values, unknown **refused
not coerced**), `captureBaseName` (`out-`/`err-`/`output-<token>.log`),
`relativizeCapturePath` (with a deliberate absolute-path fallback and a segment
boundary), `renderCapture` (all five frozen reply examples exactly),
`CaptureSpec`/`CaptureResult`/`ExecOutput`, `parseCaptureOutput`, `resolveToken`.

`test/Seal/Tools/Exec/CaptureSpec.hs` — 28 examples.

Two bugs the RED phase caught: path segments assembled in reverse; and a
**vacuous combined-mode guard** (comparing `crOut` to `crErr`, which can never be
equal when the paths differ — it passed under the exact mutation it existed to
catch).

### `ec97b12` — U2, local capture + the `Maybe Handle` generalization

- `Proc.hs`: `withManagedProcess`'s stdout/stderr became `Maybe Handle`. **This
  is forced, not chosen**: combined capture needs one stream shared by both fds,
  `CreateProcess` has no `dup2`, so the child must be handed a caller-opened
  handle — which the old signature rejected with `error`. Cleanup closes only
  what it owns. All six call sites updated; `runRealStream` needed an adapter.
- `UntrustedIO.hs`: the three exec methods carry `CaptureSpec` and return
  `ExecOutput`. Local capture implemented:
  - `CaptureStdout`/`Stderr`/`Both` — the child writes through a **dup** of our
    file; the original is retained and the path is stat'ed after the child exits.
  - `CaptureBothCombined` — **one pipe**, write end dup'd to both fds, read end
    streamed to the file and counted.
  - `<workdir>/tmp` created **before** resolving the file (the validator fails on
    a missing parent).
  - `O_CREAT|O_EXCL|O_NOFOLLOW` at `0600`; a collision is a **refusal**
    (amendment A1).
  - `stdin_file` resolves against the workdir, must be a regular file.
- `test/Seal/Tools/Exec/CaptureLocalSpec.hs` — 18 examples.

Three silent bugs the tests caught: sizes read **before** `waitForProcess`
(every capture reported 0 bytes); `hFileSize` on the retained handle **throws**
(hence stat'ing the path); `stdin_file` opened relative to the process cwd.

### 1.1 A process lesson worth keeping

Three of my mutation checks reported "0 failures" and I nearly recorded them as
passing. The cause was a Python `assert` that failed *after* printing, so the
mutation was never applied and I was testing the unmutated build. When the
combined-mode mutation was re-done properly, the test failed as designed.

**Rule:** after applying a mutation, verify it is present (`grep` the marker)
before trusting the result. This is the same failure class as the vacuous test
in U1 — a check that cannot fail is decoration.

## 2. What remains

### U3 — the opcode (`src/Seal/ISA/Ops/Bin.hs`) — **next, and it is the visible one**

The unit where a user first sees this work. Currently every call site passes
`noCapture` and unwraps `eoInline` — see `Bin.hs:153, 208, 223, 248-249, 276,
291, 305, 320, 334` (thirteen sites).

1. **Schema** (`binExecSchema`, `Bin.hs:159`): add `capture_output` with
   `"enum"` of exactly the five values, and `stdin_file`. Give `capture_output`
   the description telling the model to read the file with `FILE_READ` **and pass
   the same `machine`** if it used one. Add a clause to `uoDesc` (`Bin.hs:91`).
2. **Authorize** (`uoAuthorize`, `Bin.hs:95`): `parseCaptureOutput` must reject
   an unknown value; `stdin_file` must pass the lexical validators. Both
   `Left`, before dispatch.
3. **Run**: build a `CaptureSpec` from the args, thread it through **whichever**
   exec method routing picks (routing must not change — see design §2.0), and
   render. `eoInline` already carries the final text, so `uoRun` must **not**
   re-render a successful reply or the exit-code line doubles.
4. **Tests** (`BinSpec.hs`): schema keys + enum from decoded JSON; the five
   frozen reply strings; requirement 12 with capture **ON** (routing still
   reaches the credentialed arm *and* the env extras still carry the token);
   requirement 13 both halves (absent arguments ⇒ byte-identical output
   including the 50 KB truncation marker; `stdin_file` with `capture_output:
   none` likewise).

### U4 — the remote arm (`UntrustedIO.hs`, remote constructor; + `CaptureRemoteSpec.hs`)

`remotePlain` (`UntrustedIO.hs:923`) currently **refuses** capture with
`"remote output capture is not implemented yet"`. Replace it with the one-SSH-call
protocol (design §5.2). The canonical inner-payload prefix, in order:

```sh
cd -- "$ROOT" && [ "$(pwd -P)" = "$ROOT" ]
  && <stdin_ok>                                        # only with stdin_file
  && cd -- "$ROOT/tmp" && [ "$(pwd -P)" = "$ROOT/tmp" ]
  && umask 077
  && set -C
  && { read -r K; export K; }                          # credential arms only
  && { ( cd -- <cwd> && exec <cmd> ) > <out> 2> <err>; rc=$?; }
  && { printf 'seal-capture status=ok code=%s out=%s err=%s\n' "$rc" "$o" "$e"; }
```

Points that are load-bearing and were each verified with a live experiment:

- `set -C` must be **in the shell that redirects** — it does not cross a nested
  `sh -c` (broken form silently clobbers).
- `umask 077` beside it, or the file is `0644`.
- `mkdir -p` before the `cd`; it does **not** refuse a symlinked `tmp/`, hence
  the `pwd -P` identity check.
- The command runs in a **subshell** so `cwd:` survives; the flat form silently
  ran in `tmp/`.
- `out=`/`err=` with `-1` for not-captured — one line carries both sizes.
- A collision reports `status=collision`, **never** a size (a stale file would
  otherwise be measured as this call's output).
- Paths are quoted at **two** boundaries: `shellQuote` per token for the inner
  shell, then the whole payload escaped for the outer `sh -c`. Dropping the inner
  one leaks the PAT — the design has the reproduction.
- Every ssh call goes through `sshExecArgv` (host-key pinning unchanged).

Tests: exact composed string; `cwd:` survives; collision; symlinked `tmp/`;
symlinked/FIFO/missing/`../../etc/passwd` `stdin_file`; a hostile `stdin_file`
(`x; $(…)`, unbalanced quote, newline) yields a dead command with **no token in
the output**; remote capture files are `0600`; remote paths come back
workdir-relative.

### U5 — docs (`config/skills/core/seal-usage.md`)

Document `capture_output` and `stdin_file`, plus: `SHELL_EXEC` already does
`> file`, so reach for capture on `git`/`gh` (where `SHELL_EXEC` gets no
credentials), and pass the same `machine:` when reading a captured file.

### Then

- `make check` green; the **full** suite, not just new specs.
- Mutation-check the four assertions that pass vacuously if written naively:
  the size assertion, the empty-stream test, the `set -C` assertion (a prefix
  substring passes on the broken form), and the collision test.
- **A human must run a capture** before the PR is marked ready (repo rule): a
  `git` call with `capture_output: "stdout"`, read the file back with
  `FILE_READ`, plus one remote-machine capture.
- PR with `Closes #NN` if an issue is opened; none exists yet (operator chose to
  track in-session).

## 3. Traps

1. **Use `make check` / `make lint`, not bare `cabal`.** The Nix shell matters;
   bare `cabal test` reports 24 extra failures that are not real.
2. **Do not "correct" the verified facts** in the plan's starting-facts table
   (design rev 8 §4 and plan §"Starting facts"). Each was reproduced with a live
   experiment; two of them contradict what a review agent asserted in writing.
3. **`CaptureSpec` must not gain an `IO` field.** An earlier shape
   (`csNewToken :: IO Text`) cannot compile with `deriving (Eq, Show)` — no
   `Eq (IO a)`/`Show (IO a)` in `base`. Hence `csToken :: Maybe Text` (a test
   seam; `Nothing` ⇒ the executor calls `generateToken 4`).
4. **`hFileSize` on the handle you gave `createProcess` throws** — it is closed
   in the parent. Stat the path, after `waitForProcess`.
5. **Scope is frozen.** Amendment A1 (a collision is refused, not retried) was
   approved by the operator and is recorded in
   `...-requirements-amendments.md`. Do not re-litigate it, and do not add
   `tmp/` cleanup, `.gitignore` changes, `SHELL_EXEC` changes, or a caller-chosen
   output name — all are explicitly out of scope.

## 4. If you resume

```bash
cd seal-harness                       # workdir-relative; branch already checked out
git log --oneline -4                  # expect 743168c at the tip
nix develop --command make check      # expect: 6575 examples, 0 failures; No hints
```

Then implement U3, U4, U5 in that order (U3 is independently useful and
testable; U4 depends on nothing in U3 but is the harder half).

The plan's unit definitions are current — U1 and U2 are marked **STATUS: DONE**
with their commit hashes and test counts.
