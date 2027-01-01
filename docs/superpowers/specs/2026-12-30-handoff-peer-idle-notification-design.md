# Handoff peer idle notification — Design

**Status**: rev 13 (design gate complete; plan-gate reconciliations applied)
**Branch**: `feat/handoff-peer-idle-notice`
**Requirements**: `docs/superpowers/requirements/2026-12-30-handoff-peer-idle-notification-requirements.md` (frozen)

## 0. Triage log

### Round 1 (design rev 1 → rev 2)

| # | Finding | Reviewer(s) | Bucket | Action |
|---|---|---|---|---|
| 1 | A gate prompt (`buildConfirmationPrompt` = `"Allow " <> opName <> " " <> JSON of input`, Loop.hs:1230) carries the opcode's **tool input** into the originator's context; frozen constraint 4 says "never tool input" | Designer, CTO, Security | IN SCOPE | §5: a gate's notice names the **opcode only**, never the prompt's JSON; pure `gateOpcodeOf` extracts the leading `Allow <OPNAME>` token |
| 2 | The asking notice's next step (`SESSION_SEND mode="answer"`) cannot answer a gate in the web wiring (`deliverNextAnswerResolvedId` uses `DsButtons`, AskReply.hs:657-663) | Designer, CTO | IN SCOPE | §3/§5: a gate's next step says only the person can approve it in the interface — no `SESSION_SEND` line |
| 3 | §5 proposed a 4th state word (`PeerApproval`/"waiting for approval") and D6 rejected it — the doc contradicts itself | Designer, CTO, PM | IN SCOPE | §5's aside deleted; §3 states the complete 3-constructor `PeerState` once |
| 4 | The `failed` state's text is never written; no header/body/next-step; no title-absent form | Designer | IN SCOPE | §3 gives all three states rendered, plus the no-title form |
| 5 | Failed **cause** vocabulary unnamed (`"stopped"` is a turn-end word, not a cause) | Designer | IN SCOPE | §6: first turn `exitReasonText (crExitReason r)`; later turns `renderCause` over `FailureCause` (`Seal.Transcript.TurnFailure:45-50`) |
| 6 | `notify` schema description and `AGENT_MANAGE` `toDesc` handoff clause not written down | Designer, PM | IN SCOPE | §7.5 gives both strings verbatim |
| 7 | The quoted reply has no bound | Designer, Security | IN SCOPE | §3: caps on reply/question (240 / 600, same `capHeader` idiom as `searchHeaderBytes`) |
| 8 | `notificationOffText` / `peerOfRecord` exported with no caller | Designer, CTO | IN SCOPE | §3: `resultTextFor :: Bool -> Text` owned by `PeerNotice` and called from `encodeHandoffSpawnInfos`; `peerOfRecord` dropped (`readPeer` returns the pair) |
| 9 | `Question (1 open):` count has no source | Designer, CTO | IN SCOPE | §3: rendered as the literal `1`; a blocked turn has exactly one open ask — pinned by a two-question test |
| 10 | Asking hook has no seam where §5 put it (`webTurnCaps` has no `SealPaths`/`TurnDeps`, Send.hs:1273) and would be web-only (channel parity) | CTO, Security | IN SCOPE | §5: hook moves to the engine's `askAwareCaps` wrap (TurnEngine.hs:950) — every surface and every channel already goes through it, with `td` and `sid` in scope. No `webTurnCaps` signature change |
| 11 | Once-per-turn `askingNotifiedRef` suppresses a second, *different* question in one turn | CTO, Security, PM | IN SCOPE | §5: dedup keys on the **question identity** (`AskPrompt` text + kind), not turn position |
| 12 | `readAgentRecord` can throw: `AgentRecord`'s FromJSON uses the partial `mkSystemSessionId` (AgentRecord.hs:147; Core.hs:78) | Security | IN SCOPE | §2: parse with `mkSessionId`, `Left` ⇒ decode fails ⇒ `Nothing`; plus `readPeer` catches `SomeException` |
| 13 | Sanitiser misses the bytes that break the notice structure: peer lines can forge a `[session …]` header, a `]`, or another marker | Security | IN SCOPE | §3: peer-supplied text escapes `[`/`]`/`"`, every peer line is prefixed, marker literals rejected; QuickCheck property |
| 14 | Marker `[session ` matched by prefix is the loosest in the module and hides operator text that quotes a notice | Security | CONSTRAINT CORRECTION | §3: the recogniser matches the **full first-line grammar** (prefix + session id + ` "` … + one of the three fixed state suffixes + `]`), not a bare prefix. Header text itself is frozen (see Round-1 flags below) |
| 15 | `notify: null` silently means "on" (`boolField` uses `.:?`, Agent.hs:152) | Security | IN SCOPE | §7: the raw-key check treats `A.Null` as "present and not a Bool" ⇒ refused; test pins it |
| 16 | `readPeer` turns `agent.json` into a trust decision on prose | Security | CONSTRAINT CORRECTION | §2: invariant stated (harness-only state; the flag survives settle) + a test that `settleRunRecord` preserves `arNotify` |
| 17 | Done-when 2, 5 (first turn), 7 ("only"), 9 (transitive), 10 (`toDesc`) have no named test; DoD 11 mis-cited (it is 12); "make check" absent | CTO, PM | IN SCOPE | §11 gains six tests and the mis-cite is fixed |
| 18 | `notify=false` is not stated on the asking hook, nor tested | PM | IN SCOPE | §5 states the flag check; §11 adds the asking-off case |
| 19 | Frozen body lines ("It finished its turn…", "Its last reply:", "Reply with SESSION_SEND…") are asserted, not pinned in §3 | PM | IN SCOPE | §3 reproduces the frozen blocks; §11 pins each literal |
| 20 | `ctNotify` is the **8th** field, not the 7th; "38 sites" was unverified | CTO | IN SCOPE | §7: 8th field; 35 positional test sites + 3 in `src/` (counted) |
| 21 | `tdOnIdleCompletion` is unobservable under scripted providers (`sdEnableIdleWake = False`, Send.hs:360) | CTO | IN SCOPE | §11: the engine spec drives `TurnDeps` directly with `tdOnIdleCompletion = Just recorder` (the pattern `SendSpec:3179` already uses) |
| 22 | `Seal.Core.PeerNotifySpec` missing from cabal + `test/Main.hs` rows | CTO | IN SCOPE | §10 rows added |
| 23 | Stale comment "Completion is fire-and-forget" (Agent.hs:1082); `[idle-diag]` logging on the hot path; the `authorHarness`-label promise | CTO, Security | PRE-EXISTING | §12 notes; not this change's |
| 24 | D7 sanitisation is new user-visible behaviour no requirement asks for | PM | NEW REQUIREMENT | Declined as scope: it is a constraint-4 (no secrets) + constraint-5 (told the truth) mechanism, not a new behaviour — recorded in §12 for the operator |
| 25 | Frozen marker shape `[session ` deviates from the house's machine-shaped markers (`[harness: …]`, `[subagent `) | Designer | CONSTRAINT CORRECTION | Flagged for the operator in §12; the recogniser is tightened (row 14) either way |
| 26 | Frozen example states the peer id twice (`… [session <id> "…"]` + `child_session=<id>`) and uses `child_session=` where `SESSION_SEND` takes `session_id` | Designer | CONSTRAINT CORRECTION | Flagged in §12; text kept as frozen |
| 27 | Naming what started a turn (person vs originator) | Designer | NEW REQUIREMENT | Declined (default) — §12 |

### Round 2 (design rev 2 → rev 3)

| # | Finding | Reviewer | Bucket | Action |
|---|---|---|---|---|
| 28 | The **agent** field is rendered (header + column-0 `agent=` line) but `sanitizeAgentTextField` keeps `[`/`]`/`"`, and a repo-discovered def's `adName` is `repo <> "/" <> adName` (Workdir.hs:753) | Security | IN SCOPE | §3 sanitisation list gains **agent** (and renders `arAgent` when the name is unsuitable) |
| 29 | The truncation marker `\n[content truncated]` (Session.hs:194) contradicts the §3 "no bare `]` / no column-0 line" property | Security | IN SCOPE | §3: the property exempts the harness's own marker; the marker is appended outside the prefixed peer block |
| 30 | §5's swallow-catch scope is ambiguous — if it wraps the inner `ccPrompt` it would absorb `ThreadKilled` at a blocked ask | Security | IN SCOPE | §5: the catch wraps only the notify action, never the inner `ccPrompt` |
| 31 | `catch SomeException` swallows async exceptions (the `runDuty` precedent, TurnEngine.hs:1103-1108) | Security | PRE-EXISTING | §12 note; file an issue |
| 32 | Title uncapped (originator-supplied only, verified) | Security | non-blocking note | §3 states why it is left uncapped |

### Round 3 (design rev 3 → rev 4)

| # | Finding | Reviewer | Bucket | Action |
|---|---|---|---|---|
| 33 | The `\| ` reply-line prefix contradicts the "verbatim" claim for the frozen reply block | Designer | IN SCOPE | §3 keeps the prefix, drops "verbatim", records the visible deviation (§12) |
| 34 | The failed form dropped the frozen next-step contract (`SESSION_SEND` / `NO_REPLY`) | Designer | IN SCOPE | §3 failed form gains `Reply with SESSION_SEND to <id> to start it again, or NO_REPLY…` |
| 35 | `toDesc`'s "do NOT poll" is unconditional — false when notify is false | Designer | IN SCOPE | scoped: "…use SESSION_GET to check; do NOT poll … while notify is on" |
| 36 | CLI: `tdOnIdleCompletion` is `Nothing`, so an idle originator is not woken | Designer | IN SCOPE | §9 stated limitation (delivery still happens; the wake is gateway-only) |
| 37 | First-turn reply source unnamed (`crSummary` vs `lastAssistantText`) | Designer | IN SCOPE | §4 names `crSummary` and why the two agree |
| 38 | Gate body "in the interface" over-specifies (button-less surfaces use a scope word) | Designer | IN SCOPE | §3 gate body says "until a person approves it" |
| 39 | `AGENT_MANAGE`'s retained "status (… NOT for completion checking)" clause contradicts the old handoff text | Designer | PRE-EXISTING | §12 note; file an issue |

### Round 4 (design rev 4 → rev 5)

| # | Finding | Reviewer | Bucket | Action |
|---|---|---|---|---|
| 40 | §5 says the wrap notifies "after the inner prompt registered its ask", impossible — `ccPrompt` is blocking | CTO | IN SCOPE | §5: the notice fires from the ask-registration point (`announceAsk`, AskReply.hs:486/499), the only ordering a `ChannelCaps` wrapper can produce; the residual is bounded (Send.hs:879 routes as an ordinary turn) |
| 41 | Provider-resolution early return (TurnEngine.hs:672-697) skips the bracket ⇒ no notice for a failed peer | CTO | IN SCOPE | §6: the notify is called on that path too |
| 42 | Single-slot `IORef (Maybe (Text, AskKind))` fails its own case (A, B, then A again) | CTO | IN SCOPE | §5: `IORef (Set (Text, AskKind))` |
| 43 | DoD 3/4 content untested at the engine path (counts only) | CTO | IN SCOPE | §11.5: every asserted line is asserted for content from real seeded files |
| 44 | Site counts still unverified (ConcurrentSpec 6, not 3; no "others 2") | CTO | IN SCOPE | §7: counts corrected, "compiler is the authority" |
| 45 | `allInjections` is a hand-maintained local list — the new marker silently misses the round-trip property | CTO | IN SCOPE | §10: `InjectionSpec` row names the `allInjections` update |
| 46 | `FromJSON`→`mkSessionId` is a pre-existing bug fixed here | CTO | IN SCOPE (label) | §10: labelled as a pre-existing fix |
| 47 | CLI no-wake is a deviation from frozen constraint 3, should be an operator flag | CTO | CONSTRAINT CORRECTION | §12 operator item |

### Round 5 (design rev 5 → rev 6)

| # | Finding | Reviewer | Bucket | Action |
|---|---|---|---|---|
| 48 | The idle block's caption still says "verbatim" while §3 prefixes peer lines with `\| ` | Designer | IN SCOPE | caption now reads "with the reply block prefixed `\| ` — row 33" |
| 49 | The no-last-reply sub-form is unspecified | Designer | IN SCOPE | §3: `lastReply = Nothing` omits the `Its last reply:` line and block, as `completionMessage` does today |
| 50 | §0 row 39's action promised a §12 bullet that was not written | Designer | IN SCOPE | §12: stale `AGENT_MANAGE` status clause bullet added |

### Round 6 (design rev 6 → rev 7)

| # | Finding | Reviewer | Bucket | Action |
|---|---|---|---|---|
| 51 | §5's ordering ("after the inner prompt registered its ask") is unimplementable at the wrap (no store handle); the naive readings both misfire | Architect | IN SCOPE | §5: notify **immediately before** the inner `ccPrompt`, justified because every real peer surface blocks; `PeerNotifySpec` uses a blocking stub; residual bounded (Send.hs:879) |
| 52 | `InPeerNotice` must be excluded from `classifyInjected`'s prefix comprehension, and `injectionMarker InPeerNotice` must satisfy the round-trip property | Architect | IN SCOPE | §3: `matches InPeerNotice = False` beside the existing exclusions; the marker is a complete synthetic header |
| 53 | `test/Seal/Gateway/SubagentsSpec.hs:364` constructs `AgentRecord` — missing from §10 (broken build) | Architect | IN SCOPE | §10 row added |
| 54 | §5's "every surface and every channel" must be "every turn"; one shared `askAwareCaps` value (double wrap doubles the notify) | Architect | IN SCOPE | §5 qualified + the single-wrap caution |
| 55 | (already fixed in rev 5) provider-resolution early return | Architect, CTO | IN SCOPE | §6 bullet present |
| 56 | A peer's first turn cannot ask (`childCcPrompt`) | Architect | PRE-EXISTING | §12 note |

### Round 7 (design rev 7 → rev 8)

| # | Finding | Reviewer | Bucket | Action |
|---|---|---|---|---|
| 57 | §3 promises the no-last-reply pin "beside the no-title case", but §11's `PeerNoticeSpec` enumeration omits it | Designer | IN SCOPE | §11.1 adds `no-last-reply form`; the template shows the prefixed placeholder `\| <last reply, capped>` |

### Round 8 (design rev 8 → rev 9)

| # | Finding | Reviewer | Bucket | Action |
|---|---|---|---|---|
| 58 | §10's `PeerNoticeSpec` cell omits the no-last-reply form that §11.1 now lists | Designer | IN SCOPE | §10 cell reconciled |
| 59 | `AskReply.hs` cited without its module path (`Seal.Handles.AskReply`) | CTO | CONSTRAINT CORRECTION | citations qualified |
| 60 | `SendSpec:3179` anchor unverified → replaced with the real `TurnDeps { tdOnTurnEnd = Just … }` pattern (SendSpec.hs:3176-3180) | CTO | CONSTRAINT CORRECTION | anchor corrected |
| 61 | §6's provider-resolution notify has no `hasRunningChildren` gate — state it as deliberate | CTO | PRE-EXISTING (judgement) | §6 states the asymmetry |

### Round 9 (design rev 9 → rev 10)

| # | Finding | Reviewer | Bucket | Action |
|---|---|---|---|---|
| 62 | `injectionMarkers` is a plain list — "exhaustive by construction" is imprecise; the compile-check is the total `injectionMarker` match | Architect | CONSTRAINT CORRECTION | §3 reworded |
| 63 | Abbreviated paths (`Channel/Caps.hs`, `Cli.hs`) for citations that live under `Seal.Channel` / `Seal.Handles` | Architect, CTO | CONSTRAINT CORRECTION | citations qualified with module paths |

### Plan-gate reconciliation (design rev 12 → rev 13)

| # | Finding | Reviewer | Bucket | Action |
|---|---|---|---|---|
| 67 | Two mechanisms the plan added during the plan gate were absent from the design: the wake guard (a notice must not cause a notice) and the first-turn `hasRunningChildren` gate | Plan-gate Completeness | IN SCOPE | §4 states both (wake guard keyed on `idleWakeText` + a peer-notice-only batch; first-turn gate suppresses the notice and the wake) |

### Plan-gate reconciliation (design rev 11 → rev 12)

| # | Finding | Reviewer | Bucket | Action |
|---|---|---|---|---|
| 65 | §2/§10/D10 still listed the `FromJSON` → `mkSessionId` fix as part of this change after the plan dropped it | Plan-gate Scope (WARNING) | IN SCOPE | §2, §10 and D10 now say the catch is the fix here and the decoder is a follow-up issue |
| 66 | WU-3 (`InPeerNotice` marker) traces to design notes, not a Done-when | Plan-gate Scope (WARNING) | CONSTRAINT CORRECTION | mechanism, not a requirement — noted here so the plan is not read as creep |

### Plan-phase reconciliation (design rev 10 → rev 11)

| # | Finding | Reviewer | Bucket | Action |
|---|---|---|---|---|
| 64 | The plan moved the engine spec out of a new `PeerNotifySpec` module into `SendSpec.hs`'s `peerNotifySpec` (the `SendSpec` fixtures are module-local); §10 still named the module | Plan-gate Scope (non-scope note) | IN SCOPE | §10, §11.5 and §5 now name `peerNotifySpec` in `SendSpec.hs`; the cabal row drops the engine spec |

## 1. Where the pieces go

| Part | Where | Why there |
|---|---|---|
| **Who is a peer, and does it notify?** | `Seal.Agent.Runtime.AgentRecord` (`arNotify`) + `readPeer` | `sessions/<sid>`/`agent.json` already carries `arParentSession` and is the only record saying "this session was spawned by that one"; only a handoff peer has one at top level |
| **The notice text** | new pure module `Seal.Agent.PeerNotice` | pure, total, testable; one owner of the wording and the two result sentences |
| **When an idle turn ends** | `Seal.Core.TurnEngine` bracket cleanup, inside the `else` that broadcasts `idle` (~747-754) | the idle broadcast **is** the definition of "stopped thinking" and is already gated on `hasRunningChildren` |
| **When a turn blocks on a question/gate** | `Seal.Core.TurnEngine`'s `askAwareCaps` wrap (~950) | every surface's turn runs through it, with `td` and `sid` in scope; a per-channel hook would be web-only |
| **The first autonomous turn** | `handleHandoff`'s existing callback (`Ops/Agent.hs` ~1118) | the only code that sees that run's `ChildResult`; it already appends + wakes |
| **The option** | `AGENT_MANAGE` handoff `notify` → `ChildTask.ctNotify` → `writeSpawnRecord` → `agent.json` | must outlive the opcode call |

## 2. The peer link

**Decision: `arNotify :: Maybe Bool` on `AgentRecord`; "is a peer" = `sessions/<sid>/agent.json` exists.**

- `SessionMeta` is built positionally in ~58 test sites and 6 `src` sites; and `smParent` **must** stay `Nothing` for a peer (that is what makes it top-level — `isTopLevel` in `SearchSchema.hs:349`; `smChannel = "agent"` handling).
- `agent.json` exists for every peer (`writeSpawnRecord`, Worker.hs:406/967) and for no other top-level session: a nested child's record lives under `<parent>/agents/<child>/`.

```haskell
-- | The session that spawned this run, and whether it wants notices.
-- 'Nothing' ⇒ on (the default for a record written before this field).
readPeer :: SealPaths -> SessionId -> IO (Maybe (SessionId, Bool))
```

`readPeer`:

- returns `Nothing` when `sessions/<sid>/agent.json` is absent (an ordinary top-level
  session, a `/bg` or `cron` session, a nested child — none of which notify);
- reads the record and returns `(arParentSession r, fromMaybe True (arNotify r))`;
- **catches `SomeException` and returns `Nothing`** (row 12): `readAgentRecord` is
  not total — `AgentRecord`'s `FromJSON` parses both ids with `mkSystemSessionId`
  (`AgentRecord.hs:147-148`), which `error`s on an invalid id (`Core.hs:78-81`), so a
  well-formed record with `"parentSession": ""` throws `ErrorCall` out of the read.
  **The catch is the fix here**; the underlying `FromJSON` → `mkSessionId` change
  is *not* this feature's (no Done-when asks for it, and the catch already covers
  the read path) — it is filed as a follow-up issue (plan-gate Scope finding 8).

**Invariant (row 16)**: `agent.json` is harness-only state, written only by the
delegation worker / `settleRunRecord`; no opcode reads or writes it; `arNotify` is
written once at spawn and preserved by every later write. Pinned by a test that
`settleRunRecord` leaves `arNotify` unchanged.

## 3. The notice: `Seal.Agent.PeerNotice` (new pure module)

```haskell
module Seal.Agent.PeerNotice
  ( PeerState (..)      -- PeerIdle | PeerAsking | PeerFailed
  , PeerQuestion (..)   -- pqText :: Maybe Text, pqGateOpcode :: Maybe Text
  , PeerNotice (..)
  , peerNoticeMessage :: PeerNotice -> Text
  , resultTextFor     :: Bool -> Text   -- notify flag -> the handoff result paragraph
  ) where
```

`PeerState` is exactly the frozen vocabulary's three words — **no fourth**
(row 3): `PeerIdle` → "is waiting for input", `PeerAsking` → "is waiting for an
answer", `PeerFailed` → "failed". A working peer never reaches this module.

`PeerNotice` facts: peer session id, peer title (`smDescription`), agent
(`smAgentName` or `arAgent`), state, last reply (`Maybe Text`), question
(`Maybe PeerQuestion`), cause (`Maybe Text`, `PeerFailed` only).

### Rendering (frozen blocks, pinned — with one acknowledged deviation)

**Idle** (`requirements` "What the user sees", with the reply block prefixed `| ` — row 33):

```
[session 20261230-142233-901-a1b2 "Setup repo step" is waiting for input]
agent=seal-coder child_session=20261230-142233-901-a1b2
It finished its turn and has nobody to answer.

Its last reply:
| <last reply, capped>

Reply with SESSION_SEND to 20261230-142233-901-a1b2, or NO_REPLY if no action is
needed.
```

**Asking, a question** (`PeerAsking`, `pqText = Just q`):

```
[session 20261230-142233-901-a1b2 "Setup repo step" is waiting for an answer]
agent=seal-coder child_session=20261230-142233-901-a1b2
It asked a question and cannot continue until someone answers it.

Question (1 open):
<question, capped>

Reply with SESSION_SEND mode="answer" to 20261230-142233-901-a1b2 to answer it,
or NO_REPLY if the person should answer instead.
```

**Asking, an approval gate** (`PeerAsking`, `pqGateOpcode = Just "SHELL_EXEC"`):

```
[session 20261230-142233-901-a1b2 "Setup repo step" is waiting for an answer]
agent=seal-coder child_session=20261230-142233-901-a1b2
It is waiting for approval to run SHELL_EXEC and cannot continue until a person
approves it. You cannot approve it for them.

NO_REPLY.
```

- The gate's prompt text is **never quoted** (row 1): `buildConfirmationPrompt` is
  `"Allow " <> opName <> " " <> JSON of the opcode input` (`Loop.hs:1230`), and
  frozen constraint 4 says the notice carries no tool input. `gateOpcodeOf ::
  Text -> Maybe Text` pulls the leading `Allow <OPNAME>` token and drops the rest;
  when even that fails the body says "an approval".
- The next step for a gate does **not** offer `SESSION_SEND` (row 2): `DsButtons`
  delivery never answers a gate (`Seal.Handles.AskReply:657-663`). Saying otherwise would
  break constraint 5.
- **No last reply** (`lastReply = Nothing` — a first turn with `crSummary = Nothing`, or
  a turn of tool calls only): the `Its last reply:` line and its block are omitted
  entirely, exactly as `completionMessage` omits its summary line today
  (Agent.hs:1660-1664). Pinned in `PeerNoticeSpec` beside the no-title case (row 4).
- **No title** (`smDescription = Nothing`): the header omits the `"…"` and names the
  agent instead — `[session <id> seal-coder is waiting for input]`. No agent either
  ⇒ `[session <id> is waiting for input]`.
- **Failed** (`PeerFailed`): `[session <id> "<title>" failed]`, body `Its last turn
  failed: <cause>.`, no reply block, next step `Reply with SESSION_SEND to <id> to
  start it again, or NO_REPLY if no action is needed.` — the frozen next-step
  contract holds for this state too, and a failed peer is exactly the case the
  originator may want to act on. The cause is
  `renderCause`'s wording over the closed `FailureCause` vocabulary
  (`TurnFailure.hs:45-50`) on the later-turn path and `exitReasonText (crExitReason
  r)` (`Ops/Agent.hs:1493-1499`) on the first-turn path (row 5) — never exception
  text, never a path under `~/.seal/`.
- **`Question (1 open):`** is the literal `1` (row 9): while a turn is blocked in
  `ccPrompt` exactly one ask is open for that session. Pinned by a test that two
  sequential `ASK_HUMAN`s in one turn yield two notices, each saying `1 open`.
- **Caps** (row 7): the reply block is capped at 600 chars and the question at 240
  (the `capHeader` idiom and the same 240 as `searchHeaderBytes`, Session.hs:696),
  with the repo's truncation marker **outside** the prefixed peer block (see
  Truncation marker, below). The title is not capped: its only writer for a peer is
  the handoff `description` input (Agent.hs:1202-1209), so an oversized title is
  originator-supplied, not a peer channel.
- **Sanitisation** (row 13, D7): every peer-supplied field — title, **agent**,
  question, gate opcode, cause — drops control/format/separator chars (`Cc`, `Cf`,
  `Zl`, `Zp`, the set `Analyze/Types.hs:172-186` drops), replaces `[`, `]`, `"` with
  `(`, `)`, `'`, and collapses newlines; every line drawn from the peer (the reply)
  is prefixed (`| `) so no peer line begins at column 0 and cannot forge a
  `[session …]` header, a `[subagent …]` line or an idle-wake marker. **That prefix
  is a visible deviation from the frozen example's reply block** (which shows the
  reply at column 0): it is kept because the unbracketed `InSkillFollowUp` marker
  ("Skill loaded.") cannot be defeated by bracket escaping; recorded in §12. The **agent**
  field is included because `smAgentName` is `adName` (Worker.hs:769), which for a
  repo-discovered def is `repo <> "/" <> adName d` (Workdir.hs:753) —
  `sanitizeAgentTextField` (Def/Types.hs:135-143) keeps `[`, `]` and `"` — and it is
  rendered at column 0 on the `agent=` line. It is rendered sanitised like the rest
  (or, equivalently, the charset-validated `arAgent` def id is rendered instead).
- **Truncation marker**: the caps append the repo's marker
  `contentTruncatedMarker = "\n[content truncated]"` (Session.hs:194), which is
  itself a column-0 line containing `[` and `]`. It is the harness's own text: the
  QuickCheck property exempts it, and the marker is appended **after** the peer
  text has been prefixed, so it cannot be forged by the peer.

### The marker and its recogniser (row 14)

`Seal.Agent.Injection` gains `InPeerNotice`, appended to `injectionMarkers` (the
total `injectionMarker` match is a compile error if the constructor is missed), so
`classifyInjected` and therefore
`isHarnessAuthored` / `classifyMessage` recognise the notice as `AuthorHarness`
(search `FilterUser`, compaction).

Two things the constructor forces, because `classifyInjected`'s fallback is a prefix
comprehension over `injectionMarkers` (`Injection.hs:124-131`):

- `matches InPeerNotice = False` must be added beside `matches InIdleWake = False`
  and `matches InCompactionCheckpoint = False`. Without the exclusion, appending the
  constructor reintroduces exactly the bare-prefix bug row 14 exists to remove.
- `injectionMarker InPeerNotice` must be a **complete synthetic header** (e.g.
  `"[session x is waiting for input]"`), not the bare `"[session "`: the existing
  round-trip property asserts `classifyInjected (injectionMarker i) == Just i` for
  every marker (`InjectionSpec.hs:30-35`), and a bare prefix would fail it under the
  full-line grammar.

The match is **not** a bare prefix on `[session ` (row 14): a nine-character
ordinary-English prefix would reclassify an operator who pastes a notice back.
`classifyInjected` matches `InPeerNotice` only when the first line has the notice
grammar — `"[session "`, a valid session id (non-empty, `[A-Za-z0-9_-]`), `"` or a
space, and ends with one of `" is waiting for input]"`, `" is waiting for an
answer]"`, `" failed]"` — the repo's bracket-both-ends precedent (the checkpoint).
`InjectionSpec` pins the marker verbatim and adds the negative: a human message
beginning `[session ` that is not a notice stays human-authored.

**Invisible in the web UI**: `reconEntryToFrontend` drops `EKHarness` entries
whose harness tag is not in `userSurfacingOps` (Transcript.hs:693), and the
completion sidecar entry carries `completionHarnessTag`. The notice rides the same
path, so no new row appears (constraint 7). One test asserts it.

## 4. Idle: one notice per idle transition

Hook in `runSessionTurnWithAttachments`'s bracket cleanup, **inside** the `else`
that broadcasts `idle` (~747-754):

```haskell
else do
  broadcastHarnessStatus (tdBroker td) sid "idle"
  notifyOriginatorIdle td sid     -- guarded, see below
```

- **Why there and not `tdOnTurnEnd`**: `tdOnTurnEnd` is `wakeOnPendingCompletions`
  (Send.hs:507), wired only in the gateway and off under scripted providers
  (`sdEnableIdleWake`, Send.hs:360). The idle broadcast is the definition of
  "stopped thinking" the requirement uses and is already gated on
  `hasRunningChildren` (so a peer waiting on its own children is not notified — DoD 6).
- **Why not on the worker's turn**: the peer's **first** turn runs `runTurn` in the
  worker (Worker.hs:555), never `runSessionTurn` — the paths are disjoint, so
  "never two messages" holds by construction (DoD 7).
- **Guard**: the whole notify (the `readPeer` read **and** the append **and** the
  wake) is wrapped in a `runDuty`-style `catch SomeException` that logs and swallows
  — the same guard `reportTurnFailure` uses (TurnEngine.hs:1104-1107) — because it
  runs in a bracket release action where a throw would mask the turn's exception
  (the code says so at `announceContextWarning`, ~771).
- **A notice must never cause a notice** (constraint 2, DoD 7/9): a wake turn is
  itself a `runSessionTurn` (Send.hs:592) whose cleanup broadcasts idle, so a peer
  woken by a notice would notify its own originator and cascade. Skip the notify
  when the turn's input is `idleWakeText` **and** the batch the turn's
  `readAndClearCompletions` drained was peer notices only. Keying on
  `idleWakeText` alone would over-suppress: `wakeIdleSession` uses the same input
  for a wake caused by an ordinary sub-agent completion (Send.hs:507), and a peer
  woken by its own child's completion must still notify (DoD 1).

What it does: `readPeer paths sid` → `Nothing` ⇒ no-op. `Just (originator, False)`
⇒ no-op (**nothing delivered, nothing woken**). Otherwise build the `PeerNotice`
(peer meta from `session.json` + `agent.json`; last reply via `lastAssistantText`
over the same `convLineCount`/`readConvLines` tail read `fanoutLastReply` uses,
~1310; failure via `sessionLastTurnFailed` + `isAborted`), then:

```haskell
appendCompletionToSidecar paths originator (peerNoticeMessage notice)
forM_ (tdOnIdleCompletion td) ($ originator)
```

`tdOnIdleCompletion` is the existing wake hook (`wakeIdleSession`, bounded by
`maxWakeTurns = 10`); the originator's next request drains the sidecar via
`readAndClearCompletions`. **Delivery is the existing path, unmodified.**

### The first autonomous turn (no double message)

`handleHandoff`'s callback (~1118) appends the **peer notice** instead of
`completionMessage result` — one message per run end (DoD 7). The notice's reply
block on that path quotes `crSummary` (the same text `completionMessage` carries
today, Agent.hs:1660-1664); the later-turn path quotes `lastAssistantText` over the
peer's `conversation.jsonl` (the same text `fanoutLastReply` sends to chat channels).
The two agree: `lastAssistantText` reads the same final assistant message the worker
captured. `completionMessage`
is untouched for `AGENT_START` children (DoD 12). The idle cleanup never fires for
that turn (disjoint path). **Notify off**: the callback appends nothing and does
not fire `aswOnIdleCompletion`. **Gate — the peer must really be idle**: a handoff
peer gets a child registry from `buildChildRegistryAdapter` and can spawn
`AGENT_START` children in its first turn; when `hasRunningChildren runtime childSid`
is true the callback appends nothing and fires no wake hook (DoD 6), and the idle
transition comes later when the last child finishes (on the gateway — the CLI has
no wake, `tdOnIdleCompletion = Nothing`, `Cli.hs:315`; accepted gateway-only wake).

### The handoff result text (row 6 + frozen "What the user sees")

`encodeHandoffSpawnInfos` calls `resultTextFor notify`:

- on: `You will be told when this session stops thinking and is waiting for input.\nUse SESSION_GET with the session_id to read its transcript.`
- off: `You will NOT be told when this session stops thinking — notifications are off for it. Use SESSION_GET with the session_id to read its transcript.`

`AGENT_MANAGE`'s `toDesc` (:1301) drops "fire-and-forget" for handoff (see §7.5).

## 5. Waiting for an answer

**Hook point: the engine's `askAwareCaps` wrap (TurnEngine.hs:950)**, where every
surface's `ccPrompt` is already wrapped:

```haskell
askAwareCaps = wrapCapsForAsking (tdBroker td) (tdPaths td) (tdOnIdleCompletion td) sid
                 (wrapCapsForAskStatus (tdBroker td) sid (taCaps adapter))
```

Why here and not `webTurnCaps` (rows 10, 11): `webTurnCaps` (Send.hs:1273) has no
`SealPaths` and no `TurnDeps` in scope, and `ccPrompt` is implemented per channel —
a hook in the web caps would be web-only, so DoD 4 would silently hold only on the
web. The engine wrap is channel-independent, runs for **every turn** (not every
path: `callDispatcher`'s `/call` registry takes raw caller caps, TurnEngine.hs:1534,
and a nested child's caps are `childCcPrompt`, which cannot prompt — both correctly
inert), and has `td` and `sid` in scope. One `askAwareCaps` value must serve both
`teCaps` and the registry's caps (TurnEngine.hs:951-954): wrapping twice would mint a
second per-turn dedup `IORef` and notify twice.

`wrapCapsForAsking` wraps `ccPrompt` so that, **after** the inner prompt has
registered its ask, it notifies the originator **once per distinct question**:

- Dedup on **question identity** (`apQuestion` text + `apKind`), not turn position
  (row 11): the gate re-prompt loop re-asks the same prompt, which is suppressed; a
  turn that asks two different questions notifies twice. Implemented with a per-turn
  `IORef (Set (Text, AskKind))` of questions **already notified this turn** — a Set,
  not a single slot: with a single slot, a turn that gates on A, asks B, then re-gates
  on A would notify A twice.
- **Ordering**: `ccPrompt` is the *blocking* prompt (`Seal.Channel.Caps:36`) — it
  returns only once a person answers. So a `ChannelCaps` wrapper can fire only
  **before** entering the inner prompt, or after it returns (too late: the ask has
  already been answered and deregistered — `Seal.Handles.AskReply:483`, `:508`). The wrap
  notifies **immediately before calling the inner `ccPrompt`**. That is correct
  because every real peer surface's `ccPrompt` blocks (web: `Seal.Gateway.Send:1361-1380`;
  CLI: `Seal.Channel.Cli:212-215`); a test cap whose `ccPrompt` returns instantly
  (the `def` caps, `Seal.Channel.Caps:70-77`) has no waiting state and must not be used to assert the
  asking notice — the engine spec uses a blocking stub.
  The bounded residual: an originator's `SESSION_SEND mode="answer"` could beat the
  ask into the store, and `deliverNextAnswerResolvedId` then returns `Nothing`, so
  the text is routed as an ordinary turn (`Send.hs:879`) — not lost; and the notice
  takes a full wake turn to arrive, so the window is theoretical.
- Only peers: `readPeer paths sid`; `Nothing` ⇒ no-op (a nested child cannot prompt
  at all — `childCcPrompt` returns instantly; `/bg` and `cron` are not peers).
- **`notify = False` ⇒ no-op** (row 18): nothing delivered, nothing woken.
- The notice is built from the prompt: for `AkAskHuman`, `pqText = Just apQuestion`;
  for `AkGate`, `pqGateOpcode = gateOpcodeOf apQuestion` and **no** prompt text
  (row 1). Then the same append + `tdOnIdleCompletion` delivery as §4.
- Guarded with the same swallow-catch as §4 — and **only the notify action** is
  inside that catch: the inner `ccPrompt` (which blocks on a person) is never
  wrapped in `catch SomeException`, or a `ThreadKilled` delivered while a peer sits
  blocked at an ask would be swallowed and the turn would keep running past a stop
  request.

When the answer arrives the peer's turn resumes and then goes idle: §4's notice
fires. One question cycle therefore produces two notices — the question, then idle;
the requirement says one notice **per idle transition**, and a question is a
distinct transition.

*(The §5 aside in rev 1 proposing a "waiting for approval" state is deleted — D6
stands, row 3.)*

## 6. Failed

- **First turn**: `handleHandoff`'s callback sees `ChildResult`; `crStatus` ∈
  {`CsFailed`, `CsTimeout`, `CsError`, `CsInterrupted`} ⇒ `PeerFailed` with
  `exitReasonText (crExitReason r)` as the cause (row 5).
- **Later turns, provider-resolution failure**: `runSessionTurnWithAttachments`
  returns early on `Left err` (`TurnEngine.hs:672-697`) **before** the bracket, so no
  idle broadcast and no §4 notify — a peer whose later turn dies at provider
  resolution is idle and failed and would never tell its originator. **The notify is
  called on that path too** (after `reportTurnFailure`, with the same guarded catch,
  with `PeerFailed` and the `renderCause` wording) — DoD 1/5 and constraint 5 require it.
  Deliberate asymmetry: that notify does **not** apply §4's `hasRunningChildren` gate —
  a resolution failure is terminal for the turn, and DoD 6's gate is scoped to *idle*;
  a peer that fails while its own children still run reports `PeerFailed`, as it should.
- **Later turns**: the §4 cleanup runs on the exception path too; `sessionLastTurnFailed`
  decides `PeerFailed` vs `PeerIdle`, and a turn **stopped** by the operator
  (`isAborted`, in scope at ~791) is `PeerFailed` too — a stopped peer is not waiting
  for input. `LastTurn`'s `newestEndFailed` treats a stopped response as a
  non-failure, hence the extra `isAborted` check. Cause = `renderCause` over
  `FailureCause` (closed vocabulary, never exception text).

## 7. The `notify` option, end to end

1. **Parse/authorise**: `handleHandoff` reads `boolField v "notify"` →
   `fromMaybe True`. A present value that is not a JSON boolean — `null` included
   (row 15) — is refused in `authorizeHandoff` (:904) via the raw key
   (`lookupKey v "notify"`, the pattern `authorizeSearchInput` uses, Session.hs:424):
   `"AGENT_MANAGE handoff: invalid 'notify': expected true or false."`
2. **Carry**: `ChildTask` gains `ctNotify :: !Bool` — the **8th** field (row 20).
   Positional construction sites that gain `True`: WorkerSpec 19, AgentSpec 11,
   ConcurrentSpec 6 (lines 125, 129, 396, 425, 443, 567), and 3 in `src/`
   (Agent.hs:779, 793, 1115). The compiler is the authority; the counts are a
   planning aid, not a contract.
3. **Store**: `writeSpawnRecord` (Worker.hs:967) writes `arNotify = Just (ctNotify task)`.
4. **Read**: `readPeer` returns `(originator, fromMaybe True arNotify)`.
5. **Schema and description (row 6)**, verbatim:
   - schema property `notify`:
     `{"type":"boolean","description":"Handoff only. When true (default), you are told when the new session stops thinking and is waiting for input or an answer. When false, you are never told — no message is delivered and you are not woken. The result text says which way it was set."}`
   - `toDesc` handoff clause replacing the current one:
     `handoff (spawn a new top-level agent session — a top-level peer: its own workdir, and it carries the caller's repo AND branch, cloned into it with SETUP_REPO before its first turn, unless repo/branch override them; returns session_id + subagent_id. You are told when it stops thinking and is waiting for input or an answer (unless notify is false — then use SESSION_GET to check); do NOT poll it with AGENT_MANAGE status while notify is on)`

## 8. Decisions

| # | Decision | Rejected | Why |
|---|---|---|---|
| D1 | Peer link = `sessions/<sid>/agent.json` exists; spawner = `arParentSession`; flag = `arNotify` | new `SessionMeta` field | 58 positional test sites; `smParent` must stay `Nothing` |
| D2 | Idle hook = the cleanup's idle `else` branch | `tdOnTurnEnd` | gateway-only, off in tests, skipped on abort; idle broadcast is the requirement's definition |
| D3 | Notice rides the completion sidecar + `tdOnIdleCompletion` | new delivery channel | durable, drained per model request, wakes an idle originator |
| D4 | First-run notice replaces `completionMessage` in the callback | second hook in the worker | two messages for one event |
| D5 | Asking hook = engine `askAwareCaps` wrap (channel-independent), dedup on question identity | `webTurnCaps.ccPrompt`; per-turn flag | no seam there; web-only; drops a 2nd distinct question |
| D6 | Three frozen state words, no fourth | a "waiting for approval" state | requirements' vocabulary |
| D7 | Peer-supplied text sanitised (control/bidi, `[`/`]`/`"`, line prefix); caps on reply/question | trust it | model-authored, same class as the subagent panel's row-integrity rule; constraint 4/5 mechanism |
| D8 | Non-boolean `notify` (incl. `null`) refused | default to true | a silently-ignored opt-out is the worst outcome |
| D9 | Gate notice names only the opcode, never prompts; no `SESSION_SEND` next step | quote `apQuestion`; offer `mode="answer"` | constraint 4 (no tool input); `DsButtons` never answers a gate |
| D10 | `readPeer` catches `SomeException`; the `FromJSON` → `mkSessionId` fix is a follow-up issue | trust `decodeFileStrict` | `mkSystemSessionId` `error`s on a bad id; the catch covers this read, the decoder fix belongs elsewhere |

## 9. Failure modes checked

- **Originator gone**: `appendCompletionToSidecar` swallows `IOException`; `wakeIdleSession`
  finds no meta and releases the mutex. No crash, no loop.
- **Originator busy**: sidecar appended; `wakeIdleSession` skips ("turn in flight");
  the originator's `wakeOnPendingCompletions` picks it up at its next turn end.
- **Notice causes a notice**: a handoff always mints a fresh session, so the
  originator relation is a tree — no cycle, no ping-pong; `maxWakeTurns` still bounds
  a chain.
- **Peer removed / `agent.json` unreadable / bad id**: `readPeer` returns `Nothing`
  (rows 12); no notice, never an exception.
- **Flag from an older build**: `arNotify` absent ⇒ `Nothing` ⇒ on.
- **Nested child prompt**: `childCcPrompt` returns immediately and there is no
  top-level `agent.json` ⇒ `readPeer` is `Nothing`.
- **`settleRunRecord` / provider rewrite**: preserves `arNotify` (test in §11.3).
- **Peer text forging structure**: escaped, prefixed, rejected (row 13), property-tested.
- **Stated limitation — the wake, not the delivery, is gateway-only**: `tdOnIdleCompletion`
  is `Nothing` on the CLI (Cli.hs:315, 378, 414) and gated on `sdEnableIdleWake` in the
  gateway (Send.hs:360). A peer turn driven from the CLI still appends the notice to
  the originator's sidecar, but an idle originator is not woken — it reads the notice
  at its next turn. Constraint 3's "wakes it" holds on the gateway, the surface this
  feature is for; the CLI case is recorded here so it is not mistaken for a gap.

## 10. File scope

| File | Change |
|---|---|
| `src/Seal/Agent/Runtime/AgentRecord.hs` | `arNotify :: !(Maybe Bool)`, JSON both ways (`.:?`), `readPeer` (with `catch SomeException`). **Not** in this change: the `FromJSON` → `mkSessionId` fix (pre-existing; follow-up issue) |
| `src/Seal/Agent/PeerNotice.hs` (new) | `PeerState`, `PeerQuestion`, `PeerNotice`, `peerNoticeMessage`, `gateOpcodeOf`, `resultTextFor` |
| `src/Seal/Agent/Injection.hs` | `InPeerNotice`, marker, full-first-line recogniser, `injectionMarkers` |
| `src/Seal/Agent/Runtime/Delegation.hs` | `ctNotify :: !Bool` on `ChildTask` (8th field) |
| `src/Seal/Agent/Runtime/Delegation/Worker.hs` | `writeSpawnRecord` writes `arNotify` |
| `src/Seal/ISA/Ops/Agent.hs` | `notify` (authorize via raw key, parse, schema, desc), callback peer notice, `encodeHandoffSpawnInfos` via `resultTextFor`, fix stale comment :1082 |
| `src/Seal/Core/TurnEngine.hs` | `wrapCapsForAsking`, idle-branch notify, shared guarded delivery helper |
| `src/Seal/Gateway/Send.hs` | none (no `webTurnCaps` change) |
| `seal-harness.cabal` | lib exposed `Seal.Agent.PeerNotice`; test `Seal.Agent.PeerNoticeSpec` (no new engine-spec module — see the note below) |
| `test/Main.hs` | wire both new specs |
| `test/Seal/Agent/PeerNoticeSpec.hs` (new) | three states + no-title form + **no-last-reply form**; gate (no JSON, no `SESSION_SEND`); caps; sanitisation QuickCheck; `resultTextFor` both |
| `test/Seal/Agent/InjectionSpec.hs` | pin the new marker; **add it to the spec's local `allInjections` list** (`InjectionSpec.hs:96-98` — the round-trip property iterates that list, not `injectionMarkers`, so it is not compiled-checked); negative: a human `[session ` line stays human |
| `test/Seal/Agent/Runtime/AgentRecordSpec.hs` | `arNotify` round-trip, absent ⇒ on, `settleRunRecord` preserves it, `"parentSession": ""` ⇒ `Nothing` (no throw), `readPeer` peer/nested/missing |
| `test/Seal/Agent/Runtime/Delegation/WorkerSpec.hs` | spawn record carries `arNotify`; `ChildTask` arity |
| `test/Seal/Gateway/SubagentsSpec.hs` | `AgentRecord` construction at :364 gains `arNotify` (breaks the build otherwise) |
| `test/Seal/Agent/Runtime/Delegation/ConcurrentSpec.hs`, `test/Seal/ISA/Ops/AgentSpec.hs` | `ChildTask` arity |
| `test/Seal/ISA/Ops/AgentHandoffSpec.hs` | `notify` parse/refusal (`"yes"`, `null`)/result text; callback appends the peer notice **and exactly one line**; `notify=false` appends nothing, no wake; failed first run ⇒ `PeerFailed`; `toDesc` no longer says fire-and-forget |
| `test/Seal/Gateway/SendSpec.hs` | **a second exported spec `peerNotifySpec`** (the `turnFailureSpec` precedent, :3450; wired at `Main.hs:384`): the engine fixtures (`mkSendDepsWith` :434, `seedSession` :526, `testTurnAdapter` :3717) are local to that module and cannot be imported by a new spec. Cases: idle notify; 2nd turn ⇒ 2nd notice; off ⇒ empty + no hook; busy ⇒ sidecar only; running child ⇒ none; failed/stopped ⇒ `PeerFailed`; grand-originator untouched; asking once per distinct question; asking off; the gate case |
| `test/Seal/Session/SearchSpec.hs` | notice ⇒ `AuthorHarness`; a human quoting a notice still matches `FilterUser` |

## 11. Test plan (TDD order)

1. `PeerNoticeSpec` — all three states, no-title form, **no-last-reply form**, gate, caps, sanitisation property, both result sentences. Fails first.
2. `InjectionSpec` — marker pin + the human-`[session ` negative.
3. `AgentRecordSpec` — round trip, absent⇒on, settle preserves, bad id ⇒ `Nothing`, `readPeer`.
4. `AgentHandoffSpec` — `notify` true/false/`"yes"`/`null`, result text both ways, callback peer notice exactly once, off ⇒ no append/no wake, failed first turn.
5. `peerNotifySpec` (inside `test/Seal/Gateway/SendSpec.hs` — see §10) — `runSessionTurn` with `TurnDeps { tdOnIdleCompletion = Just recorder }` (the `SendSpec` `TurnDeps { tdOnTurnEnd = Just … }` pattern, SendSpec.hs:3176-3180): idle ⇒ one sidecar line + recorder 1; second turn ⇒ two; off ⇒ empty + 0; busy ⇒ sidecar only; running child ⇒ none; failed/stopped; two-level chain ⇒ grand-originator empty; asking once per distinct question; asking off; notice not UI-surfaced. **Every asserted sidecar line is asserted for CONTENT**, not just count: it must contain the peer's real session id, its `smDescription` title, its agent name, and the `lastAssistantText` reply (and, for the asking case, the question text) — read from the real session files the test seeded, so a wrong or empty notice body fails.
6. `SendSpec` — unchanged paths still green (no `webTurnCaps` change).
7. `SearchSpec` — `AuthorHarness`; human quote still `FilterUser`.
8. `make check`.

## 12. Notes for the operator (round-1 flags, not blockers)

- **Marker shape** (row 25): the frozen header `[session …]` is plainer than the
  house's `[harness: …]` / `[subagent ` markers, so the recogniser must be the full
  first-line grammar (row 14) rather than a prefix. Text kept as frozen.
- **Frozen example duplicates the id** (row 26): `[session <id> …]` and
  `child_session=<id>` say the same id; and `child_session=` differs from the
  `session_id` that `SESSION_SEND` takes. Kept as frozen.
- **A peer's first turn cannot ask** (row 56): it runs with `childCcPrompt`
  (Worker.hs:335-340), so `ASK_HUMAN` is silently unanswered there — `PeerAsking`
  is reachable only on later turns. Pre-existing behaviour; file an issue.
- **Stale `AGENT_MANAGE` status clause** (row 39): `toDesc` still says "status (… NOT
  for completion checking; completion is delivered automatically)" (Agent.hs:1301),
  and `AGENT_STATUS`'s clone says the same (Agent.hs:1436). Pre-existing text, and
  now also false in the `notify=false` corner; file as an issue rather than fix here.
- **CLI no-wake** (row 36, CTO F8): on the CLI `tdOnIdleCompletion = Nothing`, so an
  idle CLI originator is not woken by a notice — it reads it at its next turn. Frozen
  constraint 3 says "one for an originator that is idle wakes it" with no surface
  qualifier; this is a deviation the operator should accept explicitly, or the CLI
  wiring gains a wake.
- **The reply block is prefixed `| `** (row 33): a deliberate, visible deviation
  from the frozen example (which shows the reply at column 0). The prefix stops a
  peer's reply line from forging an unbracketed harness marker. **Signed off by
  the operator 2026-12-30** (together with the 600/240 caps) — recorded as an
  amendment in the requirements document.
- **Sanitisation** (row 24): D7 escapes/strips peer text — a mechanism for constraints
  4 and 5, not a new behaviour; noted so the operator sees it was added deliberately.
- **Naming what started a turn** (row 27): declined — a person's message to a peer
  produces a notice the originator did not ask for and cannot tell apart from its own
  `SESSION_SEND`. Revisit if it matters.
- **Pre-existing** (rows 23, 31): the `catch SomeException` idiom swallows async
  exceptions (the `runDuty` precedent, TurnEngine.hs:1103-1108) — a `ThreadKilled`
  is a `SomeException`; the `[idle-diag]` debug logging on the bracket-cleanup
  hot path; the `AuthorHarness`-label promise (harness-labelled user-role messages
  carry model-authored bytes); the stale "fire-and-forget" comment at
  Agent.hs:1082 (fixed here in passing). File as issues rather than fix here.


