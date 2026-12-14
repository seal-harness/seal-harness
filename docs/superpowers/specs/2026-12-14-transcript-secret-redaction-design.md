# Transcript secret redaction — Design

**Requirements**: `docs/superpowers/requirements/2026-12-14-transcript-secret-redaction-requirements.md` (frozen 2026-12-14)
**Branch**: `security/redact-secret-args-child-381`
**Issues**: #381 (argument leak), child-session result leak
**Supersedes**: PR #383 (closed unmerged — fork branch, `CONFLICTING`, author awaiting review)

---

## 1. The problem, precisely

`SECRET_MANAGE` moves a secret through a tool call in one of two places:

| direction | where the secret rides | block |
|---|---|---|
| `get` | the result the opcode returns | `CbToolResult` parts |
| `put` | the argument the model supplies | `CbToolUse.cbInput` |

`redactMessages` (`Handles/Transcript.hs:746`) already redacts the **result**
arm. It does so only when the transcript handle's `itsSecretOpsRef` is
non-empty, because that set is what identifies which tool-call ids to blank.

That ref starts empty:

```haskell
-- Transcript.hs:546
secretOpsRef <- newIORef Set.empty
```

and is filled by `itwSetSecretOps`, which has exactly two callers — both on the
**parent** turn path:

```haskell
-- TurnEngine.hs:892 and :1423
itwSetSecretOps tHandle (ISA.secretOpNames isaReg)
```

The delegation worker opens a child transcript and never sets it:

```haskell
-- Delegation/Worker.hs:362
withIndexedTranscript childDir $ \childTHandle -> do
```

**So for every sub-agent `secretOps = {}`, and redaction is a no-op.** Children
*can* reach the opcode — `buildChildRegistryAdapter` registers `secretManageOp`,
and `childBlocklist` does not remove it. Both directions therefore leak into
the child's `conversation.jsonl`, which the committed RED specs demonstrate:

- `get` → `"parts":["CANARYvaultplaintextDONOTPERSIST"]`
- `put` → `"value":"CANARYargumentplaintext"`

Separately, the **argument** arm is missing for *every* session, parent
included — that is #381, and it is why the parent path leaks `put` values even
with the set correctly populated.

## 2. Two defects, one rule

1. **Missing rule**: `redactMessages` has no `CbToolUse` case, so a secret
   opcode's argument is always written verbatim. (#381)
2. **Missing wiring**: the child handle's secret-op set is never populated, so
   even the rule that exists does nothing for sub-agents.

The design keeps these separable: fix the rule (1), fix the wiring (2). A test
can hold one fixed and the other broken, which is how each is proved
independently.

## 3. The rule

`redactMessages` gains a `CbToolUse` arm. A secret opcode's argument is passed
through a new exported pure function:

```haskell
-- Seal.Handles.Transcript
redactToolInput :: Set OpName -> OpName -> Value -> Value
redactToolInput secretOps name input
  | name `Set.member` secretOps = redactSecretInput input
  | otherwise                   = input

redactSecretInput :: Value -> Value
```

`redactSecretInput` is an **allow-list**, not a deny-list:

| field | survives when |
|---|---|
| `action` | its value is one of `get` / `put` / `delete` / `list` |
| `name` | it is a string of at most 128 chars |
| anything else | **never** — becomes `<redacted:secret>` |
| a non-object argument | replaced whole (a bare string could be the secret) |

Why allow-list: a deny-list on `value` means the *next* field added to
`SECRET_MANAGE` — or invented by the model — silently becomes a new on-disk
leak. Failing closed is the only version whose correctness does not decay.

Why validate `action` and bound `name`: the allow-list names *fields*, and a
model that types the secret into `action` would otherwise be persisted simply
because that field is trusted. The enum check and the length bound make the
surviving values provably not-secret by shape.

Placing this in `redactMessages` rather than at each call site matters: that
function is **both** the write-path redactor (`withIndexedTranscript`) and the
read-path redactor (`Seal.ISA.Ops.Session.redactWindowedRead`, used by
`SESSION_MANAGE get`). One rule therefore covers the file, the read-back and
the web-reconstructed view.

## 4. The wiring

In `Delegation/Worker.hs`, immediately after `childReg` is built and before the
first turn:

```haskell
  childReg <- dwdChildRegistry deps ...
  itwSetSecretOps childTHandle (ISA.secretOpNames childReg)
```

`childReg` is in scope and is the **right** set, not a constant: it is the
opcode list that child actually has. A child whose def allow-list excludes
`SECRET_MANAGE` is not handed a tool it does not have, and a future second
secret-producing opcode needs no change here.

### 4.1 Preventing the recurrence

The bug is a *wiring* bug, so the design must make the unwired state
unrepresentable rather than merely fixed. Two candidate mechanisms:

- **(A) Set it inside `withIndexedTranscript`.** It could take the secret-op
  set as a parameter instead of exposing `itwSetSecretOps`. Correct by
  construction, but every one of the ~12 call sites must pass a set, and the
  ones that genuinely have no registry (Stop, Model, InFlight, tests) would
  pass `Set.empty` — which re-creates the same silent default.
- **(B) Keep the IORef, and add a test that enumerates call sites.** Cheap, but
  the guarantee is a test, not a type.

**Decision: (B), plus a named regression test per path.** (A) does not remove
the failure mode — it relocates it to a default argument whose empty value is
indistinguishable from "no secrets here". The honest invariant is "every
handle that can run a turn is given the turn's registry", and (B) states it as
a test: drive a real child turn and assert no plaintext on disk. That test
fails if the wiring is ever removed, which is what actually matters.

### 4.2 Second copy: the debug request log

`appendDebugRequest` (`Agent/Loop.hs`) writes the full request to
`requests.jsonl` when the debug flag is on, including every earlier tool-call
argument. It gains the secret-op set so it writes the redacted form. The child
worker passes `Nothing` for both debug paths today, so this is parent-only, but
it must not be the one copy that survives a future child-debug flag.

### 4.3 Third copy: gate evidence

`recordApprovalEvidence` / `recordDenialEvidence` put the tool input into
`entries.jsonl`. For a secret opcode that is another cleartext copy, so both go
through `redactToolInput`. Latent today (`SECRET_MANAGE` is Trusted and the
gate only runs for Untrusted opcodes); the regression test stands an
*untrusted* opcode named `SECRET_MANAGE` in a test registry to pin it.

## 5. What this design does NOT do

Per the frozen requirements' *Out of scope*:

- No scrub of transcripts already written. (Requirement 1)
- No value-based scrubbing of model prose / descriptions. (Requirement 2, #127)
- `BIN_EXEC` / `gh` result redaction. (Requirement 3)
- The web endpoint's `raw` field for pre-existing lines. (Requirement 4, #384)

`Seal.Session.Search` was investigated and is **not** affected: it scans the
module-level `secretOpcodes` constant rather than a registry, so the empty
child handle never reaches it.

## 6. Files touched

| file | change |
|---|---|
| `src/Seal/Handles/Transcript.hs` | new `CbToolUse` arm in `redactMessages`; export `redactToolInput`, `redactSecretInput`, `redactedSecretPlaceholder` |
| `src/Seal/Agent/Runtime/Delegation/Worker.hs` | call `itwSetSecretOps childTHandle (secretOpNames childReg)` |
| `src/Seal/Agent/Loop.hs` | `appendDebugRequest` takes the secret-op set; gate evidence redacts via `redactToolInput` |
| `test/Seal/Agent/Runtime/Delegation/WorkerSpec.hs` | the two RED specs already committed |
| `test/Seal/Handles/TranscriptSpec.hs` | rule-level specs: argument redaction, allow-list, fail-closed shapes |
| `test/Seal/Agent/LoopSpec.hs` | debug-log and gate-evidence specs |
| `CHANGELOG.md` | the user-visible statement incl. "rotate secrets stored before this" |

No new module, no new dependency, no new file path, no change to the trust
boundary. Nothing here reads or writes `~/.seal/`.

## 7. Test plan

Every claim has a test that fails without the change.

**Rule (`TranscriptSpec`)** — pure and file-level:
1. A secret opcode's `put` argument is written with the value replaced and
   `action`/`name` intact.
2. Every non-audit field is replaced regardless of JSON shape (nested object,
   array, number) — the fail-closed property.
3. A non-object argument is replaced whole.
4. An `action` outside the enum is redacted.
5. A `name` over the bound is redacted.
6. A **non-secret** opcode's argument passes through byte-identical.
7. *QuickCheck*: for any `Value`, `redactSecretInput` output contains none of
   the input's string leaves that were not on the allow-list. This is the
   property that makes the allow-list claim general rather than a list of
   examples.

**Wiring (`WorkerSpec`)** — already RED:
8. Child `get` leaves no vault value in the child's `conversation.jsonl`.
9. Child `put` leaves no argument value there.
10. Both keep `action` and `name`.

**Read path (`SessionSpec`)**:
11. `SESSION_MANAGE get` over a transcript containing a `put` renders
    `<redacted:secret>`, for a parent and a child.

**Other copies (`LoopSpec`)**:
12. `appendDebugRequest` writes the redacted argument.
13. Gate evidence (`entries.jsonl`) carries the redacted input.
14. Non-secret opcodes unchanged in both.

**Invariant (property, `WorkerSpec`)** — the anti-recurrence test:
15. For a child registry containing `SECRET_MANAGE`, `secretOpNames` of that
    registry is non-empty and every secret opcode in it is redacted — i.e. the
    set the worker passes is derived from the registry it actually built, not a
    constant that could drift.

### Verification beyond `make check`

The bug is about bytes on disk, so the proof is bytes on disk. Beyond
`make check`:

- The RED→GREEN pair for specs 8–9, with the diff of the actual written
  `conversation.jsonl` before and after quoted in the PR.
- A **real session run** (`make serve`, a live agent asked to `SECRET_MANAGE put`
  then `get`), then `grep -r` the session directory for the value. This is the
  "a human has run it" evidence, and unlike #383 this environment has a working
  local path — if no provider is reachable I will say exactly which part I
  could not run rather than imply I did.

## 8. Risks

| risk | mitigation |
|---|---|
| Over-redaction breaks the transcript as a review surface | Spec 6/14 assert non-secret opcodes pass through byte-identical, and the allow-list keeps `action`+`name` |
| A future secret opcode is added and forgotten | The set is derived from the registry (`secretOpNames`), so registering the opcode is the only step needed; spec 15 pins the derivation |
| Redaction diverges between write and read path | Both go through the one function `redactMessages`; there is no second implementation to drift |
| The child worker's `childReg` differs from what `runTurn` dispatches | It is the same value passed as `aeRegistry`; spec 8–9 exercise the real path end to end |
| Old transcripts still leak | Out of scope by requirement; the CHANGELOG says "rotate any secret stored through an agent before this lands" |

## 9. Rollout

One commit per work unit, `make check` green at each. The CHANGELOG entry leads
with the user impact and the rotation instruction. PR body follows the
template, `User impact` first.
