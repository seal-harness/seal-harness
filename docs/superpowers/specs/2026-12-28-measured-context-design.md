# Context use is measured, not guessed — Design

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
-- | A token count the provider itself reported, and how much of the
-- conversation it covered.  Valid only for the request shape it was measured
-- on: the model, system prompt and tool set must not have changed since, and
-- no compaction may have folded the history after it.
data ContextAnchor = ContextAnchor
  { caTokens :: !Int              -- ^ the provider's reported input (uInput)
  , caFrom   :: !Int              -- ^ messages [0, caFrom) were in that request
  , caModel  :: !ModelId
  , caSystem :: !(Maybe Text)
  , caTools  :: ![ToolDefinition]
  } deriving stock (Eq, Show)

-- | The part of an anchor that is about this request: 'Nothing' when it does
-- not describe it.
anchorFor :: ContextAnchor -> ModelId -> Maybe Text -> [ToolDefinition]
          -> Maybe Int            -- ^ the checkpoint's keptFrom, when one is in view
          -> Int                  -- ^ length of the conversation now
          -> Maybe (Int, Int)     -- ^ (tokens, index where the delta begins)
anchorFor a model system tools mKeptFrom convLen
  | caModel a /= model          = Nothing
  | caSystem a /= system        = Nothing
  | caTools a /= tools          = Nothing
  | caFrom a < 0 || caFrom a > convLen = Nothing
  | maybe False (> caFrom a) mKeptFrom  = Nothing   -- a compaction folded it
  | otherwise                   = Just (caTokens a, caFrom a)
```

`caFrom > convLen` rejects an anchor that covers messages which no longer
exist (a branched or truncated conversation); `caFrom < keptFrom` rejects one
whose measured messages a checkpoint has since replaced.

### 2.2 `planRequest` and `RequestPlan`

`planRequest` (`ContextCompaction.hs:277`) gains the anchor:

```haskell
planRequest :: TokenCost -> Text -> Maybe Text -> [Message] -> [ToolDefinition]
            -> Int -> Maybe ContextAnchor -> RequestPlan
```

and `totalEstimate` becomes the anchored figure:

```haskell
totalEstimate = case anchorFor ... of
  Just (tokens, from) ->
    tokens + estimateTokenCount cost Nothing (drop from msgs) []
  Nothing ->
    estimateTokenCount cost mSystem msgs tools
```

The delta estimate excludes the system prompt and tool definitions on purpose
— the anchor already covers them (the `caModel`/`caSystem`/`caTools` checks
are what make that sound).

`RequestPlan` gains `rpAnchored :: !Bool` so `seal analyze` can say which rows
were measured and which were estimated. `rpEstimate` keeps its meaning (the
figure the decision compared).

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

`imageCostModelFor` stays as it is (a model-prefix/provider lookup);
`tokenCostFor` calls it and adds the thinking flag.

### 3.2 Where the thinking fact comes from

The encoder is the truth, so the fact belongs to the client:

```haskell
class Provider p where
  ...
  -- | Whether this provider's request encoder sends 'CbThinking' blocks on
  -- replay.  'True' is the safe default: counting content that is in fact
  -- dropped over-estimates (an early prompt), while not counting content that
  -- is sent under-estimates (a request that cannot fit).  Only the encoder
  -- knows; a named instance cannot be misclassified because it is the actual
  -- client that answers.
  replaysThinking :: p -> Bool
  replaysThinking _ = True
```

`instance Provider OpenRouter` overrides it to `False` — the one encoder that
drops thinking (`OpenRouter.hs:192`, `msgOpenAi`). `Anthropic` and `Ollama`
inherit `True`.

The loop reads it off its own provider: `TokenCost (imageCostModelFor label model)
(providerReplaysThinking (aeProvider env))`. There is no config lookup and no
label heuristics on the loop path.

### 3.3 The pure fallback for `seal analyze`

`seal analyze` replays a session directory and has no client — only the
provider label from `session.json`. `tokenCostFor` therefore maps the six
built-in labels (`Seal.Providers.Registry.providerLabel`, via `parseProvider`):

```haskell
thinkingOnWireFor :: Text -> Bool     -- by provider label
thinkingOnWireFor lbl = case parseProvider lbl of
  Just AnthropicProvider          -> True
  Just OllamaProvider             -> True
  Just OllamaCloudProvider        -> False
  Just OpenRouterProvider         -> False
  Just OpenAIProvider             -> False
  Just OpenAICompatibleProvider   -> False
  Nothing                         -> True    -- unknown/named: over-count (safe)
```

A named instance in `analyze` therefore over-counts when its kind is a native
Ollama instance (and is exact for the common OpenAI-compatible kind); the loop
is exact in every case. The design states this as a caveat rather than
resolving it: analyze would have to load the runtime config and map the
instance name through `instanceKind`, which is IO the analysis must not do.

A guard test constructs one client per `KnownProvider` (no network) and asserts
the class method and the label table agree, so the two cannot drift.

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
  function `newestAnchor :: [EntryRecord] -> Maybe ContextAnchor` in
  `ContextCompaction`:
  - walk the entries in reverse; stop at the first `EKCompaction` (a compaction
    invalidates every older anchor);
  - take the newest `EKResponse` whose `erUsage` is non-zero — zero usage is
    not a measurement (same rule as `lastNonZeroUsageTokens`);
  - its `caFrom = erConvLen - 1` (the response's `convLen` counts the assistant
    reply it appended); its `caModel`/`caSystem`/`caTools` come from
    `effectiveEnvelope` at that entry (`Seal.Transcript.Entries`).
- **Refresh after every response**: in `handleResponse`, after recording the
  entry, write `Just (ContextAnchor (uInput (rsUsage resp)) (length msgs) model
  system tools)`. `length msgs` is the conversation length the request carried
  (the assistant reply is not in `msgs`).
- **Invalidate on compaction**: when `compactConversation` returns a new
  checkpoint, clear the anchor (`Nothing`) so the next iteration estimates from
  scratch, and let the next response re-anchor.
- **Use** at the `due` site: pass `Nothing` (no anchor) when the view has a
  checkpoint whose `keptFrom` is greater than the anchor's `caFrom` —
  `anchorFor` does this, so the caller just passes the `IORef`'s content.

The decision keeps the same shape — `compactionDue cfg totalEstimate` — with
`totalEstimate` now the anchored figure, and the threshold is untouched.

## 5. `seal analyze`

`Seal.Analyze.Context.truncReplay` (`Context.hs:262`) walks the request entries
and calls `planRequest` per request. It gets the anchor the same way the loop
does, but purely: as it walks `[(EntryRecord, Envelope)]` in order, keep the
last response's anchor (reset on `EKCompaction`), and pass it to `planRequest`.
A request whose envelope differs from the anchor's gets `Nothing` from
`anchorFor` — the same rule the loop applies. `CalibRow` gains the anchored flag
so the report can mark which rows were measured.

`calibration` keeps reporting `crEstimate` (the figure compared) against
`crRecorded`; with the anchor in place the ratio collapses toward 1.0.

## 6. Text the change touches

- The `seal analyze` §9 share line — `"thinking is N% of the estimate — a kind
  the estimate counts that the provider path may drop"`
  (`Render.hs:334`) — is emitted only when thinking is actually counted and the
  provider drops it. With the fix a `ollama-cloud` session shows no thinking
  share; an Anthropic session shows the share without the "may drop" clause,
  because it is sent.
- No user-facing copy changes in the loop: the question, the notices and the
  every-turn warning are the same words, raised at the same threshold.

## 7. Tests (TDD, written first)

1. `ContextUsageSpec`: `estimateTokenCount` with `_tokenCost_thinking = False`
   returns 0 for a `CbThinking` block and the unchanged count for every other
   block; with `True` it is the old count.
2. `ContextUsageSpec`: `tokenCostFor` maps the six built-in labels
   (`anthropic`/`ollama` → thinking counted; `ollama-cloud`/`openrouter`/`openai`/
   `openai-compatible` → not; unknown → counted).
3. `ContextCompactionSpec`: `anchorFor` returns `Nothing` for a model, system
   or tool-set mismatch, for an out-of-range `caFrom`, and for a checkpoint
   whose `keptFrom` is later than the anchor; `Just (tokens, from)` otherwise
   (QuickCheck: any anchor it accepts has `from <= convLen`).
4. `ContextCompactionSpec`: `planRequest` with an anchor computes
   `tokens + estimate(drop from msgs, no system, no tools)` — pinned against a
   hand-computed example.
5. `ContextCompactionSpec`: `newestAnchor` ignores a response with zero usage,
   stops at the newest `EKCompaction`, and returns the envelope at that entry.
6. `ContextCompactionSpec`: a `RequestPlan` for the incident's shape (a 570k
   thinking block, a 1M window, 260k of real content) is **not** due; the same
   conversation on an Anthropic provider **is** due at the same token total.
7. `Analyze/ContextSpec`: `truncReplay` anchors on the previous response when
   the envelope matches and reports `crTruncated = False` for a request the old
   arithmetic would have truncated.
8. `LoopSpec`: a turn whose provider reports `Usage 260000 500` is not prompted
   even though the estimator would say 800k; a second response in the same turn
   refreshes the anchor.
9. `LoopSpec`: a compaction clears the anchor (the next request estimates from
   scratch); a zero-usage response leaves the previous anchor in place.
10. `ProviderSpec` (new or existing): `providerReplaysThinking` is `False` for
    `OpenRouter` and matches `thinkingOnWireFor` for every `KnownProvider`.

## 8. Files touched

| File | Change |
|---|---|
| `src/Seal/Agent/ContextUsage.hs` | `TokenCost`, `tokenCostFor`, `estimateTokenCount` takes it |
| `src/Seal/Providers/Class.hs` | `replaysThinking`, `SomeProvider` eliminator |
| `src/Seal/Providers/OpenRouter.hs` | `instance Provider OpenRouter` → `replaysThinking _ = False` |
| `src/Seal/Agent/ContextCompaction.hs` | `ContextAnchor`, `anchorFor`, `newestAnchor`, `planRequest`, `rpAnchored` |
| `src/Seal/Agent/Loop.hs` | `tlAnchor`, seed/refresh/invalidate, `due` uses the anchored figure |
| `src/Seal/Analyze/Context.hs` | anchor the replay, `CalibRow` flag |
| `src/Seal/Analyze/Types.hs`, `Analyse.hs`, `Render.hs` | the flag, the share line |
| tests | the ten above |

## 9. Risks

| Risk | Mitigation |
|---|---|
| A stale anchor (old measurement, new content) under-counts | `anchorFor` rejects on model/system/tools mismatch, compaction, and range; refreshed every response (measured: 0.09 % at age 1, 8 % at age 100) |
| The from-scratch estimate under-counts (232k vs 264k, 88 %) | only used with no anchor; the threshold leaves 15 % headroom and the provider's prompt-too-long path still exists |
| A named instance in `analyze` over-counts | documented; the loop (where the trigger fires) is exact via the client |
| `Provider` class gains a method | default `True` keeps every existing instance and test provider compiling |
| Two sources for "was thinking sent" | a guard test constructs one client per known provider and asserts they agree |

## 10. Done-when mapping

1, 2, 3 → tests 1, 2, 4, 5, 8; 4 → tests 3, 9; 5 → test 8 (threshold and copy
unchanged); 6 → test 7; 7 → `make check`.
