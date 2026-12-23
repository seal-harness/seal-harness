# llama.cpp provider — Design

**Status**: approved by the Design Review Gate, round 5 (2026-12-22).
Reviewers: architect, security, product, designer, cto — all five APPROVE.
Rounds 1–4 raised real findings (see the triage table); round 5 raised none.
One requirement amendment (A1, loopback-only "Not running") is with the
operator.
**Requirements**: `docs/superpowers/requirements/2026-12-22-llama-cpp-provider-requirements.md`
(approved 2026-12-22, frozen; 5 decisions taken). Every decision below is
measured against that document and cites its requirements.
**Branch**: `feat/llama-cpp-provider`

> Verified against a live router-mode `llama-server` on this machine
> (`127.0.0.1:9931`, build b12970) — see the requirements doc's "Notes for the
> design phase" for the observed wire shapes.

---

## Triage (rounds 1–4)

Every finding below was checked against the source before it was accepted. The
table is one list for all four rounds; the "reviewer" column carries the round
suffix.

Round 1: Security returned CHANGES REQUIRED; architect, product, designer and
CTO timed out and were re-run.

| # | Finding | Reviewer | Bucket | Action |
|---|---|---|---|---|
| S1 | A locked vault makes the built-in llama.cpp row "not set up" (`isSetUp` reads `auth`, not the kind) | Security | IN SCOPE | §4.4 + §7: a keyless kind is set up whatever its auth says; its readiness badge outranks the vault-locked pill |
| S2 | `optionalVaultKey` swallows every vault error, so a broken vault looks like a 401 | Security | IN SCOPE | §2.3: per-error rule; only "no key" and "locked" read as keyless; a backend fault is a `Left` |
| S3 | The keyless table could mean "keyless ⇒ send no key", dropping a stored key | Security | IN SCOPE | §3: `orAllowKeyless` decides only whether a *missing* key is an error; the header is built from `orApiKey` when present |
| S4 | `POST /api/providers/:name/test` answers 500 when the vault is not open, so Done-when 5 fails on a keyless install | Security | IN SCOPE | §5: the vault-handle precondition is skipped for a keyless kind |
| S5 | A fourth `READINESS` array (`core/api/providers.ts:81`) is missing from the design — `loading` would decode to `null` | Security | IN SCOPE | §4.1 + §9: added to the map, with a decoder-level test |
| S6 | `providerMeta` has no kind to switch on, so llama.cpp would say "No answer from Ollama" | Security | IN SCOPE | §7: the wording switches on `p.type` |
| P1 | `ProviderIcon` fetches an operator-set URL with no SSRF floor, no body cap, and follows a link inside the HTML | Security | PRE-EXISTING | filed as an issue (§10) |
| P2 | `bearerHeaders` sends OpenRouter's `HTTP-Referer`/`X-Title` to every OpenAI-compatible host | Security | PRE-EXISTING | filed as an issue (§10); llama.cpp uses `openAiHeaders` (§3) |
| P3 | `testModel` falls back to the global `rcDefaultModel`, so another provider's model can be sent in a test | Security | PRE-EXISTING | noted in §10 |
| I1 | Ollama wording still reaches a llama.cpp card in the wizard footer hint (`ProviderStep.tsx:109`), the `DownNotice` title (`:202`) and the `no-models` arm (`:200`) | Designer | IN SCOPE | §6: all three spelled out per kind and per state |
| I2 | The wizard's own `readinessPill` / `NAMES` / `ABOUT` (`ui/setup/providers.ts:3-32`) were missing — a loading card renders no pill, and a llama.cpp card shows a raw label | Designer | IN SCOPE | §4.1 + §6: added, with the wizard-side kind rule (keyed on `id`, since `ProviderCard` has no `type`) |
| I3 | Decision 4's empty default model renders a blank row line with no reason | Designer | IN SCOPE | §7: explicit "No model chosen yet" line and picker state |
| C1 | `defaultModelFor = ModelId ""` is **seeded into config.toml** by `seedProviderDefaults` and `resolveCreateTarget`/`seedCfg` | CTO | IN SCOPE | §2: an empty default is never seeded, at either site; two RED tests |
| C2 | `probedKind _ = False` reintroduces the wildcard the repo bans | CTO | IN SCOPE | §4.4: all seven constructors enumerated |
| C3 | Wizard `readinessPill` has no `loading` arm | CTO | IN SCOPE | already fixed (I2) |
| C4 | No test pins `mkOpenRouter`/`mkOpenAICompatible` still `orAllowKeyless = False` — Constraint 6's backstop | CTO | IN SCOPE | test 47; §12 counts corrected |
| C5 | `RdReady 0` re-purposes an existing constructor; a new one is strictly smaller | CTO | IN SCOPE | §4.1: `RdReadyUnknown` replaces it — `RdReady !Int` invariant and its tests untouched |
| C6 | CLI `/provider test` and `/provider add` are gated by `withVaultHandle`, the same S4 defect one surface over | CTO | IN SCOPE | §8: the gate uses §5's `needsVaultHandle` |
| C7 | `testModel` falls back to the global `rcDefaultModel`, newly reachable now that `/test` runs with no vault | CTO | IN SCOPE | §5: the fallback is per-kind — llama.cpp uses only its own default or the posted model |
| P1 | `ProviderEditor.tsx` absent from the file map: keyless arm says "This Ollama needs no key." and hides the key field; vault-locked banner; remove instead of reset; `/v1` placeholder | Product | IN SCOPE | §7: the editor is added to the map and made kind-aware (four sub-fixes) |
| P2 | Wizard `readinessPill` has no `loading` arm | Product | IN SCOPE | already fixed (I2) |
| P3 | `ConnectResult.tsx:89` pins `keyless = card.id === 'ollama'`, so a llama.cpp card claims "Key checked: yes" | Product | IN SCOPE | §6: the keyless test follows the kind list |
| P5 | Done-when 3 "Not running" is narrowed by the design citing amendment A1 | Product | **operator decision** | an amendment to *this* doc, recorded (see §4.2 note) |
| R1 | A pure kind predicate skips the vault gate for an `ollama.com` Ollama endpoint | Security r2 | IN SCOPE | §5: only llama.cpp is exempt; every other kind keeps today's 500 (security r3 F1) |
| R2 | S1 fix untested; a backend fault mapped to `vault-locked` still renders "needs a key" | Security r2 | IN SCOPE | §4.4: a backend fault is `"none"`→ no; see below — a distinct rule, plus the two RED tests |
| R3 | `VaultBackendError` text reaches an HTTP error body uncapped | Security r2 | IN SCOPE | §2.3: a fixed sentence, the raw `t` is never the browser's text |
| A1 | Both `resolveProvider` snippets elide the `Left` arm (no `IO` shape) | Architect r2 | IN SCOPE | §2.3: both written in the real `do`/`case` shape |
| A2 | `Setup.hs:352` `readinessKeys` binds `RdReady n` unconditionally — "no change" was wrong | Architect r2 | IN SCOPE | §4.1 + §9: the `n > 0` guard is a listed change |
| A3 | `probeWithModels` signature change not traced to `probeOnce` (exported, 3 test callers) and `refreshOne` | Architect r2 | IN SCOPE | §4.3: the seam takes the name; `probeOnce`/`refreshOne` and the spec listed |
| A4 | `GET /api/providers` would emit `readiness: "pending"` for a llama.cpp instance until `instanceUrl` widens | Architect r2 | IN SCOPE | §5: the probe-side dependency named, with a test |
| A5 | `providerAuthStatus` has no `do` block; `vault-locked` for a backend fault is an invented status | Architect r2 | IN SCOPE | §4.4: restructured to `do`; backend fault → `"none"` like `probeVault` |
| A6 | Several line citations are off | Architect r2 | IN SCOPE | corrected in this revision |
| X1 | `providerAuthStatusByName`'s `LlamaCppProvider` instance branch still returns `"vault-locked"` (and does so even with no key stored) | CTO r3 | IN SCOPE | §4.4: the instance branch uses `optionalVaultKey` too; test 53 gains an instance row |
| X2 | `DELETE /api/providers/llama-cpp` 500s "vault not configured" before reaching `resetsSection` | CTO r3 | IN SCOPE | §5: the delete gate follows `needsVaultHandle`; new test |
| X3 | Test 52 mixes a gateway wire fact and a Setup render fact | CTO r3 | IN SCOPE | split into 52a/52b |
| X4 | The empty-model 400 is a *different* message from the frozen "model 'x' not found" | CTO r3 | CONSTRAINT CORRECTION | §2 (Decision 4 bullet) states which 400 is which; no requirement change |
| Y1 | `needsVaultHandle` had an address-dependent Ollama arm (`ollamaNeedsKey`), disagreeing with the resolver and changing existing Ollama behaviour | Security r3 | IN SCOPE (and a Constraint-6 risk) | §5: only llama.cpp is exempt — every other kind keeps today's 500 |
| Y2 | llama.cpp instance still hit `instanceAuthStatus` → `vault-locked` / `keyless` on a broken vault | Security r3 | IN SCOPE | §4.4: its own arm through `optionalVaultKey` |
| Y3 | `optionalVaultKey` returns `Either Text …`, so `Left (vaultErrText e)` was a type error — or a raw-`t` leak if widened | Security r3 | IN SCOPE | §2.3: both snippets read `Left e -> Left e` |
| Y4 | `handleProviderTest`'s edit shape never written: `sdResolveProvider` must be reachable with no handle | Security r3 | IN SCOPE | §5: the new head given, plus §9 |
| G1 | Wizard `readinessPill` still no arm for `ready-unknown` | Designer r3 | IN SCOPE | same as F3 |
| G2 | `ProviderEditor` reset label/dialog still Ollama-only | Designer r3 | IN SCOPE | same as F1 |
| G3 | **The Add form is not wired for the new option**: `custom`/`keyless`/`COPY`/onChange — Name/Address fields vanish, Create can never fire, `/v1` placeholder | Designer r3 | IN SCOPE | §7: `custom`/`keyless`/`COPY`/`onChange` updated |
| G4 | The footer hint is one sentence for three blocked states and wrong for `loading` | Designer r3 | IN SCOPE | §6: per-state hint |
| A7 | `GET /api/providers` built-in rows get readiness from ONE `adOllamaReadiness "ollama"` call (`:1026`) and gate on `p == OllamaProvider` (`:5542`) | Architect r3 | IN SCOPE | §4.4: fetch per known provider name; both lines added |
| A8 | `instanceKindError` still advertises two `provider_type` values | Architect r3 | IN SCOPE | already in §2.1 (three values) |
| Z1 | §4.4 table row still routed llama.cpp instances to `instanceAuthStatus` (re-creating `vault-locked` / fail-open `keyless`) | Security r4 | IN SCOPE | §4.4: the row keeps `OllamaProvider -> instanceAuthStatus` and adds a separate llama.cpp case |
| Z2 | `needsVaultHandle` keyed on the name, not the resolved kind — two resolution paths | Security r4 | IN SCOPE | §5: routed through `resolvedKind` |
| Z3 | §9 / §12 still told the implementer to put `probedKind` at `:5674` and omitted `:1026` | Architect r4 | IN SCOPE | §9, §12 corrected; §4.4 is the canonical list |
| Z4 | DELETE-gate justification wrong: a llama.cpp key is *optional*, so skipping `removeVaultKeys` would orphan it | CTO r4 | IN SCOPE | §5: the gate decides only the 500; `removeVaultKeys` still runs with a handle; test 55 |
| Z5 | §9 rows named only `'loading'`, not both wire values | Designer r4 | IN SCOPE | §9 rows now name `'loading'` and `'ready-unknown'` |
| Z6 | "five sites" was seven (with `:94`); `unknown` had no llama.cpp copy | Product r4 | IN SCOPE | §7 count corrected; §6 states `unknown` is not blocking |
| D3 | "Not running" for a remote address (Done-when 3) | Security | CONSTRAINT CORRECTION | §4.2 note stands: amendment A1's host-kind rule, unchanged |

---

## 1. The shape of the change

llama.cpp's server speaks the OpenAI-compatible protocol, so the client already
exists: `Seal.Providers.OpenRouter` / `Seal.Providers.OpenAIStream` (SSE
decoding, `reasoning_content` → `StreamThinkingChunk`, tool-call assembly, usage
chunks). What the client cannot do today is **work with no API key** — it fails
closed with `needsKeyText` (`OpenRouter.hs:545-580`).

So the change is in four parts:

1. **A new provider kind**, `LlamaCppProvider` — built-in *and* instance kind
   (Decision 1).
2. **A keyless-capable OpenAI-compatible client** — the same `OpenRouter` value
   with one new field saying "a missing key is allowed" (Decision 5).
3. **A llama.cpp readiness probe** — `/health` + `/v1/models`, a new
   **Loading model** state, and a kind-aware probe gate (Decision 3).
4. **Surfaces** — the CRUD API, the wizard, the terminal commands, and the
   frontend's dropdowns, pills and forms.

Nothing in the existing Ollama paths changes behaviour. Requirement
Constraint 6 ("nothing changes for any provider that exists today") is the
hard boundary of every decision below.

---

## 2. The provider kind

`Seal.Providers.Registry`:

```haskell
data KnownProvider
  = AnthropicProvider
  | OllamaProvider
  | OllamaCloudProvider
  | OpenRouterProvider
  | OpenAIProvider
  | OpenAICompatibleProvider
  | LlamaCppProvider          -- new
```

Every totality function gains one branch; the compiler forces the list.

| function | `LlamaCppProvider` |
|---|---|
| `providerLabel` | `"llama-cpp"` |
| `vaultKeyName` | `"LLAMA_CPP_API_KEY"` |
| `defaultModelFor` | `ModelId ""` — **no hardcoded model** (Decision 4) |
| `providerBaseUrlFor` | `defaultLlamaCppBaseUrl` = `"http://localhost:9931"` (Decision 2) |
| `providerRequiresBaseUrl` | `False` (the built-in has a default) |
| `providerRequiresName` | `False` |
| `staticModelsFor` (`API.hs`) | `[]` |
| `providerDisplayName` (`Setup/State.hs`) | `"llama.cpp"` |

**Decision 4 lands here.** `defaultModelFor LlamaCppProvider = ModelId ""` means:

- `resolveDefaultModel Nothing "llama-cpp"` is `""`, not Anthropic's model —
  `parseProvider "llama-cpp"` is `Just`, so the `maybe` fallback never fires.
- `defaultSessionSelection` yields `("llama-cpp", "")` when llama.cpp is the
  default provider with no model configured.
- An empty model is **not** silently replaced. llama.cpp answers
  `400 {"message":"model name is missing from the request"}` (verified live),
  which is the server's own words. **Note which 400 is which (CTO round 3,
  X4):** an *unknown* model answers `400 {"message":"model 'x' not found"}` —
  the text the requirements quote — while an *empty* model answers the
  "model name is missing" wording above. Both are shown verbatim; the frozen
  Done-when 5 speaks of the unknown-model case.

The two places a model is *established* rather than defaulted:

- **Instances** require `default_model` at creation — the same rule Ollama
  instances follow (Decision 2 of that requirements doc), enforced by
  `resolveCreateTarget`/`newProviderProblem`.
- **The built-in**: the wizard's model picker (`onChooseModel`) and the
  Settings editor both write `[providers.llama-cpp] default_model`; the model
  box offers the provider's `listedModels` (already plumbed through
  `/api/providers/all`, `withListed`, `API.hs:5589-5596`).

**An empty `defaultModelFor` is never seeded into a config section (CTO round 2,
C1).** Two sites persist `defaultModelFor` unguarded today, and both would write
`default_model = ""` — a value that is neither "unset" nor a model:

- `seedProviderDefaults` (`Command/Provider.hs:165-170`) writes
  `pcDefaultModel = Just (modelText (defaultModelFor kp))` when the section has
  none. It gains `not (T.null (modelText (defaultModelFor kp)))` — the same
  shape `isJust (providerDefaultModel fc1 lbl)` already guards on.
- `resolveCreateTarget`'s built-in branch (`API.hs:5818`) returns
  `defaultModelFor kp`, which `seedCfg`'s `cfg3` (`API.hs:5774-5775`) writes
  unguarded for a built-in (`isOllamaInstance` is `False`). `cfg3`'s condition
  becomes "no default already set **and** the seeded default is non-empty", so
  `POST /api/providers {name:"llama-cpp", base_url:"…"}` leaves the section
  without a model instead of with `""`.

Two RED tests, one per site (48, 49). Related fallout of the same cause, fixed
by the guard: `reportProviderQuiet` (`Command/Model.hs:221-228`) would otherwise
print `(default model: )`.

**`parseProvider` / `validateProviderName`** need no edit: the label joins
`knownProviders`, so `llama-cpp` is a built-in id and a reserved instance name
automatically.

### 2.1 `instanceKind` and `provider_type`

`instanceKind` (`Registry.hs:162-171`) gains one case:

```haskell
Just t | t == "ollama"            -> Right OllamaProvider
       | t == "llama-cpp"         -> Right LlamaCppProvider
       | t == "openai-compatible" -> Right OpenAICompatibleProvider
```

and `instanceKindError` names three accepted values instead of two.

### 2.2 `configuredProviders` — always configured, like a keyless ollama

`LlamaCppProvider` is configured unconditionally: its address has a default and
no key is required (Decision 5, Constraint 1). That mirrors the
`OllamaProvider` branch, which is configured when the URL needs no key
(`Registry.hs:507-511`). Consequence: the built-in appears in `/provider list`,
in `/model list`, and in the new-session picker from the first run — with a
readiness badge that says whether anything is actually there.

`configuredCustomProviderNames` (`:544-557`): a `LlamaCppProvider` instance is
configured when its `base_url` is non-empty — the same rule as an Ollama
instance, no key needed.

### 2.3 Resolution — `resolveProvider` / `resolveProviderByName`

Built-in:

```haskell
resolveProvider mvh mgr cfg LlamaCppProvider model _ = do
  let baseUrl = providerBaseUrlFor cfg LlamaCppProvider
  eKey <- optionalVaultKey mvh (vaultKeyName LlamaCppProvider)
  pure $ case eKey of
    -- 'optionalVaultKey' already returns a Text error (the fixed sentence);
    -- do NOT re-wrap in 'vaultErrText', which would put the raw backend text
    -- back in the body (security round 3, F3).
    Left e   -> Left e
    Right mk -> Right (SomeProvider (mkLlamaCppClient mgr mk baseUrl model))
```

`optionalVaultKey :: Maybe VaultHandle -> Text -> IO (Either Text (Maybe ApiKey))`
is the one place the vault error rule lives, and **all three** callers (§2.3
built-in, §2.3 instance, §4.4 auth status) use it:

| vault answer | result | why |
|---|---|---|
| no vault handle (`Nothing`) | `Right Nothing` | a keyless install (Constraint 1) |
| `VaultKeyNotFound` | `Right Nothing` | nothing stored — the normal keyless case |
| `VaultNotFound` | `Right Nothing` | no vault at all is no key |
| `VaultLocked` | `Right Nothing` | the key is unreadable by construction; the request goes unauthenticated and a server that wants one answers 401, whose text names unlocking the vault (§3) |
| `VaultBackendError t` | `Left vaultBackendErrText` | a broken vault is not "no key": fail closed, never send a request the operator did not ask for. The sentence is **fixed** — `"the vault could not be read; unlock it and try again"` — never the raw `t`, so a backend that echoes a path or DSN cannot land in an HTTP error body (security round 2, R3). `vaultErrText`'s existing `<> t` rendering stays for the pre-existing keyed paths; the keyless path adds no new place for `t` to reach the browser |

This is the deliberate difference from every key-requiring provider: a keyless
llama.cpp works with the vault closed (Constraint 1: "creating an instance with
no key succeeds with the vault closed"). A stored key that cannot be read is
*not* sent.

Instance (`resolveProviderByName`, `Right LlamaCppProvider`):

```haskell
resolveLlamaCppInstance mvh mgr cfg name model =
  case providerBaseUrl cfg name of
    Nothing -> pure (Left ("the llama.cpp provider \"" <> name
                     <> "\" needs an address — set [providers." <> name <> "] base_url"))
    Just baseUrl -> do
      eKey <- optionalVaultKey mvh (vaultKeyNameForName name)
      pure $ case eKey of
        Left e   -> Left e   -- already the fixed sentence (security round 3, F3)
        Right mk -> Right (SomeProvider (mkLlamaCppClient mgr mk baseUrl model))
```

No cloud-host check (there is no llama.cpp cloud host), no vault probe order —
the vault is consulted for a key and nothing else. The name-derived vault key
(`vaultKeyNameForName`) is already per-instance, so Constraint 2
("an address and a key belong to one instance") holds by construction.

---

## 3. The client: an OpenAI-compatible client that may have no key

`Seal.Providers.OpenRouter` already holds `orApiKey :: Maybe ApiKey`, but
treats `Nothing` as "error: needs a key" in four places (`listModels`, `complete`,
`streamComplete`, and `modelListAsksProvider`). Changing that meaning for every
provider would break Constraint 6.

Add one field, defaulting to today's behaviour:

```haskell
data OpenRouter = OpenRouter
  { orApiKey       :: !(Maybe ApiKey)
  , orBaseUrl      :: !Text
  , orDefaultModel :: !ModelId
  , orManager      :: !Manager
  , orKeyCheck     :: !(Maybe KeyCheckCall)
  , orAllowKeyless :: !Bool     -- ^ new: a missing key is sent unauthenticated,
                                 --   not refused. 'False' everywhere else.
  }
```

- `mkOpenRouter` / `mkOpenAICompatible` set `orAllowKeyless = False` — every
  existing caller is byte-identical.
- `mkLlamaCppClient mgr mKey baseUrl model` sets `orAllowKeyless = True`.

**`orAllowKeyless` decides one thing only: whether a *missing* key is an
error.** When a key is present it is always sent, whatever that flag says.
The header is built from the key, not the flag:

```haskell
-- | content-type, plus a bearer header when a key is present.
openAiHeaders :: Maybe ByteString -> RequestHeaders
openAiHeaders mKey =
  ("content-type", "application/json")
    : [ ("authorization", "Bearer " <> kb) | Just kb <- [mKey] ]
```

and every llama.cpp request goes through
`withOptionalKey prov (\hdr -> … openAiHeaders hdr …)`, where `withOptionalKey`
is `withApiKey key (k . Just)` for `Just key` and `k Nothing` for `Nothing` —
mirroring `Seal.Providers.Ollama.withHeaders` (`Ollama.hs:614-617`). So the two
failure directions the security reviewer named are both impossible: a stored
key cannot be dropped by a keyless-built client, and a keyless client cannot
emit a key.

Behaviour when `orAllowKeyless` is `True` (and only then):

| call | today (`orApiKey = Nothing`) | keyless-allowed |
|---|---|---|
| `complete` | `Left (needsKeyText …)` | POST, no `Authorization` header |
| `streamComplete` | `Left (needsKeyText …)` | POST, no `Authorization` header |
| `listModels` | `Right [orDefaultModel]`, `asked = False` | `GET {base}/models` keyless → the server's real ids |
| `modelListAsksProvider` | `False` | `True` |
| `checkKey` | `KeyProvenByList` | `KeyProvenByList` (the model list is the check) |
| `supportsImages` | `True` (tries) | asks `/models` keyless and reads `architecture.input_modalities` |

**Headers.** `bearerHeaders` always emits `authorization: Bearer …` plus
OpenRouter's attribution headers, and must stay as it is (tests pin it).
llama.cpp uses `openAiHeaders` (above) for both the keyed and keyless requests:
no `HTTP-Referer`/`X-Title`, which are OpenRouter's attribution convention and
an identity leak to a self-hosted server.

**Image support.** The live server returns
`"architecture":{"input_modalities":["text","image"]}`, which is exactly what
`modelAcceptsImages` (`OpenRouter.hs:653-661`) reads — so requirement
"vision is read from the server" needs no new codec.

**Model list.** `decodeModelIds` reads `data[].id` and works unchanged. Router
mode returns every configured model (loaded or not) and the router autoloads on
request, so `listModels` does **not** filter by `status.value` — an unloaded
model is a usable choice, which is the point of router mode.

### 3.1 Reasoning: streaming yes, non-streaming no (deliberate)

Streaming already maps `delta.reasoning_content` → `StreamThinkingChunk`
(`OpenAIStream.hs:154-157`) — verified live. The **non-streaming**
`assistantBlocks` drops `reasoning_content`; adding it would change what every
existing OpenAI-compatible provider returns from `complete`, which Constraint 6
forbids. So: not this change (see §10).

---

## 4. Readiness: the Loading model state and a kind-aware probe

### 4.1 The state

`Seal.Providers.OllamaReadiness.OllamaReadiness` gains one constructor:

```haskell
  | RdLoading            -- ^ the server answered, and says it is still loading a model
```

| site | change |
|---|---|
| `readinessWire` | `RdLoading -> "loading"` |
| `readinessText` | `RdLoading -> "Loading Model"` |
| `readinessFields` (`API.hs:5555`) | no count for `RdLoading`/`RdReadyUnknown` (existing `_` arm); `RdReady n` keeps `n >= 1` so no guard needed there |
| `Setup/State.hs` `notReady` | add `RdLoading` (it is "not ready yet" for the wizard's note) |
| `Setup.hs:352` `readinessKeys` | **a change, not "no change"**: the arm is `RdReady n -> [ "readiness_models" .= n ]` — an unconditional bind, not a `_` arm — so it gains `RdReady n | n > 0 -> …` (and `RdLoading`/`RdReadyUnknown` fall to the existing `_`). Without the guard a count-less card would emit `readiness_models: 0` and the wizard would render "Ready · 0 Models" |

**A new `RdReadyUnknown` constructor, not `RdReady 0`.** A llama.cpp server
started with `--api-key` answers `/health` to anyone but `/v1/models` with 401;
the probe is keyless (§4.3), so it knows the server is ready but cannot count
its models. Rather than re-purpose `RdReady !Int` (whose "`n >= 1` by
construction" invariant is asserted today), add a constructor:

```haskell
  | RdReadyUnknown      -- ^ the server is ready; the model count could not be read
```

| site | change |
|---|---|
| `readinessWire` | `"ready-unknown"` |
| `readinessText` | `"Ready"` |
| `readinessFields` / `Setup.hs readinessKeys` | emit `readiness` only — no count key (falls in the existing `_` arm) |
| `Readiness` + all four frontend arrays | `'ready-unknown'` renders exactly like `'ready'` with `readinessModels = null` — "Ready"/"Running" |

`RdReady !Int` keeps its invariant, and every existing `ready` test is
untouched. Cost: the same six touches `RdLoading` already needs.

Frontend, in **seven** places that enumerate the states (`core/api/setup.ts`
`Readiness` + `READINESS`, `core/api/providers.ts` `READINESS` + the
`readiness` decoder, `core/settings/providers.ts` `providerPill` / `providerMeta`,
`ui/setup/providers.ts` the wizard's `readinessPill`, `core/sessions/modelBox.ts`
`readinessLabel`, `core/setup/flow.ts` `providerBlocked`, `core/settings/agents.ts`
`READINESS`). Each needs **both** new wire values, `loading` and `ready-unknown`:

| site | change |
|---|---|
| `Readiness` union + `READINESS` array (`core/api/setup.ts:15,41`) | `'loading'`, `'ready-unknown'` |
| `READINESS` array + `readiness` decoder (`core/api/providers.ts:81,85`) | `'loading'`, `'ready-unknown'` — without this the wire value decodes to `null`, `providerPill` falls through to the auth switch, and no badge renders at all |
| `providerPill` (`core/settings/providers.ts:44`) | `loading` → `{ text: 'Loading model', tone: 'warn' }`; `ready-unknown` → `{ text: 'Running', tone: 'ok' }` |
| wizard `readinessPill` (`ui/setup/providers.ts:25-31`) | `loading` → `{ text: 'Loading model', tone: 'warn' }`, `ready-unknown` → `{ text: 'Running', tone: 'ok' }`, `unknown` → `{ text: 'Status unknown', tone: 'warn' }` — today the `default` arm returns `null`, so any of these renders **no pill at all** (Product round 3, F3) |
| wizard `NAMES` / `ABOUT` (`ui/setup/providers.ts:3-22`) | `'llama-cpp': 'llama.cpp'` and its own one-line description ("llama.cpp server. No key needed.") — otherwise the card shows the raw label and "Already set up." |
| `modelBox.readinessLabel` (`core/sessions/modelBox.ts:41-52`) | `loading` → `'Loading Model'`; `ready-unknown` → `'Ready'` |
| `agents.ts` `READINESS` (`core/settings/agents.ts:100`) | `loading` → `'loading a model'`; `ready-unknown` → `'running'` |
| `flow.ts` `providerBlocked` (`core/setup/flow.ts:156-158`) | `loading` included — a loading server cannot answer yet |
| `providerMeta` (`core/settings/providers.ts:79-87`) | `loading` → "llama.cpp is still loading the model"; kind-appropriate wording (§7) |

**Which field identifies the kind, once, so the two files cannot drift.** In
`core/` the row comes from `/api/providers/all` and carries `type`, so
`providerPill` / `providerMeta` / `isSetUp` switch on `p.type`. In the wizard
the card is a `ProviderCard` (`core/api/setup.ts:13-27`) which has **no `type`**
— only `id` — so wizard-side kind wording (`providerName`, `providerAbout`,
`readinessPill`, `DownNotice`) is keyed on `c.id` exactly as Ollama's is today.
One sentence per file, stated in the design, so neither is guessed at.

### 4.2 The classifier

New pure function beside `classifyOllamaReadiness`:

```haskell
data LlamaCppProbe = LlamaCppProbe
  { lcpHostKind  :: !OllamaHostKind     -- the SAME host-kind vocabulary
  , lcpHealth    :: !(Either OllamaProbeError (Maybe Bool))
    -- ^ Right (Just True)  = /health 200 (ready)
    --   Right (Just False) = /health 503 "Loading model"
    --   Right Nothing      = /health 200 but not llama.cpp's JSON
  , lcpModels    :: !(Either OllamaProbeError (Maybe [Text]))
    -- ^ Right (Just ids) = /v1/models answered and decoded
    --   Right Nothing    = /v1/models refused the key (401/403) — countable = no
  } deriving stock (Eq, Show)

classifyLlamaCppReadiness :: LlamaCppProbe -> OllamaReadiness
```

| health | models | host | result |
|---|---|---|---|
| `Right (Just False)` (503 Loading model) | anything | any | `RdLoading` |
| `Right (Just True)` | `Right (Just [])` | any | `RdNoModels` |
| `Right (Just True)` | `Right (Just ids)` (n>0) | any | `RdReady n` |
| `Right (Just True)` | `Right Nothing` (401) | any | `RdReadyUnknown` — ready, count unknown |
| `Right (Just True)` | `Left _` (transport/other) | any | `RdReadyUnknown` |
| `Left OpeRefused` (connection refused) | — | loopback (`OhDefaultLoopback`/`OhLoopback`) | `RdNotRunning` |
| `Left OpeRefused` | — | other host | `RdUnknown` — **conditional on Amendment A1 being accepted** (see the note below). If A1 is declined, this row is `RdNotRunning` for llama.cpp only |
| `Right Nothing` / any other failure | — | any | `RdUnknown` |

Two states are **never** produced for llama.cpp: `RdNotInstalled` (nothing to
install — the server is wherever the operator put it) and `RdNoFittingModel`
(the server already decided what it loaded). Decision 3.

Reading `/health` before `/v1/models` is what makes Loading distinguishable
from No models: both are "no models yet", and only the 503 says which.

**A note on the frozen Done-when 3 — an amendment to this document, not a
reading of it (Product round 2, P5).** Done-when 3 says a second address that is
not up "shows Not running". Under the rule above that holds for a *loopback*
address (`http://localhost:9999`), and a *remote* address shows "Status
unknown". The rationale is the approved amendment A1 to the Ollama-instances
requirements (`2026-12-17-ollama-instances-requirements-amendments.md`), but A1
amends *that* document, not this one — and this one was frozen on 2026-12-22
*after* A1 was written, with "Not running" still in Done-when 3. The product
reviewer is right that a design may not narrow a later frozen Done-when on its
own authority.

So this is put to the operator as an amendment, default recommended:

> **Amendment A1 (proposed)** — Done-when 3's "Not running" applies to a
> **loopback** address; a remote address that refuses shows **Status unknown**,
> because a refusal is evidence about this machine only (the same rule
> `classifyOllamaReadiness` already applies, and amendment A1 to the Ollama
> instances requirements approved). Nothing else in Done-when 3 changes.

**Recorded 2026-12-22** in
`docs/superpowers/requirements/2026-12-22-llama-cpp-provider-requirements-amendments.md`
(auto-approved, operator "defaults"; to be listed in the PR description), exactly
as the Ollama-instances amendment was recorded. If the operator declines, the design must make a *remote* refused
address read `RdNotRunning` for llama.cpp only — which would be the first place
in Seal that claims a machine it has never measured is "not running".

### 4.3 The probe

`Seal.Providers.OllamaReadinessProbe` keeps its keyless-by-construction rule
(there is no `VaultHandle` anywhere in its interface) and gains a kind
dispatch in `probeWithModels` (`:289-310`):

```haskell
probeWithModels cfg baseUrl = do
  cfgRt <- pcReadConfig cfg
  ...
```

— the kind is read from the *name*, so the seam becomes
`probeWithModels :: ProbesConfig -> Text -> Text -> IO (OllamaReadiness, [Text])`
(name, then base URL) and asks `resolvedKind cfg name`.

**Every caller of the seam, named so none is missed (A3):**

| call site | change |
|---|---|
| `refreshOne` (`:258`) | already has `name` in scope — pass it. This is also what stops two classifiers racing on one cache entry when two names share a URL: the entry is keyed by name (`csEntries`), and with the name threaded each name gets its own kind's answer |
| `probeOnce` (`:289-290`, **exported**) | takes the name too: `probeOnce :: ProbesConfig -> Text -> Text -> IO OllamaReadiness`; its three spec callers (`test/Seal/Providers/OllamaReadinessProbeSpec.hs:74,88,501`) are listed in §9 |
| `refreshAll` (`:274-278`) | passes each name it iterates |

- `OllamaProvider` → today's `/api/tags` request + `classifyOllamaReadiness`,
  unchanged.
- `LlamaCppProvider` → `llamaCppProbeTargetFor baseUrl` (`GET {base}/health`,
  same SSRF floor, same no-userinfo rule, same `redirectCount = 0`, same 2 s
  timeout, same 256 KiB cap) then, when the health answer is 200, the
  `/v1/models` request.

The target builder is the existing `probeTargetFor` generalised over the path
(`probeTargetForPath :: Text -> Text -> Either OllamaProbeError Request`), so
the SSRF floor is applied once and both kinds inherit it.

A 503 is a **response**, not a probe error: `decodeStatus` today maps any
non-2xx to `Left (OpeHttp code)`; the llama.cpp path reads the status and body
before that, so 503 with `"Loading model"` becomes `Right (Just False)`.

**Probe keyless** (`Constraint 2` unaffected): the probe never sends the
instance's key, so a llama.cpp server with `--api-key` shows *Ready* (from
`/health`, which is public) with no model count, rather than the probe
inventing a vault read. The consequence is documented above (`RdReadyUnknown`) and
in §10.

### 4.4 The probe gate — from "is Ollama" to "is probed"

Five sites gate readiness on the kind being exactly Ollama. All become one
shared predicate in `Registry`:

```haskell
-- | The kinds Seal probes for readiness. NO wildcard arm: a future kind must
-- be added here or the compiler refuses the module (the rule the 2026-11-18
-- design states for every totality function over KnownProvider).
probedKind :: KnownProvider -> Bool
probedKind AnthropicProvider        = False
probedKind OllamaProvider           = True
probedKind OllamaCloudProvider      = False
probedKind OpenRouterProvider       = False
probedKind OpenAIProvider           = False
probedKind OpenAICompatibleProvider = False
probedKind LlamaCppProvider         = True

-- | The base URL an instance with no configured address is probed at, when
-- its kind has a built-in default. Also wildcard-free.
defaultUrlFor :: KnownProvider -> Maybe Text
defaultUrlFor AnthropicProvider        = Nothing
defaultUrlFor OllamaProvider           = Just defaultOllamaBaseUrl
defaultUrlFor OllamaCloudProvider      = Nothing
defaultUrlFor OpenRouterProvider       = Nothing
defaultUrlFor OpenAIProvider           = Nothing
defaultUrlFor OpenAICompatibleProvider = Nothing
defaultUrlFor LlamaCppProvider         = Just defaultLlamaCppBaseUrl

-- | Does this kind need a vault handle before it can be resolved or tested?
-- ONE predicate, used by the /test route (§5), DELETE (§5), the CLI gates
-- (§8). Only llama.cpp is exempt: it is keyless by Decision 5. Ollama stays
-- True — a built-in ollama may be pointed at ollama.com, so the route keeps
-- today's 500-when-the-vault-is-closed behaviour for it (Constraint 6).
needsVaultHandleKind :: KnownProvider -> Bool
needsVaultHandleKind AnthropicProvider        = True
needsVaultHandleKind OllamaProvider           = True
needsVaultHandleKind OllamaCloudProvider      = True
needsVaultHandleKind OpenRouterProvider       = True
needsVaultHandleKind OpenAIProvider           = True
needsVaultHandleKind OpenAICompatibleProvider = True
needsVaultHandleKind LlamaCppProvider         = False
```

| site | today | after |
|---|---|---|
| `OllamaReadinessProbe.instanceUrl` `:189-196` | `/= Just OllamaProvider → Nothing` | `maybe Nothing defaultUrlFor (resolvedKind cfg name)`, then the configured URL if any (an instance with no address and no built-in default is `Nothing`) |
| `OllamaReadinessProbe.ollamaSectionNames` `:199-203` | `"ollama" :` custom Ollama names | `readinessSectionNames`: every built-in whose `probedKind`, plus every custom name whose kind is probed |
| `API.hs:1024` `GET /api/providers` (custom rows) | `== Just OllamaProvider` | `maybe False probedKind (resolvedKind cfg name)` |
| `API.hs:1026` `GET /api/providers` (built-in rows) | ONE `adOllamaReadiness deps "ollama"` handed to every `providerInfoJson` | one fetch per built-in name: `adOllamaReadiness deps (providerLabel p)` for each `p` whose `probedKind` is true, else `Nothing` — **otherwise the llama.cpp row would carry Ollama's readiness object** (architect round 3, A7) |
| `API.hs:5542` `providerInfoJson` gate | `p == OllamaProvider` | `probedKind p` |
| `API.hs:5587` `handleProvidersAll` | `resolvedKind cfg name == Just OllamaProvider` | `maybe False probedKind (resolvedKind cfg name)` |
| `API.hs:5660` `providerDetailJsonFor` | same | same |
| `API.hs:5674` `providerAuthStatusByName` | `Right OllamaProvider -> instanceAuthStatus` | **`Right OllamaProvider -> instanceAuthStatus` stays; a `LlamaCppProvider` instance takes its own arm through `optionalVaultKey` (§ below) — never `instanceAuthStatus`.** Note this is NOT the `probedKind` guard: `probedKind LlamaCppProvider` is `True`, so a `probedKind` guard here would send every llama.cpp instance into `instanceAuthStatus`, whose `Left VaultLocked -> "vault-locked"` arm fires before its cloud test — re-creating the defect this round fixed (security round 4, F1) |

**The named-instance branch too (CTO round 3, X1).** `providerAuthStatusByName`
(`API.hs:5668-5692`) sends a custom name to `instanceAuthStatus`, whose
`Left VaultLocked -> pure "vault-locked"` arm fires *before* the cloud test —
so a llama.cpp instance whose vault is locked reports `"vault-locked"`, even
when no key was ever stored. The llama.cpp instance branch must use the same
`optionalVaultKey` rule as the built-in:

| `optionalVaultKey` | `authStatus` |
|---|---|
| `Right (Just _)` | `"api-key"` |
| `Right Nothing` (no vault, no key, **or locked**) | `"keyless"` |
| `Left _` (backend fault) | `"none"` |

`instanceAuthStatus` keeps its cloud-host test for the **Ollama** instance kind
only and is **not** reused for llama.cpp: its `Left VaultLocked -> "vault-locked"`
and `Left _ -> "keyless"` arms both violate the table above (a backend fault
would read `"keyless"`, and a locked vault would read `"vault-locked"`).
`providerAuthStatusByName` gains a llama.cpp-instance arm that calls
`optionalVaultKey` and returns the same three values as the built-in.
Test 53 covers the built-in and an instance.

`providerAuthStatus LlamaCppProvider` (the built-in branch) restructures to a
`do` block (today the function is a bare `case kp of` with no `where`) and uses
the same `optionalVaultKey` rule as §2.3:

| `optionalVaultKey` | `authStatus` |
|---|---|
| `Right (Just _)` | `"api-key"` |
| `Right Nothing` — no vault, key not found, **or vault locked** | `"keyless"` (Constraint 1: the provider works anyway) |
| `Left _` — a backend fault | `"none"` — the same status `probeVault` gives a backend error (`API.hs:5726-5731`), never an invented one |

`"vault-locked"` is deliberately **not** returned here: it is the branch
`isSetUp` reads as "not set up" (`providers.ts:39`), which would turn a working
keyless provider into a "Needs an API key" row — the symptom round 1's S1
removed. The frontend's `isSetUp` / `providerPill` changes (§7) are the second
half of the fix, and both are pinned by tests (43, 47, 48).

**The frontend agrees with that.** `isSetUp` (`core/settings/providers.ts:39`)
is `p.auth !== 'none' || isCustom(p)`, which reads `auth` alone; a llama.cpp
row whose `auth` were `vault-locked` would fall out of the set-up list and say
"Needs an API key". Two changes, both in §7:

- `isSetUp` returns `True` for a keyless-by-kind provider (built-in `llama-cpp`
  or its instance) whatever `auth` says;
- `providerPill` shows the readiness badge for such a row **before** the
  `vault-locked` branch, so "Running" is what a working llama.cpp shows while
  the vault is shut.

### 4.5 Module naming — deliberately unchanged

`OllamaReadiness` / `OllamaProbeError` / `OllamaHostKind` are now shared with a
non-Ollama kind, which is a naming debt. It is **pre-existing** in shape: the
same type already carried Ollama *instance* readiness, and the 2026-12-17
Ollama-instances design left the name alone. Renaming it touches 36 files and
206 occurrences including 27 test files, and that mechanical diff would sit on
top of this feature's real diff, in the two files the repo flags as merge
hotspots. §10 records it as a follow-up; reviewers should not re-litigate it
here.

---

## 5. The gateway API

| route | change |
|---|---|
| `GET /api/providers` | `LlamaCppProvider` joins `knownProviders` — automatically listed; readiness emitted by kind (§4.4). **This has a probe-side dependency (A4):** the handler reads `adOllamaReadiness deps name`, and `readWithRefresh` returns `RdPending` for any name whose `instanceUrl` is `Nothing` — so widening only the `:1024` gate would emit `readiness: "pending"` for a llama.cpp row. `instanceUrl` (`OllamaReadinessProbe.hs:189-196`) must widen in the same change (it does — §4.4) and a test asserts `/api/providers` for a llama.cpp instance is never `pending` |
| `GET /api/providers/all` | built-in row with `type: "llama-cpp"`, `baseUrl` = configured or null, `authStatus` per §4.4; instance row via `kindLabel` → `"llama-cpp"` (§2.1) |
| `POST /api/providers` | `type: "llama-cpp"` accepted for a named instance (`resolveCreateTarget`): same shape as the Ollama instance — `provider_type = "llama-cpp"` written, `vaultKeyNameForName`, no default model seeded (the model is required, as for Ollama instances). The built-in `llama-cpp` POST: `api_key` optional; `base_url` empty clears back to the default |
| `PUT /api/providers/:name` | unchanged mechanics — `resolveExistingTarget` already returns `kindLabel` and the instance's own vault key |
| `DELETE /api/providers/:name` | `resetsSection` gains `parseProvider name == Just LlamaCppProvider`: the built-in cannot be removed, only reset (Constraint 5); an instance is removed with its section. **And the vault gate above it moves too (CTO round 3, X2):** `handleProviderDelete` reads the vault handle first and 500s `"vault not configured"` (`API.hs:5938-5941`) before reaching `resetsSection`, so on a keyless install the reset could never happen and Done-when 9 could not pass. The gate becomes `needsVaultHandle cfg name` (§5) and it decides **only whether to answer 500**, not whether to clean up: `removeVaultKeys` still runs whenever a handle exists, because a llama.cpp key is *optional* and may be stored (CTO round 4, F1) — a llama.cpp provider deleted with its vault shut would otherwise leave the secret orphaned. So: no handle → 204 and the section reset/deleted with nothing to remove; handle present → the key is removed as for any provider, then reset/delete. Two tests: `DELETE /api/providers/llama-cpp` with no vault → 204 + reset; with an open vault holding `LLAMA_CPP_API_KEY` → the key is gone. `DELETE /api/providers/anthropic` with no vault → still 500 |
| `POST /api/providers/:name/test` | **the vault-handle precondition is skipped for a keyless kind** (below); otherwise unchanged — `listSome` now really calls `/v1/models` keyless and reports `verified = True`, `modelNames` = the server's ids (`Setup.hs:702-771`) |
| `GET /api/setup` | the llama.cpp card carries its readiness (`pcReadiness`), the built-in card's `requires_base_url` stays `False` and `needsKey`-equivalent is frontend-side (§6) |

**The vault gate on `/test`.** `handleProviderTest` today reads the vault handle
first and answers 500 `"the vault is not open"` before resolving anything
(`Setup.hs:714-718`). That is the *design's* decision for a key-requiring
provider — but a keyless llama.cpp install has no vault at all by design
(Constraint 1), so the route would be a guaranteed 500 and Done-when 5 could
never pass. The gate becomes conditional:

```haskell
-- Does resolving or testing this provider need a vault handle first?
--
-- ONLY llama.cpp is exempt. It is keyless by Decision 5 and needs no vault at
-- all. Everything else — including Ollama, which may be pointed at
-- ollama.com — keeps today's rule: the route answers 500 when the vault is
-- not open, exactly as it does now (Constraint 6). No address-dependent arm,
-- so there is nothing here that could disagree with a resolver's own cloud
-- test (security round 3, F1).
-- | One resolution path: the same 'resolvedKind' the resolver and the probes
-- use, so the gate cannot disagree with them (security round 4, F2).
needsVaultHandle :: RuntimeConfig -> Text -> Bool
needsVaultHandle cfg name = maybe True needsVaultHandleKind (resolvedKind cfg name)
```

`needsVaultHandleKind` is wildcard-free, like `probedKind` / `defaultUrlFor` (§4.4).
An earlier draft made the Ollama arm address-dependent (`ollamaNeedsKey` /
`hostKindFor`), which would have (a) disagreed with the resolver's own cloud
test and (b) changed existing Ollama behaviour when the vault is closed — the
security reviewer was right to reject it. Only the llama.cpp kinds are exempt.

**The shape of the edit (security round 3, F4).** Today the handle read is a
`Nothing -> 500` / `Just _ -> …` case (`Setup.hs:714-718`) with
`sdResolveProvider` inside the `Just _` arm. The new head is a guard that
reaches a body taking `Maybe VaultHandle`:

```haskell
mhandle <- readIORef (seHandleRef env)
if needsVaultHandle cfg rawName && isNothing mhandle
  then pure (setupErr status500 "the vault is not open"
               (Just "create the vault (or reopen it) before testing a provider"))
  else do
    model <- testModel env rawName req
    resolved <- sdResolveProvider (seDeps env) rawName model
    ...
```

The body must be reachable with `mhandle = Nothing` — an edit that leaves
`sdResolveProvider` inside `Just _` still 500s every keyless llama.cpp test,
which is the Done-when 5 failure S4 was raised for. `Setup.hs:714-718` and
`testModel` (`:822-824`) go in §9.

Tests pin both directions: llama.cpp (built-in and instance) answers 200 with
no vault handle; `ollama`, `ollama-cloud`, `anthropic` and every generic
instance still answer 500 with no vault handle — today's behaviour, unchanged.

`handleProviderCreate`'s `isOllamaInstance` flag that suppresses default-model
seeding (`API.hs:5764-5790`) becomes "is a kind whose model must be supplied":
true for `ollama` and `llama-cpp` instances.

`the "known providers" hint` in `Setup.hs:711` gains `llama-cpp`.

---

## 6. The first-run wizard

- **The wizard carries ONE readiness value today, and it is Ollama's.**
  `handleSetupState` reads a single `readiness <- seOllamaReadiness env "ollama"`
  (`Setup.hs:211`), stores it as `siOllamaReadiness` (`:247`), and
  `deriveSetupState` hands that one value to `providerCards` (`State.hs:217,
  227`), whose `pcReadiness` is `case known of OllamaProvider -> Just readiness;
  _ -> Nothing` (`:419-436`). For a llama.cpp card to show **its own** badge
  (Constraint 3, Done-when 3) the value must become per-name:
  `siOllamaReadiness :: Text -> IO OllamaReadiness` (the same shape `API.hs`
  already uses), `handleSetupState` passes `
 -> seOllamaReadiness env n`, and
  `providerCards` / `classifyProvider` call it per probed name — `Just r` for a
  `probedKind` name, `Nothing` otherwise (found by the plan-review feasibility
  reviewer; the design's earlier "Just readiness, like Ollama's" was
  unreachable). `StateSpec` gains a per-name expectation, and the shared
  `siOllamaReadiness` in `Setup/State.hs:156,208` + `Setup.hs:247` are in §9's
  file map for this change.
- **`Seal.Setup.State.providerCards`** — `providerDisplayName` = `"llama.cpp"`,
  the "Add an LLM provider: …" sentence (`State.hs:376-378`) names llama.cpp.
- **`withReadinessNote`** (`State.hs:384-386`) — today `label == "ollama" &&
  notReady readiness`. Generalise to `probedKind`-true ids, so a llama.cpp in
  `RdLoading`/`RdNotRunning` gets the same "not ready yet; you can continue"
  note.
- **`frontend/src/core/setup/flow.ts:161`** `needsKey` — today
  `!card.configured && card.id !== 'ollama'`. A keyless-by-default kind list:
  `KEYLESS = ['ollama', 'llama-cpp']   // wizard `needsKey`: no key asked`. Without this, the wizard would demand a
  key for llama.cpp (Constraint 1).
- **`frontend/src/ui/setup/ConnectResult.tsx:89`** `const keyless = card.id ===
  'ollama'` — the same list, so a llama.cpp card's test result says "Seal asked
  … for its model list" and "Key checked: none needed" instead of claiming a key
  was checked that was never typed (Product round 2, P3). It shares the one
  `KEYLESS` list with `needsKey` rather than repeating the literal.
- **`ProviderStep.tsx`** — `OPTIONAL_ADDRESS` gains
  `'llama-cpp': 'http://localhost:9931'`; `RESERVED` gains `llama-cpp`; the
  address hint's `card.id === 'ollama'` wording gets a llama.cpp twin. **Every
  Ollama sentence in the step is kind-aware, not just `DownNotice`'s body:**
  - the footer hint beside the disabled primary (`:109`, "Start Ollama, use one
    on another machine, or pick another provider") → **per state** for a
    llama.cpp card (Designer round 3, G4): `loading` → "llama.cpp is still
    loading its model. This step opens when it is ready."; `not-running` →
    "Check that llama-server is running, or pick another provider.";
    `no-models` → "llama.cpp has no models loaded. Load one, then check again."
    — one sentence for all three would tell a loading card's operator to check
    that a server is running that is running;
  - `DownNotice`'s title (`:202`) → "llama.cpp is still loading the model" for
    `loading`, "No answer from llama.cpp at this address" for `not-running`,
    "llama.cpp has no models loaded" for `no-models`;
  - `DownNotice`'s body (`:196-200`) gets all three llama.cpp arms — today the
    fallback arm tells the operator to run `ollama serve`, which a llama.cpp
    card must never say;
  - the "Use Ollama on another machine" button stays Ollama-only (`:206`); a
    llama.cpp card does **not** gain a twin button — the address field is already
    on the page for it (`OPTIONAL_ADDRESS`), so a second control would be a new
    feature the requirements did not ask for (NEW REQUIREMENT, declined).

  **`unknown` is not blocking** (Product round 4, Finding B): `providerBlocked`
  (`core/setup/flow.ts:156-158`) is a closed list — `not-installed`,
  `not-running`, `no-models` — and its comment says "Unknown or not-yet-checked
  never block", so `loading` joins the list and `unknown` does not. A llama.cpp
  card in `unknown` (the remote-refused state under Amendment A1) therefore
  shows no `DownNotice` and no disabled primary, and needs no llama.cpp copy.
  `not-installed` stays out too: llama.cpp never reports it (Decision 3).

  A test walks a llama.cpp card through `loading`, `not-running` and `no-models`
  and asserts no rendered text contains "Ollama"; it also asserts `unknown` is
  not blocked, so the `not-installed` arm can never be reached by a llama.cpp
  card.

---

## 7. The frontend

`frontend/src/core/settings/providers.ts`:

- `NAMES` gains `'llama-cpp': 'llama.cpp'`.
- `LLAMA_CPP_INSTANCE = 'llama-cpp-instance'` — the Add form's value, form-only
  (the body carries `type: 'llama-cpp'`), exactly like `OLLAMA_INSTANCE`.
- `isCustom` — `type === 'llama-cpp' && name !== 'llama-cpp'` joins the custom
  test, so an instance counts as set up and shows its own name.
- `offerable` — `[..., LLAMA_CPP_INSTANCE, OLLAMA_INSTANCE, CUSTOM]`, i.e. the
  option sits beside "Ollama (another machine)" (Decision 1).
- `RESERVED` picks up `llama-cpp` automatically from `NAMES`.
- `newProviderProblem` / `newProviderBody` — the `OLLAMA_INSTANCE` arms
  generalise to a small table of instance kinds:
  `{ type: 'ollama', formValue: 'ollama-instance' }`,
  `{ type: 'llama-cpp', formValue: 'llama-cpp-instance' }` — same required
  fields (name, address, model), same optional key.
- `hasAddress` — `p.name === 'llama-cpp'` joins the editable-address set
  (`requiresBaseUrl || ollama || anthropic || llama-cpp`).
- `changeProblem` — the instance-address-required rule generalises from
  `p.type === 'ollama' && p.name !== 'ollama'` to "a custom instance whose type
  is a keyless kind".
- `providerPill` — `loading` → `{ text: 'Loading model', tone: 'warn' }`; and,
  for a keyless-by-kind row, the readiness pill comes before the `vault-locked`
  branch (§4.4).
- **The empty default model (Decision 4) has a stated rendering.** When
  `defaultModel` is `""` or null, `providerMeta` today falls through to
  `p.defaultModel ?? ''` (`providers.ts:86`), which is a blank line with no
  reason. For a llama.cpp row it reads **"No model chosen yet"** instead, so the
  operator sees the state is deliberate and can be fixed in the editor. The model
  box's own empty case is already covered by `firstModel` (`core/sessions/
  modelBox.ts:110-115`, "its default model, else the first it lists, else
  none") and the "Loading models…" row (`:85`); with no default and no listed
  models the box shows `Default` with a typed name accepted — no new state.

- `providerMeta(p)` — today it switches on `p.readiness` alone
  (`providers.ts:79-87`) and hardcodes Ollama's sentences. It gains a `KIND`
  lookup keyed by `p.type` (the field is already on `Provider`, decoded from
  `/api/providers/all`'s `type`): the Ollama sentences stay for `ollama`, and
  `llama-cpp` gets its own — `not-running` → "llama.cpp is not answering at
  this address", `no-models` → "llama.cpp has no models loaded", `loading` →
  "llama.cpp is still loading the model". An unknown kind falls back to the
  generic wording (never Ollama's).
- **`NewProviderEditor.tsx` needs four edits, not just the label (Designer
  round 3, G3):**
  - `:66` the `<option>` label map gains `llama-cpp-instance` →
    `'llama.cpp (another machine)'`;
  - `:47` `const custom =` gains the new form value, or the Name and Address
    fields vanish for it (the form would be unfillable and Create could never
    fire);
  - `:48` `const keyless =` stays **Ollama-only** — a llama.cpp server may have
    an `--api-key`, so its key field must stay on screen;
  - `:62-64` the `<select>`'s `onChange` clears the key for a keyless form
    value; it must not clear the key for `llama-cpp-instance` for the same
    reason;
  - `:13-24` `COPY` gains a `llama-cpp-instance` entry with placeholder
    `http://arrakis.local:9931` and key hint " Leave it empty if your server
    needs none." — otherwise the placeholder falls back to
    `https://models.example.com/v1`, the `/v1` placeholder §7 rules out for
    llama.cpp.

`frontend/src/ui/settings/ProviderEditor.tsx` — the Settings editor, where
Done-when 1, 8 and 9 land. It was missing from round 1's file map (Product
round 2, P1) and breaks the built-in llama.cpp four ways; `builtInOllama = p.name
=== 'ollama'` (`:52`) becomes a small kind test on `p.type`:

`builtInOllama` is read at **seven** sites (`:53`, `:55`, `:61`, `:94`, `:124`,
`:134`, `:136` — `:94` is a read site, not only a label), and all seven must
follow the kind (Product round 3, F1; the count corrected in round 4) — one
predicate, not two booleans:

```ts
// A built-in provider is always there and can only be reset; an instance is removed.
const builtIn = p.type === 'ollama' ? p.name === 'ollama'
              : p.type === 'llama-cpp' ? p.name === 'llama-cpp'
              : false
```

| line | today | after |
|---|---|---|
| `:52` | `builtInOllama = p.name === 'ollama'` | the `builtIn` predicate above; `ollamaInstance` stays `p.type === 'ollama' && !builtInOllama`, and `llamaCppInstance` joins it |
| `:55` | `builtInOllama ? page.reset … : page.remove …` | `builtIn ? page.reset … : page.remove …` |
| `:61` | `builtInOllama ? page.list.get()… : undefined` (reloads the form after a reset) | `builtIn ? …` |
| `:124` | failure title `builtInOllama ? "was not reset" : "was not removed"` | `builtIn ? …` |
| `:134` | button label `builtInOllama ? 'Reset to defaults' : 'Remove provider'` | `builtIn ? …` |
| `:136` | which confirm dialog opens (`asking && builtInOllama`) | `asking && builtIn` |
| `:139`, `:142` | the reset dialog's copy is Ollama's ("…uses Ollama on this machine with its own default model again"; "Models already downloaded into Ollama are not touched") | per-kind: for llama.cpp, "…starts using the llama.cpp server at its usual address again" and "Models on the llama.cpp server are not touched" |
| `:148` | "and its settings" only for an `openai-compatible` instance or `ollamaInstance` | `llamaCppInstance` joins the clause — removing a llama.cpp instance deletes its section (§5), so the dialog must say so |
| `:94` | the key field is hidden when `p.auth === 'keyless'`, printing "Ollama on this machine needs no key." / "This Ollama needs no key." | a llama.cpp row keeps the **key field** (Decision 5: may have one) with the hint "Leave empty if your server needs no key."; only the Ollama rows keep the no-key sentence |
| `:90` | `p.auth === 'vault-locked'` shows `VaultLocked "Seal can't use X now"` | for a llama.cpp row the readiness badge is shown and no vault banner (its auth is never `vault-locked`, §4.4) |
| `:106` | address placeholder `ollamaInstance ? 'http://arrakis.local:11434' : p.requiresBaseUrl ? 'https://models.example.com/v1' : …` | a llama.cpp instance gets `'http://arrakis.local:9931'` and the built-in `'http://localhost:9931'`, never the `/v1` placeholder — the client appends the path itself (§3) |
| `:109` | address hint keyed on `ollamaInstance` | the same for llama.cpp ("Where llama-server answers.") |

---

## 8. The terminal

`Seal.Command.Provider`:

- `addCmd` (`:176-178`) — `if providerLabel kp == "ollama"` becomes a
  keyless-kind branch: llama.cpp asks for the address
  (`llama.cpp base URL [http://localhost:9931] (blank = default):`) then an
  optional API key (`llama.cpp API key (blank for none):`), then
  `seedProviderDefaults`. The prompt text is per-kind; the flow is shared with
  `addOllama` (extracted as `addKeylessProvider`).
- `listCmd`'s `authLabel` (`:236-250`) — the `providerLabel kp == "ollama"`
  branch becomes "a kind with no required key": `Right _` → `auth: api-key`,
  `VaultLocked` → `auth: (vault locked)`, otherwise `auth: none (local)`.
- `providerReadinessSegment` (`:270-283`) — `providerLabel kp /= "ollama"` →
  `not (probedKind kp)`.
- **The vault gate follows the kind here too** (the same defect round 1's S4
  fixed on the HTTP route). `addCmd` (`:175`), `testCmd` (`:326`) and
  `listCmd` (`:240`) all run inside `withVaultHandle`, which prints "vault not
  configured — run /vault setup" and never calls the body (`:144-147`). For a
  `needsVaultHandle`-false kind the body runs with no handle: `addCmd` stores
  a key only when one was typed, `testCmd` resolves with `resolveProvider
  Nothing` (§2.3 tolerates it), `listCmd` reports the keyless auth label with
  no vault. A test pins `/provider test llama-cpp` reaching the provider with
  the vault shut, and `/provider test ollama-cloud` still printing the vault
  message.
- **`testModel`'s fallback is per-kind** (`Setup.hs:822-824`): today it falls
  back to the global `rcDefaultModel`, which is another provider's model. For a
  `needsVaultHandle`-false kind it uses only the posted `model`, else that
  provider's own configured default, else the empty model — never the global
  one. This is the newly-reachable case CTO flagged (C7): before, `/test` could
  not run without a vault.
- `/model list` and `/model use` need no change: they iterate
  `configuredProviders`, which now includes llama.cpp, and `resolveProvider` +
  `listSome` do the keyless work.

---

## 9. Where the pieces plug in (file map)

| file | change |
|---|---|
| `src/Seal/Providers/LlamaCpp.hs` **(new)** | `defaultLlamaCppBaseUrl`, `mkLlamaCppClient`, `llamaCppProbeUrl` helpers, `decodeHealth`, `llamaCppErrorText`? — small; JSON mapping stays in `OpenRouter` |
| `src/Seal/Providers/OpenRouter.hs` | `orAllowKeyless`, `mkLlamaCppClient`, `openAiHeaders`, keyless branches in `listModels`/`checkKey`/`complete`/`streamComplete`/`supportsImages`/`modelListAsksProvider` |
| `src/Seal/Providers/Registry.hs` | `LlamaCppProvider` + every totality function; `probedKind`, `defaultUrlFor`; `instanceKind` `"llama-cpp"`; `resolveProvider`, `resolveLlamaCppInstance`, `resolveProviderByName`, `configuredProviders`, `configuredCustomProviderNames`, `optionalVaultKey` |
| `src/Seal/Providers/OllamaReadiness.hs` | `RdLoading` + `RdReadyUnknown` constructors, `readinessWire`/`readinessText`, `probeTargetForPath`, `LlamaCppProbe`, `classifyLlamaCppReadiness` |
| `src/Seal/Providers/OllamaReadinessProbe.hs` | kind dispatch in `probeWithModels`, `llamaCppProbeWith`, `readinessSectionNames`, `instanceUrl` via `defaultUrlFor` |
| `src/Seal/Gateway/API.hs` | `staticModelsFor`; the readiness gates — `:1026` (per-built-in readiness fetch, A7), `:5542` (`providerInfoJson` gate), `:5587`, `:5660`, `:1024` — move to `probedKind`; **`:5674` is NOT a `probedKind` gate** — it keeps `OllamaProvider -> instanceAuthStatus` and gains a *separate* llama.cpp case (X1, §4.4); `providerAuthStatus` (A5); `resolveCreateTarget` (`type: "llama-cpp"`); `handleProviderDelete`: `resetsSection` + the vault gate (X2); `isOllamaInstance` → supplied-model-kind; `seedCfg` empty-default guard (C1) |
| `src/Seal/Gateway/Setup.hs` | known-providers hint (`:711`); `readinessKeys` gains `RdReady n | n > 0` guard (`:352`, A2); `testModel` per-kind fallback (`:822-824`, C7); the `handleProviderTest` vault gate (`:714-718`, R1/F4) |
| `src/Seal/Setup/State.hs` | `providerCards` readiness, `providerDisplayName`, "add an LLM provider" sentence, `withReadinessNote`, `notReady` |
| `src/Seal/Command/Provider.hs` | `addKeylessProvider`, `authLabel`, `providerReadinessSegment` |
| `frontend/src/core/api/setup.ts` | `Readiness` + `READINESS` gain **both** `'loading'` and `'ready-unknown'` (and `'unknown'` is already a member — assert it) |
| `frontend/src/core/settings/providers.ts` | labels, instance kind table, `isCustom`, `hasAddress`, `providerPill`, `providerMeta`, `offerable`, `changeProblem` |
| `frontend/src/core/setup/flow.ts` | `needsKey` (the shared `KEYLESS` list), `providerBlocked` gains `loading` (`:156-158`) |
| `frontend/src/core/sessions/modelBox.ts` | `readinessLabel`: `loading` → `'Loading Model'`, `ready-unknown` → `'Ready'` |
| `frontend/src/core/settings/agents.ts` | `READINESS`: `loading` → `'loading a model'`, `ready-unknown` → `'running'` |
| `frontend/src/core/setup/report.ts` | `PROVIDERS` gains `'llama-cpp'` |
| `frontend/src/ui/settings/NewProviderEditor.tsx` | option label |
| `frontend/src/ui/settings/ProviderEditor.tsx` | kind test on `p.type`; key field kept for llama.cpp; reset path; `/v1` placeholder replaced (P1) |
| `frontend/src/ui/setup/ConnectResult.tsx` | `keyless` list (P3) |
| `frontend/src/ui/setup/providers.ts` | `NAMES`/`ABOUT`/`readinessPill` for llama.cpp + `loading` (I2, P2) |
| `test/Seal/Providers/OllamaReadinessProbeSpec.hs` | `probeOnce` call sites gain the name (A3) |
| `frontend/src/ui/setup/ProviderStep.tsx` | `OPTIONAL_ADDRESS`, `RESERVED`, hint copy, `DownNotice` |
| `seal-harness.cabal`, `test/Main.hs` | new modules/specs (minimal edits — merge hotspots) |
| `README.md` | the provider list sentence |

---

## 10. Deliberately not done (so it is not re-litigated)

1. **Renaming `OllamaReadiness` and friends** — 36 files, 206 occurrences, no
   behaviour change; a follow-up issue (§4.5).
2. **Non-streaming `reasoning_content`** — `assistantBlocks` would gain a
   `CbThinking` block, changing every existing OpenAI-compatible provider's
   non-streaming output, which Constraint 6 forbids. Streaming already carries
   reasoning.
3. **Sending a llama.cpp instance's stored key on the readiness probe** — the
   probe is keyless by construction; the consequence (`RdReadyUnknown`, "Ready"
   with no count) is documented and shown. A later change could add a per-instance
   key seam if the count matters.
4. **Context-window lookup for llama.cpp models** — `ContextWindow.hs` returns 0
   for unknown ids; the live server's `/v1/models` carries `meta.n_ctx_train`,
   but that table is static and pre-existing (requirement: out of scope).
5. **Router-mode loaded/unloaded management, embeddings, reranking, `/v1/messages`** —
   out of scope by requirement.
6. **Pre-existing, filed separately** (security round 1):
   - `Seal.Gateway.ProviderIcon` fetches the operator's base URL with no
     `isAlwaysBlockedUrl` floor, no private-IP block, no `redirectCount = 0`, no
     body cap, and follows an `href` found inside the fetched HTML
     (`ProviderIcon.hs:109-120, 198-212, 236-240`; `API.hs:6051-6076`). A
     llama.cpp provider adds one more operator-set address that reaches it.
   - `bearerHeaders` sends OpenRouter's `HTTP-Referer`/`X-Title` to every
     OpenAI-compatible host (`OpenRouter.hs:333-340`). llama.cpp uses
     `openAiHeaders` and does not.
   - `testModel` falls back to the global `rcDefaultModel` (`Setup.hs:823`), so
     another provider's model name can be sent in a test POST.

---

## 11. Testing (TDD)

Every item is RED first.

**Pure units** (`test/Seal/Providers/LlamaCppSpec.hs` — new):
1. `defaultLlamaCppBaseUrl == "http://localhost:9931"`.
2. `mkLlamaCppClient` with no key: `complete` does **not** return an error —
   against a WAI stub that records headers, it POSTs `{base}/chat/completions`
   with no `authorization` header, and the body has `stream: false` (or true).
3. With a key: the same request carries `authorization: Bearer <k>`.
4. `listModels` keyless calls `GET {base}/models` and returns
   `["ggml-org/Inkling-2-Mini-GGUF:Q8_0"]` from a stub, and
   `modelListAsksProvider` is `True`.
5. `supportsImages` reads `architecture.input_modalities` (`["text","image"]` →
   `True`, `["text"]` → `False`) — the live server's exact JSON.
6. Streaming: an SSE body with `delta.reasoning_content` then `delta.content`
   yields `StreamThinkingChunk` then `StreamTextChunk`; a `tool_calls` delta
   yields `StreamToolStart`/`StreamToolDelta`/`StreamToolEnd` with the server's
   real id.
7. A 400 `{"error":{"code":400,"message":"model 'x' not found"}}` surfaces as a
   `Left` carrying the server's message.
8. `openAiHeaders Nothing` has no `authorization`; `openAiHeaders (Just "k")`
   has exactly `content-type` + `authorization`.

**Readiness units** (`test/Seal/Providers/OllamaReadinessSpec.hs` additions):
9. `classifyLlamaCppReadiness`: 503 Loading → `RdLoading`; 200 + models → `RdReady n`;
   200 + empty list → `RdNoModels`; 200 + 401 models → `RdReadyUnknown`;
   refused + loopback → `RdNotRunning`; refused + other host → `RdUnknown`
   (per Amendment A1; otherwise `RdNotRunning`);
   never `RdNotInstalled`, never `RdNoFittingModel` (property over the inputs).
10. `readinessWire RdLoading == "loading"`, `readinessText RdLoading == "Loading Model"`,
    `readinessText RdReadyUnknown == "Ready"`, `readinessWire RdReadyUnknown == "ready-unknown"`.
11. `probeTargetForPath` rejects a non-http scheme, userinfo, and the SSRF
    literals — the same cases `probeTargetFor` pins today.

**Probe units** (`test/Seal/Providers/OllamaReadinessProbeSpec.hs` additions):
12. Kind dispatch: for a `llama-cpp` name the probe hits `/health` then
    `/v1/models`; for an `ollama` name it still hits `/api/tags` (assert the
    requested paths against a WAI stub).
13. `readinessSectionNames` includes the built-in `llama-cpp` and a
    `provider_type = "llama-cpp"` instance, and no other kind.
14. A llama.cpp probe never carries an `authorization` header (the existing
    keyless test, extended to the new kind).

**Registry units** (`RegistrySpec.hs` additions):
15. `providerLabel LlamaCppProvider == "llama-cpp"`,
    `vaultKeyName == "LLAMA_CPP_API_KEY"`, `defaultModelFor == ModelId ""`,
    `providerBaseUrlFor defaultRuntimeConfig == "http://localhost:9931"`.
16. `instanceKind` with `provider_type = "llama-cpp"` → `Right LlamaCppProvider`;
    a bad `provider_type` message now lists three values.
17. `resolveProvider` with no vault → `Right` (a `SomeProvider`), *not* a Left.
18. `resolveProvider` with a vault holding `LLAMA_CPP_API_KEY` → `Right`.
19. `resolveProvider` with a **locked** vault → still `Right` (Constraint 1).
20. `resolveLlamaCppInstance` with no `base_url` → `Left` naming the section.
21. `configuredProviders` includes `LlamaCppProvider` with no vault at all.

**Gateway API** (`test/Seal/Gateway/ApiProvidersSpec.hs` +
`ApiProvidersReadinessSpec.hs` additions):
22. `GET /api/providers/all` row for `llama-cpp`: `type: "llama-cpp"`,
    `authStatus: "keyless"`, `readiness: "loading"` when the probe answers 503.
23. `POST /api/providers` with `{name: "arrakis-llama", type: "llama-cpp",
    base_url: "http://arrakis.local:9931", default_model: "qwen3-8b"}` → 201,
    row `type: "llama-cpp"`, `authStatus: "keyless"`, and the config section has
    `provider_type = "llama-cpp"`.
24. `DELETE /api/providers/llama-cpp` resets the section and the provider is
    still listed; `DELETE /api/providers/arrakis-llama` removes it.
25. `POST /api/providers/llama-cpp/test` against a stub llama.cpp answers
    `ok: true`, `verified: true`, `modelNames: [...]`.
26. A keyless POST (`{name: "llama-cpp", base_url: "http://gpu:9931"}`) succeeds
    with the vault closed (no vault handle).
27. `PUT /api/providers/llama-cpp` with `base_url: ""` returns it to the default.

**Setup state** (`test/Seal/Setup/StateSpec.hs` additions):
28. The llama.cpp card is present, `requires_name: false`, and carries
    readiness; `withReadinessNote` fires for it when `notReady`.

**Security round-1 findings** (each RED first):
36. A locked vault + stored `LLAMA_CPP_API_KEY` → `resolveProvider` still
    `Right`, and `providerAuthStatus LlamaCppProvider == "keyless"` (S1).
37. A `VaultBackendError` from the vault → `resolveProvider` is `Left` carrying
    the fixed sentence, not a keyless client, and the body does not contain the
    backend's own error text (S2, R3).
38. `optionalVaultKey` table: `Nothing` handle, `VaultKeyNotFound`,
    `VaultNotFound`, `VaultLocked` → `Right Nothing`; `VaultBackendError` →
    `Left` (S2, all five rows).
39. `mkLlamaCppClient mgr (Just k) …` sends `authorization: Bearer k` and a
    keyless one sends none — the two directions of S3, through
    `withOptionalKey`.
40. `POST /api/providers/llama-cpp/test` with **no vault handle** answers 200
    and `verified: true`; `POST /api/providers/ollama-cloud/test` with no
    handle still answers 500 (S4).
41. The `readiness` decoder in `core/api/providers.ts` decodes `"loading"` to
    `'loading'` (not `null`) — a decoder-level test, not just `providerPill`
    (S5).
42. `providerMeta({type: 'llama-cpp', readiness: 'not-running'})` contains no
    "Ollama"; `providerMeta({name: 'llama-cpp', type: 'llama-cpp', auth:
    'vault-locked', readiness: 'ready', …})` is set up and shows "Running" (S1, S6).
43. Wizard `readinessPill('loading', null)` → `{text: 'Loading model', tone:
    'warn'}` (not `null`) — `ui/setup/providers.test.ts` (I2).
44. `providerName`/`providerAbout` for the `llama-cpp` card give "llama.cpp" and
    its own description, not the raw label (I2).
45. Rendering `ProviderStep` for a llama.cpp card in each of `loading`,
    `not-running` and `no-models` yields text that never contains "Ollama", and
    the footer hint beside the disabled primary does too (I1).
46. `providerMeta` for a llama.cpp row with `defaultModel: ''` says "No model
    chosen yet", not a blank line (I3).
47. `mkOpenRouter …` / `mkOpenAICompatible …` yield `orAllowKeyless == False` —
    Constraint 6's backstop, the cheapest RED test in the list (C4).
48. `seedProviderDefaults LlamaCppProvider cfg` leaves the section **without**
    a `default_model` key (C1); so does `POST /api/providers {name:"llama-cpp",
    base_url:"…"}` (`seedCfg`) (C1).
49. `/provider test llama-cpp` runs with the vault shut and reaches the provider;
    `/provider test ollama-cloud` still prints the vault message (C6).
50. `providerPill({type: 'llama-cpp', auth: 'vault-locked', readiness: 'ready'})`
    → `{text: 'Running', tone: 'ok'}`; `isSetUp` is `True` for it (R2).
51. `POST /api/providers/llama-cpp/test` with no vault and no posted model does
    **not** send another provider's `rcDefaultModel` (C7); with an explicit
    `model` it sends that one.
52a. `GET /api/providers` for a llama.cpp instance is `ready`/`ready-unknown`/
    `loading`, never `pending` (A4).
52b. `Setup.hs readinessKeys` for a `RdReadyUnknown` card emits no
    `readiness_models` key (A2).
53. `providerAuthStatus LlamaCppProvider` with a locked vault is `"keyless"`,
    with a backend fault is `"none"` — never `"vault-locked"` (A5). The same for a
    llama.cpp **instance** via `providerAuthStatusByName` (X1).
55. `DELETE /api/providers/llama-cpp` with no vault handle → 204 and the section
    is reset; `DELETE /api/providers/arrakis-llama` with no vault handle → 204
    and the section is deleted; `DELETE /api/providers/anthropic` with no handle
    → still 500 (X2).
54. `needsVaultHandle`: `llama-cpp` (built-in and instance) `False`; every
    other kind — ollama (loopback or ollama.com), ollama-cloud, anthropic,
    openai, openrouter, openai-compatible, and a generic instance — `True`;
    an unresolvable name `True` (R1, A1, security round 3 F1, round 4 F2).
56. `providerAuthStatusByName` for a llama.cpp instance with a locked vault is
    `"keyless"` and with a backend fault is `"none"` — never `"vault-locked"`
    and never `"keyless"`-on-a-fault (security round 4, F1, Y2).

**Frontend units** (`frontend/src/core/settings/providers.test.ts`,
`frontend/src/core/setup/flow.test.ts`, `frontend/src/core/sessions/modelBox.test.ts`):
29. `offerable` includes `'llama-cpp-instance'` beside `'ollama-instance'`.
30. `newProviderBody({type: 'llama-cpp-instance', …})` →
    `{name, type: 'llama-cpp', base_url, default_model}` and **no** `api_key`
    when the key box is empty; `newProviderProblem` accepts it with no key.
31. `providerPill({readiness: 'loading'})` → `{text: 'Loading model', tone: 'warn'}`.
32. `needsKey` is `False` for a llama.cpp card; `providerBlocked` is `True` for
    `loading`.
33. `readinessLabel('loading', null) === 'Loading Model'`.
34. `providerMeta` for a llama.cpp row never says "Ollama".
35. `hasAddress` is `True` for `llama-cpp`; clearing it sends `base_url: ''`.

**E2E** (`frontend/e2e/`): `fake-llamacpp.ts` mirroring `fake-ollama.ts`
(`/health`, `/v1/models`, SSE `/v1/chat/completions`), one Settings spec that
creates a llama.cpp instance and sees its badge.

**Human verification (required before ready)** — run against the live server on
`127.0.0.1:9931`:
- `make serve`, Settings → Providers shows **llama.cpp** with a Running badge;
- create a session on it, send a message, see the reply stream and the reasoning
  shown as reasoning;
- run one tool call and see it execute;
- point the address at a dead port and see Not running; put an invalid
  `--alias` model and see the server's 400 in the transcript.

---

## 12. Risks

| risk | mitigation |
|---|---|
| A readiness gate missed → a llama.cpp row shows no badge, or **shows Ollama's** | The canonical list is §4.4's table, not this one. Five `API.hs` sites move to `probedKind` — `:1024` (custom rows), `:1026` (the per-built-in readiness fetch, A7), `:5542` (`providerInfoJson`), `:5587`, `:5660` — and `:5674` is deliberately **excluded** (it gains its own llama.cpp case instead, §4.4/X1). Three probe-side sites: `instanceUrl`, `readinessSectionNames`/`ollamaSectionNames`, `probeWithModels`; plus `Provider.hs`'s `providerReadinessSegment`. Tests 22 and 52a assert it on the wire |
| A keyless path accidentally changes a keyed provider | `orAllowKeyless` defaults `False` **and test 47 asserts it for `mkOpenRouter`/`mkOpenAICompatible`** — the one assertion that is Constraint 6's backstop; tests 2/3/8 pin both directions |
| The vault gate predicate is wrong because it is pure over the kind | `needsVaultHandle` takes the config and the name; test 54 enumerates all seven kinds plus the loopback/cloud Ollama split |
| A stored key silently dropped, or sent where it should not be | `withOptionalKey` builds the header from the key; tests 3, 39 |
| The rename temptation (§4.5) balloons the diff | explicitly out of scope, recorded here |
| A count-less ready state renders "Ready · 0 Models" | `RdReadyUnknown` is a new constructor (C5), so `RdReady !Int`'s invariant and its tests are untouched; `Setup.hs:352`'s `readinessKeys` gains the `n > 0` guard (A2) and a test (52) |
