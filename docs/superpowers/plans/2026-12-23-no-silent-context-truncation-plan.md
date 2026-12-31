# No silent context truncation — Implementation Plan (Rev 2)

**Design**: `docs/superpowers/specs/2026-12-23-no-silent-context-truncation-design.md` (Rev 3)
**Requirements**: `docs/superpowers/requirements/2026-12-23-no-silent-context-truncation-requirements.md`
**Branch**: `fix/context-truncation-logging`

Every work unit is TDD: failing tests first, minimal implementation, targeted
build/spec. The tree must compile at each unit boundary: WU-1 is additive; all
removals happen together in WU-3 with their callers updated. No `--no-verify`.

## WU-1 — Additive pure API + typed writer + opcode caps

**Files**: `src/Seal/Channel/Caps.hs`,
`src/Seal/Agent/ContextTruncation.hs`,
`src/Seal/Handles/Transcript.hs`,
`src/Seal/Transcript/Reconstruct.hs` (harness payload helper only),
tests `ContextTruncationSpec`, `TranscriptSpec`.

Keep the old `TruncationChoice`/`ccPromptOnce`/`ccNotice` exports temporarily
so the tree compiles until WU-3.

1. Failing tests:
   - `ContextTruncationSpec`: new question/options (Approve/Decline labels,
     descriptions, `validateOptions`), `isTruncationApproved` (`"approve"` /
     `" Approve "` true; `"Decline"`, `""`, sentinels, `"1"` false), exact
     approved/declined/unattended notice texts, `truncationOutcomeNotice`.
   - `TranscriptSpec`: `recordSessionNoticeEntry` writes `EKHarness` with
     `erHarness = Just "session-notice"`, `erConvLen = 0`,
     `erMeta["sessionNotice"]` fixed text, does not grow conversation, and a
     following request/response keeps the cursor correct.
   - `Caps` test (in `SendSpec` or existing Caps spec): `opcodeCaps` neutralises
     `ccTruncationApproval` (Unattended) and `ccRecordTruncationOutcome`
     (no-op) without touching other fields.
2. Implement additively:
   - `Caps.hs`: `TruncationDecision`, `ccTruncationApproval` (default
     Unattended), `ccRecordTruncationOutcome` (default raises IO error),
     `opcodeCaps :: ChannelCaps -> ChannelCaps`; add fields to `ChannelCaps`
     and `def`; keep old fields for now.
   - `ContextTruncation.hs`: new question/options/labels/parser, three notice
     constants, `truncationOutcomeNotice`. Import `TruncationDecision` from
     `Caps`.
   - `Handles/Transcript.hs`: `recordSessionNoticeEntry ::
     IndexedTranscriptHandle -> TruncationDecision -> IO ()` with
     `IndexedTranscriptWrite [] entry` + `itwRecordAndAck`.
   - `Reconstruct.harnessPayload`: attach `sessionNotice` presence-gated in
     BOTH the base shape and the `approval` shape (refactor helper so neither
     drops it). Export/keep helper testable.
3. Verify targeted specs + `cabal build all`.

## WU-2 — Unattended failure cause + frontend cause label + CLI prefix

**Files**: `src/Seal/Transcript/TurnFailure.hs`,
`frontend/src/core/transcript/rows.ts`, `src/Seal/Channel/Cli.hs`,
tests `TurnFailureSpec`, `CliSpec`, frontend rows test.

1. Failing tests: `CauseTruncationUnattended` headline is
   `truncationUnattendedNotice`, `renderCause`, `causeWire`/`parseCause`
   round-trip `"truncation-unattended"`, `renderForUser` contains notice;
   frontend failure WireEntry with cause `truncation-unattended` renders label
   `context truncation requires approval` (through existing row builder, no
   need to export private `renderCauseLabel`); CLI does not double-prefix
   `turn failed: Turn failed —` for renderForUser output.
2. Implement `FailureCause` + mapping; frontend label; CLI output normalisation
   in `Cli.hs` (`handlePlain` / plainHandler error prefix).
3. Verify targeted specs.

## WU-3 — Switch Loop/TurnEngine/Worker; remove once-per-session; update callers

**Files**: `src/Seal/Agent/Loop.hs`, `src/Seal/Core/TurnEngine.hs`,
`src/Seal/Agent/Runtime/Delegation/Worker.hs`, `src/Seal/Channel/Caps.hs`,
`src/Seal/Agent/ContextTruncation.hs`, `src/Seal/Gateway/Broadcast.hs`,
`src/Seal/Gateway/Send.hs` (imports/comment), `src/Seal/Config/Paths.hs`,
`src/Seal/Session/Store.hs`,
tests `ContextTruncationSpec`, `LoopSpec`, `SendSpec`, `ApiSendSpec`,
`StoreSpec`, `BroadcastSpec`, `CliSpec`, `WorkerSpec`, `ApiTestHarness`,
`Phase5Spec`, `AgentIntegrationSpec`, `ApiIntegrationSpec`,
`AttachmentsSpec`.

1. Failing tests (new):
   - `LoopSpec`: Approved → record via `ccRecordTruncationOutcome`, `aeOnEntry`
     fires, truncated request sent with `InTruncationNotice`, conversation on
     disk still keeps every message, WARN logged; second truncating request
     asks again; Declined/cancel sentinel/empty → declined outcome recorded,
     `aeOnEntry`, no provider call, stop-fanout guard set, WARN logged;
     Unattended → unattended outcome recorded + `aeOnEntry`, throws
     `ProviderFailed CauseTruncationUnattended`, no request, guard set, WARN;
     aborted before prompt → no prompt/no record/no request; approve then
     abort or image-load failure → no approved notice/no request; sync prompt
     failure → declined; prompt/notice absent from `crMessages`/conversation.
   - `SendSpec`/`ApiSendSpec`: AskCard approve/decline/timeout (short timeout
     via exported `wiredQualifyingCaps` helper or injectable timeout helper) →
     approved notices persist + visible on re-read, declined ends unsent,
     timeout records declined no request; second truncation asks again; durable
     notice broadcast live; `/bg` unattended records notice + fails; cron
     session (`smChannel = "cron"`) no prompt + durable unattended notice +
     fails + no provider call; record-write failure is not swallowed (turn
     fails, no provider request); opcode caps: `isaReg`, `callDispatcher`,
     `buildChildRegistryAdapter`, Worker child registry never prompt/record.
   - `WorkerSpec`: child caps default `TruncationUnattended`; child unattended
     writes durable notice + parent completion contains "Request not sent:
     the context window is full"; ordinary child-turn fixtures moved to
     `test-model` (adModel/resolvers).
   - `Phase5Spec`: capstone model `test-model`.
   - Removal checklist (delete/rewrite, not just fix fallout):
     - `ContextTruncationSpec`: old TruncationChoice block already rewritten
       in WU-1; no old imports remain.
     - `SendSpec`: `promptOnceClaim`, `isTruncationChoiceNotice`,
       `parseTruncationChoice`/`"Compaction"` AskCard flows, old `opcodeCaps`
       import from `TurnEngine`, marker seeding in `seedSessionChannel` /
       `seedSessionWithZoe` / raw saveSessionMeta sites, `ctxWarnHarness`
       marker assumptions; add `seedSessionModel`, default `seedSession`/
       `seedSessionChannel` to `test-model`, replace `ModelId "llama3.2"`
       turn literals and label assertions; ctxWarn tests use
       `seedSessionModel paths "glm-5.2:cloud" sid` + `MeasuredProvider`
       returning `Usage n 0` with n=900000; keep threshold-100 and
       unlisted-model no-warning tests.
     - `ApiSendSpec`/`ApiTestHarness`: marker seeding in `callApiNewTab` +
       raw `tabs/new` tests; BOTH `resolveStub` and the
       `sdResolveProviderOverride` child resolver use `test-model`; update
       model-label assertions.
     - `AgentIntegrationSpec`/`ApiIntegrationSpec`/`AttachmentsSpec`: remove
       marker assumptions; update model-label assertions/turn model inputs so
       ordinary turns use `test-model`.
     - `StoreSpec`: drop claim suite/imports.
     - `BroadcastSpec`: drop `contextTruncationChoiceNotice` test/import.
     - `CliSpec`: old options 1/2/3 expectations → `1` Approve, `2` Decline.
     - `WorkerSpec`: old `ccPromptOnce`/`ccNotice` default test → new defaults.
     - `LoopSpec` old `ccPromptOnce`/TruncationChoice/ccNotice truncation tests.
     - `frontend/e2e/42-context-warning.spec.ts`: marker write removed (e2e
       run in WU-5).
2. Implement:
   - `Loop.hs`: abort check early; gate; set `aeStopFanoutDone` before record
     on Declined/Unattended; order guard → record → `aeOnEntry` (record errors
     propagate); Approved builds req/loads images/appends debug/ccResponseStart
     → final abort check (keep `stoppedAlready` guard for all requests) →
     record Approved → `aeOnEntry` → dispatch. Remove old promptOnce/choice
     handling/imports.
   - `TurnEngine.hs`: export helper
     `wiredQualifyingCaps :: Int -> IndexedTranscriptHandle -> ChannelCaps ->
     (Text -> IO ()) -> ChannelCaps` (or equivalent) so tests pass a short
     timeout; production passes `truncationPromptTimeoutUs`; timeout maps to
     Declined; record maps decision via `recordSessionNoticeEntry` and also
     `catchSyncIO (ccShowHuman askAwareCaps (truncationOutcomeNotice d)) ()`
     for CLI in BOTH qualifying and non-qualifying wiring. Non-qualifying caps:
     approval Unattended + record via same tHandle/ccShowHuman. Remove
     `promptOnceClaim`, marker claim, `opcodeCaps` export (moved to `Caps`),
     rename `qualifiesForTruncationPrompt` → `qualifiesForTruncationApproval`
     (update imports/tests), fix `truncationPromptTimeoutUs` comment. Apply
     `Caps.opcodeCaps` to `isaReg`, inside `callDispatcher`, and inside
     `buildChildRegistryAdapter` (wrap caps before registry).
   - `Worker.hs`: child caps `ccTruncationApproval = \_ -> pure
     TruncationUnattended`, `ccRecordTruncationOutcome =
     recordSessionNoticeEntry childTHandle`; child registry gets
     `opcodeCaps capturingCaps`; catch classifies and when
     `CauseTruncationUnattended` writes headline into `summaryRef` before
     `CerError`.
   - Remove old fields from `Caps`/`ContextTruncation` now that all callers
     updated.
   - `Paths.hs`/`Store.hs` remove marker path/claim; `Broadcast.hs` remove
     choice notice + comment; `Send.hs` imports/comment.
3. Verify `cabal build all` + targeted specs.

## WU-4 — Durable notice projection: web + chat

**Files**: `src/Seal/Gateway/Transcript.hs`,
`frontend/src/core/transcript/rows.ts`,
`src-chat-channels/Seal/Channels/Chat/Loop.hs`,
tests `TranscriptSpec`, `ApiTranscriptSpec`, frontend `rows`/`messages` tests,
chat `LoopSpec`.

1. Failing tests:
   - `TranscriptSpec` + `ApiTranscriptSpec`: `sessionNotice` harness entry
     passes all four gates, appears in payload and raw, cursor of following
     request/response correct; non-notice harness entries stay filtered.
   - Frontend: parsed `sessionNotice` renders exact note Message row
     (`agentName 'Seal'`, `kind 'note'`) → `from 'seal', note: true`; visible
     at all fold levels; not counted as a reply; rendered from persisted
     entries reload path.
   - Chat `LoopSpec`: `extractNoticeText` reads `payload.sessionNotice` with
     `direction: "request"`; `handleEntry` sends without touching streaming;
     old prefix test removed; `/bg` durable notice sends one line and suppresses
     "produced no reply"; `/bg` failure fallback (failure entry preferred over
     turn-error activity) sends exactly one failure line; watched session cases:
     declined with old reply → notice only (not old reply), approved with reply
     → notice + reply, later normal turn → new reply only; pure selector
     `isUserRequest`/turn-scope tests.
2. Implement:
   - `Gateway/Transcript.hs`: allow `sessionNotice` in harness filter and pass
     through in Request payload rewrite (`payload` and `raw`).
   - `rows.ts`: exact note Message branch at top of request processing.
   - Chat Loop: new `extractNoticeText` reading `payload.sessionNotice`; remove
     old choice prefix; switch `sendWatchNotification` to
     `cccGetTranscript` seam; add per-bg state (`IORef` record
     notice/failure delivered) threaded through `handleBackground` and
     `handleBgServerEvent`; pure turn-scope selector defined/tested; watched
     selection per design §5.1.
3. Verify targeted Haskell + frontend unit tests.

## WU-5 — E2E, any remaining fixtures, full gate

**Files**: `frontend/e2e/42-context-warning.spec.ts`, any remaining turn
fixture surfaced by `make check`.

1. `frontend/e2e/42-context-warning.spec.ts`: model `glm-5-e2e` (window
   1048576), fake Ollama usage 200000 (>10%), remove marker write, update
   comment/model assertion.
2. Run `make check`; fix any within-scope fixture/assertion fallout surfaced
   (no test weakening).
3. Run `make e2e` for `42-context-warning` (record explicit environment
   blocker if it genuinely cannot run; do not silently mark it optional).

## Done when

- Every requirement Done-when item has a test: per-request prompt, declined/
  cancelled/timeout unsent + durable notice, approved durable notice + on-disk
  conversation unchanged, visibility on web/Signal/Telegram/CLI + reload/
  restart, sub-agent/`/bg`/cron fail with durable unattended notice and child
  parent report, WARN log on every outcome, no marker/choice notices remain.
- `make check` green (report pre-existing host-dependent failure separately);
  `hlint` clean; `42-context-warning` e2e green or explicit blocker recorded.
