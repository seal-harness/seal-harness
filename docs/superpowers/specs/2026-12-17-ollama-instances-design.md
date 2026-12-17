# Ollama instances — Design

**Status**: round 2 (revised after the round-1 Design Review Gate; see
`2026-12-17-ollama-instances-triage.md`).
**Requirements**: `docs/superpowers/requirements/2026-12-17-ollama-instances-requirements.md`
(approved 2026-12-17, frozen).
**Branch**: `feat/typed-provider-instances`

> Every decision below is measured against the frozen requirements. Where a
> requirement is cited it is cited by its number in that document.

---

## 1. The shape of the change

Today a provider is a name, and the name *is* the implementation:
`providerTypeForName name = fromMaybe OpenAICompatibleProvider (parseProvider name)`
(`Registry.hs:150`). An unknown name is therefore an OpenAI-compatible endpoint,
and that is the only thing a named instance can be.

The change is to let a named instance **say** what it is, in its own config
section:

```toml
[providers.arrakis-ollama]
  provider_type = "ollama"
  base_url      = "http://arrakis.local:11434"
  default_model = "qwen4"
```

`provider_type` absent means `openai-compatible` — exactly today's meaning, so
no existing section changes behaviour (requirement "No config migration").

Then every decision that currently asks *"is this name `ollama`?"* asks
*"what is this instance's kind?"* instead. §3 is the enumeration; missing one is
the failure mode this design is shaped to prevent, and the audit that finds
them is **both** `grep -rn '"ollama"' src/` **and**
`grep -rn '"openai-compatible"' src/` — the first round of this design grepped
only the former and missed two sites that hardcoded the *generic* kind
(`API.hs:5500`, `API.hs:5680`).

### What does NOT change

- `KnownProvider` — no new constructor. `OllamaProvider` is the implementation
  the new instance uses; nothing in the provider client changes.
- `Seal.Providers.Ollama`, `Seal.Providers.OpenRouter` — untouched.
- The built-in `ollama` section, its readiness, its keyless rule.
- `validateProviderName`, `vaultKeyNameForName`, the CRUD routes, the Settings
  page's list/editor machinery.

---

## 2. The vocabulary: one new field, one new resolver

### 2.1 `ProviderConfig` gains `pcProviderType`

`Seal/Config/File.hs:260`:

```haskell
data ProviderConfig = ProviderConfig
  { pcDefaultModel :: Maybe Text
  , pcBaseUrl      :: Maybe Text
  , pcModels       :: Maybe [Text]
  , pcProviderType :: Maybe Text
    -- ^ Implementation for a named instance: @"ollama"@ or
    -- @"openai-compatible"@. Absent means @"openai-compatible"@ — the
    -- pre-existing meaning of a custom name. Ignored for a built-in name,
    -- whose kind its name already fixes.
  } deriving stock (Eq, Show)
```

`providerConfigCodec` (`File.hs:570`) gains
`<*> Toml.dioptional (Toml.text "provider_type") .= pcProviderType`.

**Deliberate departure from the one existing kind precedent.** Channels do this
job with a *validating* codec — `Toml.textBy channelKindToText restrictChannelKind "kind"`
plus `restrictChannelKind` (`Seal/Channels/Config.hs:132-145`) — which fails
the whole load on a bad value. Here the field is optional and sits in the file
whose decode failure makes `withReadableConfig` answer **503 on every settings
route** (`API.hs:5713`). One typo'd `provider_type` would take down the
Providers page instead of naming the mistake. So `provider_type` decodes as
free text and is validated at resolution (§2.2), the same way a missing
`base_url` already decodes and fails closed in the resolver.

`""` is **not** absent: `Just ""` is an unknown kind and fails closed (§2.2).
An operator who writes the key and leaves it blank is the likeliest typo, and
silently reading it as "absent" would hide it.

### 2.2 `instanceKind` — the single resolver

New, in `Seal/Providers/Registry.hs`:

```haskell
-- | The implementation a provider name resolves to, or why it cannot be
-- resolved. A built-in name fixes its own kind; a named instance reads
-- @provider_type@ from its own section (absent → openai-compatible).
instanceKind :: RuntimeConfig -> Text -> Either Text KnownProvider
instanceKind cfg name = case parseProvider name of
  Just kp -> Right kp
  Nothing -> case T.strip <$> (pcProviderType =<< Map.lookup name (rcProviders cfg)) of
    Nothing                     -> Right OpenAICompatibleProvider
    Just t | t == "ollama"            -> Right OllamaProvider
           | t == "openai-compatible" -> Right OpenAICompatibleProvider
           | otherwise -> Left (instanceKindError name t)
```

`instanceKindError` names the key, the value, and the two values that work —
in the same voice as `resolveOpenAICompatibleClient`'s base-URL refusal. The
comparison is exact after `T.strip`; `"Ollama"` is *not* `"ollama"` — a
mistake is reported, not guessed.

`providerTypeForName` (`Registry.hs:150`) is **removed**, not kept alongside:
it is the name-is-the-type shortcut, and leaving a second answer in the module
is how the second answer gets used. Its one production caller
(`resolveDefaultModelForName`, `Registry.hs:202`) becomes §2.4.

**Every `Bool` site that collapses `Either` collapses it the same way —
fail closed.** One helper, so the answer cannot drift between them:

```haskell
-- | The kind a Bool site should treat a name as. An unresolvable kind is
-- NOT any implementation: callers that need a 'KnownProvider' must decide
-- what to do with 'Nothing' rather than being handed a default.
resolvedKind :: RuntimeConfig -> Text -> Maybe KnownProvider
resolvedKind cfg name = either (const Nothing) Just (instanceKind cfg name)
```

| Site | `Left` (bad `provider_type`) / `Nothing` outcome |
|---|---|
| `configuredCustomProviderNames` | **not configured** — absent from the list and the picker |
| `providerAuthStatusByName` | `"none"` |
| the `readinessFields` / `providerDetailJsonFor` kind test | emits **no** readiness keys |
| `readinessForName` (§5.2) | `RdPending`, **no probe** |

So an instance with `provider_type = "foo"` shows its name in the Providers
list with no badge and makes no requests — §8.

### 2.3 Which names may carry a `provider_type`

Only a name that is *not* a built-in. A built-in's kind is its name; a
`provider_type` inside `[providers.ollama]` would be a second answer to a
question that already has one. `instanceKind` ignores it (case `Just kp`
first), and the create path never writes one (requirement: name and kind are
immutable; and it is what keeps a built-in section from acquiring a conflicting
kind by hand-edit).

### 2.4 `resolveDefaultModelForName` no longer swallows the `Left`

```haskell
resolveDefaultModelForName :: RuntimeConfig -> Text -> ModelId
resolveDefaultModelForName cfg name =
  case providerDefaultModel cfg name of
    Just m  -> ModelId m
    Nothing -> case instanceKind cfg name of
      Right kp -> defaultModelFor kp
      Left _   -> defaultModelFor OpenAICompatibleProvider
```

The signature stays `RuntimeConfig -> Text -> ModelId` (it has five production
callers, none of which can fail: `Session/Store.hs:343`, `Setup/State.hs:369`,
`ISA/Ops/Session.hs:391`, `Delegation/Worker.hs:920`, `Gateway/Setup.hs:706`).
For a name whose kind is `Left` the only thing this function can still do is
hand back a string to fill an *absent field* — the configured default wins
first, so it only fires when there is no `default_model` either.

What a `Left` must **not** do is decide an implementation. That is the
`SomeProvider` resolution path (§4.1), which returns the `Left` itself rather
than a default — which is why an invalid kind is reported by
`/api/providers/:name/test` and by a chat turn, and is never configured, never
probed and never in the picker (the table in §2.2).

### 2.5 The vault key grammar runs first

`vaultKeyNameForName`'s `shoutySnake` maps `-` → `_` (`Registry.hs:169`), so
`my-endpoint` and `my_endpoint` both derive `PROVIDER_APIKEY_MY_ENDPOINT`. Names
are therefore only injective while the grammar holds — and the only names
reaching it are `customProviderNames`, which already filters by
`validateProviderName` (`Registry.hs:464`). `instanceKind` is reached from
`resolveProviderByName` with an arbitrary *session* string too
(`smProvider`), so the rule is stated: **`vaultKeyNameForName` is called only
for a name that passed `validateProviderName`** (`_` is not in its alphabet —
`Registry.hs:128-130`). §10 test 8b pins it.

---

## 3. The name-based decisions

This is the checklist. Each is a place that asks whether a *name* fixes the
implementation. Every site is in §9.

| # | Site | Today | Becomes |
|---|---|---|---|
| 1 | `configuredCustomProviderNames` `Registry.hs:469` | needs vault key **and** base_url | kind-aware: an Ollama instance is configured when its base URL is non-empty — no vault key required; an unresolvable kind is never configured |
| 2 | `providerAuthStatusByName` `API.hs:5538` | `Nothing` → probe vault | kind-aware: an Ollama instance at a non-cloud host is `keyless`; unresolvable → `"none"` |
| 3 | `providerDetailJsonFor` `API.hs:5508` | `typeId /= "openai-compatible" \|\| name == "ollama"` gates readiness | gated on the instance's **kind** (the new `typeId` is that kind); the `\|\| name == "ollama"` special case is deleted |
| 4 | `readinessFields` `API.hs:5440` | `n == "ollama"` | takes an `isOllama :: Bool` the caller computed from the kind |
| 5 | `resolveProviderByName` `Registry.hs:301` | `Nothing` → `resolveOpenAICompatible` | `Nothing` → dispatch on `instanceKind`; a new `resolveOllamaInstance` (§4.2) |
| 6 | **`customProviderDetailJson` `API.hs:5497`** | passes the literal `"openai-compatible"` as `typeId` | takes `cfg` and passes the instance's `instanceKind` label |
| 7 | **`resolveExistingTarget` `API.hs:5675`** | `Just (name, "openai-compatible", vaultKeyNameForName name)` | `Just (name, kindLabel cfg name, vaultKeyNameForName name)` — otherwise the PUT reply and the frontend's `list.put` corrupt the row (§6.2) |
| 8 | **`resolveCreateTarget` `API.hs:5650`** | `type: "openai-compatible"` only | accepts `type: "ollama"` too (§6.1) |
| 9 | **`customInfos` in `GET /api/providers` `API.hs:981`** | `"type" .= "openai-compatible"` literal | `"type" .= kind` |

where `kindLabel cfg name = either (const "openai-compatible") providerLabel (instanceKind cfg name)`
— one pure helper, defined beside `instanceKind` (§2.2). The two sites that
take a `Bool` use `resolvedKind cfg name == Just OllamaProvider`.

Two sites that read the built-in's label and are **not** kind decisions, listed
so they are not mistaken for omissions:

- `configuredBaseUrl` in `OllamaReadinessProbe.hs:219` reads the single
  `"ollama"` section. It becomes per-instance (§5).
- `handleProviderDelete` (`API.hs:5786`) keys on `isNothing (parseProvider name)`
  for "remove the section". An Ollama instance has a custom name, so it is
  already removed correctly. Unchanged.

---

## 4. Resolution and configured-ness

### 4.1 `resolveProviderByName`

```haskell
resolveProviderByName mvh mgr cfg name model counter =
  case parseProvider name of
    Just kp -> resolveProvider mvh mgr cfg kp model counter
    Nothing -> case instanceKind cfg name of
      Left e               -> pure (Left e)
      Right OllamaProvider -> resolveOllamaInstance mvh mgr cfg name model counter
      Right kp             -> resolveOpenAICompatible mvh mgr name
                                (fromMaybe "" (providerBaseUrl cfg name))
                                (vaultKeyNameForName name) model
```

`instanceKind`'s allow-list has exactly two values, so `Right kp` for a
non-built-in name is `OpenAICompatibleProvider`; the guard is not needed and
does not appear in the code.

### 4.2 `resolveOllamaInstance` (new)

The Ollama resolver, keyed to the instance's own section and vault key:

```haskell
resolveOllamaInstance mvh mgr cfg name model counter =
  case providerBaseUrl cfg name of
    Nothing -> pure (Left ("the Ollama provider \"" <> name
                   <> "\" needs an address — set [providers." <> name
                   <> "] base_url"))
    Just baseUrl
      | hostKindFor baseUrl /= OhCloud ->
          Right . SomeProvider <$> mkOllama mgr baseUrl Nothing model counter
      | otherwise -> case mvh of
          Nothing -> pure (Left (...))
          Just vh -> do
            eKey <- vhGet vh (vaultKeyNameForName name)
            ...
```

**The cloud test is `hostKindFor baseUrl == OhCloud` (exact host equality,
`OllamaReadiness.hs:344`), not `ollamaNeedsKey`.** `ollamaNeedsKey` is
`"ollama.com" \`T.isInfixOf\` base` over the whole URL (`Ollama.hs:101`), so
`http://ollama.com.attacker.tld` or `http://evil.tld/ollama.com` would be
treated as a cloud endpoint: this resolver would then read
`PROVIDER_APIKEY_<NAME>` and send it as a bearer token to a host that is not
`ollama.com`. For the single built-in that was a latent oddity; for N
operator-created instances it becomes a key-exfiltration path. `hostKindFor` is
already the classifier the probe uses, so this also removes a disagreement
between "is it cloud" for the key and for the probe.

The resolver otherwise mirrors `resolveProvider … OllamaProvider`
(`Registry.hs:234-246`) deliberately: the same `mkOllama`, the only difference
being which section and which vault key it reads. The requirement "an address
and a key belong to one instance" is satisfied by construction: this function
never mentions `"ollama"` or `vaultKeyName OllamaProvider`.

A daemon with no key configured resolves with `Nothing` for the key — the
keyless path requirement Constraint 1 asks for.

### 4.3 configured-ness and auth status

`configuredCustomProviderNames`: for each custom name, ask `instanceKind`:

| kind | configured when |
|---|---|
| `OllamaProvider` | `base_url` is non-empty (no key required) |
| `OpenAICompatibleProvider` | vault key present **and** `base_url` non-empty — today's rule, unchanged |
| `Left` (bad/absent `provider_type`) | never |

`providerAuthStatusByName`: for an Ollama instance, `keyless` when
`hostKindFor baseUrl /= OhCloud`, else the vault probe on
`vaultKeyNameForName name`; `Left` → `"none"`. That is
`providerAuthStatus … OllamaProvider` (`API.hs:5551`) with the instance's own
two names.

---

## 5. Readiness, per instance

The largest piece: today there is one answer for one base URL.

### 5.1 What is keyed by what, and the in-flight slots

`CacheState` (`OllamaReadinessProbe.hs:133`) is a single record holding
`csReadiness`, `csFetchedAt`, `csInFlight`, `csProbedKey`, `csModels`. It
becomes a map keyed by `singleFlightKey` (already the base URL):

```haskell
data CacheState = CacheState
  { csEntries  :: Map Text Entry      -- ^ keyed by 'singleFlightKey' (the base URL)
  , csInFlight :: Map Text ()         -- ^ per-key, NOT global — see below
  }
data Entry = Entry
  { eReadiness :: !OllamaReadiness
  , eFetchedAt  :: !(Maybe UTCTime)
  , eModels    :: ![Text]
  }
```

**The in-flight slot must become per-key.** The readiness design's D2.6 set a
*global* cap of 1 for a single URL, where "one stuck 2 s probe delays another
URL's refresh by up to 2 s — accepted". With N instances that assumption
inverts into head-of-line blocking: `claimSlot` (`:216-224`) returns `False`
whenever *any* probe holds the slot, and `refresh` then does nothing
(`when claimed`). So (a) at most one instance would be probed per TTL tick and
the other N−1 would silently drop, and (b) `readWithRefresh`'s synchronous
"address changed" path (`:165-170`) would call `refresh`, be refused by
whichever other instance holds the slot, and return `RdPending` — making §10
test 13 ("an address edit re-probes that instance only") impossible to pass.

With a per-key slot, two different addresses probe concurrently (each bounded
by `probeTimeoutMicro`, so the concurrency is bounded by the instance count);
re-entry for the *same* key is still a no-op, which is what D2.6 actually
needed. `claimSlot` takes the key it is claiming and updates under
`atomicModifyIORef'` exactly as today.

**Two sections sharing one `base_url` share one cache entry.** The key is the
URL, so two instances pointing at the same daemon show the same answer. That is
correct for two names for one daemon, and it is the boundary of requirement
Constraint 2 ("each instance has its own health"): two *different* addresses
never share. Stated here because it is a deliberate reading.

### 5.2 The seam becomes per-name, and is gated on kind

```haskell
data OllamaProbes = OllamaProbes
  { oprReadiness :: Text -> IO OllamaReadiness   -- ^ by instance NAME
  , oprRefresh   :: IO ()                        -- ^ warm every Ollama section
  , oprTotalRam  :: IO (Maybe Word64)
  }
```

`adOllamaReadiness :: Text -> IO OllamaReadiness` (`API.hs:248`) follows.

`oprReadiness name` resolves the name through **`instanceKind` first**:

- `resolvedKind cfg name /= Just OllamaProvider` → `RdPending`, **no probe, no
  cache entry**. This is load-bearing: a custom `openai-compatible` instance
  always has a `base_url` (it is its create rule), so without the gate
  `readWithRefresh` would derive that URL and `probeWithModels` would issue a
  real outbound `GET <url>/api/tags` on every TTL tick — for every generic
  endpoint, contradicting requirement Constraint 6 and the Out-of-scope list.
- an Ollama-kind name with no `base_url` → `RdPending`.
- otherwise the URL is looked up and the cache consulted, as today.

**By name, not by URL**: the callers all hold a name (a `KnownProvider` label
or a custom instance name), and the base URL is what `pcReadConfig` gives them
— so resolving `name → URL` stays in one place, inside the probe module, which
already re-reads config per refresh (D2.10) and so picks up an edited address
without a restart.

`readWithRefresh` keys the map by the URL it derived for that name. An unknown
name (or a name whose section has no `base_url`) yields `RdPending` — "we have
not looked", which renders as nothing (the existing rule).

### 5.3 `oprRefresh` and the periodic loop warm every section

`oprRefresh` walks `ollamaSectionNames cfg` — the literal `"ollama"` plus every
custom name whose `instanceKind` is `OllamaProvider` — rather than the single
literal, forking one `refresh cfg cache key` per section (per-key slots, §5.1).
The `Serve.hs` TTL loop is unchanged (it calls `oprRefresh`).

Every call site of `adOllamaReadiness` that previously asked once for a list
now asks **per Ollama-kind name only** (§9): `handleProvidersAll` (`API.hs:5467`)
and the `GET /api/providers` builder (`API.hs:987`) become per-name lookups,
and `providerInfoJson` / `providerDetailJsonFor` take the readiness value their
caller looked up for *that* name. Asking for every name in the list would
re-introduce the §5.2 defect from the other side.

### 5.4 The RAM-fit claim (Decision taken 1)

`classifyOllamaReadiness` (`OllamaReadiness.hs:122`) receives `opHostKind`,
which already distinguishes `OhOtherHost` (LAN / remote) from loopback.
`classifyTags` compares model size against `opTotalRam`, which is **this**
machine's RAM.

The rule: for `OhOtherHost`, RAM is not evidence, so the answer must not be
`RdNoFittingModel`. This is done by threading the host kind into the RAM input
rather than adding a branch:

```haskell
Right tags -> classifyTags (ramFor (opHostKind p) (opTotalRam p)) tags
  where ramFor OhOtherHost _ = Nothing   -- we cannot measure that machine
        ramFor _           r = r
```

`classifyTags` already has a `Nothing` case — "no RAM figure: nothing to judge
against, so everything is usable" → `RdReady (length tags)` — reached
*because* of D5.3's "unknown RAM means every local model is usable" rule. No
new readiness constructor, no new state for the frontend to render, and the
local (loopback) behaviour is byte-identical.

> Worth naming: without this, a remote daemon's largest model would show
> **"No model fits"** on a laptop — a claim about a machine Seal has never
> measured.

### 5.5 The wire

`readinessFields` takes the kind as a `Bool`:

```haskell
readinessFields :: Maybe OllamaReadiness -> Bool -> ReadinessKeyCasing -> [Pair]
```

Callers pass `resolvedKind cfg name == Just OllamaProvider`. A custom instance
whose kind is not Ollama emits neither key — absent, not null, as today
(requirement Constraint 6). `providerDetailJsonFor`'s guard (`API.hs:5535`)
becomes the same test; the `|| name == "ollama"` special case disappears.

---

## 6. The gateway API

### 6.1 `POST /api/providers`

`resolveCreateTarget` (`API.hs:5650`) accepts a third shape:

| body | outcome |
|---|---|
| `name` is a built-in | unchanged |
| `name` custom, `type: "openai-compatible"` | unchanged (base_url required, key required at resolve time) |
| `name` custom, `type: "ollama"` | **new** — base_url required; key optional |

It returns the same tuple, with `typeId = "ollama"` and
`vKey = vaultKeyNameForName name`. `storeProviderKey` is already a no-op for an
absent/empty key (`API.hs:5688`: `Just key | not (T.null key)`), so an Ollama
instance with no key stores nothing and succeeds with the vault closed
(requirement Done-when 2).

`seedCfg` (`API.hs:5605-5620`) currently seeds `pcDefaultModel` from `defModel`
whenever the section has none. **For the Ollama shape that step must be
skipped** — `defModel` for `OllamaProvider` is `"llama3.2"`
(`Registry.hs:175`), a name the remote daemon almost certainly does not have,
and Decision taken 2 makes the model *required at creation*, which the form
enforces but the gateway does not. So: `seedCfg` writes `pcDefaultModel` only
when the body supplied `default_model`, and writes `pcProviderType = Just "ollama"`.
`resolveDefaultModelForName` still falls back to `llama3.2` at resolution time
for a hand-edited section that has none, exactly as the built-in does.

Duplicate name → 409 (existing rule, `Map.member name (rcProviders cfg)`).

### 6.2 `PUT /api/providers/:name`

The body has no `provider_type` field and `handleProviderUpdate` never writes
one, so the kind is immutable (requirement Constraint 4) **by construction**,
not by a guard. `base_url`, `default_model`, `models`, and a rotated key all
remain editable.

**`resolveExistingTarget` must return the instance's real kind** (§3 #7):
`handleProviderUpdate` feeds that `typeId` into `providerDetailJsonFor` and
returns it (`API.hs:5758`), and the frontend does `list.put(r.value)`
(`providers.ts:228`). With the literal, the first save would rewrite the row
in the list as `type: "openai-compatible"` — the row would lose its Ollama
badge, `isCustom`'s Ollama branch would go false, and `hasAddress` would drop
the address field. `handleProviderDelete` also consumes the tuple's `lbl`,
which is the name either way.

### 6.3 `DELETE /api/providers/:name`

Unchanged: a custom name's section is deleted (`API.hs:5786`), and the built-in
`ollama` is reset, not removed (requirement Constraint 5).

### 6.4 `GET /api/providers` and `GET /api/providers/all`

`customInfos` (`API.hs:981`) emits `"type" .= kindLabel cfg name` instead of
the literal, and includes an Ollama instance because
`configuredCustomProviderNames` now does (§4.3). Without that, the instance
would be missing from the model picker — requirement Done-when 5.

`handleProvidersAll` (`API.hs:5469`) must change too, and this is the endpoint
Done-when 4 is written against:

- `customProviderDetailJson` takes `cfg` and passes the instance's kind as
  `typeId` (§3 #6) rather than the literal at `API.hs:5500`;
- the readiness passed to each custom row is **looked up per name**
  (`readinessForName n`, §5.2) instead of the `Nothing` literal at
  `API.hs:5469` — without it an Ollama instance gets no badge at all.

### 6.5 `POST /api/providers/:name/test`

Unchanged in shape: `sdResolveProvider` → `resolveProviderByName` → the new
resolver, and `listSome` calls the Ollama client's `/api/tags`. Requirement
Done-when 4; test 16b.

---

## 7. The frontend

`frontend/src/core/settings/providers.ts`:

- **The label is a branch in the option ternary, NOT a `NAMES` entry.**
  `NewProviderEditor.tsx:47` renders
  `k === 'openai-compatible' ? 'OpenAI-compatible (your own server)' : providerLabel({ name: k })`,
  and `providerLabel` is `NAMES[p.name] ?? p.name` (`providers.ts:23`). So the
  option needs its own arm:
  `k === 'ollama-instance' ? 'Ollama (another machine)' : …`.
  A `NAMES['ollama-instance']` entry would work for the label but would also
  put `ollama-instance` into `RESERVED` (`providers.ts:97` is
  `Object.keys(NAMES)`), silently reserving a custom-provider name that can
  never be sent. Use the ternary.
- `OLLAMA_INSTANCE = 'ollama-instance'` is a **form-only** value: the body
  carries `type: 'ollama'` and the typed name, never `ollama-instance`.
- `offerable` — exact shape, so the dropdown order matches the requirements'
  block: `[...builtIns.filter((n) => n !== 'ollama'), OLLAMA_INSTANCE, CUSTOM]`
  — Ollama (another machine) after the built-ins and before OpenAI-compatible.
- `NewProviderForm.type` gains that value; `newProviderProblem` /
  `newProviderBody` branch on it: name + address + default model required
  (Decision taken 2), key optional.
- `hasAddress` gains the instance kind — its address is always shown and
  editable.
- `isCustom` — an Ollama instance is a custom-named provider
  (`type === 'ollama' && name !== 'ollama'` counts as set up), so it shows in
  the configured half of the list.

`NewProviderEditor.tsx`:

- the `custom` predicate widens to
  `form.type === 'openai-compatible' || form.type === 'ollama-instance'` for the
  Name/Address fields;
- **the Address placeholder must vary by kind.** Today it is a hard-coded
  `placeholder="https://models.example.com/v1"` (`:59`), and the requirements
  stress that an Ollama address has no `/v1` — showing one teaches the wrong
  shape. For the instance kind: `placeholder="http://arrakis.local:11434"`.
- **the API-key hint must say "daemon", not "server".** The branch at `:69`
  reads `' Leave it empty if your server needs none.'`; for the instance kind
  the contract sentence is
  `Leave it empty if your daemon needs none.` — the exact string, not
  "says the key is optional".
- the Default-model hint for the instance kind:
  `Type the name exactly as Ollama writes it.`

`ProviderEditor.tsx`: no change to the name/kind (never editable); the
`Remove provider` dialog's "and its settings" clause applies by the same
`type === 'openai-compatible'` test — widened to any non-built-in kind.

The row's badge comes from `providerPill(p)`, which reads `p.readiness` — the
same code path, no change (requirement Done-when 3).

---

## 8. Failure modes, all fail-closed

| Situation | What the operator sees |
|---|---|
| `provider_type = "foo"` or `""` | the row renders with its name and **no badge** (`resolvedKind` → `Nothing` → no readiness keys, `providerAuthStatusByName` → `"none"`, not configured → absent from the picker); `POST /api/providers/:name/test` answers 200 `ok:false` with `cause: "provider-unresolved"`; a chat turn fails with `instanceKindError`'s sentence naming the value and the two that work |
| `provider_type = "ollama"`, no `base_url` | `resolveOllamaInstance` → "the Ollama provider \"x\" needs an address" — no request is made; the row renders with **no badge** (`RdPending` is "we have not looked", and the row has nothing to look at) |
| Ollama instance, daemon down | `RdUnknown` / `RdNotRunning` — never a claim about a machine Seal cannot see |
| Built-in `ollama` section with `provider_type` | ignored; the name wins |

`testFailureSentence` (`providers.ts:69-82`) has no cause for either config
error, so the generic "The provider did not pass the test." is the accepted
answer for them — both are reachable only by hand-editing the file, never
through the form (`newProviderProblem` requires name + address + model, and
`newProviderBody` only ever sends `type: 'ollama'` or `'openai-compatible'`).
That is stated rather than left to be discovered.

No path invents a default address for an instance: `defaultOllamaBaseUrl` is the
*built-in's* default, and `providerBaseUrl cfg name` is `Maybe` for exactly
this reason.

---

## 9. Files touched

| File | Change |
|---|---|
| `src/Seal/Config/File.hs` | `pcProviderType`; codec line; `emptyProviderConfig`; §10 WU0 fixture sweep is in tests |
| `src/Seal/Providers/Registry.hs` | `instanceKind`, `instanceKindError`, `resolvedKind`, `kindLabel`; `resolveOllamaInstance`; `resolveProviderByName` dispatch; `configuredCustomProviderNames` kind-aware; `providerTypeForName` removed; `resolveDefaultModelForName` |
| `src/Seal/Providers/OllamaReadiness.hs` | `ramFor` in `classifyOllamaReadiness` |
| `src/Seal/Providers/OllamaReadinessProbe.hs` | `CacheState` → `Map`; `csInFlight` per-key; `oprReadiness :: Text -> IO …`; `oprRefresh` over all Ollama sections; `ollamaSectionNames`; `readinessForName` |
| `src/Seal/Gateway/API.hs` | `adOllamaReadiness :: Text -> IO …`; `providerDetailJsonFor`, `readinessFields`, `providerAuthStatusByName`, **`customProviderDetailJson`**, **`handleProvidersAll`**, `customInfos` type literal, **`resolveExistingTarget`**, `resolveCreateTarget`, `seedCfg` |
| `src/Seal/Gateway/Setup.hs` | `siOllamaReadiness` wired to the `"ollama"` name |
| `src/Seal/Setup/State.hs` | unchanged (`withReadinessNote` asks about the literal `"ollama"`, the built-in) |
| `src/Seal/Command/Serve.hs`, `src/Seal/Tui.hs` | wire the new seam |
| **`src/Seal/Command/Provider.hs`** | `prOllamaReadiness` → `Text -> IO …`; `providerReadinessSegment` (`:279-282`) passes the name; `prOllamaReadiness` usage at `:282` |
| `frontend/src/core/settings/providers.ts` | form value, `offerable`, `newProviderProblem`, `newProviderBody`, `hasAddress`, `isCustom` |
| `frontend/src/core/api/providers.ts` | `NewProvider.type` union |
| `frontend/src/ui/settings/NewProviderEditor.tsx`, `ProviderEditor.tsx` | option ternaries, placeholder per kind, hint strings, remove dialog clause |
| **tests: 17 files touch `adOllamaReadiness`, 7 touch `prOllamaReadiness`, 1 file (9 sites) touches `oprReadiness`** | the harness helpers `noOllamaReadiness` (`test/Seal/TestHelpers/ApiTestHarness.hs:149-150`) and `prOllamaReadiness` defaults become `\_ -> pure RdPending`, which absorbs 37 of 40 `adOllamaReadiness` and all `prOllamaReadiness` sites with **no per-test edit**; the remaining: `ApiProvidersReadinessSpec.hs:36,174,193` (`\_ -> pure r` etc.), `ProviderSpec.hs:119,129,146`, and `OllamaReadinessProbeSpec.hs` (9 `oprReadiness probes` sites: 144, 151, 164, 200, 230, 255, 263, 454, 456) |
| **tests: 27 `ProviderConfig` construction sites** (13 positional — `TemplatesSpec.hs:332`, `FileSpec.hs:420`, `StateSpec.hs:244,245,340`, `ProviderIdentitySpec.hs:370`; 14 record — `RegistrySpec.hs` ×9, `ApiProvidersSpec.hs` ×4, `ProviderIdentitySpec.hs:112`, `OllamaReadinessProbeSpec.hs:443`) | WU0: add the field. `-Wall` includes `-Wmissing-fields` and `-Werror` is on, so the build fails until every one is updated |

---

## 10. Test plan (TDD — written failing first)

**Work units** are §13; item numbers below are the TDD order.

**WU0 — the field (no behaviour yet)**

0. The 27 `ProviderConfig` constructions compile with `pcProviderType = Nothing`
   (the sweep is the test: `make check` fails before it).

**Pure / registry**

1. `instanceKind` on a built-in name → that kind, regardless of `provider_type`.
2. `instanceKind` on a custom name with no `provider_type` → `OpenAICompatibleProvider`.
3. `instanceKind` on a custom name with `provider_type = "ollama"` → `OllamaProvider`.
4. `instanceKind` on an unknown `provider_type` → `Left` naming the value.
4b. `instanceKind` with `provider_type = ""` → `Left` (not absent).
4c. `instanceKind` with `provider_type = "Ollama"` (wrong case) → `Left`.
4d. `resolvedKind` on a `Left` → `Nothing`; `configuredCustomProviderNames` on
    such a name → not configured; `providerAuthStatusByName` → `"none"`.
5. `resolveProviderByName` for an Ollama instance with no key and a LAN
   address → **resolves**. Observable assertion (a `SomeProvider` is an
   existential, `Class.hs:355`, so the key itself is not inspectable): drive a
   completion against a local listener and assert **no `Authorization` header**
   arrives — the pattern `OllamaSpec`/`OpenRouterSpec` already use.
6. `resolveProviderByName` for an Ollama instance with no `base_url` → `Left`,
   and no HTTP request is made.
7. `resolveProviderByName` for an OpenAI-compatible instance is unchanged
   (guard: still needs a key).
8. Vault injectivity: `vaultKeyNameForName name` is what the instance reads —
   assert with a vault holding only `OLLAMA_API_KEY` that an Ollama instance
   does **not** resolve as keyed (observable: it still resolves keyless; and a
   `hostKindFor == OhCloud` address fails with "needs an API key").
8b. `vaultKeyNameForName` is never reached for a name failing
    `validateProviderName` — two names that would collide (`my-endpoint`,
    `my_endpoint`) cannot both be instances; the second is not an instance at
    all.
8c. `resolveOllamaInstance` cloud test is exact host: an instance at
    `http://ollama.com.attacker.tld` resolves **keyless** (no vault read, no
    `Authorization` header on the wire).
9. `configuredCustomProviderNames`: an Ollama instance with a base URL and no
   key is configured; an OpenAI-compatible instance with a base URL and no key
   is not.

**Readiness**

10. `classifyOllamaReadiness` with `OhOtherHost` and tags that would not fit in
    this machine's RAM → `RdReady n`, **never** `RdNoFittingModel`.
11. The same tags with `OhDefaultLoopback` → `RdNoFittingModel` (guard: the
    local behaviour is unchanged).
12. Two instances at two addresses get two answers: one ready, one not — the
    cache is keyed per URL. **Plus:** `oprReadiness name` for a name whose kind
    is NOT Ollama → `RdPending` and **no request** (the listener asserts zero
    hits).
13. An address edit re-probes that instance only; its stored answer is not
    served for the new address — and it succeeds while another instance's
    probe is in flight (per-key slots, §5.1).
13b. Two instances with different addresses probe concurrently without either
     being refused by the single-flight slot.

**Gateway**

14. `POST /api/providers {name: "arrakis-ollama", type: "ollama", base_url,
    default_model}` → 201, `type: "ollama"`, and the config section carries
    `provider_type = "ollama"` and **no** `default_model` seeding beyond what
    was sent.
15. Same with no `api_key` and the vault **closed** → 201; nothing is stored.
16. `GET /api/providers/all` emits the instance with `type: "ollama"` and its
    `readiness`; a custom OpenAI-compatible instance still emits neither.
16b. `POST /api/providers/arrakis-ollama/test` reads the daemon's `/api/tags`
    (a local listener answers, the test reports the listed models).
17. `PUT` on the instance with a body carrying `provider_type` does not change
    the kind — **and the reply echoes `type: "ollama"`** (the
    `resolveExistingTarget` site).
18. `DELETE` on the instance removes its section; `DELETE` on `ollama` still
    resets.
19. `GET /api/providers` includes the configured Ollama instance; its `type` is
    `"ollama"`.
19b. `PUT /api/providers/default {provider: "arrakis-ollama"}` → 200, and the
     new-session provider list offers it.
19c. `PUT /api/providers/arrakis-ollama {base_url, default_model}` → 200 and
     both are stored (address/model editable).
20. A config with `provider_type = "ollama"` decodes and loads; a config with
    no `provider_type` anywhere loads byte-identically to today. **The fixture
    is built inline** (`T.unlines`, as `FileSpec.hs:426+` does — no fixture
    file exists for this) **and puts the `[providers.<name>]` table before any
    other top-level table**, because the normalizer bug recorded in the
    requirements Notes (`File.hs:693` `Toml.Branch _ (Just _) _ -> tree`) is
    out of scope and would otherwise fail this test for an unrelated reason.

**Frontend**

21. `offerable` includes the new option in the right position, and the option
    renders **"Ollama (another machine)"** — not `ollama-instance`.
22. `newProviderProblem` refuses a missing name, address or default model, and
    accepts an empty key.
23. A provider row with `type: 'ollama'` and a readiness badge renders it.

**Guards (pass today, must stay green)**

24. Every `adOllamaReadiness` / `prOllamaReadiness` / `oprReadiness` site
    compiles against the new signatures — the compiler enumerates them (§9).
25. `providerTypeForName` is gone: the build fails if any call site survives.
26. `make check` — build + test + lint + frontend tests and lint.

---

## 11. Out of scope (per the requirements)

The normalizer bug; readiness for generic OpenAI-compatible instances; keyless
OpenAI-compatible; any instance kind other than Ollama; `/provider list` in the
terminal; the setup wizard's cards (they cover built-ins only).

---

## 12. Risks

| Risk | Mitigation |
|---|---|
| A further name-based decision exists that §3 misses | §3 is the checklist; the audit is **both** `grep -rn '"ollama"' src/` (19 hits) and `grep -rn '"openai-compatible"' src/` (11 hits — the grep round 1 lacked, which hid `API.hs:5500` and `API.hs:5680`). Of the 19 "ollama" hits, three are kind decisions (`API.hs:5441`, `:5535`, `:5551`); the rest are comments, the `ollama` **binary** name (`OllamaReadinessProbe.hs:258-259`), the built-in's own section read (`OllamaReadinessProbe.hs:219`, and `Registry.hs:433` — `configuredProviders`' OllamaProvider branch, correct as-is and untouched), the built-in's `providerLabel` (`Registry.hs:98`), the wizard's built-in card (`Setup/State.hs:338`), the TUI's built-in-only commands (`Command/Provider.hs:176,257,280`), the `("ollama","llama3.2")` tab fallback (`API.hs:1614,1616`) and the delegation default label (`Worker.hs:564`). Of the 11 "openai-compatible" hits, four are kind decisions (`API.hs:981`, `:5500`, `:5680`, `:5660`). Tests 3, 14, 16, 19 assert the same instance through four surfaces |
| Two instances share a cache entry | The key is the URL; test 12 pins it. Two names for one URL sharing an entry is deliberate (§5.1) |
| A remote model's "No model fits" claim | `ramFor`, tests 10/11 |
| A key sent to a host that merely contains `ollama.com` | `hostKindFor` exact host, §4.2, test 8c |
| A config write drops `provider_type` | It is a `ProviderConfig` field; `upsertProvider` preserves fields it does not touch; test 14 round-trips it |
| A key crosses between the local `ollama` and an instance | `resolveOllamaInstance` reads `vaultKeyNameForName name`; test 8 |
| The probe cache grows as instances come and go | Bounded by the number of `[providers.*]` sections an install has. Recorded, not solved: a deleted instance's entry is never read again. A bound belongs with the TTL sweep, not here |
| **The SSRF floor runs only in the probe**, never on the chat/`/test` path | **PRE-EXISTING**: `probeTargetFor` refuses non-http(s), userinfo and metadata endpoints (`OllamaReadiness.hs:298-315`), but `mkOllama`'s chat and `listTags` build their request with bare `parseRequest` (`Ollama.hs:402,445`) and no such check. True today for `[providers.ollama]`; this change widens it to N operator-created instances. Not this change's to close — an operator-supplied endpoint is the same trust level as an operator-supplied OpenAI-compatible `base_url` today. Filed separately; one line here |
| The `default_model` for an instance falls back to `llama3.2` | §6.1 — the create path does not seed it; the fallback only applies at resolution for a hand-edited section with none, exactly as the built-in |

---

## 13. Work units

| WU | What | Why this order |
|---|---|---|
| **WU0** | `pcProviderType` + codec + the 27-site fixture sweep | the only unit that must land alone: the build is red until every construction has the field |
| **WU1** | `instanceKind` / `instanceKindError` / `resolvedKind` / `kindLabel`; remove `providerTypeForName`; `resolveDefaultModelForName` | pure, no HTTP; tests 1-4d |
| **WU2** | `resolveOllamaInstance`; `resolveProviderByName` dispatch; `configuredCustomProviderNames` kind-aware | tests 5-9 |
| **WU3** | the probe: `CacheState` map, per-key in-flight slots, `oprReadiness :: Text -> IO …`, `ollamaSectionNames`, `oprRefresh`, `ramFor`, the kind gate | tests 10-13b; this is where `oprReadiness`/`prOllamaReadiness`/`adOllamaReadiness` and their test fan-out change together |
| **WU4** | the gateway: `customProviderDetailJson`, `handleProvidersAll` (per-name readiness), `readinessFields`, `providerAuthStatusByName`, `resolveExistingTarget`, `resolveCreateTarget`, `seedCfg`, `customInfos` | tests 14-20 |
| **WU5** | the frontend: `offerable` + label arm, form value, placeholder, hints, `hasAddress`/`isCustom`, remove dialog | tests 21-23 |

`make check` after each WU.
