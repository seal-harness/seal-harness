- **`changeProblem` must refuse an empty address, for the INSTANCE KIND ONLY.**
  Today it checks only a *non-empty* address (`providers.ts:178-180`), and
  `changeOf`/`addressCleared` (`:146,153-154`) send no `base_url` when the
  field is empty and `requiresBaseUrl` is true — so clearing the box and
  pressing Save is a silent no-op. The requirement makes Address required and
  Done-when 6 promises it is editable. The check is scoped:

  ```ts
  if (p.type === 'ollama' && p.name !== 'ollama' && !f.address.trim())
    return addressProblem(f.address)   // 'Use an address that starts with https:// or http://.'
  ```

  **Not** `p.requiresBaseUrl` — that predicate also matches a generic
  OpenAI-compatible instance, and requirement **Constraint 6** is frozen:
  "Nothing changes for an OpenAI-compatible instance … its behaviour." A
  design note cannot correct a frozen baseline; scoping the check to the
  instance kind leaves the generic kind byte-identical. The same defect exists
  there today and is a **pre-existing** one — filed separately (see §12), not
  fixed here.

# Ollama instances — Design

**Status**: round 2 (revised after the round-1 Design Review Gate; see
`2026-12-17-ollama-instances-triage.md`).
**Requirements**: `docs/superpowers/requirements/2026-12-17-ollama-instances-requirements.md`
(approved 2026-12-17, frozen) + amendment **A1**
(`2026-12-17-ollama-instances-requirements-amendments.md`, operator-approved
2026-12-17: a remote instance shows Running / No models / Status unknown —
"Not running" dropped, because a remote refusal is `RdUnknown` by design).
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

**`instanceKind` also refuses a section key that fails `validateProviderName`.**
A raw `Map.lookup` would resolve a hand-written `[providers.my_endpoint]`
(excluded from `customProviderNames` by `Registry.hs:464`, whose grammar is
`a-z0-9-` only, but *not* excluded from a raw lookup) to
`Right OpenAICompatibleProvider`, and §4.1's `Right kp` branch would then call
`vaultKeyNameForName "my_endpoint"` → `PROVIDER_APIKEY_MY_ENDPOINT`, the
collision §2.5 says cannot happen. So the first case is guarded: a non-built-in
name whose section exists but fails the grammar is `Left (nameProblemError name)`
— never `Right`. That is what makes §2.5's rule true of the *code*, not just of
the prose (§10 test 8b).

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

So an instance with `provider_type = "foo"` is **absent from the Providers list
and the picker** (not configured → `isSetUp` false → `ProvidersPage` renders only
set-up rows) and makes no requests — §8.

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

The signature stays `RuntimeConfig -> Text -> ModelId`. It has **six**
production callers, none of which can fail — which is why the signature cannot
become `Either`: `Session/Store.hs:343`, `Setup/State.hs:369`,
`Setup/State.hs:386` (`providerCards`), `ISA/Ops/Session.hs:391`,
`Delegation/Worker.hs:920`, `Gateway/Setup.hs:706` — plus tests
`RegistrySpec.hs:669,671` and `ProviderIdentitySpec.hs:348`.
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
| 2 | `providerAuthStatusByName` `API.hs:5538` | `Nothing` → probe vault | kind-aware and **probe-first**: a stored key is `api-key` on any host; with no key a non-cloud host is `keyless`, a cloud host `none`; unresolvable → `"none"` (§4.3) |
| 3 | `providerDetailJsonFor` `API.hs:5508` | `typeId /= "openai-compatible" \|\| name == "ollama"` gates readiness | gated on the instance's **kind** (the new `typeId` is that kind); the `\|\| name == "ollama"` special case is deleted |
| 4 | `readinessFields` `API.hs:5440` | `n == "ollama"` | takes an `isOllama :: Bool` the caller computed from the kind |
| 5 | `resolveProviderByName` `Registry.hs:301` | `Nothing` → `resolveOpenAICompatible` | `Nothing` → dispatch on `instanceKind`; a new `resolveOllamaInstance` (§4.2) |
| 6 | **`customProviderDetailJson` `API.hs:5497`** | passes the literal `"openai-compatible"` as `typeId` | takes `cfg` and passes the instance's `instanceKind` label |
| 7 | **`resolveExistingTarget` `API.hs:5675`** | `Just (name, "openai-compatible", vaultKeyNameForName name)` | `Just (name, kindLabel cfg name, vaultKeyNameForName name)` — otherwise the PUT reply and the frontend's `list.put` corrupt the row (§6.2) |
| 8 | **`resolveCreateTarget` `API.hs:5650`** | `type: "openai-compatible"` only | accepts `type: "ollama"` too (§6.1) |
| 9 | **`customInfos` in `GET /api/providers` `API.hs:981`** | `"type" .= "openai-compatible"` literal | `"type" .= kind` |

where `kindLabel cfg name = either (const "unknown") providerLabel (instanceKind cfg name)`
— one pure helper, defined beside `instanceKind` (§2.2). The two sites that
take a `Bool` use `resolvedKind cfg name == Just OllamaProvider`.

**An unresolvable kind must not be labelled `"openai-compatible"`.** It would
make the frontend's `isCustom` true (`providers.ts:26` is
`p.type === 'openai-compatible' && p.name !== 'openai-compatible'`), so
`isSetUp` would be true and the broken row would render as a configured
OpenAI-compatible provider with a `No key saved` pill — contradicting §8. With
`"unknown"` the row is neither custom nor set up, so it stays out of the
Providers list, which is what §8 says.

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
    Just baseUrl -> do
      eKey <- case mvh of
        Nothing -> pure (Left (VaultKeyNotFound (vaultKeyNameForName name)))
        Just vh -> vhGet vh (vaultKeyNameForName name)
      case (hostKindFor baseUrl == OhCloud, eKey) of
        (True, Left _) ->
          pure (Left ("Ollama Cloud needs an API key — run /vault setup then "
                      <> "/provider add " <> name))
        (_, Right kb) ->
          Right . SomeProvider <$> mkOllama mgr baseUrl (Just (mkApiKey kb)) model counter
        (False, Left _) ->
          -- no key stored, a locked vault, or no vault handle: the daemon
          -- needs none. Never an error — Constraint 1.
          Right . SomeProvider <$> mkOllama mgr baseUrl Nothing model counter
```

**A key that is stored IS sent** — on any host, not only a cloud one. That is
requirement Constraint 1's second clause ("A key typed in the form is stored and
sent as a bearer token"): an operator running a daemon behind a reverse proxy
with auth stores a key, and `withHeaders` (`Ollama.hs:614-617`) puts it on the
wire as `Authorization: Bearer …` whenever `olApiKey` is `Just`. An earlier
draft passed `Nothing` on the non-cloud branch, which stored the key and then
never sent it — and reported the instance `keyless`. Both halves are fixed
here.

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
being which section and which vault key it reads — plus the keyed/ keyless rule
above. The requirement "an address and a key belong to one instance" is
satisfied by construction: this function never mentions `"ollama"` or
`vaultKeyName OllamaProvider`.

**Fail-closed stays on the cloud path.** A `hostKindFor == OhCloud` address
with no usable key is still a `Left` ("Ollama Cloud needs an API key"), and
*not* a keyless client pointed at `ollama.com`. A `VaultLocked` on a non-cloud
address degrades to keyless rather than erroring: the daemon needs no key, and
a locked vault must not break an instance that was working.

### 4.3 configured-ness and auth status

`configuredCustomProviderNames`: for each custom name, ask `instanceKind`:

| kind | configured when |
|---|---|
| `OllamaProvider` | `base_url` is non-empty (no key required) |
| `OpenAICompatibleProvider` | vault key present **and** `base_url` non-empty — today's rule, unchanged |
| `Left` (bad/absent `provider_type`) | never |

`providerAuthStatusByName`: for an Ollama instance, **probe the vault first** —
a stored key is `api-key` (the key IS sent, §4.2); with no key stored, a
non-cloud address is `keyless` and a cloud address is `"none"`. `Left` → `"none"`.
Concretely:

| vault state | non-cloud host | cloud host (`hostKindFor == OhCloud`) |
|---|---|---|
| key present | `api-key` | `api-key` |
| locked | `vault-locked` | `vault-locked` |
| missing / no handle | `keyless` | `none` |

That is `providerAuthStatus … OllamaProvider` (`API.hs:5551`) with the
instance's own name, **plus** the probe-first ordering — the built-in's branch
returns `keyless` on a non-cloud address without looking, which is right for
the local daemon it is and wrong for an instance whose operator typed a key.

---

## 5. Readiness, per instance

The largest piece: today there is one answer for one base URL.

### 5.1 What is keyed by what, and the in-flight slots

`CacheState` (`OllamaReadinessProbe.hs:133`) is a single record holding
`csReadiness`, `csFetchedAt`, `csInFlight`, `csProbedKey`, `csModels`. It
becomes two maps, and the **per-name** one is what keeps the existing
"address changed" behaviour intact:

```haskell
data CacheState = CacheState
  { csEntries  :: Map Text Entry      -- ^ keyed by NAME (built-in label or instance name)
  , csProbedUrl :: Map Text Text      -- ^ name -> the URL the entry was taken from
  , csInFlight :: Map Text ()         -- ^ per-key, NOT global — see below
  }
data Entry = Entry
  { eReadiness :: !OllamaReadiness
  , eFetchedAt  :: !(Maybe UTCTime)
  , eModels    :: ![Text]
  }
```

**The entry is keyed by NAME, with the URL kept beside it — not keyed by URL.**
Keying purely by URL deletes the only state that distinguishes *"this name's
address changed"* from *"never probed"*: after an edit from A to B,
`Map.lookup B` is `Nothing`, `readCached` sees `eFetchedAt = Nothing`, forks an
async refresh and returns `RdPending`. But the existing behaviour — and the
existing test at `OllamaReadinessProbeSpec.hs:216-233`, "after a base_url edit
a read answers for the new address, never the old one" — requires the read
that follows an address edit to answer for the **new** address **before it
replies**. `readWithRefresh` (`:165-170`) does exactly that today by comparing
`csProbedKey` with the current key. So `csProbedUrl` carries the same
comparison per name:

- `Just probed <- Map.lookup name csProbedUrl, probed /= currentUrl` → probe
  synchronously (one probe, bounded by `probeTimeoutMicro`) and return its
  answer. Exactly today's shape: a `Nothing` (never probed) is **not** this
  case — writing the guard as `csProbedUrl[name] /= Just currentUrl` would
  match `Nothing` too and turn a fresh cache's first read into a synchronous
  probe, contradicting the `RdPending` assertion at
  `OllamaReadinessProbeSpec.hs:141`;
- otherwise the cached `Entry` is served, refreshed async when stale, as today.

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

With a per-key slot, two different addresses probe concurrently; re-entry for
the *same* key is still a no-op, which is what D2.6 actually needed. `claimSlot`
takes the key it is claiming and updates under `atomicModifyIORef'` exactly as
today.

**A global ceiling stays, alongside the per-key slots.** D2.6's cap of 1 was
also what bounded probe concurrency; `oprRefresh` now forks one probe per
Ollama section per TTL tick, so with no ceiling the fan-out is N concurrent
outbound requests where N is the number of `[providers.*]` sections. The rule:
per-key slots let two *different* instances probe independently, and a global
ceiling of `maxConcurrentProbes = 4` bounds the total. A probe refused by the
ceiling is a no-op for this tick and is retried on the next one (the TTL loop
runs anyway), which is exactly what D2.6 accepted for the single-URL case.

**The in-flight key is `(name, url)`, not `name`.** If it were the name alone,
a background TTL refresh already in flight for that name would refuse the
synchronous "address changed" probe — and the edit's first read would return
`RdPending`, the exact fallback §10 test 13 forbids. With `(name, url)` the
probe for the *new* address claims a different key and proceeds. A stale write
from the old address's probe lands `csProbedUrl[name] = oldUrl`, which no
longer equals the current URL, so the next read re-probes — the stale answer is
never served as the new one.

**Two names on one `base_url`.** Because the entry is keyed by name, two
instances pointing at the same daemon keep two entries; they are probed
independently and will normally agree. That is the conservative reading of
requirement Constraint 2 ("each instance has its own health") — one name's
result is never shown for another name — and it costs one extra probe per TTL.
(An earlier draft of this design shared one entry per URL; per-name is
stricter and needs no exception to the constraint.)

**The invariant comment changes with the code.** `OllamaReadinessProbe.hs:19-23`
(rule 3: "the cache holds at most one in-flight probe /globally/") and the two
test comments at `OllamaReadinessProbeSpec.hs:101` and `:179` ("caps in-flight
probes at one GLOBALLY") assert the old rule and are part of WU3, not left
stale.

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
- **the built-in name keeps its default address.** `configuredBaseUrl`
  (`OllamaReadinessProbe.hs:219`) is `fromMaybe defaultOllamaBaseUrl
  (providerBaseUrl cfg "ollama")`, and `defaultRuntimeConfig` has
  `rcProviders = Map.empty` (`File.hs:400`) — so on a fresh install the
  `ollama` row must still probe `localhost:11434`. The rule is therefore
  *`base_url` absent* → the built-in uses `defaultOllamaBaseUrl`, and only a
  **custom** Ollama-kind name with no `base_url` is `RdPending`. Reading
  "absent means RdPending" for both would drop the local Ollama's badge on
  every fresh install and break `OllamaReadinessProbeSpec.hs:263-270`
  (`probesWithSeams` over `defaultRuntimeConfig`, asserting the executable
  lookup is consulted).
- otherwise the URL is looked up and the cache consulted, as today.

**By name, not by URL**: the callers all hold a name (a `KnownProvider` label
or a custom instance name), and the base URL is what `pcReadConfig` gives them
— so resolving `name → URL` stays in one place, inside the probe module, which
already re-reads config per refresh (D2.10) and so picks up an edited address
without a restart.

`readWithRefresh` keys the map by the name and compares the URL it derived for
that name against `csProbedUrl` (§5.1). An unknown name, or a *custom* name
whose kind is Ollama but whose section has no `base_url`, yields `RdPending` —
"we have not looked", which renders as nothing (the existing rule). The
built-in `ollama` with no section keeps `defaultOllamaBaseUrl`.

### 5.3 `oprRefresh` and the periodic loop warm every section

`oprRefresh` walks `ollamaSectionNames cfg` — the literal `"ollama"` plus every
custom name whose `instanceKind` is `OllamaProvider` — rather than the single
literal, forking one `refresh cfg cache key` per section (per-key slots, §5.1).
The `Serve.hs` TTL loop is unchanged (it calls `oprRefresh`).

Every call site of `adOllamaReadiness` becomes a **per-name** lookup, and only
for an Ollama-kind (or built-in) name (§9). There are **five** sites, not two:

| Site | Today | Becomes |
|---|---|---|
| `API.hs:987` (the `GET /api/providers` builder) | one value for the whole list | per-name lookup, Ollama-kind rows only |
| `API.hs:5467` (`handleProvidersAll`) | one value, passed to `providerDetailJson`, and `Nothing` to the custom rows | per-name lookup; the custom row gets **its own** value |
| `API.hs:5639` (create reply) | one value | `readinessForName name` for the created name |
| `API.hs:5757` (update reply) | one value | `readinessForName name` for the updated name |
| `adOllamaReadiness` in `Setup.hs` → `siOllamaReadiness` | one value for the `"ollama"` card | the `"ollama"` name's value, unchanged in shape |

`providerInfoJson` / `providerDetailJsonFor` take the readiness value their
caller looked up for *that* name. Asking for every name in the list would
re-introduce the §5.2 defect from the other side; leaving the create/update
replies on one shared value would make tests 14 and 17 assert a reply built
from a readiness computed for `"ollama"`.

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

**Recorded consequence (round-3 scope review, non-blocking).** `ramFor` is a
classifier-level change, so a *built-in* `ollama` whose `base_url` points at
another machine also stops claiming "No model fits". That is Decision 1's own
rationale — the RAM measured is the wrong machine's — and it is the right
answer for a remote built-in too. Loopback behaviour is unchanged and guarded
by test 11. Not a divergence, recorded so it is not rediscovered as one.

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

### 7.1 `frontend/src/core/settings/providers.ts`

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
  (Decision taken 2), key optional. `newProviderBody` sends the typed address
  **verbatim** — no rewriting, no `/v1` suffix (§10 test 22b).
- `isCustom` — an Ollama instance is a custom-named provider
  (`type === 'ollama' && name !== 'ollama'` counts as set up), so it shows in
  the configured half of the list.
- `hasAddress` needs no change: `requiresBaseUrl` is already `True` for every
  custom name (`API.hs:5519`, `maybe True providerRequiresBaseUrl`), so the
  instance's address field already renders. The design must not lean on that
  for the empty-address case — see the `changeProblem` bullet below.
- **`changeProblem` must refuse an empty address for the instance kind.**
  Today it checks only a *non-empty* address (`providers.ts:178-180`), and
  `changeOf`/`addressCleared` (`:146,153-154`) send no `base_url` when the
  field is empty and `requiresBaseUrl` is true — so clearing the box and
  pressing Save is a silent no-op. The requirement makes Address required and
  Done-when 6 promises it is editable. Add: for a `requiresBaseUrl` provider
  (which covers the instance), an empty address is a problem with the same
  message `addressProblem` uses.

  **This touches the generic kind too, and that is deliberate.** Requirement
  Constraint 6 says an OpenAI-compatible instance's behaviour does not change;
  this is a correction, not a change: the rule is already "an address is
  required" (`resolveOpenAICompatibleClient` fails closed without one), and the
  editor's current silent no-op is a bug in enforcing it. The alternative —
  scoping the check to the instance kind — would leave the same defect for the
  kind it was found on. Recording it here so the reviewer measures §7.1 against
  Constraint 6 knowingly.

### 7.2 `NewProviderEditor.tsx` — a per-kind table, not a widened `custom`

`custom` (`:31`) is **one boolean driving four strings**, so widening it to
include the instance kind produces the wrong text in two of them. Replace it
with a small per-kind record, and keep `custom` only for the question it
actually answers (does this form have a Name field):

```ts
type KindCopy = { placeholder: string; keyHint: string; modelHint: string }
const COPY: Record<string, KindCopy> = {
  'openai-compatible': {
    placeholder: 'https://models.example.com/v1',
    keyHint: ' Leave it empty if your server needs none.',
    modelHint: '',
  },
  'ollama-instance': {
    placeholder: 'http://arrakis.local:11434',
    keyHint: ' Leave it empty if your daemon needs none.',
    modelHint: '',
  },
}
```

with the base sentences unchanged
(`Stored in the vault. It is never shown again and never kept as a draft.`
and `Type the name exactly as the provider writes it.`). The three strings the
contract fixes, quoted:

| Field | String for the instance kind |
|---|---|
| Address placeholder | `http://arrakis.local:11434` |
| API key hint | `Leave it empty if your daemon needs none.` |

The Default-model base sentence is already `Type the name exactly as the
provider writes it.` and the instance kind supplies **no** `modelHint`
(`modelHint: ''` in the `COPY` record) — so the instance renders the base
sentence with no suffix. (An earlier draft of this table claimed a distinct
"Ollama" model hint, contradicting the record beside it.)

The Address helper line (`Use https, unless it runs on this machine or on a
network you trust.`) is **pre-existing and unchanged** (`:62`). Note for
acceptance: `addressWarning` (`providers.ts:113-117`) fires for the mock
address `http://arrakis.local:11434` because `arrakis.local` is not in `LOCAL`
— so the rendered hint for the requirements' own example is the plain-http
warning, not the calm line the mock shows. That is correct behaviour; the mock
shows the calm line for readability.

### 7.3 `ProviderEditor.tsx` — the instance's own editor

**The predicate for "is the built-in Ollama" is `p.name === 'ollama'`, never
`p.type === 'ollama'`.** An instance has `type: 'ollama'` *and* its own name,
so a type test gives the built-in the instance's sentence and the instance the
built-in's. Every branch below uses the name.

This file has the same defect as the Add form and the design must say so
explicitly (an earlier draft only named the label/kind and the Remove dialog):

- `:103` chooses `placeholder="https://models.example.com/v1"` when
  `p.requiresBaseUrl` is true — which is **true for an Ollama instance** — so
  the `/v1` placeholder shows in the editor too. Pick on the instance's kind
  (`p.type === 'ollama'` → `http://arrakis.local:11434`; the built-in keeps its
  own branch).
- **`:91` says `Ollama on this machine needs no key.` whenever
  `p.auth === 'keyless'`**. With the probe-first auth status (§4.3) that is now
  only an instance with **no key stored**, so the claim is true; but its
  wording still names the wrong machine. For an instance the line reads
  `This Ollama needs no key.`; the built-in keeps the existing sentence. (An
  instance **with** a key is `api-key`, so `:91` does not render for it at
  all.)
- **The whole `keyless` branch is wrong for an instance, not just `:91`.**
  `keyless` is `p.auth === 'keyless'` (`:50`), true for an instance too, so:
  - `:131` labels its only destructive button **`Reset to defaults`** and
    `:52` calls `page.reset` — which (`providers.ts:247`) leaves the selection
    pointing at the provider it just removed — instead of the remove path
    (`page.remove`, `:252`, which clears the selection). An instance must take
    the **remove** path: its button reads `Remove provider`, the dialog is
    `Remove {name}?`, and its section goes with it (§6.3).
  - `:136`'s dialog says Seal "uses Ollama **on this machine** with its own
    default model again" — the same wrong-machine claim as `:91`, and it is
    also *false*: the built-in's Reset keeps `[providers.ollama]`'s section and
    resets its address, whereas an instance has no built-in to fall back to.

  So the predicate for these six `keyless` branches — `:52` (which path),
  `:58` (whether the form re-reads after), `:121` (the failure title),
  `:131` (the button label), `:133` and `:136` (the dialog) — becomes
  `p.name === 'ollama'` rather than `keyless`. `p.auth === 'keyless'` stays
  what it is for the keyless note at `:91` — which now fires only when the
  instance has **no key stored** (§4.3 probes first), so the sentence it shows
  is true; the wording changes from "on this machine" to "This Ollama".

  **`:125` is the seventh `keyless` use and it must NOT be changed.**
  `<ProviderTestResult keyless={p.auth === 'keyless'} …>` (inline, not the
  local const) drives `{name} answered · N` at `ProviderTestResult.tsx:15`,
  which is true for a keyless instance. This is not a `keyless ? reset :
  remove`-style branch; a sweep that renames the const must leave this one
  alone. §10 test 23d guards it.
- `:106` gives the hint `Where your server answers.` when `requiresBaseUrl`.
  The contract fixes no string for the editor, so this is a design choice: for
  an Ollama instance it reads `Where Ollama answers.` — the word "server" is
  as wrong here as it was in the Add form (round-1 Designer finding 4).
- the `Remove provider` dialog's "and its settings" clause applies by
  `type === 'openai-compatible' && name !== 'openai-compatible'`
  (`:145`) — widened to any non-built-in kind, so an Ollama instance's dialog
  says its settings are removed too.
- name and kind are not editable here (unchanged — they never were).

The row's badge comes from `providerPill(p)`, which reads `p.readiness` — the
same code path, no change (requirement Done-when 3).

**`providerMeta`'s "on this machine" wording is correct and needs no change.**
Its `not-installed` / `not-running` branches read "…on this machine", which
would be wrong for a remote instance — but neither state is reachable for one:
`classifyOllamaReadiness` emits `RdNotRunning`/`RdNotInstalled` only when
`opHostKind` is `OhDefaultLoopback` or `OhLoopback` (`OllamaReadiness.hs:133-135`),
and an `OhOtherHost` refusal is `RdUnknown` ("Status unknown"). An instance on
a *loopback* address is on this machine, so the sentence is true there. The
remote rows that can appear — `RdReady`, `RdNoModels`, `RdUnknown` — carry no
machine claim, and `RdNoFittingModel` is withheld for `OhOtherHost` (§5.4).

---

## 8. Failure modes, all fail-closed

| Situation | What the operator sees |
|---|---|
| `provider_type = "foo"` or `""` | **the row is absent from the Providers list and the picker.** `resolvedKind` → `Nothing` → no readiness keys; `providerAuthStatusByName` → `"none"`; `kindLabel` → `"unknown"`; `isCustom` is false and `auth` is `"none"`, so `isSetUp` is false — and `ProvidersPage` renders only `setUp` rows (`ProvidersPage.tsx:22,38`). `POST /api/providers/:name/test` answers 200 `ok:false` with `cause: "provider-unresolved"`, which the UI renders as **"Seal could not use this provider's saved settings."** (`providers.ts:64` — `provider-unresolved` *is* in `TEST_FAILURES`). A chat turn fails with `instanceKindError`'s sentence naming the value and the two that work. The section stays in `config.toml`, so the operator's edit is not lost — it is simply not offered |
| `provider_type = "ollama"`, no `base_url` | same row treatment (absent from the list and the picker, `isSetUp` false); `resolveOllamaInstance` → "the Ollama provider \"x\" needs an address" — no request is made; the test reports `cause: "provider-unresolved"` → the same sentence |
| Ollama instance, daemon down | **`RdUnknown`** ("Status unknown") — never a claim about a machine Seal cannot see. Not `RdNotRunning`: that state is loopback-only (`OllamaReadiness.hs:133-135`), and requirement amendment **A1** (2026-12-17) fixed Decision taken 1's list to say so |
| Built-in `ollama` section with `provider_type` | ignored; the name wins |

Both config errors are reachable only by hand-editing the file, never through
the form (`newProviderProblem` requires name + address + model, and
`newProviderBody` only ever sends `type: 'ollama'` or `'openai-compatible'`).

**Two sentences here are new text, not frozen contract.** `instanceKindError`'s
message and the `"unknown"` type label are fixed at implementation time; the
requirements specify neither, because neither is reachable from the UI. A
reviewer comparing the build to the requirements should not treat them as
specified strings.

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
| `frontend/src/ui/settings/NewProviderEditor.tsx` | option ternary, per-kind `COPY` record (§7.2: placeholder, key hint, model hint), `custom` kept for the Name field only |
| `frontend/src/ui/settings/ProviderEditor.tsx` | `:91` keyless sentence; the `keyless` branches `:52,58,121,131,133,136` re-predicated on `p.name === 'ollama'` (**`:125` stays**); `:103` placeholder per kind; `:106` editor hint; `:145` remove-dialog clause (§7.3) |
| `src/Seal/Providers/OllamaReadinessProbe.hs` (comments) | rule 3 at `:19-23` ("at most one in-flight probe /globally/") — per-key now (§5.1) |
| `test/Seal/Providers/OllamaReadinessProbeSpec.hs` (comments) | `:101` and `:179` "caps in-flight probes at one GLOBALLY" — per-key now |
| **tests: 17 files touch `adOllamaReadiness`, 7 touch `prOllamaReadiness`, 1 file (9 sites) touches `oprReadiness`** | the harness helpers `noOllamaReadiness` (`test/Seal/TestHelpers/ApiTestHarness.hs:149-150`) and `prOllamaReadiness` defaults become `\_ -> pure RdPending`, which absorbs 37 of 40 `adOllamaReadiness` and all `prOllamaReadiness` sites with **no per-test edit**; the remaining: `ApiProvidersReadinessSpec.hs:36,174,193` (`\_ -> pure r` etc.), `ProviderSpec.hs:119,129,146`, and `OllamaReadinessProbeSpec.hs` (9 `oprReadiness probes` sites: 144, 151, 164, 200, 230, 255, 263, 454, 456) |
| **tests: 21 `ProviderConfig` construction sites** (6 positional — `TemplatesSpec.hs:332`, `FileSpec.hs:420`, `StateSpec.hs:244,245,340`, `ProviderIdentitySpec.hs:370`; 15 record — `RegistrySpec.hs` ×9, `ApiProvidersSpec.hs` ×4, `ProviderIdentitySpec.hs:112`, `OllamaReadinessProbeSpec.hs:443`, `StateSpec.hs` — plus `emptyProviderConfig` at `File.hs:363`) | WU0: add the field. `-Wall` includes `-Wmissing-fields` and `-Werror` is on, so the build fails until every one is updated. **The enumerated line numbers are the authority; the total was 27 in an earlier draft and is 21 in the tree** |

---

## 10. Test plan (TDD — written failing first)

**Work units** are §13; item numbers below are the TDD order.

**WU0 — the field (no behaviour yet)**

0. The 21 `ProviderConfig` constructions compile with `pcProviderType = Nothing`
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
6b. **A stored key IS sent for a non-cloud instance** (Constraint 1, second
    clause). With `PROVIDER_APIKEY_ARRAKIS_OLLAMA` in the vault and a **LAN**
    address, `resolveProviderByName` resolves **with** the key: drive a
    completion against a local listener and assert an
    `Authorization: Bearer <key>` header arrives. The negative control is test
    5 (no key stored → no header).
6c. A stored key at a cloud host (`hostKindFor == OhCloud`) is sent (guard).
6d. A cloud host with **no** usable key is still a `Left` ("Ollama Cloud needs
    an API key") — `hostKindFor == OhCloud` never becomes a keyless client.
6e. A **`VaultLocked`** (or no vault handle) on a non-cloud address resolves
    **keyless** rather than erroring — a locked vault must not break an
    instance that was working.
6f. `providerAuthStatusByName` probes first: key present → `"api-key"` (both
    host kinds); locked → `"vault-locked"`; no key → `"keyless"` on a non-cloud
    host and `"none"` on a cloud host.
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
11b. **An `OhOtherHost` refusal is `RdUnknown`, not `RdNotRunning`** (guard for
     amendment **A1** and for the existing test
     `OllamaReadinessSpec.hs:38-40`). A remote instance whose daemon is down
     reads "Status unknown" — the approved behaviour.
12. Two instances at two addresses get two answers: one ready, one not — the
    cache is keyed per NAME (§5.1). **Plus:** `oprReadiness name` for a name
    whose kind is NOT Ollama → `RdPending` and **no request** (the listener
    asserts zero hits).
13. An address edit re-probes that instance only, and the read that follows
    answers for the **new** address **synchronously** (the existing assertion
    at `OllamaReadinessProbeSpec.hs:216-233` is the model: `oprReadiness`
    returns the new answer, not `RdPending`). Its stored answer is not served
    for the new address.
13b. Two instances with different addresses probe concurrently without either
     being refused by the single-flight slot (per-key slots, §5.1).
13c. An Ollama kind with **no** `base_url`: the built-in `ollama` still probes
     `defaultOllamaBaseUrl` (the guard for `OllamaReadinessProbeSpec.hs:263-270`
     and for a fresh install, `rcProviders = Map.empty`), while a *custom*
     Ollama-kind name with no `base_url` is `RdPending` with no probe.
13d. Two names on one `base_url` keep two entries (per-name keying, §5.1) and
     neither name's result is shown for the other.

**Gateway**

14. `POST /api/providers {name: "arrakis-ollama", type: "ollama", base_url,
    default_model}` → 201, `type: "ollama"`, and the config section carries
    `provider_type = "ollama"` and **no** `default_model` seeding beyond what
    was sent.
15. Same with no `api_key` and the vault **closed** → 201; nothing is stored.
16. `GET /api/providers/all` emits the instance with `type: "ollama"`, the
    address **exactly as typed** (`baseUrl` echoes `http://arrakis.local:11434`,
    no trim/normalise), and its `readiness`; a custom OpenAI-compatible instance
    still emits neither. The `baseUrl` clause is the gateway-side half of
    requirement Done-when 4 — a normalisation introduced in `seedCfg`
    (`API.hs:5623`) or `providerDetailJsonFor` would otherwise leave every other
    test green.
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
    no `provider_type` anywhere loads byte-identically to today. **Both halves
    are in `FileSpec.hs`** — the load side and the **write** side: a
    `saveRuntimeConfig` round trip of a section whose `pcProviderType` is
    `Nothing` writes **no** `provider_type` line (the rollback / Constraint 7
    check a load-only assertion cannot make). **The fixture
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
22b. `newProviderBody` on the instance branch sends the typed address
     **verbatim** — `http://arrakis.local:11434` comes back as
     `base_url: 'http://arrakis.local:11434'`, with no `/v1` appended (a stray
     `/v1` is the specific failure the requirements cite for the generic path).
22c. `changeProblem` refuses an empty address **for an Ollama instance**, and
     a generic `openai-compatible` instance's behaviour is **unchanged** (guard:
     Constraint 6 — its empty-address Save still does nothing, as today).
23. A provider row with `type: 'ollama'` and a readiness badge renders it.
23e. **`isSetUp` / `splitProviders` treat an Ollama instance as configured**:
    a row with `type: 'ollama'` and `name !== 'ollama'` lands in `setUp` (so it
    is in the Providers list — Done-when 2 — which renders `setUp` rows only,
    `ProvidersPage.tsx:22,38`), and `providerPill` gives it `No key needed`
    when keyless. This is the `isCustom` widening, and it had no test.
23a. **The New provider form renders Name, Address (with the non-`/v1`
     placeholder), API key and Default model when the instance kind is chosen**
     — the fields are gated by `custom` today (`NewProviderEditor.tsx:50-65`),
     which the per-kind change must open for the instance kind. Asserted in a
     new `NewProviderEditor.test.tsx` (no such UI test exists today).
23b. An Ollama instance's editor says `This Ollama needs no key.` (not
     "on this machine"), and its Address field carries the non-`/v1`
     placeholder.
23c. An Ollama instance's only destructive button reads **`Remove provider`**
     (not `Reset to defaults`), its dialog is `Remove {name}?`, and after it
     the selection is cleared — the predicate on every `keyless` branch is
     `p.name === 'ollama'`. The built-in still shows `Reset to defaults`.
23d. The built-in `ollama` keeps its existing keyless sentence and Reset
     dialog (guards for the name-vs-type predicate), and an instance's
     `Test connection` result still renders `{name} answered · N`
     (`ProviderTestResult.tsx:15` — the one `keyless` use that stays).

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
| Two instances share a cache entry | They do not: entries are keyed per NAME (§5.1), and test 13d pins that two names on one URL keep two entries |
| A remote model's "No model fits" claim | `ramFor`, tests 10/11 |
| A key sent to a host that merely contains `ollama.com` | `hostKindFor` exact host, §4.2, test 8c |
| A config write drops `provider_type` | It is a `ProviderConfig` field; `upsertProvider` preserves fields it does not touch; test 14 round-trips it |
| A key crosses between the local `ollama` and an instance | `resolveOllamaInstance` reads `vaultKeyNameForName name`; test 8 |
| The probe cache grows as instances come and go | Bounded by the number of `[providers.*]` sections an install has. Recorded, not solved: a deleted instance's entry is never read again. A bound belongs with the TTL sweep, not here |
| **The SSRF floor runs only in the probe**, never on the chat/`/test` path | **PRE-EXISTING**: `probeTargetFor` refuses non-http(s), userinfo and metadata endpoints (`OllamaReadiness.hs:298-315`), but `mkOllama`'s chat and `listTags` build their request with bare `parseRequest` (`Ollama.hs:402,445`) and no such check. True today for `[providers.ollama]`; this change widens it to N operator-created instances. Not this change's to close — an operator-supplied endpoint is the same trust level as an operator-supplied OpenAI-compatible `base_url` today. Filed separately; one line here |
| The `default_model` for an instance falls back to `llama3.2` | §6.1 — the create path does not seed it; the fallback only applies at resolution for a hand-edited section with none, exactly as the built-in |
| **`changeProblem` allows an empty address for a `requiresBaseUrl` provider** | **PRE-EXISTING** for the generic OpenAI-compatible kind: clearing the box and pressing Save is a silent no-op (`providers.ts:178-180`). Requirement Constraint 6 is frozen, so this change does **not** touch the generic kind — the check is scoped to the instance kind (§7.1). Filed separately |

---

## 13. Work units

| WU | What | Why this order |
|---|---|---|
| **WU0** | `pcProviderType` + codec + the 21-site fixture sweep (§9) | the only unit that must land alone: the build is red until every construction has the field |
| **WU1** | `instanceKind` / `instanceKindError` / `resolvedKind` / `kindLabel`; remove `providerTypeForName`; `resolveDefaultModelForName` | pure, no HTTP; tests 1-4d |
| **WU2** | `resolveOllamaInstance`; `resolveProviderByName` dispatch; `configuredCustomProviderNames` kind-aware | tests 5-9 |
| **WU3** | the probe: `csEntries` keyed by NAME + `csProbedUrl` (§5.1), per-key in-flight slots, `oprReadiness :: Text -> IO …`, `ollamaSectionNames`, `oprRefresh`, `ramFor`, the kind gate, the built-in-default rule (§5.2), the stale invariant comments | tests 10-13d; this is where `oprReadiness`/`prOllamaReadiness`/`adOllamaReadiness` and their test fan-out change together |
| **WU4** | the gateway: `customProviderDetailJson`, `handleProvidersAll` (per-name readiness), the create/update replies' per-name readiness (§5.3, five sites), `readinessFields`, `providerAuthStatusByName`, `resolveExistingTarget`, `resolveCreateTarget`, `seedCfg`, `customInfos` | tests 14-20 |
| **WU5** | the frontend: `offerable` + label arm, form value, per-kind `COPY` table, `hasAddress`/`isCustom`, `changeProblem`, and the `ProviderEditor` fixes (`:91`, the six `keyless` branches, `:103`/`:106`/`:145`) | tests 21-23d |

`make check` after each WU.
