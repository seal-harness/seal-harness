# Transcript secret redaction — Design (revision 6, frozen)

**Requirements**: `docs/superpowers/requirements/2026-12-14-transcript-secret-redaction-requirements.md` (frozen 2026-12-14)
**Branch**: `security/redact-secret-args-child-381`
**Issues**: #381 (argument leak), child-session result leak
**Supersedes**: PR #383 (closed unmerged)
**Revision 1 → 5**: three design-review rounds, each returning CHANGES
REQUIRED from all five reviewers. Round 1 found three missed leak surfaces and a
wrong anti-recurrence mechanism. Round 2 found that the *result* redaction blanked
`put`'s `stored`, that the allow-list contradicted the frozen rendering, that
`responses.jsonl` carries a third copy in stream deltas, and that one proposed spec
was impossible. Round 3 found that the delta rule failed *open*, that a second
secret-op set had silently reappeared, and that two assertions were unobservable.
§10–§12 are the triage tables, and every round's findings are closed above.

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
`{"action","name","value"}`:

| field | survives when |
|---|---|
| `action` | it is a **JSON string** exactly equal to one of `get`/`put`/`delete`/`list` |
| `name` | it is a JSON string of at most 128 chars |
| `value` | **iff the input object had a `value` key**: emitted as `"<redacted:secret>", never read from the input. Absent in, absent out |
| any other key | **dropped** — the key *and* its value are gone |
| a non-object argument | replaced whole (`String "<redacted:secret>"`) |

`value` is emitted, never copied — and only when the input carried one. That
reconciles three constraints at once. The frozen rendering needs the key present
for `put` (`{"action":"put","name":"GH_TOKEN","value":"<redacted:secret>"}`,
requirements:59) and absent for `get` (`{"action":"get","name":"GH_TOKEN"}`,
requirements:46). Round-1 security B3 forbids letting any input key *or value*
through. Keying on presence satisfies all three, and it is the only version whose
justification is honest: the sentence "a reader sees that a value was supplied
and is withheld" is true only if the key's presence is conditional. A constant
that always emitted `value` would manufacture a false assertion that `get` was
handed a secret to store.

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

### 3.0 The result arm must be action-aware

Round 2 found a defect the first two drafts created. `buildSecretIds` matches on
**opcode name**, so every `SECRET_MANAGE` call's result is blanked — but only
`get` returns vault plaintext. `handlePut` returns `TrpText "stored"`
(`Secret.hs:187`), `handleDelete` returns `"deleted"` / `"delete denied by
operator"` (`:205`, `:198`), and `handleList` returns key *names* (`:218`) — none
is a secret. Blanking them contradicts the frozen rendering, which shows
`stored` beside the `put` call (requirements:59), and destroys the pairing a
reader needs to tell "recorded but withheld" from "not stored".

So the result arm keys on `(opcode, action)`, not the opcode alone: blank a
result only when that call's argument selected `get`. `buildSecretIds` already
scans `CbToolUse` blocks so it has the input in hand; it records the id when
`cbInput`'s `action` is `get`, and — failing closed — also when no action is
discernible, preserving today's over-redacting behaviour rather than silently
opening a hole.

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

`fakeIndexedTranscript` is the **second construction site** (round-2 architect)
and must change identically: it seeds `Set.empty` at `Transcript.hs:684` and its
setter does `writeIORef` at `:704`. If it mirrors neither the seed nor the
union, every fake-backed spec (`LoopSpec`, the integration specs) stops
exercising the real default while still passing.

A consequence to state rather than discover: because the loop rebuilds context
from `itwReadConversation` (`Loop.hs:234`), a child that `get`s a secret now
sees `<redacted:secret>` on its later turns. That is required by Done-when 1–2,
but it *removes* a capability the child previously had, and the CHANGELOG says so.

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
transcript handle redact it, wired or not. `secretOpNames` keeps its one caller in `TurnEngine`; the debug writers and the
prompt do **not** use it (§4.2.1). The design states the one place,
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

Round 2 security found a **third** copy inside the same line, and it is the one
that actually leaks in practice: `streamEvents` is written verbatim
(`Loop.hs:999`), and it contains `StreamToolDelta ToolCallId Text` — "a chunk of
the tool-call's JSON arguments" (`Class.hs:386`). The opcode name rides on its
sibling `StreamToolStart ToolCallId OpName` (`Class.hs:382`), which streaming
providers emit before the deltas (`Ollama.hs:313`). Concatenated, the deltas *are*
the secret, in cleartext, before `StreamToolEnd` ever carries it.

The drop rule must **fail closed**, which round 3 security showed the obvious
phrasing does not. "Drop deltas whose `StreamToolStart` named a secret opcode"
keeps a delta whose `StreamToolStart` is missing, truncated, or ordered after
the chunk — and the events are written verbatim precisely because their
ordering is not guaranteed. The rule is the inverse: **drop a `StreamToolDelta`
unless its call id has a `StreamToolStart` in the same list that named a
non-secret opcode.** An unknown call id is dropped. Ollama and OpenRouter emit
no deltas while OpenAI streams them, so a spec built only against the aggregate
passes while disk leaks — spec 19 must drive a streaming provider *and* assert
the unknown-call-id case.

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

Every producer of `erMeta."input"` also stamps `op.name` today — the four
`Dispatch.hs` sites (`:234`, `:300`, `:347`, `:376`) and both gate-evidence sites
(`Loop.hs:915-916`, `:941-942`) — and no producer carries input without it.
That is an invariant, not a guarantee, so the lookup **fails closed**: when
`op.name` is absent, non-string, or not an object member, `redactEntryMeta`
**drops `input` entirely** rather than passing it through. A future producer
that forgets `op.name` then loses an audit field instead of leaking a secret,
and spec 23 pins that behaviour.

```haskell
redactEntryMeta :: Set OpName -> EntryRecord -> EntryRecord
-- reads erMeta."op"."name"; when it is a secret opcode, rewrites
-- erMeta."input" through redactToolInput.
```

`fakeIndexedTranscript` (`Transcript.hs:684-700`) must mirror this — it pushes
`itwEntry w` unredacted today, so a spec written against the fake would pass
while disk still leaked.

**The web transcript view is served from this file.** `Gateway/Transcript.hs:302`
maps reconstructed entries through `reconEntryToFrontend`, so `GET
/api/sessions/:id/transcript` reads `entries.jsonl` — not `conversation.jsonl` —
for the rows it synthesizes. That is why §4.3 must cover the entry path and not
only the message path. Today the opcode row is dropped before it can render,
because `userSurfacingOps` (`:696-697`) omits `SECRET_MANAGE`; that single `Set`
membership is all that stands between the endpoint and the raw argument, and it
is not a defence anyone chose. Redacting at write time removes the load-bearing
coincidence: the row may render whenever it is added to that list, and it is
still safe.

**Correction (rounds 5-6).** An earlier revision claimed the *reader-visible*
example came from `conversation.jsonl` and that no filter change was needed.
That was wrong, and reviewer verification (`Transcript.hs:241-247`: `if
entriesExist then` the indexed path wins) settles it: a normal session has
`entries.jsonl`, so the view renders through `reconEntryToFrontend`, and
`userSurfacingOps` drops the `SECRET_MANAGE` row. **The requirements'
"What the user sees" web example therefore does not render today.** §5 records
that as a NEW REQUIREMENT — declined by default, and the operator must sign off
before it can be claimed as delivered. What this change does guarantee is the
stronger, quieter fact: if the row is ever surfaced (by adding the opcode to
that list), it carries no secret, because the write-time redaction already
removed it. Spec 11 covers that on-disk guarantee.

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

### 4.2.1 One set, not two

Round 3 (security f1, designer b) found revision 3 reintroducing the round-1
defect through a second source. It had the transcript writer seeded from the
`secretOpcodes` constant while the debug writers and the confirmation prompt
read `secretOpNames (aeRegistry env)` — which is the *intersection* of that
constant with the registry. A registry that diverges by one opcode then redacts
transcripts and leaks `requests.jsonl`, `responses.jsonl` and the Telegram
prompt, and nothing in the spec plan would notice.

So every sink reads the same `secretOpcodes` constant:

| sink | source |
|---|---|
| transcript handle seed (`Transcript.hs:546`) | `secretOpcodes` |
| `redactEntryMeta` in `writeOne` | the handle's set (seeded from `secretOpcodes`) |
| `appendDebugRequest` / `appendDebugResponse` | `secretOpcodes` |
| `buildConfirmationPrompt` | `secretOpcodes` |

`secretOpNames` stays where it is and keeps its one caller in `TurnEngine`; the
handle's union-only setter means passing it can only ever confirm the floor, never
lower it. **Spec 22b** pins this behaviourally: it inspects the bytes a `Loop.hs` call site
writes (observable) and checks that a registry omitting `SECRET_MANAGE` does not
stop the transcript handle redacting (proving the seed is not the registry view).
An earlier draft said "a test asserts every sink's set equals `secretOpcodes`" —
unobservable, since the handle exports only a setter, and deleted in round 5.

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

### Declined: adding `SECRET_MANAGE` to `userSurfacingOps`

Round 4 raised it twice (PM, CTO). The premise was that the filter is what
decides whether the requirements' web example renders. It is not, and that was
**verified by running the code**, not by reading it.

`convLineToFrontend` feeds every content block through `cbToFrontend`
(`Gateway/Transcript.hs:557`, `:597-625`), whose `CbToolUse` arm copies the
block's `"input"` into the payload. Driving it on a `conversation.jsonl` line
written by the real writer produces:

```json
{"direction":"response","payload":{"content":[{"id":"tc1",
 "input":{"action":"put","name":"GH_TOKEN","value":"<redacted:secret>"},
 "name":"SECRET_MANAGE","type":"tool_use"}]}, ...}
```

So the requirements' web example *is* delivered, by redacting
`conversation.jsonl` — which §3 does. `userSurfacingOps` filters only the
*`entries.jsonl`* reconstruction path (`reconEntryToFrontend`), a second and
narrower source. Adding `SECRET_MANAGE` to it would surface the row the frozen requirements'
web example shows, and that is a NEW REQUIREMENT — **default declined**, because
this branch is a security fix and must not silently change what the view renders.

**Be honest about the consequence**: requirements:43-60's web example is
therefore **not delivered** by this change. The operator must either sign off on
adding the opcode to `userSurfacingOps` (one line, plus a spec) or accept that the
web view keeps hiding the row while the on-disk transcript is clean. Stating this
plainly is the whole point of the requirements baseline: a promise not kept is
recorded, not quietly redefined.

## 6. Files touched

| file | change |
|---|---|
| `src/Seal/Handles/Transcript.hs` | seed `secretOpsRef` from `secretOpcodes`; union in `itwSetSecretOps`; action-aware result arm + `CbToolUse` arm in `redactMessages`; `redactEntryMeta` in `writeOne`; export `redactToolInput`, `redactSecretInput`, `redactedSecretPlaceholder`; mirror seed/union/entry redaction in `fakeIndexedTranscript` |
| `src/Seal/Agent/Loop.hs` | `appendDebugRequest` and `appendDebugResponse` take the set (incl. stream deltas); `buildConfirmationPrompt` redacts. All three read **`secretOpcodes`**, the same constant the handle is seeded from — *not* the registry view; see §4.2.1 |
| `src/Seal/Session/Search.hs` | route the placeholder through the shared constant (no behaviour change) |
| `test/Seal/Handles/TranscriptSpec.hs` | rule + entry + property specs |
| `test/Seal/Agent/Runtime/Delegation/WorkerSpec.hs` | the two committed RED specs (14–17) — already written |
| `test/Seal/ISA/RegistrySpec.hs` | `secretOpcodes` membership, pinned where it is trivially observable (an unnumbered companion to spec 16, which lives in `WorkerSpec`) |
| `test/Seal/ISA/Ops/SessionSpec.hs` | spec 18 (read path) |
| `test/Seal/Gateway/TranscriptSpec.hs` | spec 18b (`cbToFrontend`, the rendering function) |
| `test/Seal/Agent/LoopSpec.hs` | debug-file and prompt specs |
| `CHANGELOG.md` | user-visible statement, the rotation instruction, the `value`-key change, and the child capability removal |

`src/Seal/Agent/Runtime/Delegation/Worker.hs` is deliberately **not** in the
list: §4 makes the child safe by the seeded default, so the file needs no
change. It is the whole point of revision 3 that the fix is not a call site.

No new module, no new dependency, no new file path. Imports are acyclic:
`Transcript.hs` does not import `Seal.ISA.Registry`, and computing `Registry`'s
import closure never reaches `Seal.Handles.Transcript`, so the edge is legal —
though it makes `Handles` and `ISA` mutually reachable (not a GHC cycle, but a
layering inversion that gets a comment at the import).

## 7. Test plan

Every claim has a spec that fails without the change. Round 1 found two that
did not; both are replaced.

**Rule (`TranscriptSpec`)** — pure and file-level:
1. `put` argument written with the value **replaced** (key present, `action`/`name` intact); a `get` argument has **no** `value` key, matching requirements:46. Compared as decoded values, never bytes — aeson key order is not source order.
2. **Secret used as a field name** is dropped (`{"ghp_canary":1}` → keys ⊆
   {action,name}). *This is the spec round 1 showed the property could not
   express.*
3. Extraneous fields dropped on `get`/`delete`/`list`, not just `put`.
4. `action` outside the enum, missing, or non-string → dropped.
5. `name` at exactly 128 chars survives; 129 is dropped; non-string `name`
   dropped whole.
6. Non-object input (`null`, number, bool, bare string) → placeholder. An
   **empty object** is still an `Object`: `{}` → `{}` (no audit fields survive
   because there were none), per the shape clause. Round-5 designer caught the
   earlier grouping of `{}` with non-objects as a contradiction.
7. Duplicate JSON keys: a canary in the discarded duplicate never reaches disk.
8. Redaction is **idempotent** (`f . f == f`) — required, because the writer
   diffs redacted-against-redacted.
10. A canary needing JSON escaping (quotes, backslashes, control chars, lone
    surrogates in the source) writes no partial leak. Round-6 CTO: "invalid
    UTF-8" is inexpressible for a `Text`-backed `Value`, so that half is dropped
    and the escaping half is pinned at the encode/write boundary instead.
11. Non-secret opcode argument and result **unchanged** — compared as decoded
    values, so key order is not load-bearing.
12. `entries.jsonl`: a `SECRET_MANAGE put` invocation entry carries no canary,
    and keeps `op.name`.

**Property (`TranscriptSpec`)** — the general claim, made non-vacuous:
13. Over a nominated generator (a hand-written `Arbitrary Value` bounded in
    depth and string length, since aeson ships none, and using `frequency` to
    force the audit-key shapes so the interesting branch is reached):
    - **soundness**: `atoms out ⊆ allowed`, where `atoms` collects every
      `KeyMap` key *and* every string leaf recursively, and `allowed` is the
      three key literals `{"action","name","value"}` ∪ the four enum literals ∪
      the surviving `name` text ∪ the placeholder. (Round-2 CTO B1: the round-2
      form omitted the key literals, making it unsatisfiable by a correct
      implementation.)
    - **preservation, scoped to the surviving case**: when the input is an
      object whose `action`/`name` are allow-listed, the output carries them
      **equal as decoded JSON values** (not byte-identical: a fresh `KeyMap`
      does not preserve source key order, and aeson does not either); when they
      are not allow-listed they are absent. (Round-2 CTO B1: an unconditional
      clause is satisfied by a copy-everything implementation and failed by a
      correct one. Round-3 designer: "byte-identical" was unachievable and no
      decode step existed anywhere in §7.)
    - **idempotence**: `redactSecretInput . redactSecretInput == redactSecretInput`;
    - **shape**: `Object` in ⇒ `Object` out; non-object ⇒ the placeholder;
      `value` present in the output **iff** present in the input.

**Behaviour (`WorkerSpec`)** — the two committed RED specs, plus:
14. Child `get` leaves no vault value in the child's `conversation.jsonl`.
15. Child `put` leaves no argument value there; `action`/`name` survive.
16. **Seeded-default probe**: a handle built with **no** `itwSetSecretOps` call
    still redacts `SECRET_MANAGE` on disk. This is the RED-able assertion, and
    it is purely behavioural — it needs no accessor. (Round-2 security: the
    round-2 form put a synthetic opcode in a test *registry*, which
    `secretOpNames` intersects away, so a correct implementation went RED. Round-3
    CTO: the follow-on claim "the seed equals `secretOpcodes`" was unobservable,
    since `IndexedTranscriptHandle` exports only the setter. It is therefore
    **dropped**: the constant is exported, but asserting set identity through a
    handle that deliberately exposes no reader would need a new accessor, and
    the behaviour is what matters. `secretOpcodes` membership is instead pinned
    directly as a pure assertion in `RegistrySpec`, where it is trivially
    observable.)
17. **Mutation**: deleting the seeding line at `Transcript.hs:546` turns 14–16
    RED. Recorded as a mutation run whose output the PR quotes, not as a test.
    This is the spec that makes §4's "the default, not a call site" claim
    falsifiable, and it is why 16 is behavioural rather than introspective.

**Read path (`SessionSpec`)**:
18. `SESSION_MANAGE get` over a **foreign** transcript (written without any
    wiring) renders `<redacted:secret>` for a `put` argument, parent and child;
    and asserts `put`'s own result still reads `stored` (§3.0).
18b. **The web path's rendering function**: `cbToFrontend`
    (`Gateway/Transcript.hs:597`) is the one place a `CbToolUse` block's `"input"`
    becomes frontend JSON. It is exported and pure, so a unit test feeds it the
    block produced by the real writer and asserts the payload carries no canary.
    This retarget is deliberate (round-6 CTO): testing `reconEntryToFrontend`
    would have been vacuous, because `userSurfacingOps` drops the row before any
    payload is produced. `cbToFrontend` is the function that must not leak,
    whichever path reaches it, and it CAN go RED.

**Other copies (`LoopSpec`)**:
19. `appendDebugRequest` redacts; `appendDebugResponse` redacts the
    `StreamToolEnd` **value**, the **`StreamToolDelta` chunks**, and the
    aggregated messages — driven through a *streaming* provider, since
    non-streaming ones emit no deltas and would pass while disk leaked.
20. Gate evidence carries the redacted input, **and** the confirmation prompt
    handed to `ccPrompt` carries it too.
21. Non-secret opcodes unchanged in both, **including a non-secret *streaming*
    opcode's `StreamToolDelta` chunks surviving in `responses.jsonl`** — the
    twin of 19's drop rule, so the inverted rule is proved not to over-drop.
22. `itwSetSecretOps` is union-only: a narrower set cannot reduce the seed.
22b. **One set, not two**, asserted *behaviourally* rather than by reading the
    set (the handle exports only the setter, so set equality is unobservable).
    Two halves: (i) a `Loop.hs` call site is driven and the bytes it writes are inspected, so the
    assertion is on observable output, not on the argument a function was handed;
    (ii) a test registry that omits `SECRET_MANAGE` must NOT stop the transcript
    handle redacting, which proves the seed does not come from the registry view.
23. `entries.jsonl` for `get`/`delete`/`list` carries a redacted input; and an
    entry whose `op.name` is missing or non-string **loses** `input`.
24. `fakeIndexedTranscript` mirrors all three: the seed (it currently seeds
    `Set.empty` at `:684`), the union-only setter (`writeIORef` at `:704`), and
    `redactEntryMeta` on `itwEntry` before it is pushed — without the third, a
    fake-backed entry spec passes while disk still leaks.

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
| Over-redaction breaks the transcript as a review surface | Specs 11/21 assert non-secret opcodes **unchanged as decoded values**; the allow-list keeps `action`+`name`; the view keeps the JSON shape so the call still reads as a call |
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
| 12 | Web transcript view asserted covered, never named | PM 2 | IN SCOPE | §4.3 now names `reconEntryToFrontend` (`Transcript.hs:302`) and pins it with spec 18b |
| 13 | Other transcript-opening paths unaudited | PM 1 | IN SCOPE | Enumerated: `Model`/`Stop` write `[]` messages, `InFlight` writes a failure notice only; only `TurnEngine` and `Worker` carry a secret turn. §4 then makes all of them safe by default |
| 14 | `name` is not "provably not-secret by shape" | Security C1 | CONSTRAINT CORRECTION | §3.1 — claim retracted; substance is frozen decision (3) |
| 15 | "Nothing reads/writes `~/.seal/`" is false | Security Q5 | IN SCOPE | §8 risk row corrected |
| 16 | `firstMatchingText` unredacted | Security P1 | PRE-EXISTING | File an issue; §5 |
| 17 | Placeholder literal duplicated in 2 files | Security P2 | IN SCOPE | §3 — route both through the export |
| 18 | Tighten `name` to a charset | Security C1 option | NEW REQUIREMENT | Declined (frozen decision 3) |
| 19 | `requests.jsonl` / gate-evidence redaction is scope creep | PM triage | CONSTRAINT CORRECTION | The Scope sentence covers "any transcript an operator can read back"; `entries.jsonl` is read by the web view and leaks today (§2) |
| 20 | Shorten the rendered form to `put NAME <redacted>` | Designer Q2 | IN SCOPE (considered, declined) | Keep the JSON shape: one rendering, consistent with disk, and the `stored` pairing removes the ambiguity |
| 21 | Use a distinct placeholder for arguments vs results | Designer Q3 | IN SCOPE (considered, declined) | One token = one grep target; the block tag already distinguishes direction |

---

## 11. Round-2 triage

Round 2 returned CHANGES REQUIRED from all five again. Four findings were
substantive defects in revision 2 itself; the rest were precision.

| # | Finding | Reviewer | Bucket | Action |
|---|---|---|---|---|
| 22 | Result arm blanks `put`'s `"stored"`, contradicting the frozen rendering | Designer 1 | IN SCOPE | §3.0 — result arm keys on `(opcode, action)` |
| 23 | Allow-list drops `value`, but requirements:33/:59 require `"value":"<redacted:secret>"`; golden test unsatisfiable | PM blocker, Architect blocker | IN SCOPE | §3 — `value` synthesised, never copied |
| 24 | `responses.jsonl` leaks a THIRD copy: `streamEvents` holds `StreamToolDelta` chunks = raw argument JSON | Security B2 | IN SCOPE | §4.2, spec 19 |
| 25 | `atoms out ⊆ allowSet` omits the surviving key literals ⇒ unsatisfiable by a correct impl; preservation clause mis-scoped | CTO B1 | IN SCOPE | §7.13 |
| 26 | Spec 16 impossible: a synthetic opcode in a test *registry* is intersected away by `secretOpNames`, so a correct impl goes RED | Security B4 | IN SCOPE | §7.16 — read the constant, no registry |
| 27 | `fakeIndexedTranscript` is a second construction site; specs would pass while the default diverged | Architect 1, Security 5, CTO 3 | IN SCOPE | §4, §6, spec 24 |
| 28 | `redactEntryMeta` lookup must fail closed when `op.name` is absent/non-string | Security 1, CTO 4 | IN SCOPE | §4.3, spec 23 |
| 29 | §6 count wrong (8 rows stated as 7); `SessionSpec` absent; `Loop` has no handle accessor for the set | CTO 5, Architect 5 | IN SCOPE | §6 rewritten |
| 30 | Child loses the ability to re-read a `get` it already made (context is rebuilt from disk) | Architect 2 | IN SCOPE (consequence) | §4 states it; CHANGELOG says so |
| 31 | Comparison must be value-level, not byte-level (aeson key order is not source order) | Designer 4 | IN SCOPE | §7.13 and spec 1 compare decoded values |
| 32 | The constructor knows a fixed key set, so a future audited field is a second edit | Designer 4 | IN SCOPE (accepted) | Three literals in one function, guarded by §7.13 — cheaper than the hazard it replaces |
| 33 | `appendDebugResponse` only redacted the aggregate; deltas missed | Security B2 | IN SCOPE | §4.2 |
| 34 | Seeded default is safe for parents; union-only cannot narrow; no caller needs to narrow | Architect 1, Security 5 | CONFIRMED | No change — recorded as verified |
| 35 | `firstMatchingText` unredacted; placeholder duplicated | Security P1/P2 | PRE-EXISTING / IN SCOPE | Issue filed; §3 routes both sites through the export |

---

## 12. Round-3 triage

| # | Finding | Reviewer | Bucket | Action |
|---|---|---|---|---|
| 36 | `value` emitted unconditionally, but requirements:46 renders `get` with no `value` and :34 leaves `delete`/`list` unchanged | Architect 1, Security f2 | IN SCOPE | §3 — emitted **iff present in the input** |
| 37 | The delta drop failed open: "drop unless Start named a secret opcode" keeps a delta whose Start is missing or reordered | Security a | IN SCOPE | §4.2 — inverted: drop **unless** Start is present and non-secret; spec 19 covers the unknown id |
| 38 | Two sets reappeared: transcript seeded from `secretOpcodes`, debug writers and prompt from `secretOpNames` (the intersection) | Security f1, Designer b | IN SCOPE | §4.2.1, spec 22b — every sink reads `secretOpcodes` |
| 39 | §7.13 claimed **byte-identical** preservation, unachievable because a fresh `KeyMap` does not preserve source order; no decode step existed | Designer c/d | IN SCOPE | §7.13, spec 1, spec 11 — equal **as decoded values** |
| 40 | Triage row 31 claimed a fix that was never made | Designer c | IN SCOPE | The claim is now true; this table records it |
| 41 | Spec 16's "seed equals `secretOpcodes`" is **unobservable**: the handle exports only the setter | CTO c | IN SCOPE | §7.16 — reduced to the behavioural assertion; constant membership pinned in `RegistrySpec` |
| 42 | §6 omitted `WorkerSpec`, though specs 14–17 live there | CTO b | IN SCOPE | §6 row added |
| 43 | Dangling "spec 12b" cross-reference | CTO d | IN SCOPE | Fixed to spec 23 |
| 44 | Debug writers are flag-gated and child-disabled; could ship as a follow-up | CTO e | IN SCOPE (declined) | They are the same unredacted-input path; splitting them would ship a known-cleartext copy behind a flag the operator can turn on. Specs 9/12 overlap 23 was accepted as the cost of clarity |
| 45 | 24 specs is disproportionate for a 3-file change | CTO e | CONSTRAINT CORRECTION | The change touches 7 files and ~12 write sites; the failure mode is silent cleartext, so the coverage is proportionate. Cut accepted: 9 merges into 23 |

---

## 13. Round-4 triage

Round 4 produced the first approvals (security, architect) and precision
findings from the rest.

| # | Finding | Reviewer | Bucket | Action |
|---|---|---|---|---|
| 46 | §4.1 still said `secretOpNames` "remains the view for the debug writers", contradicting §4.2.1 | Designer 1 | IN SCOPE | Sentence corrected |
| 47 | Risk table still said "byte-identical", contradicting spec 11's decoded comparison | Designer 2 | IN SCOPE | Corrected to "unchanged as decoded values" |
| 48 | Spec 22b asserted set equality across sinks including the handle seed, which is unobservable | Designer 1, CTO c | IN SCOPE | Rewritten behaviourally, in two halves |
| 49 | Spec 18b required editing `userSurfacingOps`, an unauthorised user-visible change | PM, CTO b | NEW REQUIREMENT | **Declined**; §5 records it; 18b now unit-tests the pure function instead |
| 50 | §6 omitted `RegistrySpec`, though spec 16 pins constant membership there | CTO a | IN SCOPE | Row added |
| 51 | Row 45 claimed "9 merges into 23" but spec 9 remained | CTO d | IN SCOPE | Spec 9 annotated with why it stays |
| 52 | `StreamToolStart`'s opcode field was uncited, so the delta rule's premise was unverified | Architect 3a | IN SCOPE | Cited (`Class.hs:382`, `Ollama.hs:313`) |
| 53 | Header still read "revision 5" | Architect 3b | IN SCOPE | Now "revision 6, frozen" |
| 54 | `put` with `value` absent renders like "no value supplied" | Designer 5 | CONSTRAINT CORRECTION | Frozen: the input either had the key or did not; redaction cannot invent what was not there |
| 55 | A human approving a `<redacted:secret>` prompt cannot verify what they approve | Designer 4 | PRE-EXISTING | The gate runs only for Untrusted opcodes; `SECRET_MANAGE` is Trusted, so this cannot occur today. Noted, not changed |
