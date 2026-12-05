# New-session field suggestions — Design (rev 5)

**Requirements**: `docs/superpowers/requirements/2026-12-04-new-session-suggestions-requirements.md`
(approved 2026-12-04, frozen; amendments A1-A3 recorded there). Every section
answers to that document.

**Branch**: `web/new-session-suggestions`

**Revision history.** Three review rounds ran against five reviewers; this header
previously lagged behind the text and is now accurate. One further round followed
the first build (A4, A5 below).

- **rev 2** — round 1: one decision-model call, always-200, generation counter,
  marker moved out of `<label>`, `state.recent` allow-list, SSRF rule.
- **rev 3** — round 2: `provider` dropped as a guessed field; the unimplementable
  credential-borrowing replaced by a dedicated `key_name`; the gate's
  contradictory semantics resolved; route wiring named.
- **rev 4** — Security round 2: userinfo stripped from every outbound repo string
  (a real credential-leak path); proxy-free manager.
- **rev 5** — round 3: the `effective()` seam, `EffectiveCtx` completed, `::`
  filtering given a producer, `cleared` ownership settled.
- **rev 6** — after the first build ran: the unguessed marker stops reserving width
  (A4), and the form, its files and the suggestion store move out of the page so a
  visit to another tab keeps them (A5). Both were reported by the operator against
  the running build.

Every blocker raised is either fixed here or recorded in the last section as
declined, with a reason. Facts marked "verified" were checked against the tree,
not taken from a reviewer's report.

---

## 1. What the requirements force, and the operator amendments

Five decisions set the architecture:

1. Fields are **filled in place**, marked, clearable (→ per-field provenance state).
2. The proposer is a **decision model** returning probabilities over a supplied
   option list (→ a new client; the request shape is `state` + `questions`).
3. Re-propose as the message changes, **gate on probability**.
4. Learn from existing records only (→ the corpus already exists).
5. A **gateway route** (→ `POST /api/sessions/suggest`, server validates).

Amendments agreed during review (all operator-approved):

- **A1 — branch is not guessed in v1.** Guessed fields are **repository, agent,
  model, machine**. Branch stays a manual pick.
- **A2 — exactly one decision-model call per proposal.** Because a decision model
  answers a request's questions *in parallel*, a dependent field costs a second
  round-trip. Dropping branch removes the repo→branch dependency; `model` is
  asked as a **flat `provider::model` candidate list** so it needs no provider
  answer. This restores the requirements' "one small decision-model call". There is
  consequently **no separate `provider` guess**: a model candidate names its
  provider, and the page has no `setProvider` to write one (§8.1).
- **A3 — precedence is: hand-set > guess > remembered > Seal default.** Clearing a
  guess restores the **remembered** value (`ui_state.last_options` /
  `restoredModel`) — not empty.

Amendments agreed by the operator after the first build ran (2026-12-05):

- **A4 — an unguessed field's marker takes no space** (supersedes §8.4's reserved
  width and its ban on `display: none`). The marker sits after each picker's
  chevron, so a reserved-width slot left a visible gap to the right of *every*
  dropdown — about 65 px on the Agent picker — which read as a missing control and
  stopped the dropdowns lining up with the rest of the composer. The marker is now
  `display: none` until it is marked, and the layout is exactly what it was before
  the feature whenever a field holds no guess. The two properties reserved width
  was there for still hold: the marker is **rendered** from the first paint (so a
  guess arriving cannot remount the control beside it), and the ✕ is
  `tabIndex={-1}` while unmarked (so nothing steals a tab stop). Reserved width was
  never what kept it out of the tab order — `tabIndex` was. Cost: a marked field's
  chip grows by the marker's own width at the moment of the guess. That is the
  intended reading — the field visibly gains a marking — and it happens once, on
  the same settle that fills the field.
- **A5 — the New session form outlives the page.** The page is unmounted on every
  route change, so the form lived in `useState` and was lost the moment a person
  looked at another tab: the message survived (a draft, kept in the tab's storage)
  but the repository, agent, model, branch, machine, the attached files and every
  guess did not — and coming back asked the decision model the same question
  again. The form, its attachments and the suggestion store now live in
  `core/sessions/newSession.ts`, one instance per `Ports`, as
  `attachmentLimits` already is. A suggestion is keyed on the message alone, so
  revisiting with the message unchanged reuses the standing answer instead of
  spending a second call; `reset()` (a session was started) is what makes the next
  visit a first visit. §8.3's page-local `useState` list and §8.2's "the page asks
  on every mount" assumption are superseded.

Two structural consequences:

- **The model never emits a value we did not offer it.** A `choice` answer is an
  option *key* we minted; the wire value is re-derived from the candidate record.
  Requirement 7 and constraint 3 hold by construction. This is the design's
  central property.
- **Candidate lists are the contract.** Option counts are small (Ollama's
  `choice` caps at 26). If the right answer is not in the list the feature
  silently does nothing, so §6's ranking is load-bearing.

---

## 2. Overview

```
NewSessionPage (React)
  │  message settles (debounce ~800 ms, ≥4 words); skipped entirely when the
  │  `suggest` feature flag is off
  ▼
core/sessions/suggest.ts ── POST /api/sessions/suggest ──▶ Seal.Gateway.API
   (pure merge + store)                                     │  (dispatch arm only)
                                                            ▼
                                                   Seal.Gateway.Suggest
                                                     ├── candidates (§6) ← repos, sessions,
                                                     │    agents, provider names, machines, ui_state
                                                     ├── Seal.Providers.Decision (§3)
                                                     └── validate + threshold (§7)
```

Nothing new is written to disk.

---

## 3. The decision model

### 3.1 What it is

A *System One* / decision model answers typed questions about a `state` and
returns a probability per allowed answer in one forward pass. Shared request
shape: TypeSafe's Jev (hosted, via OpenRouter as `typesafe/jev-1.13`), Ollama ≥
0.35 (`/v1/systemone`; `nimble` 9B Apache-2.0, `d1` 3B, `tev1` 4B), vLLM ≥ 0.32,
llama.cpp.

```json
{ "model": "nimble",
  "state": { "message": "…",
             "recent": [ { "repo": "acme/widgets", "agent": "coder",
                           "provider": "anthropic", "model": "claude-sonnet-4",
                           "machine": "local" } ] },
  "questions": {
    "repo":  { "type": "choice", "instructions": "…", "criteria": { "r0": "acme/widgets", "r1": "…" } },
    "agent": { "type": "choice", "instructions": "…", "criteria": { "a0": "…" } },
    "model": { "type": "choice", "instructions": "…", "criteria": { "m0": "anthropic::claude-sonnet-4" } },
    "machine": { "type": "choice", "instructions": "…", "criteria": { "x0": "local" } } } }
```

```json
{ "answers": {
    "repo": { "type": "choice", "choice": "r0",
              "probabilities": { "r0": 0.82, "r1": 0.11 }, "confidence": 0.71 } } }
```

`confidence` is *not* P(correct); the design gates on the per-option
`probabilities` value (decision 3).

### 3.2 `state.recent` is a closed allow-list (Security B5)

`recent` is built **only** from `SessionMeta` fields `smRepoUrl`, `smAgent`,
`smProvider`, `smModel`, `smMachine`, for the last *N* sessions (default 10).

It **explicitly excludes** `smSystemOverride` (an ad-hoc prompt that may contain
pasted secrets), `smDescription`, `smId`, `smParent`, `smBranchFrom`, and every
transcript or entry. Otherwise a message from a previous session — possibly pasted
credentials — would leave the process, violating constraint 5 in spirit.

A test asserts that a session with a distinctive `smSystemOverride` produces a
request body containing neither that string nor any transcript text.

### 3.3 New module: `Seal.Providers.Decision`

Not a `Provider` instance. The reason is structural, not aesthetic: `Provider` is
keyed to `Message` / `CompletionRequest` / `CompletionResponse`, and `SomeProvider`
(`Class.hs:355`) is the existential dispatch behind `completeSome` / `listSome`
(`Registry.hs`). Admitting a decision model would put a type into that dispatch
that structurally cannot complete. (Fail-closed defaults do exist for
`streamComplete`, `supportsImages`, `modelListAsksProvider`, `checkKey`; the
argument above is the one that holds.)

```haskell
newtype QuestionKey = QuestionKey Text   -- ^ [a-z0-9_-]{1,16}, minted by us
newtype OptionKey   = OptionKey Text     -- ^ [a-z0-9_-]{1,16}, minted by us (r0, r1, …)

data Question = ChoiceQ !QuestionKey !Text ![(OptionKey, Text)]
  deriving stock (Eq, Show)   -- ChoiceQ only in v1

data Answer = ChosenOption !OptionKey !(Map OptionKey Double) !(Maybe Double)
  deriving stock (Eq, Show)

data DecisionError
  = DecisionNotConfigured | DecisionUnreachable | DecisionRefused
  | DecisionUnreadable
  deriving stock (Eq, Show)   -- a closed enum; never remote text (see §9)

data DecisionClient = DecisionClient
  { dcBaseUrl :: !Text, dcModel :: !Text
  , dcManager :: !Manager
  , dcDeadlineMicro :: !Int }        -- ^ 5_000_000 in production; small in tests
  -- No credential field and no `Show` instance. Every provider in this repo scopes
  -- its key to one continuation (`Ollama.hs:613-617:
  -- withApiKey key (k . ollamaHeaders . Just)`); holding it in a record would break
  -- that discipline for no gain. The key is read at the call site (§3.4) and used
  -- inside the same continuation that builds the header.

-- The key is an ARGUMENT, never a field: one call, one continuation.
askDecision :: DecisionClient -> Maybe ApiKey -> Value -> [Question]
            -> IO (Either DecisionError (Map QuestionKey Answer))
```

Details that the round-1 review required:

- **A pure request builder** `mkDecisionRequest :: Text -> Value -> [Question] -> Value`
  is exported so the wire shape and the model field are unit-testable with no
  socket (mirrors `encodeRequest` in `OpenRouter.hs`).
- **Timeout is per-request** `responseTimeoutMicro 5_000_000`, not the shared
  manager's timeout (the shared manager is chat-tuned; see `Ollama.hs:59`).
- **Transport copies `Ollama.hs:74-87`** — `Manager`, `baseUrl`, `Maybe ApiKey` —
  because that is exactly the "local, no key" case. Not `OpenRouter`, which always
  has a key.
- **`OptionKey` and `QuestionKey` are minted server-side** (`r0`, `r1`, …) and
  charset-constrained, so a key can never coincide with display text and no
  implementation can "match by description" (Security S-6).
- **Response decoding is strict and closed**; an unknown key, a non-string, an
  out-of-range probability or a missing `choice` is `DecisionUnreadable`. This is
  the anti-injection boundary.
- **Nothing from the remote response is ever `show`n** — not an Aeson
  `ParseError` (it embeds a snippet of the body), not the body, not a field name.

### 3.4 Configuration

New `[decision]` table, mirroring the existing `Maybe XConfig` +
`Toml.dioptional (Toml.table …)` + all-`Maybe`-fields idiom (`File.hs:115-117,
276-282, 496-498, 597`):

```toml
[decision]
enabled   = true
base_url  = "http://localhost:11434/v1"   # Ollama ≥ 0.35 — needs no key
model     = "nimble"
key_name  = "seal-decision"               # optional; a vault entry, only for a hosted endpoint
threshold = 0.6
```

**There is no `provider` borrowing.** Round 2 proposed borrowing a configured
provider's credential; that is unimplementable. Verified: `Provider` exposes only
`complete`, `listModels`, `supportsImages`, `modelListAsksProvider` and `checkKey`
(`Class.hs:303-320`) — **no credential accessor** — so `sdResolveProvider`'s
`SomeProvider` cannot yield a key. The earlier "borrow it" plan had no source.

Instead a hosted decision endpoint gets its **own** vault entry, named by
`key_name`, read at the dispatch site exactly as the provider clients read theirs
(the value is scoped to one continuation, never stored in a record). A local
Ollama needs none. This is strictly safer than borrowing: the secret reaches
exactly one origin, chosen by the key's owner, so the "credential follows a
rewritten host" hazard disappears rather than being guarded against.

- `threshold :: Maybe Double`, clamped to `[0, 1]`, default `0.6`.
- **Resolution is one pure function** beside `retrievalMaxScanBytes`
  (`File.hs:899`): `resolveDecision :: RuntimeConfig -> Maybe DecisionConfig`.
  Absent table, `enabled = false`, **or no `base_url`** ⇒ `Nothing` ⇒ feature off.
  A half-configuration must not half-work.
- **`base_url` is never inherited from a provider record** (Security S-3). It
  comes from `[decision]` alone. This matters because `pcBaseUrl` is web-writable
  from a request body (`API.hs:4667`, `:4781`, verified) — a fallback would let
  the browser choose where the user's message text is sent.
- Config is read **per request** (like `sdResolveProvider`). There is no boot-time
  latch and therefore **no "log once at boot"** for a low threshold; the round-1
  draft promised both, which is unsatisfiable without an IORef. Instead the
  resolved `host:port` is logged once at boot (Security S-9) and nothing else is.

---

## 4. The route: `POST /api/sessions/suggest`

A plain `dispatchApi` arm — **not an opcode**, not in the ISA registry, not
agent-reachable, no write route. The origin guard applies centrally to every POST.

Request:

```json
{ "message": "add a retry to the cron parser and cover it with tests",
  "open": ["repo", "model", "agent", "machine"],
  "known": { "repo": "acme/widgets" } }
```

- `message` — read with the bounded body reader (`collectBodyLimited`), capped at
  8 000 chars. Over the cap ⇒ nothing suggested, `skipped.reason =
  "message-too-long"`.
- `open` — the fields the client will still accept a guess for. The server never
  proposes into a field not listed. An unrecognised name is a protocol error
  (whole request answers `{}`), not silently ignored.
- `known` — `Partial<Record<Guessable, string>>`; narrows candidates. Never echoed.

**The response is always `200`** — never `204`. Round 1 used `204` while putting
`skipped` in the body, and a `204` has no body, so the reasons were unobservable
(PM B3 / CTO B3 — a genuine self-contradiction).

```json
{ "suggestions": { "repo": { "value": "acme/widgets", "probability": 0.82 } },
  "skipped": { "machine": "only-one-machine" } }
```

`skipped.reason` is a **closed enum of Seal-authored constants** (§9):
The reasons live at **two scopes**, and round 2 conflated them:

```json
{ "suggestions": {},
  "skipped": { "repo": "below-threshold" },     // per field
  "why": "no-open-fields" }                     // whole request, when nothing was asked
```

- **per field** (only ever these): `below-threshold`, `only-one-machine`,
  `no-control` (the agent file is in use, §8.1), `invalid-candidate` (§7's
  belt-and-braces rejection).
- **whole request** (`why`, present only when `suggestions` is empty):
  `not-configured`, `message-too-long`, `no-open-fields`, `unreadable`,
  `no-usable-provider`, `bad-open`.
  (`in-flight` is gone: with newest-wins the arriving request always cancels and
  proceeds, so no request can ever return it — an arm that can never fire is not
  worth an enum member. See §4.1.)

`stale` and `asked_for` are also gone: the first named the same condition twice, the
second echoed the client's own input and nothing read it.
The offending option key is **never** echoed.

### 4.1 Single-flight and throttle

The debounce lives in the browser. A buggy client can bypass it, and that is
accepted: the route **has no server-side gate at all**, and neither does anything
else:

- **Cancellation lives in the client, where "a newer one starts" is observed.**
  Three mechanisms were specified and each was proven unworkable by plan review:
  an `MVar` slot (`tryTakeMVar` exposes a stored owner only when full, so the
  claim consumes the record the loser compares against), a `TVar` of
  `(generation, Async)` (`cancel` is IO and cannot run inside the `atomically` that
  allocates the generation and stores the handle; splitting the steps lets an older
  request overwrite and cancel a newer one), and any handle on `SetupDeps`
  (`stubSetupDeps` is a **pure** top-level value, so a pure value cannot allocate a
  `TVar`). The server therefore simply answers every request it receives.
- **Cancellation is real, not just discarding.** `withDeadline`
  (`core/api/client.ts:68-82`) already owns an `AbortController`; it gains an
  optional caller-supplied `signal` linked to its own. The suggest store keeps one
  controller per ask and aborts the previous when a newer ask starts or `reset()`
  runs, so "**cancelled** when a newer one starts or Start is pressed" is an actual
  abort rather than a late answer ignored.
- **What still bounds the cost**: the client's 800 ms debounce (§8.2), its
  generation counter (which discards a superseded answer), a 5 s deadline per call,
  and Start cancelling by `reset()`. Worst case is one small call per settled
  message — the frozen Cost sentence's own claim.
- **`sdDecision :: Maybe DecisionRuntime` and `sdAskDecision` are both pure values**,
  not a handle: a `Maybe` of a record and a function. `DecisionRuntime` (base URL,
  model, a proxy-free `Manager`) is built **once in `Serve.hs`**, since its inputs
  are startup config and the manager must own a connection pool; the vault key is
  read **per request** in the dispatch arm and passed as an argument. `stubSetupDeps`
  stays a pure CAF and fails closed.
- **No cache and no token bucket either**, for the same reason: the baseline asks
  for no caching and no rate limit beyond "settle first, cancel when a newer one
  starts", and both would have added machinery and test timing dependence.
- **The corpora are read per request**, not from a TTL snapshot: `listSessions`,
  `getUiState`, `adAgentDefs` and the machine registry are gathered at the dispatch
  site into a `SuggestInputs` record. That is what `handleProviderTest` already does
  with config and the vault handle, and it keeps `Suggest` pure over its inputs.
- The gate is **threaded from the dispatch site**, not a second `unsafePerformIO`
  global.

---

## 5. Candidate assembly

| Field | Source | Cap |
| --- | --- | --- |
| repository | `RepoRegistryHandle` (registered) ⊕ `ui_state.repo_history` ⊕ distinct `smRepoUrl` from `listSessions` | 24 |
| agent | `adAgentDefs` ∪ a synthetic `none` | 20 |
| model | flat `provider::model`: each usable provider's `defaultModel` ⊕ `providerModels` ⊕ `usCustomModels` ⊕ listed models | 26 |
| machine | `selectables reg` (`Config/Machines.hs:246`; a machine in `regRejected` is never offered) | 12 |

**Every candidate string is scrubbed before it can become an option label.**
Verified hole: `POST /api/ui/repos` performs **no validation** — `handleUiRepoAdd`
(`API.hs:3583-3589`) calls `addRepoHistory` with the raw body — and
`validateRepoUrl` (`Ops/Repo.hs:184-193`) checks only the scheme and shell
metacharacters, so `https://user:token@host/repo` is stored verbatim and **passes**
validation. Sent as a `choice` criteria label, that puts a credential on the wire to
a hosted endpoint: a direct constraint-5 violation.

So candidacy applies `stripUserinfo` to every repo URL, from all three sources,
before it is offered, and §7 rejects any candidate that still carries userinfo.
(`SourceControl/Repo.hs:432-433`'s `normalizeRepoUrl` already strips a `user@`
prefix; the `repo_history` path simply never used it.)

The same discipline covers the other user-typed strings: an **agent's criteria text
is its id/label only, never `adSystem`** (a prompt may contain pasted secrets), and
`smAgentName` (which may be an uploaded *filename*) stays out of the payload. A
candidate model id containing `::`, or a provider label containing `::`, is dropped
by the builder (§8.1) rather than parsed apart later.
There is no `provider` row: the provider is the prefix of a model candidate. The
set of providers that contribute models is the **usable** set — configured names
(`Registry.hs`) with Ollama readiness from `seOllamaReadiness` excluding
`not-installed`.

Two earlier errors corrected here:

- **`usableProviders` does not exist in Haskell** (verified: it is a frontend
  helper in `core/sessions/modelBox.ts`). Round 1 cited it as a server-side source.
- Round 2 said credentials are not checked per request because that would be "vault
  IO on the same handler path as Start, against constraint 1". **That reason was
  wrong**: the suggest POST is its own request on its own Warp thread and does not
  sit on the Start path. But a provider that is configured without a key *is*
  unusable, and constraint 3 forbids proposing something unusable — so candidacy
  checks **key presence only**, by name (`vhList`-style, no bytes leave the
  process, no network), and never resolves a working provider.
- The flat model list is trimmed **after** provider ranking, so a late provider is
  not systematically starved (cap 26, matching Ollama's `choice` limit).

Corpora (`listSessions` + `repo_history` + agent defs + the machine registry) are
gathered at the **dispatch site** into a `SuggestInputs` record, per request. No
snapshot and no TTL: they are ordinary handler reads, as `handleProviderTest`
already does, and the single-in-flight gate keeps them off the per-keystroke path.

---

## 6. Ranking and trimming

Pure and deterministic:

```
score = 3.0 × recencyRank          -- position in session/history, normalised
      + 2.0 × tokenOverlap        -- message tokens ∩ the candidate's own text
      + 1.0 × isRegistered        -- registered repo / default agent / default provider
```

Round 1 also had a `lastUsedTogether` term; it is **dropped** — the most expensive
term, and no requirement needs it (PM, CTO agreed). Ties break on source order
(registered before history, most recent first), so identical inputs give an
identical list.

This is the "learn from existing records" half of the requirement, and it is
deliberately a *ranker*, not a model: it narrows ~200 candidates to ≤26 before any
model call, so the option budget is never why the right answer is missing.

---

## 7. Validation and the threshold

Two gates, in order, server-side:

1. **Structural** — the answer's `OptionKey` must be one we supplied. An unknown
   key is a protocol error (`DecisionUnreadable`), not a filtered value.
2. **Probability** — `probabilities[key] >= threshold` (inclusive; a test pins
   `p == threshold` ⇒ present).

Then the value is taken **from the candidate record**, never from answer text.

**There is no provider/model conflict rule, because there is no separate provider
guess.** A `model` answer is a flat `provider::model` key, so it always carries its
provider. A separate `provider` question would be both circular ("a model must be
a member of the provider's option set", when the model answer already names one)
and unwritable: the page has no `setProvider` (§8.1), and a provider is only ever
set as part of an atomic `setModel({provider, model})`.

So the `model` suggestion is the whole of the provider/model decision, and it
matches `startChoice`'s own semantics (`core/sessions/choices.ts`), where a chosen
model overwrites the provider.

Finally, belt-and-braces before responding:

- a repo URL must pass `validateRepoUrl` **and** carry no userinfo (that function
  accepts `https://user:token@host/repo`, so it is not enough on its own — §5),
  an agent id `mkAgentDefId`, a machine
  name must be in the resolved registry, and a model must be in the flat option
  set. Branch is not guessed, so `mkBranchName` is not involved.
- a value failing any check is dropped and recorded in `skipped`.

Note this is **not** vacuous even though option keys make unknown values
impossible: a *candidate* can be bad — e.g. a `repo_history` entry typed months ago
that no longer passes `validateRepoUrl`. That is the test at §11.

---

## 8. Frontend

### 8.1 `core/sessions/suggest.ts` (new; pure merge + one store)

Round 1 cited `FormValues` / `FieldSet` / `Touched` without defining them. The page
actually holds five independent `useState`s plus a `touched` ref covering only two
of them. Defined:

```ts
export type Guessable = 'repo' | 'agent' | 'model' | 'machine'

/** Exactly the page's own state, named. */
export type FormValues = {
  repo: string                      // '' = no repository
  agentId: string | null            // null = Seal's default / the repository's agent
  noAgent: boolean                  // true = "None", the only way to run without one
  model: { provider: string; model: string } | null
  machine: string | null
}

// `provider` is deliberately NOT here. Verified: the page has no `setProvider`
// — `provider` is derived at NewSessionPage.tsx:328 as
// `startChoice(agents, chosenAgent, model).provider ?? defaultProvider`, and
// ModelBox keeps its own internal `waiting` provider (ModelBox.tsx:30-31) while
// a provider is chosen but no model yet. A field that cannot be written cannot
// be guessed into, so a provider guess is applied ONLY as part of an atomic
// setModel({ provider, model }), because a winning model key always carries its
// provider (§7). There is no separate provider guess to reconcile.

/** The remembered baseline (ui_state.last_options + restoredModel), per field. */
export type Baseline = {
  repo?: string
  // null = the baseline is "Seal's default agent, or the repository's own";
  // clearing restores this and leaves `noAgent` at false (§8.1 wire rules).
  agent?: string | null
  model?: { provider: string; model: string } | null  // restoredModel's own type
  machine?: string | null
}
// Typed per field, not Record<Guessable, string>, because a baseline `model` is a
// ModelOption — `string` cannot hold it, and clearing a model guess must restore
// exactly what `restoredModel` would have produced.

export type Guess = { value: string; probability: number }
export type Suggestions = Partial<Record<Guessable, Guess>>
export type Touched = Partial<Record<Guessable, true>>   // set by the page's own setters
export type Cleared = Partial<Record<Guessable, true>>   // set by a clear

export function worthAsking(text: string): boolean          // !isCommand && words >= 4
export function openFields(v: FormValues, t: Touched, c: Cleared,
                           shown: { machine: boolean; agentFile: boolean }): Guessable[]
export function mergeGuesses(v: FormValues, b: Baseline, s: Suggestions, t: Touched,
                             c: Cleared, ctx: EffectiveCtx,
                             skip: ReadonlySet<Guessable>,   // guard 3: focused/open
                             ): { values: FormValues; guessed: Set<Guessable> }
// `cleared` is owned by the store (§8.2), not by the page: one place that can
// answer "has this field been cleared?", one place the "never written to
// ports.tabStore" test can point at, and the page stays a rendering of it.
// createSuggestions exposes clear(g) and clearAll().

// WHO MERGES. `mergeGuesses` is called from the PAGE EFFECT (§8.3), not from the
// store: it needs EffectiveCtx and the DOM-derived `skip` set, and it writes the
// page's own useState values. Guards 1 and 2 (generation, premise) live in the
// store because they are answer-lifetime facts; guards 3, 4 and 5 (focused/open,
// past-Start, post-restoration) are properties of the moment of application, so
// they are parameters to the single merge call. One caller, no layer ambiguity.

/** What each field is *effectively* set to, which is not its state value. */
export type EffectiveCtx = {
  agents: readonly Agent[]
  picker: MachinePicker
  hasRepo: boolean
  /** `repoAgent` depends on it, and the Agent picker renders NONE when true —
   *  so `effective('agent')` cannot be computed without it. */
  noAgent: boolean
  defaultProvider: string | null
  defaultAgentId: string | null
  /** The model box's own facts (`ModelFacts`: providers, options, typedBefore,
   *  loading), because `model: null` means "the agent's model, else the
   *  default's" — `defaultModelText(...)`, which cannot be computed from the
   *  fields above. Without it the model arm of `effective` is unimplementable. */
  modelFacts: ModelFacts
}

/** The effective value in the GUESS's encoding, so the comparison is same-unit:
 *  `model` returns "provider::model", not a ModelOption. */
export function effective(g: Guessable, v: FormValues, ctx: EffectiveCtx): string | null
```
**Why `effective` exists.** A field's *displayed and sent* value is not its state
value, and comparing a guess against the raw field would both mark no-ops and
change behaviour:

- `agentId: null` means "Seal's default **or the repository's own agent**"
  (`NewSessionPage.tsx:299`: `repoAgent = hasRepo && chosenAgent === null &&
  noAgent !== true`). A guess of the default agent *id* would pin `agent: 'coder'`
  and **silently disable the repository's own agent** — an invisible behaviour
  change with a marker claiming it was merely a guess.
- `chosenMachine` returns `null` when nothing was chosen, the picker is not shown,
  or the choice is no longer in `names` (`core/machines/picker.ts:20-21`) — **not**
  "when the choice is the default". So `effective('machine')` is
  `chosenMachine(picker, machineChoice) ?? picker.defaultName`: guessing the default
  must not write `'local'` where nothing would otherwise be sent, and must not be
  marked.
- `model: null` means "the agent's model, else the default's" (`defaultModelText`).

So the no-op test is `guess === effective(field, …)`, not `guess === field`. When
they are equal the field is left alone, unmarked, and **no explicit value is added
to the start payload**. Tested: guessing the currently displayed agent yields no
marker *and* no explicit `agent` in the payload the page would send.

Precedence lives **entirely** in `mergeGuesses`, which is total and pure:

| state of the field | result |
| --- | --- |
| in `touched` | unchanged |
| in `cleared` | unchanged (never re-filled) |
| a guess clears the threshold | guess value, marked |
| guess equals the field's current effective value | unchanged, **not** marked (no no-op markers) |
| otherwise | unchanged |

`clearGuess` restores the **baseline** value (amendment A3) where a baseline
exists, and otherwise **empty / Seal's default**. Which applies is per field:
`last_options` records only provider, model, repo and typed models, so `agent` and
`machine` have **no** baseline and restore to empty (`null`) — not to "nothing
happened". One assertion per case pins it.

**A model supplied by a repository's own agent is marked, not treated as a no-op.**
When a repo's `.agents/agents.md` names the model, that effective value is decided
server-side and the client cannot compute it, so the guess is applied and marked.
That is the honest answer, and the symmetric case to the `agent` pin.

`worthAsking` reuses `isCommand` from `core/drafts/drafts.ts` (single source for
"the gateway would run this as a command") and requires ≥ 4 words, with tests at
3 → false and 4 → true.
**Why four and not three:** the frozen text says "a few words", and a three-word
message ("fix flaky test") leaves a decision model too little context to beat the
remembered baseline — proposing on it would fill fields at random. Recorded as a
deliberate product choice so it is not later "fixed" by someone who reads the
boundary as an accident.

**`openFields` drops a field with no markable control.** The same rule covers both
cases:

- `machine` when `machinePicker().shown` is false;
- `agent` when an agent file is in use (`fileUsed`), because the Agent `Picker` is
  then `disabled` and its value renders `''` (`NewSessionPage.tsx:355-360`) — a
  guess would put a marker and a clear button beside a control reading "The agent
  file", i.e. an invisible mark that appears to do nothing.

**Wire → state rules.**

- A `model` suggestion's wire value is `provider::model` (§7). It splits at the
  **first** `::`. That is unambiguous because the **candidate builder filters**
  (§5): a model id, or a provider name, containing `::` is dropped before it can be
  offered. Round 3 asserted this without naming a producer, which was a real gap —
  `usCustomModels` is user-typed, so `foo::bar` is reachable today. WU3 carries the
  QuickCheck *"no emitted model candidate's wire key contains more than one `::`"*.
- A `model` guess therefore always applies as `{ provider, model }` atomically.
  The provider half is not a separate guess, and §8.4 marks only the model chip.
- `agent` is one guess over two page states: setting it sets `agentId` and
  `noAgent = false`; clearing it restores the baseline `agentId` (or `null`) and
  leaves `noAgent` at `false` — "Seal's default", never "None".

Which `core/api` module hosts the POST: **`core/api/suggest.ts`** — oxlint confines
`ports.http` to `core/api`.

### 8.2 The store `createSuggestions`

- **Debounce** via `ports.clock.setTimer` (default 800 ms).
- **Cancellation via a generation counter**, not `AbortController`: `request`,
  `requestFile` and `upload` take `Omit<HttpRequest,'signal'>` and `withDeadline`
  (`client.ts:68`) owns the controller (verified). The repo's idiom is
  `let latest = 0; const mine = ++latest` (`sessions/branches.ts`, `start.ts`,
  `resources/resource.ts`). The test asserts *"an answer for an older ask is
  ignored"*, not "a signal was aborted".
- **Apply-time guards**, each a way the page could otherwise change a field in use:
  1. discard an answer whose `mine !== latest`;
  2. drop a guess whose premise changed since the ask (for `model`, the flat
     candidate list is premise-free, but a provider that has since become
     unusable still invalidates it);
  3. skip a field whose control is focused or has an open listbox (a guess landing
     there replaces the rows under the pointer). **Mechanism:** this guard runs in
     the page effect, not in the store, because `ModelBox` keeps `open`/`editing`/
     `waiting` in its own internal `useState` (`ModelBox.tsx:30-38`) and the store
     cannot see them. The effect reads
     `document.activeElement?.closest('.chip')` plus any `[aria-expanded="true"]`
     inside it, and passes the resulting field set to `mergeGuesses`. Without a
     DOM source the guard would be unimplementable and its test unwritable;
  4. never merge once `start` is past `idle`/`refused`;
  5. a guess must not fight the restoration effect — asking is gated on `ready`,
     so `restoredModel` has already run. This holds only if the ask effect is
     declared **after** the restoration effect; pin that ordering with a test
     rather than relying on `ready` alone.
- A response of `{}` is `{ ok: true }`, never an error. The round-1 draft would have
  thrown `DecodeError` on an empty body and surfaced a failure that the
  requirements forbid.
- **The feature flag is checked before asking**: `useFeature('suggest')`
  (`ui/bind/live.tsx:19`, already used as `useFeature('fork')` in
  `SessionPage.tsx:82`). With the flag off the page makes **zero** requests, which
  is what makes Done-when 5 assertable.

  **Honest caveat:** `gatewayFeatures` is a compile-time constant
  (`Stream.hs:561`) and this change adds `"suggest"` to it unconditionally, so in a
  production build the flag is always on. "Off" therefore means *the server answers
  "not configured"* — which is the state a fresh install is in — not "the flag is
  absent". The zero-request assertion is therefore a component test that stubs the
  features list; it proves the page's behaviour, not that a production install can
  ever be flag-off. Stated here so WU9's red does not look like it proves more than
  it does.

### 8.3 Page changes

- ~~Extend the `touched` ref to all four guessed fields (`repo`, `agent`, `model`,
  `machine`).~~ **Superseded by A5:** the whole form, `touched` included, now lives
  in `core/sessions/newSession.ts` rather than in page-local state, because the page
  is unmounted on every route change. `touched` is still plain data read inside the
  merge effect, so the round-1 "no render-path mirror" decision stands.
- **The Agent picker's `NONE` branch marks `touched.agent` too.** `noAgent` is a
  distinct hand-set state (the picker renders `NONE` and `setupFor` honours it), and
  today neither `setNoAgent` nor `setAgentId` marks anything — so "None" would be
  the one hand-set state a guess could overwrite. Both branches go through one
  setter that marks it.
- One effect calls `suggestions.ask(...)`. It runs on each visit, but the store
  answers nothing for a message whose answer already stands (A5), so a revisit
  costs no decision-model call.
`cleared` is owned by the store (§8.1), not the page; it is in-memory only and is
**never** written to `ports.tabStore`. The assertion for that lives in the store
test (§11), which is the only place that can observe it.

### 8.4 The marker

The marker **cannot** live inside two of the four controls. Verified:
`NewSessionPage.tsx:46-52` (`Picker`) and `ModelBox.tsx:91-98` (provider chip) are
`<label className="chip">`; a `<button>` inside a `<label>` is invalid content and
would activate the labelled `<select>`. `RepoBox.tsx:70` and `ModelBox.tsx:99` are
`<span className="chip">` and can host it.

So: `Picker` and the provider chip are restructured to a `<span className="chip">`
wrapper with the marker as a sibling of the `<label>`.

```
<span className="chip">
  <label>…<select/></label>
  <span className="muted">guessed</span>
  <button type="button" aria-label="Clear the guessed agent">✕</button>
</span>
```

- "guessed" is **plain text**; the button's visible content is ✕. The accessible
  name contains the visible label text (WCAG 2.5.3) and a voice user can say what
  they see.
- The button is `type="button"`. There is no `<form>` here today, but relying on
  that is an accident waiting to happen.
- Each marked control carries `aria-describedby` pointing at its marker span, so
  the "guessed" marking is discoverable when a person tabs back to the field
  later — not only in the moment it was announced.
- The summary line is an **unconditionally rendered** live region whose text names
  *which* fields changed ("Repository guessed: acme/widgets. Model guessed:
  claude-sonnet-4."), announced once per settle and only for values that actually
  changed — not once per field.
- **The marker is hidden with `display: none` while the field holds no guess**
  (amendment A4, below). It is still *rendered* whenever `useFeature('suggest')` is
  on — never inserted on the first guess — so a guess arriving never remounts the
  control beside it; it simply stops being hidden. `aria-describedby` is present
  only while the field is actually marked, so the unguessed state never carries a
  dangling reference. The ✕ keeps `tabIndex={-1}` and a hidden marker `aria-hidden`,
  so an unmarked marker is unreachable whether or not it takes up room.
  (Done-when 5).
- Clear-all is an inline text button in the summary row, labelled
  "Clear all guesses" — no dialog (constraints), and it sits where the summary
  already is, so no separate width budget is needed.
- **Clear-all is silent.** The frozen requirements say "Once every guess is
  cleared or changed, the line says nothing more", so clearing the last guess
  removes the row rather than announcing it. Clearing *one* guess does speak, via
  the live region, naming the value it restored (which under A3 is a real,
  different value — a remembered one), so a destructive-looking action stays
  legible.
- The requirements' standing sentence ("Guessed from your message and the sessions
  you have run.") renders in that same summary row whenever at least one guess
  stands, and disappears with the last guess. The live region carries the
  field-specific sentence; the standing line is the static hint.

---

## 9. Security

| Threat | Mitigation | Constraint |
| --- | --- | --- |
| Message leaks somewhere new | Off by default; `useFeature` gate ⇒ zero requests when off | 6 |
| Hostile endpoint injects a value | Answers select minted option keys; wire value read from the candidate record; repo/agent/machine/model re-validated | 3, 4 |
| Endpoint text reaches the UI | `skipped.reason` and `DecisionError` are closed enums; no `show` of a `ParseError`; `skipped` asserted absent from the DOM | 4 |
| Secrets reach the model | Body is `{message, recent}`; `recent` is a closed allow-list excluding `smSystemOverride` (§3.2) | 5 |
| Message persisted | No cache at all: the message is not retained anywhere after the call returns | 7 |
| SSRF via `base_url` | See below | — |

**The `base_url` destination rule** (Security blocker). Round 1 said only "refuses
a non-http(s) scheme", which is insufficient:

- `https://` to any host: allowed.
- `http://`: allowed **only** to a loopback literal — `localhost`, `127.0.0.0/8`
  (including the shorthand `127.1`), `::1`, `[::1]`.
- Every other scheme (`file:`, `git:`, `ssh:`, `unix:`) rejected.
- URLs with userinfo (`user:pass@host`) rejected — http-client would turn them into
  a Basic header.
- **`redirectCount = 0`.** http-client defaults to 10, so an `https://` base_url that
  302s to `http://evil` would otherwise defeat the rule entirely. This is already
  the repo idiom (`AccessCheck.hs:272`, `OllamaReadiness.hs:316`).
- **A new predicate, not `isLoopbackHost`.** Verified: that function
  (`Machines.hs:414-431`) does cover `127.0.0.0/8`, contrary to the review's claim —
  but it also accepts `0.0.0.0` and `::`, which is correct for its real job
  (refusing an *inbound* machine target) and wrong for validating an *outbound*
  destination.
- **The rule must govern the connection, not just the URL.** `newTlsManager` and
  `tlsManagerSettings` inherit `proxyFromEnv` (verified: no `managerSetProxy` or
  `noProxy` anywhere in `src/`), so an `HTTP_PROXY` in the daemon's environment
  re-routes `http://localhost:11434` off this machine — defeating the one case the
  loopback rule exists to protect. `DecisionClient` therefore uses a manager built
  with `managerSetProxy noProxy`. A URL check alone is not the mitigation.

**No borrowed credential, so no origin-matching rule.** Round 2 proposed borrowing
a provider's credential, guarded by comparing origins. That hazard is now gone
rather than mitigated: `[decision] key_name` names its **own** vault entry (§3.4),
read at the dispatch site and used inside one continuation, so the secret reaches
exactly one origin — the one whose owner supplied the key. A local Ollama sends no
`Authorization` at all, which is the default case and costs nothing.

There is **no opcode** in this feature, so no agent-driven path can enable it,
re-point it, or read its state.

---

## 10. Delivery

Round 1 was one undifferentiated unit. Work units, each with its own red test:

| WU | Deliverable | Red test |
| --- | --- | --- |
| WU1 | `Seal.Providers.Decision`: types, pure `mkDecisionRequest`, strict decoder, closed error enum, 5 s per-request timeout, destination predicate | `test/Seal/Providers/DecisionSpec.hs` |
| WU2 | `[decision]` config + `resolveDecision` | `FileSpec` (absent ⇒ off, half-config ⇒ off, clamp, `defaultRuntimeConfig` full-record equality) |
| WU3 | Pure candidate assembly (four sources), dedupe, trim, rank | `test/Seal/Gateway/SuggestCandidatesSpec.hs` (QuickCheck) |
| WU4 | Route + gate + closed `skipped` enum + corpus assembly | `test/Seal/Gateway/SuggestApiSpec.hs` |
| WU5 | `core/api/suggest.ts` request + strict decoder | `suggest.test.ts` |
| WU6 | `core/sessions/suggest.ts` pure: `worthAsking`, `openFields`, `mergeGuesses`, `clearGuess`, `clearAllGuesses` | `suggest.test.ts` (pure) |
| WU7 | `createSuggestions` store: debounce, generation counter, apply guards | `suggest.test.ts` (fake clock) |
| WU8 | Marker + clear-all + live region; `Picker`/provider-chip restructure | component tests |
| WU9 | Page wiring, feature flag, all four guessed fields in `touched` | `NewSessionPage.test.tsx` — **the Done-when 8 red** |
| WU10 | `make check` (incl. `hlint`), the human run | — |

Order: WU1 ∥ WU2 → WU3 → WU4 → WU5 ∥ WU6 → WU7 → WU8 → WU9 → WU10.
The Warp `/v1/systemone` fake belongs wholly to **WU1**, not to WU10, so every
work unit still carries its own red.

**Two further tests the round-2 review required:**

- **No cache means no cache-key tests.** The three premise regression tests an
  earlier revision specified are deleted along with the cache they tested. What
  replaces them is the *observable* property they guarded: two asks with a different
  `open`, `known` or `threshold` each make their own model call, asserted by
  counting calls rather than by inspecting a key.
- **Done-when 5 completeness**: with the flag off, the marker, the live region and
  every `guessed` string are **absent from the DOM**, asserted by query rather than
  by eye. And Done-when 1 gets a happy-path test where repo **and** agent **and**
  model all fill from one scripted answer and all three pass validation.

**Wiring, all named** (round 1 named none):

1. `.cabal` library `exposed-modules`: `Seal.Providers.Decision`, `Seal.Gateway.Suggest`.
2. `.cabal` test-suite `other-modules`: the three new specs.
3. `test/Main.hs`: imports + entries.
4. **Route in four places, in two files.** In
   `src-gateway-types/Seal/Gateway/Types/Route.hs`: a `RouteSessionSuggest`
   constructor, a `routeMeta` arm, and an `allRoutes` entry. In
   `src/Seal/Gateway/OpenApi.hs:79` — **a different file**, a separate `\case` —
   an `openApiMeta` arm. Then `expectedRouteCount` 93 → 94 in
   `test/Seal/Gateway/ApiRouteSpec.hs:17`.
5. **The dispatch arm itself**, in `Seal/Gateway/API.hs` `dispatchApi` — the GADT
   table does not route anything at runtime; the `["api","sessions",…]` arms are
   hand-written. It is placed **before** the `["api","sessions",sid,…]` captures so
   the literal `suggest` can never be read as a session id. `ApiRouteSpec` only
   counts routes and would not catch that shadowing, so the ordering is a
   deliberate decision, not an accident.
6. **`"suggest"` in `gatewayFeatures`** (`Gateway/Stream.hs:561`) and
   `useFeature('suggest')` in the page.
7. **No gate to house**: there is no `SuggestHandle` and no second field (§4.1).
8. **Seam on `SetupDeps`**: `sdAskDecision` — a **plain function**, so the pure
   `stubSetupDeps` can hold it and fail **closed** with a named stub error. Not
   `ApiDeps` — verified 39 construction sites across 9 files versus one
   `stubSetupDeps`.

---

## 11. Testing (TDD; red first)

**Haskell.** `DecisionSpec`: request encoding matches the wire shape; model field;
unknown key ⇒ `DecisionUnreadable`; probability out of `[0,1]` ⇒ `DecisionUnreadable`;
missing `choice` ⇒ unreadable; `http://` to `127.0.0.1` allowed; `http://` to a
remote host rejected; `file:`/`git:` rejected; userinfo rejected; `redirectCount = 0`;
a Warp `testWithApplication` fake proving end-to-end encode → decode → timeout
(precedent `OpenRouterSpec`), with `pendingWith` reserved for live Ollama.

`SuggestCandidatesSpec` (QuickCheck): trim ≤ cap and never invents a value; dedupe
idempotent; identical inputs ⇒ identical order.

`SuggestApiSpec`: feature off ⇒ `{}` + `not-configured`; no `[decision]` table ⇒
same; over-cap message ⇒ `message-too-long`; sub-threshold ⇒ field absent; `p ==
threshold` ⇒ present; unknown key ⇒ `unreadable` **and the key is not echoed**; a
hostile `repo_history` candidate (`ssh://host/repo;rm -rf /`) ⇒ no repo guess +
`skipped`; no usable provider ⇒ `{}` and **no model call**; a `model` answer is
taken from the **candidate record**, never re-split (the record already holds
`{provider, model}`); a session with a distinctive `smSystemOverride` ⇒ request
body contains neither it nor transcript text; a superseded call cannot clear the
slot a newer one owns; a call dying by async exception leaves the slot clear.

With no cache there is no "two identical messages ⇒ one call" test: two genuine
asks each make their own call, which is the intended behaviour.

**Credential-scrubbing test** (constraint 5): a `repo_history` entry of
`https://user:tok@host/repo` yields either no repo suggestion or a suggestion whose
wire value has the userinfo stripped — and in neither case does `tok` appear
anywhere in the request body. This is the security round-2 blocker: `addRepoHistory`
stores the raw string and `validateRepoUrl` accepts it. Plus: a `Manager` built with
`managerSetProxy noProxy`, asserted by testing the decision client against a fake
with `HTTP_PROXY` set in the environment.

**TypeScript.** `worthAsking`: 1 word false, **3 false**, 4 true, a command false,
whitespace false. `mergeGuesses`: fills open fields only; never overwrites `touched`;
never re-fills `cleared`; **clears back to the baseline, not empty**; never marks a
no-op; a `model` guess sets provider and model atomically. Store: 5 keystrokes → 1 request; an older answer
is ignored; Start discards; `{}` is not an error; **flag off ⇒ zero requests**; no
`tabStore.set`. Page: marker renders with an accessible name containing "guessed";
clear restores the remembered value; a hand-changed field is untouched; `skipped` and
`why` never reach the DOM.

Done-when 8's non-vacuous red is WU9: the page test fails against `main` because no
field is ever filled from the message.

---

## 12. Risks

| Risk | Mitigation |
| --- | --- |
| The configured model is bad and confident | Threshold is the operator's knob; every guess is marked and individually clearable; nothing persisted |
| A late guess disturbs typing | Debounce, generation counter, skip focused/open controls, the marker rendered but `display: none` until marked (A4), no focus or caret change |
| 26-option cap hides the right repo | Trim after ranking, 24-cap from an already-32-capped history |
| Vendor changes the decision API shape | Surfaces as `unreadable` ⇒ nothing suggested; the feature quietly stops rather than misbehaving |
| `POST /api/ui/repos` stores whatever it is given, so a pasted token can sit in repo history | Candidacy strips userinfo from every outbound repo string and §7 rejects any that still carries it. **Pre-existing**: that endpoint validates nothing at all, and should gain validation separately |
| A corpus read could propose a model that was just removed | Corpora are read per request (§4.1), so the window is one request, not a TTL; §7's belt-and-braces re-checks the answer anyway |
| An inherited `HTTP_PROXY` re-routes the "loopback" endpoint | `DecisionClient` uses a proxy-free manager; a URL check alone would not be a mitigation (`src/` has no `managerSetProxy` today, so this is new and deliberate) |

---

## 13. Alternatives considered

- **A chat model with a JSON schema.** Rejected by decision 2; would also need
  post-hoc validation of free text — the hole requirement 7 exists to close.
- **Client-side model call.** Impossible: credentials are server-side.
- **An opcode.** Rejected: opcodes never touch `~/.seal/`, and this reads
  `ui_state.json` and session metadata.
- **Learning a bespoke classifier now.** Deferred (decision 4). §6 is the cheap
  half and needs no training or new state about the person.
- **Two rounds with branch.** Rejected by the operator (amendment A1/A2) — it
  contradicted the frozen cost line and made Done-when 1's model arm unreachable
  when the provider guess was timid.
- **A `ChangedArea` broadcast for the config.** Dropped: `useFeature` already
  answers the only question the page asks ("is it on?"). A reload after a config
  change is acceptable.

---

## 14. Declined in review, with reasons

| Finding | Why declined |
| --- | --- |
| Per-field thresholds | NEW REQUIREMENT. Decision 3 says one threshold; the operator can lower it |
| Drop agent/provider/machine from v1 | NEW REQUIREMENT; the requirements name agent |
| `NoulQ` / `ScoreQ` | **Accepted** — cut from v1 (§3.3 has `ChoiceQ` only) |
| `lastUsedTogether` ranker term | **Accepted** — cut |
| `ChangedDecision` broadcast | **Accepted as dropped**; `useFeature` suffices |
| Keep two rounds | Declined by the operator; one round, branch dropped |
