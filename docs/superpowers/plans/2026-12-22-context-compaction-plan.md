# Context compaction — Implementation Plan

**Design**: `docs/superpowers/specs/2026-12-22-context-compaction-design.md` (rev 5, design gate PASSED 5/5)
**Requirements**: `docs/superpowers/requirements/2026-12-21-harness-loop-hardening-requirements.md` (behaviour 6, DoD 16–20, frozen)
+ `docs/superpowers/requirements/2026-12-22-context-compaction-requirements-amendments.md` (A1, DoD 23–27, frozen)
**Branch**: `feat/harness-loop-hardening`
**Date**: 2026-12-22
**Issue**: #481 (behaviour 6; amendment A1)
**Design Review Gate**: PASSED — `docs/superpowers/specs/2026-12-22-context-compaction-gate-round{1..4}.md`
**Plan Review Gate**: round 1 FAIL ×3 → round 2 Scope PASS, F/C FAIL → round 3
Scope PASS, F/C FAIL (iteration limit 3/3) → **rev 4** applies all 5 remaining
findings; presented to the operator with the residual risks noted.
See `docs/superpowers/plans/2026-12-22-context-compaction-plan-gate-round{1,2,3}.md`

Method: strict TDD per unit. Each unit's RED test is written and **run against
the pre-unit tree, with the recorded failure in the commit message**, before its
implementation. A unit's commit is green: any unit that widens a signature also
updates every call site in the same commit (the repo builds with `-Werror`).

---

## Starting facts, verified during design (not assumptions)

| Fact | Evidence |
|---|---|
| `modelContextWindow` returns `0` for unknown; no bare-id match | `ContextWindow.hs:28`; `ContextWindowSpec.hs:48`, `:51` assert `0` |
| **Three** live readers of `0`: the warning gate, a loop test, a send test | `TurnEngine.hs:1340` (`when (window > 0)`); `LoopSpec.hs:3411` asserts `length (crMessages firstReq) == 101`; `Gateway/SendSpec.hs:1249` "does not warn for a model with no known window" (`unlisted-model`, `warn_at_percent = 1`) |
| `InjectionSpec` has three properties over `allInjections` that a new marker must satisfy | `InjectionSpec.hs:31-34` (round-trip), `:36-38` (QuickCheck), `:41` (`isHarnessAuthored`) |
| `modelMaxOutputTokens` claude-* is 64 000, loop sends `defaultMaxTokens = 65536` | `ContextWindow.hs:30`, `Loop.hs:140`, `:432` |
| No `max_tokens` / `maxTokens` config key exists | `Config/File.hs` (grep: no match); `config/templates/config.toml` has `max_turns` at `:32` |
| Budget is `contextWindow - defaultMaxTokens - system - tools`, `0` skips truncation | `Loop.hs:405-415` |
| `truncateMessages` keeps 20, `shrinkToFit` stops at `tcMinKeep=2` **even over budget** | `ContextTruncation.hs:249-264`, `:294-300` |
| `alignToolPair` exists, module-internal | `ContextTruncation.hs:283-290` |
| `EKCompaction` exists, never written; reconstructs to `Null` in **three** arms | `Entries.hs:48`; `Reconstruct.hs:145`, `:370`, `:473`; `:434` is `foldToStart` |
| `writeOne` treats every kind except `EKHarness` as an absolute cursor | `Handles/Transcript.hs:363-368` |
| `foldEntryPrefix` treats `EKCompaction` as absolute | `Session/Branch.hs:57-70` |
| `checkAlignment` fails when caller len < written or tails differ | `Handles/Transcript.hs:425-455` |
| `redactMessages :: Set OpName -> [Message] -> [Message] -> [Message]`, exported | `Handles/Transcript.hs:42`, `:746` |
| `secretOpNames`, `secretOpcodes = {SECRET_MANAGE}` exported | `ISA/Registry.hs:91`, `:99` |
| `scrubDetail :: Maybe [Text] -> Text -> Scrubbed`; `detailCap = 4096`; `(cut)` | `Security/Scrub.hs:65`, `:63`, `:98` |
| `AgentEnv` has **no** vault handle | `Agent/Env.hs:40` (`aeRegistry` only) |
| `providerStreamWithRetry` calls `mkOnEvent attempt` per attempt, no pre-retry hook | `Class.hs:424-432` |
| `streamComplete` default wraps `complete`, emits events; `StreamOutcome` has no content | `Class.hs:330-341`, `:400-403` |
| `isTransientError`, `backoffDelayMs` are module-local in Loop | `Loop.hs:1036`, `:1051` (not exported, `Loop.hs:5-16`) |
| `logRetryAttempt :: Maybe FilePath -> Int -> Int -> Text -> Int -> IO ()` | `Session/Log.hs:161` |
| Main request races `abortPoll` and `runStreamWatchdog` | `Loop.hs:489-510` |
| Logged result is `referenceLine name size <> "\n" <> body` | `Loop.hs:838`, `:849`; `referenceLine` `OutputLog.hs:113` |
| `loggedOpcode = False` for the five bypass opcodes | `OutputLog.hs:115-123` |
| The repeat note is a **separate** `TrpText` part prepended | `Loop.hs:977-978` |
| `itwReadEntries` exists; loop never calls it | `Handles/Transcript.hs:224`; only `TurnEngine.hs:1565`, `InFlight.hs:124` |
| `turn0 = prior <> [userMsg]` at `Loop.hs:239-250` | `Loop.hs:239`, `:250` |
| `rewritePayload` passes keys through **by name** | `Gateway/Transcript.hs:956-1010` |
| `reconEntryToFrontend` drops `Null` payloads | `Gateway/Transcript.hs:740-741` |
| `PreambleRow['what']` is **optional**, union `'system' \| 'tools' \| 'skill'` | `messages.ts:136` |
| `PreambleRow` rows are built only in `messages.ts` (`preambleRow :215`, `skillRow :228`, `toRow`), **not** `rows.ts:processEntry` | `rows.ts:433` returns `Message[]` |
| `alwaysEmitted` true for preamble; `rowOpen` preamble is `everything`; `what` switch has two identical arms | `render.ts:63`, `:209` |
| `forkOf` gives `forkAt` for any non-null convLen; system/tools have none | `messages.ts:240`, `:218-223` |
| `processEntry` request branch opens at `:441`, failure at `:458`, note at `:485` | `rows.ts:433`, `:458`, `:485` |
| `Injection` markers are prefix-matched except `InIdleWake` | `Injection.hs:105-113` |
| `allInjections` in the spec must gain a constructor | `InjectionSpec.hs:98` |
| `FailureCause` sites: enum `:64`, `classifyProviderError :111`, `headlineFor :191`, `renderCause :211`, `causeWire :265`, `parseCause :286`; health `providerOutcomeOf` `Health.hs:207` | `TurnFailure.hs` |
| Frontend cause labels: `renderCauseLabel` `rows.ts:392`, `providers.ts:67`, `setup/causes.ts:17` | grep |

---

## File-scope discipline

| Unit | Files (only these) |
|---|---|
| WU-0 | `src/Seal/Providers/ContextWindow.hs`, `src/Seal/Agent/ContextBudget.hs` (new), `src/Seal/Core/TurnEngine.hs` (the now-vacuous gate, one line), `test/Seal/Providers/ContextWindowSpec.hs`, `test/Seal/Agent/ContextBudgetSpec.hs` (new), `test/Seal/Agent/LoopSpec.hs` (the one unknown-model truncation test), `test/Seal/Gateway/SendSpec.hs` (the unknown-model warning test), `seal-harness.cabal`, `test/Main.hs` |
| WU-0b | `src/Seal/Transcript/TurnFailure.hs`, `src/Seal/Gateway/Health.hs` (assert `CauseNamed` is not a provider cause — one line), `src/Seal/Core/TurnEngine.hs` **re-verify only** (its `FailureCause (..)` re-export at `:147` is widened by the new constructor — no edit needed, the build is the check), `test/Seal/Transcript/TurnFailureSpec.hs`, `frontend/src/core/transcript/rows.ts` (`renderCauseLabel`), `frontend/src/core/settings/providers.ts` **verify only** (a one-line check that its cause map is not exhaustive-enforced; no key added), `frontend/src/core/setup/causes.ts` **verify only** likewise, `frontend/src/core/transcript/rows.test.ts` |
| WU-1 | `src/Seal/Tools/OutputLog.hs`, `test/Seal/Tools/OutputLogSpec.hs` |
| WU-2 | `src/Seal/Agent/ContextTruncation.hs`, `test/Seal/Agent/ContextTruncationSpec.hs` |
| WU-3 | `src/Seal/Agent/ContextPrune.hs` (new), `test/Seal/Agent/ContextPruneSpec.hs` (new), `seal-harness.cabal`, `test/Main.hs` |
| WU-4 | `src/Seal/Agent/Injection.hs`, `src/Seal/Agent/ContextCompaction.hs` (new), `test/Seal/Agent/InjectionSpec.hs` (incl. `allInjections`), `test/Seal/Agent/ContextCompactionSpec.hs` (new), `seal-harness.cabal`, `test/Main.hs` |
| WU-5 | `src/Seal/Agent/Loop.hs`, `test/Seal/Agent/LoopSpec.hs` |
| WU-6 | `src/Seal/Transcript/Reconstruct.hs`, `test/Seal/Transcript/ReconstructSpec.hs` |
| WU-7 | `src/Seal/Gateway/Transcript.hs`, `test/Seal/Gateway/TranscriptSpec.hs` |
| WU-8 | `frontend/src/core/transcript/messages.ts`, `rows.ts`, `render.ts`, `messages.test.ts`, `rows.test.ts`, `render.test.ts` |
| WU-9 | docs only (learnings, handoff, `docs/context/active-plan.md`, `docs/context/execution-state.md`) |

`seal-harness.cabal` and `test/Main.hs` are **merge hotspots** — keep each
edit to one line, alphabetically placed, and rebase before opening the PR.
Three new library modules (`ContextBudget`, `ContextPrune`,
`ContextCompaction`) mean three `exposed-modules` lines + three
`other-modules` lines + three `test/Main.hs` import/spec lines, owned by WU-0
(first), WU-3 (second) and WU-4 (third + fourth). `OutputLogSpec` and
`InjectionSpec` are already wired (`test/Main.hs:641`, `:613`).

---

## WU-0 — `contextBudget` (the prerequisite behaviour 3 owns)

Depends on: none. File scope as above.

**Change**

1. `modelContextWindow` — strip a provider prefix (`T.takeWhileEnd (/= '/')`),
   then the existing prefix table, then `| otherwise = 128000`. The `0`
   sentinel is gone, so **every** model has a window (DoD 6). `""` also yields
   128 000 (DoD 6 says non-zero for every model).
2. **The three readers of `0`.** (Plan gate rounds 1 and 2.) `0` meant
   "unknown", and it was read in three places:
   - `Core/TurnEngine.hs:1340` — `when (window > 0)` becomes vacuous; delete the
     guard and its comment (the window is now always known; the context-warning
     feature's "unknown window never warns" case is gone because the case no
     longer exists).
   - `test/Seal/Agent/LoopSpec.hs:3411` — "does not truncate for an unknown
     model (context window = 0)" is now false: with 128 000 the loop truncates.
     Rewrite it to assert the new truth: an unknown model is treated as
     128 000, so 100 × 5 000-char messages are truncated to fit and the
     truncation notice is present. Rename the test accordingly.
   - `test/Seal/Gateway/SendSpec.hs:1249` — "does not warn for a model with no
     known window" (`unlisted-model`, `warn_at_percent = 1`, 7 000 tokens)
     asserts no notice and no send. With 128 000, 7 000 is 5.5% ≥ 1 ⇒ it
     **does** warn. Rewrite it to the new truth (the notice fires), and add a
     sibling case with a high threshold (e.g. 80) asserting it still does not —
     so the "below the threshold never warns" behaviour keeps a test.
3. New `Seal.Agent.ContextBudget`:

   ```haskell
   data ContextBudget = ContextBudget
     { cbWindow      :: !Int
     , cbOutputCap   :: !Int
     , cbInputBudget :: !Int
     , cbThreshold   :: !Int
     , cbTailTokens  :: !Int
     } deriving stock (Eq, Show)

   -- | @configured@ is the output cap the caller asks for; today that is
   -- 'Seal.Agent.Loop.defaultMaxTokens'. The config key is behaviour 3's.
   contextBudget :: Text -> Int -> ContextBudget
   ```

   - `cbWindow = modelContextWindow model` (never 0)
   - `cbOutputCap = case modelMaxOutputTokens model of 0 -> configured; n -> min configured n`
   - `cbInputBudget = max 1 (cbWindow - cbOutputCap)`
   - `cbThreshold = max 1 (cbInputBudget * 80 `div` 100)` — **never 0** (a
     threshold of 0 would make rung 0 compact every request; plan gate round 2,
     finding 2)
   - `cbTailTokens = min 20000 (cbWindow `div` 4)`

   Export list: `ContextBudget (..)`, `contextBudget`.

   **Not claimed here:** DoD 10's `max_tokens` config key. WU-0 takes the cap as
   an argument; the key stays behaviour 3's. (Plan gate round 1, finding 11.)

**RED (write first, run, record the failure)**
- `ContextWindowSpec`: `"some-unknown-model"` → 128000;
  `"anthropic/claude-opus-4-8"` → 200000; `""` → 128000; the table cases
  unchanged; the two `0` assertions (`:48`, `:51`) replaced.
- `ContextBudgetSpec`:
  - claude-sonnet-4 (200k), configured 65536 ⇒ cap 64000, input 136000,
    threshold 108800, tail 20000.
  - unknown model (128k), configured 65536 ⇒ cap 65536, input 62464,
    threshold 49971, tail 20000.
  - llama3-8b (8192), configured 65536 ⇒ cap 4096, input 4096, threshold 3276,
    **tail 2048**.
  - glm-5 (1 048 576), configured 65536 ⇒ cap 8192, input 1040384, tail 20000.
  - **degenerate cap**: a model with no output-table entry and `configured`
    ≥ the window (`configured = 200000`, unknown model 128 000) ⇒
    `cbInputBudget == 1`, `cbThreshold == 1`, `cbTailTokens == 20000` — never 0.
  - QuickCheck (with the precondition `0 < configured < cbWindow`):
    `cbWindow > 0`, `cbInputBudget >= 1`, `0 < cbThreshold <= cbInputBudget`,
    `0 < cbTailTokens <= cbWindow`.
- `LoopSpec`: the rewritten unknown-model test (above) — fails before WU-0
  because today the loop does not truncate for an unknown model.
- `SendSpec`: the rewritten unknown-model warning test (above) + its
  below-threshold sibling — the rewrite fails before WU-0 (today it does not
  warn).

**DoD**
- [ ] the RED tests exist and failed before the change
- [ ] `make check` green (`TurnEngine.hs` guard removed; the LoopSpec and
      SendSpec tests rewritten; cabal + `test/Main.hs` wired; `hlint` no hints)

---

## WU-0b — the too-large failure cause (`CauseNamed`)

Depends on: none. File scope: `TurnFailure.hs`, `Health.hs`, its spec, the three
frontend label sites + specs.

**Operator decision (2026-12-22):** the too-large cause lands now, and a
**generic text-carrying failure** is preferred over enumerating one constructor
per condition. So the vocabulary gains **one** constructor whose text is a
Seal-authored label:

```haskell
-- | A failure the harness names itself, by a label from its own table.
-- The text is a harness constant — never a provider message, never a
-- @show e@ (the closed-vocabulary leak defence, TurnFailure.hs:12-31).
| CauseNamed Text
```

- `causeNamedHeadlines :: [(Text, Text)]` — one table of label → headline and
  label → cause-line. First row: `("context-window-exceeded", "the conversation
  is too large for the model")` / cause line `"context window exceeded"`.
- `tooLargeCause :: FailureCause` = `CauseNamed "context-window-exceeded"`.
- `causeWire (CauseNamed t) = "named:" <> t`; `parseCause` reads
  `"named:"` back; an unknown `named:` label stays `CauseNamed` (renders its
  label) so a newer build's label degrades rather than failing.
- `headlineFor`/`renderCause` for `CauseNamed` come from the table; an unknown
  label renders a fixed fallback, never the raw text into a headline position
  it was not authored for — the table lookup is `Map.lookup`, default
  `"the turn failed"`.
- `providerOutcomeOf` (`Health.hs:207`) — a too-large request is **not** a
  provider failure (the provider is healthy); the `isProviderCause` case list
  gets no `CauseNamed` arm (falls to `_ -> False`), and that is asserted.
- Frontend: `renderCauseLabel` (`rows.ts:392`) handles `named:` (strip the
  prefix); `providers.ts:67` and `setup/causes.ts:17` add no key (they key on
  the closed cause enum the UI shows; `named:` falls to the default branch —
  check the switch is not exhaustive-enforced in TS).

**RED**
- `TurnFailureSpec`: `tooLargeCause` wire-round-trips (`causeWire` →
  `parseCause` → the same value); `headlineFor tooLargeCause == "the
  conversation is too large for the model"`; `renderCause tooLargeCause ==
  "context window exceeded"`; an unknown `CauseNamed "x"` round-trips and does
  not crash a headline/render call; `providerOutcomeOf tooLargeCause at ==
  Nothing`.
- A property: `causeWire` then `parseCause` is identity for every constructed
  cause including `CauseNamed`.
- Frontend `rows.test`: a `named:context-window-exceeded` cause renders the
  cause line.

**DoD**
- [ ] RED tests pass; `make check` green (incl. the frontend unit run)

---

## WU-1 — `parseReferenceLine` in `Seal.Tools.OutputLog`

Depends on: none. File scope: `OutputLog.hs`, `OutputLogSpec.hs` (exists, wired).

**Change**

```haskell
parseReferenceLine :: Text -> Maybe (Text, Integer)
```

Accepts `"[output → " <> name <> ", " <> digits <> " bytes]"` with
`isLogFileName name` and `all isDigit digits`; folds digits (no partial `read`);
anything else ⇒ `Nothing`. `referenceLine` and `parseReferenceLine` round-trip.
Add `parseReferenceLine` to the module's export list (`OutputLog.hs:5-13`).

**RED**
- `parseReferenceLine (referenceLine "000012.log" 812345)` `==`
  `Just ("000012.log", 812345)`.
- rejects: `"00012.log"` (5 digits), `"000012.txt"`, `"../000012.log"`, a
  float/negative count, trailing text, empty string.
- QuickCheck: round-trip for a valid name + non-negative Integer; arbitrary
  `Text` never crashes and a `Just (name, _)` always has `isLogFileName name`.

**DoD**
- [ ] RED tests and the property pass; `make check` green

---

## WU-2 — `selectTail` in `Seal.Agent.ContextTruncation`

Depends on: none (takes a token budget). File scope: `ContextTruncation.hs`,
`ContextTruncationSpec.hs`.

**Change**

```haskell
-- | (kept, index the tail starts at). Walks whole turns backwards; never
-- splits a tool-use from its result.
selectTail :: ImageCostModel -> Int -> [Message] -> ([Message], Int)
```

- Walk from the end accumulating tokens; stop before the whole turn that would
  exceed the budget; the index is the count of dropped messages.
- A tool-result at the head of the kept slice pulls its tool-use back
  (`alignToolPair`, `:283`).
- A list that fits ⇒ `(msgs, 0)`.
- Add `selectTail` to the module's export list (`ContextTruncation.hs:8-25`);
  `alignToolPair` stays internal.

**RED**
- fits ⇒ `(msgs, 0)`; budget for the last two of 5 ⇒ `(last 2, 3)`; first kept
  is a tool-result ⇒ its tool-use kept too, index back one.
- QuickCheck: `length kept + idx == length msgs`, `idx <= length msgs`,
  `kept == drop idx msgs`.

**DoD**
- [ ] RED tests pass; `make check` green

---

## WU-3 — `Seal.Agent.ContextPrune`

Depends on: WU-1, WU-2. File scope: new `ContextPrune.hs`, its spec, cabal,
`test/Main.hs`.

**Change**

```haskell
data Prunable = Prunable
  { prMessageIndex :: !Int, prPartIndex :: !Int, prBytes :: !Int
  , prLogName :: !Text, prLogBytes :: !Integer
  } deriving stock (Eq, Show)

pruneToolResults :: ImageCostModel -> ContextBudget -> [Message] -> ([Message], [Prunable])
prunedResultText :: Text -> Text -> Text   -- refLine, logName -> the two-line stub
```

- prunable iff a `TrpText` part's **first line** parses via `parseReferenceLine`
  (fail closed: a part that does not start with one is untouched).
- keeps every other part (the repeat note stays), `is_error`, pairing.
- largest body first, re-measured with `estimateTokenCount` after each prune.
- Export: `Prunable (..)`, `pruneToolResults`, `prunedResultText`.

**RED**
- log-bearing result before the tail ⇒ pruned to the exact two-line stub;
  `is_error` and pairing unchanged; other parts kept.
- no reference line (bypass opcode / plain string) ⇒ untouched.
- reference line not the **first** line ⇒ untouched.
- `[TrpText repeatWarnNote, TrpText "ref\nbody"]` ⇒ note kept, body pruned.
- a result inside the tail ⇒ untouched.
- count + elided bytes reported.
- **DoD 25's second clause** belongs at the loop level (WU-5 (p)): the prune is
  a pure function of the message list and cannot touch a file, so WU-3 asserts
  the *purity* (a type-level fact: `pruneToolResults` has no `IO`), and WU-5
  asserts the on-disk transcript still holds the full body.

**DoD**
- [ ] RED tests pass; `make check` green

---

## WU-4 — `Injection` marker, `checkpointMessage`, `renderFold`, `newestCheckpoint`

Depends on: WU-2, WU-0. File scope: `Injection.hs`, new `ContextCompaction.hs`,
their specs (incl. `InjectionSpec.hs:98` `allInjections`), cabal, `test/Main.hs`.

**Change**

1. `Injection`: new `InCompactionCheckpoint`, with an opening marker
   `"[harness: conversation checkpoint"` and a closing marker
   `"[harness: end conversation checkpoint"`. `classifyInjected` recognises a
   checkpoint **iff** the text starts with the opening marker, contains the
   closing marker, and ends with it (design §2.2 — not a bare prefix). A line
   that merely starts with the prefix is **not** a checkpoint and stays
   `AuthorUser`.

   **`injectionMarker InCompactionCheckpoint` is a complete canonical
   message** — opening line, a placeholder body line, closing line — not the
   bare opening marker. That keeps `InjectionSpec`'s three properties over
   `allInjections` true with no edit to them (`InjectionSpec.hs:31-34`
   round-trip, `:36-38` QuickCheck, `:41` `isHarnessAuthored`); add the
   constructor to `allInjections` (`InjectionSpec.hs:98`).
2. `Seal.Agent.ContextCompaction` (pure):

   ```haskell
   data Checkpoint = Checkpoint { cpSummary :: !Text, cpFolded :: !Int, cpKeptFrom :: !Int }
     deriving stock (Eq, Show)

   checkpointMessage :: Text -> Int -> Message      -- summary, folded -> the 3-line User message
   renderFold        :: [Message] -> Text           -- the summarizer's transcript rendering
   newestCheckpoint  :: [EntryRecord] -> Int -> Maybe Checkpoint
   ```

   - `compactionSystemPrompt :: Text` — the summarizer's system prompt: fold the
     conversation into a checkpoint, **at most 2 000 characters** (under
     `scrubDetail`'s 4 096 cap), keep facts and decisions, preserve the prior
     summary when one is given, write no secrets. Owned here, used by WU-5.
   - `checkpointMessage summary folded` — the three lines, `folded` in the
     header.
   - `renderFold` — `CbText` verbatim; `CbToolUse` input JSON except opcodes in
     `secretOpcodes` (render `{"action","name"}` only); `CbToolResult` text
     (body only); `CbAttachment` as its note; `CbThinking` omitted.
   - `newestCheckpoint entries priorLen` — the last `EKCompaction` whose
     `erMeta` has a string `checkpoint.summary`, an integer `checkpoint.folded`
     and `checkpoint.keptFrom` with `0 <= keptFrom <= priorLen`; `Nothing` for
     a malformed, missing, older-build (empty `erMeta`) or out-of-range entry.

**RED**
- `InjectionSpec` (the three `allInjections` properties stay green
  unchanged): a real checkpoint message classifies as `InCompactionCheckpoint`
  **and** `classifyMessage` returns `AuthorHarness`; a line that starts with
  the opening marker but lacks the closing one is `classifyInjected == Nothing`
  **and** `classifyMessage` → `AuthorUser`.
- `ContextCompactionSpec`:
  - `checkpointMessage "s" 41` renders **exactly the three lines**: the opening
    marker with "41 messages summarized", the summary `s`, and the closing
    line that tells the model to continue from the checkpoint and not repeat
    work it records as done (DoD 16's instruction is asserted, not just the
    count).
  - `compactionSystemPrompt` names the 2 000-character limit and says to
    preserve a prior summary.
  - `renderFold` drops a `SECRET_MANAGE put` input's value; keeps a normal
    tool-use input JSON; omits `CbThinking`.
  - `newestCheckpoint`: none ⇒ `Nothing`; a valid entry ⇒ `Just`; missing
    summary / non-integer folded / `keptFrom > priorLen` / empty `erMeta` ⇒
    `Nothing`; two entries ⇒ the newest.

**DoD**
- [ ] RED tests pass; `make check` green

---

## WU-5 — wire the ladder into `Seal.Agent.Loop`

Depends on: WU-0, WU-0b, WU-1, WU-2, WU-3, WU-4. File scope: `Loop.hs`,
`LoopSpec.hs`.

**Change**

1. **Read the checkpoint at turn start** (`Loop.hs:239`): `itwReadEntries` once,
   `newestCheckpoint entries (length prior)`; carry it in the loop's state. The
   request view becomes `checkpointMessage (cpSummary cp) (cpFolded cp) : drop
   (cpKeptFrom cp) prior` (plus the new user message). No valid entry ⇒ the
   full history, unchanged.
2. **Budget — the system+tools term is kept.** (Plan gate round 3, finding 2.)
   Today `needsTruncation` compares `estimateTokenCount imageCost (aeSystem env)
   msgs tools` against `window − cap`, and the messages budget passed to
   `truncateMessages` subtracts the system prompt and the tool definitions
   (`Loop.hs:405-413`). `cbInputBudget` subtracts neither, so WU-5 restores the
   term:

   ```haskell
   budget   = contextBudget modelText defaultMaxTokens
   overhead = estimateTokenCount imageCost (aeSystem env) [] tools
   msgBudget = max 1 (cbInputBudget budget - overhead)   -- what the messages may use
   ```

   `crMaxTokens = cbOutputCap budget`. The **rung-0 gate** is the full request:
   `overhead + estimateTokenCount imageCost Nothing msgs [] <= cbInputBudget
   budget` (or ≤ `cbThreshold` for the pre-threshold gate — one number, `gate =
   cbThreshold`); every rung measures **messages against `msgBudget`**.

3. **The ladder** in `goWithRetry`, before `req0`:
   - rung 0 — `overhead + estimate(msgs) <= cbThreshold` ⇒ as-is;
   - rung 1 — `pruneToolResults … msgBudget`; re-measure messages vs `msgBudget`;
   - rung 2 — `summarize` (below); re-measure;
   - rung 3 — `truncateMessages` against `msgBudget`; re-measure;
   - `overhead + estimate(msgs) > cbInputBudget` still ⇒ **fail the turn** with
     `ProviderFailed tooLargeCause (Just detail)` — no request sent (WU-0b).

   **The ladder's indices are conversation-absolute.** (Plan gate round 3,
   finding 5.) `selectTail` is given the **full on-disk `conv`**, not the
   checkpoint view, so `keptFrom` is an index into `conv`; the entry stores
   `keptFrom` and `folded = keptFrom - cpKeptFrom` (absolute), and the request
   view is built from the same absolute index. A second crossing therefore
   stores absolute indices too.
4. **`goSummary` — the summarizer call, spelled out.** (Plan gate round 1,
   finding 6.) Lives in `Loop.hs` beside `goWithRetry` (the helpers are
   module-local). For `attempt = 0 .. aeMaxModelRetries`:
   - **fresh accumulator per attempt**: `writeIORef eventsRef []` **before**
     each attempt; `smText` is read from the events of the attempt that
     succeeded only;
   - a **fresh `progressRef`** per call; `crTools = []`, `crToolChoice =
     ToolNone`, `crSystem = Just compactionSystemPrompt`, `crMaxTokens` ≤ the
     output cap, one `User` message (prior summary section, then the slice);
   - the call is `race abortPoll (race (runStreamWatchdog (aeStreamTimeout env)
     progressRef) (streamComplete p req onEvent))` — the watchdog config is
     `aeStreamTimeout`, the same one the main request uses;
   - **retry decision table**: a transient `Left` (via `isTransientError`) and
     `attempt < max` ⇒ `logRetryAttempt (aeLogPath env) (attempt+1) max reason
     (backoffDelayMs (aeRetryBaseDelayMs env) (attempt+1))`, wait, retry. A
     watchdog kill, an abort, a non-transient error (`401`, decode) ⇒ **no**
     retry. An abort stops the turn.
   - **the prompt**: `compactionSystemPrompt` (owned by WU-4) tells the model to
     write ≤ 2 000 characters and to preserve the prior summary; a summary that
     still exceeds `cbThreshold` is shortened (RED (g)), and the stored text is
     asserted to contain no `(cut)`.
   - **a blank summary is a failure**: after reassembly, a summary that is
     empty or whitespace-only (`T.null (T.strip t)`) is treated exactly like a
     `Left` — rung 3, no `EKCompaction` entry, WARN logged. (Otherwise a 200-OK
     stream with no text would store `summary = ""` and the next turn would
     open with an empty checkpoint.)
   - reassemble `StreamTextChunk`s, `scrubDetail (Just [])`, shorten to fit
     `cbThreshold` if needed; write the `EKCompaction` entry
     (`checkpoint.summary`, `checkpoint.folded = keptFrom - cpKeptFrom`,
     `checkpoint.keptFrom`) with `itwRecordAndAck` (full `conv`) + `aeOnEntry`.
5. **The writer always receives the full `conv`**.

**RED (LoopSpec, `ScriptProvider`)**
- (a) threshold + prunable result ⇒ no summary call, request fits.
- (b) no prunable result ⇒ one summary call; checkpoint message in
  `crMessages`, tail verbatim after it; summary reassembled from
  `StreamTextChunk`.
- (c) `EKCompaction` entry written with `checkpoint.summary`, `folded`,
  `keptFrom`; `erConvLen == length conv`.
- (d) the writer received the full conversation (nothing appended).
- (e) next turn reads the entry and requests checkpoint + tail; no pre-summary
  message; no second summary call.
- (f) a summarizer failure falls to drop-oldest and the turn completes —
  including an **empty or whitespace-only** summary (no entry written).
- (g) a summary over budget is shortened.
- (h) a secret-bearing turn ⇒ redacted body in `crMessages`, the `put` input
  not in the fold, no secret in `erMeta`.
- (i) cannot-fit after the last rung ⇒ the turn fails with `tooLargeCause` and
  **no** request sent (assert the failure cause is `CauseNamed
  "context-window-exceeded"`).
- (j) a stalling summarizer is killed by the watchdog and the turn continues
  (drop-oldest); an aborted summarizer stops the turn.
- (k) a mid-stream summarizer failure then success yields only the retry's
  text (fresh accumulator).
- (l) a transient summarizer failure logs a retry attempt; a 401 does not
  retry.
- (m) a second crossing folds the prior summary forward (the summarizer's
  message carries the prior summary and the new slice).
- (n) no valid checkpoint (malformed / out-of-range `keptFrom`) ⇒ full history,
  no crash.
- (o) a turn with a large system prompt + many tool definitions still fits the
  **full** budget: the request the provider receives satisfies
  `estimateTokenCount imageCost (aeSystem env) (crMessages req) (crTools req) <=
  cbInputBudget budget` after rung 3 (the `msgBudget` arithmetic is exercised,
  not only the message-only estimate).
- (p) **DoD 27 at the loop level**: after a turn whose request was pruned,
  `itwReadConversation` still returns the full tool-result body (nothing was
  rewritten on disk).
- (q) a **second** crossing: the second `EKCompaction` entry's `keptFrom` and
  `folded` are absolute (`folded = keptFrom − cpKeptFrom`), and the next request
  is `checkpointMessage … : drop keptFrom conv`.

**Three commits, each green on its own** (plan gate round 2, finding 9 — WU-5
is the riskiest unit):
1. the turn-start `itwReadEntries` + `newestCheckpoint` + the checkpoint view;
2. the budget (`contextBudget`) + rung 1 (prune) + rung 3 (`truncateMessages`);
3. the summarize rung (`goSummary`) + the fail-when-cannot-fit rung (WU-0b's
   cause).

Export list: `Seal.Agent.Loop`'s existing exports are unchanged (`goSummary`
and the ladder helpers are module-local, beside `goWithRetry`).

**DoD**
- [ ] all RED tests pass; `make check` green

---

## WU-6 — reconstruct the compaction payload (all three arms)

Depends on: WU-5 (the payload shape exists in practice). File scope:
`Reconstruct.hs`, `ReconstructSpec.hs`.

**Change** — in the `EKCompaction` arms `:145`, `:370`, `:473`, build
`object ["compaction" .= object ["summary" .= …, "folded" .= …, "keptFrom" .= …]]`
from `erMeta` (an entry with no `checkpoint.*` stays `Null` as today).

**RED**
- an `EKCompaction` with `checkpoint.*` reconstructs to the compaction payload
  in `reconstruct`, `reconstructStreaming` **and** `reconstructStreamingPage`.
- an `EKCompaction` with empty `erMeta` (an older build's entry) stays `Null`.
- `foldEntryPrefix` still includes the entry at its cursor.

**DoD**
- [ ] RED tests pass; `make check` green

---

## WU-7 — gateway passes the compaction payload

Depends on: WU-6. File scope: `Gateway/Transcript.hs`, `TranscriptSpec.hs`.

**Change** — add `passthrough (k "compaction")` to `rewritePayload`'s `Request`
branch (`:976-1010`). The entry has no `harness` key and is not `Null` once
WU-6 lands, so `reconEntryToFrontend` keeps it.

**RED**
- the compaction payload reaches the wire with `summary`/`folded`/`keptFrom`
  intact.
- an `EKCompaction` is not dropped by the entry filter.

**DoD**
- [ ] RED tests pass; `make check` green

---

## WU-8 — the frontend compaction row

Depends on: WU-7. File scope: `messages.ts`, `rows.ts`, `render.ts` + their
three specs.

**Change** (plan gate round 1, finding 2 — the row is built in `messages.ts`)
- widen `PreambleRow['what']` (`messages.ts:136`) to include `'compaction'`
  (the field is **optional**, so `turns.test.ts:30` / `render.test.ts:32`
  literals still compile).
- `messages.ts`: a `toRow` branch — an entry whose payload carries a
  `compaction` object yields a `PreambleRow`:
  - title `Conversation checkpoint — N messages summarized` (`N` = `folded`);
  - summary — first line of the summary; body — the full summary; `mono: false`;
  - **no `forkAt`**;
  - fail closed: a missing string summary or a non-integer count ⇒ **no row**.
- `rows.ts:processEntry` — carry the compaction payload through as a `Message`
  (the branch beside `failure :458` and `commandNote :485`), so `toRow` sees
  it; do **not** build a `PreambleRow` there.
- `render.ts:209` — the `what` switch has two identical arms; leave the
  `minLevel` as `everything` for `'compaction'`, and say so in a comment (the
  body opens at the last detail position, like the other preambles).

**RED**
- a compaction payload yields the preamble row (`what: 'compaction'`, the count
  in the title, body = summary, no `forkAt`).
- a malformed payload (missing summary / non-integer folded) yields **no** row.
- `render.test`: emitted at every detail position.
- the summary renders as text, not HTML.

**DoD**
- [ ] RED tests pass; `npm test` + `tsc` clean; `make check` green

---

## WU-9 — verification, learnings, handoff

Depends on: all. File scope: docs only.

- `make check` full gate; `make e2e` for the live path.
- **A human must run the change** before the PR is ready: at least one live
  session that crosses the threshold — see the marker, the summary, and the
  model continuing from it. Record it in the PR's *How this was verified*.
- `self-reflect` learnings doc; handoff; `docs/context/active-plan.md` +
  `docs/context/execution-state.md`.

**DoD**
- [ ] `make check` green; e2e for the compaction path green
- [ ] the human run recorded in the PR's *How this was verified*

---

## Done-when → plan item

| Requirement | Covered by |
|---|---|
| 16. 80% of input budget, model-written summary, tail verbatim, continue instruction | WU-0 (threshold/tail) → WU-2 (`selectTail`) → WU-4 (`checkpointMessage`) → WU-5 (rung 2) |
| 17. marker in the transcript, summary readable | WU-5 (entry) → WU-6 (reconstruct) → WU-7 (passthrough) → WU-8 (row) |
| 18. full pre-compaction history on disk | WU-5 (writer gets the full list; `newLen == 0`) |
| 19. next turn starts from the same checkpoint, not re-sent, not re-summarized | WU-4 (`newestCheckpoint`) → WU-5 (turn-start read; fold from `cpKeptFrom` forward) |
| 20. failure → drop-oldest; over-large summary shortened | WU-5 (rung 3 fallback; shorten) |
| 23. prune to reference line + sentence, re-measure before summary | WU-1 → WU-3 → WU-5 (rung 1) |
| 24. fits after pruning ⇒ no summary call | WU-5 (rung order) |
| 25. error flag + pairing kept; log complete | WU-3 (purity) → WU-5 (p: on-disk transcript unchanged) |
| 26. five bypass opcodes never pruned | WU-1 + WU-3 |
| 27. pruning changes the request only | WU-3 + WU-5 (d) + WU-5 (p) |
| 12 (the distinct too-large cause) | WU-0b → WU-5 (i) |
| 6 (window for every model, bare-id) | WU-0 |
| 7 (never over budget) | WU-5 (i) fails rather than sends + WU-5 (o) the full-estimate budget arithmetic |

---

## Stated degradations (no unit to build — asserted as *unchanged behaviour*)

| Degradation | Where | Assertion |
|---|---|---|
| An unacknowledged checkpoint entry is ignored | design §3.2 | WU-4 (`newestCheckpoint` ⇒ `Nothing`) + WU-5 (n) |
| A malformed compaction payload renders no row | design §3.2 | WU-8 fail-closed test |
| An older build's `EKCompaction` (empty `erMeta`) is invisible | design §3.1 | WU-6 (`Null` payload) + WU-4 |
| A summarizer failure never fails the turn | DoD 20 | WU-5 (f) |

---

## Verification

- `make check` after every unit (build + test + lint + frontend unit + lint)
- `make e2e` in WU-9
- **manual**: run the gateway, drive a session past the threshold, confirm the
  checkpoint row, the summary text, and a follow-up turn that continues from
  it.

## Rollback

Single revert of the unit commits. The new transcript `erMeta` shape rides an
entry kind that already exists and an older build already treats as an
absolute-cursor entry with a `Null` payload (`Branch.hs:57-70`,
`Reconstruct.hs:145`) — so a downgraded build shows today's invisible entry,
and WU-4's empty-`erMeta` test covers that path. The new `CauseNamed` wire tag
`named:…` degrades to `CauseOther` on an older build's `parseCause` (`:302`) —
forward-compatible by construction. No data migration.

## Dependencies to note

- **Behaviour 3 of the same baseline is not built on this branch.** WU-0
  implements its DoD 6 and 7 as the prerequisite this design consumes; it
  deliberately does **not** claim DoD 10 (the `max_tokens` config key) — the cap
  is an argument. If behaviour 3 lands first, WU-0 collapses to consuming its
  `contextBudget`; otherwise behaviour 3 rebases on WU-0.
- WU-0b is the operator's decision of 2026-12-22: the distinct too-large cause
  lands now, as one generic `CauseNamed Text` constructor rather than one
  constructor per condition.

## Gate status

Plan Review Gate: **iteration limit reached (3 of 3)** — Scope & Alignment PASS
(rounds 2 and 3), Feasibility and Completeness FAIL on 5 findings at round 3,
all applied in rev 4. Presented to the operator under the gate's escalation
rule. Records: `2026-12-22-context-compaction-plan-gate-round{1,2,3}.md`.
