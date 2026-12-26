# No silent context truncation — Design (Rev 3)

**Requirements**: `docs/superpowers/requirements/2026-12-23-no-silent-context-truncation-requirements.md`
(approved 2026-12-23).
**Branch**: `fix/context-truncation-logging`
**Scope**: replace the once-per-session truncation prompt with a per-request
approval gate; record every truncation outcome durably in the session; fail
unattended sessions that would truncate.

## 0. Design-gate triage (round 1)

All five reviewers returned NEEDS_REVISION. Every blocker was IN SCOPE (design
defect) and is fixed in this revision:

| # | Finding | Fix |
|---|---|---|
| 1 | Child refusal not carried to parent (`Worker` catch leaves `cwoSummary` empty) | §6/§9: on `CauseTruncationUnattended`, write the fixed refusal headline into `summaryRef` before returning `CerError`; WorkerSpec asserts parent completion carries the line |
| 2 | Approved notice recorded before request is actually sent (Stop/image failure) | §4: record approved outcome only after abort re-check and image load, immediately before dispatch; stopped/failed-before-send takes the stop/failure path with no approved line |
| 3 | Cleanup can re-fan an old reply; guard ordering | §4: set `aeStopFanoutDone = True` before any throwing IO on Declined and before `throwIO` on Unattended |
| 4 | `recordSessionNoticeEntry` shouldn't read/replay full conversation | §5.1: `IndexedTranscriptWrite [] entry` with `erConvLen = 0` |
| 5 | Removed symbols/tests not listed | §8/§9: StoreSpec, CliSpec, WorkerSpec, BroadcastSpec, SendSpec, Transcript/ApiTranscript specs, Broadcast comment |
| 6 | Chat notice matching must accept new `payload.sessionNotice` shape; delete old prefix | §5.1/§8: new branch reads parsed `payload.sessionNotice` regardless of direction/top level; old `context-truncation-choice-` arm removed |
| 7 | Watched/`/bg` chat outcomes missed | §5.1: `handleBgServerEvent` renders durable notice/failure entries and suppresses "no reply"; `sendWatchNotification` prefers the latest session notice/failure over an old assistant reply |
| 8 | Free-text prompt could silently decline | §2: explicit question wording ("Reply Approve to allow; any other answer declines") + Approve description includes "applies to this request only; you will be asked again next time"; only exact Approve approves |
| 9 | Unanswered prompt blocks forever; no declined record | §3/§5: wrap prompt in `timeout truncationPromptTimeoutUs` → timeout maps to `TruncationDeclined` (never Approved); records declined line; Stop/cancel also decline |
| 10 | Loop control flow not implementable as sketched; aborted falls through | §4: explicit early-exit branches before `CompletionRequest` construction; aborted check is a real exit |
| 11 | Unattended record relied on best-effort failure reporting | §4/§5: record the fixed unattended line through the same fsync'd durable helper before throwing; record errors are never swallowed |
| 12 | Approval and record independently overridable; raw `Text` sink | §3: `ccRecordTruncationOutcome :: TruncationDecision -> IO ()` (closed ADT, no raw text), default fails closed; §5 wires both together in one helper; defaults: approval `Unattended`, record throws |
| 13 | Opcode registry path not structurally neutralised | §5: `callDispatcher` wraps its caps with `opcodeCaps` too; test pins opcode caps |
| 14 | Fixture migration incomplete/impossible | §8: explicit test model `test-model` (unknown window) for turn fixtures; context-warning tests use `glm-5.2:cloud` with large reported usage; e2e model/usage updated; all affected helpers/specs listed |
| 15 | Frontend `rows.ts` contract wrong (`from` doesn't exist on `Message`) | §5.1: exact `processEntry` Message shape: `agentName: 'Seal'`, `kind: 'note'`, `blocks: [{id,text}]` |
| 16 | CLI double prefix "turn failed: Turn failed — …" | §6: turn-failure `renderForUser` is returned as-is; CLI keeps its existing `turn failed: ` prefix only for the error detail (update assertion to the single prefix or drop duplicate wording in headline) |

### Round 2 (design fixes)

| # | Finding | Fix |
|---|---|---|
| 1 | Notice writer in `TurnEngine` would create Worker↔TurnEngine import cycle | §5.1/§9: `recordSessionNoticeEntry` and `opcodeCaps` move to leaf modules both import (`Seal.Handles.Transcript`, `Seal.Channel.Caps`); writer takes `TruncationDecision`, maps to fixed text in `ContextTruncation` (`truncationOutcomeNotice`) |
| 2 | Watched-session selection could suppress new reply or show stale notice | §5.1: define turn scope — entries after the last user-request entry; send notices from that turn plus its reply; ignored older notices; cases tested |
| 3 | `/bg` duplicate failure lines | §5.1: one failure line per turn; durable notice wins and marks failed+delivered; failure entry preferred over `turn-error` activity fallback |
| 4 | Child approval wiring would prompt/fail as declined | §5/§6: explicit policy — Worker sets `ccTruncationApproval = \_ -> pure TruncationUnattended` and wires only the typed recorder to `childTHandle`; WorkerSpec pins Unattended |
| 5 | Approved notice still before some pre-dispatch IO / final abort check | §4: hoist final abort check after all pre-dispatch IO (`loadImages`, `appendDebugRequest`, `ccResponseStart`); record Approved only after it passes; keep guarded stop path for all requests |
| 6 | Raw-text exported writer reopens ADT hole | §5.1: exported writer takes `TruncationDecision`, never raw `Text` |
| 7 | Child registry gets wired caps | §5/§6: apply `opcodeCaps` (moved to `Caps`) in `buildChildRegistryAdapter`/Worker too, before `dwdChildRegistry` |
| 8 | Context-warning fixture must set session meta model and MeasuredProvider usage | §8: `ctxWarnHarness` writes session meta model `glm-5.2:cloud` and `MeasuredProvider n` reports `Usage n 0`; threshold-100 stays below 100% |
| 9 | `stoppedAlready` guard must also cover nontruncating path | §4: hoist abort check before dispatch for both paths, after image load |

## 1. Shape

When the loop decides a request would drop older messages:

```
needsTruncation
  │  logContextTruncation(...)                     (unchanged)
  │  isAborted? ── yes → end turn, no prompt, no request, no record
  │
  │  ccTruncationApproval (AskPrompt Approve/Decline)   (timeout → Declined)
  │     ├─ Approved    → build request; check abort + image load;
  │     │                 record approved outcome; send request; continue
  │     ├─ Declined    → record declined outcome; suppress reply fan-out;
  │     │                 end turn without a request
  │     └─ Unattended  → record unattended outcome; suppress reply fan-out;
  │                       throw ProviderFailed CauseTruncationUnattended
  │                       (turn fails visibly; sub-agent reports refusal)
  ▼
truncateMessages ... → CompletionRequest            (unchanged)
```

No once-per-session marker. Every request that would truncate asks again.
The prompt is wrapped in the existing `truncationPromptTimeoutUs` (120 s);
a timeout maps to `TruncationDeclined` and records the declined line — it
never proceeds with truncation. (The duration is not prescribed by the
requirements; the outcome rule is fixed.) The existing Stop path still ends
the turn.

## 2. Pure text and parsing — `Seal.Agent.ContextTruncation`

Replace the old `TruncationChoice` / `truncationChoiceNotice` API with:

```haskell
truncationPromptQuestion :: Text
truncationPromptOptions  :: [QuestionOption]   -- Approve / Decline
truncationApprovedLabel  :: Text               -- "Approve"
truncationDeclinedLabel  :: Text               -- "Decline"
isTruncationApproved     :: Text -> Bool       -- case-insensitive trimmed label

truncationApprovedNotice :: Text
-- "Older messages were dropped for the request just sent."

truncationDeclinedNotice :: Text
-- "Request not sent: dropping older messages was not approved. Start a new
--  session or hand off to continue."

truncationUnattendedNotice :: Text
-- "Request not sent: the context window is full and no person is available
--  to approve dropping older messages."
```

Only the exact `Approve` label (case-insensitive, trimmed) is approval.
`Decline`, empty, cancelled/timed-out sentinels, free text, and numbers that
did not resolve to the label are all decline. Channels resolve their own
numeric shorthand before `ccPrompt` returns (CLI `cliPromptReply`, chat/web
composer existing option resolution), so `1` maps to `Approve` there; AskCard
free text does not resolve numbers and `1` declines, matching existing ask
behaviour. The prompt wording makes this explicit.

`truncationPromptQuestion`:

```
This request is too large for the model's context window. Seal needs to drop
older messages to send it. Allow this request to be shortened? Reply Approve
to allow it; any other answer declines.
```

Options:

| label | description |
|---|---|
| `Approve` | `Continue with older messages dropped (this may lose context). Applies to this request only; you will be asked again next time.` |
| `Decline` | `Do not send this shortened request` |

Remove: `TruncationChoice`, old `truncationTruncateLabel` /
`truncationCompactionLabel` / `truncationHandoffLabel`,
`parseTruncationChoice`, `truncationChoiceNotice`.

## 3. Capabilities — `Seal.Channel.Caps`

Remove `ccPromptOnce` and `ccNotice`. Add:

```haskell
data TruncationDecision
  = TruncationApproved
  | TruncationDeclined
  | TruncationUnattended
  deriving stock (Eq, Show)

ccTruncationApproval :: AskPrompt -> IO TruncationDecision
-- default: \_ -> pure TruncationUnattended

ccRecordTruncationOutcome :: TruncationDecision -> IO ()
-- Persist the fixed outcome line as a durable, session-visible notice.
-- default: raises an IO error (fail-closed: an unwired record must not let a
-- truncation happen silently)
```

Defaults fail closed: children, `/bg`, cron, opcode caps and tests without
wiring never truncate and are not prompted. `ccRecordTruncationOutcome` takes
the closed `TruncationDecision` ADT, never raw `Text`, so model/path/secret
text cannot be injected into a trusted Seal note; `TurnEngine` maps the ADT to
the fixed `truncation*Notice` constants. Production wiring sets both fields
together in one helper so they cannot drift apart. `ccTruncationApproval`
timeout is handled in the TurnEngine wiring (`timeout
truncationPromptTimeoutUs` → `TruncationDeclined`).

## 4. Loop hook — `Seal.Agent.Loop`

In `goWithRetry`, compute `needsTruncation`/`sendMsgs` and log the WARN. If
`needsTruncation` and the turn is not already aborted, enter the gate and
branch explicitly **before** `CompletionRequest` is built:

```haskell
aborted0 <- liftIO (isAborted (aeAbortFlag env))
if aborted0
  then goStoppedOrEnd   -- no prompt, no request, no notice
  else do
    let prompt = AskPrompt truncationPromptQuestion truncationPromptOptions AkAskHuman
    decision <- liftIO (catchSyncIO (ccTruncationApproval (aeCaps env) prompt)
                                      TruncationDeclined)
    case decision of
      TruncationDeclined -> liftIO $ do
        writeIORef (aeStopFanoutDone env) True     -- guard set BEFORE throwing IO
        ccRecordTruncationOutcome (aeCaps env) TruncationDeclined
        aeOnEntry env
        -- end turn: no CompletionRequest is built or sent
      TruncationUnattended -> liftIO $ do
        writeIORef (aeStopFanoutDone env) True
        ccRecordTruncationOutcome (aeCaps env) TruncationUnattended
        aeOnEntry env
        throwIO (ProviderFailed CauseTruncationUnattended Nothing)
      TruncationApproved -> do
        -- build req0, load images, appendDebugRequest, ccResponseStart
        -- (all may fail → no approved notice), then the final abort check:
        aborted1 <- liftIO (isAborted (aeAbortFlag env))
        if aborted1
          then -- existing stopped path; no approved notice, no dispatch
          else do
            liftIO $ do
              ccRecordTruncationOutcome (aeCaps env) TruncationApproved
              aeOnEntry env
            -- dispatch the provider request with sendMsgs
```

- The `Declined` and `Unattended` branches return/throw before any
  `CompletionRequest` construction, `appendDebugRequest`, or provider call.
- `aeStopFanoutDone = True` is set **before** the record/throw so TurnEngine's
  bracket cleanup never re-fans a prior assistant reply.
- The approved outcome is recorded only after the abort re-check and image
  load succeed, immediately before dispatch. If the turn is stopped or fails
  before dispatch, no approved notice is written.
- `ccRecordTruncationOutcome` errors are **not** swallowed in production
  wiring (including the unattended branch): if the durable record cannot be
  written, the turn fails rather than truncating silently. Display failures
  (`ccShowHuman`) are caught inside the wiring.
- The approval prompt/decision is not added to `msgs` / `conversation.jsonl`.
- A second truncating request in the same session calls
  `ccTruncationApproval` again; there is no marker.
- The existing `logContextTruncation` WARN stays and fires on every truncation.
- The abort check is hoisted so it guards dispatch for both truncating and
  non-truncating requests; `stoppedAlready` stays as the final pre-race guard
  after all pre-dispatch IO. The Approved record is written only after that
  final guard passes.

## 5. Wiring — `Seal.Core.TurnEngine`

`Seal.Agent.ContextTruncation` exports `truncationOutcomeNotice ::
TruncationDecision -> Text` mapping the closed ADT to the fixed strings.
`Seal.Handles.Transcript` exports the typed durable writer:

```haskell
recordSessionNoticeEntry :: IndexedTranscriptHandle -> TruncationDecision -> IO ()
```

so both `TurnEngine` and `Worker` (which already import `Handles.Transcript`)
can write it without a cycle, and no raw text can reach a trusted note.
`Seal.Channel.Caps` owns the pure `opcodeCaps`, neutralising both
truncation fields.

`runTurnBody` wires the two truncation fields together. For a qualifying session
(`qualifiesForTruncationPrompt meta'`) it prompts via `ccPrompt askAwareCaps`
with `timeout truncationPromptTimeoutUs` (timeout → `TruncationDeclined`) and
records via `recordSessionNoticeEntry tHandle` plus `ccShowHuman` for CLI. For
non-qualifying sessions:

```haskell
loopCaps = askAwareCaps
  { ccTruncationApproval = \_ -> pure TruncationUnattended
  , ccRecordTruncationOutcome = \decision -> do
      recordSessionNoticeEntry tHandle decision
      catchSyncIO (ccShowHuman askAwareCaps (truncationOutcomeNotice decision)) ()
  }
```

so `/bg`/cron record the exact unattended line durably (CLI prints it if
present), then Loop throws the failure.

`opcodeCaps` sets `ccTruncationApproval = \_ -> pure TruncationUnattended` and
`ccRecordTruncationOutcome = \_ -> pure ()` (neutral, no IO). It is applied to
`isaReg`, **inside `callDispatcher`**, and in `buildChildRegistryAdapter` /
Worker before passing caps to `dwdChildRegistry`, so no caller can hand wired
caps to an opcode registry (session or child). Worker's `capturingCaps` keeps
the typed recorder for the child loop (`recordSessionNoticeEntry childTHandle`)
but the child registry gets `opcodeCaps capturingCaps`, and child approval is
explicitly `\_ -> pure TruncationUnattended` (never prompts, never declines as
if a person answered).

Remove `promptOnceClaim`, its export, the `claimContextTruncationPrompt` call,
and the once-per-session marker:
- `Seal.Config.Paths`: `contextTruncationPromptedMarkerIn`,
  `sessionContextTruncationPromptedPath`.
- `Seal.Session.Store`: `claimContextTruncationPrompt`.
- `Seal.Gateway.Broadcast`: `contextTruncationChoiceNotice` and
  `contextTruncationChoiceIdPrefix`; update `wrapCapsForAskStatus` comment
  (line 469) that still names removed fields.
- `truncationPromptTimeoutUs` stays (used here and by host-key confirmation in
  `Send.hs`), comment corrected.

`qualifiesForTruncationPrompt` keeps its meaning (top-level, not `/bg`/cron);
rename to `qualifiesForTruncationApproval`.

### 5.1 Durable session notice entry

Helper in `Seal.Handles.Transcript` (no new module, no import cycle):

```haskell
recordSessionNoticeEntry :: IndexedTranscriptHandle -> TruncationDecision -> IO ()
```

Maps the closed decision to the fixed text via `truncationOutcomeNotice` and
writes `EntryRecord` with `erKind = EKHarness`, `erHarness = Just
"session-notice"`, `erConvLen = 0` (harness delta: contributes no conversation
messages), `erMeta = {"sessionNotice": line}`, fresh harness id, via
`IndexedTranscriptWrite [] entry` (no conversation read/replay;
`itwRecordAndAck` fsyncs). The caller then calls `aeOnEntry` to broadcast new
entries.

Projection:
- `Seal.Transcript.Reconstruct.harnessPayload`: attach `sessionNotice` when
  `erMeta` carries it (presence-gated, like `failure`).
- `Seal.Gateway.Transcript.reconEntryToFrontend`: the harness filter must let
  entries with `sessionNotice` through (same gate as `failure`); the Request
  payload rewrite must pass `sessionNotice` through.
- Frontend `processEntry` (`frontend/src/core/transcript/rows.ts`), in the
  request branch before failure/command/preamble handling, for a string
  `parsed.sessionNotice` pushes exactly:

  ```ts
  {
    id: e.id + '-session-notice',
    entryId: e.id,
    agentName: 'Seal',
    agentStatus: 'idle',
    timestamp: ts,
    kind: 'note',
    blocks: [{ id: 'session-notice-' + e.id, text: sessionNotice }],
    rawJson,
  }
  ```

  `messages.ts` maps `kind: 'note'` to `from: 'seal', note: true`, which
  `render.ts` always emits at every fold level and `turns.ts` excludes from
  model replies. Add tests for reload (rendered from persisted entries), all
  fold levels, and not counted as a reply.
- Chat loop (`src-chat-channels/Seal/Channels/Chat/Loop.hs`):
  `extractNoticeText` reads `payload.sessionNotice` from a parsed payload
  regardless of `direction`/top-level shape; the old
  `context-truncation-choice-` top-level arm is deleted (so context-warning
  notices are not newly widened onto chat). `handleEntry` sends the notice as
  a plain line without touching streaming state. `handleBgServerEvent` renders
  durable notice entries for the bg session, marking it delivered+failed so
  `/bg` does not then say "produced no reply"; a failure entry or `turn-error`
  activity is a fallback only when no notice was delivered (one failure line
  per turn, never two). `sendWatchNotification` scopes to the just-finished
  turn: scan fetched entries from the last user-request entry onward and
  collect any durable session notice / failure headline in that range plus the
  turn's reply. If a notice exists, send it (and the reply too when present);
  otherwise send the reply only. Notices before the latest user request are
  ignored (no stale repeats): declined → notice only (not the old reply);
  approved → notice + new reply; later normal turn → new reply only.
- CLI: `ccShowHuman askAwareCaps line` prints it.
- Web: the broadcast entry is delivered live and read back from
  `entries.jsonl` on reload/restart.

The notice is not in `conversation.jsonl`, so the model never sees it; the
on-disk conversation still keeps every message.

## 6. Unattended sessions fail

Add `CauseTruncationUnattended` to `Seal.Transcript.TurnFailure.FailureCause`:

- `headlineFor`: `truncationUnattendedNotice` (or same literal)
- `renderCause`: `"context truncation requires approval"`
- `causeWire` / `parseCause`: `"truncation-unattended"`.

Loop records the unattended notice durably, sets `aeStopFanoutDone`, then
throws `ProviderFailed CauseTruncationUnattended Nothing`. TurnEngine
classifies it into a turn-failure entry (durable, visible on web/chat, returned
as `TurnOutcome.toError` for CLI); a child Worker catches it and reports the
child failure to the parent. In the Worker catch handler, when the classified
cause is `CauseTruncationUnattended`, write the fixed headline into
`summaryRef` (so `ChildWorkerOutcome.cwoSummary` is `Just` and
`errorFromOutcome`/`completionMessage` carry the refusal sentence to the
parent) before returning `CerError`; the child's durable notice was already
written by `recordSessionNoticeEntry childTHandle` wired as
`ccRecordTruncationOutcome` in `capturingCaps`, with
`ccTruncationApproval = \_ -> pure TruncationUnattended` set explicitly on the
child caps, and the child registry receiving `opcodeCaps capturingCaps`. Add a
WorkerSpec / Delegation test asserting the parent completion contains "Request
not sent: the context window is full".

`frontend/src/core/transcript/rows.ts` `renderCauseLabel` maps
`truncation-unattended` to `context truncation requires approval`. CLI's
outcome prefix is normalised so it does not read `turn failed: Turn failed —`.

## 7. Removed/updated surface behaviour

- Old once-per-session `context-truncation-prompted` marker and all fixtures
  that seeded it are removed.
- Old `context-truncation-choice-<sid>` broker notice and its chat/frontend
  handling are removed.
- The context-window warning (80% threshold) and status bar are untouched.

## 8. Tests

- `ContextTruncationSpec`: new question/options/approval parser/notice texts;
  old choice tests removed.
- `LoopSpec`: truncation tests drive `ccTruncationApproval` and
  `ccRecordTruncationOutcome`:
  - Approved → prompt asked once per request, approved notice recorded, request
    sent with `InTruncationNotice` and truncated messages; a second truncating
    request asks again.
  - Declined / cancel sentinel / empty → no provider request, declined notice
    recorded, turn ends cleanly.
  - Unattended → unattended notice recorded, throws
    `ProviderFailed CauseTruncationUnattended`, no request, stop-fanout guard
    set.
  - Aborted before prompt → no prompt, no record, no request.
  - Approve then abort / image-load failure before dispatch → no approved
    notice, no provider request.
  - Sync prompt failure → treated as declined (no request).
  - Prompt/notice never enter `crMessages` / conversation.
- `TurnFailureSpec`: new cause round-trips (`causeWire`/`parseCause`,
  headline).
- `TranscriptSpec` / `ApiTranscriptSpec`: `sessionNotice` harness entry passes
  the four gates, reaches payload/raw, and the following request/response
  cursor still slices correctly.
- `SendSpec`: end-to-end web turns on a known-window model ask via AskCard,
  approval sends truncated request, decline ends without request and persists
  the notice entry; durable notice entry appears in transcript, survives
  re-read; unattended `/bg` turn records unattended line and fails; second
  truncation asks again; timeout/unanswered maps to declined.
  Existing turn fixtures move to the unknown-window `test-model` in both
  session meta and resolve model (replace `llama3.2` turn model literals);
  stop seeding the removed marker. Context warning fixtures write session meta
  model `glm-5.2:cloud` (the warning reads `smModel meta`, not the resolved
  model) and `MeasuredProvider n` returns `Usage n 0`; use n = 900000 (above
  80%, below 100%); threshold-100 and unlisted-model cases still assert no
  warning.
- `ApiTestHarness` / `ApiSendSpec`: remove marker seeding; BOTH `resolveStub`
  and the `sdResolveProviderOverride` child resolver (`atoChildProvider` /
  `atoChildOnlyProvider` at `:673`, `:675`) use `test-model` for turns (session
  meta model assertions unaffected where they read the meta); update
  `ollama/llama3.2>` prefix assertion to the test model; add prompt/notice
  integration test.
- `BroadcastSpec`: old choice notice test removed; durable notice projection
  covered in transcript/frontend tests.
- `StoreSpec`: drop `claimContextTruncationPrompt` suite and imports.
- `CliSpec`: options resolve `1`→`Approve`, `2`→`Decline`; old
  Truncate/Compaction/Handoff expectations removed.
- `WorkerSpec`: child-turn fixtures (`adModel` and provider resolvers) move
  from `llama3` to `test-model` so ordinary child turns don't truncate; child
  caps assert `ccTruncationApproval` → `TruncationUnattended`; parent
  completion carries the refusal line.
- `Phase5Spec`: capstone `runTurn` fixture model moves from `llama3` to
  `test-model` (default caps cannot approve truncation).
- Chat `LoopSpec`: durable notice payload (`direction: "request"`,
  `payload.sessionNotice`) is rendered; old prefix test replaced; `/bg`
  failure/notice (exactly one line) and watched-session cases (declined with
  old reply, approved with reply, later normal turn) added.
- Frontend: `rows`/`messages` tests for `sessionNotice` rendering; e2e
  `42-context-warning` uses `glm-5-e2e` (window 1048576) and fake Ollama usage
  raised above the 10% threshold (e.g. 200000), removes marker seeding, updates
  model assertion/comment.

## 9. Files touched

- `src/Seal/Agent/ContextTruncation.hs`
- `src/Seal/Channel/Caps.hs`
- `src/Seal/Agent/Loop.hs`
- `src/Seal/Core/TurnEngine.hs`
- `src/Seal/Agent/Runtime/Delegation/Worker.hs`
- `src/Seal/Handles/Transcript.hs` (typed notice writer)
- `src/Seal/Config/Paths.hs`, `src/Seal/Session/Store.hs`
- `src/Seal/Gateway/Broadcast.hs`, `src/Seal/Gateway/Send.hs` (imports/comment)
- `src/Seal/Transcript/Reconstruct.hs`, `src/Seal/Gateway/Transcript.hs`
- `src/Seal/Transcript/TurnFailure.hs`
- `src-chat-channels/Seal/Channels/Chat/Loop.hs`
- `frontend/src/core/transcript/rows.ts` (+ tests)
- Tests/fixtures: `ContextTruncationSpec`, `LoopSpec`, `TurnFailureSpec`,
  `TranscriptSpec`, `ApiTranscriptSpec`, `SendSpec`, `ApiSendSpec`,
  `ApiTestHarness`, `BroadcastSpec`, `StoreSpec`, `CliSpec`, `WorkerSpec`,
  `Phase5Spec`, chat `LoopSpec`, frontend tests,
  `frontend/e2e/42-context-warning.spec.ts`.
No new modules, so no `.cabal`/`test/Main.hs` changes.

## 10. Verification

`make check`; targeted specs per unit; manual web run: long session on a
known-window model, first truncation shows AskCard Approve/Decline, decline
leaves "Request not sent…" notice in transcript and no reply, approve shows
"Older messages were dropped…" and sends; second truncating turn asks again;
reload/restart preserves notices; `/bg` turn fails with the unattended line;
unanswered prompt times out to declined; frontend unit tests and e2e warning
spec green.
