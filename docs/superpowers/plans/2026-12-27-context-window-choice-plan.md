# Context-window choice prompt — Implementation Plan (Rev 2)

**Design**: `docs/superpowers/specs/2026-12-27-context-window-choice-design.md` (Rev 3, gate approved)
**Requirements**: `docs/superpowers/requirements/2026-12-27-context-window-choice-requirements.md` (approved 2026-12-27)
**Branch**: `fix/context-window-prompt`

TDD throughout: failing test first, minimal implementation, targeted spec,
then `make check`. The tree compiles at every work-unit boundary. No
`--no-verify`, no skipped tests.

## Plan-gate triage (round 1)

Three reviewers: Scope PASS, Feasibility FAIL, Completeness FAIL. Triage:

| # | Finding | Reviewer | Fix |
|---|---------|----------|-----|
| 1 | `warnedRef`/`entries`/`userText` are `do`-bound in `runTurnWithCompletions`, invisible in the `where`-bound `goWithRetry` (Loop.hs:318/381) | Feasibility | **Fixed — WU-4 threads them: `go`/`goWithRetry` signatures gain `entries` + `warnedRef` (or a `TurnCtx` record), and `userText` is bound in the `where` (from the `userText` argument, which IS in scope in the `where`).** |
| 2 | `childSessionOf` does not exist; `AGENT_MANAGE handoff` returns `{"results":[{"child_session":…}]}` | Feasibility | **Fixed — §6's `handoffWriter` parses `orRecorded`'s `results[0].child_session` via Aeson and re-validates with `mkSessionId`.** |
| 3 | `resolveDefaultAgent` not imported in TurnEngine.hs:169, **and its type is `AgentDefBackend -> RuntimeConfig -> IO (Maybe AgentDefId, Maybe Text, Maybe Text)`** (Store.hs:351) — not `IO (Maybe AgentDefId)` | Feasibility (round 2) | **Fixed — WU-3 adds the import and projects the tuple: `(\`(mDef, _, _) -> mDef) <$> resolveDefaultAgent …`. §6 of the design's `aswDefaultAgent :: IO (Maybe AgentDefId)` is a projection over it.** |
| 4 | CLI/TUI never wired — no one can answer on the CLI | Completeness | **Fixed — WU-4 includes `Cli.hs` (`ccContextChoice` passed to `choiceCaps` via the existing `ccPrompt`) and a CliSpec check.** |
| 5 | Sub-agent notice missing (`Worker.hs` `ccContextNotice`) | Completeness | **Fixed — WU-4 includes `Worker.hs` `capturingCaps` with `ccContextNotice` writing to `childTHandle`, and a WorkerSpec case.** |
| 6 | Missing tests: goal scrub/cap, reload replay, prompt timeout→cancelAsk, Gateway/Transcript filter | Completeness, Scope | **Fixed — WU-4/WU-2 add them (listed below).** |
| 7 | `noticeWriter` not named in WU-4 | Completeness | **Fixed — WU-4 names it.** |
| 8 | WU-4 bundles the loop branch, the delivery guard, and goal scrubbing | Scope (non-blocking) | **Fixed — the delivery guard (`mayAnswer`) moves to its own WU (WU-4b) with its SendSpec tests; goal scrubbing stays with the handoff step it belongs to.** |
| 9 | `ProviderFailed CauseContextTooLarge (Just "…")` vs §7's `Nothing` | Scope (non-blocking) | **Fixed — `Nothing`, matching §7 and the design's unattended branch.** |

### Round 2 (fresh reviewers)

Feasibility: two defects (fixed above: the `resolveDefaultAgent` tuple; no
CliSpec harness). Completeness: FAIL — three narrow gaps:

| # | Finding | Fix |
|---|---------|-----|
| 10 | Prompt timeout / cancel untested — the web `timeout` → `cancelAsk` wiring (design §5) ships unasserted | **Fixed — WU-4b adds a test: a `choicePromptTimeout`-style short timeout on the web caps' `ccContextChoice` returns `ChoiceReply ""` and the pending ask is gone (a `pendingForSession` check).** |
| 11 | No reload/restart test | **Fixed — WU-2 `TranscriptSpec`: build a transcript whose `entries.jsonl` holds a `sessionNotice` entry, re-open it with fresh `readEntries`, and assert the entry survives with the sentence; and the gateway `reconEntryToFrontend` returns it as a `sessionNotice` payload.** |
| 12 | DW3's "stored conversation keeps every message" is asserted nowhere | **Fixed — WU-4 `LoopSpec`: after `OutcomeCompact`, `itwReadConversation` length is unchanged (the existing assertion is on the compaction case; add it to the new "asks before compacting" case as well), and no `EKCompaction` entry drops any conversation line.** |

---

## WU-1 — `Seal.Agent.ContextChoice`: the pure module

**Files**
- `src/Seal/Agent/ContextChoice.hs` (NEW)
- `seal-harness.cabal` (library `exposed-modules`, test-suite `other-modules`)
- `test/Main.hs` (wire the spec)
- `test/Seal/Agent/ContextChoiceSpec.hs` (NEW)

**Steps**

1. Failing tests in `ContextChoiceSpec`:
   - `parseChoice`: exact labels case-insensitive + trimmed → the three
     outcomes; `"1"`/`"2"`/`"3"` → the three; `""`, `"  "`, `"4"`, `"0"`,
     `"truncate"`, `"yes"`, `sentinelTimedOut`, `sentinelCancelled`,
     `noPromptReply`, `"(cancelled — no answer given)"` → `OutcomeNoChoice`.
   - `choicePromptOptions`: `validateOptions` returns `Right`; the three labels
     are exactly `Compact`, `Automatic handoff`, `Manual handoff`.
   - the six notices: exact text; `noticeAutoHandoff "s1"` contains `"s1"`.
   - `contextBlocked`: `[]` → False; `[no-choice]` → True;
     `[no-choice, contextTooLargeWarning]` → True (the exclusion — a warning
     entry must not switch the state off); `[no-choice, compact]` → False;
     `[no-choice, warning, manual-handoff]` → False; a non-notice harness
     entry (`erHarness = Just "turn-failure"`) is ignored.
   - `qualifiesForContextChoice`: `web`/`cli`/`signal`/`telegram`, no parent →
     True; `bg`, `cron`, `agent`, and any session with `smParent = Just _` →
     False.
   - `noPersonTurn`: `idleWakeText` → True; `Agent`-kind and `Background`-kind
     sources → True; a `Web`-kind source on a `web` session → False.

2. Implement `ContextChoice.hs`:
   - `ChoiceAnswer`, `ChoiceOutcome`, `parseChoice`, `choicePromptQuestion`,
     `choicePromptOptions`, the six notice texts + `contextTooLargeWarning`,
     `contextBlocked`, `qualifiesForContextChoice`, `noPersonTurn`.
   - Imports: `Data.Text`, `Seal.Handles.AskReply (QuestionOption(..))`,
     `Seal.Session.Meta (SessionMeta(..))`, `Seal.Transcript.Entries
     (EntryKind(..), EntryRecord(..))`, `Seal.Core.MessageSource`,
     `Seal.Agent.Injection (idleWakeText)`, `Seal.Gateway.Types.ChannelKind
     (ChannelKind(..))`. No import of `Seal.Agent.Loop`, `TurnEngine`,
     `Handles.Transcript` (leaf — the Gateway.Types module is a leaf too).
   - `parseChoice` is total; no `head`/`!!`; derive the labels from
     `choicePromptOptions`'s labels (no duplicated literals).
   - `contextBlocked` scans `reverse entries`, skips entries whose
     `erMeta["sessionNotice"]` is `contextTooLargeWarning`, returns the
     classification of the first non-skipped `sessionNotice`.

3. Wire `.cabal` (library + test modules) and `test/Main.hs`;
   `cabal build all`; targeted spec green.

**Verify**: `cabal build all`; `cabal test test:tests --test-option=--match
--test-option=ContextChoice`; `cabal test test:tests`.

---

## WU-2 — Caps fields + durable notice writer

**Files**
- `src/Seal/Channel/Caps.hs`
- `src/Seal/Handles/Transcript.hs`
- `test/Seal/Handles/TranscriptSpec.hs`
- `test/Seal/Channel/CapsSpec.hs` (NEW; wire in `.cabal` + `test/Main.hs`)
- `test/Seal/Gateway/TranscriptSpec.hs` (the pass-through case)

**Steps**

1. Failing tests:
   - `TranscriptSpec`: `recordSessionNoticeEntry h sentence` writes exactly one
     new `EKHarness` entry with `erHarness == Just "session-notice"`,
     `erConvLen == 0`, `erMeta["sessionNotice"] == String sentence`; the
     conversation length is unchanged; a following request/response keeps the
     cursor correct.
   - `CapsSpec`: `opcodeCaps` neutralises `ccContextChoice`
     (`ChoiceNoPerson`), `ccContextNotice` (no-op) and `ccContextHandoff`
     (`Nothing`), and preserves `ccPrompt`/`ccSend`/`ccShowHuman`. `def`'s
     `ccContextChoice` returns `ChoiceNoPerson`; its `ccContextHandoff`
     returns `Nothing`; its `ccContextNotice` does not throw.
   - `TranscriptSpec`: a `sessionNotice` payload passes the harness filter
     (re-add `c83ac1ec`'s case).
   - `TranscriptSpec`: **reload/restart** — a transcript whose `entries.jsonl`
     holds a `sessionNotice` entry, re-opened via `readEntries` (a fresh
     handle), yields the entry with the sentence intact; a
     `reconEntryToFrontend` over it carries `sessionNotice`. (Done-when 7.)

2. Implement:
   - `Caps.hs`: add `ccContextChoice :: AskPrompt -> IO ChoiceAnswer`,
     `ccContextNotice :: Text -> IO ()`,
     `ccContextHandoff :: Text -> IO (Maybe Text)` to `ChannelCaps`; supply
     all three in `instance Default ChannelCaps`; add
     `opcodeCaps :: ChannelCaps -> ChannelCaps` (exported).
   - `Handles/Transcript.hs`: `recordSessionNoticeEntry ::
     IndexedTranscriptHandle -> Text -> IO ()` — `EKHarness`, `erConvLen = 0`,
     `erHarness = Just "session-notice"`, `erMeta = Map.fromList
     [("sessionNotice", A.String sentence)]`, via `itwRecordAndAck` +
     `IndexedTranscriptWrite [] entry`. Imports `newHarnessId` +
     `harnessIdToText` (as `c83ac1ec` did — neither is imported today). Export.

3. `cabal build all`; the targeted specs.

**Verify**: `cabal build all`; `TranscriptSpec`, `CapsSpec`.

---

## WU-3 — `AGENT_MANAGE handoff` without an agent id

**Files**
- `src/Seal/ISA/Ops/Agent.hs` (`authorizeHandoff`, `handleHandoff`,
  `AgentStartWiring(..)`)
- `src/Seal/Core/TurnEngine.hs` (`buildStartWiring` + the nested site; the
  `resolveDefaultAgent` import)
- test wirings: `test/Seal/Phase5Spec.hs`, `test/Seal/ISA/IntegrationSpec.hs`,
  `test/Seal/ISA/Ops/AgentSpec.hs`, `test/Seal/ISA/Ops/AgentHandoffSpec.hs`,
  `test/Seal/Gateway/AgentIntegrationSpec.hs`
- `test/Seal/ISA/Ops/AgentHandoffSpec.hs`

**Steps**

1. Failing tests in `AgentHandoffSpec`:
   - `authorizeHandoff` accepts `{action:"handoff", goal:"g"}` (no `id`);
     still rejects a missing/blank `goal`.
   - **rewrite** "rejects missing id" → "accepts goal-only and uses the
     session's bound agent" (the caller's `session.json` has `agent = a1`; the
     stub worker records `ctDefId`).
   - new: goal-only with no bound agent uses the configured default agent
     (`aswDefaultAgent = pure (Just a1)`); goal-only with neither →
     `orIsError` True and the message names the missing agent.
   - **rewrite** "rejects batch mode" assertion: the error text now names
     `'goal'`, not `id`.

2. Implement:
   - `AgentStartWiring` gains `aswDefaultAgent :: IO (Maybe AgentDefId)`
     (next to `aswParentSession`).
   - `authorizeHandoff`: `goal` required non-empty; `id` optional (still
     validated by `mkAgentDefId` when present).
   - `handleHandoff`: resolve the def id:
     `idField v` → else `smAgent <$> readSessionMeta` → else
     `aswDefaultAgent wiring` → else `OpResult … True` with
     `"AGENT_MANAGE handoff: no agent named, and this session has no bound
     agent and no default_agent is configured"`.
   - `buildStartWiring` (TurnEngine `:1654`, nested `:1960`): fill
     `aswDefaultAgent = do (mDef, _, _) <- resolveDefaultAgent (bAgentDefs
     sessionBackends) cfg; pure mDef` where `cfg` is `either (const
     defaultRuntimeConfig) id eCfg`; add `resolveDefaultAgent` to
     TurnEngine's `Seal.Session.Store` import list (`TurnEngine.hs:169-171`
     — `resolveDefaultAgent :: AgentDefBackend -> RuntimeConfig -> IO (Maybe
     AgentDefId, Maybe Text, Maybe Text)`, `Store.hs:351`, so the tuple must
     be projected).
   - Fill the field at every construction site (6 files, 19 sites) with
     `aswDefaultAgent = pure Nothing` in test wirings.

3. `cabal build all`; targeted specs.

**Verify**: `cabal build all`; `AgentHandoffSpec`, `AgentSpec`,
`AgentIntegrationSpec`, `Phase5Spec`.

---

## WU-4 — The loop asks: the choice branch in `goWithRetry`

**Files**
- `src/Seal/Agent/Loop.hs`
- `src/Seal/Core/TurnEngine.hs` (`choiceCaps`, `noticeWriter`,
  `handoffWriter`, `scrubbedGoal`)
- `src/Seal/Agent/Runtime/Delegation/Worker.hs` (`capturingCaps`)
- `test/Seal/Agent/LoopSpec.hs` (rewrite + new cases)
- `test/Seal/Agent/Runtime/Delegation/WorkerSpec.hs`

**No `Cli.hs` change**: the CLI's caps are a local `let` (`Cli.hs:209`) that
`choiceCaps` (built in `runTurnBody`) already wraps — the CLI's `ccPrompt`
(`Cli.hs:212`, `formatQuestionWithOptions` + `cliPromptReply`) IS the prompt
primitive. `CliSpec` has no turn harness and the caps are not exported, so the
CLI behaviour is covered at the Loop level by the `ChoiceReply "2"` →
`OutcomeAutoHandoff` case in `LoopSpec`, not a CliSpec assertion.

**Steps**

1. Failing tests in `LoopSpec` (`describe "context compaction"`):
   - **rewrite** `mkCompactionEnv`: `aeCaps = def { ccContextChoice = \_ ->
     pure (ChoiceReply "Compact"), ccContextNotice = \noticeRef, ... }` — the
     existing three cases keep their assertions.
   - new "asks before compacting: a request is not made until the person
     chooses" (the prompt is called; then a summary request; then the main
     request).
   - new "no choice sends no request and records the notice" (`ChoiceReply ""`
     → `reqRef` empty; the recorded notice is `noticeNoChoice`).
   - new "Manual handoff sends no request and records `noticeManualHandoff`".
   - new "Automatic handoff calls `ccContextHandoff` and sends no request,
     recording `noticeAutoHandoff sid`; a `Nothing` from the callback records
     `noticeHandoffFailed`".
   - new "the unattended caps (`def`, `ChoiceNoPerson`) refuse with
     `noticeUnattended` and fail with `CauseContextTooLarge`; `reqRef` empty".
   - new "a later request asks again (no once-per-session mark)".
   - new "after a no-choice, three later too-large turns each emit
     `contextTooLargeWarning`"; "a turn that loops through two tool iterations
     emits it exactly once"; "a later turn whose request fits emits none".
   - new "the handoff goal is the human's text, scrubbed, capped at 300 chars"
     (a user message containing a string from the vault values list; run
     through `scrubbedGoal`).
   - new "Compact keeps every conversation line on disk" — after
     `OutcomeCompact`, `itwReadConversation` length equals the pre-turn length
     (the existing assertion holds on the rewritten case too), and the
     `EKCompaction` entry it writes does not drop a conversation line (every
     line before the compaction is still in `conversation.jsonl` after).
2. Failing test in `LoopSpec`: `ChoiceReply "2"` → `OutcomeAutoHandoff`
   (the numbered reply the CLI's `cliPromptReply` produces — no CliSpec
   harness exists).
3. Failing test in `WorkerSpec`: a child turn with the default caps records
   `noticeUnattended` into the child's transcript and sends no request.
4. Failing test in `test/Seal/Core/TurnEngineSpec.hs` (or the nearest one;
   wired in `.cabal` + `test/Main.hs`): the `noticeWriter` writes the entry
   (a fake transcript handle sees a `sessionNotice` entry) and calls
   `ccShowHuman` with the sentence; `noPersonTurn` maps `idleWakeText` and an
   `Agent` source to `ChoiceNoPerson`.

4. Implement:
   - **Thread the per-turn values** (Feasibility #1): `go`/`goWithRetry` gain
     `entries` (read at `Loop.hs:251`) and `warnedRef` (new at
     `Loop.hs:317`) as parameters (a small `TurnCtx` record: `entries`,
     `warnedRef`, `userText`) — bind `userText` in the `where` by shadowing
     the argument, since the `where` sees the argument and the `do`-bound
     `entries` only through the signature. Update the five call sites
     (`:317`, `:379`, `:617`, `:855`, `:968`).
   - `goWithRetry` `due` block: ask (or refuse per `noPersonTurn`, which the
     caps already encode — the loop branches on `ChoiceAnswer`):
     - `ChoiceNoPerson` → `record noticeUnattended`, `throwIO (ProviderFailed
       CauseContextTooLarge Nothing)`;
     - `ChoiceReply raw` → `parseChoice raw`:
       - Compact → `compactConversation` as today + record `noticeCompact`;
       - AutoHandoff → `mSid <- ccContextHandoff (aeCaps env) candidate;`
         record `maybe noticeHandoffFailed noticeAutoHandoff mSid`;
         `endTurnWithoutRequest`;
       - ManualHandoff → record `noticeManualHandoff`;
         `endTurnWithoutRequest`;
       - NoChoice → record `noticeNoChoice`; `endTurnWithoutRequest`.
   - `endTurnWithoutRequest`: no `EKResponse`, no message; set
     `aeStopFanoutDone`, call `aeOnEntry`; return.
   - the once-per-turn warning: `contextBlocked entries && due &&
     not alreadyWarned` → `ccContextNotice contextTooLargeWarning` (the latch
     is the threaded `warnedRef`).
   - `candidate` = `"Continue the work from session " <> sessionIdText
     (aeSession env) <> ": " <> T.take 300 userText`.
   - `TurnEngine.hs`: `noticeWriter` (record + `ccShowHuman`), `choiceCaps`
     (design §5), `handoffWriter` (design §6 — **parse
     `orRecorded["results"][0]["child_session"]` via Aeson, re-validate with
     `mkSessionId`**), `scrubbedGoal` (share `captureDetail`'s vault-values
     helper, `TurnEngine.hs:1130`). Wire `loopCaps = choiceCaps` into the
     `AgentEnv`; the registry keeps `opcodeCaps askAwareCaps`.
   - `Worker.hs`: `capturingCaps` gains `ccContextNotice = \s ->
     recordSessionNoticeEntry childTHandle s` (child transcript), direction
     from `Worker.hs:437`.

5. `cabal build all`; targeted specs.

**Verify**: `cabal build all`; `LoopSpec`, `WorkerSpec`.

---

## WU-4b — The delivery guard: `mayAnswer` on the two answer paths

**Files**
- `src/Seal/Gateway/Send.hs`
- `test/Seal/Gateway/SendSpec.hs`

**Steps**

1. Failing tests in `SendSpec`:
   - a `SendAnswersQuestion` send with an `Agent`-kind `MessageSource` does not
     resolve a pending ask (returns `SendAssistant`; the ask is still
     pending);
   - a `Web`-kind source resolves it; a `Nothing` source resolves it (the
     four existing cases stay green).
   - **timeout/cancel**: with a short prompt timeout the web
     `ccContextChoice` returns `ChoiceReply ""` and the pending ask is gone
     (`pendingForSession` is empty) — no live ask lingers after the turn
     ended.

2. Implement: `mayAnswer :: Maybe MessageSource -> Bool` = `maybe True
   (\ms -> msChannelKind ms \`notElem\` [Agent, Background])`; gate the
   `deliverNextAnswerResolvedId` calls at `Send.hs:872` and `:978`; in
   `webTurnCaps` wrap the choice prompt with a timeout that `cancelAsk`s (a
   test for the timeout path can be a unit on the helper — `AskReplyStore`
   timeout).

3. `cabal build all`; `SendSpec`.

**Verify**: `cabal build all`; `SendSpec`.

---

## WU-5 — Full gate

**Files**: none (or a fixed test/lint fallout file).

**Steps**
1. `make check` — build (`-Werror`), full test suite, hlint, frontend tests,
   agent-copy drift.
2. Fix fallout: any `def { … }` site, any hlint hint, any spec that assumed
   compaction runs unconditionally.
3. Re-read the design §9 list and confirm every named spec exists.
4. Commit each WU separately (no `--no-verify`); push; draft PR with the
   template.

**Verify**: `make check` green; the PR body's `User impact` section states
what a person now sees (a prompt instead of silent compaction; the warning on
every turn after a no-answer; handoff without naming an agent).
