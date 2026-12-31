# Context-truncation prompt — Implementation Plan

**Design**: `docs/superpowers/specs/2026-12-22-context-truncation-prompt-design.md` (Rev 4, gate approved)
**Requirements**: `docs/superpowers/requirements/2026-12-22-context-truncation-prompt-requirements.md` (approved; amendments 1–8)
**Branch**: `fix/context-truncation-logging`

TDD: each work unit writes the failing test first, then the minimal change,
then runs targeted tests. No `--no-verify`, no skipped tests.

---

## WU-1 — Pure prompt surface

**Files**
- `src/Seal/Agent/ContextTruncation.hs`
- `test/Seal/Agent/ContextTruncationSpec.hs`

**Steps**
1. Add failing tests in `ContextTruncationSpec` for:
   - `truncationPromptQuestion` exact one-line text:
     `This conversation is too large for the model's context window, so older messages had to be dropped for this request. What would you like to do?`
   - `truncationPromptOptions` exact labels/descriptions:
     - `Truncate` / `Continue with older messages dropped (this may lose context)`
     - `Compaction` / `Summarise older messages (not available yet)`
     - `Handoff` / `Do a manual handoff: ask Seal to write a handoff, then start a new session`
     - `validateOptions` returns `Right`.
   - `parseTruncationChoice`: case-insensitive/trimmed `compaction` →
     `TruncationCompaction`, `handoff` → `TruncationHandoff`; Truncate, `""`,
     `"2"`, free text, `sentinelTimedOut`, `sentinelCancelled`,
     `"(cancelled — no answer given)"`, `"(timed out — no answer given)"` →
     `TruncationTruncate`.
   - `truncationChoiceNotice`: `Nothing` for Truncate; exact Compaction and
     Handoff sentences.
2. Implement in `ContextTruncation.hs`:
   - `TruncationChoice` type, shared label constants, options, parser derived
     from the labels (no duplicated literals, no `!!`/`head`), notice function.
   - Import `QuestionOption (..)` from `Seal.Handles.AskReply`.
3. Export new symbols from `ContextTruncation`.
4. Verify: `cabal build all`; run
   `cabal test test:tests --test-option='--match' --test-option='ContextTruncation'`.

---

## WU-2 — Loop capability hook, guards, abort check

**Files**
- `src/Seal/Channel/Caps.hs`
- `src/Seal/Logging/Exceptions.hs`
- `src/Seal/Agent/Loop.hs`
- `test/Seal/Agent/LoopSpec.hs`
- `test/Seal/Command/RepoSpec.hs`

**Steps**
1. Failing tests in `LoopSpec` (build `AgentEnv` with `aeCaps = def { ccPromptOnce = ..., ccNotice = ... }`
   and oversized prior messages):
   - one truncated turn asks once with the exact `AskPrompt` (question, 3
     options, `AkAskHuman`); answer `"Compaction"` emits the Compaction line
     via `ccNotice`; request still has `InTruncationNotice`; WARN log still
     fires.
   - `"Handoff"` → Handoff notice; `"Truncate"`/other/cancel sentinel → no
     notice; `Nothing` → no notice, turn completes.
   - throwing `ccPromptOnce` / throwing `ccNotice` (sync) still sends the
     truncated request and completes.
   - already-aborted flag → `ccPromptOnce` is not called. `beginTurn` clears a
     plain pre-set abort flag (`Abort.hs:116`), so construct the flag with
     `acceptedAfterStops 0 flag` then `setAbort` (the same path TurnEngine uses
     for an accepted-after-Stop turn) and assert the prompt/claim is skipped.
   - prompt/answer/notice never appear in `crMessages` or the recorded
     transcript.
   - default `def` caps call no prompt (existing truncation tests stay green).
2. Add `ccPromptOnce :: AskPrompt -> IO (Maybe Text)` and
   `ccNotice :: Text -> IO ()` to `ChannelCaps` with defaults
   `\_ -> pure Nothing` / `\_ -> pure ()`; update `Default` and comments
   (including why `ccNotice` is separate from `ccShowHuman`). Update
   `wrapCapsForAskStatus` comment only (fields already pass through).
3. Add one shared sync-only helper (`catchSyncIO`/`trySync`, rethrow
   `SomeAsyncException`) to `Seal.Logging.Exceptions` exports; use it in Loop
   (and later TurnEngine).
4. In `Loop.hs` `needsTruncation` block after `logContextTruncation`:
   - check `isAborted (aeAbortFlag env)`; if aborted skip prompt/claim;
   - `catchSyncIO (ccPromptOnce caps prompt) Nothing`;
   - `for_` parsed choice notice via `catchSyncIO (ccNotice caps line) ()`.
   Add `Data.Foldable (for_)` and the new imports/extensions as needed.
5. Convert `test/Seal/Command/RepoSpec.hs` `capsFrom` to `def { … }`.
6. Verify targeted `LoopSpec` + build.

---

## WU-3 — Durable claim, TurnEngine wiring, surfaces

**Files**
- `src/Seal/Config/Paths.hs`
- `src/Seal/Session/Store.hs`
- `src/Seal/Core/TurnEngine.hs`
- `src/Seal/Gateway/Broadcast.hs`
- `src/Seal/Gateway/Send.hs`
- `src/Seal/Handles/AskReply.hs`
- `src/Seal/Channel/Cli.hs`
- `src-chat-channels/Seal/Channels/Chat/Loop.hs`
- Tests: `StoreSpec.hs`, `SendSpec.hs`, `BroadcastSpec.hs`,
  `AskReplySpec.hs`, `CliSpec.hs`, `LoopSpec.hs` (chat), `WorkerSpec.hs`

**Steps**
1. Failing tests first:
   - `StoreSpec`: `claimContextTruncationPrompt` first `True` + marker 0600,
     second `False`, survives fresh `SealPaths`, pre-existing marker `False`,
     missing session dir/`session.json` `False` with no phantom dir, sync
     error `False`.
   - `AskReplySpec`: `resolveOptionIndex` exported, safe indexing (`"01"`,
     `"00"`, huge digits, out-of-range return body unchanged).
   - `CliSpec`: `cliPromptReply` maps `"2"`→`"Compaction"`, `"3"`→`"Handoff"`,
     labels/blank unchanged.
   - `BroadcastSpec`/`SendSpec`: `contextTruncationChoiceNotice` shape (id
     `context-truncation-choice-<sid>`, role assistant, no `direction`,
     content; nothing in `entries.jsonl`).
   - `SendSpec` web cleanup: abandoned ask (`ThreadKilled`/timeout after
     pending entry reaped so `cancelAsk` returns `False`) broadcasts
     `ask_resolved "cancelled"` for the recorded id; one `reportNeedsYou`.
   - `SendSpec` web numeric paths (requirements amendment 8): composer
     `"2"`/`"3"` resolves to the offered option label via
     `deliverNextAnswerResolvedId` (keep/assert existing #1717 behavior), while
     `handleAnswerTextDelivery` (AskCard free-text) with `"2"` on an options
     ask stays raw and parses to Truncate.
   - `SendSpec` e2e (fresh session, marker not seeded): first truncated turn
     prompts and completes, answer `"Compaction"`/`"Handoff"` emits the
     broker notice and CLI `ccShowHuman` line (assert the broker frame
     directly + use a custom `ccShowHuman` in the test adapter caps — NOT the
     `ctxWarnHarness` `sentRef` which observes `replyFanout`);
     second truncated turn does not,
     fresh deps ("restart") does not; `bg`/`cron` sessions (unseeded) truncate
     without asking and actually emit the truncation notice/WARN; nested child
     capped at Worker default (no ask); `isAborted` Stop path still stops;
     AskCard cancel path continues.
   - TurnEngine cap split (in `SendSpec`, which already imports `TurnEngine`;
     no new test module): export `opcodeCaps :: ChannelCaps -> ChannelCaps` and
     the pure `qualifiesForTruncationPrompt :: SessionMeta -> Bool` from
     `TurnEngine`; assert `opcodeCaps` neutralises `ccPromptOnce`/`ccNotice`
     (observable by calling the fields), `qualifiesForTruncationPrompt` is
     `False` for bg/cron/child and `True` for web/cli/chat/top-level handoff,
     and `isaReg` continues to receive caps whose `ccPrompt`/`ccShowHuman`
     still work.
   - Chat `LoopSpec`: notice-entry render for
     `context-truncation-choice-…` (no streaming state touched); response path
     unchanged; `context-warning-`/adoption-shaped notice ignored; `handleAsk`
     body is `formatAsk` (labels + descriptions + hint) with options still
     passed to `ccSendWithOptions`; pin a non-truncation optioned ask body.
   - `WorkerSpec`: child caps default both new fields (no prompt).
2. Implement:
   - `Paths.hs`: `contextTruncationPromptedMarkerIn` +
     `sessionContextTruncationPromptedPath`.
   - `Store.hs`: `claimContextTruncationPrompt` via `locateSession`
     (require `Located` + `session.json`, no dir creation), `openFd` with
     `exclusive=True, creat=Just 0o600, nofollow=True`, `bracket`/`closeFd`,
     sync-only catch.
   - `AskReply.hs`: export `resolveOptionIndex`; rewrite without `!!`, parse
     via `Integer`/length cap so huge digits never wrap.
   - `Cli.hs`: export/use `cliPromptReply` in foreground `ccPrompt`.
   - `Broadcast.hs`: `contextTruncationChoiceNotice` (one prefix constant in
     this package; `seal-chat-channels` is a separate library and matches the
     literal `context-truncation-choice-` in its narrow `extractNoticeText`,
     pinned by tests).
   - `Send.hs`: `webTurnCaps.ccPrompt` records `AskId` before `announceAsk`,
     resets per call; on exception cancels (ignore result) + unconditional
     `broadcastAskResolved` + single `reportNeedsYou`, then rethrows; reuse
     `truncationPromptTimeoutUs` for host-key confirm.
   - `TurnEngine.hs`: import `ChannelCaps (..)`, `AskPrompt (..)`, timeout;
     add `truncationPromptTimeoutUs = 120 * 1000000`, exported
     `promptOnceClaim :: Int -> IO Bool -> IO Text -> IO (Maybe Text)`
     (sync-only catch; timeout returns Nothing; async rethrown), exported
     `opcodeCaps :: ChannelCaps -> ChannelCaps` (neutralises the two new
     fields only), and exported pure
     `qualifiesForTruncationPrompt :: SessionMeta -> Bool` (`smParent ==
     Nothing` && channel not `bg`/`cron`); build `wiredCaps` (qualifying
     sessions only) and use `opcodeCaps` for `isaReg`, `wiredCaps` for
     `teCaps`; `ccNotice` emits broker notice + `ccShowHuman` each guarded.
   - `src-chat-channels/.../Loop.hs`: `extractNoticeText` (top-level
     id/role/content, narrow prefix match); `handleEntry` notice branch as
     sibling of response guard; `handleAsk` passes `formatAsk question opts`
     to `ccSendWithOptions`.
3. Tests for `promptOnceClaim` (exported from `TurnEngine`, tested in
   `SendSpec`, short timeouts: claim false/true; slow ask timeout; **claim**
   throwing synchronously → `Nothing` and ask never runs; **ask** throwing
   synchronously → `Nothing`; async throw rethrown) and for the unwritable-dir
   synchronous error case in `StoreSpec`. Also assert `TurnEngine` notice
   wiring (`contextTruncationChoiceNotice` broker frame + CLI `ccShowHuman`
   line) when Compaction/Handoff is chosen, in `SendSpec` with a broker
   subscriber and custom `ccShowHuman` adapter caps.
4. Export `opcodeCaps` and `qualifiesForTruncationPrompt` from `TurnEngine`
   for the `SendSpec` cap-split/exclusion tests; keep `promptOnceClaim` and
   `truncationPromptTimeoutUs` exported.
5. Verify targeted specs + build.

---

## WU-4 — Existing fixture seeding (no 120 s regressions)

**Files**
- `test/Seal/Gateway/SendSpec.hs`
- `test/Seal/TestHelpers/ApiTestHarness.hs`
- `test/Seal/Gateway/ApiSendSpec.hs`
- `frontend/e2e/42-context-warning.spec.ts`
- (check `ApiIntegrationSpec.hs`, `AgentIntegrationSpec.hs`,
  `AttachmentsSpec.hs` via `callApiNewTab`)

**Steps**
1. Add a test helper that writes the marker after a session is persisted:
   `markTruncationPrompted paths sid = do _ <- claimContextTruncationPrompt paths sid; pure ()`
   and assert the marker file exists afterward (idempotent — a fixture such as
   `SendSpec.hs:2834-2855` re-seeds the same session after deleting only
   `session.json`, so the second exclusive claim legitimately returns `False`
   while the marker remains).
2. Seed in:
   - `SendSpec.seedSessionChannel` (covers all `seedSession` callers),
   - `SendSpec.seedSessionWithZoe` and the direct `saveSessionMeta` sites in the
     front-matter tests (`~2272`, `~2307`),
   - `ApiTestHarness.callApiNewTab` (covers `ApiIntegrationSpec`,
     `AgentIntegrationSpec`, `AttachmentsSpec`),
   - `ApiSendSpec`: raw `POST /api/tabs/new` e2e after `sidTxt` obtained, and
     manual `saveSessionMeta` sites (`~490`, `~548`, `~691-692`),
   - `frontend/e2e/42-context-warning.spec.ts`: after session creation,
     `mkdir`/`writeFile` for `<gw.home>/state/sessions/<id>/context-truncation-prompted`.
3. Confirm new prompt e2e tests create/use unseeded sessions (or remove marker)
   so prompt path is actually exercised; bg/cron exclusion tests also unseeded
   and assert truncation happened (request has notice/log) not just "no prompt".
4. Run full suite; if any other known-window real-turn fixture still blocks,
   seed it the same way.

---

## Verification

```bash
nix develop --command cabal build all
nix develop --command cabal test test:tests --test-option='--match' --test-option='ContextTruncation'
nix develop --command cabal test test:tests --test-option='--match' --test-option='Seal.Agent.Loop'
nix develop --command cabal test test:tests --test-option='--match' --test-option='Seal.Gateway.Send'
nix develop --command cabal test test:tests --test-option='--match' --test-option='Seal.Channels.Chat.Loop'
nix develop --command hlint src/ test/                 # must print: No hints (src-chat-channels covered by -Werror build)
nix develop --command make e2e                         # includes 42-context-warning (marker seeded)
nix develop --command make check
```

**Done-when 8 deviation (recorded from the handoff, operator instruction):**
`make check` on this branch/host has exactly one pre-existing failure,
`Seal.Command.Model > list shows a configured section default`
(`test/Seal/Command/ModelSpec.hs:224`), caused by the host's live ollama config.
`docs/handoffs/handoff-2026-12-22-1401.md:51-55` records that it fails
identically with the branch's changes stashed and instructs "Do not chase it on
this branch." The PR's verification section must state this failing spec and
the stash-and-rerun evidence explicitly rather than claiming a clean run; CI
must be green. All other examples must pass.

Manual (`make serve`): known-window model + long session → AskCard with 3
options; Truncate/Compaction/Handoff outcomes and notice lines on web,
Signal/Telegram (descriptions + hint) and CLI (`1`/`2`/`3`); no re-ask on
second turn or after restart; Stop stops, AskCard Cancel continues; CLI timeout
restores prompt; narrow/slim widths render long Handoff description.

## Rollback / backward compatibility

Revert the commit(s); the marker file (if any) is inert. No data/transcript
format changes. Existing long sessions truncated before this change have no
marker, so their next truncation asks once (the intended behaviour); nothing is
migrated or rewritten.
