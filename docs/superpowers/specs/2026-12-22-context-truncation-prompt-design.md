# Context-truncation prompt — Design (Rev 3)

**Requirements**: `docs/superpowers/requirements/2026-12-22-context-truncation-prompt-requirements.md`
(approved 2026-12-22; defaults + design-review clarifications recorded there).
**Branch**: `fix/context-truncation-logging` (increment 2 on top of the landed WARN logging).
**Rev 4**: acts on the five-agent design gate round 3 (WU-4 fixture inventory
completed). Triage at §0.

> Every claim below was read from the tree at the branch point.

## 0. Gate triage

### Round 1 (all actions landed in Rev 2)

| # | Finding | Reviewer | Bucket | Action |
|---|---|---|---|---|
| 1 | CLI/TUI numbered answers not resolved | PM, Architect, Designer, CTO | IN SCOPE | CLI `ccPrompt` resolves 1-based index |
| 2 | Chat never sees choice notice (`replyFanout` dead; chat drops no-direction entries) | Architect, CTO, Security | IN SCOPE | chat loop renders our notice entry |
| 3 | Telegram hides option descriptions | Designer, CTO | IN SCOPE | keyboard message body carries options + hint |
| 4 | Web page Stop aborts turn | Architect, CTO | CONSTRAINT CORRECTION | operator clarified (requirements amendment 6) |
| 5 | `promptOnceClaim` signature/sentinels/async | Architect, CTO | IN SCOPE | `Int -> IO Bool -> IO Text -> IO (Maybe Text)`, sync-only |
| 6 | Timeout untestable | CTO | IN SCOPE | timeout parameter |
| 7 | Unguarded `ccNotice`/prompt can fail turn | PM, Designer, CTO | IN SCOPE | sync-only guards in Loop |
| 8 | `RepoSpec` full `ChannelCaps` record | CTO | IN SCOPE | convert to `def { … }` |
| 9 | WU nested-child e2e unreachable | CTO | IN SCOPE | split DoD; Worker caps seam |
| 10 | `bg`/`cron` exclusion | PM | NEW REQUIREMENT | operator approved (amendment 7) |
| 11 | Marker write hardening | Architect, Security | IN SCOPE | locate session, no dir create, `nofollow`, close fd |
| 12 | Marker closure on opcode caps | Security | Suggestion accepted | opcode caps neutral copy |
| 13 | Fixed notice id | Architect | Accepted risk | noted |
| 14 | CLI timeout manual check | Security | Suggestion accepted | manual verification |
| 15 | Web numeric reply | Architect | Clarification / CONSTRAINT CORRECTION | see round 2 item 2 |
| 16 | Context warning chat gap | Architect | PRE-EXISTING | left pre-existing (see §6.4) |
| 17 | AskCard cancel copy | Designer | PRE-EXISTING | noted |
| 18 | Timeout visibility line | Designer | NEW REQUIREMENT | declined (baseline "as before") |
| 19 | Known `Seal.Command.Model` failure | PM | PRE-EXISTING | documented, not chased |

### Round 2

Five reviewers: PM APPROVED, Designer APPROVED, Architect NEEDS_REVISION,
Security NEEDS_REVISION, CTO NEEDS_REVISION. All blockers IN SCOPE (plus one
clarification), fixed below.

| # | Finding | Reviewer | Bucket | Action |
|---|---|---|---|---|
| 1 | Existing `llama3.2` gateway tests truncate every turn (8192 − 65536 < 0) and would block 120 s on the new prompt | CTO | IN SCOPE | §8 WU-4: test fixtures that run real turns pre-seed the marker (`claimContextTruncationPrompt`) via shared helpers; list files; new prompt tests explicitly clear/avoid the marker |
| 2 | Web composer `"2"` resolves to `Compaction` (existing `deliverNextAnswerResolvedId`), contradicting design's "any web `2` → Truncate" claim | Architect, CTO | IN SCOPE (requirements clarification 8) | §3/§8: document + pin both web paths: composer numeric → option label; AskCard free-text `"2"` → Truncate |
| 3 | §5 hook sketch double-`Maybe` / `App` vs `IO` mismatch; missing imports | Architect, CTO | IN SCOPE | §5: corrected snippet (`catchSyncIO` in IO, no extra `Just`); imports listed |
| 4 | Web timeout cleanup must broadcast `ask_resolved` unconditionally; `AskReply` reaps before handler so `cancelAsk` returns `False` | PM, Architect, Designer, Security, CTO | IN SCOPE | §6.5: record `AskId` before `announceAsk`, reset per call; on exception `cancelAsk` (ignore result) + unconditional `broadcastAskResolved`; test exact ordering |
| 5 | Telegram keyboard body must keep the reply hint | Architect, Designer, CTO | IN SCOPE | §6.4: use `formatAsk question opts` (descriptions + hint), not `formatQuestionBody` |
| 6 | Prompt hook runs before loop's abort check; a pre-aborted turn would claim marker and wait 2 min | Architect, Security, CTO | IN SCOPE | §5: check `isAborted` before claiming/showing; aborted turn leaves marker unclaimed |
| 7 | `claimContextTruncationPrompt` "any error → False" swallows `SomeAsyncException` | Security | IN SCOPE | §6.1: sync-only failure handling; rethrow async; test injected async in `promptOnceClaim` |
| 8 | Marker path hardening: use `locateSession`/`isUnderRoot`, do not create dir | Security | Suggestion accepted | §6.1: `locateSession` must be `Located`; no `createDirectoryIfMissing` |
| 9 | Chat notice matching broad shape would deliver any future internal notice; also host-key adoption | PM, Security, CTO | IN SCOPE | §6.4: match only id prefix `context-truncation-choice-`; leave context-warning/host-key chat gaps pre-existing and noted |
| 10 | CLI numeric resolution has no testable seam | CTO | IN SCOPE | §6.6: extract/export pure `cliPromptReply :: [QuestionOption] -> Maybe String -> Text`; use in `Cli.hs`; test in `CliSpec` |
| 11 | `resolveOptionIndex` uses partial `!!` | Architect | Suggestion accepted | rewrite with safe index/drop |
| 12 | `ccNotice` ordering: broker throw could skip `ccShowHuman` | Security | Suggestion accepted | guard each emission with sync-only catch |
| 13 | New web session must be persisted before prompt (`session.json` precondition) | PM | Suggestion accepted | §8 WU-4 e2e asserts brand-new session prompts (TurnEngine saves meta before body) |
| 14 | Chat `handleBgServerEvent` response-only guard | Architect | Suggestion accepted | left response-only (bg never prompts); noted |
| 15 | Existing ask behavior: concurrent open asks all render; no replacement | PM | Suggestion accepted | no change; note in risks |
| 16 | `done` stale chat ask keyboard after timeout | Designer | PRE-EXISTING | noted |
| 17 | Composer vs AskCard numeric behavior | Architect, CTO | IN SCOPE | pinned by requirements amendment 8 + tests |

### Round 3

PM APPROVED, Designer APPROVED, Security APPROVED, Architect NEEDS_REVISION,
CTO NEEDS_REVISION — both on the same WU-4 list gaps.

| # | Finding | Reviewer | Bucket | Action |
|---|---|---|---|---|
| 1 | WU-4 missed `SendSpec.seedSessionWithZoe` and the direct `saveSessionMeta` sites (`:2272`, `:2307`) | Architect, CTO | IN SCOPE | §8 WU-4 names them; seed marker after save via shared helper |
| 2 | WU-4 missed `ApiSendSpec` raw `POST /api/tabs/new` e2e (`:303-326`) plus its manual `saveSessionMeta` sites | Architect, CTO | IN SCOPE | §8 WU-4 names them |
| 3 | WU-4 missed `frontend/e2e/42-context-warning.spec.ts` (`llama3-e2e`, real turn on known window) | Architect | IN SCOPE | §8 WU-4 pre-seeds `<gw.home>/state/sessions/<id>/context-truncation-prompted` after session creation |
| 4 | Marker path helper vs located dir divergence | Architect, Security, CTO | Suggestion accepted | §6.1: shared `contextTruncationPromptedMarkerIn dir`; claim uses located dir; test/fixture helper uses sessionDir |
| 5 | One sync-only catch helper | Architect, Designer | Suggestion accepted | §5: one shared leaf helper (`Seal.Util` or existing module) imported by Loop/TurnEngine |
| 6 | Parser labels could drift from options | Architect | Suggestion accepted | §3: derive labels from shared option constants or match `truncationPromptOptions` |
| 7 | Chat `handleEntry` notice branch shape | Architect, Security | Suggestion accepted | §6.4: sibling of `when (direction == "response")`; bg guard stays |
| 8 | `ccNotice` vs `ccShowHuman` doc | Architect | Suggestion accepted | §4: comment in `Caps.hs` explains web SHOW_HUMAN stays unchanged |
| 9 | Share 2-minute literal | Architect | Suggestion accepted | §6.3: one exported constant (can reuse `Send.hs` host-key value) |
| 10 | Fixture seed visibility | Architect | Suggestion accepted | WU-4 asserts the marker file exists after claiming (idempotent re-seed safe) |
| 11 | Pin opcode/loop caps split | Security | Suggestion accepted | WU-3 adds an assertion-level test that `isaReg` gets neutral caps while `SHOW_HUMAN`/`ASK_HUMAN` still receive `ccPrompt` |
| 12 | Same-OS-user could pre-create marker | Security | Accepted risk | §9 one line |
| 13 | `reportSessionAsks` double frame on timeout | CTO | Suggestion accepted | §6.5 folds cleanup + report into one structure |
| 14 | `resolveOptionIndex` edge cases | CTO | Suggestion accepted | §8 WU-3 pins `"01"`, `"00"`, huge digits, out-of-range |
| 15 | CLI interrupt during prompt | CTO | Clarification | §9: Ctrl+C/abort during prompt ends the turn as stopped; marker already claimed so no re-ask; manual check |
| 16 | Telegram `handleAsk` change affects all optioned asks | PM, CTO | Suggestion accepted | §9/§10: call out in PR User impact; test non-truncation optioned ask exact body |
| 17 | Choice notice lost on reload | PM | Accepted (baseline) | §9 |

## 1. Shape of the feature

When the loop decides a request needs truncation (`Loop.hs:411`), it:

1. logs the existing WARN line (unchanged);
2. if the turn is not already aborted, asks the channel for a
   once-per-session prompt (`ccPromptOnce`);
3. if the person answered Compaction or Handoff, emits one fixed notice line
   (`ccNotice`);
4. builds the truncated request exactly as today.

Nothing about which messages are dropped, the model's `InTruncationNotice`, or
the on-disk transcript changes. The prompt never enters the model's
conversation or `entries.jsonl`.

```
needsTruncation
   │  logContextTruncation(...)                     (already landed)
   │  isAborted? ── yes → skip prompt (marker unclaimed)
   │  ccPromptOnce truncationPrompt                 (new capability)
   │     └─ TurnEngine wiring: claim marker file → timeout 2min → ccPrompt
   │  ccNotice (choice line) when Compaction/Handoff, guarded
   ▼
truncateMessages ... → CompletionRequest            (unchanged)
```

## 2. Operator decisions (frozen)

- Interactive ask through the existing `ASK_HUMAN` / `ccPrompt` machinery:
  web AskCard with buttons, chat numbered list/keyboard, CLI numbered prompt.
- Once per session, **persisted** (survives reload/restart); the mark is
  written **before** the question is shown.
- Three options: Truncate (wired, lossy and framed as such), Compaction (not
  available yet), Handoff (manual instructions only — no automatic handoff).
- No change to the model's view or the transcript.
- Unanswered prompt waits 2 minutes, then the turn continues with truncation.
- **Cancel the question** (AskCard control) continues with truncation; page
  **Stop this turn** stops the turn as today.
- `bg` and `cron` sessions are not prompted; a top-level handoff session is
  prompted if a person later messages it through the gateway.
- Numbered replies: web composer, chat and CLI resolve a 1-based number to the
  offered option (existing behavior); AskCard free-text `"2"` is Truncate.

## 3. Pure prompt text and choice parsing

In **`src/Seal/Agent/ContextTruncation.hs`** (already pure, already owns the
context-warning text; no new module):

```haskell
data TruncationChoice = TruncationTruncate | TruncationCompaction | TruncationHandoff
  deriving stock (Eq, Show)

truncationPromptQuestion :: Text
truncationPromptOptions  :: [QuestionOption]
parseTruncationChoice    :: Text -> TruncationChoice
truncationChoiceNotice   :: TruncationChoice -> Maybe Text
```

Exact question:

```
This conversation is too large for the model's context window, so older
messages had to be dropped for this request. What would you like to do?
```

Exact options (labels unique, ≤ 64 bytes; descriptions ≤ 200 chars):

| label | description |
|---|---|
| `Truncate` | `Continue with older messages dropped (this may lose context)` |
| `Compaction` | `Summarise older messages (not available yet)` |
| `Handoff` | `Do a manual handoff: ask Seal to write a handoff, then start a new session` |

- `parseTruncationChoice` is derived from the option labels (single source of
  truth; e.g. `qoLabel` of option 1/2 or shared label constants, not duplicated
  literals), case-folded and stripped: Compaction label →
  `TruncationCompaction`, Handoff label → `TruncationHandoff`, **anything else**
  (Truncate, numbers, free text, cancel/timeout sentinels) →
  `TruncationTruncate`.
- Surface resolution:
  - chat resolves numeric answers to the option label (`resolveAnswer` /
    `deliverNextAnswerResolved*`);
  - CLI foreground `ccPrompt` resolves via exported pure
    `cliPromptReply :: [QuestionOption] -> Maybe String -> Text` (uses
    `resolveOptionIndex`; `Nothing`/blank stay `""`);
  - web composer (`POST /send` → `deliverNextAnswerResolvedId` →
    `resolveOptionIndex`) resolves `"2"` to `"Compaction"` (existing ask
    behavior; pinned by an existing test and kept);
  - the AskCard's free-text "Other" field (`POST /questions/:qid/answer`) does
    not resolve numbers, so `"2"` there becomes Truncate (requirements
    clarification 8).
- `truncationChoiceNotice`:
  - Truncate → `Nothing`
  - Compaction → `Just "Compaction is not available yet; continuing with the shortened context."`
  - Handoff → `Just "Handoff is manual: ask Seal to write a handoff document (and push it), then start a new session and give it the handoff. Continuing with the shortened context."`
- All text is fixed — no model/path/token interpolation.

`QuestionOption` comes from `Seal.Handles.AskReply` (no cycle: `AskReply` is a
leaf importing only `Core.Types`).

## 4. Capabilities on `ChannelCaps`

`src/Seal/Channel/Caps.hs` gains two fields (defaulted in `Default`, so
`def { … }` constructions stay valid and silent):

```haskell
ccPromptOnce :: AskPrompt -> IO (Maybe Text)
-- ^ Prompt the person at most once per session. 'Nothing' when already asked,
-- when the prompt timed out / no human is present, or when prompting is not
-- wired (children, tests with 'def'). Cancel/timeout sentinels returned by a
-- channel still parse to Truncate and emit no notice.

ccNotice :: Text -> IO ()
-- ^ Show a line to the person that is not a model reply and is not stored in
-- the transcript.
```

Defaults: `ccPromptOnce = \_ -> pure Nothing`, `ccNotice = \_ -> pure ()`.

`ccNotice` is deliberately separate from `ccShowHuman`: web leaves
`ccShowHuman` a no-op for the existing `SHOW_HUMAN` rendering path, so merging
them would change that path; a comment in `Caps.hs` records this.

`wrapCapsForAskStatus` in `Seal.Gateway.Broadcast` only changes `ccPrompt`, so
the new fields pass through unchanged; its field-list comment is updated. The
wiring that fills them lives in `TurnEngine` (§6), not in individual channels.
`test/Seal/Command/RepoSpec.hs`'s full `ChannelCaps` construction becomes
`def { … }`.

## 5. The loop hook

In **`src/Seal/Agent/Loop.hs`**, import `Data.Foldable (for_)`,
`Control.Exception (SomeAsyncException, fromException)` (plus existing
`catch`/`throwIO`), and the new `ContextTruncation` exports. Inside the existing
`when needsTruncation` block after `logContextTruncation`:

```haskell
liftIO $ when needsTruncation $ do
  logContextTruncation ...
  aborted <- isAborted (aeAbortFlag env)
  when (not aborted) $ do
    let prompt = AskPrompt truncationPromptQuestion truncationPromptOptions AkAskHuman
    mAnswer <- catchSyncIO (ccPromptOnce (aeCaps env) prompt) Nothing
    for_ mAnswer $ \ans ->
      for_ (truncationChoiceNotice (parseTruncationChoice ans)) $ \line ->
        catchSyncIO (ccNotice (aeCaps env) line) ()
```

with one shared leaf helper (rethrow `SomeAsyncException`; placed in a leaf
module such as `Seal.Logging.Exceptions` or a small `Seal.Util` export and
reused by `Loop` and `TurnEngine`, not duplicated):

```haskell
catchSyncIO :: IO a -> a -> IO a
catchSyncIO act fallback = act `catch` \e ->
  case fromException e :: Maybe SomeAsyncException of
    Just _  -> throwIO e
    Nothing -> pure fallback
```

- Aborted check before claiming: a Stop already set when the loop reaches
  truncation skips both the claim and the prompt, so a stopped turn does not
  consume the marker or stall 2 minutes. (A Stop pressed after the prompt
  starts cancels the ask and then the existing `stoppedAlready` check at
  `Loop.hs:504` ends the turn, preserving Stop's semantics.)
- Runs before `CompletionRequest` is built, so truncation continues with the
  same `sendMsgs` regardless of the answer.
- Default caps (`def`) give `ccPromptOnce = Nothing` and `ccNotice = no-op`.
- The answer is never recorded in the transcript or added to `msgs`.
- `logContextTruncation` stays and always fires on truncation.
- A failing prompt or notice display can never fail the turn (synchronous
  failures swallowed; async exceptions propagate).

## 6. Wiring: persistence, timeout, notice, exclusions

All in **`src/Seal/Core/TurnEngine.hs`** (`runTurnBody`), where `paths`, `sid`,
`meta'`, `tdBroker`, `tdReplies`, and `askAwareCaps` are already in scope.
Import `ChannelCaps (..)` and `AskPrompt (..)` there, plus
`System.Timeout (timeout)`, `Data.List (isPrefixOf)` if needed, and
`Control.Exception` sync helpers.

### 6.1 Durable once-per-session claim

Marker file beside `archived`/`mark`, not a `SessionMeta` field (the store and
`Seal.Session.Mark` already document why: `session.json` has many whole-record
writers that could clobber a field; a marker only this path creates has no such
race and avoids SessionMeta constructor churn):

- `Seal.Config.Paths` exports one path formula:
  `contextTruncationPromptedMarkerIn :: FilePath -> FilePath` (`<dir> </>
  "context-truncation-prompted"`) and the top-level convenience
  `sessionContextTruncationPromptedPath paths sid =
  contextTruncationPromptedMarkerIn (sessionDir paths sid)`. Tests/fixtures
  use the latter; the claim uses the located dir + the former, so the marker
  name has a single source of truth.
- `Seal.Session.Store`: `claimContextTruncationPrompt :: SealPaths -> SessionId
  -> IO Bool`:
  - resolve the session via `locateSession paths sid`; require `Located dir`
    (under the sessions root, existing session — no phantom dirs) and
    `session.json` present; otherwise `False`;
  - do **not** create the directory;
  - open `contextTruncationPromptedMarkerIn dir` with
    `openFd marker WriteOnly defaultFileFlags { exclusive = True, creat = Just
    0o600, nofollow = True }` and `bracket`/`closeFd`;
  - `True` only for the caller that created it; synchronous `IOException` →
    `False`; `SomeAsyncException` is rethrown (sync-only catch, same rule as
    `AccessCheck.trySync`).

The claim is made **before** `ccPrompt` (frozen decision). Persisted, so a
reload/restart or a cancelled/timed-out prompt never re-asks. The marker is
removed only with the session directory.

### 6.2 Exclusions

Prompt only when `isNothing (smParent meta')` and
`smChannel meta' \`notElem\` ["bg", "cron"]`.

- Nested children have `smParent = Just …` and build their own `AgentEnv` in
  the worker from `def { ccSend, ccStreaming, ccPrompt }`; both new caps stay
  the defaults there.
- `/bg` and cron sessions have no person watching (operator-approved).
- Top-level handoff sessions run their autonomous turn in the worker (default
  caps → no prompt); if a person later messages one through the gateway, it is
  a normal top-level session and may prompt.
- All interactive channels (web, CLI, Signal/Telegram sessions) qualify.
- Non-qualifying sessions get the untouched `askAwareCaps` (both new caps
  defaulted), so wiring is one `if qualifies then wiredCaps else askAwareCaps`.

### 6.3 Prompt with timeout

```haskell
truncationPromptTimeoutUs :: Int
truncationPromptTimeoutUs = 120 * 1000000

promptOnceClaim :: Int -> IO Bool -> IO Text -> IO (Maybe Text)
```

The 2-minute value is one named constant (`truncationPromptTimeoutUs`,
exported from `TurnEngine`; `Send.hs`'s host-key confirm may reuse the same
value).

`promptOnceClaim timeoutUs claim ask` (exported from `TurnEngine`):

1. `claimed <- catchSyncIO claim False`;
2. if not claimed → `Nothing`;
3. `r <- trySync (timeout timeoutUs ask)` — only synchronous failures are
   caught; `SomeAsyncException` is rethrown (`timeout` owns its own exception
   and turns it into `Nothing`; `ThreadKilled` propagates);
4. `Right (Just reply)` → `Just reply`; `Right Nothing` (timeout) or
   `Left _` (sync failure) → `Nothing`. Cancel/timeout sentinels are returned
   as `Just` text and parse to Truncate (no notice).

Production passes `truncationPromptTimeoutUs`; tests pass a few milliseconds.

Wiring:

```haskell
let wiredCaps = askAwareCaps
      { ccPromptOnce = \prompt ->
          promptOnceClaim truncationPromptTimeoutUs
            (claimContextTruncationPrompt paths sid)
            (ccPrompt askAwareCaps prompt)
      , ccNotice = \line -> do
          catchSyncIO (contextTruncationChoiceNotice (tdBroker td) sid line) ()
          catchSyncIO (ccShowHuman askAwareCaps line) ()
      }
    opcodeCaps = askAwareCaps
      { ccPromptOnce = \_ -> pure Nothing
      , ccNotice = \_ -> pure ()
      }
```

- `isaReg` is built with `opcodeCaps` (marker-write closure not handed to
  opcodes); env gets `teCaps = wiredCaps`.
- `ccPrompt askAwareCaps` is the existing wrapped prompt, so web gets the
  idle/thinking transitions around the wait.
- `timeout` sends an async exception into `ccPrompt`; `askHumanCore` reaps its
  pending entry on exception.

### 6.4 Notice line

`ccNotice` emits the fixed sentence on the surface(s) the person is using:

1. **Web**: `contextTruncationChoiceNotice (tdBroker td) sid line` in
   `Seal.Gateway.Broadcast` — a `BeEntryRecorded` with synthetic id
   `context-truncation-choice-<sid>`, `role: assistant`, `content`, and **no
   `direction` key** (the `contextWarningNotice` shape), so it renders as a web
   notice and is never written to `entries.jsonl`. Once per session makes the
   fixed id safe for frontend dedupe-by-id.
2. **Signal / Telegram**: the same `entry` frame reaches the chat WS client;
   **`src-chat-channels/Seal/Channels/Chat/Loop.hs`** learns to render it:
   `extractNoticeText` (new pure helper, reading top-level `id`/`role`/
   `content`, not `payload.content`) recognises a no-`direction`, `role =
   "assistant"` object with a non-empty `content` and an `id` starting with
   `context-truncation-choice-`; `handleEntry` gains a notice branch **as a
   sibling of** its existing `when (direction == "response")` guard, sending
   that text with `ccSend` directly without touching streaming state. No
   `replyFanout` reliance (it has no production subscribers). The bg event
   handler stays response-only (bg sessions never prompt).
   - The match is deliberately narrow to our id prefix: it does **not** start
     delivering the pre-existing 80% context-warning or host-key adoption
     notices to chat (recorded as pre-existing gaps in §9).
3. **CLI**: `ccShowHuman askAwareCaps line` prints it (each emission guarded
   independently).

**Telegram option descriptions**: `handleAsk` currently passes only `question`
to `ccSendWithOptions`, so the Telegram keyboard hides every description.
Change it to pass `formatAsk question opts` as the message body while keeping
the inline keyboard — descriptions, the lossy "(may lose context)" /
"(not available yet)" framing, **and** the baseline's "Reply with a number or
type your own answer." hint all stay visible on Telegram.

### 6.5 Web ask cleanup on timeout

`webTurnCaps.ccPrompt` (`Seal.Gateway.Send`) wraps `askHuman*` with `finally
reportNeedsYou`, but a prompt abandoned by an async exception (our 2-minute
timeout) leaves the web AskCard open because no `ask_resolved` frame is
broadcast. Also `askHumanCore`'s `wait \`onException\` reap` deletes the pending
entry **before** the exception reaches this handler, so `cancelAsk` returns
`False`.

Change `ccPrompt` to:

- `newIORef Nothing` at the start of each call (no stale id), and in `notify`
  record the `AskId` **before** calling `announceAsk`;
- fold the abandoned-ask cleanup and the needs-you report into one
  `finally`/exception structure (one `reportNeedsYou` frame, not two);
- on exception: `for_ mAskId $ \qid -> do void (cancelAsk store qid);
  broadcastAskResolved mBroker sid qid "cancelled"` — broadcast
  **unconditionally** on a recorded id, not gated on `cancelAsk`;
- rethrow (do not swallow).

A normal answer still broadcasts resolved through the existing POST handlers.
A rare race where an answer is accepted just before the timeout exception
unwinds may broadcast an extra "cancelled"; the id is already gone client-side,
so it is harmless — noted in §9.

### 6.6 CLI numeric resolution

- Export `resolveOptionIndex` from `Seal.Handles.AskReply`; rewrite it without
  `!!` (safe index via `drop`/pattern match).
- Add an exported pure helper in `src/Seal/Channel/Cli.hs`:

  ```haskell
  cliPromptReply :: [QuestionOption] -> Maybe String -> Text
  cliPromptReply opts mLine = resolveOptionIndex (maybe "" T.pack mLine) opts
  ```

  Use it in the foreground `ccPrompt` (`pure (cliPromptReply opts mLine)`).
  Test it in `CliSpec` for `"2"` → `"Compaction"`, `"3"` → `"Handoff"`,
  labels/blank unchanged.
- Chat numeric resolution already exists (`resolveAnswer` in the chat Loop);
  gateway answer paths use `resolveOptionIndex` inside `deliverNextAnswer*`.
- `parseTruncationChoice` itself stays label-only (`"2"` → Truncate) so the
  AskCard "Other" free-text path keeps the frozen default.

## 7. Files touched

- `src/Seal/Agent/ContextTruncation.hs` — choice type, prompt text, options,
  parser, notice sentences.
- `src/Seal/Channel/Caps.hs` — `ccPromptOnce`, `ccNotice` + defaults.
- `src/Seal/Logging/Exceptions.hs` — export one shared sync-only
  `catchSyncIO`/`trySync` helper (reused by Loop/TurnEngine; no new module).
- `src/Seal/Agent/Loop.hs` — the `needsTruncation` hook with abort check and
  sync-only guards.
- `src/Seal/Core/TurnEngine.hs` — wiring, exclusions, `promptOnceClaim`,
  `truncationPromptTimeoutUs`, notice callback, opcode/loop caps split.
- `src/Seal/Config/Paths.hs` — marker path helper.
- `src/Seal/Session/Store.hs` — `claimContextTruncationPrompt`.
- `src/Seal/Gateway/Broadcast.hs` — `contextTruncationChoiceNotice`; comment
  update in `wrapCapsForAskStatus`.
- `src/Seal/Gateway/Send.hs` — web `ccPrompt` abandoned-ask cleanup.
- `src/Seal/Handles/AskReply.hs` — export `resolveOptionIndex` (safe index).
- `src/Seal/Channel/Cli.hs` — `cliPromptReply` helper + foreground use.
- `src-chat-channels/Seal/Channels/Chat/Loop.hs` — narrow notice entry
  rendering; `handleAsk` sends `formatAsk` body with keyboard.
- Tests: `test/Seal/Agent/ContextTruncationSpec.hs`,
  `test/Seal/Agent/LoopSpec.hs`, `test/Seal/Session/StoreSpec.hs`,
  `test/Seal/Gateway/SendSpec.hs`, `test/Seal/Gateway/BroadcastSpec.hs` (or
  existing send/context-warning harness),
  `test/Seal/Handles/AskReplySpec.hs`, `test/Seal/Channel/CliSpec.hs`,
  `test/Seal/Command/RepoSpec.hs`,
  `test/Seal/Channels/Chat/LoopSpec.hs`,
  `test/Seal/Agent/Runtime/Delegation/WorkerSpec.hs` (default-caps seam test).
- Existing-turn fixtures (seed marker via `claimContextTruncationPrompt`):
  `test/Seal/Gateway/SendSpec.hs` (`seedSessionChannel`,
  `seedSessionWithZoe`, direct front-matter `saveSessionMeta` sites),
  `test/Seal/TestHelpers/ApiTestHarness.hs` (`callApiNewTab`),
  `test/Seal/Gateway/ApiSendSpec.hs` (raw `tabs/new` e2e + manual
  `saveSessionMeta` sites),
  `test/Seal/Gateway/ApiIntegrationSpec.hs` and
  `test/Seal/Gateway/AgentIntegrationSpec.hs` (via `callApiNewTab`),
  `test/Seal/Gateway/AttachmentsSpec.hs` (via `callApiNewTab`),
  `frontend/e2e/42-context-warning.spec.ts` (marker seeded after session
  creation).
  New prompt e2e tests deliberately do NOT pre-seed (or remove the marker).

No `.cabal`/`test/Main.hs` changes — no new modules. No frontend changes: the
existing AskCard already renders options/descriptions; the existing notice
frame renders the line.

## 8. Work units (TDD, failing test first)

### WU-1 — Pure prompt surface
**Files**: `ContextTruncation.hs`, `ContextTruncationSpec.hs`.
**DoD**
- Exact question text asserted by `shouldBe`.
- Three options with exact labels/descriptions; pass `validateOptions`.
- `parseTruncationChoice`: Compaction/Handoff case-insensitive + whitespace;
  Truncate/`""`/`"2"`/free text/cancel sentinels (`sentinelTimedOut`,
  `sentinelCancelled`, `"(cancelled — no answer given)"`,
  `"(timed out — no answer given)"`) → Truncate.
- `truncationChoiceNotice`: `Nothing` for Truncate; exact sentences for
  Compaction and Handoff.

### WU-2 — Loop capability hook + guards + abort check
**Files**: `Caps.hs`, `Loop.hs`, `LoopSpec.hs`, `RepoSpec.hs`.
**DoD**
- A truncated turn with a fake `ccPromptOnce` returning `Just "Compaction"`
  calls it once with the prompt (question + 3 options, `AkAskHuman`), emits the
  Compaction notice via `ccNotice`, still sends the truncated request with
  `InTruncationNotice`, and still logs the WARN line.
- Same with `Just "Handoff"` → Handoff notice; `Just "Truncate"`/other/cancel
  sentinel → no notice; `Nothing` (already asked/timeout) → no notice and turn
  completes.
- A throwing `ccPromptOnce` or throwing `ccNotice` (synchronous) still lets the
  turn complete and send the truncated request; async exceptions are rethrown
  (unit test the sync guard).
- An already-aborted turn does NOT call `ccPromptOnce` (no claim, no prompt).
- Default caps (`def`) call no prompt and leave behaviour identical (existing
  truncation tests stay green).
- The prompt/answer/notice never appear in the request `crMessages` or the
  recorded transcript.
- `RepoSpec` builds `ChannelCaps` via `def { … }`.

### WU-3 — Persisted claim + TurnEngine wiring + surfaces
**Files**: `Paths.hs`, `Store.hs`, `TurnEngine.hs`, `Broadcast.hs`, `Send.hs`,
`AskReply.hs`, `Cli.hs`, `src-chat-channels/.../Loop.hs`,
`StoreSpec.hs`, `SendSpec.hs`, `BroadcastSpec.hs`, `AskReplySpec.hs`,
`CliSpec.hs`, `LoopSpec.hs` (chat), `WorkerSpec.hs`.
**DoD**
- `claimContextTruncationPrompt`: first call `True` and creates marker 0600;
  second call `False`; marker survives a fresh `SealPaths`/re-open (restart);
  pre-existing marker returns `False`; missing session dir/`session.json` or
  unwritable dir returns `False` without creating a phantom dir; sync I/O
  errors → `False`, async exceptions propagate.
- `promptOnceClaim` (called directly with short timeout):
  - claim `False` → ask never runs, `Nothing`;
  - claim `True` + answer → `Just answer`;
  - claim `True` + slow ask → `Nothing` after the given timeout;
  - claim throwing synchronously → `Nothing`, ask never runs;
  - ask throwing synchronously → `Nothing`;
  - async exception (e.g. ThreadKilled) injected in claim or ask is rethrown.
- `contextTruncationChoiceNotice`: exactly one `BeEntryRecorded` with id
  `context-truncation-choice-<sid>`, `role: assistant`, content, and **no
  `direction` key**; nothing in `entries.jsonl`.
- Chat loop renders a no-`direction`, `role: assistant`, non-empty content
  entry whose id starts `context-truncation-choice-` as a `ccSend` line; a
  `direction: "response"` entry still follows normal reply; a
  `context-warning-` / adoption-shaped notice is **not** rendered (narrow
  match). `handleAsk` body for an optioned ask is `formatAsk` output (labels +
  descriptions + reply hint) while `ccSendWithOptions` still receives options.
- CLI: `cliPromptReply` maps `"2"`→`"Compaction"`, `"3"`→`"Handoff"`, labels
  and blank unchanged; `resolveOptionIndex` handles `"01"`, `"00"`, huge
  digits and out-of-range without partial functions (AskReplySpec/CliSpec).
- Web paths pinned: composer numeric `2` resolves to option label
  (`deliverNextAnswerResolvedId` test; existing SendSpec #1717 kept); AskCard
  `handleAnswerTextDelivery` with `"2"` does not resolve (Truncate).
- TurnEngine notice wiring: broker notice + CLI `ccShowHuman` receive the line
  when Compaction/Handoff is chosen (mirroring `ctxWarnHarness`).
- `webTurnCaps.ccPrompt` abandoned by an async exception (including the case
  where the pending entry was already reaped, so `cancelAsk` returns `False`)
  broadcasts `ask_resolved` "cancelled" for the recorded ask id.
- End-to-end through `handleSend`/`runSessionTurn` with a known-window model:
  - **brand-new session** (no marker; `session.json` persisted by
    `runSessionTurn` before body) first truncated turn asks (pending question
    visible; answer it), completes with the reply;
  - a second truncated turn in the same session asks nothing;
  - after "restart" (fresh `SendDeps`/store) still nothing;
  - a `bg` and a `cron` session do not ask;
  - nested child exclusion is pinned by the Worker caps seam (its
    `capturingCaps` derives from `def`, so both new caps are defaults) and the
    Loop `def`-caps test.
- `isAborted`/Stop path: page Stop still stops the turn (unchanged); AskCard
  cancel (sentinel) continues with truncation.
- Opcode/loop cap split pinned: `isaReg`/`buildSessionRegistry` gets neutral
  `ccPromptOnce`/`ccNotice` while `SHOW_HUMAN`/`ASK_HUMAN` still work through
  its `ccPrompt`/`ccShowHuman`, and `teCaps` gets the wired copy.

### WU-4 — Existing fixture seeding (no 120 s regressions)
**Files**: `test/Seal/Gateway/SendSpec.hs`,
`test/Seal/TestHelpers/ApiTestHarness.hs`,
`test/Seal/Gateway/ApiSendSpec.hs`,
`test/Seal/Gateway/ApiIntegrationSpec.hs`,
`test/Seal/Gateway/AgentIntegrationSpec.hs`,
`test/Seal/Gateway/AttachmentsSpec.hs`,
`frontend/e2e/42-context-warning.spec.ts`.
**DoD**
- Every existing test that runs a real turn on a known-window model
  (`llama3.2`/`llama3-e2e` truncate every turn: window 8192 <
  `defaultMaxTokens` 65536) pre-seeds the marker so the suite does not block
  120 s per test. Seed sites:
  - `SendSpec.seedSessionChannel` (`:508-514`) — covers the 100+ `seedSession`
    callers;
  - `SendSpec.seedSessionWithZoe` (`:2125-2131`) and the direct
    `saveSessionMeta` sites in the front-matter tests (`:2272`, `:2307`);
  - `ApiTestHarness.callApiNewTab` (`:964`) — covers `ApiIntegrationSpec`,
    `AgentIntegrationSpec`, `AttachmentsSpec`;
  - `ApiSendSpec`'s raw `POST /api/tabs/new` e2e (`:303-326`) and its manual
    `saveSessionMeta` sites (`:489-490`, `:547-548`, `:691-692`);
  - `frontend/e2e/42-context-warning.spec.ts` after creating the session
    (`:95-97`): create `<gw.home>/state/sessions/<id>/context-truncation-prompted`
    (node `mkdir`/`writeFile`; `gw.home` is on `OwnGateway`), so the turn-end
    warning is asserted rather than the new prompt.
  - each seed helper asserts the marker file exists after claiming (catches a
    mis-ordered fixture while tolerating an idempotent re-seed of an existing
    session, e.g. `SendSpec.hs:2834-2855`).
- The new e2e prompt tests use a fresh session not seeded by those helpers (or
  remove the marker) so they genuinely exercise the prompt; in particular a
  brand-new API session proves the prompt fires.
- Full suite timing stays in the normal range; no test waits on the 2-minute
  timeout. `make e2e`'s `42-context-warning` stays green.

## 9. Risks / accepted degradations

- A web/chat turn triggered by a wake-up or other unattended flow on an
  interactive session can show the prompt and wait up to 2 minutes before
  continuing. Bounded and required by the timeout decision.
- A prompt that starts just before a Stop can show the AskCard briefly; Stop
  cancels it and the turn ends as stopped (Stop semantics). The pre-check skips
  an already-aborted turn so it neither claims nor prompts.
- The prompt itself is not persisted; a gateway restart while it is open loses
  the question and the turn, but the marker means it is not re-asked. Matches
  the "mark before showing" decision.
- CLI timeout interrupts `getInputLine` via async exception; hspec restores the
  prompt on the next loop iteration (manual check in §10).
- Existing long sessions (already truncated before this change) have no marker
  yet, so their next truncation will ask once.
- The fixed notice id `context-truncation-choice-<sid>` assumes the marker is
  not removed independently of the session dir; if it ever were, the frontend
  dedupe would drop the second notice on a still-open page.
- A rare race where an answer is accepted just before the 2-minute timeout
  exception unwinds may broadcast an extra `ask_resolved` "cancelled"; the
  question is already gone client-side, so it is harmless.
- The choice notice line is a broker-only notice (never persisted), so a page
  reload loses it — same asymmetry as the 80% context warning and accepted by
  the baseline (it only requires it after choosing).
- The pre-existing 80% context-warning and host-key adoption notices are still
  not delivered to chat channels; this design narrows chat notice matching to
  `context-truncation-choice-` so it does not change their behaviour silently
  (PRE-EXISTING gap).
- `handleAsk`'s body change (`formatAsk`) applies to every optioned ask on a
  keyboard channel (Telegram), adding descriptions + the reply hint; call this
  out in the PR's User impact and pin the body of a non-truncation optioned
  ask in a test.
- In local (same-OS-user) execution an untrusted shell could pre-create the
  marker under the session dir to suppress the informational prompt; low
  impact (prompt is not a gate) and `O_EXCL|O_NOFOLLOW` blocks symlink tricks.
- CLI Ctrl+C/abort during the blocking prompt ends the turn as stopped; the
  marker was already claimed, so the session is not re-asked. Manual check in
  §10.
- A stale Telegram inline keyboard / Signal numbered ask stays visible after
  the 2-minute timeout; a late tap is dropped and a late `"2"` routes as a
  normal message (PRE-EXISTING ask behaviour).
- AskCard's shared cancel hint says "Seal is told it was cancelled"; for this
  prompt the agent simply continues with truncation. Shared card copy, not
  changed here (PRE-EXISTING).
- Concurrent open asks: the web page renders every open ask
  (`open.map(AskCard)`), so this prompt is additional, never a replacement.
- No secrets enter the prompt/notice: all text is fixed; the only dynamic value
  in a notice id is the validated session id.
- Known pre-existing host-dependent `Seal.Command.Model` spec failure (handoff
  2026-12-22) is not chased here.

## 10. Verification

- TDD per unit; `cabal build all` (`-Werror`), targeted specs, `hlint src/
  test/` → No hints, full `make check` (known pre-existing `Seal.Command.Model`
  host-dependent failure remains, not ours; report it in PR verification).
- Manual: run `make serve`, use a known-window model with a long session, see
  the AskCard with three options, pick each of Truncate/Compaction/Handoff,
  verify reply + one line for the latter two on web, Signal/Telegram (including
  descriptions + hint on Telegram) and CLI (typing `1`/`2`/`3`); verify second
  long turn doesn't ask; restart gateway and verify no re-ask; check Stop stops
  while AskCard Cancel continues; check CLI timeout restores the prompt.

## 11. Rollback

Pure additive: revert the commit(s) and the prompt disappears; the marker file
(if created) is inert. No stored data format changes; no transcript changes.
