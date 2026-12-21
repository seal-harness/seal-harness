# Requirements amendments — what counts as a failed tool call

Appended to `docs/superpowers/requirements/2026-12-16-tool-call-status-requirements.md`.
That document is frozen; a change to it is recorded here with its approval, and
the frozen body is edited only to match, marked with the amendment.

---

## A2 — a non-zero exit code is not a failed tool call

**Approved**: 2026-12-19 by the operator, after reading
`docs/superpowers/specs/2026-12-19-tool-failure-classification-research.md`.

**Original text** ("Which calls are counted", and Done-when 5):

> **Succeeded** means the call returned a result that is not an error — the
> same judgement the transcript's step rows already show, so a command that
> exited non-zero counts as a failure exactly as it does in the transcript.
>
> **Failed** means the call's result was an error, the command exited
> non-zero, the call was denied, or the call was blocked by the repeat
> detector.
>
> 5. A command that exited non-zero counts as a failure, matching the transcript.

**Why it changed.** A tool's exit status is not its success. `grep` exits 1
when nothing matched; `diff` exits 1 when files differ; `git diff` exits 1
when there are changes; `test` exits 1 when the condition is false. All of
those are the tool doing its job and telling the model something. The old rule
counted every one of them as a failure.

Measured on the operator's 460 local sessions (103 709 tool results): 8 394
calls were counted as failures, and **999 of them (11.9 %)** were a benign
exit code — 704 `grep`/`rg` calls that found nothing, plus 295 `SEARCH_FILES`
calls that found nothing.

The same rule was wrong for the model as well as for the figure: 27 % of
non-zero exits carry no output at all, so the model's whole view of the call
was the string `[exit code: 1]`.

**What changed.**

- **The verdict is the result's error flag, and only that.** A call is
  *failed* when the tool could not do its job — it was denied, blocked by the
  repeat detector, timed out, interrupted, or could not start. A command that
  ran and exited non-zero is a **success**: it ran, and the exit code is
  information for the model.
- **126 and 127 are failures.** Those two codes are the shell reporting that
  it never got as far as running anything ("not executable", "command not
  found"), so the *tool* is what failed. Every other code is the command's own
  answer.
- **The exit code stays visible to the model**, as the trailing
  `[exit code: N]` line it already saw. When the code's meaning is not "the
  command failed" — `grep`'s 1, `diff`'s 1, `curl`'s timeouts — a one-line
  note now precedes it, so a model does not have to know the convention to
  read it.
- **A search that finds nothing says so.** `SEARCH_FILES` returns
  `No matches found` instead of a bare exit code, and records a result count
  of `0` (it previously recorded `2`, counting the annotation's own lines).
- **The status-bar figure changes meaning**: `Tools ✓ 33, ✗ 1` is now "33
  calls did their job, 1 tool could not run", not "33 commands exited 0".

**What did not change.**

- Which calls are counted: every tool call the agent made and got an answer
  for, except `ASK_HUMAN`, `SHOW_HUMAN`, and a call that never came back.
- Every constraint: whole session, from the gateway, no extra read, an older
  gateway shows nothing, nothing secret recorded.
- The wire: `SessionInfo.toolCalls` still carries `{ok, failed}` as integers.
- **No stored migration.** Sessions recorded before this change keep the
  figures they recorded; nothing is backfilled.

**Done-when, restated.** (Replaces item 5; the other items stand.)

5. A command that exited non-zero counts as a **success** — the command ran,
   and the tool call did its job. Only a call whose tool could not run
   (denied, blocked, timed out, interrupted, or exit code 126/127) counts as a
   failure.
