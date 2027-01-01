# Implementation plan — handoff peer idle notification

<!-- requirements: docs/superpowers/requirements/2026-12-30-handoff-peer-idle-notification-requirements.md (frozen) -->
<!-- design: docs/superpowers/specs/2026-12-30-handoff-peer-idle-notification-design.md (rev 10, design gate PASSED) -->
<!-- branch: feat/handoff-peer-idle-notice -->
<!-- drafted: 2026-12-30 (rev 8 — plan gate round 6 triage applied) -->

## Gate status

**Design review gate: PASSED 2026-12-30** on design rev 10 (9 rounds, 63
findings triaged — design §0). Product and Security returned APPROVE; the
architect's last verdict was APPROVE (rev 7); CTO's and Designer's last
substantive findings were applied in rev 7 and rev 9.

**Plan review gate**: iteration 1 FAILED (all three). Iteration 2: Scope PASS,
Feasibility PASS, Completeness FAIL. Iteration 3: Scope PASS, Feasibility FAIL,
Completeness FAIL. Iteration 4: Completeness FAIL (two missing tests). Iteration 5:
Completeness FAIL (1 blocking — the wake half of DoD 8 untested — plus two
gaps); rev 6 addressed all three. Feasibility PASS at iteration 5 with five
non-blocking precision warnings; rev 7 applies them. Iteration 6: Feasibility PASS
(no warnings), Completeness FAIL (1 blocking — DoD 7 verified only per-hook);
rev 8 adds the cross-hook statement and test.

## Plan-gate triage (rev 7 → rev 8)

| # | Finding | Reviewer | Bucket | Action |
|---|---|---|---|---|
| 40 | DoD 7 / constraint 1 verified only per-hook: nothing states that the peer's **first** turn runs the worker's `runTurn` (`Worker.hs:555`), never `runSessionTurn`, and WU-5 DoD 2 names no condition excluding a turn already notified by WU-4's callback — a double notice would keep every named test green | Completeness | IN SCOPE | WU-4 DoD 4 states the disjointness (with the `Worker.hs:555` cite) and WU-5 DoD 2 states its half (the engine idle hook never sees the worker's first turn); WU-4 DoD 5 adds an end-to-end test through `mkDelegateWorker`'s real first turn asserting **exactly one** notice line |

## Plan-gate triage (rev 6 → rev 7)

| # | Finding | Reviewer | Bucket | Action |
|---|---|---|---|---|
| 35 | `wrapCapsForAsking` does not exist and `Broadcast` is not in WU-5's scope — it must live in `TurnEngine.hs`, which then needs `import Seal.Channel.Caps (ChannelCaps (..), AskPrompt (..))` (the plan named only `AskPrompt (..)`) | Feasibility | IN SCOPE | WU-5 DoD 4 names the full import |
| 36 | WU-4 DoD 4's `hasRunningChildren` needs adding to `Agent.hs`'s `Seal.Agent.Runtime.Registry` import (`Agent.hs:101-106` omits it) | Feasibility | IN SCOPE | named in WU-4 DoD 4 |
| 37 | `TurnEngine.hs:747-754` is one line high: `hasRunningChildren` is `:749`, the idle broadcast `:752-754` | Feasibility | IN SCOPE | citations corrected |
| 38 | WU-5 DoD 5's ":3176-3180 pattern" sets `tdOnTurnEnd`, not `tdOnIdleCompletion` | Feasibility | IN SCOPE | says the same record-update idiom; `tdOnIdleCompletion` is the `TurnDeps` field at `:526` |
| 39 | WU-4 DoD 1 gives only `ConcurrentSpec`'s site lines while naming `WorkerSpec` (~18 sites) and `AgentSpec` (~12) as changing | Feasibility | IN SCOPE | both files' site lists noted as compiler-bound |

## Plan-gate triage (rev 5 → rev 6)

| # | Finding | Reviewer | Bucket | Action |
|---|---|---|---|---|
| 31 | DoD 8's **wake** half has no positive named test — every `peerNotifySpec` case asserts a `Just recorder` counter, so a change that appends the notice but drops the `tdOnIdleCompletion` fire keeps every test green | Completeness | IN SCOPE | WU-5 DoD 5 adds two cases: (a) `tdOnIdleCompletion = Nothing` (the CLI shape) still writes the notice to the originator's sidecar; (b) a delivered peer notice drives the real `wakeIdleSession` and the idle originator takes a wake turn |
| 32 | The CLI first-turn-with-children case leaves DW-1/DW-6 uncovered — no notice until the peer next runs a turn, and the amendment names only the missing *wake* | Completeness | IN SCOPE | §"Backward compatibility and rollback" states the consequence and the requirements amendment is extended to name it |
| 33 | No rollback / backward-compatibility statement | Completeness | IN SCOPE | new §"Backward compatibility and rollback" |
| 34 | The engine path's notice-field sources are implied but not named in WU-5 (title, agent, last reply, question) | Completeness | IN SCOPE | WU-5 DoD 2 names them: `smDescription` (session.json), `arAgent`/`smAgentName`, `lastAssistantText`, `apQuestion`/`gateOpcodeOf` |

## Plan-gate triage (rev 4 → rev 5)

| # | Finding | Reviewer | Bucket | Action |
|---|---|---|---|---|
| 27 | The wake guard's **positive** half has no named test — reverting to `idleWakeText` alone keeps every named test green | Completeness | IN SCOPE | WU-5 DoD 5 adds: a `idleWakeText` wake turn whose drained batch is an `InCompletion` notice ⇒ one notice |
| 28 | The first-turn `hasRunningChildren` gate has no named test, and nothing asserts the later notify when the last child finishes | Completeness | IN SCOPE | WU-4 DoD 5 adds both (gate suppresses; the gateway path notifies when the last child finishes) |
| 29 | WU-4 DoD 4: when the gate suppresses, is `aswOnIdleCompletion` also skipped? An empty-batch wake turn would still run a spurious synthetic turn | Completeness | WARNING → IN SCOPE | DoD 4: the gate suppresses the notice **and** the wake hook |
| 30 | WU-4 DoD 4's "its idle transition comes later through the engine path when those children finish" is false on the CLI (`tdOnIdleCompletion = Nothing`) | Completeness | WARNING → IN SCOPE | DoD 4 states the CLI consequence and ties it to the accepted gateway-only wake |

## Plan-gate triage (rev 3 → rev 4)

| # | Finding | Reviewer | Bucket | Action |
|---|---|---|---|---|
| 20 | The wake guard keyed on `idleWakeText` over-suppresses: `wakeIdleSession` uses that same input for a wake caused by an ordinary sub-agent completion (`Send.hs:592`, `:507`), so a peer woken by its own child's completion would lose its DoD 1 notice | Completeness | IN SCOPE | WU-5 DoD 2: skip only when the turn is a synthetic wake **and** the batch `readAndClearCompletions` drained was peer notices only (a `noticeWake` flag set in `runTurnBody`); a completion-woken peer still notifies |
| 21 | The first-turn notice has no `hasRunningChildren` gate — a peer that spawned `AGENT_START` children during its first turn is not idle yet (`buildChildRegistryAdapter` gives a handoff peer a child registry) | Completeness | IN SCOPE | WU-4 DoD 4: the handoff callback checks `hasRunningChildren runtime childSid` and skips the notice while the peer has running children (the later engine-path idle will notify) |
| 22 | `allInjections` still cited `:96-98` in the body (triage row 17 claimed `:96-99`) | Feasibility, Completeness | IN SCOPE | citation fixed to `:96-99` |
| 23 | WU-1 DoD 4's declared import list (`Data.Text` + `Seal.Core.Types`) cannot do the `Cc`/`Cf`/`Zl`/`Zp` filter — `Data.Text` has no general-category predicate | Feasibility | IN SCOPE | WU-1 imports `Data.Char (GeneralCategory (..), generalCategory)` (the `Analyze/Types.hs:25,182` precedent) |
| 24 | The verification commands pipe `cabal` through `tail` — forbidden by `AGENTS.md` (SIGPIPE) | Feasibility | IN SCOPE | redirect to a file, then read the file |
| 25 | WU-5 DoD 4 must extend `TurnEngine.hs:72`'s `import Seal.Channel.Caps (ChannelCaps)` to `AskPrompt (..)` | Feasibility | IN SCOPE | named in WU-5 DoD 4 |
| 26 | WU-1's "no bare `]`" property collides with the header's own `… input]` and the truncation marker | Feasibility | IN SCOPE | WU-1 DoD 6: the property is scoped to the **peer-supplied fields**, not the harness's own brackets |

## Execution-time notes (WU-4 adversarial review, attempt 1)

| # | Finding | Reviewer | Bucket | Action |
|---|---|---|---|---|
| E2 | The first-turn `hasRunningChildren` gate can read False while a just-spawned grandchild is still registering: `spawnCallback` runs inside the forked thread (Delegation.hs:915-918), while the peer's own callback runs from another forked thread (Delegation.hs:973). A peer whose last tool call was `AGENT_MANAGE start` (background) can produce a spurious "is waiting for input" notice | WU-4 adversarial r1 | PRE-EXISTING (the register-in-fork shape predates this change) | **Recorded limitation**: narrow window; the notice says "waiting for input" for a peer with a child that has not registered yet. File an issue; fixing means registering synchronously before the fork returns (Delegation.hs, out of this change's risk budget) |
| E3 | DoD 5's "exactly one notice line on the real first-turn path" test | WU-4 adversarial r1 | IN SCOPE | **Added** (attempt 2): WorkerSpec drives the real `mkDelegateWorker` top-level first turn through `agentManageOp` and asserts the originator's sidecar has exactly one peer-notice line. Mutation-checked: injecting a second append fails it (`expected: 1, but got: 2`) |
| E8 | A def-resolution failure (`crChildSession = Nothing`) delivered nothing at all — a regression from attempt 1 (before: `completionMessage` was appended) | WU-4 adversarial r2 | IN SCOPE | `deliverPeer`'s `Nothing` arm appends `completionMessage` (when `notify`) and fires the wake, as before; new test in `AgentHandoffSpec` |
| E4 | DoD 12 guard missing | WU-4 adversarial r1 | IN SCOPE | `AgentSpec` "AGENT_START child completion is unchanged" added |
| E5 | `hasRunningChildren` gate untested | WU-4 adversarial r1 | IN SCOPE | `AgentHandoffSpec` "a peer that still has a running child is NOT reported waiting for input" added (mutation-checked: fails when the gate is removed) |
| E6 | spawn-record `arNotify` untested | WU-4 adversarial r1 | IN SCOPE | WorkerSpec "writeSpawnRecord writes arNotify from ctNotify" added (both True and False) |
| E7 | Orphaned `exitReasonText` haddock; stale `handleHandoff` / `encodeHandoffSpawnInfos` prose | WU-4 adversarial r1 | IN SCOPE | doc comments restored/updated |

## Execution-time refinement (WU-1 adversarial review, attempt 3)

| # | Finding | Reviewer | Bucket | Action |
|---|---|---|---|---|
| E1 | DoD 6's property wording said no peer field can contain a bare `]`, but the reply — per design §3 — keeps its brackets and gets only the `| ` prefix | WU-1 adversarial r3 | CONSTRAINT CORRECTION | wording refined to match design §3: single-line fields are bracket-neutralised; the reply is prefixed per line |

## Plan-gate triage (rev 2 → rev 3)

| # | Finding | Reviewer | Bucket | Action |
|---|---|---|---|---|
| 11 | A synthetic wake turn re-fires the notice: the originator's wake is itself a `runSessionTurn` (Send.hs:592, input `idleWakeText`) whose cleanup broadcasts idle, so a peer woken by a notice notifies its own originator — a notice causing a notice (constraint 2, DoD 7/9) | Completeness | IN SCOPE | WU-5 DoD 2: the idle notify is skipped when the turn's input is `idleWakeText` (a synthetic wake), plus a named test |
| 12 | `Agent.hs:1115` is the handoff's own `ChildTask`, which must carry the parsed `notify`, not `True` | Completeness | IN SCOPE | WU-4 DoD 1: the two `AGENT_START` parsers pass `True`; `:1115` passes the parsed flag |
| 13 | The spawn record carrying `arNotify` has no named test (whole-life "off" rests on it) | Completeness | IN SCOPE | WU-4 DoD 5 adds: a real `writeSpawnRecord` run (or `mkDelegateWorker` on the spawn record) writes `arNotify` = the task's `ctNotify` |
| 14 | WU-5 DoD 3's provider-resolution `PeerFailed` path has no named test | Completeness | IN SCOPE | WU-5 DoD 5 adds the provider-resolution-failure case (a turn whose provider cannot resolve) |
| 15 | `contentTruncatedMarker` and `capHeader` are **not** exported by `Seal.ISA.Ops.Session` (its export list ends :31) — `PeerNotice` cannot import them | Completeness | IN SCOPE | WU-1 DoD 4: `PeerNotice` owns its own cap helper + marker literal (the same text, `"\n[content truncated]"`, in the module); no export change to `Session` |
| 16 | WU-2's heading still advertises "the `FromJSON` fix" that its own Out-of-scope note drops | Completeness | IN SCOPE | heading corrected |
| 17 | Citation slop: `Session` export list ends :30 not :31; `ChildTask` spans :326-356 not :358; `allInjections` :96-99 not :96-98; `"running"`/`"handoff"` :168-169 not :169-170 | Feasibility | IN SCOPE | citations corrected |
| 18 | WU-4 DoD 5 listed `:610-611` under "expectations that move" — they assert `repo`/`branch` in `toDesc`, which survive | Feasibility | IN SCOPE | `:610-611` marked as not moving |
| 19 | WU-1's "depends only on `Seal.Core.Types`" is unclear given the cap helper's source | Feasibility | IN SCOPE | names the imports: `Data.Text` + `Seal.Core.Types`; cap helper on `T.length` |

## Plan-gate triage (rev 1 → rev 2)

| # | Finding | Reviewer | Bucket | Action |
|---|---|---|---|---|
| 1 | `lookupKey` is **not** exported from `Seal.ISA.Ops.Session` (its export list :15-31); it lives in `Seal.ISA.Ops.Session.SearchSchema:47` | Feasibility | IN SCOPE | WU-4 DoD 2 imports `lookupKey` from `SearchSchema` and names the import in WU-4's file scope |
| 2 | `Set (Text, AskKind)` cannot compile — `AskKind` derives only `(Eq, Show)` (`AskReply.hs:176-179`), no `Ord` | Feasibility | IN SCOPE | WU-5 DoD 4 uses a per-turn `IORef [(Text, AskKind)]` with `elem` (Eq suffices); no `AskReply.hs` change |
| 3 | WU-5's fixture cannot use `SendSpec`'s local `mkSendDepsWith` / `testTurnAdapter` (the module exports only `spec, turnFailureSpec`) | Feasibility | IN SCOPE | WU-5 adds an exported `peerNotifySpec :: Spec` **inside** `test/Seal/Gateway/SendSpec.hs` (the `turnFailureSpec` precedent, :3450, wired at `Main.hs:384`) instead of a new module |
| 4 | DoD 12 (`AGENT_START` completion unchanged) has no named test | Completeness | IN SCOPE | WU-4 DoD 5 names the guard: `AgentSpec.hs:1219`, `ProviderIdentitySpec.hs:195` stay green, plus one new assertion that an `AGENT_START` callback still appends `completionMessage` (not the peer notice) |
| 5 | The gate-asking branch has no engine-path test | Completeness | IN SCOPE | WU-5 DoD 5 adds a gate case asserting `pqGateOpcode` and **no** prompt JSON / **no** `SESSION_SEND` |
| 6 | The tests pinning today's handoff text are not named | Completeness | IN SCOPE | WU-4 DoD 5 names `AgentHandoffSpec:581` (sidecar content → peer notice), `:610` (`toDesc`), `:169` (the result still says "handoff"-ish) and says which must move |
| 7 | No corrupt-`agent.json` test | Completeness | IN SCOPE | WU-2 DoD 4 adds a corrupt-file case (`agent.json` not valid JSON ⇒ `readPeer` returns `Nothing`) |
| 8 | `AgentRecord` `FromJSON` → `mkSessionId` is unrelated to any Done-when and redundant (`readPeer` catches) | Scope | IN SCOPE | **Dropped from WU-2**; filed as a follow-up issue, not this change |
| 9 | The `\| ` reply prefix and the 600/240 caps alter the frozen "What the user sees" block | Scope | OPERATOR SIGN-OFF | **Signed off 2026-12-30** (operator chose "Accept prefix + caps"); recorded as an amendment in the requirements and in WU-1 DoD 4 |
| 10 | WU-2's file scope listed `src/Seal/ISA/Ops/Session.hs` "(any AgentRecord literal, if one exists)" — none exists | Scope | IN SCOPE | removed from WU-2's scope |

## What this builds

An `AGENT_MANAGE action=handoff` **peer** (a top-level session spawned by
another session) tells the session that spawned it (the **originator**) when it
has stopped thinking and is waiting for input — idle, or blocked on a question
or an approval gate. One notice per idle transition, durable through the
existing completion sidecar + wake hook, naming the peer, its state, its last
reply and (when asking) its question. Never for a working peer, never for a
failed peer reported as waiting, never transitively, and never at all when the
handoff was made with `notify=false`.

## Order

`WU-1 → WU-2 → WU-3 → WU-4 → WU-5 → WU-6` — **each WU leaves the tree compiling
and its own tests green.**

Why this order:

- **Pure module first, wiring later.** `Seal.Agent.PeerNotice` is pure and
  depends only on `Seal.Core.Types`; the render tests (WU-1) fail first and need
  nothing else.
- **The record and its reader before the readers' callers.** `arNotify` +
  `readPeer` (WU-2) and the `InPeerNotice` marker (WU-3) are the two things the
  hooks consume; both are independently testable.
- **The spawn side before the turn side.** WU-4 writes the flag and turns the
  handoff callback's message into the peer notice; WU-5 hooks the engine's idle
  and ask points, which require `readPeer`, `PeerNotice` and `arNotify` to exist.
- **A test that would go red moves with the change that makes it red**: the
  `ChildTask` arity sites and `AgentRecord` construction sites go with WU-4 and
  WU-2 respectively (they fail the build, not a test).

---

## WU-1 — `Seal.Agent.PeerNotice`: the notice text, pure

**Depends on**: none

**DoD**
1. New module `src/Seal/Agent/PeerNotice.hs`, exposed in
   `seal-harness.cabal` (beside `Seal.Agent.Injection` :377), exporting
   `PeerState (..)` (`PeerIdle | PeerAsking | PeerFailed` — exactly the three
   frozen words, no fourth), `PeerQuestion (..)` (`pqText :: Maybe Text`,
   `pqGateOpcode :: Maybe Text`), `PeerNotice (..)`, `peerNoticeMessage ::
   PeerNotice -> Text`, `gateOpcodeOf :: Text -> Maybe Text`,
   `resultTextFor :: Bool -> Text`.
2. `peerNoticeMessage` renders the frozen "What the user sees" blocks, with the
   reply block prefixed `| ` and peer-supplied fields sanitised:
   - idle header `[session <id> "<title>" is waiting for input]`; asking
     `… is waiting for an answer]`; failed `… failed]`;
   - no title ⇒ `[session <id> <agent> is waiting for input]`, no agent either ⇒
     `[session <id> is waiting for input]`;
   - `agent=<agent> child_session=<id>` is the second line;
   - idle body `It finished its turn and has nobody to answer.`, then
     `Its last reply:` and a `| `-prefixed block; asking body `It asked a question
     and cannot continue until someone answers it.` then `Question (1 open):` and
     the question; failed body `Its last turn failed: <cause>.`;
   - `lastReply = Nothing` ⇒ the `Its last reply:` line and its block are omitted
     entirely (as `completionMessage` omits its summary line today);
   - the next-step line is `Reply with SESSION_SEND to <id>, or NO_REPLY if no
     action is needed.` (idle), `Reply with SESSION_SEND mode="answer" to <id> to
     answer it, or NO_REPLY if the person should answer instead.` (asking, a
     question), `Reply with SESSION_SEND to <id> to start it again, or NO_REPLY
     if no action is needed.` (failed), and `NO_REPLY.` for a gate.
3. `gateOpcodeOf` extracts the leading opcode token from a confirmation prompt
   (`"Allow <OPNAME> <json>? [y/N] "`), returning `Nothing` when the prompt is
   not that shape. A gate notice renders `It is waiting for approval to run
   <OPNAME> and cannot continue until a person approves it. You cannot approve
   it for them.` — **never the prompt's JSON** (frozen constraint 4) and **no
   `SESSION_SEND` line** (a gate cannot be answered by one).
4. Sanitisation: every peer-supplied field (title, agent, question, gate opcode,
   cause) drops control/format/separator chars (`Cc`, `Cf`, `Zl`, `Zp`), maps
   `[`, `]`, `"` to `(`, `)`, `'`, and collapses newlines; the reply block's
   lines are prefixed `| ` so no peer line starts at column 0. Caps: reply 600
   chars, question 240, with the repo's truncation marker (`"\n[content truncated]"`,
   the same text as `contentTruncatedMarker`) appended **outside** the prefixed
   block. `PeerNotice` owns its own cap helper (pure, on `T.length` — not
   `OutputTransform`'s byte-based one) and that literal: `capHeader` and
   `contentTruncatedMarker` live in `Seal.ISA.Ops.Session` and are **not**
   exported (its export list ends :30), so `Session.hs` is not touched.
   `Seal.Agent.PeerNotice` imports `Data.Text`, `Data.Char`
   (`GeneralCategory (..)`, `generalCategory` — the `Analyze/Types.hs:25,182`
   precedent for dropping `Cc`/`Cf`/`Zl`/`Zp`) and `Seal.Core.Types` (`SessionId`,
   `sessionIdText`). (Both
   the prefix and the caps are operator-signed-off deviations from the frozen
   example — requirements amendment, 2026-12-30.)
5. `resultTextFor False` = `You will NOT be told when this session stops
   thinking — notifications are off for it. Use SESSION_GET with the session_id
   to read its transcript.`; `resultTextFor True` = `You will be told when this
   session stops thinking and is waiting for input.\nUse SESSION_GET with the
   session_id to read its transcript.`
6. New spec `test/Seal/Agent/PeerNoticeSpec.hs`, wired into `seal-harness.cabal`
   (test `other-modules`) and `test/Main.hs`, covering: all three states; the
   no-title form; the no-last-reply form; the gate form (asserts the block
   contains **no** tool JSON and **no** `SESSION_SEND`); both `resultTextFor`
   strings; caps; and a QuickCheck property scoped to the **peer-supplied
   fields** (title, agent, question, gate opcode, cause, reply). Per design §3:
   the single-line fields (title, agent, question, gate opcode, cause) can
   contain neither a marker nor a bare `]` nor a column-0 line; the **reply**
   keeps its newlines and brackets but every line is prefixed `| `, so no reply
   line begins at column 0 and it cannot forge a harness line. The harness's own
   `… input]` header and the truncation marker are exempt (row 26).

**File scope**
- `src/Seal/Agent/PeerNotice.hs` (new)
- `seal-harness.cabal`
- `test/Seal/Agent/PeerNoticeSpec.hs` (new)
- `test/Main.hs`

---

## WU-2 — `AgentRecord.arNotify` and `readPeer`

**Depends on**: none

**DoD**
1. `AgentRecord` gains `arNotify :: !(Maybe Bool)`; `ToJSON` emits `"notify"`
   and `FromJSON` reads `.:? "notify"` (absent ⇒ `Nothing` ⇒ on). Every
   construction site is updated: `test/Seal/Agent/Runtime/AgentRecordSpec.hs:130`
   and `test/Seal/Gateway/SubagentsSpec.hs:364` (`recNoGoal` is an update, no
   change), and `src/Seal/Agent/Runtime/Delegation/Worker.hs:970`
   (`writeSpawnRecord` — see WU-4; this WU adds the field where it is
   constructed).
2. `readPeer :: SealPaths -> SessionId -> IO (Maybe (SessionId, Bool))` in
   `Seal.Agent.Runtime.AgentRecord`: `Nothing` when
   `sessionDir paths sid </> "agent.json"` is absent; otherwise the record's
   `(arParentSession, fromMaybe True arNotify)`. The whole read is wrapped in
   `catch SomeException` → `Nothing`.
3. Tests (`AgentRecordSpec`): `arNotify` round-trip; absent ⇒ `Nothing`/on;
   `settleRunRecord` preserves `arNotify`; `readPeer` returns the pair for a
   peer record, `Nothing` for a nested child, for a missing file, and for a
   **corrupt** `agent.json` (not valid JSON) — the `catch SomeException` path.

**File scope**
- `src/Seal/Agent/Runtime/AgentRecord.hs`
- `test/Seal/Agent/Runtime/AgentRecordSpec.hs`
- `test/Seal/Gateway/SubagentsSpec.hs`
- `src/Seal/Agent/Runtime/Delegation/Worker.hs` (only the `writeSpawnRecord`
  construction's new field)

**Out of scope** (follow-up issue): `AgentRecord`'s `FromJSON` parses
`parentSession`/`childSession` with the partial `mkSystemSessionId`
(`AgentRecord.hs:147-148`); a corrupt record can `ErrorCall` for every reader.
Unrelated to this feature — `readPeer` catches it here; file an issue instead.

---

## WU-3 — `InPeerNotice`: the marker and its recogniser

**Depends on**: WU-1 (the module whose header this recognises)

**DoD**
1. `Seal.Agent.Injection.Injection` gains `InPeerNotice`, appended to
   `injectionMarkers`; `injectionMarker InPeerNotice` is a **complete synthetic
   header** (a string that satisfies the grammar), not the bare `"[session "`.
2. `classifyInjected` matches `InPeerNotice` by a dedicated guard on the notice
   header grammar — `"[session "`, a valid session id, then `"` or a space, and
   one of `is waiting for input]`, `is waiting for an answer]`, `failed]` ending
   the first line — and the fallback comprehension carries
   `matches InPeerNotice = False` beside the two existing exclusions.
3. `test/Seal/Agent/InjectionSpec.hs`: the new marker is pinned VERBATIM; it is
   added to the spec's local `allInjections` list (`:96-99`) so the round-trip
   QuickCheck covers it; a negative: a human message beginning `[session ` that
   is not a notice stays human-authored; a real notice header classifies as
   `InPeerNotice`.
4. `test/Seal/Session/SearchSpec.hs`: the notice marker does not match under
   `FilterUser` and does under `FilterAny` tagged `AuthorHarness`; a human
   message quoting a notice still matches `FilterUser`.

**File scope**
- `src/Seal/Agent/Injection.hs`
- `test/Seal/Agent/InjectionSpec.hs`
- `test/Seal/Session/SearchSpec.hs`

---

## WU-4 — `notify` on the handoff: task field, spawn record, result text, callback notice

**Depends on**: WU-1, WU-2, WU-3

**DoD**
1. `ChildTask` gains `ctNotify :: !Bool` as its **8th** field
   (`Delegation.hs:326-356`). Every positional construction site gains a value:
   the `AGENT_START` parsers `Agent.hs:779` and `:793` pass `True`, the handoff's
   own construction `:1115` passes the **parsed** `notify` (DoD 2/11), and the
   test sites in `WorkerSpec` (18: :211, 235, 248, 270, 295, 326, 359, 378, 401,
   429, 442, 485, 502, 534, 580, 613, 686, 1159), `AgentSpec` (~12, :933…:1115)
   and `ConcurrentSpec` (6: 125, 129, 396, 425, 443, 567) pass `True`. The
   compiler is the authority for the exact counts. `writeSpawnRecord` writes
   `arNotify = Just (ctNotify task)`.
2. `AGENT_MANAGE` handoff input gains `notify` (boolean, handoff only):
   - `handleHandoff` reads `fromMaybe True (boolField v "notify")`;
   - `authorizeHandoff` refuses a **present** value that is not a JSON boolean —
     `null` included — via the raw key (`lookupKey`, imported from
     `Seal.ISA.Ops.Session.SearchSchema:47` — it is **not** exported by
     `Seal.ISA.Ops.Session`, whose list ends at :30), with the message
     `AGENT_MANAGE handoff: invalid 'notify': expected true or false.`;
   - the input schema gains the `notify` property with the design's description
     (handoff only, default true, what on/off mean, the result text says which
     way it was set);
   - `toDesc`'s handoff clause drops "fire-and-forget" and states that the
     caller is told when the peer stops thinking unless `notify` is false (then
     `SESSION_GET`).
3. `encodeHandoffSpawnInfos` takes the notify flag and renders
   `resultTextFor notify` — the stale "No completion notification will be
   delivered to you" paragraph is gone. Fix the stale "Completion is
   fire-and-forget" comment at `Agent.hs:1082`.
4. **Why one message, not two** (DoD 7): the peer's **first** turn runs the
   worker's `runTurn` (`Worker.hs:555`), never `runSessionTurn` — so WU-5's
   idle hook cannot fire for it, and WU-5's hook has no "already notified"
   state to carry. The paths are disjoint by construction. (State this in the
   WU-4 commit message too; a later change that routes that turn through
   `runSessionTurn` would double-notify.)
   `handleHandoff`'s completion callback appends the **peer notice**
   (`peerNoticeMessage`) instead of `completionMessage result` for a peer, and
   with `notify = False` appends **nothing** and does **not** fire
   `aswOnIdleCompletion`. The failed first turn maps `crStatus` ∈ {`CsFailed`,
   `CsTimeout`, `CsError`, `CsInterrupted`} to `PeerFailed` with
   `exitReasonText (crExitReason r)`. The reply block quotes `crSummary`.
   `completionMessage` itself is untouched (AGENT_START children unchanged).
   **Gate — the peer must really be idle**: when `hasRunningChildren runtime
   childSid` is true the callback appends **nothing** and fires **no** wake hook
   (add `hasRunningChildren` to `Agent.hs`'s `Seal.Agent.Runtime.Registry` import,
   :101-106)
   (a handoff peer gets a child registry from `buildChildRegistryAdapter` and
   can spawn `AGENT_START` children in its first turn; DoD 6). On the gateway its
   idle transition comes later when the last child finishes (the wake turn's
   engine cleanup notifies). On the CLI there is no wake
   (`tdOnIdleCompletion = Nothing`, `Cli.hs:315`) — so in that narrow case the
   notice is not produced until the peer next runs a turn; recorded with the
   accepted gateway-only wake (requirements amendment, 2026-12-30).
5. Tests. `AgentHandoffSpec`:
   - `notify` true / false / `"yes"` (refused) / `null` (refused) / absent (on);
   - the result text both ways;
   - the callback appends the peer notice **and exactly one sidecar line**;
   - `notify=false` appends nothing and does not fire the wake hook;
   - a failed first run yields a `PeerFailed` header;
   - **existing expectations that move** (requirements decision 1): `:581`
     (`T.isInfixOf "done" sidecar` — the sidecar now carries the peer notice, not
     `completionMessage`); `:168-169` (`"running"`/`"handoff"` in the result —
     still true, re-checked, no edit expected). `:610-611` (`toDesc` asserts
     `repo`/`branch`) do **not** move — those survive the edit;
   - `toDesc` no longer says fire-and-forget (new assertion).
   - **spawn record**: a `writeSpawnRecord` run (or the `mkDelegateWorker` path
     that calls it) writes `arNotify` equal to the task's `ctNotify` — both
     `True` and `False`.
   - **first-turn gate**: a worker that spawns `AGENT_START` children in its
     first turn ⇒ the callback appends nothing and fires no wake; and on the
     gateway path, once the last child finishes, the peer's idle cleanup
     notifies the originator.
   - **one message on the real first-turn path** (DoD 7 end-to-end): drive
     `mkDelegateWorker`'s production first turn (the `Worker.hs:555` `runTurn`
     path — `writeSpawnRecord` + the turn, not a stub that skips it) and assert
     the originator's sidecar gains **exactly one** peer-notice line — so a
     future change that also routes that turn through `runSessionTurn` fails.
   **DoD 12 guard**: `AgentSpec.hs:1219` (`completionMessage — anti-polling
   text`) and `ProviderIdentitySpec.hs:195` (provider identity in
   `completionMessage`) stay green untouched, and one new assertion that an
   `AGENT_START` callback still appends `completionMessage` — never the peer
   notice.
6. `cabal build all` and `cabal test` green; `hlint` no hints.

**File scope**
- `src/Seal/Agent/Runtime/Delegation.hs`
- `src/Seal/Agent/Runtime/Delegation/Worker.hs`
- `src/Seal/ISA/Ops/Agent.hs`
- `test/Seal/ISA/Ops/AgentHandoffSpec.hs`
- `test/Seal/ISA/Ops/AgentSpec.hs`
- `test/Seal/Agent/Runtime/Delegation/WorkerSpec.hs`
- `test/Seal/Agent/Runtime/Delegation/ConcurrentSpec.hs`

---

## WU-5 — The two hooks: idle and asking, in the turn engine

**Depends on**: WU-1, WU-2, WU-3

**DoD**
1. `Seal.Core.TurnEngine` exports a guarded helper that appends a peer notice to
   the originator's sidecar and fires `tdOnIdleCompletion` for the originator —
   `readPeer paths sid` → `Nothing` ⇒ no-op; `Just (originator, False)` ⇒ no-op
   (nothing delivered, nothing woken). The helper catches `SomeException` and
   logs, so a failure cannot fail the turn.
2. **Idle**: in `runSessionTurnWithAttachments`'s bracket cleanup, inside the
   `else` that broadcasts `idle` (`TurnEngine.hs:749-754`, after the
   `hasRunningChildren` gate), call the helper with `PeerIdle` (or `PeerFailed`
   when `sessionLastTurnFailed` says the turn failed or `isAborted`).
   **Disjoint from the first turn** (DoD 7): the peer's first turn is the worker's
   `runTurn` (`Worker.hs:555`), which never reaches this cleanup — so this hook
   fires only for later turns and needs no "already notified" state.
   **Field sources** (engine path): title from `smDescription` (`session.json`),
   agent from `arAgent` (`agent.json`) with `smAgentName` as the fallback, last
   reply from `lastAssistantText` over the conversation tail, question/opcode
   from `apQuestion` via `gateOpcodeOf`.
   **Guard — a notice must never cause a notice**: skip the notify when the
   turn was a synthetic wake (`input == idleWakeText`, `Seal.Agent.Injection:139`)
   **and** the batch `readAndClearCompletions` drained at the turn's start was
   peer notices only. A wake turn is itself a `runSessionTurn` (`Send.hs:592`)
   whose cleanup broadcasts idle, so without the guard a peer woken by a notice
   would notify its own originator and cascade (constraint 2, DoD 7/9). Keying
   on `idleWakeText` alone would over-suppress: `wakeIdleSession` uses the same
   input for a wake caused by an ordinary sub-agent completion (`Send.hs:507`),
   and a peer woken by its own child's completion must still notify (DoD 1).
   Implementation: `runTurnBody` records in an `IORef Bool` whether the drained
   completion batch was non-empty and every entry was a peer notice
   (`classifyInjected` = `InPeerNotice`); the cleanup reads it.
3. **Provider-resolution early return** (`TurnEngine.hs:672-697`): the same
   helper is called after `reportTurnFailure`, with `PeerFailed` and the
   `renderCause` wording (no `hasRunningChildren` gate — deliberate, design §6).
4. **Asking**: `wrapCapsForAsking` lives in `TurnEngine.hs` (not `Broadcast`);
   extend `TurnEngine.hs:72`'s `import Seal.Channel.Caps (ChannelCaps)` to
   `ChannelCaps (..), AskPrompt (..)`;
   `askAwareCaps` (`TurnEngine.hs:950`) becomes
   `wrapCapsForAsking … (wrapCapsForAskStatus …)` — one wrapped value feeding
   both `teCaps` and `buildSessionRegistry`'s caps (never wrapped twice). The
   wrap fires the notice immediately before the inner `ccPrompt`, dedups on the
   question identity in a per-turn `IORef [(Text, AskKind)]` (`elem` — `AskKind`
   has no `Ord`, only `Eq`/`Show`, so a `Set` does not compile and
   `AskReply.hs` is not touched), and honours
   `notify` and the peer gate. For `AkAskHuman` the notice carries the question
   text; for `AkGate` only `gateOpcodeOf apQuestion`. The swallow-catch wraps
   **only** the notify action, never the inner `ccPrompt`.
5. Tests live **inside `test/Seal/Gateway/SendSpec.hs`** as a second exported
   spec (`peerNotifySpec`, the `turnFailureSpec` precedent at :3450, wired in
   `Main.hs` beside :384): the fixture builders `mkSendDepsWith` (:434),
   `seedSession` (:526) and `testTurnAdapter` (:3717) are local to that module and
   cannot be imported by a new spec. It drives `runSessionTurn` with
   `TurnDeps { tdOnIdleCompletion = Just recorder }` (the same record-update idiom
   as `:3176-3180`, which sets `tdOnTurnEnd`; `tdOnIdleCompletion` is a real
   `TurnDeps` field, `TurnEngine.hs:526`)
   and asserts on **content** read from seeded files — the peer's id, title,
   agent, `lastAssistantText` reply (and the question for the asking case):
   - idle ⇒ one sidecar line + recorder 1; a second turn ⇒ two;
   - `notify=false` ⇒ empty + 0; asking-off too;
   - busy originator ⇒ sidecar only; a peer with a running child ⇒ none;
   - failed / stopped ⇒ `PeerFailed`; a two-level chain ⇒ the grand-originator's
     sidecar stays empty;
   - asking once per distinct question (a blocking stub);
   - **the gate case**: `pqGateOpcode` set, and the sidecar line contains **no**
     prompt JSON and **no** `SESSION_SEND` (constraint 4 / DoD 4);
   - **wake guard (negative)**: a peer originator woken by a notice (a turn whose
     input is `idleWakeText` whose drained batch was peer notices only) emits
     **no** notice of its own (a notice never causes a notice);
   - **wake guard (positive)**: the same `idleWakeText` wake turn whose drained
     batch was an `InCompletion` sub-agent completion **does** notify;
   - **provider-resolution failure**: a later turn whose provider cannot resolve
     yields `PeerFailed` in the originator's sidecar;
   - **the last child finishes** (the WU-4 reviewer's flagged gap): a peer that
     spawned children keeps silent while they run, and once the last one
     finishes the peer's idle cleanup notifies the originator (a later turn of
     the peer, with no running children, appends the notice);
   - **delivery without a wake** (the CLI shape, `Cli.hs:315`): with
     `tdOnIdleCompletion = Nothing` the notice is still written to the
     originator's sidecar — delivery must not depend on the wake;
   - **the wake actually happens**: a delivered peer notice drives the real
     `wakeIdleSession` (`Send.hs:360`, `:592`) and an idle originator takes its
     wake turn (an `idleWakeText` request appears), rather than being counted by
     a stub;
   - the notice is not UI-surfaced.
6. `cabal build all` and `cabal test` green; `hlint` no hints.

**File scope**
- `src/Seal/Core/TurnEngine.hs`
- `test/Seal/Gateway/SendSpec.hs` (the new exported `peerNotifySpec`)
- `test/Main.hs`

---

## WU-6 — Full gate and close-out

**Depends on**: WU-1..WU-5

**DoD**
1. `make check` green (build + test + lint + frontend tests and lint).
2. `hlint src/ test/` reports no hints.
3. The operator decisions are quoted in the PR body: the `| ` reply prefix and
   the 600/240 caps (signed off, requirements amendment 2026-12-30) and the
   gateway-only wake (signed off 2026-12-30 — the CLI delivers the notice but
   does not wake an idle originator); plus the two new files.
4. Every Done-when item in the frozen requirements (1–13) is named in the PR
   body with the test that proves it.

**File scope**
- none beyond fixes the gate surfaces.

---

## Backward compatibility and rollback

- **A record written before this change** (`agent.json` with no `notify` key)
  decodes as `arNotify = Nothing`, which `readPeer` reads as **on** (WU-2 DoD 1)
  — an existing peer keeps notifying; no migration.
- **A rollback of the engine hooks** leaves `agent-completions.jsonl` as it was:
  the peer notice is written by the shared `appendCompletionToSidecar`
  (`Transcript.hs:820`) as a plain user-role `Message` line, the same shape an
  older build drains through `readAndClearCompletions` (`TurnEngine.hs:1010`).
  An older build therefore delivers a leftover peer notice as an ordinary
  completion message — degraded wording, nothing crashed or lost.
- **The `notify` field is additive**: an older build reading a record that has it
  ignores the unknown key (`.:?` tolerant decode), so a peer written by this
  change still loads there.
- **Accepted CLI consequence** (amended in the requirements, 2026-12-30): on the
  CLI there is no wake (`tdOnIdleCompletion = Nothing`, `Cli.hs:315`). A peer
  spawned from a CLI session — including one whose first turn spawned
  `AGENT_START` children, where the first-turn gate suppresses the notice —
  notifies its originator only when it next runs a turn. Nothing is lost; the
  notice is delayed.

## Verification commands

Each WU runs, from the dev shell (`nix develop` — always redirect, never pipe
Haskell binaries to `head`/`tail`):

```bash
cabal build all >build.log 2>&1; sed -n '1,80p' build.log
cabal test >test.log 2>&1;       sed -n '1,120p' test.log
hlint src/ test/                 # must report: No hints
```

(Never pipe a Haskell binary to `head`/`tail`: the RTS ignores SIGPIPE and the
command hangs — `AGENTS.md`. Redirect, then read the file.)

WU-6 additionally runs `make check`.
