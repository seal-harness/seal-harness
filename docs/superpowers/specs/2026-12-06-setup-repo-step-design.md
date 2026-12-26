# Setup wizard — optional repository step: design

**Requirements**: `docs/superpowers/requirements/2026-12-06-setup-repo-step-requirements.md` (approved 2026-12-06, frozen)
**Branch**: `feat/setup-repo-step`
**Date**: 2026-12-06
**Status**: Design — revision 2, after the design review gate (5/5 NEEDS_REVISION on rev 1)

## Revision log — rev 1 → rev 2

Round 1: all five reviewers returned NEEDS_REVISION. Four independently found
the same defect, and every blocker was re-verified against the tree before
being accepted. The triage is in §9; the substantive corrections are:

| # | Rev 1 said | Rev 2 says | Why |
|---|---|---|---|
| 1 | "`newRepoBody` needs no change: the name is always typed" | a wizard-owned `wizardRepoBody` sends the token **and** names the secret | Non-empty `secret` *means* "reuse a stored secret, send no token" (`repos.ts:98,104`). Rev 1 sent a tokenless POST, so the vault put never ran and every Add landed on `secret-missing`. |
| 2 | the form's fields, with no sign-in | the form is seeded `signIn: 'pat'` | `emptyNewRepo()` defaults to `'deploy_key'` (`repos.ts:57`), which would have generated a deploy key on a PAT-only page. |
| 3 | Connect unchanged beyond its eyebrow | `finish()` goes to `repository` | `finish()` patched `page:'done'` (`flow.ts:259`), so the page was unreachable from Connect — DoD 1's first clause. |
| 4 | `useFollowChanges('repos', repos)` | `followChanges(live, 'repos', repos.reload)` | `useFollowChanges` wants `{refresh()}`, `createResource` gives `reload()`; the raw helper is what `NewSessionPage` already uses. |
| 5 | `vaultClosed` reused for the page | a `RepoStepState` carries `stage`, and a shared `vaultClosedIn` reads it | `vaultClosed` takes `ConnectState` and requires `stage==='save'` (`flow.ts:85`) — it could not typecheck. |
| 6 | "N of required checks passed" | "N of five checks passed" | Misread the frozen clause; the requirements' own text wins. |
| 7 | Repository row says "N registered" | "Set up" | Same: the requirements' own words win. |
| 8 | two more tests in `01-setup.spec.ts` | each flow gets its own spec **file** | `setUpGateway` is worker-scoped and file-wide; a second test would never see a fresh gateway. |
| 9 | R0 shown by the wizard | R0 rendered on the page, via a `step` prop | The page had no `step` prop, so R0 was a state nothing could display. |
| 10 | token name free-form | provider vault keys refused | A typed name could overwrite a provider's credential and send the PAT to that provider (§5.1). |
| 11 | skipped optional step = `warn` row | a neutral row tone | `warn` renders aria-label "Needs a look" and pill "Check" — the opposite of "a skip is not a failure". |

### Round 2 — rev 2 → rev 3

Round 2 returned one NEEDS_REVISION (PM), one NEEDS_REVISION (CTO), and three
timeouts (Architect, Designer, Security) — the same timeouts that hit round 1.
Both substantive reviews verified the round-1 core fixes held, and found seven
more, of which six were real:

| # | Rev 2 said | Rev 3 says | Why |
|---|---|---|---|
| 30 | `followChanges(useLive(), …)` in the gate | no live subscription; the resource is built on entering the step | `SetupGate` renders **outside** `LiveProvider` (`app/main.tsx:108` vs `:95`), so `useLive()` throws in production and in all 7 `SetupGate` tests. Rev 2's "needs no `LiveProvider`" was the opposite of true. |
| 31 | `repos` in `SetupFlowState` | built lazily on entering the step | `createResource` reloads at construction (`resource.ts:25`) before `SetupGate`'s `open` early return, so it would `GET /api/repos` on every app load — and the visual harness fails a scene on any unanswered request (`scene.ts:89`, `appApi()` at `visual/fixtures.ts:63`) |
| 32 | §4.4 omitted the e2e helpers | four helpers named | `fixtures.ts:84`, `09-lifecycle:51`, `22-composer-restart:34`, `34-live-without-reloading:35` all press **Finish setup** then **Open Seal without sending**; the shared worker fixture alone takes down most of the browser suite |
| 33 | §4.4 omitted three assertions | `flow.test.ts:145-149`, `DoneStep.test.tsx:28`, `StateSpec:41-42`, `StateSpec:432` named | each goes red on the same commit |
| 34 | §2.6 "all five" vs §4.2 "required rows only" | both say the row count | stale rev-1 text; the two disagreed, so an implementer would have pinned the wrong one |
| 35 | (b) could not compile alone | (b) owns `rail.ts`'s entry and `progress()` | `case 'repository'` needs `SetupStepId` to include it, and "Step 5 of 5" needs `progress(5)` — both were in (c) |
| 36 | the `'none'` tone had no named test | D3/D4/D5 name it | requirement 6 rests on that tone |
| 37 | the token-name and "Name in Seal" fields | both kept | **operator decision**: the token name is the reuse handle only the person can choose; the id field costs a line and prevents a silent replace |

§9 buckets every round-1 finding. Of 29 there: 24 in scope, 3 constraint
corrections, 3 pre-existing, 1 declined. Round 2's seven are in the table above.

## 0. What this design decides

The requirements ask for one new optional fifth page in the first-run wizard
that stores a GitHub PAT under a reusable vault key and registers one
repository that signs in with it, with the access check run on the page.

Four decisions shape everything else:

- **D1 — No new HTTP endpoint.** `POST /api/repos` already does both halves in
  one request (vault put, then registry upsert) in the right order. The
  "combine the two steps" requirement is therefore a *frontend* step; the
  server surface does not grow.
- **D2 — A server setup-step row, because it is the state model's job.** The
  wizard's documented contract is that the server is authoritative about which
  steps exist; a page that exists only in one client build is exactly what the
  generic-card fallback exists to catch. The row is `required: false`, so it
  cannot gate anything.
- **D3 — Repository existence is read from `GET /api/repos`, not from setup
  state.** Settings already reads that list, and the gateway already announces
  changes on it (`repos-changed`). Two sources for "is a repo registered" would
  eventually disagree; one cannot.
- **D4 — The step is a page in the new app only.** The previous app
  (`?ui=old`) gets a one-line `required` filter so its pointer cannot dead-end.
  It does not get the page.

## 1. Server: the optional step

### 1.1 `Seal.Setup.State`

`deriveSetupState` today returns `steps = [vault, provider]`. It gains a third:

```haskell
steps = [vault, provider, repository]
```

```haskell
-- | The optional repository step (design D2). Never required, so it can never
-- gate the wizard; its status is only what the completion page and the
-- step list show.
repositoryStepId :: Text
repositoryStepId = "repository"
```

Two new inputs on `SetupInputs` (the module takes values, not seams, so this
stays testable without a filesystem or a registry handle):

```haskell
  , siRepoCount :: Int
    -- ^ How many repositories `repos.toml` holds. Read by the handler from the
    -- existing 'RepoRegistryHandle'; 0 in 'emptySetupInputs'.
  , siRepoProblem :: Bool
    -- ^ True when the registry could not be read at all (unparseable, or an IO
    -- failure), so the step says "cannot be read" rather than falsely saying
    -- "none yet". A flag, not a summary: see §1.1.
```

Classification, in the same style as V0–V6 and P1–P4:

| # | Condition | Status | Code | Detail | Actions |
|---|---|---|---|---|---|
| R0 | the registry could not be read | `Blocked` | `repositories_unreadable` | "Seal could not read its list of repositories. This is fixed in a terminal: run `seal repo list` to see the problem. Optional: press Not now to finish setup." | `[recheck]` |
| R1 | one or more repositories | `Ready` | `repository_set_up` | "Set up." (the requirements' own words) | `[]` |
| R2 | none | `Pending` | `no_repository` | "Optional: add a GitHub repository so sessions can clone it. You can do this later in Settings." | `[configure]` |

`configure` is the same no-bar verb the provider step uses (the page owns its
own form), so `BAR_ACTIONS` in the old app needs no entry and the new app's
action bar renders nothing for it.

**Why `Ready` and not "skipped" when a repo exists:** `StepStatus` deliberately
has no `StepSkipped` — its comment says "done" and "not done" are the only
outcomes a *required* step can have. For a non-required step, `Ready` means
"has what it wants", which is accurate for R1 and harmless for the gate because
`isSatisfied` short-circuits on `not . stRequired`.

`ssRequiredComplete` is **unchanged**:

```haskell
isSatisfied step = not (stRequired step) || stStatus step == StepReady
```

so R0 — a `Blocked` optional step — cannot block the gate. That is deliberate:
a corrupt `repos.toml` is a Settings problem, and trapping a first-run operator
in the wizard for it would be worse than letting them in.

R0 **is** rendered, by the page, which takes the step as a prop exactly as
`VaultStep` does (§2.3). Rev 1 claimed the wizard shows it but gave the page no
`step` prop, so R0 was a state nothing could display.

`siRepoProblem` is a `Bool`, not a summary: unlike V0, whose detail
interpolates `siSecurityProblem` (`State.hs:189-192`), a toml *parse* error can
embed a source line, and this step's advice is "fix it in Settings" either way.
The detail names the file in tilde form, as `identityDetail` already does.

### 1.2 `Seal.Gateway.Setup`

`handleSetupState` gains two reads against things it already has:

```haskell
  repos <- try @SomeException (rrhList (seRepoRegistry env))
  let (repoCount, repoProblem) = case repos of
        Right (Right rs) -> (length rs, False)
        -- A parse failure and an IO failure are the same fact to the
        -- wizard: the list could not be read.
        _                -> (0, True)
```

`rrhList` can **throw**, not only answer `Left`: it delegates to
`loadRepoRegistry`, whose `TIO.readFile` raises on EACCES or a directory, while
only parse/decode failures become `Left` (`Registry.hs:44-54`).
`handleSetupState` documents itself as "Never fails" and this endpoint is the
gate's own state probe, so the read is wrapped rather than trusted.

`SetupEnv` gains one field, `seRepoRegistry :: RepoRegistryHandle`, filled at
`setupEnv` from `adRepoRegistry deps` — the same handle `/api/repos` uses, so
there is one reader of the file.

`setupStateJson` needs **no** change: the row is an ordinary `SetupStep` and
serialises through the existing `stepJson`. That is the whole point of putting
it in the state model rather than inventing a wire field.

### 1.3 What does *not* change on the server

- `handleRepoCreate` — untouched. `POST /api/repos` is already exactly the call
  this step needs.
- `handleRepoCheck` — untouched. It already answers `{ok, how, latencyMs}` or
  `{ok: false, cause}` and never echoes the host's text.
- `repos.toml`, `RepoRegistry`, `SourceRepo`, the credential codec — untouched.
- Route count, `OpenApi`, the mutation guard, the passkey middleware — untouched.

## 2. Frontend: the page

### 2.1 `core/setup/flow.ts`

`SetupPage` gains `'repository'`:

```ts
export type SetupPage = 'vault' | 'provider' | 'connect' | 'repository' | 'done'
```

`KNOWN_STEPS` becomes `['vault', 'provider', 'repository']`, so `unknownSteps`
(a *required* step this build cannot render) still excludes it correctly.

The flow gains the repository's own state — deliberately small, because the
work is one request plus one check:

```ts
export type RepoStepState =
  | { phase: 'idle' }
  | { phase: 'adding' }
  /** Registered. `repo` is what the check words its failures from (owner and
   *  name, for `not-found`). `check` is that check. */
  | { phase: 'added'; repo: Repo; check: RepoCheckState }
  /** A request failed. `stage` says which, so nothing is claimed beyond it:
   *  `add` (the token was not stored), `replace` (the old token is still what
   *  is stored), `check` (the check never answered). */
  | { phase: 'failed'; stage: 'add' | 'replace' | 'check'; error: ApiError; at: number }
```

`stage` mirrors `ConnectState`'s own field for the same reason — without it
"Try again" cannot know what to repeat, and a `replace` failure would wrongly
claim nothing was stored when the old token is still in place.

`repo: Repo` rather than `repoId: string` because `checkFailureSentence`'s
`not-found` and `secret-missing` sentences name the repository's owner and
name (`repos.ts:236-242`), which Done-when 5 asks for.

Actions:

```ts
  /** Register the repository and store its token, then check access. */
  addRepo(form: NewRepoForm): Promise<void>
  /** Re-read the access check for the repository the step added. */
  checkRepo(): Promise<void>
  /** Replace the token under the same vault key, then check again. */
  replaceToken(token: string): Promise<void>
  /** Leave the step without a repository. */
  skipRepo(): void
  /** Back from the completion page to fix the repository row. */
  toRepository(): void
```

**`toDone` is not needed and would be a bug**: Connect's `finish()` already
moves to the completion page, so a second action meaning "go to done" would
have two paths that can disagree. The page's exit is `finish()` (from the
`added` states) or `skipRepo()` (from `idle`). `finish()` changes to:

```ts
    async finish() {
      // The repository step follows Connect; it is optional, so it never
      // gates the completion page.
      patch({ page: 'repository' })
      await repos.reload()
    },
```

so pressing **Finish setup** on Connect lands on step 5, which is what
Done-when 1 asks for. Rev 1 left `finish()` patching `page: 'done'` and then
excluded Connect from its changes (§6), which made the page unreachable from
the flow it belongs to.

`addRepo` is `createRepo(ports, wizardRepoBody(form))` → `checkRepo(ports, id)`.
`replaceToken` is `updateRepo(ports, id, body)` where `body` re-sends the same
`credential.vault_key` and the new `token`; per `handleRepoUpdate`, that
overwrites the one secret and touches nothing else. It is built with
`repoChangeBody(repo, { owner, name, token })` — the builder that already sends
a token and ignores `secret` (`repos.ts:140`), so the replace path cannot fall
into the rev-1 trap.

`checkRepo` refuses to start while a check is already `checking`, as
`createReposPage.check` does (`repos.ts:283-285`): each check spends the
operator's GitHub rate budget.

`SetupFlowState` gains the two fields the page reads:

```ts
  repo: RepoStepState
  repos: Resource<Repo[]>   // from createResource(() => listRepos(ports))
```

`repos` is `Resource`, which has `reload()` and **not** `refresh()`, so the
gate follows it with the raw helper (§2.7).

### 2.2 `core/settings/repos.ts` — reuse, not re-invention

The page imports and uses, unchanged:

- `splitAddress` — pasting a whole address fills owner/name.
- `addressFor({host, owner, name}, false)` — the HTTPS form, since a PAT signs
  in over HTTPS.
- `repoIdFor`, `newRepoId` — the name in Seal.
- `partsProblem` — the owner/name rules, reused directly (not via
  `newRepoProblem`, whose other branches describe Settings' two-step flow).
- `vaultKeyFor` — the name Seal would pick, used only in the field's
  placeholder, never as a fallback.
- `checkFailureSentence(cause, repo)` — every failure wording.
- `checkPassDetail(r)` — "212 ms · over HTTPS".
- `secretNameProblem(name)` — the token-name rule, extended by
  `tokenNameProblem` (§2.2).

`newRepoBody` currently computes `vault_key` as `stored ? f.secret :
vaultKeyFor(id, f.signIn)` where `stored = usesToken(f.signIn) && f.secret !== ''`.
**That is the opposite of what this page needs**, and rev 1 said the reverse:
in `newRepoBody`, a non-empty `secret` means *"reuse a secret that already
exists — send no token"* (`repos.ts:104` chooses `stored ? {} : { token }`).
On this page the name is always typed, so `stored` is always true, the `token`
field is always **omitted**, and `handleRepoCreate` takes its
"The vault is untouched" branch (`API.hs:3223-3227`). The repository would
register against a secret that was never written, and the check that follows
would immediately answer `secret-missing`.

So the page gets its own body builder, next to `newRepoBody` so the two are
read together:

```ts
/**
 * The body for the wizard's Add form. Unlike `newRepoBody`, a typed name here
 * means "store the token under this name" — not "reuse a stored secret" — so
 * the token is always sent. `kind` is always `'pat'`: this page registers
 * access-token repositories only.
 */
export function wizardRepoBody(f: NewRepoForm): RepoBody {
  return {
    // The typed id, else the repository name. Both fields are on the page
    // (§2.3): the token name and the name in Seal are the person's to choose.
    id: f.id !== null && f.id.trim() !== '' ? f.id.trim() : repoIdFor(f.name),
    url: addressFor({ host: f.host, owner: f.owner.trim(), name: f.name.trim() }, false),
    vcs_kind: 'github',
    credential: { kind: 'pat', vault_key: f.secret.trim() },
    token: f.token.trim(),
  }
}
```

`newRepoBody` is **unchanged**, so Settings' semantics — where `secret` really
does mean "reuse" — stay as they are. The two builders differ in exactly one
thing, and each is named for its caller.

The form is seeded from `emptyNewRepo()` **with `signIn: 'pat'`**:

```ts
const emptyWizardRepo = (): NewRepoForm => ({ ...emptyNewRepo(), signIn: 'pat' })
```

Rev 1 omitted this, and `emptyNewRepo()` defaults to `'deploy_key'`
(`repos.ts:57`) — which would have generated a deploy keypair and an SSH URL
on a page the requirements say is access-token only. `signIn` is never shown as
a control: the page collects a token and a name, and `wizardRepoBody` fixes the
kind.

One new pure helper, because the page has a requirement the Settings form does
not — a typed name is mandatory, and it must not collide with a provider's
vault key (§5.1):

```ts
/**
 * The vault key names Seal itself reads. A token stored under one of these
 * would be used as that credential — a provider API key, an OAuth token, or a
 * channel bot token (§5.1).
 */
export const SEAL_VAULT_KEYS: readonly string[] = [
  'ANTHROPIC_API_KEY', 'OLLAMA_API_KEY', 'OLLAMA_CLOUD_API_KEY',
  'OPENROUTER_API_KEY', 'OPENAI_API_KEY', 'OPENAI_COMPATIBLE_API_KEY',
  'ANTHROPIC_OAUTH_TOKENS',
  // Channel credentials (Seal.Channels.Config.telegramVaultKeyFor).
  'TELEGRAM_BOT_TOKEN',
]

/** Seal's own names that are a prefix rather than a fixed name: a custom
 *  OpenAI-compatible instance and a second Telegram channel are suffixed. */
const SEAL_VAULT_KEY_PREFIXES: readonly string[] = ['PROVIDER_APIKEY_', 'TELEGRAM_BOT_TOKEN_']

/** Why the token name cannot be used, or null. */
export function tokenNameProblem(name: string): string | null {
  const base = secretNameProblem(name)
  if (base) return base
  // Uppercased for comparison only: `secretNameProblem` allows either case, so
  // `telegram_bot_token` is the same slot as `TELEGRAM_BOT_TOKEN`.
  const n = name.trim().toUpperCase()
  if (SEAL_VAULT_KEYS.includes(n) || SEAL_VAULT_KEY_PREFIXES.some((p) => n.startsWith(p))) {
    return 'That name is one of Seal’s own keys.'
  }
  return null
}

/** Why the wizard's Add form cannot be sent yet, or null. */
export function wizardRepoProblem(f: NewRepoForm): string | null {
  return partsProblem(f.owner, f.name)
    ?? tokenNameProblem(f.secret)
    ?? (f.token.trim() ? null : 'Add the access token.')
}
```

Both live in `core/settings/repos.ts` next to `newRepoProblem`, so the rules
cannot drift apart. `wizardRepoProblem` reuses `partsProblem` rather than
`newRepoProblem` because the latter's vault-key and stored-secret branches
describe Settings' two-step flow, not this page's.

**The list is a snapshot, and §5.1 says so.** It is not structural: the vault
is one flat namespace with no ownership, and `vhPut` is a bare `Map.insert`. A
durable fix — a reserved prefix for Seal's own names, or a `vaultKeyExists`
check at the write site — would change `/api/secrets` repo-wide and is filed as
a follow-up rather than smuggled into this PR.

### 2.3 `ui/setup/RepositoryStep.tsx` — the page

Props mirror `ConnectStep`'s shape:

```tsx
export function RepositoryStep({ rail, step, state, onAdd, onCheck, onReplace, onNext, onSkip }: {
  rail: RailStep[]
  /** The server's row for this step: an unreadable registry is R0's card,
   *  not a form that would 500 on submit. */
  step: SetupStep | undefined
  state: RepoStepState
  onAdd: (form: NewRepoForm) => void
  onCheck: () => void
  onReplace: (token: string) => void
  onNext: () => void
  onSkip: () => void
})
```

When `step?.code === 'repositories_unreadable'` the page renders R0's detail in
a `Notice` with **Check again**, instead of the form.

Fields (one card, one primary button):

- **Owner**, **Repository** — with paste-fills-both. A paste whose host is not
  in `HOSTS` is refused by `NewRepositoryEditor`'s own guard, rather than
  silently registering a `github.com` address for a GitLab URL.
- **Access token** (`type="password"`, `autoComplete="new-password"`,
  `spellCheck={false}` — the attributes Settings' repo token fields use, so a
  password manager does not offer the person's GitHub *password*).
- **Token name** — text, **required**, defaulting to `github-pat`, with
  `tokenNameProblem` as its error and a static hint in `NewSecretEditor`'s
  voice: "Letters, digits, dashes and underscores. Saved under this name, so
  another repository can use it later." A bad name gets a compact mark beside
  the field (an `is-bad` input plus one short sentence), not a card.

  **The operator confirmed this field stays**: it names the vault entry, and the
  person is the only one who knows which token they will reuse for other
  repositories, so Seal cannot invent a good name. The `github-pat` default is
  a suggestion, not a decision.

- **Name in Seal** — the repository's id, with `repoIdFor(name)` as its
  placeholder so the default is visible. **The operator confirmed this field
  stays too.** Rev 2 dropped it on the reasoning that a first-run id cannot
  collide; that reasoning holds for a genuine first run, but the field costs one
  line, and a person who reaches this page with a repository already registered
  would otherwise silently replace it (`upsertRepo` is a bare `Map.insert`).
  `wizardRepoBody` takes the typed id instead of deriving it.

**No sign-in control.** `kind` is always `'pat'` (§2.2).

The page orients in the `Heading` children, in the wizard's voice:

> "Seal can clone a GitHub repository into a session's working directory.
> Optional: you can add one later in Settings."

That word must be here and not only in the rail: `setupRail` replaces a current
row's hint with "You are here" (`rail.ts:17`), so the rail's own "Optional" hint
is invisible exactly when the person arrives.

States, each with the copy it shows:

| State | Body | Foot |
|---|---|---|
| `idle` | the form; the reason Add is disabled carries an `id` the button names in `aria-describedby`, as `NewRepositoryEditor` does (`:95-97`) | **Add repository** (disabled while `wizardRepoProblem` is non-null), **Not now** (`btn btn-quiet`) |
| `adding` | form disabled, `BusyLabel` "Adding…" | disabled |
| `added` + `checking` | "Checking whether Seal can read it…" with the spinner | **Continue** |
| `added` + `done` + ok | "Seal can read this repository" + `checkPassDetail`, in a live region | **Continue** |
| `added` + `done` + not ok | `checkFailureSentence` in a `Notice`, then the token field in one place (no separate "Fix it" reveal) | **Replace the token** (primary), **Check again**, **Continue anyway** (`btn btn-quiet`, with the consequence: "sessions using it will fail") |
| `added` + `failed` (the check itself did not answer) | "Not checked: …" in `RepoCheckResult`'s words (`:16`) — a different sentence from a failed check | **Check again**, **Continue anyway** |
| `failed` `stage: 'add'` | a `FailCard` with the server's fixed message | **Try again**, **Not now** |
| `failed` `stage: 'replace'` | "The new token was not saved. The one stored before is still in place." | **Try again**, **Not now** |
| `failed` `stage: 'check'` | "The check did not answer." | **Check again**, **Continue anyway** |
| R0 (`step.code === 'repositories_unreadable'`) | R0's detail in a `Notice`, instead of the form | **Check again**, **Not now** |

**`onSkip` appears in every state, and `onBack` is not needed.** The step is
optional (requirements, amendment 3: "leaving it is allowed"), so no state may
be a dead end. Rev 2 gave `stage:'replace'`, `stage:'check'` and R0 a single
button each, and R0 no table row at all — a state with no exit, the same class
of defect as rev 1's "a state nothing could display". **Not now** is present
throughout; the rail's back-link goes to Connect, whose **Finish setup**
returns here, so a back control would be a loop rather than an exit.

The label is **Replace the token** (the requirements' own words), not rev 2's
"Save the new token".

The `added`+failed state is the requirements' amendment 3: the failure is
stated where the person can act on it. **Continue anyway** is `btn-quiet` and
carries its consequence, as `ConnectStep` does (`:77`): the fixing action is
the primary, never the escape.

`RepoCheckState` has three phases and all three are rendered. Rev 1 collapsed
`checking` and the "the check did not answer" case into "check failed", which
would have shown the wrong sentence.

A vault-closed answer is not its own state: any `failed` carrying
`vault_locked` / `vault_not_open` renders **Reopen the vault**, through a
helper both steps call:

```ts
/** The vault-closed answer of a failed request, if it is one. */
export function vaultClosedIn(error: ApiError): 'locked' | 'missing' | null {
  if (error.code === 'vault_locked') return 'locked'
  if (error.code !== 'vault_not_open') return null
  return error.state === 'missing' ? 'missing' : 'locked'
}

/** 'ConnectState''s own case: unchanged behaviour, now a thin wrapper. */
export function vaultClosed(state: ConnectState): 'locked' | 'missing' | null {
  return state.phase === 'failed' && state.stage === 'save' ? vaultClosedIn(state.error) : null
}
```

Rev 1 claimed `vaultClosed` could be reused directly; it takes `ConnectState`
and requires `stage === 'save'` (`flow.ts:85`), so it could not.

Every transition (Add finished, check answered) is announced through a
`role="status" aria-live="polite"` region, as `ConnectResult` does: the step's
`Heading` does not re-focus when the title is unchanged, so nothing else would
speak it.

### 2.4 The rail and the progress bar

`ui/setup/rail.ts`:

```ts
export type SetupStepId = 'passkey' | 'vault' | 'provider' | 'connect' | 'repository'

const STEPS = [
  { id: 'passkey', title: 'Protect this page', todo: 'Passkey' },
  { id: 'vault', title: 'Create your vault', todo: 'Where keys are kept' },
  { id: 'provider', title: 'Choose a provider', todo: 'Who runs the model' },
  { id: 'connect', title: 'Connect it', todo: 'Key and test' },
  { id: 'repository', title: 'Add a repository', todo: 'Optional' },
] as const

export const progress = (n: number, failed = false): ('on' | 'bad' | 'off')[] =>
  STEPS.map((_, i) => (i + 1 < n ? 'on' : i + 1 === n ? (failed ? 'bad' : 'on') : 'off'))
```

The eyebrow strings in `PasskeyStep` / `VaultStep` / `ProviderStep` /
`ConnectStep` change from "of 4" to "of 5"; `RepositoryStep` says "Step 5 of 5".

### 2.5 `ui/setup/SetupGate.tsx` — index-free back targets

The current `back()` maps *rail positions* (`i === 2`, `i === 3`). Appending a
fifth step happens to leave those two correct, so rev 1 overstated this as a
break; it is a brittleness, and the next person to insert a step would break
it. It becomes a lookup by id:

```tsx
const BACK_TO: Partial<Record<SetupStepId, () => void>> = {
  provider: flow.back, connect: flow.toKey, repository: flow.toRepository,
}
const back = (rail: RailStep[]): RailStep[] =>
  rail.map((r) => (r.state !== 'done' ? r : BACK_TO[r.id] ? { ...r, onOpen: BACK_TO[r.id] } : r))
```

`RailStep` gains an `id` (`setupRail` emits it) so this is possible;
`parts.tsx`'s `StepList` keys on `s.title`, which stays unique, and every test
literal passes `rail={[]}`. The existing `i === 3 && card` guard for `connect`
is preserved.

New cases in the switch:

```tsx
case 'repository':
  return <RepositoryStep rail={setupRail('repository', done, repoFailed(s.repo))}
    step={stepOf(s.data, 'repository')} state={s.repo}
    onAdd={(f) => void flow.addRepo(f)} onCheck={() => void flow.checkRepo()}
    onReplace={(t) => void flow.replaceToken(t)} onNext={() => void flow.finish()} onSkip={flow.skipRepo} />
case 'done':
  return <DoneStep ... onFixRepo={flow.toRepository} repos={s.reposNow} />
```

`repoFailed` is the rail's line for a failed check, twin to `connectFailed`:
without it the rail row stays on "You are here" while the body reports a
failure. The `done` object also gains a `repository` hint (§2.6), or the rail
falls through to "Done" for a step that was skipped.

### 2.6 `ui/setup/DoneStep.tsx` — the Repository row, and honest counting

Two changes:

1. A **Repository** row, from the repo list the flow reads:

```tsx
reposNow.phase === 'failed'
  ? { name: 'Repository', state: 'bad', required: false, text: 'The repository list could not be read.', fix: fix.repo }
  : repos.length > 0
    ? { name: 'Repository', state: 'ok', required: false, text: 'Set up.' }
    : { name: 'Repository', state: 'none', required: false, text: 'None yet. You can add one in Settings, Repositories.', fix: fix.repo }
```

Three things this fixes that rev 1 got wrong:

- **A failed read is not "None yet".** `GET /api/repos` answers **500** for a
  corrupt registry (`API.hs:794-798`), so `createResource` lands in
  `phase: 'failed'` with no data. Reading `repos.length` alone would report the
  exact falsehood R0 exists to prevent.
- **A skipped optional step is not a warning.** `DoneStep`'s `warn` tone
  renders aria-label **"Needs a look"** and pill **"Check"** (`:70-71`). For a
  step the requirements call optional, that contradicts "an optional step left
  unset never makes a finished setup read as incomplete". `Row` gains a
  **`'none'`** state: no marker glyph, no pill, plain text — so a skip reads as
  a skip.
- **"Set up." is the requirements' own word** for a registered repository.

`Row` gains `required: boolean`; the Repository row is `required: false`, and
so are Access and Model (neither is a setup step — they are facts the page
reports).

2. **Counting.** The requirements fix this: "The progress bar and the 'Step N
   of …'/'N of … checks' wording count five steps." So:
   - the eyebrow stays `${passed} of ${list.length} checks passed` — it already
     uses `list.length` (`DoneStep.tsx:116`), so adding the Repository row makes
     it "3 of 5" with no arithmetic of its own. That is why the requirement
     needs no hardcoded 5: the denominator counts the rows the page actually
     renders, which is five in the normal case and stays right in the
     degenerate one (`!card` returns three rows, `DoneStep.tsx:54`).
   - the heading reads "All steps passed" (not "All four"), so a sixth step
     later needs no copy edit — **but only when every row is `ok` or `none`**:
     `allOk = data.required_complete && list.every((r) => r.state === 'ok' || r.state === 'none')`.
     That keeps rev 1's own bug out: rev 1 let `warn` count as acceptable, so
     "All steps passed" could have rendered directly above a visible warning.
   - the progress bar uses five slots, and its `bad` slot is the failing row's
     index rather than a hardcoded fourth or fifth.

The existing assertion "3 of 4 checks passed" becomes **"3 of 5 checks
passed"**: the rows are Access(ok), Vault(ok), Provider(bad), Model(ok),
Repository(none) — three `ok`, one `bad`, one `none` (`DoneStep.test.tsx:44-51`
plus the new row). Rev 1's "2 of 3 required" arithmetic was both wrong against
the requirements and unwritable from the row list.

The rail's `done` object gains `repository: { hint: 'Set up' }` (or
`{ hint: 'Not set up', tone: 'faint' }`), or `setupRail('done', …)` falls
through to "Done" for a step that was skipped.

### 2.7 Reading the repository list

The flow reads it **on entering the step**, and nowhere else:

```ts
/** Built when the repository page opens, not when the app boots. */
const reposFor = () => createResource(() => listRepos(ports))
// after addRepo / replaceToken: void reposNow.reload()
```

**No live subscription, and the reason is structural.** `SetupGate` renders
*outside* the live connection: `app/main.tsx:108` is
`<SetupGate …><Live /></SetupGate>`, and `LiveProvider` is inside `<Live/>`
(`:95`). So `useLive()` throws `useLive outside LiveProvider`
(`ui/bind/live.tsx:14`) from anywhere in the wizard — in production and in all
seven `SetupGate.test.tsx` cases, which render inside `PortsProvider` only
(`:23`). Rev 2 prescribed `followChanges(useLive(), …)`, which is fed by
`useLive()` and therefore throws identically; its claim that the wizard "needs
no `LiveProvider`" was the opposite of true.

Nothing is lost: the wizard is a one-shot first run, `addRepo` and
`replaceToken` reload explicitly, and nothing else writes repositories while
the step is open. The completion page's row reads the same resource, refreshed
on the way in.

**Lazily built matters twice.** `createResource` calls `reload()` at
construction (`core/resources/resource.ts:25`), and `createSetupFlow` runs
before `SetupGate`'s `s.open` early return (`SetupGate.tsx:24,27`). A resource
held in `SetupFlowState` would therefore `GET /api/repos` on **every** app load,
including for a returning operator — and the visual harness fails a scene on any
unanswered request (`e2e/visual/serve.ts:58`, `scene.ts:89`), with `appApi()`
providing no `/api/repos` key (`visual/fixtures.ts:63`). Building it on entering
the step keeps ~25 signed-in scenes working untouched.

**`RepoStepState.repo` is the `Repo` from this list**, so the page never
invents a repository the server has not confirmed.

## 3. The previous app: one filter, no page

`frontend/src/lib/setupSteps.ts`:

```ts
/** The first step that still needs the operator, in rail order. `null` means
 *  the wizard is done. Blocked steps count: they need an action too. A step
 *  that is not required and is not done is skipped — the previous app has no
 *  page for the optional repository step, and resting the pointer on it shows
 *  a "finish it in the terminal" card that cannot finish. */
export function firstIncompleteStepIndex(state: SetupState): number | null {
  const index = state.steps.findIndex((step) => step.required && step.status !== 'ready')
  return index === -1 ? null : index
}
```

That is the whole old-app change. `resolveRail`'s generic card still renders an
unregistered *required* step, which is what it exists for; an optional one it
cannot render now simply never becomes current.

Pinned by two cases in `frontend/src/lib/__tests__/setupSteps.test.ts`: an
optional `pending` step after two ready steps returns `null`; an optional
`pending` step *before* a required `pending` one returns the required one's
index.

## 4. Test plan

### 4.1 Haskell

`test/Seal/Setup/StateSpec.hs` — new cases:

| # | Case |
|---|---|
| S1 | an empty install reports three steps, the third `not required` and `pending`, code `no_repository` |
| S2 | one repository (`siRepoCount = 1`) makes the row `ready`, code `repository_set_up`, detail "Set up." |
| S3 | an unreadable registry (`siRepoProblem = True`) makes it `blocked`, code `repositories_unreadable`, detail in **tilde form at most** — the module's actual rule, not "path-free" (`State.hs:18-21`) |
| S4 | `ssRequiredComplete` is unaffected by the optional row in **every** R0/R1/R2 state — the required rows alone decide it |
| S5 | the emitted step order is `["vault","provider","repository"]` with `map stRequired == [True, True, False]` — the rewrite of the existing case at `:317-320` |

**No S6.** Rev 1 proposed "the existing property still holds, with the new row
in the generator". That property compares `ssRequiredComplete` against
`all isSatisfied (ssSteps state)` — literally the implementation
(`State.hs:174`) — so changing the generator changes the assertion and the code
together and it can never fail. S4 is the test that guards the risk; the
property is left as it is, neither strengthened nor claimed as coverage.

Two existing cases break and are fixed in the same commit (§4.4):
`StateSpec.hs:42` ("both steps pending") asserts exactly two `StepPending`
rows, and `inputsFor`'s record literal at `:432` is rejected by
`-Wmissing-fields` under `-Wall -Werror` once `SetupInputs` gains two fields.

`test/Seal/Gateway/SetupApiSpec.hs` — new cases:

| # | Case |
|---|---|
| A1 | `GET /api/setup` carries a third step `repository` with `required: false` |
| A2 | with `hcRepos = Right [oneRepo]` that step is `ready` — written purely as a scripted list, since the harness's `rrhMutate` is a no-op |
| A3 | `hcRepos = Left "…"` yields `blocked` + `repositories_unreadable`, and `required_complete` equals `(vault ready && provider ready)` in **both** R0 and R2 |

The harness's `RepoRegistryHandle` is a pure stub (`rrhList = pure (Right [])`,
`rrhMutate = \_ -> pure (Right ())`) today. `HarnessConfig` gains
`hcRepos :: Either Text [SourceRepo]`, defaulting to `Right []` and read as
`rrhList = pure (hcRepos config)` — a drop-in beside the existing
`hcListFails`/`hcResolverFails` knobs (`:594-607`). It needs a new import of
`Seal.SourceControl.Repo (SourceRepo (..), RepoCredential (..), mkRepoId, VcsKind)`.

### 4.2 Frontend unit

`frontend/src/core/settings/repos.test.ts` — the four pure rules:

| # | Case |
|---|---|
| R1 | `wizardRepoBody` **sends `token`** and sets `credential.kind === 'pat'` — the regression guard for the rev-1 defect, and the assertion that would have caught it |
| R2 | `wizardRepoBody`'s `vault_key` is the typed name, verbatim |
| R3 | `newRepoBody` is **unchanged**: the existing case ("a token already in the vault can be used instead of pasting it again", `repos.test.ts:47-57`) still passes untouched — the guard that Settings' reuse semantics were not disturbed |
| R4 | `tokenNameProblem`: each `secretNameProblem` case; every name in `SEAL_VAULT_KEYS` refused; `PROVIDER_APIKEY_X` and `TELEGRAM_BOT_TOKEN_X` refused; `telegram_bot_token` (lower case) refused; `github-pat`, `GitHub-PAT` and `my-github-pat` accepted |
| R5 | `wizardRepoProblem`: bad owner/name, bad token name, missing token — one case each |

`frontend/src/core/setup/flow.test.ts`:

| # | Case |
|---|---|
| F1 | `addRepo` posts `wizardRepoBody`'s body, then checks that id |
| F2 | `addRepo` with a failed check leaves the state `added` with the cause, not `failed` — a failed check is not a failed add |
| F3 | `replaceToken` re-sends the **same** `vault_key` with the new token, via `repoChangeBody` |
| F4 | `finish()` lands on `page: 'repository'`, and `skipRepo()` on `'done'` |
| F5 | `checkRepo` does not start a second check while one is `checking` |
| F6 | a `vault_locked` answer from `addRepo` gives `vaultClosedIn(...) === 'locked'`, and `vaultClosed` on `ConnectState` still behaves as before |

`frontend/src/ui/setup/RepositoryStep.test.tsx` (new) — one case per row of
§2.3's state table, plus: a failed check never renders the token; the disabled
Add names its reason through `aria-describedby`; the outcome lands in a
`role="status"` region; R0's card replaces the form when the step is
`repositories_unreadable`.

`frontend/src/ui/setup/SetupGate.test.tsx` — `back()` gives `provider`,
`connect` and `repository` their own back actions by id (§2.5), which no test
covers today.

`frontend/src/ui/setup/rail.test.ts` (new) — the two pure cases rev 2 left out:
`progress(5, true)` gives five cells with `bad` last; `progress(2)` gives
`['on','on','off','off','off']`. The "of 5" eyebrows themselves are only visible
in the `Onb4*` scenes, whose baselines `differences.md:23-29` records as not yet
approved, so a stale "of 4" would not fail CI — hence the pure test.

`frontend/src/ui/setup/DoneStep.test.tsx`:

| # | Case |
|---|---|
| D1 | the existing "3 of 4 checks passed" becomes **"3 of 5 checks passed"** — the denominator is `list.length` (`DoneStep.tsx:116`), so it counts every row the page renders, as the frozen requirement says |
| D2 | the Repository row's `ok` tone says "Set up." |
| D3 | a **skipped** repository renders the `'none'` tone: **no marker glyph, no pill, and no "Needs a look" aria-label** — the guard for requirement 6, which is why `'none'` exists |
| D4 | a **failed read** (`reposNow.phase === 'failed'`) renders `bad` "could not be read", never "None yet" — the guard against a false all-clear |
| D5 | `allOk` is false when any row is `bad` **or** `warn` — rev 1's bug, where `warn` counted as acceptable so "All steps passed" could render above a visible warning |
| D6 | "All steps passed" replaces "All four steps passed" |

Rev 2 said "the eyebrow counts required rows only" here while §2.6 said it
counts all five. §2.6 is right and this paragraph was stale text; the
requirements decide it ("'N of … checks' … count five steps").

`frontend/src/lib/__tests__/setupSteps.test.ts` — the two `required`-filter
cases in §3.

### 4.3 e2e

**Each flow gets its own spec file.** Rev 1 put three tests in
`01-setup.spec.ts`; that cannot work. `setUpGateway` is a **worker-scoped,
file-wide** option (`fixtures.ts:30`), and one gateway is cached per worker
(`:32-47`), so a second test in the same file finds a gateway whose vault,
provider and app state the first test already changed — it never sees the
wizard. `26-access-setup.spec.ts` is the precedent: one file, one `test.use`,
one flow, its own worker.

| File | Flow | DoD |
|---|---|---|
| `01-setup.spec.ts` (amended) | after Connect, press **Not now** → completion page says "None yet" → **Open Seal without sending** → a reload stays in the app | 2 |
| `42-setup-repository.spec.ts` (new) | vault → provider → connect → **Add repository** with `acme` / `e2e-readable` / `ghp_e2e-readable` → "Seal can read this repository" + `ms · over HTTPS` → Continue → completion row "Set up"; then `GET /api/secrets` contains the typed name | 1, 3 |
| `43-setup-repository-rejected.spec.ts` (new) | same flow with `REJECTED_TOKEN` → the fixed sentence, the token absent from the page, then a good token in place → the check passes without re-adding | 4 |
| `44-setup-repository-unseen.spec.ts` (new) | same flow with `MISSING_OWNER` → the sentence names the owner and repository | 5 |

The next free numbers are **42, 43 and 44**: `41-links.spec.ts` already exists.
**One file per flow, no exceptions:** each sets
`test.use({ setUpGateway: false })`, and `setUpGateway` is worker-scoped and
file-wide (`fixtures.ts:30`) with one cached gateway per worker (`:36`). Two
cases in one such file may land on the same worker and share a gateway whose
wizard the first case already consumed. Rev 2 stated this rule and then put
DoD 4 and DoD 5 in `42`, breaking it in the same section.

DoD 3's "a second repository in Settings can reuse the token, by picking its
name" is asserted in `41` by `GET /api/secrets` containing the typed name: that
is what lets Settings' picker (`NewRepositoryEditor`'s secret `<select>`) offer
it. Driving a second repository through Settings would test Settings, which
`39-repo-check.spec.ts` already covers.

DoD 5 (a repository the token cannot see) is `44-setup-repository-unseen.spec.ts`
with `MISSING_OWNER`, asserting the sentence names the owner and repository.
§4.2 pins that the page calls `checkFailureSentence`; this pins that the
wizard's wiring reaches it.

**DoD 8's manual run** — `make check` covers the automated half; the frozen
requirement also asks that "a person has run the flow against a real gateway
and seen it work, including the two failure wordings in 4 and 5". That is the
PR checklist item "a human must have run the change before the PR is marked
ready": the operator (or the implementing agent, recording it in the PR's *How
this was verified*) runs `make serve` against a real `~/.seal`, walks the flow,
and pastes a real GitHub token to see the success sentence and a revoked one to
see the rejection sentence. It is listed here so it is a planned step rather
than something discovered at PR review.

### 4.4 Existing tests and fixtures this breaks (verified, not guessed)

Each of these goes red on the first commit that adds the step row or the fifth
rail entry, so each is updated in the same commit rather than discovered later.

| File | What breaks | Change |
|---|---|---|
| `frontend/e2e/fixtures.ts:84-85` | the **worker fixture** presses **Finish setup** then **Open Seal without sending** | gains a **Not now** press in between; without it every `setUpGateway: true` spec times out, so this is the widest breakage in the change |
| `frontend/e2e/09-lifecycle.spec.ts:51-52` | same two presses, in its `setUp` | gains **Not now** |
| `frontend/e2e/22-composer-restart.spec.ts:34-35` | same, in `beforeAll` | gains **Not now** |
| `frontend/e2e/34-live-without-reloading.spec.ts:35-36` | same, in the `waits` project's `beforeAll` | gains **Not now** |
| `frontend/src/core/setup/flow.test.ts:145-149` | `await t.flow.finish()` then asserts `{ page: 'done' }` | becomes two steps: `finish()` → `'repository'`, then `skipRepo()` → `'done'` |
| `frontend/src/ui/setup/DoneStep.test.tsx:28` | `DoneStep` gains `repos` / `onFixRepo`, so its six direct `render` calls fail `tsc` before the eyebrow assertion at `:51` is reached | the `show()` helper gains both props |
| `test/Seal/Setup/StateSpec.hs:41-42` | `stepStatuses state` asserts exactly `[StepPending, StepPending]` | becomes three `StepPending` |
| `test/Seal/Setup/StateSpec.hs:432` | `inputsFor`'s full `SetupInputs` literal | gains the two new fields — `-Wmissing-fields` under `-Wall -Werror` |
| `test/Seal/Setup/StateSpec.hs:317-320` | `"the emitted state has exactly two required steps"` asserts `map stId == ["vault","provider"]` and `map stRequired == [True,True]` | becomes three ids, `[True,True,False]` — and the case is renamed, since it is no longer "two required steps" |
| `frontend/src/ui/setup/DoneStep.test.tsx:51` | asserts the eyebrow `"3 of 4 checks passed"` | becomes `"3 of 5 checks passed"` — the denominator is `list.length` (§2.6) |
| `frontend/src/lib/__tests__/setupSteps.test.ts:139-155` | `firstIncompleteStepIndex` cases assume no `required` filter | gains the two §3 cases; the existing ones still pass because their steps are required |
| `frontend/src/lib/__tests__/setupSteps.test.ts:189` | `"the registry order is vault then provider"` | unchanged — the previous app's registry does **not** gain the step (§3) |
| `frontend/e2e/visual/fixtures.ts:243` | `setupState` hardcodes `steps: [vault, provider]` | gains the repository row so the scenes draw what a real gateway draws |
| `frontend/e2e/visual/fixtures.ts:64` (`appApi`) | `SETUP_DONE` (`fixtures.ts:46`) is `steps: []`, and signed-in scenes answer no `GET /api/repos` | the step's `listRepos` is called only while the wizard is on screen, so signed-in scenes are unaffected; `serve` records every unanswered request, so this is verified rather than assumed |
| `frontend/e2e/visual/notes.ts:148` + `differences.md:177` | quote `"3 of 4 checks passed"` | updated with the copy change |

The `Onb4*` and `OnbDoneCheckFailed` scenes drive the wizard, so they run past
the Connect step; `OnbDoneCheckFailed` presses **Continue anyway** and lands on
the completion page, which now reads five rows. Both its screenshot and its
`notes.ts` sentence are approved artefacts, so this change is approved through
`npm run visual:approve` after a person has looked at the new picture — the
same rule the repo applies to every screenshot change.

## 5. Security

- **The token is write-only.** `RepoBody.token` goes to `POST /api/repos`,
  which `vhPut`s it and returns `repoInfoJson` — a `SourceRepo` that carries
  only `cVaultKey`, never the token. `RepositoryStep` clears its token field
  the moment `addRepo` is dispatched (`ConnectStep`'s existing discipline), and
  `RepoStepState` has no field that could hold one.
- **No token in any error.** `checkFailureSentence` words failures from the
  cause code alone; the e2e asserts the token string is absent from the page.
  The server never echoes the host's text (`handleRepoCheck`'s contract).
- **No new trust boundary.** `guardApplies` already covers every `POST`, and
  the passkey middleware already default-denies these routes; the step inherits
  the vault and provider steps' boundary and adds no opcode, no `UntrustedIO`,
  and no `~/.seal/` write path from agent-facing code.
- **No new body-limit claim.** `POST /api/repos` goes through the uncapped
  `collectBody`, not the 8 KiB `collectBodyLimited` the setup routes use. A PAT
  is ~40 characters, so this is not a risk this feature creates; the design
  states it rather than implying a cap that is not there. Tightening
  `collectBody` for all 30 call sites is a separate, pre-existing concern.

### 5.1 The token name shares a namespace with provider credentials

The vault is one flat `Map Text ByteString`. A repository's token is stored
under the name the person types, and provider API keys are stored under fixed
names in the same map: `vaultKeyName AnthropicProvider = "ANTHROPIC_API_KEY"`,
`"OPENAI_API_KEY"`, `"OPENROUTER_API_KEY"`, `"OLLAMA_API_KEY"`,
`"OLLAMA_CLOUD_API_KEY"`, `"OPENAI_COMPATIBLE_API_KEY"`
(`Registry.hs:154-160`), custom instances as `"PROVIDER_APIKEY_" <> name`
(`:164-167`), and `"ANTHROPIC_OAUTH_TOKENS"`.

`vhPut` is a bare `Map.insert` with no existence check (`Vault.hs:87`). Provider
resolution reads by that name and hands the bytes to the provider
(`Registry.hs:232-235`: `vhGet vh (vaultKeyName AnthropicProvider)` then
`mkAnthropic mgr (mkApiKey keyBytes) model`, endpoint
`https://api.anthropic.com`, `:353`).

So if the person names their GitHub token `ANTHROPIC_API_KEY` — a name they
typed on the previous page as a provider key, and which passes
`secretNameProblem` — then:

1. the PAT overwrites the Anthropic credential;
2. every Anthropic session then sends that PAT to `api.anthropic.com` as its
   API key.

That is silent third-party exfiltration of the token, and it breaks the
requirements' "the token never leaves this machine except to the vault". It is
why the name field cannot be free-form.

The same is true of every channel credential, which lives in the same flat map:
`TELEGRAM_BOT_TOKEN` and `TELEGRAM_BOT_TOKEN_<id>`
(`Channels/Config.hs:168-175`). A GitHub token stored under one of those
replaces a bot's credential — a breakage rather than an exfiltration, but the
same defect.

The guard (§2.2): `tokenNameProblem` refuses the names Seal itself reads — the
six provider keys, `ANTHROPIC_OAUTH_TOKENS`, `TELEGRAM_BOT_TOKEN`, and the
`PROVIDER_APIKEY_` / `TELEGRAM_BOT_TOKEN_` prefixes — with one short sentence
beside the field: "That name is one of Seal's own keys." It compares
case-insensitively, because `secretNameProblem` permits `telegram_bot_token`
and that is the same vault slot. It is a narrow namespace guard, not the
general collision check the requirements decline: it rejects only names Seal
owns, and never looks at what else is in the vault.

This is a snapshot, not a structure. The vault has one flat namespace and no
notion of ownership; the list will fall behind the next credential someone
adds. The durable fix is a reserved prefix for Seal's own names, or a
`vaultKeyExists` check where the step writes — both change `/api/secrets`
repo-wide, so they are a follow-up issue, not part of this PR. Saying so
plainly is better than presenting a hand-maintained list as a boundary.

`github-pat` — the default — is unaffected, which is the common path.

Residual, stated rather than hidden: a name that is not a provider key but is
already used by another repository silently replaces that repository's token
(`replaceToken` depends on exactly that behaviour). That is why the field's
hint names the trade: "Saved under this name, so another repository can use it
later."

### 5.2 What is not a finding here

- The name's charset is a client-side rule. `secretNameProblem` runs in the
  browser; the server checks only non-empty (`Repo.hs:164-165`). That is
  sufficient for a different reason than rev 1 gave: nothing downstream builds
  a path or an argv from `cVaultKey` — the clone path uses `repoIdText` for the
  keyfile (`Clone.hs:538-539`) and `cVaultKey` only as a map key
  (`:386,414,426`). Tightening the server's rule is pre-existing and out of
  scope.
- `POST /api/repos`' body is uncapped — pre-existing, not exploitable here (the
  passkey middleware gates before the body is read, and a PAT is ~40 bytes).
  Filed separately; §5 no longer implies a cap it does not have.

## 6. What this explicitly does not change

- `handleRepoCreate`, `handleRepoUpdate`, `handleRepoCheck`, `handleRepoDelete`.
- `Seal.SourceControl.Repo` / `.Registry` / `repos.toml`.
- Deploy keys, bot accounts, and changing a sign-in — Settings only.
- The Repositories page and its editors.
- The route table, `OpenApi`, `expectedRouteCount`.
- `ssRequiredComplete`'s definition.
- The new app's provider/connect steps, beyond their "Step N of 5" eyebrow.

## 7. Risks

| Risk | Mitigation |
|---|---|
| An optional step accidentally blocks the gate | `ssRequiredComplete` is untouched and S4 asserts the optional row cannot affect it in all three states |
| The new app and the old app disagree about the step list | The server is the single list; the old app filters on `required` and renders "finish in the terminal" only for required unknowns |
| Replace-after-failed-check silently creates a *second* secret, stranding the first | `replaceToken` re-sends the same `vault_key`; the unit test asserts it on the request body |
| A further step breaks the "go back" rail links | Back targets become id-keyed, not position-keyed (§2.5); appending alone would not have broken them |
| "3 of 4 checks passed" style copy rots again | The heading drops "four" and the bar's `bad` slot follows the failing row (§2.6) |
| The repository list and setup state disagree | Setup state carries only a *count* for the detail; the completion page and Settings both read `GET /api/repos` (D3) |
| **A typed token name sends the PAT to a provider** | `tokenNameProblem` refuses Seal's own vault keys (§5.1); the remaining same-name case is stated in the field's hint |
| The rev-1 defect returns: a typed name silently means "reuse", so no token is sent | `wizardRepoBody` is a separate builder with its own test (**R1**) asserting the `token` field; `newRepoBody` is untouched and keeps its own test (**R3**) |
| A check that did not answer is reported as a check that failed | `RepoCheckState`'s three phases each have a row in §2.3's table |
| A skipped optional step reads as a failure | `Row` gains a neutral `'none'` tone (§2.6) instead of reusing `warn`'s "Needs a look" |

## 8. Rollback

One branch, four **revert** groups: (a) `Seal.Setup.State` + `Seal.Gateway.Setup`
and their specs; (b) the new page, flow state, and the rail entry it cannot
compile without; (c) the four existing eyebrows and `DoneStep`'s rows; (d) the
old-app filter.

**The landings are ordered (d) → (a) → (b) → (c)**, not independently: landing
(a) first, while the old app still lacks its filter, makes
`firstIncompleteStepIndex` rest on the new `pending` row and show a
"finish it in the terminal" card — exactly the dead-end requirement 7 forbids.

**(b) owns `rail.ts`'s `repository` entry and the five-slot `progress()`.**
Rev 2 put them in (c), which made (b) unable to typecheck: `SetupGate`'s
`case 'repository'` needs `SetupStepId` to include `'repository'`, and
`RepositoryStep`'s "Step 5 of 5" needs `progress(5)`. They are mechanical and
inseparable from the page, so they move to (b); (c) keeps the four existing
eyebrows and `DoneStep`'s rows. **(b) also carries the four e2e helper edits
from §4.4** — without the extra **Not now** press the shared worker fixture
times out and the whole browser suite is red on that commit.

Each commit is then green; only the order is constrained.

Nothing here is a data migration, so rollback is a revert.

## 9. Design review gate — triage

**Round 2 outcome, recorded honestly:** two reviewers returned NEEDS_REVISION
and three timed out (the same three that timed out in round 1), so round 2 was
**not** a full pass. Their seven findings are in this document's revision log
and every substantive one is addressed above. Two rounds × five reviewers, with
three timeouts in each, means a third full round would likely produce the same
coverage; what remains is implementation, where the tests are the check. That
is a judgement, stated as one, not a pass.

Round 1: PM, Architect, Designer, Security and CTO all returned
NEEDS_REVISION. Every finding below was re-verified against the tree before
being accepted or declined; the file:line is in each section above.

| # | Finding | Reviewer(s) | Bucket | Action |
|---|---|---|---|---|
| 1 | `newRepoBody` sends no token when a name is typed | PM, Arch, Sec, CTO | **IN SCOPE** | `wizardRepoBody` (§2.2), test R1 |
| 2 | form defaults `signIn: 'deploy_key'` | PM, Sec | **IN SCOPE** | seeded `'pat'`, `kind` fixed (§2.2) |
| 3 | page unreachable from Connect (`finish()` → `done`) | PM | **IN SCOPE** | `finish()` → `repository` (§2.1), test F4 |
| 4 | `useFollowChanges` vs `createResource` mismatch; `useLive` throws in SetupGate's tests | Arch, CTO, Designer | **IN SCOPE** | `followChanges` + `reload` (§2.7) |
| 5 | `vaultClosed` takes `ConnectState` | Arch | **IN SCOPE** | `vaultClosedIn` + wrapper (§2.3), test F6 |
| 6 | "N of … checks" must count five | PM | **IN SCOPE** (I had misread the frozen clause) | five (§2.6) |
| 7 | Repository row must say "Set up" | PM | **IN SCOPE** | "Set up." (§2.6) |
| 8 | second/third e2e in one file share a gateway | CTO | **IN SCOPE** | separate spec files (§4.3) |
| 9 | R0 is a state no renderer shows | PM, Arch | **IN SCOPE** | `step` prop + R0 card (§2.3) |
| 10 | provider-key namespace collision exfiltrates the PAT | Security | **IN SCOPE** — human-approved | guard (§5.1) |
| 11 | skipped optional step renders `warn` "Needs a look" | Designer | **IN SCOPE** — human-approved | neutral `'none'` tone (§2.6) |
| 12 | failed `GET /api/repos` reads as "None yet" | Sec, Arch | **IN SCOPE** | `phase: 'failed'` row (§2.6) |
| 13 | `handleSetupState` "never fails" vs a throwing `rrhList` | Security | **IN SCOPE** | wrapped read (§1.2) |
| 14 | `RepoStepState` lacks `stage`; two competing primaries; three check phases | Designer | **IN SCOPE** | §2.1 + §2.3 table |
| 15 | `StateSpec.hs:42` and `inputsFor` break unlisted | CTO, Arch | **IN SCOPE** | §4.4 + §4.1 |
| 16 | `toDone` duplicates `finish()`; `checkRepo` needs de-duping | Arch, Designer | **IN SCOPE** | §2.1 |
| 17 | "Name in Seal" field shows when it cannot differ | PM, Designer | **IN SCOPE** | field dropped (§2.3) |
| 18 | non-github paste silently mis-targeted | PM | **IN SCOPE** | host guard kept (§2.3) |
| 19 | `secretTaken` is a dead seam | PM, Designer | **IN SCOPE** | dropped (§2.3) |
| 20 | S6 property is a mirror assertion | CTO | **IN SCOPE** | removed (§4.1) |
| 21 | `progress()` + eyebrow strings + `back()` untested | CTO | **IN SCOPE** | §4.2, `SetupGate.test.tsx` |
| 22 | "The vault is empty" is literally false (provider keys are already in it) | Security | **CONSTRAINT CORRECTION** | reason corrected; amendment 2 still holds for repo tokens |
| 23 | R0's detail is "path-free" per S3 | Sec, Designer | **CONSTRAINT CORRECTION** | the rule is "tilde form at most" (`State.hs:18-21`) |
| 24 | `newRepoBody` should distinguish "name" from "reuse" | Arch (question) | **CONSTRAINT CORRECTION** | a second builder preserves Settings' semantics; R3 pins it |
| 25 | uncapped `collectBody` on `POST /api/repos` | Security | **PRE-EXISTING** | noted in §5.2, file separately |
| 26 | no server-side secret-name validation | Security | **PRE-EXISTING** | §5.2 |
| 27 | `vaultErrJson` shows `VaultError` text | Security | **PRE-EXISTING** | no constructor carries secret bytes; out of scope |
| 28 | visual baselines: 10 scenes, `differences.md` is a CI gate | CTO | **IN SCOPE** | §4.4, approved by a person via `npm run visual:approve` |
| 29 | new page has no visual scene | CTO (question) | **NEW REQUIREMENT** — declined | not requested; the copy is pinned by unit tests |

Counts: 24 IN SCOPE (two of those human-approved), 3 CONSTRAINT CORRECTION,
3 PRE-EXISTING, 1 NEW REQUIREMENT declined. Two rounds of review would be the
signal to stop; rev 2 addresses every blocker, so one more round is warranted
and then this stops regardless of what it finds unless it is substantive.
 
One finding was raised against the *reviewer's* premise, not the design: the
CTO read `hcRepos` as needing to mutate the harness, and the PM read the
completion page's copy as contradicting a clause. Both are resolved in §4.1 and
§2.6 respectively.
