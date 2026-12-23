# llama.cpp provider — Requirements

**Status**: approved (2026-12-22, operator: "defaults") — frozen. Changing a
requirement from here is a scope change request, not a review fix.
**Amendment A1** (auto-approved 2026-12-22): Done-when 3's "Not running" applies
to a loopback address; a remote address that refuses shows Status unknown — see
`2026-12-22-llama-cpp-provider-requirements-amendments.md`.
**Branch**: `feat/llama-cpp-provider`
**Scope**: llama.cpp's `llama-server` becomes a first-class provider — one on this
machine, and any number on other machines, with no API key needed.

> **What this document is.** The operator's review surface: complete
> user-facing behaviour, nothing else. ~2 minutes to review.

## Decisions taken

Operator accepted all five defaults on 2026-12-22. They are requirements now,
not preferences; changing one is a scope change request.

1. **Built-in *and* instance.** There is a built-in `llama-cpp` provider — like
   `ollama`, with its own `[providers.llama-cpp]` section, `/provider add
   llama-cpp`, and a `/provider list` line — **and** a "llama.cpp (another
   machine)" option in the New provider form for further servers.
2. **Default port 9931.** The built-in's address, when none is configured, is
   `http://localhost:9931` — the server's default since Oct 2026. 8080 is only
   the old default and is where the Seal web UI listens. The address stays
   editable.
3. **A "Loading model" health state.** The badge has its own *Loading model*
   state for a server answering `503 {"message":"Loading model"}`; it is not
   "Not running". llama.cpp never reports "Not installed" or "No model fits".
4. **No hardcoded default model.** Unlike Ollama's `llama3.2`, there is no
   default llama.cpp model name: the id is the model file path unless `--alias`
   was given. The model is typed, or picked from the list the server returns.
5. **An optional API key on both.** `--api-key` is a real `llama-server` flag,
   so the built-in and any instance may have one; empty means none, and the
   vault is never touched.

## Behaviour

### Kinds

A new built-in provider **`llama-cpp`**, displayed as **llama.cpp**, sitting
beside Ollama: needs no API key, has an editable address, and shows a health
badge.

A second llama.cpp is added as an **instance**: the Provider dropdown in
**Settings → Providers → New provider** gains **llama.cpp (another machine)**.

### Adding one

**New provider → llama.cpp (another machine)** asks for:

| Field | Required | Notes |
|---|---|---|
| **Name** | yes | Lowercase letters, digits and dashes. Cannot be changed later. |
| **Address** | yes | `http://host:9931` — the address the server was started on. |
| **API key** | no | Only if the server was started with `--api-key`. |
| **Default model** | yes | The name the server reports, or the `--alias` it was given. |

The built-in **llama.cpp** row is always there; its address (blank means
`http://localhost:9931`) and default model are edited in its editor. It cannot
be removed — removing it resets it to its defaults, as Ollama's does.

### The instance in the Providers list

It appears under its own name with its own health badge, the same way an
Ollama instance does. Name and kind are not editable: to change either, remove
it and add another. Removing it deletes it.

### Using it

A llama.cpp provider — built-in or instance — is a provider like any other: it
can be made **Default**, and it appears wherever a provider is chosen (the
new-session composer, agent definitions, cron jobs).

- **No API key is needed.** A server started with no key is used as-is with the
  vault closed. A key typed in the form is stored in the vault and sent as
  `Authorization: Bearer`; an empty one is not an error.
- **The model list is the server's own** (`GET /v1/models`), read live: the
  `--alias` names, or the model file path where no alias was given. The model
  field still accepts a name typed by hand.
- **Replies stream** as they are generated.
- **Tool calls work**, and a thinking model's reasoning is shown as reasoning,
  not as reply text.
- **A request for a model the server does not have** fails with the server's
  own words ("model 'x' not found"), not a silent wrong model.

### Health

The badge answers whether this address is a llama.cpp server with a model:
**Running**, **Loading model**, **Not running**, **No models**, **Status
unknown** — the badge belongs to that one instance.

- **Loading model** is the server saying it is still loading the model (it
  answers `503 {"message":"Loading model"}`). It is not "Not running".
- There is **no "Not installed"** — llama.cpp's server is wherever the operator
  put it, and the address is what matters.
- There is **no "No model fits"** — the server already decided what it loaded.

### The config file

```toml
[providers.llama-cpp]
  base_url      = "http://gpu-box:9931"
  default_model = "qwen3-8b"

[providers.arrakis-llama]
  provider_type = "llama-cpp"
  base_url      = "http://arrakis.local:9931"
  default_model = "qwen3-8b"
```

An install with exactly one llama.cpp server needs no `provider_type`. An
existing `config.toml` keeps working and means what it means today.

### The terminal

`/provider add llama-cpp` asks for the server's address (blank keeps
`http://localhost:9931`) and then for an optional API key (blank stores
nothing). `/provider list` reports it as `auth: none (local)` when no key is
stored, with its health, as it reports Ollama. `/model use llama-cpp <name>`
and `/provider default llama-cpp` work as they do for Ollama.

### The first-run wizard

The **Choose a provider** step offers **llama.cpp** with its address field,
pre-filled to `http://localhost:9931`, and asks for **no API key**. After a
successful test, the models the server listed can be picked as the default
model.

## What the user sees

The Provider dropdown, after this change:

```
Provider
  Anthropic
  Ollama Cloud
  OpenRouter
  OpenAI
  llama.cpp (another machine)
  Ollama (another machine)
  OpenAI-compatible (your own server)
```

The list, with a local server and one on another machine:

```
Providers                                            [+ New provider]
  ollama                      qwen4                       Default  Running
  llama-cpp                   qwen3-8b                             Running
  arrakis-llama               qwen3-8b                             Loading model
  anthropic                   claude-opus-4-8                      Key saved
```

Adding one:

```
New provider                                       Nothing is created until you press Create provider
  Provider        [ llama.cpp (another machine)  v ]

  Name            [ arrakis-llama             ]
                  Lowercase letters, digits and dashes. It can't be changed later.

  Address         [ http://arrakis.local:9931 ]
                  The server's own address — as llama-server was started, without /v1.

  API key         [                          ]
                  Stored in the vault. Leave it empty if your server needs none.

  Default model   [ qwen3-8b                 ]
                  Type the name the server reports, or the --alias it was given.

  [ Create provider ]  [ Cancel ]
```

## Constraints

1. **No API key is required.** A llama.cpp provider with no key stored is
   usable, and nothing is stored in the vault for it; saving with the vault
   closed succeeds. A key, when typed, is stored and sent as a bearer token.
2. **An address and a key belong to one instance.** One llama.cpp server's key
   and address are never sent to another provider, and no other provider's key
   reaches llama.cpp.
3. **Each provider's health is its own.** A llama.cpp badge is never shown on
   another provider's row, and the local Ollama's badge is unaffected by any
   llama.cpp one.
4. **The kind and the name of an instance never change after it is created.**
5. **The built-in `llama-cpp` cannot be removed**, only reset — as Ollama's.
6. **Nothing changes for any provider that exists today** — including the
   generic OpenAI-compatible kind, which stays key-requiring, and Ollama.
7. **No config migration.** An existing `config.toml` loads and behaves exactly
   as it does today.

## Out of scope

- Starting, stopping, installing or configuring `llama-server`, and downloading
  models. Seal talks to a server that is already there.
- Managing the router's loaded/unloaded models (loading, unloading, presets).
- Embedding and reranking endpoints; the Anthropic-compatible `/v1/messages`
  route; the `/v1/responses` API.
- Context-window sizes for llama.cpp models (the static table reports 0 for
  unknown ids — a pre-existing gap, shared with Ollama).
- Judging whether a model fits this machine's memory ("No model fits").
- `/provider list` in the terminal listing custom instances — a pre-existing gap
  for every custom instance, not this change's to close.
- The config-normalizer bug that drops a `[providers.<name>]` section written
  after another top-level table (a separate issue).

## Done when

1. **Settings → Providers** lists **llama.cpp** with an editable address, and
   **New provider** offers **llama.cpp (another machine)** asking for a name, an
   address, an optional key and a default model.
2. Creating an instance with no key succeeds with the vault closed, and it
   appears in the Providers list under its name.
3. The built-in and an instance show their **own** badges: a server that is up
   shows Running while a second address that is not shows Not running; one
   still loading shows Loading model.
4. `GET /api/providers/all` reports the built-in with `type: "llama-cpp"` and
   the instance with `type: "llama-cpp"` and the address as typed; its
   `authStatus` is `keyless` with no key.
5. `POST /api/providers/llama-cpp/test` reads the server's own model list
   (`/v1/models`) and reports the model names it got.
6. Either can be made the **default** provider and appears in the new-session
   provider picker, agent definitions and cron jobs.
7. A real session on a llama.cpp provider streams a reply from a real
   `llama-server`, and a tool call comes back as a tool call.
8. `POST /api/providers/llama-cpp` with a `base_url` pointing at another
   machine saves it; sending `base_url: ""` returns it to
   `http://localhost:9931`.
9. Removing the instance deletes its section; `DELETE` on the built-in
   `llama-cpp` resets it and it stays in the list.
10. The first-run wizard offers **llama.cpp**, connects with no API key, and
    its model picker lists the server's models.
11. `/provider add llama-cpp`, `/provider list`, `/provider default llama-cpp`
    and `/model use llama-cpp <name>` work in the terminal.
12. A `config.toml` with either section above loads with the provider present,
    and an existing config (no `llama-cpp` anywhere) loads unchanged.
13. `make check` is clean.

## Notes for the design phase

Not requirements — facts established while writing this, so the design does not
rediscover them.

- **llama.cpp speaks the OpenAI-compatible protocol, not a private one.**
  Verified against a live router-mode `llama-server` on this machine
  (`127.0.0.1:9931`, build b12970):
  - `GET /v1/models` → `{"data":[{"id":"ggml-org/Inkling-2-Mini-GGUF:Q8_0", …}]}`
    — `id` is the `--alias` or the model file path; the router lists every
    model (with `status.value: "loaded" | "unloaded"`), a plain server lists
    one. `GET /models` is the same route.
  - `GET /health` → `200 {"status":"ok"}`, or `503
    {"error":{"code":503,"message":"Loading model",…}}` while loading. Public:
    no key needed even when `--api-key` is set. `/v1/health` also works.
  - `POST /v1/chat/completions` → OpenAI shape. Streaming is SSE with
    `data: {…}` lines, `data: [DONE]`, and a `usage` chunk when
    `stream_options.include_usage` is asked for.
  - Thinking models put reasoning in `message.reasoning_content` and
    `delta.reasoning_content`, separate from `content`.
  - Tool calls: `finish_reason: "tool_calls"`, real ids, `arguments` a
    JSON-encoded string; streamed incrementally by `index`.
  - An unknown model answers `400 {"error":{"code":400,"message":"model 'x' not
    found"}}`.
  - Default port **9931** since Oct 2026 (was 8080); `--host` defaults to
    127.0.0.1; `--api-key` adds `Authorization: Bearer` to every route except
    `/health`.
  - `--alias` sets the id the API reports; without it, the model file path.
- **The client already exists.** `Seal.Providers.OpenRouter` is the
  OpenAI-compatible client (`mkOpenAICompatible`, `streamChatCompletion`,
  `Seal.Providers.OpenAIStream` decodes SSE, `reasoning_content` →
  `StreamThinkingChunk`). Its one gap for this feature is that it fails closed
  on a missing key (`needsKeyText`) — a llama.cpp provider is keyless by
  default. `decodeModelIds` and `modelAcceptsImages` (`architecture
  .input_modalities`, which the live server returns as `["text","image"]`) are
  the same endpoint llama.cpp serves.
- **Non-streaming drops thinking.** `OpenRouter.assistantBlocks` ignores
  `reasoning_content` and `msgOpenAi` drops `CbThinking`. `Seal.Providers
  .Ollama` keeps `CbThinking` on both paths.
- **The readiness subsystem is Ollama-shaped and kind-gated.** `resolvedKind cfg
  name == Just OllamaProvider` is the gate in `API.hs` (`readinessFields`
  callers at :1024, :5587, :5660, :5674) and `OllamaReadinessProbe.hs`
  (`instanceUrl`, `ollamaSectionNames`). The probe hits `/api/tags` and
  classifies with `classifyOllamaReadiness` (RAM-fit, `not-installed` via PATH).
  The cache is already keyed by name with the URL beside it, and
  `singleFlightKey` is the URL, so a second kind generalises; what is
  Ollama-specific is the path (`/api/tags` vs `/health` + `/v1/models`) and the
  classification.
- **The readiness enum is in three places**: `OllamaReadiness` (Haskell),
  `readinessWire` strings, `Readiness` + `READINESS` in
  `frontend/src/core/api/setup.ts:15,41`, and the `providerPill`/`providerMeta`
  switches in `frontend/src/core/settings/providers.ts:44,79`. A new `loading`
  state has to be added to all of them; `providerBlocked`
  (`core/setup/flow.ts:155`) is the list of states the wizard treats as
  blocking.
- **Ollama-hardcoded copy.** `providerMeta` says "Ollama is not installed on
  this machine" / "No answer from Ollama on this machine" / "Ollama has no
  models yet" and `ProviderStep.tsx` has Ollama-specific sentences and a "Use
  Ollama on another machine" button (`card.id === 'ollama'`). A llama.cpp row
  must not borrow that wording.
- **Places that enumerate provider kinds or offer a dropdown**: `NAMES` +
  `offerable()` + `RESERVED` (`frontend/src/core/settings/providers.ts:11,97,104`),
  the Add-form `<option>` map (`ui/settings/NewProviderEditor.tsx:66`),
  `OPTIONAL_ADDRESS` and `RESERVED` (`ui/setup/ProviderStep.tsx:12,13`),
  `PROVIDERS` in `core/setup/report.ts:48`, `providerDisplayName`
  (`Seal/Setup/State.hs:441`) and the "add an LLM provider" sentence
  (`State.hs:376`), `needsKey` (`core/setup/flow.ts:161`), `knownProviders` /
  `providerLabel` / `vaultKeyName` / `defaultModelFor` / `providerBaseUrlFor`
  (`Registry.hs`), `instanceKind`'s `provider_type` table (`Registry.hs:169`,
  whose `instanceKindError` text names the two accepted values),
  `staticModelsFor` (`API.hs:6380`), and the "known providers" hint in
  `Gateway/Setup.hs:711`.
- **`Seal.Command.Provider.addCmd`** branches on `providerLabel kp == "ollama"`
  to run its URL-then-optional-key onboarding; every other provider falls
  through to "prompt for an API key", which is wrong for llama.cpp.
- **`GET /api/providers/all`** emits `type` from `kindLabel cfg name` for custom
  instances (already kind-driven after the Ollama-instances work), so a new
  `provider_type` value flows through without touching that code.
- **`configuredProviders` and `providerAuthStatus`** each have an
  `OllamaProvider` branch whose rule is "keyless unless the host is
  ollama.com". llama.cpp has no cloud host: it is keyless unless a key is
  stored, and it reads no vault at all when the vault is closed.
- **`validateProviderName`** reserves every built-in label, so `llama-cpp`
  becomes a reserved instance name automatically once it is a `KnownProvider`.
- **No test server is installed on this machine** — `llama-server` is not in
  PATH; the live server on :9931 is started from `~/.llama-app/llama` with its
  own flags (`--port 0`, `--alias`, `--ctx-size 4096`). Specs must keep using
  the existing fake/HTTP-stub pattern; the browser tests have
  `frontend/e2e/fake-ollama.ts` as the model for a fake llama.cpp.
