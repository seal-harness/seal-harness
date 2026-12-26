# Implementation plan — optional repository step in the setup wizard

<!-- design: docs/superpowers/specs/2026-12-06-setup-repo-step-design.md (rev 3) -->
<!-- requirements: docs/superpowers/requirements/2026-12-06-setup-repo-step-requirements.md (frozen, operator-approved) -->
<!-- branch: feat/setup-repo-step -->
<!-- drafted: 2026-12-06 -->

## Gate status

Design review gate: **not a clean pass.** Round 1: 5/5 NEEDS_REVISION. Round 2:
2 NEEDS_REVISION (PM, CTO), 3 timeouts (Architect, Designer, Security — the same
three that timed out in round 1). All 36 findings are triaged in the design's
§9 and revision log, every blocker was re-verified against `file:line` before
being accepted, and all are fixed in rev 3. **The operator was told the gate was
not clean and chose to proceed to planning.**

This plan is therefore measured against the design, not against a claim of
approval that does not exist.

## What this builds

A fifth, optional page in the first-run wizard that stores a GitHub personal
access token under a name the person chooses and registers one repository that
signs in with it — combining what Settings does in two steps, with the access
check run on the page.

One sentence of value (the requirements' premise): **two Settings tasks and two
forms become one page and one request.**

## Verified baseline (measured on this branch, not assumed)

| Fact | How verified | Result |
|---|---|---|
| `POST /api/repos` stores the token then registers, in that order | read `handleRepoCreate`, `API.hs:3197-3234` | `vhPut` at `:3212`, `rrhMutate` at `:3216` |
| A `PUT` with the same vault key keeps sibling repos | read `handleRepoUpdate`, `API.hs:3246-3335` | `kindChanged`/`needsNewSecret` false ⇒ `mOldVaultKey = Nothing` ⇒ no delete |
| `required: false` cannot gate the wizard | read `isSatisfied`, `State.hs:174` | `not (stRequired step) || stStatus step == StepReady` |
| `newRepoBody` omits `token` when `secret` is non-empty | read `repos.ts:98,104`; pinned by `repos.test.ts:47-57` | confirmed — hence a second builder |
| `emptyNewRepo()` defaults to `'deploy_key'` | read `repos.ts:57` | confirmed — hence the `'pat'` seed |
| `finish()` patches `page: 'done'` | read `flow.ts:259-262` | confirmed — hence the reachability fix |
| `useLive()` throws outside `LiveProvider` | read `bind/live.tsx:12-15`; `app/main.tsx:95` vs `:108` | confirmed — `SetupGate` is outside it |
| `createResource` reloads at construction | read `resources/resource.ts:25` | confirmed — hence lazy construction |
| The visual harness fails on an unanswered request | read `e2e/visual/serve.ts:58`, `scene.ts:89` | confirmed |
| `make check` = build + test + lint + frontend-test | `Makefile:39` | confirmed; e2e and visual are separate |
| Haskell coverage is reported, not gated | `.coverage-thresholds.json` `haskell.gated` | `false` |
| `rail.ts` hardcodes 4 steps; `progress()` 4 slots | read `rail.ts:3-23` | confirmed |
| e2e spec numbers 42/43/44 are free | `ls frontend/e2e/*.spec.ts` | `41-links` is the highest |
| `seal repo list` exists | `Command/Repo.hs:93` | confirmed — R0's advice is real |
| No `repos.toml` editor in Settings | `RepositoriesPage.tsx:60` → `EditorLoadFailed` | confirmed — R0 must not say "in Settings" |

## Scope

In: `Seal.Setup.State`, `Seal.Gateway.Setup`, `Seal.Gateway.API` (one field),
`core/setup/flow.ts`, `core/settings/repos.ts`, `ui/setup/{RepositoryStep,rail,SetupGate,DoneStep}.tsx|ts`,
`lib/setupSteps.ts` (one filter), the specs named below, four e2e helpers, three
new e2e specs, two visual fixtures.

Out: everything in the requirements' "Out of scope", plus the pre-existing items
the design files separately (uncapped `collectBody`; no server-side secret-name
validation; the flat vault namespace with no ownership).

## Work units

Four commits, landed **(d) → (a) → (b) → (c)**. Each is green on its own under
`make check`; the *order* is what constrains them, not a dependency chain.

> **Why (d) first:** landing the server row before the old app's filter makes
> the previous wizard rest its pointer on a step it cannot render — the dead-end
> requirement 7 forbids.

---

### WU-D — the previous app skips an optional step it cannot render

**Files:** `frontend/src/lib/setupSteps.ts`, `frontend/src/lib/__tests__/setupSteps.test.ts`.

**TDD order (RED then GREEN):**
1. RED — in `setupSteps.test.ts`, add two cases to `describe('firstIncompleteStepIndex')`:
   - an optional `pending` step after two `ready` required steps returns `null`;
   - an optional `pending` step *before* a required `pending` one returns the required one's index.
   Run: both fail (today the first returns the optional step's index).
2. GREEN — change the predicate:
   `findIndex((step) => step.required && step.status !== 'ready')`, with the
   comment from design §3.
3. The four existing `firstIncompleteStepIndex` cases still pass (**verified**:
   `wireSteps` at `setupSteps.test.ts:15-43` are all `required: true`).
4. Run `npm --prefix frontend test`.

**DoD:** the two new cases pass; `setupSteps.test.ts` fully green; `npm run build`
(tsc) clean; nothing else in the file changes — the previous app's registry does
**not** gain the step.

**Why this unit is first and separable:** it touches no other file and fixes a
defect that exists the moment WU-A lands, not before. It is also the only
change to the `?ui=old` app in the whole feature.

---

### WU-A — the server's setup state gains the optional step

**Files:** `src/Seal/Setup/State.hs`, `src/Seal/Gateway/Setup.hs`,
`src/Seal/Gateway/API.hs` (one field at `setupEnv`), `test/Seal/Setup/StateSpec.hs`,
`test/Seal/Gateway/SetupApiSpec.hs`.

**TDD order (RED then GREEN):**
1. RED — `StateSpec.hs`:
   - S1: an empty install reports three steps; the third is `not required`,
     `pending`, code `no_repository`;
   - S2: `siRepoCount = 1` ⇒ `ready`, code `repository_set_up`, detail `"Set up."`;
   - S3: `siRepoProblem = True` ⇒ `blocked`, code `repositories_unreadable`,
     detail in tilde form at most (assert `not . T.isInfixOf "/home/alice"`, as
     the existing V1 case does at `:63`);
   - S4: `ssRequiredComplete` is unaffected by the optional row in **all three**
     states — assert it equals the required rows' verdict in each;
   - fix `:41-42` (`[StepPending, StepPending]` → three) and `:432` (`inputsFor`
     gains the two fields);
   - rewrite `:317-320` to three ids and `map stRequired == [True,True,False]`.
   Run `make test` — fails to compile (`SetupInputs` has no new fields) and the
   arity cases fail.
2. GREEN — `State.hs`: add `siRepoCount :: Int`, `siRepoProblem :: Bool`; add
   `repositoryStepId`, `classifyRepository`, and `steps = [vault, provider, repository]`;
   `emptySetupInputs` gains the two fields at 0/False. **`isSatisfied` is not touched.**
3. RED — `SetupApiSpec.hs`: A1 (`GET /api/setup` has a third step, `required: false`);
   A2 (`hcRepos = Right [oneRepo]` ⇒ `ready`); A3 (`hcRepos = Left "…"` ⇒
   `blocked` + code, and `required_complete == (vault ready && provider ready)`
   in both R0 and R2). Add `hcRepos :: Either Text [SourceRepo]` to
   `HarnessConfig` and wire `rrhList = pure (hcRepos config)` at `:594-597`;
   import `Seal.SourceControl.Repo (SourceRepo (..), RepoCredential (..), mkRepoId, VcsKind)`.
4. GREEN — `Setup.hs`: `SetupEnv` gains `seRepoRegistry :: RepoRegistryHandle`;
   `handleSetupState` reads it **wrapped**:

   ```haskell
   repos <- try @SomeException (rrhList (seRepoRegistry env))
   let (repoCount, repoProblem) = case repos of
         Right (Right rs) -> (length rs, False)
         _                -> (0, True)
   ```
   (`rrhList` can throw: `loadRepoRegistry`'s `TIO.readFile` raises where only
   parse failures become `Left` — `Registry.hs:44-54`.) `API.hs`'s `setupEnv`
   gains `seRepoRegistry = adRepoRegistry deps` — the only construction site.
5. `make build && make test && make lint`.

**DoD:** S1-S5 and A1-A3 pass; `make build` clean under `-Werror`;
`make lint` reports "No hints"; `SetupInputs`' three full record literals
(`State.hs:145`, `StateSpec.hs:432`, `Setup.hs:189`) all compile, so no field
was silently defaulted.

**Not in WU-A:** any frontend change. After this commit the wizard still shows
four steps (its rail is client-side) and the gate is correct — **verified**:
`unknownSteps` filters on `required` (`flow.ts:98-99`).

---

### WU-B — the page, the flow, and the helpers

**Files:** `frontend/src/core/settings/repos.ts`, `frontend/src/core/setup/flow.ts`,
`frontend/src/ui/setup/RepositoryStep.tsx` (new), `frontend/src/ui/setup/rail.ts`,
`frontend/src/ui/setup/SetupGate.tsx`, `frontend/src/ui/setup/parts.tsx` (RailStep `id`),
`frontend/src/ui/setup/testing.ts` (if needed),
`frontend/src/core/settings/repos.test.ts`, `frontend/src/core/setup/flow.test.ts`,
`frontend/src/ui/setup/RepositoryStep.test.tsx` (new),
`frontend/src/ui/setup/rail.test.ts` (new),
`frontend/src/ui/setup/SetupGate.test.tsx`,
`frontend/e2e/fixtures.ts`, `frontend/e2e/09-lifecycle.spec.ts`,
`frontend/e2e/22-composer-restart.spec.ts`, `frontend/e2e/34-live-without-reloading.spec.ts`.

> This unit is larger than the others because `rail.ts`'s `repository` entry and
> the five-slot `progress()` **cannot** be separated from the page: `SetupGate`'s
> `case 'repository'` needs `SetupStepId` to include it, and the page's
> "Step 5 of 5" needs `progress(5)`. Splitting them would make this commit
> unable to typecheck.

**TDD order (RED then GREEN):**

1. RED — `repos.test.ts` (pure rules):
   - **R1** `wizardRepoBody` **sends `token`** and sets `credential.kind === 'pat'` — the guard for the defect the gate caught;
   - **R2** its `vault_key` is the typed name, verbatim, and its `id` is the typed id when given, else `repoIdFor(name)`;
   - **R3** `newRepoBody` is unchanged — the existing case at `:47-57` passes untouched;
   - **R4** `tokenNameProblem`: each `secretNameProblem` case; every name in
     `SEAL_VAULT_KEYS` refused; `PROVIDER_APIKEY_X` and `TELEGRAM_BOT_TOKEN_X`
     refused; `telegram_bot_token` (lower case) refused; `github-pat`,
     `GitHub-PAT`, `my-github-pat` accepted;
   - **R5** `wizardRepoProblem`: bad owner/name, bad token name, missing token.

2. GREEN — `repos.ts`: add `wizardRepoBody`, `SEAL_VAULT_KEYS`,
   `SEAL_VAULT_KEY_PREFIXES`, `tokenNameProblem`, `wizardRepoProblem`.
   **`newRepoBody` is not touched.**

3. RED — `flow.test.ts`:
   - **F1** `addRepo` posts `wizardRepoBody`'s body, then checks that id;
   - **F2** a failed check leaves `added` with the cause, not `failed`;
   - **F3** `replaceToken` re-sends the **same** `vault_key` with the new token (via `repoChangeBody`);
   - **F4** `finish()` → `page: 'repository'`; `skipRepo()` → `'done'`;
   - **F5** `checkRepo` does not start a second check while one is `checking`;
   - **F6** a `vault_locked` answer gives `vaultClosedIn(...) === 'locked'`, and `vaultClosed` on `ConnectState` is unchanged;
   - fix `:145-149`, which asserts `{ page: 'done' }` after `finish()`.

4. GREEN — `flow.ts`: `SetupPage` gains `'repository'`; `KNOWN_STEPS` gains it;
   `RepoStepState` as designed (`added` carries `repo: Repo` and `check`;
   `failed` carries `stage`); the five actions; `finish()` → `'repository'`;
   `skipRepo()`, `toRepository()`; `vaultClosedIn` + the `vaultClosed` wrapper;
   the lazily-built repo resource (design §2.7) with **no** `useLive`.

5. RED — `rail.test.ts`: `progress(5, true)` → five cells, `bad` last;
   `progress(2)` → `['on','on','off','off','off']`.

6. GREEN — `rail.ts`: five `STEPS`, `SetupStepId` gains `'repository'`,
   `progress` derives from `STEPS`, `setupRail` emits `id`.
   `parts.tsx`'s `RailStep` gains `id`.

7. RED — `RepositoryStep.test.tsx` (new): one case per row of design §2.3's
   state table, plus: a failed check never renders the token; the disabled Add
   names its reason through `aria-describedby`; the outcome lands in a
   `role="status"` region; R0's card replaces the form. **Every state offers
   `Not now`** (the dead-end guard).

8. GREEN — `RepositoryStep.tsx`.

9. RED — `SetupGate.test.tsx`: `back()` gives `provider`, `connect` and
   `repository` their own actions by id; `repoFailed` sets the rail line.

10. GREEN — `SetupGate.tsx`: `case 'repository'`; `case 'done'` unchanged except
    the props it now passes. **`back()` stays a closure inside the component**,
    keyed by id rather than position:

    ```tsx
    const back = (rail: RailStep[]): RailStep[] => rail.map((r) => (r.state !== 'done' || !r.id ? r
      : r.id === 'provider' ? { ...r, onOpen: flow.back }
      : r.id === 'connect' && card ? { ...r, onOpen: flow.toKey }
      : r.id === 'repository' ? { ...r, onOpen: flow.toRepository }
      : r))
    ```

    It **cannot** move to a module-level `BACK_TO` map: it closes over `flow`
    and `card`, both component scope (`SetupGate.tsx:64-67`). Ids replace the
    positions; the closure stays.

11. **E2E helpers** — add a **Not now** press between **Finish setup** and
    **Open Seal without sending** in `fixtures.ts:84`, `09-lifecycle.spec.ts:51`,
    `22-composer-restart.spec.ts:34`, `34-live-without-reloading.spec.ts:35`.
    Without this the shared worker fixture times out and most of the browser
    suite is red on this commit.

12. `npm --prefix frontend test && npm --prefix frontend run build`.

**DoD:** R1-R5, F1-F6, the rail cases, every §2.3 state case and the
`SetupGate` back-target cases pass; `tsc` clean; the four e2e helpers updated;
**no `useLive` anywhere in the wizard**.

---

### WU-C — the completion page and the four existing eyebrows

**Files:** `frontend/src/ui/setup/DoneStep.tsx`, `PasskeyStep.tsx`,
`VaultStep.tsx`, `ProviderStep.tsx`, `ConnectStep.tsx`,
`frontend/src/ui/setup/DoneStep.test.tsx`,
`frontend/e2e/visual/fixtures.ts`, `frontend/e2e/visual/notes.ts`.

**TDD order (RED then GREEN):**
1. RED — `DoneStep.test.tsx` (fix `show()` at `:28` for the new props first, then):
   - **D1** "3 of 4 checks passed" → **"3 of 5 checks passed"**;
   - **D2** Repository row `ok` says "Set up.";
   - **D3** a skipped repository renders `'none'`: **no marker glyph, no pill, no "Needs a look" aria-label** (requirement 6);
   - **D4** a failed read renders `bad` "could not be read", never "None yet";
   - **D5** `allOk` is false when any row is `bad` **or** `warn`;
   - **D6** "All steps passed" replaces "All four steps passed".
2. GREEN — `DoneStep.tsx`: `Row` gains `required` and a `'none'` tone
   (`MARK`/`PILL`/`PILL_TEXT`/`MARK_LABEL` each gain a branch); the Repository
   row's three states; `allOk` as above; the `bad` progress slot follows the
   failing row; the rail's `done` object gains `repository`.
3. GREEN — the four eyebrows say "of 5".
4. RED — visual fixtures: `setupState` at `fixtures.ts:243` gains the repository
   row; `notes.ts:148` and `differences.md:177`'s quoted string updates.
5. `npm --prefix frontend test`.

**DoD:** D1-D6 pass; the four eyebrows read "of 5"; `make check` green end to end.

**Not in WU-C:** any new visual scene for the repository page (declined — a new
requirement, not requested), and `appApi()` needs no `/api/repos` key **because
WU-B builds the resource lazily** — verified by the visual run staying green.

---

### WU-E — the three e2e specs (after WU-A..C)

**Files:** `frontend/e2e/01-setup.spec.ts` (amended),
`frontend/e2e/42-setup-repository.spec.ts` (new),
`frontend/e2e/43-setup-repository-rejected.spec.ts` (new),
`frontend/e2e/44-setup-repository-unseen.spec.ts` (new).

One file per flow, each `test.use({ setUpGateway: false })` — `setUpGateway` is
worker-scoped and file-wide (`fixtures.ts:30`) with one cached gateway per worker
(`:36`), so two cases in one such file may share a gateway whose wizard the first
already consumed. No registration is needed: `playwright.config.ts:19` is
`testDir: './e2e'` with the default `testMatch`.

| File | Flow | DoD |
|---|---|---|
| `01-setup` | after Connect press **Not now** → completion says "None yet" → **Open Seal without sending** → reload stays in the app | 2 |
| `42` | vault → provider → connect → **Add repository** (`acme`/`e2e-readable`/`ghp_e2e-readable`) → "Seal can read this repository" + `ms · over HTTPS` → Continue → "Set up"; then `GET /api/secrets` contains the typed name | 1, 3 |
| `43` | same with `REJECTED_TOKEN` → the fixed sentence, the token absent from the page, then a good token in place → the check passes without re-adding | 4 |
| `44` | same with `MISSING_OWNER` → the sentence names the owner and repository | 5 |

**DoD:** all four green (`make e2e`, local-only — CI does not run it).

---

### WU-F — the human run, then the PR

1. **DoD 8's manual leg.** `make serve` against a real `~/.seal`; walk
   vault → provider → connect → repository; paste a real GitHub PAT and see the
   success sentence; revoke it and see the rejection sentence. Record it in the
   PR's *How this was verified*. A person must have run it before the PR is
   marked ready — "the tests pass" does not satisfy this.
2. `make check` (build + test + lint + frontend-test) green.
3. `make e2e` green locally; `npm run test:visual` — and if `differences.md`
   changed, a person looks at the new pictures and `npm run visual:approve`.
4. `.coverage-thresholds.json`'s enforcement command is `make coverage`; run it
   and record its output. Haskell's figure is **reported, not gated**
   (`haskell.gated: false`). The frontend's two **are** gated —
   `src/core`: lines 90 / branches 76 / functions 86 / statements 86; `src/ui`:
   lines 17 (`frontend/vitest.config.ts:92-95`). Those are **floors, not
   ceilings**: new `core/` code that its tests cover raises the figure, and new
   code that its tests do not cover lowers it and **fails the gate**. So the
   question is not "should we raise the threshold" but "is every new `core/`
   branch tested" — which §WU-B's R1-R5 and F1-F6 are there to answer. Raising
   the recorded figures is a separate follow-up, per that file's own note.
5. Draft PR from the start (`--draft`, body from the template, never `--fill`),
   `Closes #NN`, *User impact* written first for a reviewer who has not read the
   diff.

## Requirement → work unit

| Requirement (verbatim) | Unit |
|---|---|
| "a fifth page, after 'Connect it'" | WU-B |
| "It is optional … never wait for it" | WU-A (S4), WU-B (F4) |
| "**'Not now'** … is not asked again in that visit" | WU-B (page), WU-E (`01-setup`) |
| "owner and name, or pasting a whole repository address" | WU-B (page reuses `splitAddress`) |
| "**the token it signs in with**, typed once, and **a name to keep it under**" | WU-B (R1, R2, R5) |
| "**the name in Seal**" | WU-B (R2, page) |
| "**Success, and Seal can read** … how long the check took" | WU-B, WU-E (`42`) |
| "**Registered, but Seal cannot read** … **Replace the token**" | WU-B (page), WU-E (`43`) |
| "**Failure before anything is stored** … which field" | WU-B (R5) |
| "**A token that could not be stored** … reopen the vault" | WU-B (`vaultClosedIn`, F6) |
| "**Repository** row: 'Set up' … otherwise 'None yet' + **Fix this**" | WU-C (D2, D3) |
| "the heading … counts only the steps setup requires" | WU-C (D5) |
| "**'N of … checks'** … count five steps" | WU-C (D1) |
| "**the token is never shown again**" | WU-B (page clears; test), WU-E (`43`) |
| "**replaced the value of the same secret**" | WU-B (F3) |
| "**Seal's own setup state gains the step, marked not required**" | WU-A |
| "**The previous web app … must never rest on a step it cannot render**" | WU-D |
| DoD 1-8 | WU-E (1,2,3,4,5), WU-C (6), WU-D (7), WU-F (8) |

## Risks

| Risk | Mitigation |
|---|---|
| The rev-1 defect returns (a typed name silently means "reuse", so no token is sent) | `wizardRepoBody` is separate and **R1** asserts the `token` field; **R3** pins that `newRepoBody` is untouched |
| A typed token name overwrites a provider or channel credential | `tokenNameProblem` refuses Seal's own keys; **R4** covers every one, plus case-insensitivity; the list's hand-maintained nature is stated in the design |
| A state with no exit | every state offers **Not now**; the page test asserts it |
| The e2e suite goes red on (b) | the four helpers are in (b)'s file list (§WU-B step 11) |
| The visual suite goes red | the resource is built lazily, so signed-in scenes make no new request; `setupState` gains the row |
| The old app dead-ends before (d) lands | (d) lands first, and it is green alone |
| `-Wmissing-fields` breaks the build on the new `SetupInputs` fields | the three full literals are enumerated and in WU-A's DoD |

## Rollback

Four independent reverts, in reverse landing order. (a) is the only one with a
server-visible effect (`GET /api/setup` gains a row); a client built before it
tolerates the extra row via `resolveRail`/`unknownSteps`, and a client built
after it tolerates its absence via `stepOf` returning `undefined`. Nothing is a
data migration.
