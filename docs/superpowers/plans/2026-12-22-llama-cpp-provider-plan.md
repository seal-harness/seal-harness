# llama.cpp provider — Implementation Plan

**Design**: `docs/superpowers/specs/2026-12-22-llama-cpp-provider-design.md`
(round 5, Design Review Gate passed — all five reviewers APPROVE)
**Requirements**: `docs/superpowers/requirements/2026-12-22-llama-cpp-provider-requirements.md`
(frozen 2026-12-22; 5 decisions taken) + **Amendment A1**
(`2026-12-22-llama-cpp-provider-requirements-amendments.md`): a remote refused
address shows Status unknown, not "Not running" — recorded 2026-12-22.
**Branch**: `feat/llama-cpp-provider`
**Date**: 2026-12-22

<!-- gate: Plan Review Gate PASSED 3/3 on this text (feasibility, completeness, scope) -->
<!-- gate-rounds: 12 (rounds 4-12 this session; every round's findings are in the commit log) -->

## Gate status

**Plan Review Gate: 3/3 PASS** on this text — round 12, three fresh reviewers,
no cross-visibility:

| Reviewer | Verdict | Key finding |
|---|---|---|
| Feasibility | PASS | paths exist; ordering acyclic; the "does not exist yet" claims hold (`openAiHeaders`, `withOptionalKey`, `KEYLESS` are all absent from the tree; `withHeaders` is a local at `Ollama.hs:614`); the six literal-list assertions WU2 names are real and belong to WU2 |
| Completeness | PASS | all 13 Done-whens map to a unit with a DoD and named tests (design §11 + plan-added 57–76); integration sites verified (`resolveProviderByName` wildcard, `siOllamaReadiness` consumers, the `OpenRouter` record) |
| Scope & Alignment | PASS | every Done-when owned; out-of-scope items respected; baseline wording carried verbatim ("pre-filled", "llama.cpp (another machine)") |

Honest note on the gate, recorded rather than hidden: this plan took **twelve
rounds** (rounds 4–12 in one session), well past the skill's 3-iteration cap.
Every round found at least one real, code-verified defect — among them three
things no reviewer caught: `resolveProviderByName`'s wildcard arm, `seedCfg`'s
hardcoded `"ollama"`, and the design's `instanceUrl` formula breaking an
existing Ollama-instance test (13c). Two findings were rebutted from the record
(the locked-vault auth table; `RdReadyUnknown` being blessed by amendment A1);
one reviewer claim (an `ApiSetupSpec` that pins six cards) proved false on
inspection. Feasibility timed out twice before the narrower prompts.

Method: strict TDD per unit. Each unit's RED test is written and **run against
the pre-unit tree, with the failure recorded in the commit message**, before its
implementation. A unit's commit is green: any unit that widens a signature also
updates every call site in the same commit, and its Files list names them.

**Every unit's commit runs `make check`** — build + `cabal test` + `hlint` +
frontend tests + frontend lint. That is Done-when 13.

---

## Starting facts, verified against the tree (not assumptions)

| Fact | Verification |
|---|---|
| `KnownProvider` has 6 constructors (`Registry.hs:76-94`): Anthropic, Ollama, OllamaCloud, OpenRouter, OpenAI, OpenAICompatible | read `Registry.hs:76-94` |
| The totality functions over `KnownProvider` are: `providerLabel`, `vaultKeyName`, `defaultModelFor`, `providerBaseUrlFor` (inner `builtInBaseUrl`), `resolveProvider`, `configuredProviders`, `providerAuthStatus` (`API.hs:5696`), `staticModelsFor` (`API.hs:6380`), `providerDisplayName` (`Setup/State.hs:441`), `instanceKind`, `instanceKindError` | `grep -rn "OllamaCloudProvider\|OpenAICompatibleProvider" src/` |
| `providerRequiresBaseUrl` / `providerRequiresName` are `_` arms, not per-constructor | `Registry.hs:441-449` |
| `knownProviders` order is a test assertion (`RegistrySpec.hs:149-153`) | read the spec |
| `providerLabel` injectivity is a property test (`RegistrySpec.hs:177-190`) | read the spec |
| `vaultKeyName` injectivity is a property test (`RegistrySpec.hs:185`) | read the spec |
| `validateProviderName` reserves every built-in label via `providerLabel knownProviders` (`Registry.hs:136-138`) | read the function |
| `instanceKind` accepts `"ollama"` and `"openai-compatible"` only (`Registry.hs:169-170`); `instanceKindError` names two values (`:175-178`) | read the functions |
| `Seal.Providers.Ollama` is 617 lines; `mkOllama`, `ollamaNeedsKey`, `defaultOllamaBaseUrl` are exported (`:9-30`); `withHeaders` is **not** exported — it is a local helper at `:613-617`; neither `openAiHeaders` nor `withOptionalKey` exists yet (`bearerHeaders`, `OpenRouter.hs:333-339`, is the existing header builder), so WU1 writes both in `OpenRouter.hs` (it does not edit `Ollama.hs`) | read `Ollama.hs:9-30, 613-617`; `grep -rn openAiHeaders src/` |
| `OpenRouter` (`mkOpenAICompatible`, `sendChatCompletion`, `streamChatCompletion`, `listModels`, `checkKey`, `supportsImages`, `modelListAsksProvider`, `bearerHeaders`, `decodeModelIds`, `modelAcceptsImages`) is the OpenAI-compatible client | read `OpenRouter.hs:536-580, 653-666` |
| `needsKeyText` is at `OpenRouter.hs:582`; the `orApiKey` branches are `listModels` `:542`, `modelListAsksProvider` `:549`, `checkKey` `:551`, `supportsImages` `:560`, `complete` `:567`, `streamComplete` `:575` | read `OpenRouter.hs:536-580` |
| `streamChatCompletion` sends `stream: true` + `stream_options.include_usage` and reads SSE via `OpenAIStream` | read `OpenRouter.hs:430-512`, `OpenAIStream.hs:133-228` |
| `OpenAIStream.decodeChoice` maps `reasoning_content`/`reasoning` → `StreamThinkingChunk` (`:154-157`) | read the module |
| `OpenAIStream.toolStep` handles per-index incremental tool calls with real ids | read `OpenAIStream.hs:178-212` |
| `decodeModelIds` reads `data[].id` (`OpenRouter.hs:640-649`); `modelAcceptsImages` reads `data[].architecture.input_modalities` (`:653-666`) | read the module |
| `OllamaReadiness` has 8 constructors (`:64-73`); `readinessWire` (`:255-264`); `readinessText` (`:241-251`) | read the module |
| The readiness enum is enumerated in **7** frontend places: `core/api/setup.ts:11,45`; `core/api/providers.ts:81,85`; `core/settings/providers.ts` `providerPill`/`providerMeta`; `core/sessions/modelBox.ts:41-52`; plus `core/setup/flow.ts:156-158`, `core/settings/agents.ts:100`, `ui/setup/providers.ts:25-31` | `grep -rn "'not-running'" frontend/src` |
| `readinessKeys` in `Setup.hs:347-355` binds `RdReady n` unconditionally | read the function |
| `readinessFields` in `API.hs:5555-5565` gates on `Just st | isOllama` | read the function |
| The readiness gates in `API.hs` are `:1024` (custom rows), `:1026` (one shared `adOllamaReadiness "ollama"` for every built-in), `:5542` (`providerInfoJson`), `:5587`, `:5660`, `:5674` (`providerAuthStatusByName`) | read `API.hs:1018-1029, 5535-5545, 5580-5590, 5650-5680` |
| `OllamaReadinessProbe.instanceUrl` is `resolvedKind cfg name /= Just OllamaProvider = Nothing` (`:189-194`); `ollamaSectionNames` (`:198-203`); `probeWithModels` (`:294-310`); `probeOnce` (`:289-290`, exported, 3 spec callers `:74,88,501`); `refreshOne` (`:252-253`); `refreshAll` (`:275-278`) | read the module |
| `probeTargetFor` (`OllamaReadiness.hs:316-345`) applies scheme/userinfo/SSRF floor + `redirectCount = 0` + 2 s timeout | read the function |
| `providerAuthStatusByName` (`API.hs:5667-5691`) sends a custom name to `instanceAuthStatus` whose `Left VaultLocked -> "vault-locked"` arm fires before its cloud test; a non-Ollama instance gets `probeVault` | read the function |
| `providerAuthStatus` (`API.hs:5696-5724`) is a bare `case kp of` with no `do` block | read the function |
| `handleProviderTest` answers 500 when the vault handle is `Nothing` (`Setup.hs:714-718`); `testModel` falls back to the global `rcDefaultModel` (`:822-824`) | read the function |
| `handleProviderDelete` answers 500 when the vault handle is `Nothing` (`API.hs:5942-5944`) before `resetsSection` (`:5953`) | read the function |
| `withVaultHandle` (`Command/Provider.hs:144-147`) prints "vault not configured" and skips the body; used by `addCmd:175`, `testCmd:326` | read the function |
| `seedProviderDefaults` (`Command/Provider.hs:165-170`) writes `pcDefaultModel = Just (modelText (defaultModelFor kp))` whenever the section has none | read the function |
| `resolveCreateTarget` returns `defaultModelFor kp` for a built-in (`API.hs:5818`); `seedCfg`'s `cfg3` (`API.hs:5772-5775`) writes it unless `isOllamaInstance` | read the functions |
| `providerAuthStatus LlamaCppProvider` is a new arm; `providerAuthStatus` is at `:5696` | — |
| `ProviderEditor.tsx` reads `builtInOllama` at 7 sites: `:52,:55,:61,:94,:124,:134,:136`; `ollamaInstance` at `:53,:106,:109,:148` (the `:106` placeholder is a fourth site) | `grep -n builtInOllama frontend/src/ui/settings/ProviderEditor.tsx` |
| `NewProviderEditor.tsx` has `custom` at `:45`, `keyless` at `:46`, the `onChange` key-clear at `:62-64`, `COPY` at `:13-24`, option label at `:66` | read the file |
| `ConnectResult.tsx:89` is `const keyless = card.id === 'ollama'` | read the file |
| `providerBlocked` (`flow.ts:156-158`) is a closed list; `unknown` never blocks | read the function |
| `ProviderStep.tsx`: footer hint `:109`, `DownNotice` title `:202`, body `:196-200`, Ollama-only button `:206`, `OPTIONAL_ADDRESS` `:12`, `RESERVED` `:13` | read the file |
| `ui/setup/providers.ts`: `NAMES`/`ABOUT` `:3-22`, `readinessPill` `:25-31` with `default: return null` | read the file |
| `core/setup/report.ts:48` `PROVIDERS` list (read at `:67` and `:74`, so a missing `'llama-cpp'` renders `custom` in the failure report) | read the file |
| `seal-harness.cabal` `exposed-modules` at `:144-146`; `other-modules` at `:843-847`; `test/Main.hs` wires specs | read the cabal + `test/Main.hs` |
| `frontend/e2e/fake-ollama.ts` is the fake-server model | read `frontend/e2e/` |
| No `llama-server` is in PATH on this machine; a live router-mode server is on `127.0.0.1:9931` | `which llama-server`; `curl /health` |

---

## File-scope discipline

Each unit declares every file it may touch, including the call sites a signature
change forces. Anything outside that list is a scope violation.

**Ordering dependency (feasibility round 2):** WU2 creates the four kind
predicates in `Registry.hs` (`probedKind`, `defaultUrlFor`, `needsVaultHandleKind`,
`needsVaultHandle`). **WU3 and WU4 depend on WU2 having landed them** — they
*use* those names and do not edit `Registry.hs`, so each of WU3 and WU4 carries
"depends on WU2" in its header. The compiler cannot catch an unlisted name, so
this ordering is stated here rather than left to `-Werror`.

`seal-harness.cabal` and `test/Main.hs` are merge hotspots — edits there are
minimal (one new module line per new module, one spec line per new spec), and
each unit that touches them rebases first.

### The `KnownProvider` widening

Adding `LlamaCppProvider` breaks the compile at every totality function, so the
compiler enumerates the work. Exhaustive sites that break (all in WU1/WU2):

| File | What breaks |
|---|---|
| `src/Seal/Providers/Registry.hs` | `KnownProvider`, `providerLabel`, `vaultKeyName`, `defaultModelFor`, `providerBaseUrlFor` (`builtInBaseUrl`), `resolveProvider`, `configuredProviders`, `configuredCustomProviderNames`, `instanceKind`, `instanceKindError`. **And `resolveProviderByName`: the compiler does NOT catch this one** — its instance dispatch (`:346-351`) has `Right _ -> resolveOpenAICompatible`, a `_` arm that swallows `LlamaCppProvider`; a keyless llama.cpp *instance* would fail closed on a missing key. WU2 DoD 4 adds `Right LlamaCppProvider -> resolveLlamaCppInstance` there (its three callers are `Command/Serve.hs:950`, `Command/Provider.hs:385,398`; no caller changes) |
| `src/Seal/Gateway/API.hs` | `providerAuthStatus` (`:5696`), `staticModelsFor` (`:6380`), `resolveCreateTarget` (`:5818`), `handleProviderDelete` (`resetsSection`), `isOllamaInstance` (`:5764-5790`) |
| `src/Seal/Setup/State.hs` | `providerDisplayName` (`:441`), `withReadinessNote` (`:384`), `notReady` (`:404`), the "add an LLM provider" sentence (`:376`), `providerCards` (`:431`) |
| `test/Seal/Providers/RegistrySpec.hs` | `knownProviders` order (`:150-153`), label/key/default/base-url assertions, `instanceKind` assertions |
| `test/Seal/Setup/StateSpec.hs` | any exhaustive expectation over cards |

### The `RdLoading` / `RdReadyUnknown` widening

Adding constructors to `OllamaReadiness` breaks every exhaustive `case`:

| File | What breaks |
|---|---|
| `src/Seal/Providers/OllamaReadiness.hs` | the data type, `readinessText`, `readinessWire` |
| `src/Seal/Gateway/API.hs` | `readinessFields` (`:5555`) — `RdLoading`/`RdReadyUnknown` fall to `_`; no change needed beyond confirming the `_` arm exists |
| `src/Seal/Gateway/Setup.hs` | `readinessKeys` (`:347-355`) — needs the `RdReady n | n > 0` guard (design A2) |
| `src/Seal/Setup/State.hs` | `notReady` (`:404`) — add `RdLoading` |
| `frontend/src/core/api/setup.ts` | `Readiness`, `READINESS` |
| `frontend/src/core/api/providers.ts` | `READINESS`, `readiness` decoder |
| `frontend/src/core/settings/providers.ts` | `providerPill`, `providerMeta` |
| `frontend/src/core/sessions/modelBox.ts` | `readinessLabel` |
| `frontend/src/core/setup/flow.ts` | `providerBlocked` |
| `frontend/src/core/settings/agents.ts` | `READINESS` |
| `frontend/src/ui/setup/providers.ts` | `NAMES`, `ABOUT`, `readinessPill` |
| tests | `OllamaReadinessSpec`, `ApiProvidersSpec`, `ApiProvidersReadinessSpec`, `OllamaReadinessProbeSpec`, `StateSpec` |

### Amendment A1 (recorded 2026-12-22)

The design's §4.2 sends a **remote** refused llama.cpp address to `RdUnknown`
(never "Not running") — the same rule `classifyOllamaReadiness` already applies
and the one the operator approved for Ollama instances (2026-12-17 A1). The
requirements' Done-when 3 said "Not running" unqualified, so this was put to the
operator and **recorded** in
`docs/superpowers/requirements/2026-12-22-llama-cpp-provider-requirements-amendments.md`
(auto-approved 2026-12-22, operator "defaults"; listed in the PR description).
WU4 is **unblocked** and implements the amendment's row.

- WU4's classifier row is `Left OpeRefused + other host -> RdUnknown` (per the
  recorded A1).
- If the operator later declines, the row becomes `RdNotRunning` for
  `LlamaCppProvider` only (one row + one test).

Either way the code shape is the same; the difference is one classifier row and
one test. **A1 is recorded — WU4 may start.**

---

## Work units

Six units. Ordering: the pure client first (no compile ripple), then the kind
and its totality sweep, then the API surfaces, then readiness, then the
frontend, then docs/e2e.

### WU1 — The keyless-capable client (`Seal.Providers.LlamaCpp`)

**Files**: `src/Seal/Providers/LlamaCpp.hs` (new), `src/Seal/Providers/OpenRouter.hs`,
`test/Seal/Providers/OpenRouterSpec.hs` (test 47's natural home — `orAllowKeyless`
is a field of the record that spec constructs),
`seal-harness.cabal` (exposed-modules + other-modules for the spec),
`test/Main.hs` (wire the spec), `test/Seal/Providers/LlamaCppSpec.hs` (new).

**Why `OpenRouterSpec.hs` is here (plan-gate round 9):** `orAllowKeyless` is a
new field on `data OpenRouter`, and test 47 (`mkOpenRouter`/`mkOpenAICompatible`
still yield `orAllowKeyless == False`) belongs beside the other record tests.
No existing `OpenRouterSpec` assertion flips: `orAllowKeyless` defaults `False`,
so the no-key `listModels`/`complete`/`supportsImages` behaviour those tests
pin is unchanged (`OpenRouter.hs:541-565`). The spec is listed so the new test
has an owner, not because anything there breaks.

**DoD**:
1. `defaultLlamaCppBaseUrl == "http://localhost:9931"`.
2. `mkLlamaCppClient mgr Nothing base model` sends a request with **no**
   `authorization` header and returns a decoded reply against a WAI stub.
3. `mkLlamaCppClient mgr (Just k) base model` sends `authorization: Bearer <k>`
   (the two directions of design S3).
4. `listModels` keyless calls `GET {base}/models` and returns the stub's ids;
   `modelListAsksProvider` is `True`.
5. `supportsImages` for a keyless llama.cpp needs **no change**: with no key
   `OpenRouter.supportsImages` already returns `True` (the image is tried and a
   refusal comes back as the server's error, `OpenRouter.hs:560-565`); with a key
   it reads `architecture.input_modalities` as today. No new behaviour here (the
   plan-review scope reviewer flagged this as creep; the code shows it is a
   no-op, so the DoD asserts *no regression*, not a new capability).
6. Streaming: `delta.reasoning_content` → `StreamThinkingChunk`, `delta.content`
   → `StreamTextChunk`, `delta.tool_calls` → `StreamToolStart/Delta/End` with the
   server's real id; `usage` chunk → `StreamDone`.
7. A 400 `{"error":{"code":400,"message":"model 'x' not found"}}` surfaces as a
   `Left` carrying the server's message. **And an empty model is sent as the
   empty string, never replaced** by another provider's model — the server
   answers `400 {"message":"model name is missing from the request"}`, which
   surfaces verbatim (design §2 Decision 4: the two 400s are different and both
   are shown as the server wrote them; test **69**).
8. `openAiHeaders Nothing` has no `authorization`; `openAiHeaders (Just k)` has
   exactly `content-type` + `authorization` (no `HTTP-Referer`/`X-Title`).
9. `orAllowKeyless` defaults `False`: `mkOpenRouter` / `mkOpenAICompatible` keep
   today's fail-closed behaviour (design test 47 — Constraint 6's backstop).
10. `make check` clean.

**Tests (RED first)**: design §11 items 1–8 and 47; plus **69** (an empty model
is sent as `""` and the server's "model name is missing" 400 surfaces verbatim
— design §2 Decision 4).

**Notes**: `orAllowKeyless` decides only whether a *missing* key is an error; a
present key is always sent. WU1 writes **two new helpers** in `OpenRouter.hs` —
`openAiHeaders` (DoD 8; it does not exist today — the existing header builder
is `bearerHeaders`, `OpenRouter.hs:333-339`) and `withOptionalKey` beside it —
because `Ollama.withHeaders` is **not** exported (`Ollama.hs:9-30`; it is a
local at `:613-617`) and `Ollama.hs` is not in this unit's Files list. No new
JSON codec — reuse `OpenRouter.encodeRequest`, `sendChatCompletion`,
`streamChatCompletion`, `decodeModelIds`, `modelAcceptsImages`.

### WU2 — The kind and its totality sweep

**Files**: `src/Seal/Providers/Registry.hs`, `src/Seal/Gateway/API.hs`,
`src/Seal/Setup/State.hs`, `src/Seal/Command/Provider.hs`,
`src/Seal/Gateway/Setup.hs`,
`test/Seal/Providers/RegistrySpec.hs`, `test/Seal/Setup/StateSpec.hs`,
`test/Seal/Gateway/SetupApiSpec.hs`, `test/Seal/Gateway/ApiProvidersSpec.hs`,
`test/Seal/Command/ProviderSpec.hs`, `test/Seal/Config/FileSpec.hs`.

**Why these specs are WU2's (plan-gate rounds 5 and 6):** adding `LlamaCppProvider`
to `knownProviders` breaks **literal-list** assertions the compiler cannot see.
Every row below must be updated **in WU2's commit** or WU2 cannot be green
inside its own file scope. (**Not** listed: the `knownProviders`-driven
property assertions — `RegistrySpec.hs:190` (labels round-trip), `:665` (every
built-in label is reserved) and `:733` (`instanceKind` fixes every built-in's
kind) — they are quantified over the list, so they stay true when a seventh
constructor joins (plan-gate round 9).)

| spec | what breaks |
|---|---|
| `test/Seal/Setup/StateSpec.hs:151-165` | five exact vectors — `pcId`, `pcConfigured`, `pcLabel`, `pcRequiresBaseUrl`, `pcRequiresName` — all six-element |
| `test/Seal/Gateway/SetupApiSpec.hs:205-207` | `map (cardText "id") cards \`shouldBe\`` the six ids |
| `test/Seal/Gateway/ApiProvidersSpec.hs:125-132` | `byName \`shouldBe\`` a six-entry `Map.fromList` |
| `test/Seal/Providers/RegistrySpec.hs:592-598` | TWO `configuredProviders … \`shouldBe\` [OllamaProvider]` vectors (no vault / empty vault) |
| `test/Seal/Providers/RegistrySpec.hs:641-646` | a third `configuredProviders … \`shouldBe\` [OllamaProvider]` (locked vault) |
| `test/Seal/Command/ProviderSpec.hs:220-232` | "list prints a hint when no providers are configured": with `LlamaCppProvider` configured unconditionally, `configuredProviders` is **never** `[]`, so the `"no providers configured"` hint (`Provider.hs:245-246`) becomes **unreachable**. The test must assert the llama.cpp row is listed instead (keeping its cloud-Ollama-exclusion assertion), and the dead hint branch is noted, not deleted (scope: nothing else uses it) |

`RegistrySpec.hs` is already a WU2 file; the other four join the list. WU3
keeps them for its own added assertions.

**Depends on:** WU1 (`defaultLlamaCppBaseUrl`, `mkLlamaCppClient`).
**Creates** the kind predicates WU3/WU4 use (DoD 8).

**DoD**:
1. `KnownProvider` has `LlamaCppProvider`; `providerLabel` `"llama-cpp"`,
   `vaultKeyName` `LLAMA_CPP_API_KEY`, `defaultModelFor` `ModelId ""`,
   `providerBaseUrlFor` `defaultLlamaCppBaseUrl`, `staticModelsFor` `[]`,
   `providerDisplayName` `"llama.cpp"`.
2. `instanceKind` with `provider_type = "llama-cpp"` → `Right LlamaCppProvider`;
   `instanceKindError` names three accepted values.
3. `resolveProvider … LlamaCppProvider`: no vault → `Right` a `SomeProvider`;
   locked vault → `Right`; backend fault → `Left` the fixed sentence (never the
   raw backend text). A `LLAMA_CPP_API_KEY` in the vault is used.
4. `resolveLlamaCppInstance`: no `base_url` → `Left` naming the section; else
   `Right` (keyless or keyed). **And `resolveProviderByName` (`Registry.hs:346-351`)
   dispatches `Right LlamaCppProvider -> resolveLlamaCppInstance`** — its current
   `Right _ -> resolveOpenAICompatible` arm is a wildcard, so the compiler will
   NOT flag it; without this row a keyless llama.cpp *instance* fails closed on a
   missing key. Test 64 asserts `resolveProviderByName` on a `llama-cpp` instance
   with a `base_url` and no vault resolves `Right` (and for `ollama-cloud` still
   `Left`).
5. `configuredProviders` includes `LlamaCppProvider` with no vault at all;
   `configuredCustomProviderNames` counts a `llama-cpp` instance with a
   `base_url` and no key (test **76**: a `llama-cpp` instance section with a
   `base_url` and no key is counted; one with no `base_url` is not). Because
   the built-in is now unconditionally configured, **every** install gains the
   llama.cpp row — on a machine with no `llama-server` that row must read
   **Not running** (WU4 DoD 2's `refused + loopback → RdNotRunning`), never a
   false "Running" (scope round 12 note).
6. `validateProviderName "llama-cpp"` refuses it as a built-in type (the
   existing reserved-name rule, asserted), and `isProviderName "llama-cpp"` is
   `True` — the check cron's `validateProvider` (`Cron/Operations.hs:311-316`)
   and the agent form read (Done-when 6; asserted in
   `RegistrySpec.hs`, which is WU2's file).
7. `seedProviderDefaults LlamaCppProvider` writes **no** `default_model` key
   (empty default never seeded — CTO C1); so does `POST /api/providers`
   `{name:"llama-cpp", base_url:"…"}`.
8. **The kind predicates live in `Registry.hs` and are created here (design §4.4,
   feasibility round 2):** `probedKind :: KnownProvider -> Bool` and
   `defaultUrlFor :: KnownProvider -> Maybe Text`, both wildcard-free over all
   seven constructors, exported. `probedKind` is `True` for `OllamaProvider` and
   `LlamaCppProvider` only; `defaultUrlFor` gives `defaultLlamaCppBaseUrl` /
   `defaultOllamaBaseUrl` and `Nothing` for the rest. Plus
   `needsVaultHandleKind :: KnownProvider -> Bool` (only `LlamaCppProvider`
   `False`) and `needsVaultHandle :: RuntimeConfig -> Text -> Bool` (= `maybe
   True needsVaultHandleKind (resolvedKind cfg name)`), exported. WU3 and WU4
   **use** these; neither re-declares or edits `Registry.hs`.
9. **No config migration (Done-when 12, Constraint 7).** A `config.toml`
   carrying `[providers.llama-cpp]` and one carrying a
   `provider_type = "llama-cpp"` instance both load with the provider present
   (`loadRuntimeConfig` in `test/Seal/Config/FileSpec.hs`); an existing config
   with no `llama-cpp` anywhere loads unchanged. **Known pre-existing hazard:**
   the config normalizer drops a `[providers.<name>]` section written after
   another top-level table (requirements "Out of scope"); the test writes each
   section first or alone, matching how the Ollama-instances tests do it, and
   the hazard is recorded here rather than silently depended on.
10. **Every row of the table above is updated in this commit** (six rows; the
    compiler sees none of them — they are literal lists). Specifically: the
    three exact-vector specs grow a seventh entry, the three `configuredProviders`
    vectors grow `LlamaCppProvider` beside `OllamaProvider`, and
    `ProviderSpec.hs:220-232` asserts the llama.cpp row instead of the now
    unreachable `no providers configured` hint. The `knownProviders`-driven
    property assertions (`RegistrySpec.hs:190,665,733`) need no edit and stay
    green.
11. `make check` clean.

**Tests**: design §11 items 15–21, 48, 54; plus **62** (both config sections load;
an existing config loads unchanged — `Seal.Config.FileSpec`), **63**
(`probedKind` / `defaultUrlFor` / `needsVaultHandleKind` enumerate all seven
constructors — a `knownProviders`-driven assertion, so an eighth kind cannot
slip past `-Wincomplete-patterns`), **64** (`resolveProviderByName` on a
keyless `llama-cpp` instance → `Right`, the wildcard-arm guard) and **76**
(`configuredCustomProviderNames` counts a `llama-cpp` instance with a
`base_url` and no key, and not one without).

**Notes**: `resolveProvider` and `resolveLlamaCppInstance` thread `Left e -> Left
e` (the fixed sentence, design Y3). `optionalVaultKey` is new and exported from
`Registry`; it is the single vault-error rule (§2.3 table). `providerNeedsKey`
is not needed as a separate predicate — `needsVaultHandle` (WU3) is the one.

### WU3 — The gateway API surfaces: create, delete, test, auth status

**Depends on:** WU2 (the kind predicates in `Registry.hs`).
**Files**: `src/Seal/Gateway/API.hs`, `src/Seal/Gateway/Setup.hs`,
`src/Seal/Command/Provider.hs` (addCmd, listCmd, authLabel,
providerReadinessSegment, withVaultHandle), `src/Seal/Command/Model.hs`
(`/model use` / `/model list` — pinned by a test, expected to need no code
change; it is here so a real change is not a scope violation),
`test/Seal/Gateway/ApiProvidersSpec.hs`, `test/Seal/Gateway/SetupApiSpec.hs`,
`test/Seal/Command/ProviderSpec.hs`, `test/Seal/Command/ModelSpec.hs`,
`test/Seal/Cron/OperationsSpec.hs`, `test/Seal/Session/StoreSpec.hs`.

**DoD**:
1. `POST /api/providers {name:"arrakis-llama", type:"llama-cpp", base_url, default_model}`
   → 201, row `type: "llama-cpp"`, `authStatus: "keyless"`, config section has
   `provider_type = "llama-cpp"`. **Two code gates block this today (plan-gate
   round 9), and neither DoD named them:**
   - `resolveCreateTarget` (`API.hs:5813-5834`) rejects any custom `type` that
     is not `"openai-compatible"` or `"ollama"` (`:5820` → 400 "unknown
     provider"). It gains a `"llama-cpp"` arm returning
     `Right (name, "llama-cpp", vaultKeyNameForName name, ModelId "")` — the
     empty default, Decision 4 (no `defaultModelFor` seeding for this kind).
   - `seedCfg`'s `cfg7` (`API.hs:5787-5789`) writes
     `pcProviderType = Just "ollama"` for `isOllamaInstance`. That literal must
     become `Just typeId`, or the instance's section carries the wrong kind.
   Both are in `src/Seal/Gateway/API.hs` (already in this unit's Files list).
2. `POST /api/providers {name:"llama-cpp", base_url}` succeeds with **no vault**.
   **And so does a custom instance with no key** (Done-when 2, plan-gate round
   9): `POST /api/providers {name:"arrakis-llama", type:"llama-cpp",
   base_url:"http://arrakis.local:9931", default_model:"qwen3-8b"}` with no
   vault handle → 201. `storeProviderKey` (`API.hs:5852`) is already a no-op
   for an empty key and 500s only when a key IS sent with no vault — the test
   pins both (key sent + no vault → 500; key empty + no vault → 201).
3. `DELETE /api/providers/llama-cpp` with no vault handle → 204 and the section
   is reset; with an open vault holding `LLAMA_CPP_API_KEY` → the key is gone
   (design Z4: the gate decides only the 500, `removeVaultKeys` still runs);
   `DELETE /api/providers/anthropic` with no vault → still 500. **And removing a
   llama.cpp *instance* deletes its section** (Done-when 9's first clause): with
   no vault handle, `DELETE /api/providers/arrakis-llama` answers 204 and the
   `[providers.arrakis-llama]` section is gone.
4. `POST /api/providers/llama-cpp/test` with no vault handle → 200,
   `verified: true`, `modelNames` = the stub's ids; `ollama-cloud` and `ollama`
   still answer 500 with no handle (Constraint 6).
5. `testModel` for a keyless kind does not send another provider's global
   `rcDefaultModel` (design C7).
6. `providerAuthStatus LlamaCppProvider` and `providerAuthStatusByName` for a
   llama.cpp instance: locked vault → `"keyless"`, backend fault → `"none"`,
   key present → `"api-key"` — never `"vault-locked"` (design X1/Z1).
7. `PUT /api/providers/llama-cpp {base_url: ""}` returns it to the default.
8. `/provider test llama-cpp` runs with the vault shut; `/provider test
   ollama-cloud` still prints the vault message (design C6).
9. **`/provider add llama-cpp` prompts for the address (blank keeps
   `http://localhost:9931`) and then an optional API key (blank stores
   nothing)** — design §8: `addCmd`'s `providerLabel kp == "ollama"` branch
   (`Provider.hs:176`) becomes a keyless-kind branch (`addKeylessProvider`),
   shared with `addOllama`. Today every non-Ollama kind falls through to the
   bare secret prompt (`:179`) and never asks for an address.
   **Three parts (plan-gate round 8 — nothing here was stated before):**
   - `addCmd` (`Provider.hs:175`) runs inside `withVaultHandle`, which prints
     "vault not configured — run /vault setup" and **never calls the body**
     (`:144-147`) when the handle is `Nothing`. The gate moves to
     `needsVaultHandle` — exactly as `/provider test` (DoD 8) and `/provider
     list` (DoD 11) do — so a keyless install can add llama.cpp at all
     (Constraint 1: "saving with the vault closed succeeds").
   - therefore **`addOllama`/`addKeylessProvider` takes `Maybe VaultHandle`**
     (`Provider.hs:192`): the key is `vhPut`-ed only when a handle exists
     *and* a key was typed; the address/config write always happens.
   - **Constraint 6 pin:** `/provider add ollama` with the vault shut must
     still print the vault message (Ollama is not exempt — `needsVaultHandle
     OllamaProvider` is `True`). Test 68 asserts it.
   - **A plan decision the design leaves open** (recorded here, not invented
     silently): with no vault handle and a **non-blank** key typed, there is
     nowhere to put it — the plan says print the existing vault sentence
     ("vault not configured — run /vault setup"), store nothing, and do **not**
     write the config section, so the operator is not left with a saved
     provider whose key was dropped.
   Tests: **67** — `/provider add llama-cpp` with **no vault handle**: the
   address is prompted, a blank key stores nothing, config is written
   (`base_url`, no `default_model`), no vault message. **68** — `/provider add
   ollama` with no handle still prints "vault not configured", and `/provider
   add anthropic` likewise.
10. **`/provider list` reports llama.cpp as `auth: none (local)` when no key is
    stored, with its health** — `authLabel` (`Provider.hs:257-268`) and
    `providerReadinessSegment` (`:279-281`) both keyed on `providerLabel kp ==
    "ollama"` today; the latter becomes `not (probedKind kp)` so the readiness
    segment is printed.
11. **`/provider list` runs with the vault shut** — `listCmd` (`Provider.hs:239`)
    runs inside `withVaultHandle`, which prints "vault not configured" and skips
    the body. **`needsVaultHandle` cannot gate it** (that predicate takes one
    provider NAME; `listCmd` lists every kind and has no name — plan-gate round
    9). The shape: read the handle as `Maybe` (`readIORef (vrHandleRef (prVault
    pr))`), pass `mh` to `configuredProviders mh cfg` (with `Nothing` only the
    keyless kinds survive) and thread `Maybe VaultHandle` through `reportOne`
    /`authLabel` (`vhGet` only when `Just`; a keyless row then prints `auth:
    none (local)` with no vault). Otherwise the baseline's own keyless-install
    scenario lists nothing.
    **Out of scope but noted:** `removeCmd` (`Provider.hs:342`) has the same
    `withVaultHandle` shape; Done-when 11 does not name it, so it stays as is.
12. **A llama.cpp provider can be made the default and appears wherever a
    provider is chosen (Done-when 6).** Each assertion has an owning file:
    - `PUT /api/providers/default {provider: "llama-cpp"}` is accepted — the
      route validates with `parseProvider`/`customProviderNames`
      (`API.hs:6350-6360`), so the new kind joins automatically — asserted in
      `test/Seal/Gateway/ApiProvidersSpec.hs`;
    - `isProviderName "llama-cpp"` is `True` (what the agent form and cron
      read) — asserted in `test/Seal/Providers/RegistrySpec.hs` (WU2's file);
    - a cron job with `provider = "llama-cpp"` passes `validateProvider`
      (`Cron/Operations.hs:311-316`) — asserted in
      `test/Seal/Cron/OperationsSpec.hs`;
    - `POST /api/sessions/new` with no provider starts on the llama.cpp
      default (`defaultSessionSelection`, `Session/Store.hs:337`) — asserted in
      `test/Seal/Session/StoreSpec.hs`. **With llama.cpp the default and no
      model configured, the selection is `("llama-cpp", "")`** — the empty
      model is not silently replaced by another provider's (design §2,
      Decision 4); the same test asserts it.
13. `PUT /api/providers/llama-cpp {base_url: ""}` returns it to the default
    (Done-when 8's second clause; the design §5 table states it, no DoD had it).
    The path is `handleProviderUpdate` (`API.hs:5908`), which clears the
    address when `isJust (parseProvider name)` — true for the built-in
    `llama-cpp`; the wording is PUT because that is the route (round 9).
14. **`/provider default llama-cpp` and `/model use llama-cpp <name>` work
    (Done-when 11's last two clauses).** `defaultCmd` (`Provider.hs:222`) already
    validates with `parseProvider` — no code change, but a test runs
    `/provider default llama-cpp` and asserts the confirmation names the
    resolved model; `/model use` (`Command/Model.hs:262`) likewise gets a test
    against a stub llama.cpp provider listing its models (the design says "needs
    no change" — this pins it). `src/Seal/Command/Model.hs` and
    `test/Seal/Command/ModelSpec.hs` are in this unit's Files list for it.
15. `GET /api/providers/all` reports **two** rows (Done-when 4 names this
    endpoint verbatim): the built-in `llama-cpp` with `type: "llama-cpp"` and
    `authStatus: "keyless"`; and a created llama.cpp *instance* with
    `type: "llama-cpp"` and **its address as typed** (the second clause of
    Done-when 4, untested until round 6; `handleProvidersAll` is kind-driven so
    no new code is expected — the test pins it).
16. **The 400 "unknown provider" hint names llama.cpp** (`Setup.hs:711`, the
    `known providers: …` sentence) — the design §5 row and the requirements'
    Notes both name it; a test asserts the 400 body contains `llama-cpp` for an
    unknown name (and that it is still a 400).
17. `make check` clean.

**Tests**: design §11 items 22–27, 38–40, 49–51, 53, 55, 56; plus three this
plan adds (the design's §11 predates the terminal DoDs above — the design's §8
requires the behaviour, only its test list omitted it):
**57** (`/provider add llama-cpp` asks for the address then an optional key —
the prompt sequence captured), **58** (`/provider list` for llama.cpp prints
`auth: none (local)` and its health segment), **59** (`/provider list` with no
vault handle prints the llama.cpp line, not the vault message), **67**
(`/provider add llama-cpp` with no vault handle: address prompted, blank key
stores nothing, config written, no vault message), **68** (`/provider add
ollama` / `anthropic` with no handle still print "vault not configured" —
Constraint 6's pin for the `addCmd` gate move), **70** (`resolveCreateTarget`
accepts `type: "llama-cpp"` with the empty default; `seedCfg` writes
`provider_type = "llama-cpp"`, not "ollama") and **71** (a custom llama.cpp
instance created with **no vault handle** and no key → 201; the same POST with
a non-empty key and no handle → 500).

**Notes**: `needsVaultHandle` / `needsVaultHandleKind` are created in WU2
(`Registry.hs`) and only **used** here — WU3 does not edit `Registry.hs`
(feasibility round 2). They are wildcard-free with only `LlamaCppProvider =
False`. `handleProviderTest`'s head becomes
`if needsVaultHandle cfg rawName && isNothing mhandle then 500 else …` so
`sdResolveProvider` runs with `Nothing` (§5 Y4). `handleProviderCreate`'s
`isOllamaInstance` widens to "is a kind whose model must be supplied"
(`ollama`, `llama-cpp`).

### WU4 — Readiness: `RdLoading`, `RdReadyUnknown`, the llama.cpp probe

**Depends on:** WU2 (`probedKind`, `defaultUrlFor` in `Registry.hs`).
**Files**: `src/Seal/Providers/OllamaReadiness.hs`,
`src/Seal/Providers/OllamaReadinessProbe.hs`, `src/Seal/Gateway/API.hs`,
`src/Seal/Gateway/Setup.hs`, `src/Seal/Setup/State.hs`,
`src/Seal/Command/Provider.hs`, `test/Seal/Providers/OllamaReadinessSpec.hs`,
`test/Seal/Providers/OllamaReadinessProbeSpec.hs`,
`test/Seal/Gateway/ApiProvidersReadinessSpec.hs`,
`test/Seal/Gateway/ApiProvidersSpec.hs`, `test/Seal/Setup/StateSpec.hs`.
**Not `Registry.hs`** — `probedKind` / `defaultUrlFor` come from WU2.

**DoD** (per Amendment A1, recorded 2026-12-22):
1. `RdLoading` and `RdReadyUnknown` constructors exist; `readinessWire` gives
   `"loading"` / `"ready-unknown"`; `readinessText` gives `"Loading Model"` /
   `"Ready"`. `RdReady !Int` keeps its invariant.
2. `classifyLlamaCppReadiness`: 503 Loading → `RdLoading`; 200 + models →
   `RdReady n`; 200 + `[]` → `RdNoModels`; 200 + 401 models → `RdReadyUnknown`;
   refused + loopback → `RdNotRunning`; refused + other host → `RdUnknown`
   (per recorded A1); never `RdNotInstalled`, never `RdNoFittingModel`.
3. `probeTargetForPath` applies the same scheme/userinfo/SSRF floor, same
   `redirectCount = 0`, same 2 s timeout, same 256 KiB cap.
4. `probeWithModels` takes the name and dispatches on `resolvedKind`:
   `OllamaProvider` → `/api/tags` (unchanged), `LlamaCppProvider` → `/health`
   then `/v1/models`; `refreshOne`/`probeOnce`/`refreshAll` callers updated
   (design A3; the three spec callers `:74,88,501` in the Files list).
5. `instanceUrl` (`OllamaReadinessProbe.hs:189-194`) keeps **today's exact
   shape** and widens only the kind test: the **built-in** of a probed kind
   gets its `defaultUrlFor` (built-in `ollama` → `defaultOllamaBaseUrl`,
   built-in `llama-cpp` → `defaultLlamaCppBaseUrl`); a **custom instance**
   gets its configured `base_url`, else `Nothing` (→ `RdPending`,
   `readWithRefresh` `:207-208` — `OllamaReadinessProbeSpec` test 13c asserts
   exactly this for a custom Ollama instance with no address, and Constraint 6
   forbids changing it). **Do not** apply the design's formula
   `maybe Nothing defaultUrlFor (resolvedKind cfg name)` to a custom instance:
   it would send an address-less Ollama instance to `defaultOllamaBaseUrl`,
   flipping 13c (plan-gate round 9, Constraint-6 correction).
   A llama.cpp instance created through `POST /api/providers` always has a
   `base_url` (`resolveCreateTarget` requires it), so test 52a's "never
   pending" holds by construction; assert it on the created instance.
   `readinessSectionNames` widens via `probedKind` (design A4); `GET
   /api/providers` emits a llama.cpp instance's readiness
   **never `pending`**, and the built-in row's readiness is fetched **per
   provider name** (design A7: `:1026`, `:5542`, `:1024`, `:5587`, `:5660`);
   `:5674` is **not** a `probedKind` gate (design Z1).
6. `readinessKeys` (`Setup.hs:347-355`) guards `RdReady n | n > 0`; a
   `RdReadyUnknown` card emits no `readiness_models` key (design A2). **And
   the `Nothing` arm (`:348` → `[]`) stays — a card with no readiness at all
   emits neither key** (untested until round 9).
7. A llama.cpp probe never sends an `authorization` header (no `VaultHandle` in
   the probe's interface).
8. `withReadinessNote` / `notReady` fire for a probed kind (State.hs). **The
   wizard carries one readiness value today — Ollama's — so it must become
   per-name** (feasibility rounds 2 and 3): `providerCards` and `classifyProvider`
   are **pure** (`State.hs:360,419`), so they cannot call an IO action. The shape
   is: today `siOllamaReadiness :: OllamaReadiness` is a **value**
   (`State.hs:156`, stub `:208`), filled from `seOllamaReadiness env "ollama"`
   at the single call site `Setup.hs:211` (`seOllamaReadiness :: Text -> IO
   OllamaReadiness` already exists, `Setup.hs:159`) and bound into the inputs at
   `:247`. The change: **`Setup.hs:211`'s one `"ollama"` call becomes a
   per-probed-name loop**, `siOllamaReadiness` changes type to the resolved
   `Map Text OllamaReadiness` (not a `Text -> IO` field), and
   **`deriveSetupState` (already `IO`, `State.hs:213-214`) hands that map to
   `providerCards` / `classifyProvider`, which look up by name — `Just r` for a
   `probedKind` name, `Nothing` otherwise, so the llama.cpp card shows **its
   own** badge and never Ollama's. `StateSpec:211,228,236,574` and the shared
   stub update with it.
9. `make check` clean.

**Tests**: design §11 items 9–14, 52a, 52b, 28; plus **72** (`readinessKeys`
for a card with no readiness emits neither key — the `Nothing` arm) and **73**
(`instanceUrl`: the built-in `llama-cpp` gets `defaultLlamaCppBaseUrl`; a
custom Ollama instance with no address is STILL `Nothing` — the 13c guard —
and a custom llama.cpp instance with no address likewise `Nothing`).

**Notes**: the readiness probe is keyless by construction; the classifier reads
`/health` before `/v1/models` so Loading is distinguishable from No models.

### WU5 — The frontend: the kind, the badges, the forms

**Depends on:** WU4 (the wire values `loading` / `ready-unknown` must exist server-side).
**Files** (`frontend/src/`): `core/api/setup.ts`, `core/api/providers.ts`,
`core/settings/providers.ts`, `core/setup/flow.ts`,
`core/sessions/modelBox.ts`, `core/sessions/choices.ts`,
`core/settings/agents.ts`, `core/setup/report.ts`,
`ui/settings/NewProviderEditor.tsx`, `ui/settings/ProviderEditor.tsx`,
`ui/setup/ProviderStep.tsx`, `ui/setup/ConnectResult.tsx`,
`ui/setup/providers.ts`; plus the matching `*.test.ts`/`*.test.tsx` files.

**DoD**:
0. `NewProvider.type` widens (`core/api/providers.ts:8`: `'openai-compatible' |
   'ollama'` → plus `'llama-cpp'`); `Provider.type` is already `string`
   (`:64`), so no change there — a correction from the feasibility reviewer.
1. `NAMES['llama-cpp'] = 'llama.cpp'`; `offerable` includes
   `'llama-cpp-instance'` beside `'ollama-instance'`; `RESERVED` picks up
   `llama-cpp`. **And the Add-form's Provider `<option>` reads
   "llama.cpp (another machine)"** (Done-when 1, plan-gate round 10):
   `NewProviderEditor.tsx:66` is a ternary that currently falls through to
   `providerLabel({ name: k })`, which for `k = 'llama-cpp-instance'` renders
   the raw form value — the thing `NewProviderEditor.test.tsx:45` pins as never
   shown. It gains a `LLAMA_CPP_INSTANCE → 'llama.cpp (another machine)'` arm
   (design §7 names that exact string) and a test mirroring 45.
2. `newProviderBody({type:'llama-cpp-instance', …})` → `{name, type:'llama-cpp',
   base_url, default_model}` and **no** `api_key` when the key box is empty;
   `newProviderProblem` accepts it with no key.
3. `isCustom` includes a llama.cpp instance; `isSetUp` is `True` for it (and for
   the built-in) whatever `auth` says — **read the design's §4.4 table first: a
   locked vault gives `authStatus: "keyless"`, not `"none"`** (`Right Nothing` →
   `"keyless"`; only a vault *backend fault* is `"none"`), so this DoD is about
   the backend-fault row, not about a keyed provider whose vault is shut. A keyed
   llama.cpp with a locked vault already reads `"keyless"` from WU3 DoD 6's table
   and is already set up; there is nothing to surface as "needs its vault" because
   a llama.cpp server works keyless by Decision 5 (scope round 5 — rebutted).
   **For a keyless-by-kind row only**, `providerPill` shows the readiness badge
   before the `vault-locked` branch (design §7, test 50 — `type: 'llama-cpp'`).
   The reorder is **scoped**: every other provider keeps today's "Vault locked"
   first (`providers.ts:46`), or Constraint 6 would change what a vault-locked
   Ollama/Anthropic/OpenRouter row shows.
4. `providerMeta` switches on `p.type`: llama.cpp rows get their own sentences,
   never Ollama's; an empty `defaultModel` reads "No model chosen yet".
5. `loading` / `ready-unknown` / `unknown` render in all four readiness
   enumerations (`core/api/setup.ts`, `core/api/providers.ts` decoder,
   `core/settings/providers.ts`, `core/sessions/modelBox.ts`,
   `core/settings/agents.ts`, `ui/setup/providers.ts`).
6. `hasAddress` is `True` for `llama-cpp`; clearing it sends `base_url: ''`;
   `changeProblem` refuses an empty address for a llama.cpp instance.
7. `NewProviderEditor`: `custom`/`keyless`/`onChange`/`COPY` wired (design G3) —
   `:45 custom` and `:19 COPY` gain the llama.cpp-instance entry; **`keyless`
   (`:46`) and the `onChange` key-clear (`:64`) stay OLLAMA-only** (design
   :830/:833 — a llama.cpp server may have a key, so its key field stays);
   the option label at `:66` is DoD 1's; Name/Address fields present, key
   field present for llama.cpp, `:9931` placeholder. **And the Default model
   field is present and required** for `llama-cpp-instance` (Done-when 1
   enumerates four fields, not three):
   `newProviderProblem`'s `!name || !address || !model` rule
   (`core/settings/providers.ts:129`) covers the new type, and a test asserts
   the form refuses an empty model and sends `default_model` when filled.
8. **`needsKey` becomes a shared keyless predicate (Done-when 10: "connects with
   no API key").** `core/setup/flow.ts:161` is
   `!card.configured && card.id !== 'ollama'` and `ConnectResult.tsx:89` is
   `const keyless = card.id === 'ollama'` — two inline literals, and **no shared
   constant exists today** (`grep -rn KEYLESS frontend/src` → nothing).
   Add **one new exported constant** in `core/setup/flow.ts` (e.g.
   `KEYLESS = ['ollama', 'llama-cpp']` + an `isKeyless(card)` helper) and
   import it into `ConnectResult.tsx` (design §6, test 32). A llama.cpp card
   asks for no key and the wizard's primary is enabled with the key field empty.
8b. **`providerBlocked` gains `loading`, and NOT `ready-unknown` or `unknown`**
   (plan-gate round 11 — this was unspecified). `flow.ts:156-158` is a closed
   list (`not-installed` | `not-running` | `no-models`); design §6 says `loading`
   joins it ("a loading server cannot answer yet") and that `unknown` never
   blocks ("Unknown or not-yet-checked never block"). `ready-unknown` is a
   *ready* server whose model count the keyless probe could not read (401 on
   `/v1/models`), so it must not block either — the server works and the model
   can be picked in Settings. Test: `providerBlocked` true for `loading`, false
   for `ready-unknown` and `unknown` (extends design test 32).
9. `ProviderEditor`: the `builtIn` predicate at all seven sites (`:52,:55,:61,
   :94,:124,:134,:136`), the `ollamaInstance` predicate at its four sites
   (`:53,:106,:109,:148`, including the `:106` address placeholder), per-kind
   reset dialog copy, `llamaCppInstance` in the "and its settings" clause
   (design F1/Z6).
10. `ProviderStep`: per-state llama.cpp footer hint, `DownNotice` title and body
   for `loading`/`not-running`/`no-models`, `OPTIONAL_ADDRESS['llama-cpp']`,
   `RESERVED`; no rendered text contains "Ollama" for a llama.cpp card in any of
   those three states; `unknown` is not blocked. **And the llama.cpp address
   field is PRE-FILLED to `http://localhost:9931`** — the frozen baseline's
   wording (requirements Behaviour, "The first-run wizard": "with its address
   field, **pre-filled** to `http://localhost:9931`"), not merely a placeholder.
   `address` state seeds with `OPTIONAL_ADDRESS['llama-cpp']` when
   `card.id === 'llama-cpp'` (`ProviderStep.tsx:54` `useState('')` → an
   initialiser keyed on the card id; the page remounts per provider, `:19-22`),
   so `onConnect` sends that address unless the operator types another. Test:
   the wizard's llama.cpp card renders an input whose `value` is
   `http://localhost:9931`, and saving sends it as `base_url`. (The placeholder
   stays too — it is the same string.) **Note the design does not say this**:
   its §6 row only adds `OPTIONAL_ADDRESS['llama-cpp']`: the pre-fill is the
   *frozen baseline's* wording, so the baseline wins (plan-gate round 7).
11. `ConnectResult`: the shared `KEYLESS` list (design P3).
12. **The wizard's model picker lists the server's models** (Done-when 10's
    third clause): after a successful test, `onChooseModel` offers the names the
    server listed (the `listedModels` / `state.modelNames` path,
    `ConnectResult.tsx` `ChooseModel`), and choosing one sets `default_model`.
    A test asserts the picker renders the stub's ids and that choosing one sends
    `PUT`/`POST` with that `default_model`.
13. **A llama.cpp provider appears wherever a provider is chosen** (Done-when
    6): the new-session model box (`modelBox.ts` `usableProviders`,
    `choices.ts` `modelOptions`) lists it, and the agent form's
    `providerChoiceLabel` (`core/settings/agents.ts:108-112`) renders
    "llama.cpp · running · N models" for `ready` and its `READINESS` note
    otherwise (never an Ollama word).
14. **`core/setup/report.ts:48` `PROVIDERS` gains `'llama-cpp'`** — the list is
    read at `:67` (the failure-report request line) and `:74` (the provider
    sentence), so without it a llama.cpp setup failure renders `custom`. A test
    asserts the sentence for a `llama-cpp` failure names llama.cpp, not
    `custom`.
15. `make check` clean (includes frontend tests + lint).

**Tests**: design §11 items 29–46, 43, 44, 45, 46; plus **60** (wizard model
picker lists the server's ids and choosing one sets the default model),
**61** (`providerChoiceLabel` for a llama.cpp row with `ready` / `loading` /
`ready-unknown`; and `usableProviders` includes it), **65** (the setup failure
report names llama.cpp for a `llama-cpp` failure — `report.ts`), **66**
(the wizard's llama.cpp address field renders `http://localhost:9931` as its
value and saves it as `base_url` — the frozen baseline's "pre-filled") and
**74** (the Add-form's Provider `<option>` for `llama-cpp-instance` reads
"llama.cpp (another machine)", never the raw form value —
`NewProviderEditor.test.tsx`, mirroring its test 23a) and **75**
(`providerBlocked`: true for `loading`, false for `ready-unknown` and
`unknown` — `flow.ts:156`; extends design test 32).

**Notes**: the wizard keys on `card.id` (`ProviderCard` has no `type`); the
Settings page keys on `p.type`. Both stated so they cannot drift.

### WU6 — Docs, e2e fake, and the human run

**Files**: `README.md`, `frontend/e2e/fake-llamacpp.ts` (new),
`frontend/e2e/04-settings.spec.ts` (or the existing settings spec).

**Not** `docs/superpowers/requirements/2026-12-22-llama-cpp-provider-requirements-amendments.md`
— A1 is already recorded there; this unit does not edit a frozen baseline file.

**DoD**:
1. README's provider sentence names llama.cpp (and its keyless default).
2. `fake-llamacpp.ts` serves `/health`, `/v1/models`, and SSE
   `/v1/chat/completions` (mirroring `fake-ollama.ts`); one e2e spec creates a
   llama.cpp instance and sees its badge.
3. **The human run, recorded in the PR's "How this was verified"** — against the
   live router server on `127.0.0.1:9931`:
   - `make serve`, Settings → Providers shows **llama.cpp** with a Running badge;
   - a real session streams a reply; a thinking model's reasoning shows as
     reasoning; one tool call executes;
   - a dead address shows Not running (loopback) / Status unknown (remote) — as amendment A1 records;
   - an invalid `--alias` model surfaces the server's 400 in the transcript.
4. `make check` clean.

**Tests**: the e2e spec; the human run is not a test and cannot be faked.

---

## Risks and how the plan handles them

| Risk | Mitigation |
|---|---|
| A readiness gate missed, or the llama.cpp row showing Ollama's badge | WU4 DoD 5 names the five `API.hs` sites + the probe sites; tests 22, 52a assert on the wire |
| A keyless path changing a keyed provider | WU1 DoD 9 pins `orAllowKeyless == False` for `mkOpenRouter`/`mkOpenAICompatible`; the whole `OpenRouterSpec` stays green |
| The vault gate predicate wrong (pure over kind) | `needsVaultHandle` routes through `resolvedKind`; test 54 enumerates all seven kinds + an unresolvable name |
| A stored key orphaned or dropped | WU3 DoD 3 (DELETE still removes a present key); WU1 DoD 3 (`withOptionalKey`) |
| Empty `default_model` written to config | WU2 DoD 7; two RED tests |
| The Add form or editor un-wired | WU5 DoD 7–9; tests 43–46 |
| The terminal `/provider add` / `/provider list` left Ollama-only | WU3 DoD 9–11; tests 57–59 (Done-when 11) |
| Amendment A1 declined late | WU4 is gated on the answer; either branch is one classifier row + one test |
| Merge hotspots (`seal-harness.cabal`, `test/Main.hs`) | one line per new module/spec; rebase before each touch |

---

## Why this shape (answers to the plan-review scope findings)

The scope reviewer called three things creep. Two are rebutted from the frozen
baseline; one was cut.

1. **`supportsImages` keyless support — CUT, it was a no-op.** With no key
   `OpenRouter.supportsImages` already returns `True` (`OpenRouter.hs:560-565`),
   so no code is added; WU1 DoD 5 is now "no regression" only.
2. **The vault-handle gate on `/test`, `DELETE` and `/provider list` — IN
   SCOPE, not creep.** The baseline's Out-of-scope item is about `/provider
   list` *not listing custom instances*; it says nothing about the vault gate.
   Done-when 11 requires `/provider list` to report llama.cpp as `auth: none
   (local)`, Done-when 5 requires `/test` to read the server's model list, and
   Done-when 9 requires `DELETE` on the built-in to reset — and Constraint 1 is
   "a keyless install has no vault". A route that 500s / prints "vault not
   configured" before reaching the body cannot satisfy any of them. The
   predicate exempts **only `LlamaCppProvider`** (`needsVaultHandleKind` is
   `True` for every other kind, WU2 DoD 8, test 54), so Constraint 6 ("nothing
   changes for any provider that exists today") holds — every existing
   provider's 500 is pinned by test 40/55.
3. **Over-generalisation — IN SCOPE, required by a Decision.** `RdLoading` is
   Decision 3 ("the badge has its own Loading model state"); `RdReadyUnknown`
   is the consequence of the probe being keyless by construction with a server
   that answers 401 on `/v1/models` (design §4.1) **and the recorded amendment
   names it explicitly** (`2026-12-22-llama-cpp-provider-requirements-amendments.md`,
   "What did not change": *"No new readiness state is added by this amendment:
   `RdLoading` (Decision 3) and `RdReadyUnknown` (the probe is keyless, a server
   started with `--api-key` answers 401 on `/v1/models`) stand as the design
   states."*) — so a reviewer asking to collapse it into `RdUnknown` is
   re-opening a frozen baseline item; the per-name wizard readiness
   is Constraint 3 ("each provider's health is its own") reaching `GET
   /api/setup`; the four registry predicates are the smallest total form of the
   gates the compiler forces. The "simpler path" the reviewer suggests — reuse
   Ollama's `/api/tags` probe shape and its classifier — cannot work: llama.cpp
   does not serve `/api/tags`, and its Loading state (503) is a state Ollama's
   classifier cannot produce.
4. **Amendment A1** — recorded (auto-approved under the operator's standing
   "defaults" instruction; see the amendments file and the PR). With that on
   disk, WU4's conditional row is no longer an open question and WU6 DoD 3
   agrees with it.

---

## Rollback and backward compatibility

- **No config migration**: an existing `config.toml` loads and behaves exactly
  as it does today (Constraint 7, WU2 DoD 8). There is no `[providers.llama-cpp]`
  section anywhere until the operator adds one.
- **No existing provider changes behaviour**: `orAllowKeyless` defaults `False`
  (WU1 DoD 9); `needsVaultHandle` exempts only llama.cpp (WU3 DoD 4);
  `providerPill`/`isSetUp` changes are gated on a keyless-by-kind row (WU5
  DoD 3); the Ollama arms are untouched (Constraint 6).
- **Revert**: every unit is a single commit on `feat/llama-cpp-provider`; the
  work is additive (one new module, one new constructor, one new field). To
  revert the whole feature, revert the branch's commits — no data migration, no
  on-disk state written by the feature beyond the operator's own created
  `[providers.*]` sections, which a reverted build ignores as before.

---

## What is deliberately not in this plan

Design §10: the `OllamaReadiness` rename (36 files, 206 occurrences — a
follow-up issue); non-streaming `reasoning_content` (Constraint 6); sending an
instance's key on the readiness probe (`RdReadyUnknown` is the stated
consequence); context-window lookup for llama.cpp models; router-mode
loaded/unloaded management; the three pre-existing issues (ProviderIcon SSRF
floor, `bearerHeaders` attribution leak, `testModel` global fallback).
