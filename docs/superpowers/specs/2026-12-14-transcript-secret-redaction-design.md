# Transcript secret redaction — Design (revision 2)

**Requirements**: `docs/superpowers/requirements/2026-12-14-transcript-secret-redaction-requirements.md` (frozen 2026-12-14)
**Branch**: `security/redact-secret-args-child-381`
**Issues**: #381 (argument leak), child-session result leak
**Supersedes**: PR #383 (closed unmerged)
**Revision 1 → 2**: design-review gate round 1 returned CHANGES REQUIRED from all
five reviewers. The round-1 design missed three leak surfaces and got its own
anti-recurrence mechanism wrong. See §10 for the triage table.

---

## 1. The problem, precisely

`SECRET_MANAGE` moves a secret through a tool call in one of two places:

| direction | where the secret rides | block |
|---|---|---|
| `get` | the result the opcode returns | `CbToolResult` parts |
| `put` | the argument the model supplies | `CbToolUse.cbInput` |

`redactMessages` (`Handles/Transcript.hs:746`) redacts the **result** arm only,
and only when the transcript handle's `itsSecretOpsRef` is non-empty. That ref
starts empty (`Transcript.hs:546`), and the one setter, `itwSetSecretOps`, has
two callers — both on the parent turn path (`TurnEngine.hs:892`, `:1423`). The
delegation worker opens a child handle (`Delegation/Worker.hs:362`) and never
sets it, so for every sub-agent the redaction is a **no-op**. Children do have
the opcode: `buildChildRegistryAdapter` registers `secretManageOp` and
`childBlocklist` does not remove it.

The committed RED specs (`WorkerSpec`) show both directions leaking real bytes
into a child's `conversation.jsonl`:

- `get` → `"parts":["CANARYvaultplaintextDONOTPERSIST"]`
- `put` → `"value":"CANARYargumentplaintext"`

## 2. Three defects, and the surfaces the first draft missed

Review round 1 established that this is **not** two copies of a secret but
**five**, and that two of them leak on `main` today for a parent session:

| # | surface | carries | leaks today? | covered by |
|---|---|---|---|---|
| 1 | `conversation.jsonl` | arg + result | **yes** — arg in every session, result in children | §4.1 |
| 2 | `entries.jsonl` | `erMeta."input"` | **yes** — see below | §4.3 |
| 3 | `requests.jsonl` | debug request | yes, when the debug flag is on | §4.2 |
| 4 | `responses.jsonl` | debug stream events + aggregated | yes, when the debug flag is on | §4.2 |
| 5 | the gate's **confirmation prompt** | the raw input, to Telegram/Signal/web | latent (see §4.4) | §4.4 |

Surface 2 is the one the first draft got wrong. The dispatcher builds every
invocation entry with the input verbatim —

```haskell
-- Dispatch.hs:234 (and :300, :347, :376)
erMeta = Map.fromList [("op", object ["name" .= name]), ("input", input)] <> …
```

— and the writer appends the entry **unredacted**: `writeFd (itsEntriesFd st)
(encodeEntryRecordRaw entry' <> "\n")` (`Transcript.hs:400`). `redactMessages`
takes `[Message]`; an `EntryRecord` never passes through it. So a
`SECRET_MANAGE put` writes the secret to `entries.jsonl` in cleartext **today,
in a parent session**, and `branchSession` copies the prefix onward
(`Branch.hs:108-117`). The first draft treated this file as "latent today"
because the *gate* never runs for a Trusted opcode — true, but the *dispatcher*
always runs. Both reviewers were right about different sub-paths; the
dispatcher is the one that fires unconditionally.

## 3. The rule

`redactMessages` gains a `CbToolUse` arm:

```haskell
redactBlock _ (CbToolUse tcid name input) =
  CbToolUse tcid name (redactToolInput secretOps name input)

-- | A tool input on its way into any durable or rendered record.
redactToolInput :: Set OpName -> OpName -> Value -> Value
redactToolInput secretOps name input
  | name `Set.member` secretOps = redactSecretInput input
  | otherwise                   = input
```

`redactSecretInput` **constructs a new object** whose key set is a subset of
`{"action","name"}`:

| field | survives when |
|---|---|
| `action` | it is a **JSON string** exactly equal to one of `get`/`put`/`delete`/`list` |
| `name` | it is a JSON string of at most 128 chars |
| any other key | **dropped** — the key *and* its value are gone |
| a non-object argument | replaced whole (`String "<redacted:secret>"`) |

Four properties this must have, each of which round 1 found missing:

1. **The output is a fresh object.** Never overlay onto the input
   (`allowlisted <> input` with the wrong merge bias re-admits the secret).
2. **Keys are dropped, not just values.** Building the output by mapping over
   the input's `KeyMap` and keeping every key lets a model write
   `{"ghp_canary": 1}` and persist the secret *as a field name*. This was
   round-1 security finding B3 and is the reason the rule is a construction,
   not a map.
3. **`action` is compared as a JSON string, exact equality.** A non-string
   `action` (array, object, number) is not an audit value and is dropped.
4. **Total.** Every `Value` maps to a `Value`; no partial pattern match, no
   `parseMaybe`-then-fall-back-to-input (which would be fail-*open*).

`redactedSecretPlaceholder` is exported and the two existing hardcoded copies
(`Transcript.hs:774`, `Search.hs:368`) are routed through it, so a golden test
on the requirement's literal string cannot drift.

### 3.1 What the allow-list does *not* guarantee

The round-1 design claimed the surviving values are "provably not-secret by
shape". That is true of `action` (a four-value enum) and **false of `name`**: a
vault key name is any string, so a model that types a 40-char PAT into `name`
persists it. The 128-char bound stops bulk material, not a credential. This is
the frozen trade recorded in requirements decision (3) — `name` survives because
the audit must say which key was touched — and it is stated here so no later
reader inherits a false safety proof. Tightening `name` to a charset would
change what a reviewer sees and is a NEW REQUIREMENT, default declined.

## 4. The wiring — and why there is now none

Round 1's architect found the decisive flaw in the first draft's fix. The draft
planned to call `itwSetSecretOps childTHandle (secretOpNames childReg)` in the
worker. That is a *call site* that must be remembered, and it is exactly the
call site that was forgotten. Worse: `itsSecretOpsRef` is mutable mid-session,
while `itsWritten` holds already-redacted text and `checkAlignment` compares
the two (`Transcript.hs:442`, `:455`) — so a set populated after the first
write leaves the written prefix unredacted *and* fires a spurious DESYNC
diagnostic.

**The fix is the default, not a call site:**

```haskell
-- Transcript.hs:546, was: newIORef Set.empty
secretOpsRef <- newIORef secretOpcodes
```

The handle now starts able to redact every opcode the codebase knows to be
secret, so **an unwired handle degrades to "redacts SECRET_MANAGE" instead of
"redacts nothing"** — which is precisely the child bug. The child worker needs
no change at all, and a future transcript-opening path (`InFlight`, `Model`,
`Stop`, some future command) is safe by construction rather than by review.

`itwSetSecretOps` stays, with **union** semantics:

```haskell
itwSetSecretOps ops = modifyIORef' secretOpsRef (<> ops)
```

so a caller can only ever *widen* the set, never narrow below the floor. The
existing `TurnEngine` calls become harmless no-ops (their argument is
`secretOpNames reg ⊆ secretOpcodes`). Test call sites keep working unchanged.

### 4.1 Adding a secret opcode later: one place

Round 1 caught the design claiming "registering the opcode is the only step
needed" — false, because `secretOpNames` is an *intersection* with the
module-level constant:

```haskell
-- Registry.hs:92-93
Set.fromList [ opName o | o <- Map.elems m, opName o `Set.member` secretOpcodes ]
```

With the seeded default this resolves cleanly: **`secretOpcodes`
(`ISA/Registry.hs:99`) is the single place.** Adding a name there makes every
transcript handle redact it, wired or not. `secretOpNames` remains as the
registry-scoped view for the debug writers. The design states the one place,
and §7 has a spec that fails if the default is reverted to `Set.empty`.

### 4.2 Debug files: `requests.jsonl` and `responses.jsonl`

`appendDebugRequest` writes the full request, arguments included. It gains the
secret-op set and writes `crMessages` through `redactMessages`.

`appendDebugResponse` is the *worse* copy round 1 found: it writes
`"streamEvents"` and `"aggregated"` in full, `StreamToolEnd` carries "the
fully-parsed `cbInput`" (`Providers/Class.hs:388`) with a `ToJSON` instance, so
a `put` value appears twice per line. It gains the set too: `StreamToolEnd` for
a secret opcode has its `Value` replaced, and the aggregated response's
`crMessages` go through `redactMessages`.

Both are behind debug flags and both are child-disabled today (`Worker.hs:438`
passes `Nothing`), which is the same argument the first draft used to cover
`requests.jsonl`. Covering one and not the other would be arbitrary.

### 4.3 `entries.jsonl`: redact in the writer

`writeOne` already has the secret-op set in scope (`Transcript.hs:353`) and is
the sole encoder of entry records (`:400`). Redacting there covers all four
dispatcher sites and both gate-evidence sites at once, and no future
entry-construction site can miss it — the same single-chokepoint argument that
makes `redactMessages` the right home for the message rule.

The writer learns the opcode from the entry itself; no new field is needed,
because `erMeta` already carries it:

```haskell
redactEntryMeta :: Set OpName -> EntryRecord -> EntryRecord
-- reads erMeta."op"."name"; when it is a secret opcode, rewrites
-- erMeta."input" through redactToolInput.
```

`fakeIndexedTranscript` (`Transcript.hs:684-700`) must mirror this — it pushes
`itwEntry w` unredacted today, so a spec written against the fake would pass
while disk still leaked.

### 4.4 The gate's confirmation prompt

`buildConfirmationPrompt` (`Loop.hs:886-888`) encodes the input straight into
the prompt text that goes to the human's channel:

```haskell
"Allow " <> n <> " " <> T.pack (BLC.unpack (A.encode inp)) <> "? [y/N] "
```

Latent today only because `SECRET_MANAGE` is Trusted and the gate runs for
Untrusted opcodes — but that is one trust-level change away, and a chat channel
is a *worse* surface than disk: it leaves the machine and a third party retains
it. It redacts through `redactToolInput` like every other copy.

The live progress bubble needs no change: `broadcastToolCall` already replaces
the input for secret opcodes (`Broadcast.hs:204-215`), fed from
`Send.hs:634-637`. Cited so a reader can see which copies were already handled.

## 5. What this design does NOT do

Per the frozen requirements' *Out of scope*: no scrub of transcripts already
written; no value-based scrubbing of model prose or session descriptions
(#127); no `BIN_EXEC`/`gh` result redaction; no fix for the web endpoint's
`raw` field on pre-existing lines (#384).

Two further items, triaged PRE-EXISTING in round 1 and filed rather than fixed:

- `Seal.Session.Search.firstMatchingText` (`:465`) renders `CbToolResult` parts
  with no secret-op accumulator. It has no production caller today — not a live
  oracle — but it is exported and is a ready-made match surface for whoever
  wires it next.
- `checkAlignment` compares freshly-redacted text against `itsWritten`, which
  for a pre-fix transcript holds *unredacted* text, so a DESYNC line can appear
  once in `seal.log` after upgrade. It only logs; no message is dropped. Noted
  in §8 rather than fixed.

`Seal.Session.Search`'s *search* path was verified **not** affected: it uses the
module-level `secretOpcodes`, redacts results only, and never renders `cbInput`
(`snippetText (CbToolUse …)` is `"[tool call: <name>]"`, `Search.hs:194`), so a
guessed secret is not matchable and there is no membership oracle.

## 6. Files touched (7)

| file | change |
|---|---|
| `src/Seal/Handles/Transcript.hs` | seed `secretOpsRef` from `secretOpcodes`; union in `itwSetSecretOps`; `CbToolUse` arm in `redactMessages`; `redactEntryMeta` in `writeOne`; export `redactToolInput`, `redactSecretInput`, `redactedSecretPlaceholder`; mirror in `fakeIndexedTranscript` |
| `src/Seal/Agent/Loop.hs` | `appendDebugRequest` + `appendDebugResponse` take the set; `buildConfirmationPrompt` redacts |
| `src/Seal/Session/Search.hs` | route the placeholder through the shared constant (no behaviour change) |
| `src/Seal/Agent/Runtime/Delegation/Worker.hs` | **no change** — the seeded default fixes it (§4) |
| `test/Seal/Agent/Runtime/Delegation/WorkerSpec.hs` | the two committed RED specs |
| `test/Seal/Handles/TranscriptSpec.hs` | rule + entry + property specs |
| `test/Seal/Agent/LoopSpec.hs` | debug-file and prompt specs |
| `CHANGELOG.md` | user-visible statement incl. the rotation instruction |

No new module, no new dependency, no new file path. Imports are acyclic:
`Transcript.hs` imports no `ISA.Registry` and `ISA.Registry` imports no
`Transcript`, so the constant can be referenced from either side; the `Opcode`
module is not imported by `Transcript` and gains nothing.

## 7. Test plan

Every claim has a spec that fails without the change. Round 1 found two that
did not; both are replaced.

**Rule (`TranscriptSpec`)** — pure and file-level:
1. `put` argument written with the value dropped and `action`/`name` intact.
2. **Secret used as a field name** is dropped (`{"ghp_canary":1}` → keys ⊆
   {action,name}). *This is the spec round 1 showed the property could not
   express.*
3. Extraneous fields dropped on `get`/`delete`/`list`, not just `put`.
4. `action` outside the enum, missing, or non-string → dropped.
5. `name` at exactly 128 chars survives; 129 is dropped; non-string `name`
   dropped whole.
6. Non-object input (`null`, number, bool, bare string, `{}`) → placeholder.
7. Duplicate JSON keys: a canary in the discarded duplicate never reaches disk.
8. Redaction is **idempotent** (`f . f == f`) — required, because the writer
   diffs redacted-against-redacted.
9. Placeholder-shaped input is stable.
10. A canary needing JSON escaping / containing invalid UTF-8 writes no
    partial leak.
11. Non-secret opcode argument and result **byte-identical**.
12. `entries.jsonl`: a `SECRET_MANAGE put` invocation entry carries no canary,
    and keeps `op.name`.

**Property (`TranscriptSpec`)** — the general claim, made non-vacuous:
13. Over a nominated generator (a hand-written `Arbitrary Value` bounded in
    depth and string length, since aeson ships none):
    - **soundness**: `atoms out ⊆ allowSet`, where
      `atoms` collects every `KeyMap` key *and* every string leaf,
      recursively, and `allowSet` is the enum ∪ the surviving `name`;
    - **preservation**: for `Object` input, `action`/`name` are byte-identical
      and every non-audit key is absent;
    - **idempotence**: `redactSecretInput . redactSecretInput == redactSecretInput`;
    - **shape**: `Object` in ⇒ `Object` out; non-object ⇒ the placeholder.

**Behaviour (`WorkerSpec`)** — the two committed RED specs, plus:
14. Child `get` leaves no vault value in the child's `conversation.jsonl`.
15. Child `put` leaves no argument value there; `action`/`name` survive.
16. **Anti-constant probe**: the child's test registry contains a *second*
    synthetic secret opcode, so an implementation that hardcodes
    `Set.fromList [OpName "SECRET_MANAGE"]` fails.
17. **Mutation record**: deleting the seeding line in `Transcript.hs:546`
    turns specs 14–16 RED. Recorded in the PR, since the whole §4 argument is
    that the default — not a call site — is the guarantee.

**Read path (`SessionSpec`)**:
18. `SESSION_MANAGE get` over a **foreign** transcript (written without any
    wiring) renders `<redacted:secret>` for a `put` argument, parent and child.

**Other copies (`LoopSpec`)**:
19. `appendDebugRequest` redacts; `appendDebugResponse` redacts both the
    `StreamToolEnd` value and the aggregated messages.
20. Gate evidence carries the redacted input, **and** the confirmation prompt
    handed to `ccPrompt` carries it too.
21. Non-secret opcodes unchanged in both.

### Verification beyond `make check`

The bug is about bytes on disk, so the proof is bytes on disk:

- The RED→GREEN pair for specs 14–15 with the actual `conversation.jsonl` and
  `entries.jsonl` before and after quoted in the PR.
- The spec-17 mutation run.
- A **real session**: `make serve`, a live agent asked to `SECRET_MANAGE put`
  then `get`, then `grep -r` the session directory for the value. If the
  available provider cannot drive a tool call, I will say exactly which part I
  could not run rather than imply I did.

## 8. Risks

| risk | mitigation |
|---|---|
| Over-redaction breaks the transcript as a review surface | Specs 11/21 assert non-secret opcodes byte-identical; the allow-list keeps `action`+`name`; the view keeps the JSON shape so the call still reads as a call |
| A reader confuses "redacted" with "not stored" | The `put` call still pairs with its own result line (`stored`), which the design deliberately does **not** redact for `put`. Round-1 designer flagged that this pairing is load-bearing and unstated; it is stated here so nobody later "fixes" the ambiguity by redacting the result too |
| Seeding changes parent behaviour | The seed is `⊆`-minimal: `secretOpcodes` is `{SECRET_MANAGE}`, already redacted on the parent path. Specs 11/21 pin that nothing else changes |
| A future secret opcode is added to the registry but not the constant | §4.1 names `secretOpcodes` as the one place; spec 17 fails if the seeded default is removed |
| Redaction diverges between write and read path | Both go through `redactMessages`; there is no second implementation |
| Pre-fix transcripts fire one DESYNC line after upgrade | Only logs, no message dropped; noted in `CHANGELOG` so it is not read as a regression |
| **Claim correction**: the first draft said "nothing here reads or writes `~/.seal/`" | False: `spState = home </> "state"` and sessions live under it. The defensible claim is *no new path under `~/.seal/` is opened and no opcode gains access it did not have* — that is what the PR will say |

## 9. Rollout

One commit per work unit, `make check` green at each. `CHANGELOG` leads with the
user impact and the rotation instruction. PR body follows the template,
*User impact* first, with the defaults taken from the requirements review listed
explicitly.

## 10. Round-1 triage

| # | Finding | Reviewer | Bucket | Action |
|---|---|---|---|---|
| 1 | `entries.jsonl` gets raw input from the dispatcher at 4 sites; design covers only gate evidence | Security B1 | IN SCOPE | §2, §4.3 — redact in `writeOne` |
| 2 | `responses.jsonl` uncovered, and a worse copy (`StreamToolEnd` carries `cbInput`) | Security B2 | IN SCOPE | §4.2 |
| 3 | Allow-list leaks through object **keys**; §7.7 property cannot detect it | Security B3 | IN SCOPE | §3 (construct, don't map), §7.2/13 |
| 4 | "Registering is the only step" false — `secretOpNames` intersects a constant; spec 15 tautological | Security B4, Designer 1, CTO 2 | IN SCOPE | §4.1, §7.16/17 |
| 5 | `buildConfirmationPrompt` ships the raw input to the human's channel | Security B5 | IN SCOPE | §4.4 |
| 6 | Mutating `itsSecretOpsRef` mid-session corrupts the diff / fires DESYNC | Architect 2 | IN SCOPE | §4 — seed non-empty, union-only |
| 7 | `fakeIndexedTranscript` pushes entries unredacted | Architect 3 | IN SCOPE | §4.3 |
| 8 | §7.7 property vacuous; no generator nominated; needs preservation + idempotence | CTO 1 | IN SCOPE | §7.13 |
| 9 | §4.3's "latent" framing wrong; spec 13 not RED | CTO 4 | IN SCOPE | §2 — the dispatcher makes it non-latent |
| 10 | §6 miscounts files (7, stated 6) | CTO 4 | IN SCOPE | §6 |
| 11 | Design is all mechanism, no before/after behaviour | PM 3 | IN SCOPE | §8 risk 2 states the pairing; PR leads with behaviour |
| 12 | Web transcript view asserted covered, never named | PM 2 | IN SCOPE | §2, §4.3 (entries → `reconEntryToFrontend`) |
| 13 | Other transcript-opening paths unaudited | PM 1 | IN SCOPE | Enumerated: `Model`/`Stop` write `[]` messages, `InFlight` writes a failure notice only; only `TurnEngine` and `Worker` carry a secret turn. §4 then makes all of them safe by default |
| 14 | `name` is not "provably not-secret by shape" | Security C1 | CONSTRAINT CORRECTION | §3.1 — claim retracted; substance is frozen decision (3) |
| 15 | "Nothing reads/writes `~/.seal/`" is false | Security Q5 | IN SCOPE | §8 risk row corrected |
| 16 | `firstMatchingText` unredacted | Security P1 | PRE-EXISTING | File an issue; §5 |
| 17 | Placeholder literal duplicated in 2 files | Security P2 | IN SCOPE | §3 — route both through the export |
| 18 | Tighten `name` to a charset | Security C1 option | NEW REQUIREMENT | Declined (frozen decision 3) |
| 19 | `requests.jsonl` / gate-evidence redaction is scope creep | PM triage | CONSTRAINT CORRECTION | The Scope sentence covers "any transcript an operator can read back"; `entries.jsonl` is read by the web view and leaks today (§2) |
| 20 | Shorten the rendered form to `put NAME <redacted>` | Designer Q2 | IN SCOPE (considered, declined) | Keep the JSON shape: one rendering, consistent with disk, and the `stored` pairing removes the ambiguity |
| 21 | Use a distinct placeholder for arguments vs results | Designer Q3 | IN SCOPE (considered, declined) | One token = one grep target; the block tag already distinguishes direction |
