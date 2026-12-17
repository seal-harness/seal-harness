# Ollama instances — Requirements

**Status**: approved (2026-12-17, operator: "defaults") — frozen. Changing a
requirement from here is a scope change request, not a review fix.
**Branch**: `feat/typed-provider-instances`
**Scope**: a named provider instance can be an Ollama daemon, so one local and
several remote Ollama servers can be configured side by side.

> **What this document is.** The operator's review surface: complete
> user-facing behaviour, nothing else. ~2 minutes to review.

## Decisions taken

Operator accepted all three defaults on 2026-12-17. They are requirements now,
not preferences; changing one is a scope change request.

1. **A remote instance makes no RAM-fit claim.** "No model fits" is decided by
   comparing a model's size against `readTotalRam` — this machine's RAM, which
   is the wrong machine for a daemon on another host. A remote instance shows
   Running / No models / Status unknown and never "No model fits".
   The local (loopback) Ollama keeps today's behaviour.
   **Amended 2026-12-17 — see
   `2026-12-17-ollama-instances-requirements-amendments.md` A1** ("Not running"
   dropped from the list: a remote refusal is `RdUnknown` by design).
2. **An Ollama instance requires a default model at creation** — the same rule
   OpenAI-compatible instances follow today.
3. **The dropdown wording is "Ollama (another machine)"**, parallel to today's
   "OpenAI-compatible (your own server)".

## Why

A person with Ollama on a second machine has no way to add it as Ollama. The
New provider form never offers Ollama — it is always "already set up", so the
only route is a generic **OpenAI-compatible** provider, which:

- demands an API key that an Ollama daemon does not have;
- shows no health at all (no Running / Not running badge);
- needs a `/v1` suffix on the address, and silently 404s without it;
- speaks a different API, so the model's thinking is dropped and vision is
  guessed.

The result is a provider that looks configured and reports nothing.

## Behaviour

### Adding an Ollama instance

**Settings → Providers → New provider** gains one option in the Provider
dropdown: **Ollama (another machine)**.

Choosing it asks for:

| Field | Required | Notes |
|---|---|---|
| **Name** | yes | Lowercase letters, digits and dashes. Cannot be changed later. |
| **Address** | yes | The daemon's own address — `http://host:11434`, **no** `/v1` suffix. |
| **API key** | no | Leave empty for a daemon that needs none. |
| **Default model** | yes | Type the name as the daemon writes it. |

**Create provider** adds it to the Providers list like any other provider.

### The instance in the Providers list

It appears under its own name, with its own health badge — Running, Not
running, No models, No model fits, Not installed, Status unknown — exactly the
badges the local Ollama shows. The address is editable in its editor, as are
the default model and the frequent-models list. Its **name and its kind are
not** editable: to change either, remove it and add another.

Removing it deletes it. Removing the built-in Ollama still only resets it, as
today.

### Using it

An Ollama instance is a provider like any other: it can be made **Default**,
and it appears wherever a provider is chosen — the new-session composer, agent
definitions and cron jobs.

It is spoken to with Ollama's own API, not the OpenAI one: the model list comes
from the daemon's `/api/tags`, and the address is used exactly as typed.

### The config file

A hand-edited instance names its kind:

```toml
[providers.arrakis-ollama]
  provider_type = "ollama"
  base_url      = "http://arrakis.local:11434"
  default_model = "qwen4"
```

Everything already in `config.toml` keeps working and means what it means
today. `[providers.ollama]` is still the local Ollama, and its `base_url` may
still point at another machine — so an install with exactly one Ollama needs
no new section.

## What the user sees

The Provider dropdown, after this change:

```
Provider
  Anthropic
  Ollama Cloud
  OpenRouter
  OpenAI
  Ollama (another machine)
  OpenAI-compatible (your own server)
```

The instance, running, beside the local one:

```
Providers                                            [+ New provider]
  ollama                      qwen4                       Default  Running
  arrakis-ollama              qwen4                               Running
  ollama-cloud                deepseek-v4.1-flash:1214             Key saved
```

Adding one:

```
New provider                                       Nothing is created until you press Create provider
  Provider        [ Ollama (another machine)  v ]

  Name            [ arrakis-ollama            ]
                  Lowercase letters, digits and dashes. It can't be changed later.

  Address         [ http://arrakis.local:11434 ]
                  Use https, unless it runs on this machine or on a network you trust.

  API key         [                          ]
                  Stored in the vault. It is never shown again and never kept as a draft.
                  Leave it empty if your daemon needs none.

  Default model   [ qwen4                    ]
                  Type the name exactly as Ollama writes it.

  [ Create provider ]  [ Cancel ]
```

## Constraints

1. **An Ollama instance needs no API key.** A daemon with no key configured is
   usable, and nothing is stored in the vault for it. A key typed in the form
   is stored and sent as a bearer token; an empty one is not an error.
2. **Each instance has its own health.** One instance's probe result is never
   shown for another instance, and the local Ollama's badge is unaffected by
   any remote one.
3. **An address and a key belong to one instance.** The local Ollama's key and
   address are never sent to another instance, and no other instance's key
   reaches the local daemon.
4. **The kind and the name of an instance never change after it is created.**
5. **The built-in `ollama` cannot be removed**, only reset — as today.
6. **Nothing changes for an OpenAI-compatible instance.** A provider created
   with **OpenAI-compatible (your own server)** keeps its address shape, its
   API-key requirement and its behaviour.
7. **No config migration.** An existing `config.toml` loads and behaves as it
   does today.

## Out of scope

- The config-normalizer bug that drops a `[providers.<name>]` section written
  after another top-level table (a separate issue — see Notes).
- Making the generic OpenAI-compatible type keyless, or giving it readiness.
- Instance kinds other than Ollama: one Anthropic proxy is still selected by
  editing the `anthropic` section, not by adding an instance.
- Instancing `ollama-cloud`, `openrouter` or `openai`.
- `/provider list` in the terminal listing custom instances. It lists built-in
  providers only today, for every custom instance — a pre-existing gap, and not
  this change's to close.
- Adding, renaming or removing models on the daemon itself.
- Migrating an existing custom OpenAI-compatible instance into an Ollama one.

## Done when

1. **Settings → Providers → New provider** offers **Ollama (another machine)**;
   choosing it asks for a name, an address, an optional key and a default model.
2. Creating one with no key succeeds with the vault closed, and shows the
   instance in the Providers list.
3. The instance shows its own health badge, and a second instance at a
   different address shows a *different* badge when only one is running.
   A remote instance never shows "No model fits" (Decisions taken 1).
4. `GET /api/providers/all` reports the instance with `type: "ollama"` and the
   address exactly as typed; `POST /api/providers/<name>/test` reads the
   daemon's own model list.
5. The instance can be made the default provider and appears in the new-session
   provider picker.
6. The instance's address and default model can be edited and saved; its name
   and kind cannot.
7. Removing the instance deletes it; `DELETE` on the built-in `ollama` still
   resets rather than removes.
8. A `config.toml` with the section above loads with the instance present, and
   the user's existing config (three providers, no `provider_type` anywhere)
   loads unchanged.
9. `make check` is clean.

## Notes for the design phase

Not requirements — facts established while writing this, so the design does not
rediscover them.

- **"Ollama is a singleton" is spread over four places.** `configuredProviders`
  and `providerAuthStatus` (`Seal/Providers/Registry.hs`) each carry an
  `OllamaProvider` branch keyed to the literal label `"ollama"`;
  `configuredBaseUrl` and the probe cache (`Seal/Providers/OllamaReadinessProbe.hs`)
  hold exactly **one** answer for one base URL; and `readinessFields`
  (`Seal/Gateway/API.hs`) emits the fields only when `name == "ollama"`. The
  cache is the largest piece: `CacheState` is a single record, and
  `singleFlightKey` is already the base URL, so the state generalises to a map
  keyed by it.
- **The probe already anticipates a remote host.** `hostKindFor` has an
  `OhOtherHost` case that refuses to infer "not installed" from the local PATH
  for a networked address (`OllamaReadiness.hs`), and `probeTargetFor` applies
  the SSRF floor to any base URL. So a remote `ollama` works today; what is
  missing is *more than one*.
- **The RAM-fit check reads this machine.** `readTotalRam` reads
  `/proc/meminfo` or `sysctl hw.memsize` (`OllamaReadinessProbe.hs`) and
  `classifyTags` compares each model's size against it — correct for a loopback
  daemon, wrong for one on another machine. This is what "Decisions taken 1" is
  about: `opHostKind == OhOtherHost` is already available in the classifier and
  is the natural place to decline the judgement.
- **The instance machinery already exists** for custom names:
  `validateProviderName` (grammar, reserved words), `vaultKeyNameForName`
  (`PROVIDER_APIKEY_<NAME>`), `customProviderNames`,
  `configuredCustomProviderNames`, the CRUD routes, and the whole Settings
  page. The one thing an instance cannot be is something other than
  OpenAI-compatible: `providerTypeForName name = fromMaybe OpenAICompatibleProvider (parseProvider name)`.
- **`ProviderConfig`** (`Seal/Config/File.hs`) has only `default_model`,
  `base_url`, `models` — there is no type field on a section today.
- **Two places hardcode the custom type as a literal.** `GET /api/providers`
  emits `"type" .= ("openai-compatible" :: Text)` for every custom instance in
  its `customInfos` list, and `customProviderDetailJson` passes the same literal
  as `typeId`; `resolveCreateTarget` / `resolveExistingTarget` return it too.
  Each of those has to read the instance's own kind instead.
- **`/provider list` lists built-ins only** (`Seal/Command/Provider.hs`: it maps
  over `configuredProviders :: … -> [KnownProvider]`), so a custom instance —
  Ollama or otherwise — does not appear there today. That is why it is in Out
  of scope rather than a Done-when item.
- **The key is the gate.** `resolveOpenAICompatibleClient` fails closed when no
  vault key is found, which is why an Ollama endpoint on the generic path needs
  a dummy key. The Ollama resolver keys off `ollamaNeedsKey baseUrl`
  (`"ollama.com"` substring) instead.
- **The two encoders differ, which is the point.** `Seal.Providers.Ollama`
  keeps `CbThinking` and reads vision from `/api/show`; `Seal.Providers.OpenRouter`
  drops thinking ("no OpenAI equivalent") and infers vision from a `/models`
  modality list.
- **The frontend already models `type`** on each provider row
  (`frontend/src/core/api/providers.ts`) and `offerable()`/`isSetUp()` in
  `core/settings/providers.ts` are the two functions that decide what the
  dropdown offers and whether a row counts as set up. `offerable` is
  `!isSetUp && auth === 'none'` built-ins minus `ollama`, plus
  `openai-compatible` — so a keyless local Ollama is excluded twice over, and
  the new option is an addition to that list rather than a new mechanism.
- **A known open follow-up** from PR #335 is "readiness for custom
  OpenAI-compatible localhost instances". This change does not do that; it
  makes the Ollama kind usable for a remote host instead.
- **The normalizer bug** (out of scope, separate issue): `normalizeProvidersTable`,
  `normalizeChannelsTable`, `normalizeReposTable` and `normalizeMachinesTable`
  all pass `Toml.Branch _ (Just _) _` through unchanged, dropping sub-tables
  parsed as children. Reproduced: a `[providers.arrakis-ollama]` section
  appended after another top-level table is invisible to the loader, and the
  next config write deletes it.
