# Ollama instances — Implementation Plan

**Design**: `docs/superpowers/specs/2026-12-17-ollama-instances-design.md` (round 5, gate passed)
**Requirements**: `docs/superpowers/requirements/2026-12-17-ollama-instances-requirements.md` (frozen) + **amendment A1** (`2026-12-17-ollama-instances-requirements-amendments.md`): a remote instance shows Running / No models / Status unknown, never "Not running" — a remote refusal is `RdUnknown` by design.
**Gate record**: `docs/superpowers/specs/2026-12-17-ollama-instances-triage.md`
**Branch**: `feat/typed-provider-instances`
**Date**: 2026-12-17

Method: strict TDD per unit. Each unit's RED test is written and **run against
the pre-unit tree, with the failure recorded in the commit message**, before its
implementation. A unit's commit is green: any unit that widens a signature also
updates every call site in the same commit, and its Files list names them.

**Every unit's commit runs `make check`** — build + `cabal test` + `hlint` +
frontend tests + frontend lint. That is Done-when 9, and it is the gate after
each unit, not only at the end.

---

## Starting facts, verified against the tree (not assumptions)

| Fact | Verification |
|---|---|
| `providerTypeForName` has exactly **one** production caller (`Registry.hs:202`) and **zero** test callers | `grep -rn providerTypeForName src/ test/` |
| `adOllamaReadiness` appears at **7** `src/` sites: `API.hs:248` (type), `API.hs:361` (wiring), `API.hs:987`, `5467`, `5639`, `5757` (four call sites), `Serve.hs:930` (binding) | `grep -rn adOllamaReadiness src/` |
| `adOllamaReadiness` appears in **17** test files; 37 of 40 occurrences are the single helper `noOllamaReadiness` (`test/Seal/TestHelpers/ApiTestHarness.hs:149-150`), imported by 21 files; the 3 exceptions are `ApiProvidersReadinessSpec.hs:36,174,193` | `grep -rl adOllamaReadiness test/ \| wc -l`, `grep -rn adOllamaReadiness test/ \| grep -v noOllamaReadiness` |
| `prOllamaReadiness` is at `Provider.hs:89` (type), `:282` (use), and bound in `Tui.hs:136`, `Serve.hs:411`; 19 test occurrences across 7 files, **all** `= noOllamaReadiness` except `ProviderSpec.hs:119,129,146` | `grep -rn prOllamaReadiness src/ test/` |
| `oprReadiness` is used at **9** sites in one test file: `OllamaReadinessProbeSpec.hs:144,151,164,200,230,255,263,454,456` | `grep -n oprReadiness test/Seal/Providers/OllamaReadinessProbeSpec.hs` |
| `ProviderConfig` is constructed at **21** test sites (6 positional: `TemplatesSpec.hs:332`, `FileSpec.hs:420`, `StateSpec.hs:244,245,340`, `ProviderIdentitySpec.hs:370`; 15 record: `RegistrySpec.hs:73,83,94,103,373,389,406,577,588`, `ApiProvidersSpec.hs:382,468,696,735`, `ProviderIdentitySpec.hs:112`, `OllamaReadinessProbeSpec.hs:443`) plus `emptyProviderConfig` (`File.hs:363`) | `grep -rn ProviderConfig test/ \| grep -v import` |
| `customProviderDetailJson` (`API.hs:5497`) passes the literal `"openai-compatible"` as `typeId`; `handleProvidersAll` (`API.hs:5469`) passes `Nothing` for readiness to every custom row | read `API.hs:5462-5471`, `5497-5500` |
| `resolveExistingTarget` (`API.hs:5675-5680`) returns `(name, "openai-compatible", vaultKeyNameForName name)`; its `typeId` is used at `API.hs:5758` (PUT reply) and its `lbl` at `handleProviderDelete` | read `API.hs:5675-5680` |
| `resolveCreateTarget` (`API.hs:5650`) accepts only `type: "openai-compatible"` for a custom name (`API.hs:5660`) | read `API.hs:5650-5670` |
| `seedCfg` (`API.hs:5605-5620`) seeds `pcDefaultModel` from `defModel` whenever the section has none | read `API.hs:5605-5625` |
| `readWithRefresh` distinguishes "address changed" from "never probed" via `csProbedKey` (`OllamaReadinessProbe.hs:165-170`); the test at `:216-233` asserts the answer is **synchronous** (`oprReadiness` returns `RdUnknown`, not `RdPending`) | read the module and the spec |
| `claimSlot` (`:216-224`) refuses whenever anything holds the slot; `refresh` then does nothing | read `OllamaReadinessProbe.hs:186-215` |
| `classifyOllamaReadiness` emits `RdNotRunning`/`RdNotInstalled` **only** for `OhDefaultLoopback`/`OhLoopback`; `OhOtherHost` refusal is `RdUnknown` (`:133-135`) | read `OllamaReadiness.hs:122-137` |
| `hostKindFor` is `host == "ollama.com"` over `hostOf`'s userinfo-stripped, port-stripped, lowercased authority (`:342-363`) | read the module |
| `ollamaNeedsKey` is `"ollama.com" \`T.isInfixOf\` base` over the whole URL (`Ollama.hs:101`) | read `Ollama.hs:96-101` |
| `vaultKeyNameForName` maps `-` → `_` (`Registry.hs:169`), so `my-endpoint` and `my_endpoint` collide; `validateProviderName`'s alphabet is `a-z0-9-` (`:128-130`) and `customProviderNames` already filters on it (`:464`) | read `Registry.hs:119-170` |
| `configuredBaseUrl` is `fromMaybe defaultOllamaBaseUrl (providerBaseUrl cfg "ollama")` (`:219`); `defaultRuntimeConfig` has `rcProviders = Map.empty` (`File.hs:400`) | read both |
| `resolveDefaultModelForName` has **6** production callers: `Session/Store.hs:343`, `Setup/State.hs:369`, `Setup/State.hs:386`, `ISA/Ops/Session.hs:391`, `Delegation/Worker.hs:920`, `Gateway/Setup.hs:706` | `grep -rn resolveDefaultModelForName src/` |
| `providerLabel` is `NAMES[p.name] ?? p.name` (`providers.ts:23`); `RESERVED = Object.keys(NAMES)` (`:97`); `offerable` is `[...builtIns.filter(n => n !== 'ollama'), CUSTOM]` (`:92`) | read `providers.ts` |
| `custom` in `NewProviderEditor.tsx:31` is **one** boolean driving four strings (`:59`, `:62`, `:69`, `:74`) | read the file |
| `keyless = p.auth === 'keyless'` (`ProviderEditor.tsx:50`) drives **six** branches (`:52,58,121,131,133,136`); `:125` is a seventh `keyless` use that must stay | `grep -n keyless ProviderEditor.tsx` |
| `ProvidersPage` renders **only** `setUp` rows (`ProvidersPage.tsx:22,38`) — an un-set-up provider is not listed | read the file |
| `providerMeta`'s `not-installed`/`not-running` wording ("on this machine") is unreachable for a remote instance (loopback-only states) | `OllamaReadiness.hs:133-135` |
| `changeProblem` checks only a **non-empty** address (`providers.ts:178-180`); `changeOf`/`addressCleared` send no `base_url` when empty and `requiresBaseUrl` is true (`:146,153-154`) | read `providers.ts` |
| `provider-unresolved` **is** in `TEST_FAILURES` (`providers.ts:64`) | read the file |
| `SomeProvider` is an existential (`Class.hs:355`) — a resolved provider's key is not inspectable | read `Class.hs` |
| `rcProviders` order is a `Map`, so `[providers.*]` decode order is alphabetical, not file order | `Toml.tableMap` + `Map` |

---

## File-scope discipline

Each unit declares every file it may touch, including the call sites a signature
change forces. Anything outside that list is a scope violation.

`seal-harness.cabal` and `test/Main.hs` are merge hotspots; **no new module is
added**, so neither is touched by this plan at all.

### The `adOllamaReadiness` widening (`IO OllamaReadiness` → `Text -> IO OllamaReadiness`)

Signature change in WU3. Exhaustive sites that break:

| File | What breaks |
|---|---|
| `src/Seal/Gateway/API.hs` | `:248` (type), `:361` (wiring to `seOllamaReadiness`), `:987`, `:5467`, `:5639`, `:5757` (four call sites) |
| `src/Seal/Gateway/Setup.hs` | `:147` (`seOllamaReadiness` type), `:198` (call), `:226` (`siOllamaReadiness`) |
| `src/Seal/Command/Serve.hs` | `:930` (binding) |
| `test/Seal/TestHelpers/ApiTestHarness.hs` | `:149-150` `noOllamaReadiness :: IO OllamaReadiness` → `Text -> IO OllamaReadiness`; **one edit absorbs 21 importing files** |
| `test/Seal/Gateway/ApiProvidersReadinessSpec.hs` | `:36`, `:174`, `:193` — `pure r` / `pure RdNoModels` / `pure RdNotRunning` → `\_ -> pure …` |

### The `oprReadiness` widening (`IO OllamaReadiness` → `Text -> IO OllamaReadiness`)

| File | What breaks |
|---|---|
| `src/Seal/Providers/OllamaReadinessProbe.hs` | `oprReadiness` field type, `mkOllamaProbes`, `readWithRefresh`, `readCached` |
| `src/Seal/Command/Serve.hs` | `:411` (`prOllamaReadiness = oprReadiness probes`), `:930` (`adOllamaReadiness = oprReadiness probes`) |
| `src/Seal/Tui.hs` | `:136` |
| `src/Seal/Command/Provider.hs` | `:89` (type), `:282` (call — passes the name; the `:280` guard on the literal `"ollama"` stays, it is the built-in-only TUI list) |
| `test/Seal/Providers/OllamaReadinessProbeSpec.hs` | `:144,151,164,200,230,255,263,454,456` (9 sites) + `waitForReadiness` helper at `:452-457` |
| `test/Seal/Command/ProviderSpec.hs` | `:119,129,146` (`pure RdNotRunning` etc. → `\_ -> pure …`) |
| `test/Seal/TestHelpers/ApiTestHarness.hs` | `:584` (`prOllamaReadiness = noOllamaReadiness`) |

### The `pcProviderType` field (WU0)

`ProviderConfig` gains a 4th field. Every construction breaks under
`-Wmissing-fields` + `-Werror`. 21 test sites (listed in Starting facts) plus
`emptyProviderConfig` (`File.hs:363`). **WU0 is the whole sweep** — the tree
does not build until it is done, which is why it is its own commit.

### The `readinessFields` / `providerDetailJsonFor` signature (WU4)

Both are `API.hs`-internal (not exported to tests):
`grep -rn 'readinessFields\|providerDetailJsonFor\|providerInfoJson' src/ test/`
returns only `API.hs` — no test calls them directly (`ApiProvidersReadinessSpec`
asserts through the HTTP endpoints).

---

## WU0 — `pcProviderType` and the fixture sweep

**Files**: `src/Seal/Config/File.hs` (the field, the codec line, `emptyProviderConfig`),
`test/Seal/Config/FileSpec.hs` (the round-trip tests below), the 21 test sites
listed above.

**RED**: no behaviour to assert — the RED is the build failure itself. Record it:
after adding the field, `make check` fails with `-Wmissing-fields` naming every
site; the commit message records the count (21 tests + `emptyProviderConfig`).

**GREEN**:

```haskell
data ProviderConfig = ProviderConfig
  { pcDefaultModel :: Maybe Text
  , pcBaseUrl      :: Maybe Text
  , pcModels       :: Maybe [Text]
  , pcProviderType :: Maybe Text
  }
```

`providerConfigCodec`:

```haskell
  <*> Toml.dioptional (Toml.text "provider_type") .= pcProviderType
```

and the two round-trip tests in `FileSpec.hs` that are **design test 20** in
both directions:

- a section with `provider_type = "ollama"` survives `saveRuntimeConfig` →
  `loadRuntimeConfig`;
- a section whose `pcProviderType` is `Nothing` writes **no** `provider_type`
  line at all (the **write** side of Constraint 7 / rollback — a load-only
  assertion cannot see a stray key being emitted).

**Done when**: `make check` green with the field added and every fixture
setting `pcProviderType = Nothing`. No behaviour has changed — every existing
test passes unchanged.

---

## WU1 — `instanceKind`, `resolvedKind`, `kindLabel`

**Files**: `src/Seal/Providers/Registry.hs`, `test/Seal/Providers/RegistrySpec.hs`.

**RED** (`RegistrySpec.hs`) — design test numbers in brackets:

- [design 1] `instanceKind` on a built-in name → that kind, **regardless** of
  `provider_type` in its section (a built-in's name fixes its kind).
- [design 2] `instanceKind` on a custom name with no `provider_type` →
  `Right OpenAICompatibleProvider` (today's meaning).
- [design 3] `instanceKind` on a custom name with `provider_type = "ollama"` →
  `Right OllamaProvider`.
- [design 4] `instanceKind` on `provider_type = "foo"` → `Left` whose message
  names the value, the key, and the two that work.
- [design 4b] `provider_type = ""` → `Left` (not "absent").
- [design 4c] `provider_type = "Ollama"` (wrong case) → `Left`.
- [design 4d] `resolvedKind` on a `Left` → `Nothing`; `configuredCustomProviderNames`
  on such a name is not configured. (4d's **third** clause —
  `providerAuthStatusByName` → `"none"` — is **WU4's**, see there:
  `providerAuthStatusByName` lives in `API.hs:5538` and is **not exported**
  (`module Seal.Gateway.API` export list), so it can only be asserted over
  HTTP, in WU4's `ApiProviders*.hs` files.)
- [design 8b] `instanceKind` on a section key failing `validateProviderName`
  (e.g. `my_endpoint`) → `Left` — it must **not** fall through to the
  OpenAI-compatible default (the round-3 security finding).
- [design §2.2] `kindLabel` on a `Left` → `"unknown"` (not
  `"openai-compatible"`).
- [design §2.4] `resolveDefaultModelForName` for a `Left` name still returns a
  `ModelId` (no crash), and for an Ollama instance returns
  `defaultModelFor OllamaProvider`.

**GREEN**: add to `Registry.hs`:

```haskell
instanceKind :: RuntimeConfig -> Text -> Either Text KnownProvider
resolvedKind :: RuntimeConfig -> Text -> Maybe KnownProvider
resolvedKind cfg name = either (const Nothing) Just (instanceKind cfg name)
kindLabel :: RuntimeConfig -> Text -> Text
kindLabel cfg name = either (const "unknown") providerLabel (instanceKind cfg name)
instanceKindError :: Text -> Text -> Text
```

`instanceKind`'s first case is the built-in `parseProvider`; the `Nothing` case
guards `validateProviderName` **before** the `Map.lookup`, then reads
`pcProviderType`. **Remove** `providerTypeForName` and rewrite
`resolveDefaultModelForName` to `case instanceKind cfg name of Right kp ->
defaultModelFor kp; Left _ -> defaultModelFor OpenAICompatibleProvider` after
the configured-default branch.

**Done when**: design tests 1-4d (plus the §2.2/§2.4/8b items) are green, `providerTypeForName` is gone and the
build still passes (`grep -rn providerTypeForName src/ test/` → no hits),
`make check` green.

---

## WU2 — `resolveOllamaInstance` and the resolver dispatch

**Files**: `src/Seal/Providers/Registry.hs`, `test/Seal/Providers/RegistrySpec.hs`.

**RED** — design test numbers in brackets:

- [design 5] `resolveProviderByName` for an Ollama instance at a **LAN** address
  with no key → `Right`. The observable form: drive a completion against a local
  listener and assert **no `Authorization` header** arrives (a `SomeProvider`
  is an existential; the pattern `OllamaSpec`/`OpenRouterSpec` already use).
- [design 6] `resolveProviderByName` for an Ollama instance with no `base_url` →
  `Left` naming the address requirement, and no HTTP request is made.
- [design 6b] **A stored key IS sent for a non-cloud instance** (Constraint 1,
  second clause). With `PROVIDER_APIKEY_ARRAKIS_OLLAMA` in the vault and a
  **LAN** address, `resolveProviderByName` resolves **with** the key: drive a
  completion against a local listener and assert an
  `Authorization: Bearer <key>` header arrives. Negative control is [design 5]
  (no key stored → no header).
- [design 6c] A stored key at a cloud host (`hostKindFor == OhCloud`) is sent
  (guard).
- [design 6d] A cloud host with **no** usable key is still a `Left` ("Ollama
  Cloud needs an API key") — never a keyless client pointed at `ollama.com`.
- [design 6e] A `VaultLocked` (or no vault handle) on a non-cloud address
  resolves **keyless** rather than erroring.
- [design 7] `resolveProviderByName` for an OpenAI-compatible instance is
  unchanged (guard: still requires a key) — the existing test stays green.
- [design 8] Vault injectivity: an Ollama instance reads
  `vaultKeyNameForName name`. With a vault holding only `OLLAMA_API_KEY`, an
  Ollama instance at a **LAN** address still resolves keyless (no `Authorization`
  header).
- [design 8b] Two names that would collide (`my-endpoint`, `my_endpoint`) cannot
  both be instances — the second fails `validateProviderName` and is not an
  instance at all, so `vaultKeyNameForName` is never reached for it.
- [design 8c] `resolveOllamaInstance`'s cloud test is exact host: an instance at
  `http://ollama.com.attacker.tld` resolves **keyless** (a listener asserts no
  `Authorization` header) — never as cloud.
- [design 9] `configuredCustomProviderNames`: an Ollama instance with a base URL
  and no key is configured; an OpenAI-compatible instance with a base URL and no
  key is not (guard, existing test); a `Left` kind is never configured.

**GREEN**: add `resolveOllamaInstance` — reads the vault **first**
(`vaultKeyNameForName name`) and passes the key to `mkOllama` when one is
stored, on **any** host (design §4.2: a stored key IS sent — `withHeaders`,
`Ollama.hs:614-617`, puts it on the wire). Only when no key is available does
the host decide: `hostKindFor baseUrl == OhCloud` → `Left` ("needs an API key");
otherwise keyless. The cloud test is `hostKindFor` — **not** `ollamaNeedsKey`;
a `VaultLocked` on a non-cloud address degrades to keyless rather than
erroring. Then dispatch in `resolveProviderByName` on `instanceKind` and make
`configuredCustomProviderNames` kind-aware.

`providerAuthStatusByName` is **not** touched in WU2 — it lives in
`API.hs:5538`, is not exported, and its tests (design **6f**, and 4d's third
clause) can only be written against the HTTP surface. It and those tests belong
to **WU4**.

**Done when**: design tests 5-9 (incl. 6b-6e, 8b, 8c) are green, existing
`resolveProviderByName` tests green, `make check` green.

---

## WU3 — the per-instance probe

**Files**: `src/Seal/Providers/OllamaReadiness.hs`,
`src/Seal/Providers/OllamaReadinessProbe.hs`,
`src/Seal/Command/Provider.hs` (`prOllamaReadiness` type + `:282`),
`src/Seal/Command/Serve.hs` (`:411`, `:930`), `src/Seal/Tui.hs` (`:136`),
`src/Seal/Gateway/API.hs` (`:248`, `:361` and the four call sites → WU4 may
defer the *behaviour* of those call sites, but the signature must compile
here), `src/Seal/Gateway/Setup.hs` (`:147,198,226`),
and the tests named in File-scope discipline.

**RED** — design test numbers in brackets:

- [design 10] `classifyOllamaReadiness` with `OhOtherHost` and tags that would
  not fit in this machine's RAM → `RdReady n`, **never** `RdNoFittingModel`.
- [design 11] The same tags with `OhDefaultLoopback` → `RdNoFittingModel`
  (guard).
- [design 11b] An `OhOtherHost` refusal is `RdUnknown`, **not** `RdNotRunning`
  (guard for amendment A1 and for `OllamaReadinessSpec.hs:38-40`).
- [design 12] Two instances at two addresses get two answers: one ready, one
  not — the cache is keyed per NAME. Plus: `oprReadiness name` for a name whose
  kind is NOT Ollama → `RdPending` and **no request** (the listener asserts zero
  hits).
- [design 13] An address edit re-probes that instance only, and the read that
  follows answers for the **new** address **synchronously**
  (`OllamaReadinessProbeSpec.hs:216-233` is the model) — not `RdPending`. It
  also succeeds while another instance's probe is in flight.
- [design 13b] Two instances with different addresses probe concurrently without
  either being refused by the single-flight slot.
- [design 13c] An Ollama kind with **no** `base_url`: the built-in `ollama`
  still probes `defaultOllamaBaseUrl` (guard for `:263-270` and for a fresh
  install, `rcProviders = Map.empty`), while a *custom* Ollama-kind name with no
  `base_url` is `RdPending` with no probe.
- [design 13d] Two names on one `base_url` keep two entries; neither name's
  result is shown for the other.

**GREEN**:

- `CacheState`: `csEntries :: Map Text Entry` keyed by **name**,
  `csProbedUrl :: Map Text Text`, `csInFlight :: Map Text ()` — **per key**,
  where the key is `(name, url)` so a TTL refresh in flight for the name cannot
  refuse the synchronous address-changed probe.
- A **global ceiling of 4** on concurrent probes alongside the per-key slots.
- `oprReadiness :: Text -> IO OllamaReadiness`; gate on
  `resolvedKind cfg name == Just OllamaProvider` **before** any URL lookup
  (no probe, no cache entry for a non-Ollama kind); the built-in keeps
  `defaultOllamaBaseUrl` when its section is absent.
- `oprRefresh` walks `ollamaSectionNames cfg` (the literal plus every custom
  Ollama-kind name), one `refresh` per section.
- `ramFor OhOtherHost _ = Nothing` in `classifyOllamaReadiness`.
- Update the two stale invariant comments (`OllamaReadinessProbe.hs:19-23`,
  spec `:101`, `:179`).

**Done when**: design tests 10-13d green; the 9 `oprReadiness` probe-spec sites and the
3 `ProviderSpec` sites are updated and green; `make check` green.

---

## WU4 — the gateway surface

**Files**: `src/Seal/Gateway/API.hs` (the sites listed in File-scope discipline —
including `providerAuthStatusByName` at `:5538`),
`test/Seal/Gateway/ApiProvidersSpec.hs`,
`test/Seal/Gateway/ApiProvidersReadinessSpec.hs` (design 6f and 4d's third
clause are asserted here: `providerAuthStatusByName` is not exported, so the
HTTP surface is the only place they can live).

**RED** — design test numbers in brackets:

- [design 14] `POST /api/providers {name:"arrakis-ollama", type:"ollama",
  base_url, default_model}` → 201, `type: "ollama"`, and the config section
  carries `provider_type = "ollama"` with **no** `default_model` seeding beyond
  what was sent.
- [design 15] Same with no `api_key` and the vault **closed** → 201; nothing is
  stored.
- [design 15b — Constraint 1, "stored" half] POST `type:"ollama"` **with**
  `api_key` → the vault holds it at **`PROVIDER_APIKEY_ARRAKIS_OLLAMA`**
  (`vaultKeyNameForName name`), never at `OLLAMA_API_KEY`; and the reply
  echoes no key. Without this, `resolveCreateTarget` could store under the
  built-in's key name and every other test would still pass — the key would be
  silently stored where `resolveOllamaInstance` never looks.
- [design 16] `GET /api/providers/all` emits the instance with `type: "ollama"`,
  the address **exactly as typed** (`baseUrl` echoes `http://arrakis.local:11434`
  with no trim/normalise — Done-when 4's gateway-side half, which a
  normalisation in `seedCfg` would otherwise slip past), and its `readiness`;
  a custom OpenAI-compatible instance still emits neither.
- [design 16b] `POST /api/providers/arrakis-ollama/test` reads the daemon's
  `/api/tags` (a local listener answers; the test reports the listed models).
- [design 17] `PUT` on the instance with a body carrying `provider_type` does
  not change the kind — **and the reply echoes `type: "ollama"`**
  (`resolveExistingTarget`). Done-when 6's *name* half has no dedicated
  assertion: the PUT route is addressed by name and has no rename field, so
  there is no path that could rename it; the plan adds none.
- [design 18] `DELETE` on the instance removes its section; `DELETE` on `ollama`
  still resets.
- [design 19] `GET /api/providers` includes the configured Ollama instance; its
  `type` is `"ollama"`.
- [design 19b] `PUT /api/providers/default {provider:"arrakis-ollama"}` → 200,
  and the new-session provider list offers it.
- [design 19c] `PUT /api/providers/arrakis-ollama {base_url, default_model}` →
  200 and both are stored.
- [design 6f] `providerAuthStatusByName` probes first, asserted over HTTP via
  `authStatus` in `GET /api/providers/all`: key present → `"api-key"` (both
  host kinds); locked → `"vault-locked"`; no key → `"keyless"` on a non-cloud
  host and `"none"` on a cloud host.
- [design 4d, third clause] an instance whose `provider_type` is unresolvable
  reports `authStatus: "none"` (the row must not read as set up).
- [design 20] **lives in WU0** (`FileSpec.hs` — a config-level decode/encode
  test, not a gateway one; WU4's Files cannot host it). One extra fixture note
  for whoever writes it: build it inline with `T.unlines` and put the
  `[providers.<name>]` table **before any other top-level table**, because the
  normalizer bug (`File.hs:693`) is out of scope and would otherwise fail it
  for an unrelated reason.

**GREEN**:

- `resolveCreateTarget` accepts `type: "ollama"`; `seedCfg` writes
  `pcProviderType` and seeds `pcDefaultModel` only from the body.
- `customProviderDetailJson` takes `cfg`, passes the instance's kind as
  `typeId`, and gets its own readiness value.
- `handleProvidersAll` passes each custom row's own readiness (`readinessForName`),
  not `Nothing`.
- `resolveExistingTarget` returns `kindLabel cfg name`.
- `customInfos` emits `kindLabel cfg name`.
- `readinessFields :: Maybe OllamaReadiness -> Bool -> ReadinessKeyCasing -> [Pair]`
  (`isOllama` from the kind); `providerDetailJsonFor` guard uses it and drops
  the `|| name == "ollama"` special case.
- `providerAuthStatusByName` is kind-aware and **probe-first** (§4.3) — it is
  not exported, so its tests are the HTTP ones listed above.
- `providerInfoJson` (`API.hs:5427`, readinessFields's second caller) and its
  caller at `API.hs:987-989` are updated with `readinessFields` — compile-forced,
  named so the enumeration is complete.
- The four `adOllamaReadiness` call sites become per-name lookups for Ollama-kind
  names only; the create/update replies use the created/updated name.

**Done when**: design tests 14-20 green (plus 6f and 4d's third clause, asserted over HTTP); `make check` green.

---

## WU5 — the frontend

**Files**: `frontend/src/core/settings/providers.ts`,
`frontend/src/core/api/providers.ts`,
`frontend/src/ui/settings/NewProviderEditor.tsx`,
`frontend/src/ui/settings/ProviderEditor.tsx`,
`frontend/src/core/settings/providers.test.ts`,
and two **new** UI test files: `frontend/src/ui/settings/ProviderEditor.test.tsx`
(the name-vs-type predicate and the placeholder) and
`frontend/src/ui/settings/NewProviderEditor.test.tsx` (the form renders Name,
Address, key and model for the instance kind — Done-when 1 at the UI level).
There is no existing UI test for either component.

**RED** (`providers.test.ts`) — design test numbers in brackets:

- [design 21] `offerable` includes the new option in the right position, and it
  renders **"Ollama (another machine)"** — not `ollama-instance` — and
  `ollama-instance` is **not** in `RESERVED`.
- [design 22] `newProviderProblem` refuses a missing name, address or default
  model, and accepts an empty key for the instance kind.
- [design 22b] `newProviderBody` on the instance branch sends the typed address
  **verbatim** — `http://arrakis.local:11434` comes back unchanged, with no
  `/v1` appended.
- [design 22b — Constraint 1, "stored" half] `newProviderBody` on the instance
  branch includes `api_key` when one was typed and omits the field when not
  (`{...}` vs `{api_key: 'k'}`), so "typed in the form" reaches the gateway.
- [design 22c] `changeProblem` refuses an empty address **for an Ollama
  instance** (scoped: `p.type === 'ollama' && p.name !== 'ollama'`), and a
  generic `openai-compatible` instance's behaviour is **unchanged** (guard —
  Constraint 6 is frozen: its empty-address Save still does nothing, as today).
- [design 23] A provider row with `type: 'ollama'` and a readiness renders its
  badge.
- [design 23e] **`isSetUp` / `splitProviders` treat an Ollama instance as
  configured**: a row with `type: 'ollama'`, `name !== 'ollama'` lands in
  `setUp` (Done-when 2 — the Providers list renders `setUp` rows only,
  `ProvidersPage.tsx:22,38`), and `providerPill` gives it `No key needed` when
  keyless. This is the `isCustom` widening, which had no test of its own.

**RED** (`NewProviderEditor.test.tsx`, new) — no UI test for this form exists:

- [design 23a] Choosing the instance kind renders **Name, Address (with the
  non-`/v1` placeholder), API key and Default model** — the fields are gated by
  `custom` today (`NewProviderEditor.tsx:50-65`), which the per-kind change must
  open for the instance kind. This is the test that covers Done-when 1 at the UI
  level, not only at the pure-function level.

**RED** (`ProviderEditor.test.tsx`, new) — design test numbers in brackets:

- [design 23b] An Ollama instance's keyless sentence is `This Ollama needs no
  key.` (not "on this machine").
- [design 23c] An Ollama instance's only destructive button reads
  **`Remove provider`** (not `Reset to defaults`), its dialog is
  `Remove {name}?`, and after it the selection is cleared — the predicate on
  every `keyless` branch is `p.name === 'ollama'`.
- [design 23d] The built-in `ollama` keeps its existing keyless sentence and
  Reset dialog (guards for the name-vs-type predicate), and an instance's
  `Test connection` result still renders `{name} answered · N`
  (`ProviderTestResult.tsx:15` — the one `keyless` use that stays).
- [design 23b, §7.3] An Ollama instance's editor Address field carries the
  non-`/v1` placeholder and the `Where Ollama answers.` hint.

**GREEN**:

- `providers.ts`: `OLLAMA_INSTANCE` form value; `offerable` shape
  `[...builtIns.filter(n => n !== 'ollama'), OLLAMA_INSTANCE, CUSTOM]`;
  `newProviderProblem`/`newProviderBody` branch; `isCustom` widened;
  `changeProblem` refuses an empty address **for the instance kind only**
  (`p.type === 'ollama' && p.name !== 'ollama'`) — **not** on
  `requiresBaseUrl`, which would change the generic kind against Constraint 6.
- `api/providers.ts`: `NewProvider.type` union.
- `NewProviderEditor.tsx`: the option label arm (ternary, **not** a `NAMES`
  entry — that would reserve the word), a per-kind `COPY` record for the
  placeholder / key hint / model hint.
- `ProviderEditor.tsx`: `:91` keyless sentence; the six `keyless` branches
  (`:52,58,121,131,133,136`) re-predicated on `p.name === 'ollama'`; `:125`
  stays; `:103` placeholder per kind; `:106` hint; `:145` remove-dialog clause.

**Done when**: design tests 21-23d (incl. 23a) green; `npm test` (vitest) and `npm run lint` clean;
`make check` green.

---

## Final verification

- `make check` green (build + test + lint + frontend-test + check-agents).
- The **full** suite, not only the new specs.
- `make coverage` — the frontend thresholds are gated
  (`.coverage-thresholds.json`: `frontend-core` lines 90 / branches 76 /
  functions 86 / statements 86; `frontend-ui` lines 17). `blockPRCreation: true`.
- **Mutation check**: after each spec goes green, break the implementation and
  confirm the spec goes red. The ones that pass vacuously if written naively:
  the `hostKindFor`-vs-`ollamaNeedsKey` test (a test that only checks "resolves"
  passes with the substring version), the kind gate on `oprReadiness` (a
  zero-hit assertion must actually run), the synchronous address-changed answer
  (a `waitForReadiness` poll would pass on `RdPending`), and the name-vs-type
  predicate (swapping `p.name` for `p.type` must turn 31/32 red).
- **Human runs it** before the PR is marked ready: create an Ollama instance in
  the web UI pointing at a daemon, see its badge, and confirm the instance is
  removable and its address editable.

## Risks carried from the design

- **The SSRF floor runs only in the probe** (`probeTargetFor`), never on the
  chat / `/test` path (`Ollama.hs:402,445` use bare `parseRequest`). True today
  for `[providers.ollama]`; this change widens it to N operator-created
  instances. **Pre-existing, filed separately** — not this plan's to close.
- **The config normalizer bug** (`File.hs:693`, `Toml.Branch _ (Just _) _ -> tree`)
  drops a `[providers.<name>]` section written after another top-level table.
  Out of scope (requirements). Design test 20's fixture layout avoids it (see
  WU0).
- **The probe cache grows** as instances come and go; a deleted instance's
  entry is never read again. Bounded by the number of `[providers.*]` sections.
- **`vaultKeyNameForName` maps `-` → `_`**, so two names can collide — guarded
  by `validateProviderName` running first (WU1's `instanceKind` refuses a
  non-grammar key).
- **`changeProblem` allows an empty address for the generic OpenAI-compatible
  kind** — clearing the box and pressing Save is a silent no-op today
  (`providers.ts:178-180`). **PRE-EXISTING**, and Constraint 6 is frozen, so
  WU5 scopes the check to the instance kind and leaves the generic kind's
  behaviour byte-identical (design §7.1, test 22c). Filed separately.

## Deliberately not done

- No new `KnownProvider` constructor; `Seal.Providers.Ollama` and
  `Seal.Providers.OpenRouter` are untouched.
- No change to `validateProviderName`, `vaultKeyNameForName`, the CRUD route
  shapes, or the Settings page's list machinery.
- No readiness for generic OpenAI-compatible instances; no keyless
  OpenAI-compatible.
- No instance kind other than Ollama; no `/provider list` change in the TUI;
  no setup-wizard change.
- No config migration; no `provider_type` for a built-in section; no
  `provider_type` write on PUT.
- No change to the generic OpenAI-compatible kind's empty-address behaviour
  (Constraint 6) — the same gap there is pre-existing and filed separately.
- No change to the built-in `ollama`'s keyless rule: it stays keyless on a
  non-cloud address however the vault looks; only an **instance** probes the
  vault first (§4.3).
