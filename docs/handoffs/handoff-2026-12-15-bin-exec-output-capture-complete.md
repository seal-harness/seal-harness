# Handoff: `BIN_EXEC` output capture — U1–U5 done, PR pending a human run

**Date**: 2026-12-15
**Branch**: `exec/bin-exec-stdio-redirect` (off `main` @ `b8fee2c`)
**Requirements**: `docs/superpowers/requirements/2026-12-14-bin-exec-stdio-redirect-requirements.md` (frozen, + amendment A1)
**Design**: `docs/superpowers/specs/2026-12-14-bin-exec-output-capture-design.md` (rev 8)
**Plan**: `docs/superpowers/plans/2026-12-14-bin-exec-output-capture-plan.md` (rev 5, all five units marked DONE)

## 0. TL;DR

| Fact | State |
|---|---|
| Branch | `exec/bin-exec-stdio-redirect`, tree clean |
| U1–U5 | **all done and committed** |
| `make check` | **green — 6634 examples, 0 failures, 44 pending; hlint No hints** |
| Feature run end to end | **yes, locally** — see §3 |
| Feature run on a remote machine | **no** — still needed before the PR |
| PR | **none opened** (repo rule: a human must run it first) |

The feature: `BIN_EXEC` can write a command's stdout/stderr to a generated file
in `<workdir>/tmp/` and report the file's name and size, instead of returning
output inline and consuming the context window. On both the local and the
remote arm.

**Reminder that still applies.** Use `make check` / `make lint`, never bare
`cabal`: outside the Nix shell the suite reports failures that are not real.
And do **not** run two builds at once in one workdir — two of my backgrounded
runs collided in `dist-newstyle` (`renameFile: … does not exist`) and produced a
convincing but meaningless "24 failures" log. That is the `cabal`-outside-Nix
trap wearing a different hat.

## 1. What is committed

| commit | unit | what |
|---|---|---|
| `e351121` | U1 | the pure capture vocabulary (types, names, token, `renderCapture`, relativizer) |
| `ec97b12` | U2 | the three exec methods carry `CaptureSpec`; local capture by streaming |
| `5460f61` | U3 | the opcode: schema, authorize, thread the spec, and do not re-render |
| `c363b6f` | U4 | the remote arm: one SSH call, status protocol, in-shell guards |
| `37bccab` | U5 | `capture_output` / `stdin_file` in `config/skills/core/seal-usage.md` |

Plus the earlier documents and five gate revisions (`c89740a` … `06bad04`) and
the two prior handoffs.

### U3 and U4 in one line each

**U3** adds `capture_output` and `stdin_file` to `binExecSchema`, validates both
at `uoAuthorize` (an unknown value is refused with the frozen sentence, never
coerced), re-validates defensively in `uoRun`, builds a `CaptureSpec` and
threads it through whichever exec method routing already picked, and emits
`eoInline` **verbatim** — the executor has already rendered, so re-rendering
would double the `[exit code: N]` line. Six repeated `case res of` blocks
collapsed into `plainResult` for that reason.

**U4** replaces `remotePlain`'s blanket refusal with one SSH call whose prefix,
in order, is: `mkdir -p tmp` → `cd` + `pwd -P` (workdir) → in-shell `stdin`
guard → `cd` + `pwd -P` (`tmp/`) → `umask 077` → `set -C` → collision check on
**both** names → the command in a **subshell** → `wc -c` on each captured file →
a `seal-capture status=…` line on the outer stdout.

## 2. What the four mutation checks caught

The plan named four assertions that pass vacuously if written naively. All four
were checked, plus two more:

| assertion | mutant | result |
|---|---|---|
| `set -C` position | moved inside the subshell | **first version PASSED** — see below |
| reported size | a constant | fails ✅ |
| collision | guard removed | fails ✅ |
| empty stream | 0 ⇒ "not captured" | fails ✅ |
| `stdin` guard | no-op | the FIFO test **hangs** (unbounded read) ✅ |
| `tmp/` identity | `pwd -P` checks dropped | symlinked-`tmp/` test fails ✅ |

**The `set -C` near-miss is the lesson.** My first assertion searched for
`set -C` before `> out-…` and passed on the mutant, because moving `set -C` into
the subshell (beside `exec`) leaves it textually earlier. This is precisely the
"a check that cannot fail is decoration" failure the U1 notes record, in a new
costume. The test now asserts position relative to the **subshell opening**,
because the subshell is what the redirect wraps.

**Rule, restated:** after applying a mutation, `grep` for the marker before
trusting the result. I did this every time after the first, and it caught two
mutants that had silently failed to apply.

## 3. What was run for real

`make check` green is not "a human ran it". Three real runs were done through
the real opcode against the real local executor:

1. **A 5000-line capture.** `sh -c 'for i in $(seq 1 5000); do echo line-$i; done'`
   with `capture_output: stdout` ⇒
   `[stdout → /private/tmp/e2e-capture/tmp/out-6ec0023e.log, 48893 bytes]` /
   `[exit code: 0]`. The file is on disk, 48893 bytes, mode **0600**, first
   line `line-1`, last `line-5000`, and it is past the 50 KB inline cap.
2. **A failing capture.** `echo OUT-LINE; echo BAD-DIAGNOSTIC >&2; exit 3` with
   `stdout` captured ⇒ the diagnostic stays **inline**, exit 3 reported. (The
   doubled blank line in that reply was checked against the non-capture path
   and is **pre-existing** in `formatExitResult`'s shape, not introduced here.)
3. **An invalid value.** `capture_output: "all"` ⇒ refused with
   `BIN_EXEC: capture_output must be one of none, stdout, stderr, both, combined (got "all")`,
   and the command did not run.

**One thing the local run exposed, and it is correct but worth knowing.** The
reported path came back **absolute** (`/private/tmp/e2e-capture/tmp/out-….log`)
rather than `tmp/out-….log`, because the temp dir I used is a symlink
(`/tmp` → `/private/tmp`) and `relativizeCapturePath` returns the absolute path
rather than inventing a relative one it cannot verify — the documented
fallback. In a real session workdir the path is `tmp/out-….log`, as the frozen
examples show. Do not "fix" this; the fallback is deliberate (design §2.1).

## 4. What remains before the PR

1. **A human must run a remote-machine capture.** The local arm is verified; the
   remote arm is covered by 92 tests including real-shell execution of the
   composed command, but nothing here has touched a second machine. Specifically
   worth doing: a `git` call with `capture_output: "stdout"` on a `machine:`
   call, then the same `machine:` on `FILE_READ`, confirming the file is on that
   machine and the path is workdir-relative.
2. **Then the PR.** No issue exists; the operator chose to track in-session, so
   no `Closes #NN`. Mark ready only after step 1.
3. Optional: the plan's "Starting facts" table and the design's §5.x
   measurements are unchanged and still correct — nothing in U3–U5 contradicted
   them. Do not "correct" them from memory.

## 5. Traps (unchanged, plus one)

1. **`make check` / `make lint`, never bare `cabal`.**
2. **Do not run two builds in one workdir** (new): they collide in
   `dist-newstyle` and produce a fake failure count.
3. **`CaptureSpec` must not gain an `IO` field** — `Eq`/`Show` would break.
4. **`hFileSize` on the handle given to `createProcess` throws** — stat the path.
5. **Scope is frozen.** No `tmp/` cleanup, no `.gitignore` change (capture files
   are already ignored by `*.log`), no `SHELL_EXEC` change, no caller-chosen
   name, no retry on collision (A1).
6. **`relativizeCapturePath`'s absolute fallback is not a bug** (§3 above).
