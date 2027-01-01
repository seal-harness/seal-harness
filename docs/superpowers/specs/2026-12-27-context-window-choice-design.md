# Context-window full: ask the person what to do — Design (Rev 3)

**Requirements**: `docs/superpowers/requirements/2026-12-27-context-window-choice-requirements.md`
(approved 2026-12-27).
**Branch**: `fix/context-window-prompt`
**Scope**: put the deleted approval gate back — as a three-way choice (Compact /
Automatic handoff / Manual handoff) — in the one place the loop decides a
request would not fit; make "automatic handoff" work without an agent id; add
the every-turn warning after a no-choice.

## 0. What was deleted, and what this restores

Commit `c83ac1ec` built a per-request approval gate (caps fields
`ccTruncationApproval` / `ccRecordTruncationOutcome`, the `TruncationDecision`
ADT, `recordSessionNoticeEntry`, and ~12 LoopSpec cases). Commit `4f61c806`
("replace context truncation with compaction") deleted all of it — 1555 lines —
and left `compactConversation` running unconditionally in `goWithRetry`. That is
the bug: session `20261225-182350-602` was compacted 103 times with no prompt at
all.

The notice read path also survived `4f61c806` untouched: `Reconstruct` attaches
`sessionNotice` (`src/Seal/Transcript/Reconstruct.hs:304`),
`Gateway/Transcript.hs:756/1006` lets a `sessionNotice` payload through the
harness filter, and `frontend/src/core/transcript/rows.ts:453` renders it as a
`note` row. This design only has to re-create the writer and the gate.

## 1. Design-gate triage (round 1)

Five reviewers returned NEEDS_REVISION. Triage:

| # | Finding | Reviewer | Bucket | Action |
|---|---------|----------|--------|--------|
| 1 | Unattended and no-answer both reach the loop as `""` — the unattended path (§1: "throw `CauseContextTooLarge`") is unreachable, and the wrong notice is recorded | PM, Architect, CTO, Security | IN SCOPE | **Fixed — §3: one ADT `ChoiceAnswer = ChoiceNoPerson \| ChoiceReply Text`, and one outcome table (§7).** |
| 2 | Every-turn warning dies on gateway restart (in-memory broker set) | PM, Architect, CTO | IN SCOPE | **Fixed — §8: derived from the transcript's last `context-blocked` `sessionNotice` entry, not a broker TVar.** |
| 3 | `SESSION_SEND mode:"answer"` from a peer/sub-agent session can answer the choice prompt (no person involved) | Security | IN SCOPE | **Fixed — §3.1: the choice prompt is not answerable by `SESSION_SEND`; the choice is read through its own delivery path that rejects an Agent-origin `MessageSource`.** |
| 4 | Derived handoff `goal` may copy a sub-agent completion or the person's raw text (unredacted) into a new session + an `EKHarness` input | Security | IN SCOPE | **Fixed — §6: goal is the *human* user message from this turn, through `scrubDetail`; capped.** |
| 5 | Handoff-failure notice text unspecified (must be fixed copy, never `Denied`/`ExecFailed` text) | Security, Designer | IN SCOPE | **Fixed — §2: `handoffFailedNotice` is one fixed sentence.** |
| 6 | Prompt renders the generic `"Reply with a number or type your own answer."` trailer, inviting an answer the design rejects | Designer | IN SCOPE | **Fixed — §2.1: the question text is passed pre-rendered for this prompt (see §2.1), not through the generic trailer; `parseChoice` still accepts the labels and 1/2/3.** |
| 7 | Existing tests this design breaks (LoopSpec compaction cases assert compaction runs with `aeCaps = def`; AgentHandoffSpec asserts missing-id is rejected) are not in §10 | CTO | IN SCOPE | **Fixed — §10 lists them with their new expected behaviour.** |
| 8 | A second caps field duplicates `ccPrompt`; an adapter that forgets to wire it silently never asks | Architect | IN SCOPE | **Fixed — §3: the choice cap is REQUIRED (no fail-closed default that silently means "no choice"); an unwired cap is a startup error in production wiring, and §5 enumerates the adapters.** |
| 9 | `timeout 120s` abandons a still-pending ask; a late answer is consumed by the stale ask | Architect, CTO | IN SCOPE | **Fixed — §3: a timeout `cancelAsk`s the pending ask, so no live question lingers.** |
| 10 | "Clears the blocked mark only on compact/handoff" — the requirement says the warning lasts until the person picks a choice, frees the window, or starts a new session | PM | IN SCOPE | **Fixed — §8: derived state; the next request that fits clears it.** |
| 11 | `qualifiesForContextChoice` qualifies a handoff session (`smChannel="agent"`, `smParent=Nothing`) | Architect, Security | IN SCOPE | **Fixed — §5: only `web`/`cli`/`signal`/`telegram` channels qualify; `agent` and `background` do not.** |
| 12 | `opcodeCaps` does not exist at `be2cd11` — it is new code, not "restored" | CTO | CONSTRAINT CORRECTION | Fix the wording in §3. |
| 13 | Add a `--json` flag / redesign the 80% warning | — | NEW REQUIREMENT | Declined (not requested). |

### Round 2

Three reviewers (Architect, Security, CTO) returned NEEDS_REVISION.

| # | Finding | Reviewer | Bucket | Action |
|---|---------|----------|--------|--------|
| 14 | §3.1 guards *registration* only: while a **human's** turn blocks on the choice ask, a peer/sub-agent `SESSION_SEND mode:"answer"` still resolves it (delivery side routes the oldest `AkAskHuman` for the session, no sender check) | Architect, Security, CTO | IN SCOPE | **Fixed — §3.2: `deliverNextAnswerResolvedId` refuses to deliver when the send's `MessageSource` is `Agent`-kind, and `handleSendPlain`'s `SendAnswersQuestion` path does the same. One guard at the delivery seam.** |
| 15 | "no `def` value for the field" is not expressible: `instance Default ChannelCaps` must supply every field; making it required breaks ~76 `def {…}` sites | Architect, CTO | IN SCOPE | **Fixed — §3: keep `ccContextChoice` in `def` as `\_ -> pure ChoiceNoPerson` (fail-closed = the unattended branch, which fails visibly). The enumeration of adapters stays in §5; §10 lists the files where the default is OVERRIDDEN.** |
| 16 | §3.1's `noPersonTurn` is undefined for `mSrc = Nothing`; an idle-wake turn (`Send.hs:592`, `idleWakeText`) and `/bg` (`Cli.hs:336`) pass `Nothing` | Security | IN SCOPE | **Fixed — §3.1: the predicate is explicit: no person = `mSrc = Nothing` OR `msChannelKind ∈ {Agent, Background}` OR `smChannel ∉ {web,cli,signal,telegram}` OR a child (`smParent /= Nothing`); the idle-wake turn is recognised by `idleWakeText` too.** |
| 17 | §8 unimplementable at `announceContextWarning :: TurnDeps -> SessionMeta -> IO ()` (no caps, no estimate) | Architect, CTO | IN SCOPE | **Fixed — §8: the warning is emitted from the **loop** (`goWithRetry`, where `due` and the caps both are), not from `announceContextWarning`. The loop already has `estimateTokenCount` and `view0`.** |
| 18 | §7 contradicts §4: an `EKResponse` with the notice text puts the sentence into the conversation + the estimate | Architect | IN SCOPE | **Fixed — §7: `endTurnWithoutRequest` writes NO `EKResponse` and adds NO message. The `sessionNotice` `EKHarness` entry (§4) is the durable end; the conversation on disk is untouched.** |
| 19 | §10's `AgentStartWiring` list misses `TurnEngine.hs:1960` and `test/Seal/Gateway/AgentIntegrationSpec.hs:1090`; 6 files, not 5 | CTO | IN SCOPE | **Fixed — §10.** |
| 20 | `AgentHandoffSpec.hs:142` (batch-mode case) asserts the error contains `"id"`; with optional `id` the new error says `goal` | Architect | IN SCOPE | **Fixed — §10 lists it as rewritten.** |
| 21 | §6 goal scrub uses `scrubDetail (Just [])` (patterns only); prefer the vault-known scrub | Security | IN SCOPE | **Fixed — §6: the goal is scrubbed with the vault's known values (`captureDetail`-style, `VaultRuntime` in scope in `runTurnBody`), falling back to pattern-only when the vault is locked.** |
| 22 | §5 row 4 stale: Signal/Telegram go over HTTP and inherit the web caps | CTO | CONSTRAINT CORRECTION | Fix the row (chat channels are HTTP clients of the gateway). |
| 23 | `askHumanCore`'s timeout leaves the entry in `arsPending` until reaped | Architect | PRE-EXISTING | Noted; the web adapter cancels on timeout anyway (§5). |

### Round 3

Three reviewers returned NEEDS_REVISION — each with one surgical blocker.

| # | Finding | Reviewer | Bucket | Action |
|---|---------|----------|--------|--------|
| 24 | §8's `contextBlocked` is self-defeating: the warning is written via `ccContextNotice` as a `sessionNotice` entry, which becomes the newest one, so the scan flips to False on turn 2 | Architect, CTO | IN SCOPE | **Fixed — §8: the scan ignores the `contextTooLargeWarning` sentence; only choice notices count.** |
| 25 | `mayAnswer = maybe False` breaks the four `SendSpec` cases that pass `Nothing` and expect `SendAnswer`; and contradicts §3.1's rule that `Nothing` is not "no person" | CTO | IN SCOPE | **Fixed — §3.2: `maybe True` — only an explicit `Agent`/`Background` kind is refused; `Nothing` is a person.** |
| 26 | §6's goal scrub is unbuildable: `captureDetail` is unexported in `TurnEngine` (which imports `Loop`) and `AgentEnv` has no `VaultRuntime` | Security | IN SCOPE | **Fixed — §6: a third caps field `ccContextHandoff :: Text -> IO (Maybe Text)`, wired in `TurnEngine` where the vault and the registry are in scope; the loop just passes the candidate text.** |
| 27 | §10 says the batch-mode handoff error "still names `tasks`/`id`" — with optional `id` the input has neither, so the error names `goal` only | Architect | IN SCOPE | **Fixed — §10: pin the new text.** |
| 28 | §8 warning emitted at the top of `goWithRetry` re-runs per tool-loop iteration → duplicate notes | Architect | IN SCOPE | **Fixed — §8: emitted once per turn at the turn's entry, not per iteration.** |
| 29 | §6 says "5 files" vs §10's 6 — reconcile | Architect | CONSTRAINT CORRECTION | Fixed (§6 now says 6). |
| 30 | Done-when 7 (Signal/Telegram/CLI visibility, reload) and Done-when 8 (`/bg`, cron) have no §9 test | CTO | IN SCOPE | **Fixed — §9 adds them.** |
| 31 | §5's CLI/web adapter rows are redundant (`choiceCaps` overwrites `ccContextChoice`) | CTO | CONSTRAINT CORRECTION | Fixed — §5 says the overrides live in the caps closures, not `choiceCaps`. |
| 32 | `ContextChoice` is called a leaf but §3.1/§8 put `SessionMeta`/`EntryRecord` functions in it | CTO | IN SCOPE | Fixed — §2: the module imports `Seal.Session.Meta` and `Seal.Transcript.Entries`; still no cycle (both are leaves). |
| 33 | `deliverNextAnswerResolvedAny` is session-agnostic; a human line can answer another session's pending ask | Security | PRE-EXISTING | Noted; human-only path, not this feature. |

## 2. The choice: pure text, one ADT

New module `src/Seal/Agent/ContextChoice.hs` — a leaf: it imports only
`Data.Text`, `QuestionOption`, `Seal.Session.Meta` (for `SessionMeta`) and
`Seal.Transcript.Entries` (for `EntryRecord`), none of which imports back — so
`Loop.hs`, `TurnEngine.hs`, `Worker.hs` and the tests can name it without
cycles:

```haskell
-- | What happened when the loop asked the person what to do.
data ChoiceAnswer
  = ChoiceNoPerson      -- ^ no person is present (sub-agent / bg / cron)
  | ChoiceReply Text    -- ^ a person answered (or did not): the raw reply
  deriving stock (Eq, Show)

data ChoiceOutcome
  = OutcomeCompact
  | OutcomeAutoHandoff
  | OutcomeManualHandoff
  | OutcomeNoChoice     -- ^ no answer / cancel / timeout / unrecognised text
  deriving stock (Eq, Show)

-- | Total: every ChoiceAnswer maps to exactly one outcome.
outcomeOf :: ChoiceAnswer -> ChoiceOutcome
outcomeOf ChoiceNoPerson   = OutcomeNoChoice       -- caller checks NoPerson first (§7)
outcomeOf (ChoiceReply t)  = parseChoice t

choicePromptQuestion :: Text
choicePromptQuestion =
  "This conversation is too large for the model's context window. What would \
  \you like to do? Nothing is sent until you choose."

choicePromptOptions :: [QuestionOption]
choicePromptOptions =
  [ QuestionOption "Compact" "Summarise older messages for this request. The \
      \full history stays on disk."
  , QuestionOption "Automatic handoff" "Start a new session to continue this \
      \work, and end this turn."
  , QuestionOption "Manual handoff" "End this turn so you can write and \
      \commit the handoff yourself."
  ]

-- | Labels, case-insensitive and trimmed, or the 1-based number.
-- Anything else (including "", the sentinels, noPromptReply) → OutcomeNoChoice.
parseChoice :: Text -> ChoiceOutcome
```

### 2.1 Prompt rendering

The generic chat/CLI rendering (`formatQuestionWithOptions`) appends
`"Reply with a number or type your own answer."` — true for `ASK_HUMAN`, false
for a three-way menu where free text is a no-choice. So `choicePromptQuestion`
carries its own trailer and the prompt is `AskPrompt choicePromptQuestion
choicePromptOptions AkAskHuman` **only for the channel's native option
rendering** (the web AskCard shows the three buttons). For the CLI and chat
adapters the same `formatQuestionWithOptions` result is accepted — a free-text
answer there becomes `OutcomeNoChoice` and the notice says so, which is a
truthful outcome, not a silent drop. This is stated in the requirements copy
("Reply with a number or the option name"), so no adapter change is needed.

### 2.2 The fixed sentences

All six are session-recorded verbatim, so all come from `ContextChoice` (no
runtime text is ever interpolated except the session id):

```haskell
noticeCompact       = "Older messages were summarised for the request just sent. \
                      \The full conversation is still in this session's history."
noticeAutoHandoff   s = "Handed off to a new session: " <> s <> ". This turn ends here."
noticeManualHandoff = "Turn ended. Write and commit the handoff document, then \
                      \start a new session."
noticeNoChoice      = "Request not sent: this conversation is too large for the \
                      \model's context window, and no choice was made. Compact, \
                      \hand off, or start a new session."
noticeUnattended    = "Request not sent: the context window is full and no \
                      \person is available to choose what to do."
noticeHandoffFailed = "Request not sent: a new session could not be started. \
                      \Compact, hand off manually, or start a new session."
contextTooLargeWarning =
  "This session is over the model's context window. The next turn will ask again."
```

`noticeAutoHandoff` takes the session id as an argument (a fixed sentence plus
an id); the other five are constants. A handoff *dispatch failure* uses
`noticeHandoffFailed` — never the opcode's `Denied`/`ExecFailed` text (the
`sessionNotice` payload is not redacted server-side; see §12).

## 3. Caps: the choice cap returns an ADT (not `Text`)

`ChannelCaps` in `src/Seal/Channel/Caps.hs` gains three fields:

```haskell
, ccContextChoice :: AskPrompt -> IO ChoiceAnswer
  -- ^ Ask the person what to do when a request would not fit the window.
  -- 'ChoiceNoPerson' when no person is present; 'ChoiceReply' with the
  -- person's raw answer otherwise ('' = no answer).
  -- Default (in 'def'): \_ -> pure ChoiceNoPerson  — fail closed, and the
  -- loop's unattended branch FAILS THE TURN visibly, so a caps value that
  -- forgot to wire it can never quietly compact.
, ccContextNotice :: Text -> IO ()
  -- ^ Persist one durable, session-visible sentence. Default: no-op.
, ccContextHandoff :: Text -> IO (Maybe Text)
  -- ^ Perform the automatic handoff for the candidate goal text.
  -- 'Just' the new session id on success, 'Nothing' on failure (§6).
  -- Default (in 'def'): \_ -> pure Nothing (fail closed).
```

Three fields, all supplied in `def` (the sweep §3.1/§3.2 refers to).

The `Default` instance exists and every field is supplied, so `def { … }` at
all ~76 sites keeps working: a caps value that does not override
`ccContextChoice` gets `ChoiceNoPerson` (unattended → the turn fails, per
requirement 8). The adapters that DO override it are enumerated in §5 — that
is the whole list, so a forgotten adapter cannot silently compact; the worst it
can do is fail closed.

`ccContextNotice` defaults to a no-op; production wiring overrides it, as
`c83ac1ec` did for `ccRecordTruncationOutcome`.

A new `opcodeCaps` (new code — `c83ac1ec` had one, `4f61c806` deleted it) in
`Seal.Channel.Caps` neutralises all three: `ccContextChoice = \_ -> pure
ChoiceNoPerson`, `ccContextNotice = \_ -> pure ()`, `ccContextHandoff = \_ ->
pure Nothing`. The registry gets
`opcodeCaps askAwareCaps`; the loop keeps the real caps.

### 3.1 Who may be asked

`runTurnBody` (`TurnEngine.hs:869`) has `mSrc :: Maybe MessageSource` in scope.
A turn with nobody in front of it must not ask — and must not register an ask,
so there is nothing for a peer session to answer:

```haskell
-- No person is present when the turn was synthesised (idle wake), arrived
-- from another session (SESSION_SEND stamps Agent), came from a headless
-- channel (bg / cron), or belongs to a child session.
noPersonTurn :: SessionMeta -> Maybe MessageSource -> Text -> Bool
noPersonTurn meta mSrc userText =
     userText == idleWakeText
  || maybe False isNonHumanKind mSrc
  || not (qualifiesForContextChoice meta)
  where
    isNonHumanKind ms = msChannelKind ms `elem` [Agent, Background]

-- The c83ac1ec rule, with `agent` excluded:
qualifiesForContextChoice :: SessionMeta -> Bool
qualifiesForContextChoice meta =
  isNothing (smParent meta)
    && smChannel meta `elem` ["web", "cli", "signal", "telegram"]
```

- `userText == idleWakeText` catches the synthetic wake-up turn, which passes
  `mSrc = Nothing` (`Send.hs:592`) — Security's round-2 blocker 2.
- `mSrc = Nothing` is NOT by itself "no person": a CLI foreground turn passes a
  `Cli`-kind source, but older wirings pass `Nothing`; the channel/parent test
  in `qualifiesForContextChoice` is what decides those.
- `/bg` (`smChannel = "bg"`) and `cron` fail `qualifiesForContextChoice`;
  `agent` (handoff sessions, `smChannel = "agent"`) is deliberately excluded;
  a child fails on `smParent`.
- `smChannel` is the session's **origin** channel: a session created on the CLI
  and later messaged from the web still asks. That is right.

### 3.2 Who may answer the choice

The choice ask is an ordinary `AkAskHuman` in the shared `AskReplyStore`, so
without a guard a peer session's `SESSION_SEND mode:"answer"` would resolve it
(`deliverNextAnswerResolvedId` → `routeInMap` → oldest `AkAskHuman` for the
session). The guard is on the **delivery** side, once:

```haskell
-- Seal/Gateway/Send.hs — both answer paths (handleSendTurn's Plain branch at
-- :872 and handleSendPlain at :978) pass the inbound source; a send whose
-- Only a message that names its origin as another session (SESSION_SEND
-- stamps Agent) or a background wake is refused. 'Nothing' (a source-less
-- send: CLI foreground, older wirings, tests) is treated as a person, which
-- is the pre-existing rule everywhere else in the gateway.
mayAnswer :: Maybe MessageSource -> Bool
mayAnswer mSrc = maybe True (\ms -> msChannelKind ms `notElem` [Agent, Background]) mSrc
```

`handleSendPlain` and `handleSendTurn` take `mSrc :: Maybe MessageSource`
already; when `not (mayAnswer mSrc)` they skip `deliverNextAnswerResolvedId`
and route the text as a plain turn (the message is still delivered; it simply
does not answer). The two `SESSION_SEND` paths stamp `mkAgentMessageSource` →
`Agent` (`Send.hs:759`), so a peer session can never answer.

Human surfaces are unaffected: web POST `/send` stamps `Web` (or the body's
channel), `signal`/`telegram` inbound stamp their own kind, the CLI's
`deliverNextAnswerResolvedAny` (`Cli.hs:468`) is the human typing at the prompt,
and a source-less send (`Nothing`) is treated as a person — which is what the
four existing `SendSpec` cases (`:1729`, `:1761`, `:1810`, `:2081`) assume, so
they stay green. Note that the web body's `channel` field is client-claimed
(`API.hs:588`): a claimed `agent` only loses the ability to answer, never gains
one, so the rule is fail-closed. This is the same rule §3.1 uses for *asking*:
`Nothing` is not "no person" for a `web`/`cli` session — `qualifiesForContextChoice`
decides those, on `smChannel`.

The choice's own ask stays in the shared store (the web AskCard renders its
three buttons from `paOptions`); only a non-human sender is refused delivery.
`POST /api/sessions/:id/questions/:qid/answer` is an HTTP route a session
opcode cannot reach.

## 4. The durable notice

`recordSessionNoticeEntry :: IndexedTranscriptHandle -> Text -> IO ()` in
`src/Seal/Handles/Transcript.hs` (restored from `c83ac1ec`, taking the sentence
because the ADT lives in the leaf `ContextChoice`):

```haskell
entry = EntryRecord { erId = harnessId, erKind = EKHarness, erConvLen = 0
                    , erHarness = Just "session-notice"
                    , erMeta = Map.fromList [("sessionNotice", A.String sentence)] }
itwRecordAndAck tHandle (IndexedTranscriptWrite [] entry)
```

A zero-delta harness entry does not move the conversation cursor (the restored
`c83ac1ec` TranscriptSpec case asserts this). The gateway filter lets it
through (`Gateway/Transcript.hs:756`); the frontend renders it as a `note` row
(`rows.ts:453`).

## 5. Wiring (enumerated — one line per adapter)

`src/Seal/Core/TurnEngine.hs` (`runTurnBody`, where the deleted
`wiredQualifyingCaps` / `qualifiesForTruncationApproval` lived):

```haskell
choiceCaps :: ChannelCaps
choiceCaps = askAwareCaps
  { ccContextChoice  = if noPersonTurn meta' mSrc userText
                         then \_ -> pure ChoiceNoPerson
                         else \p -> do
                           r <- timeout choicePromptTimeoutUs (ccPrompt askAwareCaps p)
                           pure (maybe (ChoiceReply "") ChoiceReply r)
  , ccContextNotice  = noticeWriter
  , ccContextHandoff = handoffWriter     -- §6; only reachable after a person chose
  }

noticeWriter :: Text -> IO ()
noticeWriter sentence = do
  recordSessionNoticeEntry tHandle sentence
  catchSyncIO (ccShowHuman askAwareCaps sentence) ()

choicePromptTimeoutUs :: Int
choicePromptTimeoutUs = 120 * 1000000
```

On timeout the web adapter `cancelAsk`s the pending ask (the `AskReplyStore` is
in scope in `Send.hs`, not in `TurnEngine.hs`): the web `ccContextChoice`
closure wraps `ccPrompt` and cancels on expiry, so no live question lingers.

Which adapters override `ccContextChoice` (everything else takes the `def`
default `ChoiceNoPerson`, which fails closed per §3):

`choiceCaps` in `TurnEngine` overwrites `ccContextChoice`/`ccContextNotice` on
the caps value it is given; the *prompt primitive* under it is the adapter's
`ccPrompt` (§3). So the "adapter wiring" is:

| adapter | where the prompt primitive lives | effect |
| --- | --- | --- |
| web (and the Signal/Telegram chat clients, which are HTTP clients of the gateway and share the web caps) | `Seal/Gateway/Send.hs` `webTurnCaps` (1273) → `ccPrompt` → `askHumanWithOptions` (the AskCard's three buttons) | `choiceCaps` wraps it; a timeout `cancelAsk`s the pending ask (the store is in scope there) |
| CLI/TUI | `Seal/Channel/Cli.hs:212` `ccPrompt` → `formatQuestionWithOptions` + `cliPromptReply` | `choiceCaps` wraps it; `ccShowHuman` prints the notice |
| `/bg` (CLI) | `Cli.hs:271` `bgCaps` | `noPersonTurn` (smChannel `bg`) → `ChoiceNoPerson`; no ask |
| child worker | `Worker.hs:453 capturingCaps` | `noPersonTurn` (smParent) → `ChoiceNoPerson`; `ccContextNotice` writes to the child's transcript |

And the delivery guard (§3.2) in `Seal/Gateway/Send.hs`: `handleSendPlain`
(:969) and `handleSendTurnWithAttachments` (:840) skip the
`deliverNextAnswerResolvedId` call when `not (mayAnswer mSrc)`.

## 6. Automatic handoff without an agent id

Requirements: no agent named → the session's bound agent (`smAgent`), else the
configured default agent; neither → a truthful failure.

`AGENT_MANAGE handoff` (`src/Seal/ISA/Ops/Agent.hs`) requires `id` in two
places: `authorizeHandoff` (:905) and `handleHandoff` (:1090, the `(Nothing, _)`
case at :1169).

1. `authorizeHandoff`: require only a non-empty `goal`; `id` optional and
   validated when present.
2. `handleHandoff`: when `idField v` is `Nothing`,
   - `smAgent` of the calling session (already read via
     `readSessionMeta (aswPaths wiring) (aswParentSession wiring)` at :1105),
   - else the configured default agent: add
     `aswDefaultAgent :: IO (Maybe AgentDefId)` to `AgentStartWiring`
     (`buildStartWiring` fills it from `resolveDefaultAgent (bAgentDefs
     sessionBackends) cfg` — `resolveDefaultAgent` is already imported in
     `Session/Store.hs:351` and re-exported),
   - else `OpResult … True` with the fixed message
     `"AGENT_MANAGE handoff: no agent named, and this session has no bound agent and no default_agent is configured"`.
   `AgentStartWiring` has 19 construction sites in 6 files (no `Default`
   instance) — §10 lists them.
3. **The loop does not dispatch the handoff itself.** It cannot: the vault
   (needed to scrub the goal) is not in `AgentEnv`, and `captureDetail` lives
   in `TurnEngine.hs` (unexported) which imports `Loop` — a cycle waiting to
   happen. So the caps carries the handoff, next to the choice:

   ```haskell
   , ccContextHandoff :: Text -> IO (Maybe Text)
     -- ^ Given the loop's candidate goal text, perform the handoff.
     -- 'Just' the new session id on success, 'Nothing' on any failure.
     -- Default (def): \_ -> pure Nothing (fail closed → noticeHandoffFailed).
   ```

   `TurnEngine` wires it (it has `tdVault`, `isaReg`, `tHandle`, `sid`):

   ```haskell
   ccContextHandoff = \candidate -> do
     goal <- scrubbedGoal tdVault candidate          -- vault-known scrub + 300-char cap
     (r, _mMachine) <- runApp appEnv (dispatchOn isaReg tHandle localBackend uioEnv
                         (either (const defaultToolTimeoutConfig) toolTimeoutConfig eCfg)
                         turnAbortFlag Nothing
                         (OpName "AGENT_MANAGE")
                         (object ["action" .= ("handoff" :: Text), "goal" .= goal]))
     pure $ case r of
       Right res | not (orIsError res) -> childSessionOf (orRecorded res)  -- mkSessionId-validated
       _                               -> Nothing
   ```

   `scrubbedGoal` uses the vault's known values (`captureDetail`'s helper,
   `TurnEngine.hs:1130`, made a local function shared by both callers) and caps
   the text at 300 chars. The `child_session` is read from the opcode's
   `orRecorded` JSON and re-validated with `mkSessionId` — never a raw
   `TrpText`.

4. **The candidate text** is the turn's own human message, not the last
   `Message User` in `msgs` (which can be a sub-agent completion or a
   tool-result message): the `userText` argument of `runTurnWithCompletions`
   (`Loop.hs:212`), lexically in scope for `goWithRetry`. The loop passes

   ```
   "Continue the work from session <sid>: <first 300 chars of userText>"
   ```

   and the caps callback scrubs and caps before dispatching.

5. `OutcomeAutoHandoff` in the loop:

   ```haskell
   mNewSid <- ccContextHandoff (aeCaps env) candidate
   record (maybe noticeHandoffFailed noticeAutoHandoff mNewSid)
   endTurnWithoutRequest
   ```

   A failed dispatch (no def, paused, depth, or a `Left`/`orIsError` result) →
   `noticeHandoffFailed` and the turn ends without sending — never the opcode's
   error text.

## 7. The loop branch

`goWithRetry`'s `due` block (`src/Seal/Agent/Loop.hs:420`):

```haskell
if due
  then do
    ans <- askChoice                       -- ccContextChoice, once
    case ans of
      ChoiceNoPerson -> do
        record noticeUnattended
        throwIO (ProviderFailed CauseContextTooLarge Nothing)   -- unattended = fail
      ChoiceReply raw -> case parseChoice raw of
        OutcomeCompact -> do
          mNew <- compactConversation cfg mCheckpoint msgs
          record noticeCompact
          … existing estimate check + proceed
        OutcomeAutoHandoff -> do
          ok <- runHandoff (derivedGoal env msgs)
          record (if ok then noticeAutoHandoff sid' else noticeHandoffFailed)
          endTurnWithoutRequest
        OutcomeManualHandoff -> do
          record noticeManualHandoff
          endTurnWithoutRequest
        OutcomeNoChoice -> do
          record noticeNoChoice     -- this entry IS the context-blocked mark (§8)
          endTurnWithoutRequest
  else … send as today
```

`endTurnWithoutRequest` writes **no** `EKResponse` and adds **no** message to
the conversation: the durable record is the `sessionNotice` `EKHarness` entry
(§4), which is already visible in the session. It flips `aeStopFanoutDone` so
the engine cleanup does not fan out a stale reply, calls `aeOnEntry` so the web
sees the notice live, and returns — no `CompletionRequest` is built, so nothing
leaves the machine.

`OutcomeCompact` keeps the existing post-compaction guard
(`estimate' > usableWindowTokens cfg` → `CauseContextTooLarge`).

**The unattended / no-choice split is explicit**: `ChoiceNoPerson` → the
"no person" notice + `CauseContextTooLarge` (the turn fails visibly, as
requirement 8 asks); `ChoiceReply ""` (a person did not answer) →
`OutcomeNoChoice` → "no choice was made" notice + the turn ends cleanly and the
session is marked context-blocked. One ADT, two branches, no overloaded `""`.

## 8. The every-turn warning after a no-choice (derived, emitted by the loop)

Requirement 6: after a no-choice, **every** later turn warns that the context
window is too large.

- The warning is emitted from the **loop**, not from `announceContextWarning`
  (`TurnEngine.hs:1326` has no caps and no estimate): `goWithRetry` already
  computes `due` from `estimateTokenCount` (`Loop.hs:419`) and has the loop's
  caps, so at the top of `goWithRetry`:

  ```haskell
  -- In runTurnWithCompletions, beside the other per-turn IORefs (Loop.hs:317):
  warnedRef <- newIORef False        -- the per-turn "already warned" latch

  -- Inside goWithRetry, where `due` is bound (Loop.hs:419):
  alreadyWarned <- liftIO (readIORef warnedRef)
  when (contextBlocked entries && due && not alreadyWarned) $ liftIO $ do
    writeIORef warnedRef True
    ccContextNotice (aeCaps env) contextTooLargeWarning
  ```

  `goWithRetry` re-enters on every tool-loop iteration (`go` at `Loop.hs:855`,
  `:968`) and on a degenerate retry (`:617`), so a bare `when … due` would emit
  one note per iteration — the latch makes it once per turn, and a later turn
  gets its own latch (fresh `warnedRef`). `entries` is read once per turn
  (`itwReadEntries`, `Loop.hs:251`) — no new persisted state.
- `contextBlocked :: [EntryRecord] -> Bool` is pure (in `ContextChoice`): True
  iff the newest `sessionNotice`-carrying `EKHarness` entry — **ignoring the
  `contextTooLargeWarning` sentence itself** — is `noticeNoChoice`. A later
  `noticeCompact` / `noticeAutoHandoff` / `noticeManualHandoff` entry
  supersedes it. (Without that exclusion the first warning would become the
  newest entry and switch itself off.)
- It clears itself: the first later turn whose request fits (`not due`) emits
  nothing, and any choice notice supersedes it — "until the person picks a
  choice, frees the window, or starts a new session" (PM blocker #2).
- CLI/TUI: `ccContextNotice` is wired to `ccShowHuman` (§5), which the CLI's
  caps sets to `putStrLn` (`Cli.hs:211`); the existing 80% warning stays
  broker-only and untouched.

## 9. Tests (TDD — each failing before its unit)

- `test/Seal/Agent/ContextChoiceSpec.hs` (new): `parseChoice` table (labels,
  numbers, case/whitespace, empty, sentinels, `noPromptReply`, junk); the six
  notices + `contextTooLargeWarning`; `choicePromptOptions` passes
  `validateOptions` (labels 8/17/14 bytes, unique; descriptions ≤ 200);
  `contextBlocked` on a hand-built entry list (no-choice → True; then compact →
  False; empty → False).
- `test/Seal/Agent/LoopSpec.hs` (`describe "context compaction"`, ~3327):
  - **rewritten** "summarizes older history…" (`mkCompactionEnv` now wires
    `ccContextChoice` to answer `"Compact"`) — the existing assertions stand;
  - **new** "asks before compacting: a request is not made until the person
    chooses" (answer `"Compact"`, assert the summary request comes after the
    prompt call);
  - **new** "no choice sends no request and records the notice"
    (`ccContextChoice = \_ -> pure (ChoiceReply "")` → no request in `reqRef`,
    `sessionNotice` == `noticeNoChoice`);
  - **new** "Manual handoff sends no request";
  - **new** "Automatic handoff dispatches AGENT_MANAGE handoff and sends no
    request" (stub registry/worker; the input has `goal` = the derived text);
  - **new** "a sub-agent caps (`ChoiceNoPerson`) refuses with the unattended
    notice and fails the turn with CauseContextTooLarge";
  - **new** "a later request asks again (no once-per-session mark)".
- `test/Seal/ISA/Ops/AgentHandoffSpec.hs`: **rewritten** "rejects missing id"
  (:130) → "accepts goal-only and resolves the session's bound agent"; new:
  falls back to the configured default agent; fails truthfully with neither.
- `test/Seal/Handles/TranscriptSpec.hs`: `recordSessionNoticeEntry` writes a
  zero-delta `EKHarness` entry carrying `sessionNotice`, cursor unmoved.
- `test/Seal/Gateway/TranscriptSpec.hs`: a `sessionNotice` payload passes the
  harness filter (re-add c83ac1ec's case).
- `test/Seal/Gateway/SendSpec.hs`:
  - a `SendAnswersQuestion` send whose `MessageSource` is `Agent`-kind does
    NOT resolve a pending ask (returns `SendAssistant` and the ask is still
    pending) — §3.2;
  - the same send with a `Web` source does resolve it (the existing cases stay
    green);
  - a turn whose source is `Agent`-kind (or a wake turn whose text is
    `idleWakeText`) gets `ccContextChoice → ChoiceNoPerson` and registers no
    ask.
- `test/Seal/Agent/LoopSpec.hs`:
  - "a turn that loops through two tool iterations emits the warning exactly
    once" (the latch);
  - "after a no-choice, **three** later turns whose requests are still too
    large each emit the warning" (Done-when 6 is *every* turn; a single-turn
    test would pass even with the self-suppression bug), and "the warning does
    not make the next turn think there was no no-choice" (§8's exclusion);
  - "a later turn whose request fits emits none";
  - "the handoff goal is the human's text, scrubbed, capped at 300 chars" (a
    user message containing a vault secret string), wired through
    `ccContextHandoff`.
- `test/Seal/Channel/CapsSpec.hs`: `opcodeCaps` neutralises `ccContextChoice`,
  `ccContextNotice` and `ccContextHandoff`, and keeps `ccPrompt`.
- `test/Seal/Core/TurnEngineSpec.hs` (or the nearest existing spec):
  `qualifiesForContextChoice` includes web/cli/signal/telegram and excludes
  `agent`/`background`/child; `noPersonTurn` is True for `idleWakeText` and for
  an `Agent`/`Background` source; the notice writer writes the entry through
  `recordSessionNoticeEntry` and calls `ccShowHuman` (Done-when 7: the same
  path serves web, Signal, Telegram and CLI, since Signal/Telegram/CLI are
  HTTP/terminal clients over the same `ccPrompt`/`ccShowHuman` pair).
- `test/Seal/Gateway/SendSpec.hs` (Done-when 7/8): a `sessionNotice` entry is
  in the replayed transcript after a fresh read of `entries.jsonl` (reload
  survives); a `/bg`-channel session takes the unattended branch (no prompt,
  `noticeUnattended`, no request); a cron session likewise.
  Web, Signal and Telegram all route through `webTurnCaps` → `ccPrompt` →
  `askHumanWithOptions` and `ccShowHuman`; the CLI through its own
  `ccPrompt`/`ccShowHuman` pair. The same `sessionNotice` writer serves all
  four, so one path covers Done-when 7's four surfaces.
- `test/Seal/Agent/LoopSpec.hs`: "no request is built in the unattended /
  no-choice / handoff paths" (assert `reqRef` is empty — Done-when 1, 6, 8).

## 10. Files touched

Production:

- `src/Seal/Agent/ContextChoice.hs` (NEW: the ADT, `parseChoice`,
  `contextBlocked`, the fixed sentences, `noPersonTurn`/`qualifiesForContextChoice`)
- `src/Seal/Agent/Loop.hs` (the `due` block; endTurnWithoutRequest; the §8
  warning line)
- `src/Seal/Channel/Caps.hs` (three fields + `def` + `opcodeCaps`)
- `src/Seal/Core/TurnEngine.hs` (`loopCaps`, `choiceCaps`, `noticeWriter`,
  `buildStartWiring`)
- `src/Seal/Handles/Transcript.hs` (`recordSessionNoticeEntry`)
- `src/Seal/Gateway/Send.hs` (web `ccContextChoice` with `cancelAsk`; the
  `mayAnswer` guard on both answer paths)
- `src/Seal/Channel/Cli.hs` (`ccContextChoice` on the CLI caps; `/bg` stays
  `def`)
- `src/Seal/Agent/Runtime/Delegation/Worker.hs` (`ccContextNotice` to the
  child's transcript; `ccContextChoice` stays `def`)
- `src/Seal/ISA/Ops/Agent.hs` (`authorizeHandoff`, `handleHandoff`,
  `aswDefaultAgent`)

`ChannelCaps`'s `def` instance keeps every field, so no `def { … }` site breaks
(§3). The sites that OVERRIDE `ccContextChoice` are the four in §5.

`AgentStartWiring` gains `aswDefaultAgent :: IO (Maybe AgentDefId)` — 19
construction sites in **6 files**:

- `src/Seal/Core/TurnEngine.hs:1654` (`buildStartWiring`) and its nested
  twin `:1960`
- `test/Seal/Phase5Spec.hs` (2), `test/Seal/ISA/IntegrationSpec.hs` (1),
  `test/Seal/ISA/Ops/AgentSpec.hs` (~12),
  `test/Seal/ISA/Ops/AgentHandoffSpec.hs` (helper `mkWiring`),
  `test/Seal/Gateway/AgentIntegrationSpec.hs:1090` (`gateTestWiring`)

A `mkAgentStartWiring` test helper (defaulting `aswDefaultAgent = pure Nothing`)
keeps that a one-line change per site.

Tests rewritten (their old assertions are now wrong):

- `test/Seal/Agent/LoopSpec.hs` `describe "context compaction"` (~3327):
  `mkCompactionEnv` must wire `ccContextChoice` to answer `"Compact"`, because
  `aeCaps = def` now yields `ChoiceNoPerson` and the turn would fail.
- `test/Seal/ISA/Ops/AgentHandoffSpec.hs`: "rejects missing id" (:130) →
  "accepts goal-only and resolves the bound agent"; "rejects batch mode"
  (:142) asserts the error contains `"id"` — with `id` optional the new text
  is `"AGENT_MANAGE handoff requires a 'goal'."`, so pin that.
- `test/Seal/Agent/LoopSpec.hs` cases that assert compaction runs with a
  default caps (`aeCaps = def`, lines ~3390 and ~3413) — the same `mkCompactionEnv`
  fix covers them.

New tests: §9.

## 11. Out of scope / pre-existing

- Compaction's summarizer cost (`crMaxTokens = 4096`, thinking counted in the
  estimate, chunk fan-out) — separate bugs, to be filed as their own issues;
  this change only stops compaction from running **unasked**.
- Making automatic handoff also write a handoff *document* — the requirement is
  the existing `AGENT_MANAGE handoff` path (a fresh session with the derived
  goal).
- The once-per-session 80% warning and the status bar figure — untouched.

## 12. Notes on the security notes that are not requirements

- `sessionNotice` payloads are not redacted server-side — true today for the
  restored writer too. Every sentence in §2.2 is a compile-time constant (the
  only interpolation is a session id), so no runtime text can reach it.
- The derived handoff goal is the one place a person's text enters a new
  session's transcript; it is scrubbed (§6).
