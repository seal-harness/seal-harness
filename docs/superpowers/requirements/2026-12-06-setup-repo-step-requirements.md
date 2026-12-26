# Setup wizard: add a repository (optional last step) — Requirements

**Status**: approved (2026-12-06, operator) — frozen. Changes require a scope
change request, not a review fix.

**Operator-approved amendments** (taken at approval, in place of the draft's
defaults):

1. **No "use a stored token" option.** This is a first-run step, so the vault
   holds no token yet; the page only ever collects a new token and its name.
2. **No secret-name collision check.** On a first run the vault is empty, so a
   typed name cannot collide; the page does not carry a refusal for it.
3. **The access check runs on the page**, so a repository Seal cannot read is
   found at setup time instead of at the first clone. A failed check keeps the
   person on the page with the failure stated plainly and a way to fix it in
   place; the step is still optional, so leaving it is allowed.
4. **GitHub personal access tokens only** — confirmed as the whole scope of
   this step.

**Operator-approved amendment (2026-12-06, during implementation)**: the step
allows **more than one repository**, and a first run may end with **none, one or
several**. "Adding more than one repository from the wizard" is therefore no
longer out of scope — a page that could not add a second trapped the
completion page's back link. The wizard still never *requires* a repository.

**Branch**: `feat/setup-repo-step` (off `main`)
**Scope**: A new, optional step at the end of the first-run setup wizard that
stores a GitHub personal access token in a reusable vault entry and registers
one repository that signs in with it.

> **What this document is.** The operator's review surface: complete
> user-facing behaviour, nothing else. ~2 minutes to review.

---

## Behaviour

### Where the step sits

- The setup wizard gains a fifth page, after "Connect it": **"Add a
  repository (optional)"**.
- It is **optional**. Setup is complete without it: the wizard's completion
  page and the gate's decision never wait for it, and nothing about it can
  block reaching the app.
- It appears once, at the end of a first run. A returning operator whose
  setup is already complete never sees the wizard again, so it is never
  re-offered; adding or changing repositories afterwards is done in
  Settings › Repositories, as today.
- The page offers **"Add repository"** and **"Not now"**. "Not now" goes
  straight to the completion page and is not asked again in that visit.

### What the page collects

One card, one button. It combines what Settings does in two steps (create a
token secret, then add a repository that uses it):

- **Repository owner and name**, or pasting a whole repository address
  (`https://github.com/owner/name`, `git@github.com:owner/name.git`, or
  `owner/name`), which fills both.
- **The token it signs in with**, typed once, and **a name to keep it under**
  in the vault. The name defaults to `github-pat` and follows the Secrets
  page's naming rule (letters, digits, dashes, underscores). That name is the
  reusable handle: Settings › Repositories can point another repository at it
  afterwards.
- **The name in Seal** — the repository's name inside Seal, defaulting to the
  repository name; asked for only when that name is already used.

The step registers the repository against **github.com** only. Sign-in is a
personal access token: deploy keys and bot accounts stay in Settings.

There is no "use a stored token" choice: this is a first-run step, so the vault
holds no token yet. There is likewise no collision refusal, for the same
reason — the name cannot already exist.

Nothing typed on this page is kept by the page. The token is sent once, to the
vault.

### What the user sees after pressing Add repository

- **Success, and Seal can read the repository:** the page confirms it, naming
  how long the check took and that it went over HTTPS. "Continue" moves to the
  completion page.
- **Registered, but Seal cannot read the repository:** the page stays on the
  step and says why in fixed words — a rejected or expired token, a repository
  the token cannot see, a token that can see the repository but not read its
  files, an organization that needs single sign-on, a rate limit, an
  unreachable github.com. This is the same wording Settings uses. The repository
  is registered, so **Check again** and **Replace the token** fix it in place
  without adding it again. **Continue** is also offered, because the step is
  optional: setup finishes with the repository registered but unreadable, and
  Settings › Repositories shows the same failure.
- **Failure before anything is stored:** the page says which field is wrong
  (owner/name, the name in Seal, the token name) and nothing is registered.
- **A token that could not be stored** because the vault is not open: the page
  says so and offers the same "reopen the vault" action the provider step has.

### The completion page

- Gains a **Repository** row: "Set up" when at least one repository is
  registered, otherwise "None yet — you can add one in Settings ›
  Repositories" with a **Fix this** button back to the repository page.
- The heading's "all steps passed" wording counts only the steps setup
  requires, so an optional step left unset never makes a finished setup read
  as incomplete.
- The progress bar and the "Step N of …"/"N of … checks" wording count five
  steps.

### Rules about the token

- The token is never shown again after it is stored, never written to a config
  file, and never appears in an error message, a report, or the page.
- The token is kept under the name the person typed, so it can be reused: a
  second repository added later in Settings › Repositories can name that same
  secret instead of pasting the token again.
- Replacing the token after a failed check replaces the value of the same
  secret, so every repository already using that name follows the new token.

### What the rest of the app reports

- Seal's own setup state gains the step, marked **not required**, so anything
  reading setup state (the gate, the completion page, a support report) sees
  the same thing the wizard does.
- The previous web app (`?ui=old`) keeps its four-step wizard. Its step
  pointer must never rest on a step it cannot render: an optional step that is
  not done is skipped, not shown as blocking. Today it would dead-end there.

## Constraints

- The token never leaves this machine except to the vault, and never appears in
  a log line, a report, or an API response.
- No agent-facing opcode may read or write `~/.seal/`; this step is a
  human-driven admin path, like the vault and provider steps.
- No existing Settings behaviour changes: the Repositories page keeps its own
  Add/edit flows, deploy keys, bot accounts, and access checks.
- The step never blocks: no required step's status depends on it.
- The access check runs before the step is done, so a repository Seal cannot
  read is not presented as set up. It never blocks leaving the step either —
  the step is optional, and an unreadable repository is a Settings matter.

## Out of scope

- Deploy keys, bot accounts, and changing a sign-in from the wizard.
- Choosing a token that is already in the vault (first run: there is none).
- Creating a token on GitHub, or a link that opens a prefilled token page.
- Choosing a branch, or cloning the repository, from the wizard. A session
  that wants a repository still picks one from its own page.
- Hosts other than github.com.
- Re-offering the step to an operator whose setup is already complete, or a
  reusable `/setup` page.

## Done when

1. A first run reaches the repository page after Connect, can add a repository
   with a newly named token, sees Seal confirm it can read the repository, and
   reaches the completion page.
2. "Not now" reaches the completion page with nothing registered, and setup
   reads as complete; a reload goes straight into the app.
3. A second repository in Settings can reuse the token the wizard stored, by
   picking its name.
4. A rejected token registers the repository, and the page says so in fixed
   words that never repeat what GitHub said and never show the token; typing a
   good token in place then makes the check pass without adding the repository
   again.
5. A repository the token cannot see is reported with its owner and name, as
   Settings reports it.
6. The completion page's Repository row shows "Set up" / "None yet" correctly,
   and its heading does not call an optional step a failure.
7. The previous web app's wizard does not dead-end on the new optional step.
8. `make check` is green, and a person has run the flow against a real gateway
   and seen it work — including the two failure wordings in 4 and 5.

## Notes for the design phase (NOT requirements)

- The server already has everything one request needs: `POST /api/repos` takes
  `credential: {kind: "pat", vault_key: <chosen name>}` plus `token`, stores
  the token in the vault under that exact name, then registers the repository.
  So "combine the two steps" needs no new endpoint.
- `POST /api/repos/:id/check` already answers with a cause code the frontend
  words itself (`CHECK_FAILURES` in `frontend/src/core/settings/repos.ts`), and
  Settings already checks a token repository immediately after Add.
- Pure helpers worth reusing rather than copying: `splitAddress`, `addressFor`,
  `repoIdFor`, `newRepoId`, `newRepoProblem`, `newRepoBody`,
  `usesToken`-adjacent logic, `secretNameProblem`, `checkFailureSentence`,
  `checkPassDetail` — all in `frontend/src/core/settings/repos.ts` and
  `frontend/src/core/settings/secrets.ts`.
- The step registry is the wizard's stated extension point: a
  `required: false` entry plus one page component. `Seal.Setup.State` derives
  the step; `frontend/src/ui/setup/rail.ts` needs five steps and `progress()`
  needs five slots (both hardcode four today).
- `frontend/src/ui/setup/SetupGate.tsx` maps rail index → "go back" target by
  position (`i === 2`, `i === 3`), which shifts when a fifth step is added.
- `frontend/e2e/01-setup.spec.ts` drives the real wizard and will need the new
  "Not now" press; a fresh gateway already has the fake github.com proxy
  (`frontend/e2e/fake-github.ts`, token `ghp_e2e-readable`), so the step can be
  driven for real there too.
