# Secrets in agent transcripts — Requirements

**Status**: approved (2026-12-14, operator). Defaults taken: (1) no automatic
scrub of old transcripts; (2) #384 web `raw` field out of scope; (3) `name`
survives redaction; (4) `BIN_EXEC`/`gh` output out of scope.
**Branch**: `security/redact-secret-args-child-381`
**Scope**: A secret that an agent handles (`SECRET_MANAGE get` or `put`) must
not be readable in cleartext from any transcript an operator or an agent can
read back.

> **Decided: the placeholder carries the key NAME, never the vault path.**
> Redaction is intentionally lossy — there is no way to recover the value
> from a transcript. "Which secret was it" is answered by the surviving
> `name`, and "what was its value" by an authorised `SECRET_MANAGE get
> name=…`, which goes through the capability and audit gate. That is the
> reconstruction path on purpose: a transcript that could decrypt itself
> would be a decryption oracle for anyone who can read the file, which is
> the exact class of bug this change removes.

> **What this document is.** The operator's review surface: complete
> user-facing behaviour, nothing else. ~2 minutes to review.

---

## Behaviour

There is one rule, and it applies to every agent session — the session you are
talking to *and* every sub-agent it spawns:

| The agent does | Before | After |
|---|---|---|
| `SECRET_MANAGE get name=GH_TOKEN` | the vault value appears in the session transcript | `{"action":"get","name":"GH_TOKEN"}` in the call, `<redacted:secret>` in the result |
| `SECRET_MANAGE put name=GH_TOKEN value=ghp_…` | the secret appears in the call's argument | `{"action":"put","name":"GH_TOKEN","value":"<redacted:secret>"}` |
| `SECRET_MANAGE delete` / `list` | unchanged | unchanged (neither carries a secret) |
| any other opcode (`SHELL_EXEC`, `FILE_READ`, …) | recorded verbatim | **unchanged, still recorded verbatim** |

A session's transcript must therefore never contain a vault plaintext from
either direction, whether the session is the one the user started or one an
agent started.

## What the user sees

In the web transcript view of a session that read a secret:

```
SECRET_MANAGE  {"action":"get","name":"GH_TOKEN"}
               <redacted:secret>
```

In the same session's `conversation.jsonl` on disk:

```json
{"content":[{"forId":"tc1","isError":false,"parts":["<redacted:secret>"],"tag":"CbToolResult"}],"role":"User"}
```

In the web transcript view of a session that stored one:

```
SECRET_MANAGE  {"action":"put","name":"GH_TOKEN","value":"<redacted:secret>"}
               stored
```

A sub-agent's session shows the same thing as its parent's. The value is
absent in both.

## Constraints

- **Non-secret opcodes are untouched.** `SHELL_EXEC`'s command, `FILE_READ`'s
  path, and every tool's output that is not a vault secret stay legible. The
  transcript is how a reviewer sees what the agent actually ran; redacting it
  wholesale would destroy that and is not a fix.
- **The audit trail survives.** After redaction a transcript still says *which*
  action ran and *which* key it touched. `<redacted:secret>` replaces the
  value, never the whole call.
- **Fail closed on unknown fields.** A field of a secret opcode's argument that
  is not one of the audited ones (`action`, `name`) is redacted, so a field
  added to `SECRET_MANAGE` later — or one a model invents — cannot silently
  become a new leak.
- **A value in the wrong field is still redacted.** A model that types the
  secret into `action` or `name` does not get it persisted merely because that
  field is on the audit allow-list: `action` must be one of the four
  `SECRET_MANAGE` actions, and `name` is length-bounded.
- **No new write path is introduced.** This removes secret material from
  writes that already happen; it does not add a store, a file, or a network
  call.

## Out of scope

Explicitly not this feature's problem, so review findings cannot add them:

1. **Secrets already on disk.** Transcripts written before this change still
   contain whatever went through them. This change stops new writes; it cannot
   unwrite old ones. **Operators should rotate any secret stored through an
   agent before this lands.**
2. **Secrets the model echoes into its own prose.** If a model repeats a value
   in `CbText` or in a session description, that is not a `SECRET_MANAGE`
   block and is not redacted. Value-based scrubbing of arbitrary text is a
   different and much larger problem (issue #127).
3. **`BIN_EXEC`/`gh` output that echoes a token.** Those results are not in
   `secretOpcodes`.
4. **The web transcript endpoint's `raw` field** for *pre-existing* leaked
   lines (issue #384). Note this one needs a decision — see the flagged
   issues.
5. **`SESSION_MANAGE search`'s own secret scan** (`Search.hs:288`). Verified:
   it reads the module-level `secretOpcodes` constant, not the registry, so
   it never consults the empty child handle and is NOT affected by this bug.
   It redacts results only, so a `put` argument is visible to search in any
   session; that is #381's scope, covered by Done-when 2.

## Done when

1. A `SECRET_MANAGE get` by a **sub-agent** leaves no vault value in that
   child session's `conversation.jsonl`.
2. A `SECRET_MANAGE put` by a **sub-agent** leaves no secret value in that
   child session's `conversation.jsonl`.
3. The same two hold for a **parent** session (the behaviour #381 asks for and
   that this branch also implements, since #383 is being closed unmerged).
4. A non-secret opcode's argument and result are still recorded verbatim, in
   both parent and child sessions.
5. `SESSION_MANAGE get` renders `<redacted:secret>` instead of the value, for
   parent and child sessions alike.
6. The audit fields (`action`, `name`) survive in every case above.
7. `make check` is green, and a real session run shows the redaction on disk.

## Notes for the design phase

Facts the design should not have to rediscover. **Not requirements.**

- The root cause is one unset field: `IndexedTranscriptState.itsSecretOpsRef`
  starts as `Set.empty` (`Transcript.hs:546`), `itwSetSecretOps` sets it, and
  only `TurnEngine.hs` (892, 1423) calls it. `Delegation/Worker.hs:362` opens
  the child handle and never sets it.
- The child's registry *does* include `secretManageOp`
  (`TurnEngine.hs:~1801`), and `childBlocklist` does not remove it — so
  children genuinely can reach the opcode.
- The redaction itself (`redactMessages`) already handles tool **results**;
  #383 (closed) added tool-**argument** redaction via `redactToolInput` /
  `redactSecretInput`. That work is being reimplemented here from the diff,
  not cherry-picked (the branch is from a fork, `CONFLICTING`, and its author
  asked to wait for review).
- `redactMessages` is both the write-path and the read-path redactor
  (`Seal.ISA.Ops.Session.redactWindowedRead`), which is why fixing the opcode
  set fixes `get` and the on-disk file together.
