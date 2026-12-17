# Ollama instances — Design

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
*"what is this instance's kind?"* instead. There are **six** such decisions and
they are enumerated in §3; missing one is the failure mode this design is
shaped to prevent.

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

**It is decoded as free text and validated at resolution, not at load.** A
decode error would make the whole config unreadable — `withReadableConfig`
answers 503 for *every* settings route (`API.hs:5713`) — so one typo'd
`provider_type` would take down the Providers page instead of naming the
mistake. This mirrors how a missing `base_url` is handled for
`openai-compatible`: it decodes, and the resolver fails closed with a sentence.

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
    Nothing                -> Right OpenAICompatibleProvider
    Just t | t == "ollama"            -> Right OllamaProvider
           | t == "openai-compatible" -> Right OpenAICompatibleProvider
           | otherwise -> Left (instanceKindError name t)
```

`instanceKindError` names the key, the value, and the two values that work —
in the same voice as `resolveOpenAICompatibleClient`'s base-URL refusal.

`providerTypeForName` (`Registry.hs:150`) is **removed**, not kept alongside:
it is the name-is-the-type shortcut, and leaving a second answer in the module
is how the second answer gets used. Its one caller
(`resolveDefaultModelForName`, `Registry.hs:202`) becomes
`either (const (defaultModelFor OpenAICompatibleProvider)) defaultModelFor . instanceKind cfg`.

### 2.3 Which names may carry a `provider_type`

Only a name that is *not* a built-in. A built-in's kind is its name; a
`provider_type` inside `[providers.ollama]` would be a second answer to a
question that already has one. `instanceKind` ignores it (case `Just kp`
first), and the create path never writes one (requirement: name and kind are
immutable; and it is what keeps a built-in section from acquiring a conflicting
kind by hand-edit).

---

## 3. The six name-based decisions

This is the checklist. Each is a place that asks whether a *name* is `ollama`.

| # | Site | Today | Becomes |
|---|---|---|---|
| 1 | `configuredCustomProviderNames` `Registry.hs:469` | needs vault key **and** base_url | kind-aware: an Ollama instance is configured when its base URL is non-empty — no vault key required |
| 2 | `providerAuthStatusByName` `API.hs:5538` | `Nothing` → probe vault | kind-aware: an Ollama instance at a non-`ollama.com` URL is `keyless` |
| 3 | `providerDetailJsonFor` `API.hs:5508` | `typeId /= "openai-compatible" \|\| name == "ollama"` gates readiness | gated on the instance's **kind** |
| 4 | `readinessFields` `API.hs:5440` | `n == "ollama"` | takes the kind (a `Bool` `isOllama` or the `KnownProvider`) |
| 5 | `resolveProviderByName` `Registry.hs:301` | `Nothing` → `resolveOpenAICompatible` | `Nothing` → dispatch on `instanceKind`; a new `resolveOllamaInstance` |
| 6 | `GET /api/providers` custom rows `API.hs:978` | `"type" .= "openai-compatible"` literal | `"type" .= kindLabel` |

Two more that read the label but are *not* kind decisions, listed so they are
not mistaken for omissions:

- `configuredBaseUrl` / `singleFlightKey` (`OllamaReadinessProbe.hs:219`) read
  the single `"ollama"` section. They become per-instance (§5).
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
      Left  e                    -> pure (Left e)
      Right OllamaProvider       -> resolveOllamaInstance mvh mgr cfg name model counter
      Right kp | builtInOnly kp  -> pure (Left (...))   -- see below
               | otherwise       -> resolveOpenAICompatible mvh mgr name
                                      (fromMaybe "" (providerBaseUrl cfg name))
                                      (vaultKeyNameForName name) model
```

`builtInOnly` is the **rejection** half of §2.3: `provider_type = "anthropic"`
on a named instance is not a thing this change supports (Out of scope,
"Instance kinds other than Ollama"). `instanceKind` returns `Left` for it —
the parse is an allow-list of two, so this branch does not exist in the code;
it is spelled here only to show the outcome is a refusal, not a fallback.

### 4.2 `resolveOllamaInstance` (new)

The Ollama resolver, keyed to the instance's own section and vault key:

```haskell
resolveOllamaInstance mvh mgr cfg name model counter =
  case providerBaseUrl cfg name of
    Nothing -> pure (Left ("the Ollama provider \"" <> name
                   <> "\" needs an address — set [providers." <> name
                   <> "] base_url"))
    Just baseUrl
      | not (ollamaNeedsKey baseUrl) ->
          Right . SomeProvider <$> mkOllama mgr baseUrl Nothing model counter
      | otherwise -> case mvh of
          Nothing -> pure (Left (...))
          Just vh -> do
            eKey <- vhGet vh (vaultKeyNameForName name)
            ...
```

It mirrors `resolveProvider … OllamaProvider` (`Registry.hs:234-246`)
deliberately: the same `ollamaNeedsKey` rule, the same `mkOllama`, the only
difference being which section and which vault key it reads. The requirement
"an address and a key belong to one instance" is satisfied by construction:
this function never mentions `"ollama"` or `vaultKeyName OllamaProvider`.

A daemon with no key configured resolves with `Nothing` for the key — the
keyless path requirement Constraint 1 asks for.

### 4.3 configured-ness and auth status

`configuredCustomProviderNames`: for each custom name, ask `instanceKind`:

| kind | configured when |
|---|---|
| `OllamaProvider` | `base_url` is non-empty (no key required) |
| `OpenAICompatibleProvider` | vault key present **and** `base_url` non-empty — today's rule, unchanged |

`providerAuthStatusByName`: for an Ollama instance, `keyless` when
`not (ollamaNeedsKey baseUrl)`, else the vault probe on
`vaultKeyNameForName name`. That is `providerAuthStatus … OllamaProvider`
(`API.hs:5551`) with the instance's own two names.

---

## 5. Readiness, per instance

The largest piece: today there is one answer for one base URL.

### 5.1 What is keyed by what

`CacheState` (`OllamaReadinessProbe.hs:133`) is a single record holding
`csReadiness`, `csFetchedAt`, `csInFlight`, `csProbedKey`, `csModels`.
`singleFlightKey` is already the base URL, so the state becomes a map keyed by
it:

```haskell
data CacheState = CacheState
  { csEntries  :: Map Text Entry      -- ^ keyed by 'singleFlightKey' (the base URL)
  , csInFlight :: !(Maybe Text)       -- ^ one probe at a time, as today (D2.6)
  }
data Entry = Entry
  { eReadiness :: !OllamaReadiness
  , eFetchedAt  :: !(Maybe UTCTime)
  , eModels     :: ![Text]
  }
```

`csInFlight` stays a **global** slot — the existing "at most one probe in
flight process-wide" rule (design D2.6 of the readiness feature) is what keeps
a dead address from starving the others, and it is not re-opened here.

### 5.2 The seam becomes per-name

```haskell
data OllamaProbes = OllamaProbes
  { oprReadiness :: Text -> IO OllamaReadiness   -- ^ by instance NAME
  , oprRefresh   :: IO ()                        -- ^ warm every Ollama section
  , oprTotalRam  :: IO (Maybe Word64)
  }
```

`adOllamaReadiness :: Text -> IO OllamaReadiness` (`API.hs:248`) follows.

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
literal. The `Serve.hs` TTL loop is unchanged (it calls `oprRefresh`).

### 5.4 The RAM-fit claim (Decision taken 1)

`classifyOllamaReadiness` (`OllamaReadiness.hs:122`) receives `opHostKind`,
which already distinguishes `OhOtherHost` (LAN / remote) from loopback.
`classifyTags` compares model size against `opTotalRam`, which is **this**
machine's RAM.

The rule: for `OhOtherHost`, RAM is not evidence, so the answer must not be
`RdNoFittingModel`. This is done by threading the host kind into the RAM
input rather than adding a branch:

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

`readinessFields` takes the kind:

```haskell
readinessFields :: Maybe OllamaReadiness -> Bool -> ReadinessKeyCasing -> [Pair]
```

Callers pass `kindOf cfg name == OllamaProvider`. A custom instance whose kind
is `openai-compatible` emits neither key — absent, not null, as today
(requirement Constraint 6).

`providerDetailJsonFor`'s guard (`API.hs:5535`) becomes the same test; the
`|| name == "ollama"` special case disappears.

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

`seedCfg` writes `pcProviderType = Just "ollama"` through a new
`upsertProvider` step. **`default_model` is seeded only when the body supplied
one** — an instance is not seeded with `"llama3.2"`; `resolveDefaultModelForName`
falls back to it at resolution time exactly as the built-in does.

Duplicate name → 409 (existing rule, `Map.member name (rcProviders cfg)`).

### 6.2 `PUT /api/providers/:name`

Unchanged in shape. The body has no `provider_type` field and
`handleProviderUpdate` never writes one, so the kind is immutable
(requirement Constraint 4) **by construction**, not by a guard.
`base_url`, `default_model`, `models`, and a rotated key all remain editable.

### 6.3 `DELETE /api/providers/:name`

Unchanged: a custom name's section is deleted (`API.hs:5786`), and the built-in
`ollama` is reset, not removed (requirement Constraint 5).

### 6.4 `GET /api/providers` (the picker's list)

`customInfos` (`API.hs:978`) emits `"type" .= kindLabel` instead of the
literal, and includes an Ollama instance because
`configuredCustomProviderNames` now does (§4.3). Without that, the instance
would be missing from the model picker — requirement Done-when 5.

### 6.5 `POST /api/providers/:name/test`

Unchanged: `sdResolveProvider` → `resolveProviderByName` → the new resolver, and
`listSome` calls the Ollama client's `/api/tags`. Requirement Done-when 4.

---

## 7. The frontend

`frontend/src/core/settings/providers.ts`:

- `NAMES` / `offerable` — add the new option. `offerable` is
  `!isSetUp && auth === 'none'` built-ins (minus `ollama`), plus the generic
  kind; the new entry `OLLAMA_INSTANCE = 'ollama-instance'` joins that list.
  This is a **form-only** value: what is sent is `type: 'ollama'` and a name,
  never `ollama-instance`.
- `NewProviderForm.type` gains that value; `newProviderProblem` /
  `newProviderBody` branch on it: name + address + default model required
  (Decision taken 2), key optional.
- `hasAddress` gains the instance kind — its address is always shown and
  editable.
- `isCustom` — an Ollama instance is a custom-named provider (`type ===
  'ollama' && name !== 'ollama'` counts as set up), so it shows in the
  configured half of the list.

`NewProviderEditor.tsx`: the `custom` predicate widens to
`form.type === 'openai-compatible' || form.type === 'ollama-instance'` for the
Name/Address fields; the API-key hint says the key is optional for a daemon
that needs none; the Default-model hint says "Type the name exactly as Ollama
writes it".

`ProviderEditor.tsx`: no change to the name/kind (they were never editable); the
`Remove provider` dialog's "and its settings" clause applies by the same
`type === 'openai-compatible'` test — widened to any non-built-in kind.

The row's badge comes from `providerPill(p)`, which reads `p.readiness` — the
same code path, no change (requirement Done-when 3).

---

## 8. Failure modes, all fail-closed

| Situation | What the operator sees |
|---|---|
| `provider_type = "foo"` | `resolveProviderByName` → "unknown provider_type ... (expected ollama or openai-compatible)"; the row shows its name with no readiness |
| `provider_type = "ollama"`, no `base_url` | "the Ollama provider \"x\" needs an address" — no request is made |
| Ollama instance, daemon down | `RdUnknown` / `RdNotRunning` — never a claim about a machine Seal cannot see |
| Built-in `ollama` section with `provider_type` | ignored; the name wins |

No path invents a default address for an instance: `defaultOllamaBaseUrl` is the
*built-in's* default, and `providerBaseUrl cfg name` is `Maybe` for exactly
this reason.

---

## 9. Files touched

| File | Change |
|---|---|
| `src/Seal/Config/File.hs` | `pcProviderType`; codec line |
| `src/Seal/Providers/Registry.hs` | `instanceKind`, `instanceKindError`; `resolveOllamaInstance`; `resolveProviderByName` dispatch; `configuredCustomProviderNames` kind-aware; `providerTypeForName` removed; `resolveDefaultModelForName` |
| `src/Seal/Providers/OllamaReadiness.hs` | `ramFor` in `classifyOllamaReadiness` |
| `src/Seal/Providers/OllamaReadinessProbe.hs` | `CacheState` → map; `oprReadiness :: Text -> IO …`; `oprRefresh` over all Ollama sections; `ollamaSectionNames` |
| `src/Seal/Gateway/API.hs` | `adOllamaReadiness :: Text -> IO …`; `providerDetailJsonFor`, `readinessFields`, `providerAuthStatusByName`, `customInfos` type literal; `resolveCreateTarget` + `seedCfg` |
| `src/Seal/Gateway/Setup.hs` | `siOllamaReadiness` wired to the `"ollama"` name |
| `src/Seal/Setup/State.hs` | `withReadinessNote` — unchanged (it asks about the literal `"ollama"`, which is the built-in) |
| `src/Seal/Command/Serve.hs`, `src/Seal/Tui.hs` | wire the new seam |
| `frontend/src/core/settings/providers.ts` | form value, `offerable`, `newProviderProblem`, `newProviderBody`, `hasAddress`, `isCustom` |
| `frontend/src/core/api/providers.ts` | `NewProvider.type` union |
| `frontend/src/ui/settings/NewProviderEditor.tsx`, `ProviderEditor.tsx` | fields, hints, remove dialog clause |
| tests | §10 |

---

## 10. Test plan (TDD — written failing first)

**Pure / registry**

1. `instanceKind` on a built-in name → that kind, regardless of `provider_type`.
2. `instanceKind` on a custom name with no `provider_type` → `OpenAICompatibleProvider`.
3. `instanceKind` on a custom name with `provider_type = "ollama"` → `OllamaProvider`.
4. `instanceKind` on an unknown `provider_type` → `Left` naming the value.
5. `resolveProviderByName` for an Ollama instance with no key and a LAN
   address → resolves, and the key is `Nothing` (keyless).
6. `resolveProviderByName` for an Ollama instance with no `base_url` → `Left`,
   and no HTTP request is made.
7. `resolveProviderByName` for an OpenAI-compatible instance is unchanged
   (guard: still needs a key).
8. Vault injectivity: an Ollama instance's key comes from
   `vaultKeyNameForName name`, never `OLLAMA_API_KEY` — assert with a vault
   holding only `OLLAMA_API_KEY` that the instance does **not** become keyed.
9. `configuredCustomProviderNames`: an Ollama instance with a base URL and no
   key is configured; an OpenAI-compatible instance with a base URL and no key
   is not.

**Readiness**

10. `classifyOllamaReadiness` with `OhOtherHost` and tags that would not fit in
    this machine's RAM → `RdReady n`, **never** `RdNoFittingModel`.
11. The same tags with `OhDefaultLoopback` → `RdNoFittingModel` (guard: the
    local behaviour is unchanged).
12. Two instances at two addresses get two answers: one ready, one not — the
    cache is keyed per URL.
13. An address edit re-probes that instance only, and its stored answer is not
    served for the new address.

**Gateway**

14. `POST /api/providers {name: "arrakis-ollama", type: "ollama", base_url,
    default_model}` → 201, `type: "ollama"`, and the config section carries
    `provider_type = "ollama"`.
15. Same with no `api_key` and the vault **closed** → 201; nothing is stored.
16. `GET /api/providers/all` emits the instance with `type: "ollama"` and its
    `readiness`; a custom OpenAI-compatible instance still emits none.
17. `PUT` on the instance with a body carrying `provider_type` does not change
    the kind.
18. `DELETE` on the instance removes its section; `DELETE` on `ollama` still
    resets.
19. `GET /api/providers` includes the configured Ollama instance.
20. A config with `provider_type = "ollama"` decodes and loads; a config with no
    `provider_type` anywhere loads byte-identically to today (the user's own
    three-provider file is the fixture).

**Frontend**

21. `offerable` includes the new option; `newProviderBody` sends
    `type: 'ollama'` and the typed name.
22. `newProviderProblem` refuses a missing name, address or default model, and
    accepts an empty key.
23. A provider row with `type: 'ollama'` and a readiness badge renders it.

**Guards (pass today, must stay green)**

24. Every existing `adOllamaReadiness` site compiles against the new signature
    — the compiler enumerates them.
25. `providerTypeForName` is gone: the build fails if any call site survives.

---

## 11. Out of scope (per the requirements)

The normalizer bug; readiness for generic OpenAI-compatible instances; keyless
OpenAI-compatible; any instance kind other than Ollama; `/provider list` in the
terminal; the setup wizard's cards (they cover built-ins only).

---

## 12. Risks

| Risk | Mitigation |
|---|---|
| A seventh name-based decision exists that §3 misses | §3 is the checklist, and tests 3, 14, 16, 19 assert the same instance through four different surfaces (resolver, detail, picker, test). The audit is `grep -rn '"ollama"' src/` — 19 hits today. **Three** are kind decisions: `API.hs:5441` (§3 #4), `API.hs:5535` (§3 #3), `API.hs:5551` (`providerAuthStatus`'s `OllamaProvider` branch — the built-in twin of §3 #2). The other sixteen: 4 comments (`TurnEngine.hs:1756`, `API.hs:1605,5503,5534`); 2 `ollama` **binary** names (`OllamaReadinessProbe.hs:258-259`); 1 `providerLabel` definition (`Registry.hs:98`); 2 built-in section reads (`OllamaReadinessProbe.hs:219`, `Registry.hs:433` — §5 makes these per-instance); 1 setup-wizard card (`Setup/State.hs:338`); 1 delegation default label (`Worker.hs:564`); 3 TUI built-in-only commands (`Command/Provider.hs:176,257,280` — out of scope); 2 `("ollama","llama3.2")` tab fallbacks (`API.hs:1614,1616`). §3's remaining items (#1, #2, #5, #6) name no `"ollama"` literal at all — they match on `parseProvider` / `isNothing`, or on `"openai-compatible"` |
| Two instances share a cache entry | The key is the URL; test 12 pins it |
| A remote model's "No model fits" claim | `ramFor`, test 10/11 |
| A config write drops `provider_type` | It is a `ProviderConfig` field; `upsertProvider` preserves fields it does not touch, and the round-trip is test 14 |
| A key crosses between the local `ollama` and an instance | `resolveOllamaInstance` reads `vaultKeyNameForName name`; test 8 |
| The probe cache grows without bound as instances come and go | Bounded by the number of `[providers.*]` sections an install has in practice. Recorded, not solved: a deleted instance's entry is never read again. If a bound is wanted it belongs with the TTL sweep, not here |
