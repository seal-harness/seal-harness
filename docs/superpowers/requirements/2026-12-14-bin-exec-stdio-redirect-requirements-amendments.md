# Requirements amendments — `BIN_EXEC` output capture

Appended to `docs/superpowers/requirements/2026-12-14-bin-exec-stdio-redirect-requirements.md`.
That document is frozen; a change to it is recorded here with its approval, and
the frozen body is edited only to point at the amendment.

---

## A1 — a name collision is refused, not retried

**Approved**: 2026-12-14 by the operator, in response to a plan-review-gate
finding.

**Original text** (Constraints, and Done-when 10): "a collision yields a new
name, never a clobbered file."

**Why it changed.** The design review concluded that the second half of that
sentence is the guarantee and the first half is a strategy that weakens it.
Containment never rested on the token: `O_EXCL` (local arm) and `set -C` (remote
arm) make a clobber impossible regardless of the name, so the only thing a retry
can achieve is giving a racing process repeated attempts within a single call. At
8 hex characters a collision cannot be an accident — it means someone is racing
or guessing.

**What changed.** A collision on a generated name is a **refusal with a clear
error naming the argument**. The generated name is not re-drawn and the call is
not retried.

**What did not change.**

- Nothing is ever overwritten, on either arm.
- The file is still created exclusively (`O_EXCL` / `set -C`).
- The reply still names the generated file and its size on success.
- Done-when 10 still requires "never overwrite an existing file" and "always
  resolve inside `<workdir>/tmp/`".

**Consequence a reviewer should not re-open.** A colliding call returns an error
instead of a file. This is the approved behaviour, not a defect.
