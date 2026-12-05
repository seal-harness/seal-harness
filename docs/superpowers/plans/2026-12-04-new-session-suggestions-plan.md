# New-session field suggestions — Implementation Plan (rev 3)

**rev 3** folds in plan-gate rounds 2 and 3: production wiring (WU5), the third
`RuntimeConfig` literal and the config template, machine + agent candidate
sources, the gate's owning-generation fix, `in-flight` removed, corpus assembly
given an owner, the "usable provider" predicate defined, and every declared
reason code given a producer.

**Design**: `docs/superpowers/specs/2026-12-04-new-session-suggestions-design.md` (rev 5)
**Requirements**: `docs/superpowers/requirements/2026-12-04-new-session-suggestions-requirements.md` (frozen; amendments A1–A3)
**Branch**: `web/new-session-suggestions`
**Method**: TDD. Every unit starts with a test that fails for the right reason.

**Rev 2** folds in the round-1 plan review (Feasibility FAIL, Completeness FAIL,
Scope FAIL). Every blocking finding is addressed below or recorded in §12.

---

## 0. Changes from rev 1 (what the review forced)

| Finding | Change |
| --- | --- |
| **Production wiring missing** — adding `SetupDeps` fields is a **build error** under `-Wall -Werror` (verified: `-Wall` enables `-Wmissing-fields`; experiment confirmed), and no unit listed `Serve.hs` | New **WU5** wires production; `Serve.hs` and `SetupApiSpec.hs:633` are named in it |
| **Feature could ship dead** — nothing asserts `"suggest"` is advertised, and existing feature tests are self-referential (`StreamSpec.hs:121`, `ApiIntegrationSpec.hs:377` compare against the constant itself) | WU4 asserts `gatewayFeatures \`shouldContain\` ["suggest"]`; WU9 tests the flag **on** path too |
| **New specs could run zero tests** — WU3/WU4 omitted `.cabal` + `test/Main.hs` | Every unit that adds a spec lists both, and its DoD requires a **nonzero** test count |
| **Import cycle** — `Setup ⇄ Suggest` if `SetupDeps` carries the handle *and* `Suggest` parses the body | `API.hs` parses the body (it already imports `collectBodyLimited`) and calls into `Suggest`; `Suggest` never imports `Setup` |
| **Scope: excess machinery** | **Cache and token bucket dropped.** The gate stays (see §4) |
| Path defect, unlisted literals, missing WU8 test file, missing edge-case tests | All fixed below |

Dropping the cache also removes the HMAC/crypton dependency question and the
absent LRU package entirely.

---

## Scope

Guessed fields: **repo, agent, model, machine** (A1, A2). One decision-model call
per proposal. Always `200` with `{suggestions, skipped, why}`.

---

## Pre-flight

```bash
git switch main && git pull && git switch -c web/new-session-suggestions
gh issue create   # DoD from the requirements doc; assign @me
```

Draft PR immediately, body from `.github/pull_request_template.md`, **never
`--fill`**.

---

## WU1 — `Seal.Providers.Decision`

**Files**: `src/Seal/Providers/Decision.hs` (new), `test/Seal/Providers/DecisionSpec.hs` (new), `seal-harness.cabal` (library `exposed-modules` + test-suite `other-modules`), `test/Main.hs`.

**Deliverable**

- `QuestionKey` / `OptionKey` newtypes, `[a-z0-9_-]{1,16}`.
- `Question = ChoiceQ QuestionKey Text [(OptionKey, Text)]`.
- `Answer = ChosenOption OptionKey (Map OptionKey Double) (Maybe Double)`.
- `DecisionError = DecisionNotConfigured | DecisionUnreachable | DecisionRefused | DecisionUnreadable`.
- `DecisionClient = { dcBaseUrl, dcModel, dcManager, dcDeadlineMicro }` — **no
  credential field, no `Show`**. `dcDeadlineMicro` exists so the timeout is
  injectable: without it the "slow fake ⇒ `DecisionUnreachable`" test would have to
  wait the real 5 s (round-2 completeness blocker 7). Production passes
  `5_000_000`.
- `mkDecisionRequest :: Text -> Value -> [Question] -> Value` — pure, exported.
  The `Request` it becomes must set **`redirectCount = 0`** (round-5 finding: the
  design's SSRF rule depended on it and the plan never mentioned it).
- `askDecision :: DecisionClient -> Maybe ApiKey -> Value -> [Question] -> IO (Either DecisionError (Map QuestionKey Answer))`.
- **The seam's types, defined in WU1 because it owns `Decision.hs`** (round-5
  finding: consumers named them, no unit defined them):

  ```haskell
  data DecisionRuntime = DecisionRuntime
    { drBaseUrl :: !Text, drModel :: !Text, drManager :: !Manager }

  sdDecision    :: Maybe DecisionRuntime
  sdAskDecision :: DecisionRuntime -> Maybe ApiKey -> Value -> [Question]
                -> IO (Either DecisionError (Map QuestionKey Answer))
  ```

  `DecisionRuntime` is the *wiring* record; `DecisionClient` (below) is what WU1's
  own tests construct, and `runtimeToClient :: DecisionRuntime -> Int -> DecisionClient`
  converts one to the other with the deadline. No `DecisionRequest` type exists.
- Per-request `responseTimeoutMicro 5_000_000` (per `Ollama.hs:406`).
- Manager via `managerSetProxy noProxy`.
- `decisionUrlProblem :: Text -> Either Text Text`.

**Red tests** (`DecisionSpec`)

1. `mkDecisionRequest` emits `{model, state, questions}`.
2. Unknown option key ⇒ `DecisionUnreadable`.
3. Probability outside `[0,1]` ⇒ `DecisionUnreadable`.
4. **`0.0` and `1.0` are accepted** (legal boundaries).
5. Missing `choice` ⇒ `DecisionUnreadable`; **an empty `answers` map ⇒ an empty `Map`, not an error**.
6. `decisionUrlProblem`: `https://x` ok; `http://localhost:11434/v1` ok; `http://127.0.0.1` ok; `http://127.1` ok; `http://[::1]` ok; `http://example.com` rejected; `file:///x` rejected; `git://x` rejected; `https://user:pw@x` rejected.
7. Proxy is `noProxy` — **requires importing `Network.HTTP.Client.Internal`** (precedent: `test/Seal/SourceControl/AccessCheckSpec.hs:28` imports `ResponseTimeout` from it). Say so in the test's comment.
8. Warp `testWithApplication` fake: encode → decode round trip; a slow fake ⇒
   `DecisionUnreachable`, using a `dcDeadlineMicro` of ~50 ms so the test does not
   wait 5 s.
9. `pendingWith` for live Ollama.
9a. **`redirectCount = 0`**: a Warp fake answering `302` to `http://evil.example`
    produces `DecisionUnreachable`, never a request to the redirect target.

**DoD**: `cabal test --match Decision` green **with a nonzero test count**; `hlint` clean.

---

## WU2 — `[decision]` config

**Files**: `src/Seal/Config/File.hs`, `test/Seal/Config/FileSpec.hs`.

**Deliverable**: `DecisionConfig` (all `Maybe`), `rcDecision` on `RuntimeConfig`,
`Toml.dioptional (Toml.table …)`, `resolveDecision :: RuntimeConfig -> Maybe ResolvedDecision`

(Name it **`DecisionConfig`** throughout — `ResolvedDecision` was a leftover alias from an earlier draft. One name, one type.)
(`Nothing` when absent / `enabled = false` / no `base_url`; threshold clamped,
default `0.6`), `defaultRuntimeConfig` gains `rcDecision = Nothing`.

**Files — all four, not two**: `src/Seal/Config/File.hs`,
`test/Seal/Config/FileSpec.hs`, **`test/Seal/Config/TemplatesSpec.hs`** (its
`sampleRuntimeConfig` at `:332` is a third full literal — a build error under
`-Werror`), and **`config/templates/config.toml`**, because
`TemplatesSpec.hs:130` asserts the template mentions every leaf key the codec
accepts and `:144` asserts the reverse. Without the template row WU2 cannot
pass its own DoD (`--match Config` pulls `Seal.Config.Templates` in).

**Red tests**: absent ⇒ `Nothing`; `enabled = false` ⇒ `Nothing`; no `base_url` ⇒
`Nothing`; `threshold` 1.7 ⇒ 1.0, −1 ⇒ 0.0, absent ⇒ 0.6; an old `config.toml`
with no `[decision]` table still decodes.

**All three full `RuntimeConfig` literals** must gain `rcDecision`:
`test/Seal/Config/TemplatesSpec.hs:332` (`sampleRuntimeConfig`), and
`config/templates/config.toml` must document the new keys.
Then:
`test/Seal/Config/FileSpec.hs:41-42` (exact equality) **and `:132`** (round-trip).

**DoD**: `cabal test --match Config` green.

---

## WU3 — candidates, ranking, trimming (pure)

**Files**: `src/Seal/Gateway/Suggest.hs` (new), `test/Seal/Gateway/SuggestCandidatesSpec.hs` (new), **`seal-harness.cabal`** (exposed + other-modules), **`test/Main.hs`**.

Pure: no `ApiDeps`, no IO.

**Deliverable**

- `Candidate = { cKey, cValue, cLabel }`.
- `rankCandidates` — `3.0 × recencyRank + 2.0 × tokenOverlap + 1.0 × isRegistered`; ties by source order (registered before history, most recent first).
- `trimTo :: Int -> [Candidate] -> [Candidate]`.
- `stripUserinfo :: Text -> Text`.
- Filters: a repo URL retaining userinfo is **dropped**; a model id or provider label containing `::` is **dropped**; `ui_state.custom_models` is a model-candidate source (the requirements' "a name the person has typed before").
- `recentPayload :: [SessionMeta] -> Value` — allow-list only: `smRepoUrl`, `smAgent`, `smProvider`, `smModel`, `smMachine`; excludes `smSystemOverride`, `smDescription`, `smAgentName`, ids, transcripts.

**Four candidate sources, one per guessed field** (round 2: the plan previously
built only repo and model, leaving two guessed fields with no producer):

- `repoCandidates` — registry ⊕ `repo_history` ⊕ distinct `smRepoUrl`; cap 24.
- `agentCandidates :: [AgentDef] -> [Candidate]` — **criteria text is the agent's
  id/label only, never `adSystem`** (`Agent/Def/Types.hs:88`: a prompt may contain
  pasted secrets, so it must not reach a hosted endpoint); plus a synthetic `none`;
  cap 20.
- `modelCandidates :: [(Text, [Text])] -> [Text] -> [Candidate]` — the first
  argument is `[(providerName, itsModelIds)]`, already resolved by the caller; the
  second is `custom_models`. Flat `provider::model`; cap 26.

  **There is no "usable provider" rule to define — the repo already has one**
  (round 4). `configuredProviders` (`Providers/Registry.hs:428-440`) is the existing
  authority: it counts a provider configured when its key is present, **and
  correctly treats a keyless local Ollama as configured**
  (`if not (ollamaNeedsKey baseUrl) then pure True`). An earlier revision invented a
  key-presence-only rule that would have excluded keyless Ollama — the very target
  of WU11's human run — so the model field could never fill there. The dispatch arm
  calls `configuredProviders` and passes the resolved `(name, models)` pairs in;
  `Suggest` stays pure over data.

  Ollama readiness `not-installed` is filtered **before** the call, by the same rule
  the page already uses (`core/sessions/modelBox.ts`'s `usableProviders` keeps every
  state except `not-installed`), so a provider that is merely not running yet is
  still offered. No key bytes are read: `configuredProviders` does the presence
  check itself via `hasVaultKey`.
- `machineCandidates :: MachineRegistry -> [Candidate]` — **`selectables reg`**
  (`Config/Machines.hs:246`; the design said `regSelectable`, which does not
  exist). Fewer than two selectable machines ⇒ machine dropped from `open` with
  `only-one-machine`.

  **`SelLocal` has no name of its own** (`Machines.hs:237-241`: the constructor
  carries none, and `localMachineName` is reserved so `mkMachineName` refuses it).
  Its wire value is therefore `machineNameText localMachineName` — the same string
  `core/machines/picker.ts` sends — pinned by a test that round-trips the emitted
  value back through the route's machine validator.

A field with no candidate contributes no question at all, which is what makes
`no-control` and `only-one-machine` reachable rather than decorative.

**Red tests** (QuickCheck where noted)

1. `trimTo n xs`: `length <= n`, is a subsequence. *(property)*
2. `trimTo` idempotent. *(property)*
3. `rankCandidates` deterministic. *(property)*
4. No emitted model candidate's wire value contains more than one `::`. *(property)*
4a. **`agentCandidates` never emits `adSystem`**: an agent def whose system prompt
    holds a distinctive string yields candidates containing that string nowhere
    (the constraint-5 hole the round-2 review found).
4b. **`machineCandidates` emits exactly `selectables`** and nothing from
    `regRejected`; zero or one selectable ⇒ machine dropped with
    `only-one-machine`.
4c. A field with no candidates contributes no question.
5. A repo URL with userinfo is dropped and its token appears nowhere. 
6. `recentPayload` on a session with a distinctive `smSystemOverride` contains neither it nor transcript text.
7. `recentPayload` contains exactly the five allowed keys.
8. `custom_models` contributes model candidates.

**DoD**: `cabal test --match SuggestCandidates` green **with a nonzero count**.

---

## WU4 — the route surface and its gate

**Files**: `src/Seal/Gateway/Suggest.hs`, `src-gateway-types/Seal/Gateway/Types/Route.hs`, `src/Seal/Gateway/OpenApi.hs`, `src/Seal/Gateway/API.hs`, `src/Seal/Gateway/Stream.hs`, `test/Seal/Gateway/SuggestApiSpec.hs` (new), `test/Seal/Gateway/ApiRouteSpec.hs`, **`seal-harness.cabal`**, **`test/Main.hs`**.

**Deliverable**

- **Corpus assembly has an owner** (round-3 completeness blocker 1). `API.hs`'s
  dispatch arm gathers **every** input before calling `handleSuggest`:
  **`rrhList (adRepoRegistry deps)`** for the **registered** repositories
  (`API.hs:795`; round-4 finding — this was missing, so the "registered" half of
  "a repository Seal knows" had no producer); `listSessions` for `[SessionMeta]`;
  `getUiState` for `repo_history` and
  `custom_models`; `adAgentDefs`; `resolveRegistryForSecurity` for the machine
  registry (used at `API.hs:1945`); `resolveDecision` for the config;
  `adOllamaReadiness` (`API.hs:216`) plus the listed-model recall (`API.hs:4514`)
  and the provider maps for the **already-resolved** `UsableProviders`; and the
  vault's `configuredProviders` (`Providers/Registry.hs:428`) for provider usability.
  All of it is IO the handler
  already does; a `SuggestInputs` record goes in, so `Suggest` stays pure and WU4's
  tests inject fakes without a vault, a corpus, a registry or a network.
  **No 30 s TTL snapshot**: the design proposed one, and it is dropped with the
  cache for the same reason — it is an optimisation the baseline never asks for, and
  it would make four tests depend on cache timing. The corpora are read per request,
  as `handleProviderTest` already re-reads config and the vault handle.

- `RouteSessionSuggest` + `routeMeta` arm + `allRoutes` entry; `openApiMeta` arm in **`OpenApi.hs:79`**; `expectedRouteCount` 93 → **94**.
- `dispatchApi` arm **before** the `["api","sessions",sid,…]` captures.
- `"suggest"` appended to `gatewayFeatures` (`Stream.hs:561`).
- **Body parsing happens in `API.hs`** via `collectBodyLimited` (already imported there, `API.hs:150`), which then calls `handleSuggest`. `Suggest` therefore **never imports `Seal.Gateway.Setup`**; the seam types live in `Seal.Providers.Decision` (WU1), so `Setup` imports *those*, one-way. There is no `SuggestHandle` (round-6 residual: this sentence was left over from the deleted gate).
- **There is no server-side gate at all.** Rounds 1–4 tried an `MVar` slot, then a
  `TVar` of `(generation, Async)`. Round 4 showed the second cannot work either:
  `cancel` is IO and cannot run inside the `atomically` that allocates the
  generation and stores the `Async`; splitting those steps lets an older request
  overwrite and cancel a newer one; and a call killed while it owns the slot leaves
  a dead entry behind with no `finally` to clean it. It also could not be built by
  `stubSetupDeps`, which is a **pure** top-level value (`Setup.hs:146`) used at ~30
  pure literal sites — a pure value cannot allocate a `TVar`.

  So the gate is **deleted**, not repaired. Cancellation belongs where "a newer one
  starts" is actually observed: the **client** (WU8's generation counter, which
  already discards a superseded answer, and WU10.5, which proves Start is not
  delayed). The server simply answers each request it receives. The consequences are
  all acceptable and all within the baseline:

  - worst case is one model call per settled message, which the 800 ms debounce and
    the 5 s deadline already bound;
  - no state, no `TVar`, no `Async`, no generation, nothing to race, nothing to leak;
  - `sdDecision` (a `Maybe DecisionRuntime`, built once at startup) and
    `sdAskDecision` (a function) are both **pure values**, so `stubSetupDeps` stays
    a pure CAF and trivially fails closed.

  This is the simplest thing that satisfies the frozen Cost sentence, and it removes
  four work-unit tests rather than adding them.

  **But "cancelled" must actually cancel, and the client can do it today.** Round 5
  caught that deleting the gate left only result-discarding, which does not satisfy
  the frozen Cost sentence. `withDeadline` (`core/api/client.ts:68-82`) already
  creates an `AbortController` and passes its signal to `ports.http`; what callers
  cannot do is *supply* their own. So WU6 makes one small, justified addition:

  ```ts
  request(ports, req, decode, deadlineMs, signal?: AbortSignal)
  ```

  and `withDeadline` links an external signal to its own. The suggest store keeps one
  `AbortController` per ask and aborts the previous when a new ask starts or
  `reset()` runs — so a superseded or abandoned proposal is **cancelled**, not merely
  ignored, and the test asserts `signal.aborted` rather than "the answer was
  discarded". That is the mechanism the requirements name.
- **`in-flight` is not in the enum.** With newest-wins, the arriving request always
  cancels and proceeds, so nothing ever returns it (feasibility round 2, blocker 3).
  An enum arm that can never fire is an untestable branch, so it is removed rather
  than asserted.
- `open`/`known` parsing; closed reason enums (per-field `below-threshold`,

  **`known` gets a producer** (round-5 finding 7). It is not parsed and ignored:
  `known.repo`, when present, restricts model candidacy to that repository's
  last-used provider (read from the session corpus). That is the one narrowing the
  page can supply today, and it is tested at WU4.20 by sending the same message with
  and without `known.repo` and observing different model candidate sets. When no
  narrowing applies, `known` is unused rather than silently dropped.
  `only-one-machine`, `no-control`, `invalid-candidate`; whole-request
  `not-configured`, `message-too-long`, `no-open-fields`, `unreadable`,
  `no-usable-provider`, `bad-open`, **`model-unreachable`, `model-refused`**).

  **Every `DecisionError` arm maps to a whole-request reason** (round-4 finding:
  they had no destination, so a failing model call had no defined response):
  `DecisionUnreachable` → `model-unreachable`, `DecisionRefused` →
  `model-refused`, `DecisionUnreadable` → `unreadable`, `DecisionNotConfigured` →
  `not-configured`. Both new arms answer **`200` with `{}` and no fields touched**
  — a failure is never an error status, and never changes the form (constraint 1).
  That is also the signal WU9's "one brief notice" renders.

  `invalid-candidate`'s producer (round-3 blocker 3): a *candidate* that passes
  the builder but fails §7's belt-and-braces at answer time — e.g. a
  `repo_history` entry that has rotted into something `validateRepoUrl` now
  rejects. Tested at WU4.22 rather than left decorative.
- A `model` answer is read from the **candidate record**, never re-split.

**Red tests** (`SuggestApiSpec`)

1. No `[decision]` table ⇒ `200`, `{}`, `why: "not-configured"`, **and zero `sdAskDecision` calls**.
2. `enabled = false` ⇒ same, **zero calls**.
3. Over-cap message ⇒ `message-too-long`, **zero calls**; **exactly 8 000 ⇒ accepted** (boundary).
4. Sub-threshold ⇒ field absent.
5. `p == threshold` ⇒ present.
6. Unknown key ⇒ `unreadable`, key nowhere in body or log.
7. `open = []` (all fields hand-set) ⇒ `no-open-fields`, **zero calls**.
8. **Two concurrent requests both get answers, independently** — no slot, so no
   request can starve or clobber another. (Rounds 1–4 specified a server gate and
   then deleted it; supersession is a *client* concern, proven by WU8's generation
   counter and WU10.5, not by a server data structure.)
9. Nothing to test for slot release: there is no slot. A call that dies by async
   exception simply returns no answer, and the next request is unaffected — asserted
   by running a second request after a killed first one.
10. Hostile `repo_history` ⇒ no repo guess + `skipped`.
11. `repo_history` with userinfo ⇒ token absent from the body.
12. No usable provider ⇒ `no-usable-provider`, **zero calls**.
13. A locked vault on the decision-key path ⇒ `not-configured`, **zero calls**.
14. `ApiRouteSpec` count is 94.
15. Route is reachable and **not shadowed** by `sessions/:id`.
16. **`gatewayFeatures \`shouldContain\` ["suggest"]`** — the assertion that stops the feature shipping dead (pattern from `ApiIntegrationSpec.hs:380`).
17. An unrecognised name in `open` (e.g. `["nonsense"]`) ⇒ `why: "bad-open"`, `{}`,
    **zero calls** (the round-2 error-path gap).
18. **All corpus reads fail** ⇒ `200`, `{}`, `why: "not-configured"`, zero calls,
    no exception escaping.
19. **Readiness**: `not-installed` Ollama contributes no models; `not-running` does.
20. **`known.repo` narrows model candidacy** — same message, with and without it,
    produces different model candidate sets.
21. `only-one-machine` and `no-control` each reachable end-to-end through the
    route (one selectable machine; an agent file in use), proving those enum arms
    have producers.
22. `invalid-candidate` reachable: a candidate that the builder emits but
    `validateRepoUrl` rejects at answer time ⇒ that field is dropped with
    `invalid-candidate`.
23. **The request `state` carries `recentPayload`, not raw `SessionMeta`** — a
    session whose `smSystemOverride` and `smDescription` hold distinctive strings
    yields a request body containing neither, asserted on the body that would
    actually leave the process (constraint 5, end-to-end).
24. **A model call that fails ⇒ `200`, `{}`, fields untouched,
    `why: "model-unreachable"`**; a refused one ⇒ `why: "model-refused"`. The
    error path the round-4 review found unverified, and the signal WU9's notice
    renders.
25. **One keyed and one unkeyed provider, end to end** ⇒ the dispatch arm's
    `configuredProviders` call leaves only the keyed provider, so only its models
    become candidates. (Round 5 corrected this: there is no *injected* predicate to
    observe — `configuredProviders` is the existing authority, exercised through
    `SuggestInputs`.) A second assertion pins the case that broke the old rule:
    **a keyless local Ollama IS offered**, since it counts as configured.

**Corpus-read failure paths** (round-5 finding 6). Every source can fail, and each
has a defined outcome — never an error status:

| source | on failure |
| --- | --- |
| `rrhList` | registered half is empty; `repo_history` + session repos still offer candidates |
| `resolveRegistryForSecurity` | no machine candidates; `skipped.machine = "only-one-machine"` |
| `listSessions` / `getUiState` | that half is empty; the rest still works |
| `adOllamaReadiness` | Ollama treated as configured (the safe direction: it may work) |
| `vhList` (via `configuredProviders`) | a keyed provider is simply not offered |

Narrowing the corpus never blocks a proposal, and no single failure empties all four
fields — tested by WU4.18.

**Not-installed readiness is tested** (round-5 finding 7): WU4.19 asserts a
`not-installed` Ollama contributes no models while `not-running` **does** (it is one
command away from working, matching `core/sessions/modelBox.ts`'s rule).
26. **A registered repo becomes a candidate** (`rrhList` source), distinct from the
    `repo_history` and session sources.
27. *(No supersession test here: there is no slot and no generation to guard.
    Supersession is asserted client-side at WU8 and WU10.5.)*
28. **No new persistence** (constraint 7): after a full propose cycle, `ui_state.json`
    and `session.json` are byte-identical to before — `addCustomModel`,
    `addRepoHistory` and `setLastOptions` were never called.
29. **An agent answer is checked against `adAgentDefs`**, and a model answer
    against the provider's actual model set — the belt-and-braces half of
    constraint 3 that no earlier test covered.

**DoD**: `cabal test --match SuggestApi` green **with a nonzero count**; `make check` green.

---

## WU5 — production wiring (**new unit; the round-1 blocker**)

**Files**: `src/Seal/Command/Serve.hs`, `test/Seal/Gateway/SetupApiSpec.hs`, `src/Seal/Gateway/Setup.hs`.

**Also `src/Seal/Gateway/API.hs`** (the dispatch arm, which WU4 already gives the
corpus read).

**One home, settled.** Round 5 found WU5 stating two mutually exclusive homes.
The resolution follows the lifetime of each thing:

| thing | lifetime | where |
| --- | --- | --- |
| `[decision]` config → base URL, model | startup (a config read) | `Serve.hs`, once |
| the **proxy-free `Manager`** | process | `Serve.hs`, once — `adHttpManager` is `Serve`'s proxy-inheriting manager (`API.hs:285`, `Serve.hs:363`), and building one per request would orphan a connection pool with no `closeManager` |
| the **vault key** | one call | the dispatch arm, read per request |

So `SetupDeps` gains **two pure fields**, and nothing is assembled per request:

```haskell
data DecisionRuntime = DecisionRuntime
  { drBaseUrl :: !Text, drModel :: !Text, drManager :: !Manager }

sdDecision    :: Maybe DecisionRuntime
sdAskDecision :: DecisionRuntime -> Maybe ApiKey -> Value -> [Question]
              -> IO (Either DecisionError (Map QuestionKey Answer))
```

`sdDecision` is built once in `Serve.hs` from `resolveDecision` plus a manager made
with `managerSetProxy noProxy`. The dispatch arm reads the vault key by `key_name`,
passes it **as an argument** (never in a record that outlives the call), and calls
`sdAskDecision`, which is the injectable seam. Both fields are pure values — a
`Maybe` of a record and a function — so `stubSetupDeps` stays pure.

**Why this is its own unit**: adding `sdAskDecision` to
`SetupDeps` makes the two existing full literals *fail to compile* —
`Serve.hs:889` and `SetupApiSpec.hs:633` (`-Wall` enables `-Wmissing-fields`;
verified by experiment). That is the good outcome: it cannot be forgotten. But
it means WU4's `make check` cannot pass without this unit, so it lands
immediately after WU4.

**Deliverable**

- `SetupDeps` gains the **two pure fields** shown above: `sdDecision :: Maybe
  DecisionRuntime` and `sdAskDecision` (a plain function). Both are pure values, so
  `stubSetupDeps` stays a pure CAF and fails **closed** with a named stub error.
  No `TVar`, no `Async`, no `SuggestHandle` — the server gate is deleted (§4.1).
- `Serve.hs` builds `DecisionRuntime` **once** from `resolveDecision` plus a
  `managerSetProxy noProxy` manager. It does **not** touch the vault.
- The dispatch arm (`API.hs`) reads the vault key by `key_name` **per request** and
  passes it to `sdAskDecision` as an argument — never in a record that outlives the
  call, so the "one continuation, never in a record" discipline (`design.md:162`)
  holds.
- `SetupApiSpec.hs:633`'s hand-built literal updated.

**Red test** (`SetupApiSpec`, which can reach `SetupDeps` directly — no
`Seal.Command.Serve` import needed): `stubSetupDeps`'s `sdAskDecision` returns
`DecisionNotConfigured`, i.e. it fails closed; and a `DecisionRuntime` built from a
`[decision]` config carries that config's `base_url` and `model`.

**DoD**: `make check` green (this is the unit that proves production compiles).

---

## WU6 — `core/api/suggest.ts`

**Files**: `frontend/src/core/api/suggest.ts` (new), `frontend/src/core/api/suggest.test.ts`.

**Also `frontend/src/core/api/client.ts`** — one additive change: `request` (and
`requestAnswer`) gain an optional `signal?: AbortSignal`, and `withDeadline` links an
external signal to its own so a superseded call is genuinely aborted. Existing
callers are unaffected (`undefined` means "no external signal"), and
`core/api/client.test.ts` gains the linked-abort case.

`askSuggest` → `Result<SuggestAnswer>`; **`null`/empty body ⇒ `{ ok: true, value: { suggestions: {}, skipped: {} } }`**, never an error; strict decoder (one malformed field discards all).

**Types this unit owns** (round-5 finding 7 — no unit defined them):

```ts
export type Guessable = 'repo' | 'agent' | 'model' | 'machine'
export type Guess = { value: string; probability: number }
export type Suggestions = Partial<Record<Guessable, Guess>>
export type SkipReason =
  | 'below-threshold' | 'only-one-machine' | 'no-control' | 'invalid-candidate'
export type Why =
  | 'not-configured' | 'message-too-long' | 'no-open-fields' | 'unreadable'
  | 'no-usable-provider' | 'bad-open' | 'model-unreachable' | 'model-refused'
export type SuggestAnswer = { suggestions: Suggestions; skipped: Partial<Record<Guessable, SkipReason>>; why?: Why }
```

`why` **must** decode the two new server reasons; a test asserts each of the eight
values survives the round trip, so the client enum and the server enum cannot drift.

**Red tests**: valid body; `{}`; `null` body not an error; `{repo:{value:"x",probability:"0.9"}}` ⇒ no guesses; non-object body not an error.

**The outgoing body is owned and tested here** (round-6 completeness blocker 1). That
was the "ships dead" failure on the client side: 29 server tests for a contract no
component was specified to construct. `askSuggest` takes `{ message, open, known }`,
and a test asserts the **request body** the fake ports received holds exactly those
three fields — the message verbatim, `open` equal to what `openFields` produced, and
`known.repo` equal to the current effective repo (absent when there is none). Without
this, WU4.20's `known.repo` narrowing has no client-side producer.

**DoD**: `npm test` green; oxlint clean.

---

## WU7 — `core/sessions/suggest.ts` (pure)

**Files**: `frontend/src/core/sessions/suggest.ts` (new), `frontend/src/core/sessions/suggest.test.ts`.

The design's §8.1 surface, unchanged: `FormValues` (no `provider`), `Baseline`
typed per field, `EffectiveCtx` (incl. `noAgent`, `modelFacts`), `effective()`,
`worthAsking`, `openFields`, `mergeGuesses(v,b,s,t,c,ctx,skip)`.

**Red tests**

1. `worthAsking`: 1 false, **3 false**, 4 true, `/cmd` false, whitespace false.
2. Fills an open field; never overwrites `touched`.
3. Never re-fills `cleared`.
4. Clear restores the **baseline**_ where one exists (repo, model); clears to `null` where none does (agent, machine).
5. Guess equal to `effective` ⇒ **not marked**, no value in the payload: default machine; default agent with no repo.
6. Guess of the default agent **with** a repo **is** marked and **does** pin `agent`.
7. `openFields` drops `machine` when the picker is not shown, `agent` when `agentFile` is set.
8. `skip` removes exactly those fields.
9. `model` guess applies `{provider, model}` atomically.
10. **A newer guess replaces an older one** in a field the person never touched
    (round-6 blocker 3): merge `repo: A`, then merge `repo: B`, and assert the value
    is `B` and still marked. `touched` (hand-set) and "holds a previous guess" are
    different states and only the first was covered — this is what "watch the form
    settle" (requirements) depends on.
11. **The summary line's presence is derived, not stored**: it renders while any
    guess stands and says nothing once every guessed field is cleared **or changed
    by hand** (round-6 blocker 4).

**DoD**: `npm test` green. The whole precedence rule is pinned here — no React, no network, no clock.

**Files, fully pathed** (round-2 warning: two different `suggest.test.ts` files
existed ambiguously): `frontend/src/core/sessions/suggest.ts` and
`frontend/src/core/sessions/suggest.test.ts`. WU6's are
`frontend/src/core/api/suggest.ts` and `frontend/src/core/api/suggest.test.ts`.

---

## WU8 — `createSuggestions` store

**Files**: `frontend/src/core/sessions/suggest.ts`, `frontend/src/core/sessions/suggest.test.ts`.

Debounce via `ports.clock.setTimer` (800 ms); **generation counter**
(`let latest = 0; const mine = ++latest`); `cleared` owned here, in memory only;
never `ports.tabStore`; feature flag as a dep.

**Red tests**: 5 keystrokes ⇒ 1 request; an older answer ignored; `reset()`
discards; `{}` not an error; **flag off ⇒ zero requests**; **no `tabStore.set`**.

**DoD**: `npm test` green (fake clock).

---

## WU9 — marker, clear-all, live region, chip restructure

**Files**: `NewSessionPage.tsx`, `ui/kit/ModelBox.tsx`, `ui/kit/RepoBox.tsx`,
**`frontend/src/styles/app.css`** (corrected path — there is no `ui/styles/`), and
the existing `ui/kit/ModelBox.test.tsx` and `RepoBox.test.tsx`.

**`BranchBox` is deliberately NOT touched.** Branch is not a guessed field (A1),
so it never carries a marker, and `BranchBox.tsx:68` is already
`<span className="chip">` with an inner `<span className="muted">Branch</span>` —
there is no `<label>` to restructure. Editing it would be refactoring a control
outside this feature's scope.

**Deliverable**

- `Picker` and the provider chip move from `<label className="chip">` to `<span className="chip">` with the `<label>` inside and the marker as a sibling.
- Marker: plain-text "guessed" + `<button type="button" aria-label="Clear the guessed <field>">✕</button>`; `aria-describedby` only while marked.
- Slot kept in the DOM (`visibility: hidden` + `pointer-events: none`) while the flag is on.
- Live region rendered unconditionally, naming which fields changed; clear-all silent on the last guess; **a failed proposal says so at most once, briefly** (no dialog).
- `guessed` styling in `app.css`.

**Red tests** (a **new `NewSessionPage.test.tsx` is created here**, not in WU10 — the round-1 forward-reference): marker renders with an accessible name containing "guessed"; no marker on a no-op; clearing one restores and announces; clear-all removes the row; **the ✕ is never inside a `<label>`**; a failed proposal renders one brief notice.

**DoD**: `npm test` green; the three existing kit tests updated and green.

**Chip styling note** (round-2 warning): `.chip` itself lives in
`frontend/src/styles/seal.css:257` and is **never edited**. Only an additive
`guessed` rule goes in `app.css`, which is the file the project reserves for
additions.

---

## WU10 — page wiring (**the Done-when 8 red**)

**Files**: `NewSessionPage.tsx`, `NewSessionPage.test.tsx`.

- `touched` covers all four guessed fields; **the `NONE` branch marks `touched.agent`**.
- The ask effect is declared **after** the restoration effect; merges via `mergeGuesses` with the DOM-derived `skip` (`document.activeElement?.closest('.chip')`, `[aria-expanded="true"]`).
- No merge past `start` `idle`/`refused`.

**Red tests**

1. Typing a task description fills repo **and** agent **and** model from a scripted answer, all passing validation. — **fails against `main`**
2. A hand-changed field is untouched by a later answer.
3. Clearing restores the remembered value; no refill.
4. A guess arriving after Start alters nothing.
5. **Start is not delayed**: with a suggest call that never resolves, pressing Start still starts the session.
6. **Flag ON**: with `suggest` advertised, a marker appears (the inverse of WU8's off test — together they stop a dead feature passing).
7. Flag off ⇒ no marker, no live region, no `guessed` string in the DOM.
8. A guess does not move focus or the caret.
8a. **`why: "no-usable-provider"` is SILENT** (round-6 blocker 2): the page renders
    no marker, no live region and no `guessed` string — the baseline requires it to
    "behave exactly as it does today and say nothing", which is the *opposite* of
    test 9's brief notice. Two `why` values, two opposite UI requirements, both now
    pinned. (Done-when 5's third trigger, previously covered only server-side.)
8b. **The standing summary line** appears while a guess stands and disappears when
    the last is cleared or hand-changed.

**DoD**: `npm test` green; test 1 red against `main` for the right reason.

**Harness note**: `NewSessionPage.tsx` has no test file today. The `PortsProvider` + `LiveProvider` + fake-drafts harness is budgeted in WU9 and extended here.

**Two more tests here:**

- **WU10.9** — start a session **from a guess** and assert it starts exactly as it
  would from a hand-pick (constraint 3's "as safe as starting from a pick").
- **WU10.10** — a superseded ask is **aborted**: the store's `AbortController` is
  aborted when a newer ask starts and when `reset()` runs, asserted on the signal
  the fake ports recorded (the frozen Cost sentence's "cancelled", per WU6's
  `client.ts` change).

**Two round-2 completeness gaps closed here:**

- **The state that actually ships.** `gatewayFeatures` is a compile-time constant,
  so a real build always advertises `suggest`; a fresh install is therefore
  *flag-on, `not-configured`*. Test 7 covers only flag-off, which no production
  install can reach. Add a test in exactly that state: flag on, server answers
  `not-configured` ⇒ **no marker, no live region, no `guessed` string**, i.e.
  Done-when 5 holds in the state that ships.
- **End-to-end, not just the merge.** One integration-level test drives
  candidates → scripted decision answer → `mergeGuesses`, so Done-when 1's "when
  the history and the message support it" has a test and does not rest solely on
  the manual WU11.3 run.

---

## WU11 — verification and the human run

1. `make check` green; `hlint src/ test/` reports **no hints**.
2. **Rollback**: the change is additive — removing the route arm, its four declarations, the `expectedRouteCount` bump and the `"suggest"` feature string restores the old behaviour; `[decision]` absent ⇒ off, so an older binary reading a newer `config.toml` ignores the unknown table (the codec is `dioptional` per key).
3. **Human run** on a real `[decision]` config against local Ollama `nimble`: type a genuine task; confirm repo/agent/model guesses are *right*, not merely present; clear one and confirm it restores the remembered value; change one by hand and confirm no later guess overwrites it.
4. Record in *How this was verified* exactly what ran and what did not. "The tests pass" is not the same claim.
5. `self-reflect` → commit knowledge → `gh pr ready`.

---

## Done-when → test map

| Done-when | Named test |
| --- | --- |
| 1 fills repo/agent/model, values valid | WU10.1 |
| 2 below threshold untouched; both sides | WU4.4, WU4.5 |
| 3 clear restores; no refill | WU7.3, WU7.4, WU10.3 |
| 4 hand-change stops proposals | WU10.2 |
| 5 flag off ⇒ current behaviour | WU8 (off/zero requests), WU10.7, WU4.1, WU4.2, WU4.12, **and WU10's flag-on/`not-configured` test — the state that actually ships** |
| 6 Start unaffected (not delayed, not altered) | WU8 (reset), WU10.4, **WU10.5** |
| 7 never outside Seal's lists | WU1.2, WU3.4, WU3.4a, WU3.4b, WU4.6, WU4.10 |
| 8 `make check`; a red against main | WU10.1 + WU11.1 |

**Constraint 6** ("the message leaves only to the configured model, only while
on") is asserted by zero-call tests at **every** trigger: WU4.1 (no table),
WU4.2 (`enabled = false`), WU4.3 (over-cap), WU4.7 (no open fields), WU4.12 (no
usable provider), **WU4.13 (locked vault)**, WU4.17 (bad `open`).

**Constraint 5** ("no secrets leave") is asserted at both ends: WU3.4a (an
agent's `adSystem` never becomes criteria text), WU3.5/WU4.11 (a userinfo-bearing
repo URL is stripped and its token never appears), WU3.6 (no `smSystemOverride`
or transcript text in `recent`).

**Constraint 1** ("Start is never blocked or slowed") has two halves and both are
now named: WU10.5 (a never-resolving call, page still starts) and **WU4.24** (a
failing model call returns `200` with the fields untouched — never an error status
that could stall the form).

**Constraint 7** ("nothing new is persisted") is asserted by **WU4.28**, which was
missing from this map entirely until round 4.

**Constraints 2, 3 and 4** (round-5 finding 3 — these had no entry at all):

- **Constraint 2** ("never overrides a hand-set field") — WU7.2 (never overwrites
  `touched`), WU7.3 (`cleared` never refilled), WU10.2 (a hand-changed field is
  untouched by a later answer).
- **Constraint 3** ("never names something unusable") — WU3.4b (machines are exactly
  `selectables`), WU4.22 (a repo failing `validateRepoUrl`), **WU4.29** (an agent
  answer is checked against `adAgentDefs`, and a model answer against the provider's
  actual model set), and **WU10.9** — a session started *from* a guess, proving
  "as safe as starting from a pick".
- **Constraint 4** ("only picks from the supplied list") — WU1.2 (unknown key is a
  protocol error), WU3.4 (no candidate carries an invented value), WU4.6 (the key is
  never echoed).

---

## 11. Wiring checklist (all of it, in one place)

| # | File | Change | Unit |
| --- | --- | --- | --- |
| 1 | `seal-harness.cabal` | library `exposed-modules`: two new modules | WU1, WU3 |
| 2 | `seal-harness.cabal` | test-suite `other-modules`: three new specs | WU1, WU3, WU4 |
| 3 | `test/Main.hs` | import + entry per spec | WU1, WU3, WU4 |
| 4 | `src-gateway-types/…/Route.hs` | `RouteSessionSuggest`, `routeMeta` arm, `allRoutes` entry | WU4 |
| 5 | `src/Seal/Gateway/OpenApi.hs:79` | `openApiMeta` arm (**different file**) | WU4 |
| 6 | `test/Seal/Gateway/ApiRouteSpec.hs:17` | `expectedRouteCount` 93 → 94 | WU4 |
| 7 | `src/Seal/Gateway/API.hs` | dispatch arm **before** the captures | WU4 |
| 8 | `src/Seal/Gateway/Stream.hs:561` | `"suggest"` in `gatewayFeatures` | WU4 |
| 9 | `src/Seal/Gateway/Setup.hs` | `sdDecision` + `sdAskDecision` (both pure) + fail-closed stub | WU5 |
| 10 | `src/Seal/Command/Serve.hs:889` | build `DecisionRuntime` once (config + noProxy manager) | **WU5** |
| 11 | `test/Seal/Gateway/SetupApiSpec.hs:633` | hand-built literal gains both fields | **WU5** |
| 12 | `test/Seal/Config/TemplatesSpec.hs:332` | `sampleRuntimeConfig` gains `rcDecision` (third full literal) | **WU2** |
| 13 | `config/templates/config.toml` | document the `[decision]` keys (two coverage tests demand it) | **WU2** |
| 14 | `Seal/Gateway/API.hs` (dispatch arm) | build `SuggestInputs` from `listSessions` + `getUiState` + `adAgentDefs` + the machine registry + `vhList` presence | **WU4** |
| 14a | `Seal/Gateway/API.hs` (dispatch arm) | **`rrhList (adRepoRegistry deps)`** for registered repos (`API.hs:795`) | **WU4** |
| 15 | `Seal/Gateway/Setup.hs` + `Serve.hs` | the vault name for `key_name` is resolved where the client is built | **WU5** |

`.cabal` and `test/Main.hs` are merge hotspots: keep edits minimal, rebase first.

---

## 12. Risks

| Risk | Mitigung |
| --- | --- |
| WU9/WU10 page harness is larger than it looks | Budgeted as its own unit; logic lives in `core` |
| `.cabal` / `test/Main.hs` merge conflicts | Land them early, rebase before the PR |
| The human run needs a real decision model | WU11.3 names it; if unavailable, say so rather than implying it ran |
| A green suite proving nothing | The 6 and 10 pairs are deliberately inverse (flag on/off, zero-call/one-call) so neither can pass vacuously |
