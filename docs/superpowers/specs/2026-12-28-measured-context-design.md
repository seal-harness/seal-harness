# Context use is measured, not guessed — Design (rev 2)

**Requirements**: `docs/superpowers/requirements/2026-12-28-measured-context-requirements.md`
(approved 2026-12-28).
**Branch**: `fix/context-window-prompt`
**Scope**: the "does the next request fit the model's context window" decision is
anchored on the provider-reported token count, and the estimator stops counting
content the provider's encoder drops.

## 1. What is wrong today

`goWithRetry` (`src/Seal/Agent/Loop.hs:428`) computes, on every iteration:

```haskell
totalEstimate = estimateTokenCount imageCost (aeSystem env) view0 tools
due = modelContextWindow modelText > 0 && isJust (compactionDue cfg totalEstimate)
```

`estimateTokenCount` (`Seal.Agent.ContextUsage`) sums `chars / 4` over the system
prompt, the tool definitions, and every content block of every message —
including `CbThinking`. Two independent errors follow:

1. **It counts what is not sent.** `Seal.Providers.OpenRouter.msgOpenAi` maps a
   message to `Chat.Assistant` with text and tool calls only; its module header
   says so: *"CbThinking blocks are dropped (no OpenAI equivalent)"*.
   `ollama-cloud`, `openrouter`, `openai` and every named instance use that
   encoder. Only `Anthropic.encBlock` and `Ollama.encMsg` put thinking on the
   wire.
2. **It re-derives the whole conversation every iteration** instead of starting
   from the count the provider already gave us.

Measured on session `20261228-153132-412` (141 request→response pairs):

| figure at the request that triggered | tokens |
|---|---|
| `estimateTokenCount` (includes 571,956 of thinking) | 803,989 |
| the same, thinking excluded | 232,033 |
| the provider's recorded `uInput` | 263,851 |
| the trigger (85% of 1,000,000 − 65,536) | 794,294 |

`803,989 ≥ 794,294` → `due` → the choice prompt → 120 s timeout →
`noticeNoChoice`. The session stopped at 26% of its window.

A pre-existing inconsistency this design also fixes: `planRequest`'s doc says
"the loop and the analysis both call the compaction planner, so the numbers
cannot drift", but the loop never calls it — it has its own inline copy at
`Loop.hs:438-441`. §2.3 makes the loop call `planRequest`, which is what makes
Done-when 6 true.

## 2. The measurement: an anchor plus an estimated delta

The provider's `uInput` for a request is an exact count of everything it
received — system, tools, messages, and the origin/`closeOpenToolCalls`
rendering. It is already stored on every response: `erUsage` on the `EKResponse`
entry (`Seal.Agent.Loop.handleResponse`), and read for the status bar by
`Seal.Gateway.Transcript.lastNonZeroUsageTokens`.

The change: the figure compared against `compactionDue` becomes

```
anchorTokens + estimateTokenCount (delta only)
```

where the delta is the messages appended since the anchored request.

Measured on the incident session, anchoring on the previous request's `uInput`
and estimating only the messages appended since (thinking excluded):

| anchor age (requests) | median error | p90 | worst |
|---|---|---|---|
| 1 | **0.09 %** | 0.46 % | 3.29 % |
| 10 | 0.99 % | 3.20 % | 10.57 % |
| 100 | 8.06 % | 9.98 % | 11.03 % |

So the anchor must be **refreshed on every response**, not just per turn: the
loop already has the response's `rsUsage` in hand at `handleResponse`
(`Loop.hs:890`).

### 2.1 The type

In `Seal.Agent.ContextCompaction` (pure, no IO), beside `RequestPlan`:

```haskell
-- | A token count the provider itself reported, and the request shape it was
-- measured on.  Usable only for that shape: the provider, model, system
-- prompt, tool set and checkpoint must all be unchanged since, and the message
-- it covered must still be in the conversation.
data ContextAnchor = ContextAnchor
  { caTokens   :: !Int               -- ^ the provider's reported input (uInput)
  , caFrom     :: !Int               -- ^ conversation index the next message starts at
  , caProvider :: !Text
  , caModel    :: !ModelId
  , caSystem   :: !(Maybe Text)
  , caTools    :: ![ToolDefinition]
  , caKeptFrom :: !(Maybe Int)       -- ^ the checkpoint in view when measured, if any
  } deriving stock (Eq, Show)

-- | What an anchor still covers: the token count, and where its delta starts.
-- A record, not a pair: @ContextOccupancy@ in 'ContextUsage' exists precisely
-- because two same-typed positional arguments can be transposed silently.
data AnchorCover = AnchorCover
  { acTokens :: !Int
  , acFrom   :: !Int
  } deriving stock (Eq, Show)

-- | The part of an anchor that is about this request: 'Nothing' when it does
-- not describe it.
anchorFor
  :: ContextAnchor -> Text -> ModelId -> Maybe Text -> [ToolDefinition]
  -> Maybe Int            -- ^ the checkpoint in view now, if any (its keptFrom)
  -> Int                  -- ^ the conversation length now
  -> Maybe AnchorCover
```

`anchorFor` is `Just` iff all seven of these hold — anything else is a
different request and the measurement does not describe it:

- `caProvider` equals the provider label now, `caModel` the model,
  `caSystem` the system prompt, `caTools` the tool set (the request shape);
- `caKeptFrom` equals the `keptFrom` of the checkpoint in view now — both
  `Nothing`, or the same checkpoint. A compaction after the measurement
  changes it (or introduces one), and is rejected;
- `0 <= caFrom <= convLen` — the measured prefix still exists.

The delta is `drop (acFrom cover) msgs` over the **conversation**, not the view:
`acFrom` is the count of conversation messages the measured request carried,
and the provider's count covered the whole request view (checkpoint message plus
tail, when one was in view). Anything appended after that index is the delta.
Under a stable checkpoint this is exact; a compaction is rejected by the
`caKeptFrom` check.

Known small under-count: `closeOpenToolCalls` may insert one synthetic result
message into the outgoing request (`ToolPairing.hs:49-53`) that the conversation
does not contain, so the delta omits it. It happens only when a turn ended with
an unanswered tool call, and the next request's own measurement corrects it.

### 2.2 Whether a count is a measurement

A response is a usable anchor only when its **`uInput`** is positive. Not
`uIn + uOut > 0` — that is what `lastNonZeroUsageTokens`
(`Gateway/Transcript.hs:1235`) tests for the status bar, and `Usage 0 500`
(which Ollama's `prompt_eval_count .!= 0` can produce, `Ollama.hs:212`) would
then yield an anchor of 0 tokens, making every request look empty and the
question unreachable forever. The predicate is:

```haskell
-- | A reported input count is a measurement when it is positive.  Zero is the
-- local Ollama path ending a stream without a usage frame (see
-- 'lastNonZeroUsageTokens'); a response that only reported output tokens tells
-- us nothing about the input.
isMeasurement :: Usage -> Bool
isMeasurement u = uInput u > 0
```

Used at both the seed and the refresh; a non-measurement leaves the previous
anchor alone.

### 2.3 `planRequest` and the loop

`planRequest` (`ContextCompaction.hs:277`) gains the anchor, and the loop calls
it instead of computing the estimate inline:

```haskell
planRequest :: TokenCost -> Text -> Text -> Maybe Text -> [Message]
            -> [ToolDefinition] -> Int -> Maybe ContextAnchor -> RequestPlan
```

(`provider` is new: the anchor is keyed on it.)

```haskell
totalEstimate = case anchorFor ... of
  Just cover ->
    acTokens cover
      + estimateTokenCount cost Nothing (drop (acFrom cover) msgs) []
  Nothing ->
    estimateTokenCount cost mSystem msgs tools
```

The delta excludes the system prompt and the tool definitions on purpose — the
anchor already covers them, and `anchorFor` is what makes that sound.

`RequestPlan` gains `rpAnchored :: !Bool` so the analysis can say which rows
were measured and which were estimated. `rpEstimate` keeps its meaning (the
figure the decision compared).

The loop's change: `goWithRetry` (`Loop.hs:438-443`) replaces

```haskell
totalEstimate = estimateTokenCount imageCost (aeSystem env) view0 tools
due = modelContextWindow modelText > 0 && isJust (compactionDue cfg totalEstimate)
```

with a `planRequest` call over `view0` and the anchor, and reads `rpTruncate`
and `rpEstimate`. `estimate'` in the after-compaction check (`Loop.hs:482`)
stays a from-scratch `estimateTokenCount` — the anchor has just been cleared,
so there is nothing to anchor on.

## 3. The estimator counts only what is sent

### 3.1 One type for both costs

`estimateTokenCount` takes an `ImageCostModel` today. Replace that argument
with a record carrying both encoders' facts:

```haskell
-- | What a provider's request encoder charges our content in tokens: how an
-- image is counted, and whether 'CbThinking' reaches the wire at all.
data TokenCost = TokenCost
  { _tokenCost_image    :: !ImageCostModel
  , _tokenCost_thinking :: !Bool
  } deriving stock (Eq, Show)

tokenCostFor :: Text -> Text -> TokenCost   -- provider label, model id
```

`estimateTokenCount :: TokenCost -> Maybe Text -> [Message] -> [ToolDefinition] -> Int`,
and `blockTokens' (CbThinking t) = if _tokenCost_thinking cost then textTokens t else 0`.

`imageCostModelFor` stays as it is (a model-prefix/provider lookup).
`tokenCostFor` calls it and adds the thinking flag from a **label table of
literals** in the same module — `thinkingOnWireFor :: Text -> Bool`, matched
case-insensitively like `imageCostModelFor`'s provider clause:

| label | thinking on the wire |
|---|---|
| `anthropic` | yes (sent as a thinking block, `Anthropic.encBlock`) |
| `ollama` | yes (sent as `"thinking"`, `Ollama.encMsg`) |
| `ollama-cloud`, `openrouter`, `openai`, `openai-compatible` | no (`OpenRouter.msgOpenAi`) |
| anything else (a named instance) | yes — over-count rather than under-count |

It is spelled as literals rather than through `Seal.Providers.Registry` because
`ContextUsage` is an `ioFreeModules` module (`CapabilityScopingAnalyzeSpec`) and
`Registry` imports `Network` / `Seal.Security`.

### 3.2 Where the loop's fact comes from

The encoder is the truth, so the loop asks the client, not the label:

```haskell
class Provider p where
  ...
  -- | Whether this provider's request encoder sends 'CbThinking' blocks on
  -- replay.  'True' is the safe default: counting content that is in fact
  -- dropped over-estimates (an early prompt), while not counting content that
  -- is sent under-estimates (a request that cannot fit).  A named instance
  -- cannot be misclassified because it is the actual client that answers.
  replaysThinking :: p -> Bool
  replaysThinking _ = True

-- | 'replaysThinking' through the existential, named like 'completeSome' and
-- 'listSome'.
replaysThinkingSome :: SomeProvider -> Bool
replaysThinkingSome (SomeProvider p) = replaysThinking p
```

`instance Provider OpenRouter` overrides it to `False` — the one encoder that
drops thinking (`OpenRouter.hs:192`, `msgOpenAi`). `Anthropic` and `Ollama`
inherit `True`. Every existing test provider inherits the default, so no
instance changes.

The loop builds `TokenCost (imageCostModelFor label model) (replaysThinkingSome (aeProvider env))`.

### 3.3 A guard test ties the two

`thinkingOnWireFor` (label table, analyze path) and `replaysThinking` (client,
loop path) are two answers to one question, so one test constructs a client per
`KnownProvider` (no network — `mkAnthropic`/`mkOllama`/`mkOpenRouter` pure, `Manager`
from `newManager`) and asserts the class method equals the table for every
`providerLabel`. A named instance is a label the table does not know → `True`,
which is the class default; documented as the analyze caveat (§5).

## 4. The loop: seed, refresh, invalidate

`TurnLatches` (`Loop.hs:244`) already carries the per-turn latches; add the
anchor there:

```haskell
data TurnLatches = TurnLatches
  { tlWarned :: !(IORef Bool)
  , tlChoice :: !(IORef (Maybe ChoiceOutcome))
  , tlAnchor :: !(IORef (Maybe ContextAnchor))
  }
```

- **Seed at turn start** from the entries the loop already reads
  (`entries <- liftIO (itwReadEntries ...)`, `Loop.hs:266`), with a pure
  `newestAnchor :: [EntryRecord] -> Maybe ContextAnchor` in `ContextCompaction`:
  - walk the entries in reverse; stop at the first `EKCompaction` (a compaction
    invalidates every older anchor);
  - take the newest `EKResponse` whose usage `isMeasurement` — `uInput > 0` (§2.2);
  - its `caFrom = erConvLen - 1` (the response's `convLen` counts the assistant
    reply it appended, `Loop.hs:898-902`);
  - `caProvider`/`caModel`/`caSystem`/`caTools` from the `effectiveEnvelope` at
    that entry (`Seal.Transcript.Entries`), `caKeptFrom` from the newest
    checkpoint at that point (or `Nothing` if none — a response after an
    `EKCompaction` is taken only if the checkpoint's `keptFrom` matches).
- **Refresh after every response**: in `handleResponse`, when
  `isMeasurement (rsUsage resp)`, write
  `Just (ContextAnchor (uInput (rsUsage resp)) (length msgs) label model
  system tools (cpKeptFrom <$> mCheckpoint))` — `length msgs` is the conversation
  length the request carried (the assistant reply is not in `msgs`). A
  non-measurement leaves the previous anchor in place.
- **Invalidate on compaction**: when `compactConversation` returns a new
  checkpoint, write `Nothing` so the next iteration estimates from scratch and
  the next response re-anchors.
- **Use** at the `due` site: hand the `IORef`'s content to `planRequest`;
  `anchorFor` rejects it on any mismatch (provider, model, system, tools,
  checkpoint, range).

The decision keeps the same shape — `compactionDue cfg totalEstimate` — with
`totalEstimate` now the anchored figure, and the threshold is untouched.

## 5. `seal analyze`

`Seal.Analyze.Context.truncReplay` (`Context.hs:262`) walks the request entries
and calls `planRequest` per request. It derives the anchor the same way as the
loop, but purely: as it walks `[(EntryRecord, Envelope)]` in order, remember the
last response anchor (reset on `EKCompaction`), and pass it to `planRequest`. A
request whose envelope differs from the anchor's gets `Nothing` from `anchorFor`
— the same rule the loop applies. `CalibRow` gains `crAnchored :: !Bool`.

The calibration's `crEstimate` stays the **from-scratch** estimate
(`Context.hs:300` recomputes it over `rpSend`), because that is what the
calibration measures: the loop's estimator against the provider's count. It is
not the decision figure and is not anchored — anchoring it would make the ratio
~1.0 by construction and the column meaningless. The `crAnchored` flag says
whether the decision for that row used an anchor; `crFull` is the figure the
decision compared.

Caveat: a **named** provider instance in `analyze` is a label the table does not
know (§3.1), so it over-counts when it is in fact a native Ollama instance (and
is exact for the OpenAI-compatible kind, the common one). The loop — where the
trigger actually fires — is exact for every instance, because it asks the
client. Resolving an instance in analyze would mean loading the runtime config
and mapping the name through `Registry.instanceKind`, which is IO the analysis
must not do.

## 6. Text the change touches

- The `seal analyze` §9 share line — `"thinking is N% of the estimate — a kind
  the estimate counts that the provider path may drop"`
  (`Render.hs:334`) — is emitted only when thinking is **counted** (its
  `KindRow` estimate is non-zero) and the provider **drops** it. `ContextResult`
  gains `ctxThinkingSent :: !Bool` (computed in `analyseContext` from
  `_tokenCost_thinking`), which is what `contextSection` reads; the renderer has
  no provider label of its own. With the fix an `ollama-cloud` session shows no
  thinking share; an Anthropic session shows the share without the "may drop"
  clause, because it is sent.
- No user-facing copy changes in the loop: the question, the notices and the
  every-turn warning are the same words, raised at the same threshold.

## 7. Tests (TDD, written first)

1. `ContextUsageSpec`: `estimateTokenCount` with `_tokenCost_thinking = False`
   returns 0 for a `CbThinking` block and the unchanged count for every other
   block; with `True` it is the old count.
2. `ContextUsageSpec`: `tokenCostFor` / `thinkingOnWireFor` map the six built-in
   labels (`anthropic`/`ollama` → counted; `ollama-cloud`/`openrouter`/`openai`/
   `openai-compatible` → not; unknown → counted), case-insensitively.
3. `ContextCompactionSpec`: `anchorFor` returns `Nothing` for a provider, model,
   system or tool-set mismatch, for a changed or new checkpoint
   (`caKeptFrom`), and for `caFrom` outside `[0, convLen]`; `Just cover` else
   (QuickCheck: any accepted cover has `0 <= acFrom <= convLen`).
4. `ContextCompactionSpec`: `planRequest` with an anchor computes
   `acTokens + estimate(drop acFrom msgs, no system, no tools)` — pinned against
   a hand-computed example.
5. `ContextCompactionSpec`: `newestAnchor` ignores a `Usage 0 500` response
   (`isMeasurement` is on `uInput`), ignores a response whose `uInput` is 0,
   stops at the newest `EKCompaction`, and carries the envelope + checkpoint of
   that entry.
6. `ContextCompactionSpec`: a `RequestPlan` for the incident's shape (a 570k
   thinking block, a 1M window, 260k of real content, an anchor of 263,851) is
   **not** due; the same conversation on an Anthropic provider (thinking
   counted) **is** due at the same token total.
7. `Analyze/ContextSpec`: `truncReplay` anchors on the previous response when
   the envelope matches, reports `crTruncated = False` for a request the old
   arithmetic would have truncated, and `crAnchored = True`; `crEstimate` stays
   the from-scratch figure.
8. `LoopSpec`: a turn whose provider reports `Usage 260000 500` is not prompted
   even though the estimator would say 800k; a second response in the same turn
   refreshes the anchor; a `Usage 0 500` response leaves the previous anchor.
9. `LoopSpec`: a compaction clears the anchor (the next request estimates from
   scratch).
10. `ProviderSpec` (new or existing): `replaysThinkingSome` is `False` for the
    OpenRouter client and agrees with `thinkingOnWireFor` for every
    `KnownProvider` label.

## 8. Files touched

| File | Change |
|---|---|
| `src/Seal/Agent/ContextUsage.hs` | `TokenCost`, `tokenCostFor`, `thinkingOnWireFor`, `estimateTokenCount` takes it |
| `src/Seal/Providers/Class.hs` | `replaysThinking`, `replaysThinkingSome` |
| `src/Seal/Providers/OpenRouter.hs` | `replaysThinking _ = False` |
| `src/Seal/Agent/ContextCompaction.hs` | `ContextAnchor`, `AnchorCover`, `anchorFor`, `newestAnchor`, `isMeasurement`, `planRequest` (provider + anchor), `rpAnchored` |
| `src/Seal/Agent/Loop.hs` | `tlAnchor`, seed/refresh/invalidate, `due` via `planRequest` |
| `src/Seal/Analyze/Context.hs` | anchor the replay, `crAnchored`, `ctxThinkingSent` |
| `src/Seal/Analyze/Types.hs`, `Analyse.hs`, `Render.hs` | the share line, the anchored flag |
| `test/Seal/Agent/ContextUsageSpec.hs` | 12 call sites move to `TokenCost`; tests 1, 2 |
| `test/Seal/Agent/ContextCompactionSpec.hs`, `LoopSpec.hs`, `Analyze/ContextSpec.hs`, `Analyze/RenderSpec.hs` | tests 3–10 |

## 9. Risks

| Risk | Mitigation |
|---|---|
| A stale anchor (old measurement, new content) under-counts | `anchorFor` rejects on provider/model/system/tools/checkpoint/range; refreshed every response (measured: 0.09 % at age 1, 8 % at age 100) |
| A zero-input anchor collapses the estimate to 0 and the question never fires | `isMeasurement` is `uInput > 0`, at seed and refresh; test 5, 8 |
| The from-scratch estimate under-counts (232k vs 264k, 88 %) | only used with no anchor; the threshold leaves 15 % headroom and the provider's prompt-too-long path still exists |
| A named instance in `analyze` over-counts (table default) | documented §5; the loop (where the trigger fires) asks the client |
| The loop and analyze drift | both call `planRequest`; a guard test asserts the loop calls it too |
| `Provider` class gains a method | default `True` keeps every existing instance and test provider compiling |
| A provider under-reports `uInput` | the provider enforces its own window; an under-counted request that does not fit gets a prompt-too-long error, the existing overflow path. Recorded as a trust assumption, not a new defense |

## 10. Design-gate triage (round 1)

Five reviewers each hit the 1200 s cap before emitting a verdict line; their
partial findings were harvested from their transcripts and verified against the
code:

| # | Finding | Reviewer | Bucket | Action |
|---|---|---|---|---|
| 1 | The loop doesn't call `planRequest` (`Loop.hs:438-441` inline); two copies drift | Architect | IN SCOPE | §2.3 — the loop calls `planRequest` |
| 2 | `keptFrom > caFrom` is a heuristic; a new compaction with a smaller `keptFrom` survives | Architect, CTO | IN SCOPE | `caKeptFrom` exact equality (§2.1) |
| 3 | `uIn + uOut > 0` makes `Usage 0 500` an anchor of 0; refresh writes unconditionally | Security | IN SCOPE | `isMeasurement` on `uInput` (§2.2) |
| 4 | `Maybe (Int, Int)` is the transposable pair `ContextOccupancy` exists to avoid | Designer | IN SCOPE | `AnchorCover` record (§2.1) |
| 5 | `crEstimate` is from-scratch (`Context.hs:300`), not the compared figure; "ratio collapses" is false | Designer | IN SCOPE | §5 — calibration keeps the from-scratch estimate |
| 6 | Render cannot know "thinking counted / provider drops it" | Designer | IN SCOPE | `ctxThinkingSent` on `ContextResult` (§6) |
| 7 | `parseProvider` would pull `Registry` (IO) into `ContextUsage` (an ioFree module) | Architect | IN SCOPE | literal table in `ContextUsage` (§3.1) |
| 8 | Eliminator naming/location vs `completeSome`/`listSome` | Designer | IN SCOPE | `replaysThinkingSome` in `Class.hs` (§3.2) |
| 9 | Provider not keyed in the anchor; a `/model` provider switch changes the cost | Architect | IN SCOPE | `caProvider` (§2.1) |
| 10 | 12 `ContextUsageSpec` call sites + signature changes | CTO | IN SCOPE | §8 |
| 11 | A provider under-reporting `uInput` defeats the guard | Security | PRE-EXISTING | trust assumption recorded (§9) |
| 12 | `closeOpenToolCalls` inserts a message the delta misses | Architect | PRE-EXISTING | noted (§2.1) |

## 11. Done-when mapping

1, 2, 3 → tests 1, 2, 4, 5, 8; 4 → tests 3, 9; 5 → test 8 (threshold and copy
unchanged); 6 → tests 7, 10; 7 → `make check`.
