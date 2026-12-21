# Setup wizard: add a remote execution machine (optional last step) — Requirements

**Status**: approved (2026-12-17, operator) — frozen. Changes require a scope
change request, not a review fix.
**Branch**: `feat/setup-machines-step` (off `main`)
**Scope**: A new, optional step at the end of the first-run setup wizard where
the operator can add one or more remote execution machines (the same machines
Settings › Machines manages), and make a one-time, recorded choice of whether
commands may run on this machine (local execution).

> **What this document is.** The operator's review surface: complete
> user-facing behaviour, nothing else. ~2 minutes to review.

## Decisions taken at approval (2026-12-17)

1. **Where the step sits** — last, after "Add a repository", as step 5 of 5.
   The four existing steps keep their order and their wording.
2. **A machine must be reachable to be saved** — the same rule as Settings ›
   Machines: Seal stores a machine only after Test connection has actually
   reached it, and an unknown host key is pinned only by the person confirming
   its fingerprint.
3. **The step also makes the local-execution choice**, **once**, and the answer
   is **recorded** — a bootstrapping decision no web page or API request can
   change afterwards. See "The local-execution choice" below.
4. **Counts change 4 → 5** — the outline reads five steps, the eyebrows read
   "Step N of 5", the completion page gains a Machines row and counts five
   steps; the wizard's visual reference images are re-approved.

## Amendment (operator-directed, 2026-12-17 — supersedes the two clauses named)

The operator refined the local-execution choice in three ways:

- **Local is the unsafe answer, and the page says so prominently.** Running
  commands on this machine is the default today, but it is the riskier choice:
  it is emphasised with a warning, not a grey aside.
- **Refusing local requires a working SSH host.** Choosing "only on the machines
  you add" is allowed only when at least one machine has actually been reached
  (a passed Test connection) — not merely when one is named in the config.
- **Record once, not "changeable while unfinished".** The choice is recorded
  once and can never be changed from the web app afterwards. This **supersedes**
  the earlier sentence "While setup is still unfinished, the choice can still be
  changed from the machine page" and the Done-when item that encoded it. A
  record is only written when the operator presses the button that records it;
  an abandoned wizard writes nothing and the default stands.

---

## Behaviour

### Where the step sits

- The setup wizard gains a fifth page, after "Add a repository": **"Add a
  machine (optional)"**.
- Its machine list is **optional**: setup completes with no machine added, and
  nothing about the machine list blocks reaching the app.
- It appears once, at the end of a first run. A returning operator whose setup
  is already complete never sees the wizard again; adding or changing machines
  afterwards is done in Settings › Machines, as today.
- The page offers **"Add machine"** and **"Not now"**. "Not now" goes straight
  to the completion page and is not asked again in that visit.

### What the page collects

The same things Settings › Machines asks for a new machine, in the same words:

- **Name** in Seal (the name sessions are started on and the model passes),
  with the same naming rule and the same reserved names refused.
- **Host, user, port and workspace**, with the same hints and the same
  refusals (a port must be 1–65535, and a host that is this machine itself is
  refused).
- **How Seal signs in**: the same three choices Settings offers — an existing
  key file, a key Seal makes (its public half shown to be added to the remote
  machine's `authorized_keys`), or a password. A key with a passphrase asks for
  it once, and the passphrase goes to the vault, as in Settings.

Nothing typed on this page is kept by the page: the key or password is sent
once, to the vault.

### What the user sees after pressing Add machine

- **Test connection is part of the page**, as in Settings: Seal reaches the
  machine, reports what it found, and **only after it has actually reached the
  machine** can the machine be added. Editing a field the test depended on
  withdraws the pass, as in Settings.
- **An unpinned host key is a question for the person**: the page shows the
  fingerprint and asks for it to be confirmed (or cancelled) before the test
  can succeed. A refused or cancelled fingerprint adds nothing.
- **A machine Seal could not reach**: the page says why in plain words, adds
  nothing, and the form stays editable to try again or to leave it for
  Settings. Nothing is stored.
- **Success**: the page confirms the machine was added, and offers **Continue**
  (to the completion page) and **Add another machine** (back to an empty form).
  The wizard may end with none, one or several machines added.
- **A key or password that could not be stored** because the vault is not open:
  the page says so and offers the same "reopen the vault" action the other
  steps have.
- **Add another machine**: the second machine is added the same way as the
  first; a name already taken is refused before anything is sent.

### The local-execution choice (recorded once)

- The page asks one question, with two answers:

  **"Where may sessions run commands?"**
  - **"On this machine, and on the machines you add"** — local execution is
    allowed (today's default). This answer carries a **prominent warning**:
    commands run beside Seal itself, with the operator's files and keys, so a
    mistake reaches this machine; a separate machine is a real boundary; choose
    this only if there is no other machine to use.
  - **"Only on the machines you add"** — local execution is not allowed:
    `local` is then not offered to the operator or to the model, exactly as with
    `allow_localhost = false` today. This is the recommended answer.

- **"Only on the machines you add" can be chosen only when a machine has
  actually been reached** — one that a passed Test connection has proved
  reachable. With none, the answer is disabled and the page says why in plain
  words: "Add a machine and test it first: with local execution off, sessions
  can only run on a machine Seal has reached."
- **Nothing is written until the operator presses the button that records the
  choice** ("Record this choice"). Pressing it stores the answer; the page then
  shows it as recorded, read-only. Leaving the wizard without pressing it
  writes nothing, and today's default (local execution allowed) stands.
- **Once recorded, the choice is final for the web app.** No page in the app
  and no request the app can send can change it — there is no control in
  Settings › Machines for it, and a direct request is refused in so many words:
  "the local-execution choice has already been recorded. Change allow_localhost
  in ~/.seal/security.toml and restart seal serve." The page says, where the
  choice is made, that it is recorded once.
- After that, changing it is a terminal act only: a person edits
  `allow_localhost` in `~/.seal/security.toml` and restarts the gateway — the
  same way, and with the same words, as today.
- Turning local execution off when no machine is the default makes one of the
  machines the default, so new sessions have somewhere to run: with `local` off
  and no machine chosen, a new session would otherwise fail.
- A build that has no local executor at all (`-f remote-only-untrusted`) never
  offers local execution: the page shows only the "Only on the machines you
  add" answer and says this build has no local executor.

### The completion page

- Gains a **Machines** row: when one or more remote machines are registered it
  reads ready, naming how many there are; when there are none it reads
  "None yet — you can add one in Settings › Machines" without marking anything
  as failed (a skip is a skip, as for Repository). The row also states whether
  commands may run on this machine.
- A **Fix this** button on the Machines row goes back to the last optional
  step so a machine can be added after finishing.
- The heading's "all steps passed" wording counts only the steps setup
  requires, so an optional step left unset never makes a finished setup read
  as incomplete.
- The outline, the "Step N of 5" eyebrows and the progress bar count five
  steps. The "N of M checks passed" eyebrow keeps counting the **rows** it is
  next to (six once the Machines row exists): the number names the list the
  person is looking at, as it does today.
- The **Machines** row is never marked failed — a machine list that cannot be
  read is a warning, not a failure — so an optional step can never make a
  finished setup read as incomplete. (The existing Repository row keeps today's
  behaviour; that pre-existing inconsistency is tracked by its own issue.)

### Rules about secrets

- A key, a key passphrase or a password typed on this page is never shown again
  after it is stored, never written to a config file, and never appears in an
  error message, a report, or the page.
- The private half of a key Seal makes is never shown; only its public half is.

### What the rest of the app reports

- Seal's own setup state gains the machine step, marked **not required**, so
  anything reading setup state (the gate, the completion page, a support
  report) sees the same thing the wizard does.
- **No Settings behaviour changes**: Settings › Machines keeps its own Add/edit
  flows exactly as today; a machine added in the wizard appears there, editable
  and removable like any other. Settings › Machines gains no local-execution
  control.

## Constraints

- A machine is added only after Seal has actually reached it; a machine that
  was not reached is never stored, and the wizard never falls back to an
  unconnected save.
- An unknown host key is never trusted on the person's behalf: it is pinned
  only by an explicit confirmation of the fingerprint. A changed host key is
  refused outright, as everywhere else.
- A remote machine may never be this machine: a loopback host, or a host whose
  host key is this machine's own, is refused, as in Settings.
- Turning local execution off is only allowed with a machine Seal has actually
  reached, so Seal is never left with nowhere to run.
- The local-execution choice is recorded once. After it is recorded, no web page
  and no API request can change it — this is a state-level guarantee, not a UI
  convention.
- No agent-facing opcode may read or write `~/.seal/`; this step is a
  human-driven admin path, like the vault and provider steps.
- The machine list never blocks: no required step's status depends on it.
- Adding a machine here does not change the default machine, except when
  turning local execution off while no default is set.

## Out of scope

- Choosing the default machine from the wizard (beyond the one case above).
- Editing or deleting an existing machine from the wizard.
- Pre-pinning a host key non-interactively, or any unattended machine setup.
- Changing the local-execution choice from any web page after it is recorded.
- Re-offering the step to an operator whose setup is already complete, or a
  reusable `/setup` page.
- Any change to how sessions choose or report a machine.
- Any change to `machines.toml`'s format or to machine resolution.

## Done when

1. A first run reaches the machine page after the repository page, can add a
   machine that Seal has reached and tested, sees the page confirm it, and
   reaches the completion page; the machine then appears in Settings › Machines
   and can be chosen for a new session.
2. "Not now" reaches the completion page with no machine added, and setup reads
   as complete; a reload goes straight into the app.
3. Several machines can be added in one visit, and a second machine with a
   name already taken is refused before anything is sent.
4. A machine Seal cannot reach is not stored, and the page says so in plain
   words.
5. An unknown host key shows its fingerprint and is pinned only after the
   person confirms it; cancelling adds nothing.
6. The local-execution question shows a prominent warning on the "on this
   machine" answer, and "Only on the machines you add" is disabled with a plain
   sentence when no machine has been reached.
7. Pressing "Record this choice" with a reached machine records it; a new
   session's machine picker then no longer offers `local`, and with no default
   a machine becomes the default.
8. After the choice is recorded, no page and no API request can change it (a
   direct request is refused), Settings › Machines has no control for it, and
   leaving the wizard without recording writes nothing.
9. The completion page's Machines row reads ready when at least one machine is
   registered and "None yet" otherwise, states whether local execution is
   allowed, and its heading does not call an optional step a failure.
10. The outline, the "Step N of 5" eyebrows and the completion page all count
    five steps.
11. `make check` is green, and a person has run the flow against a real gateway
    and a real reachable SSH host (including a host-key confirmation and the
    local-execution choice) and seen it work.

## Notes for the design phase (NOT requirements)

- Everything the machine page does already exists as HTTP: `POST /api/machines`
  creates, `POST /api/machines/:name/test` reaches an unsaved machine by body
  (`TestMachineBody`), `POST /api/machines/:name/key` mints a pending key,
  `POST /api/machines/key/classify` gives the ed25519 warning, and
  `DELETE /api/machines/:name/key/:token` discards a pending key. The frontend
  wrapper is `frontend/src/core/machines/machines.ts` (`createMachinesPage`),
  and the form pieces are
  `frontend/src/ui/machines/{MachineFields,NewMachineEditor}.tsx`
  (`MachineFields`, `SshAuthentication`, `TestConnection`, `HostKeyPrompt`,
  `PassphrasePrompt`).
- The only durable evidence that a machine has actually been reached is
  `mfcOs` in `machines.toml`: `recordDiscoveredOs` writes it only after a
  passed Test connection, and only for a *saved* machine (`API.hs` `unless
  unsaved`), so a machine added from the wizard needs a test after it is
  saved before it counts as reached.
- The local-execution fact is `[untrusted_execution] allow_localhost` in
  `security.toml` (`Seal.Config.Security`: `SecurityConfig`/`scUntrustedExec`,
  `allowLocalhostFromSecurity`, `UntrustedExecFileConfig`, the one-way-writer
  precedent `raiseMode` / `restoreMode` + `ModeRaise`). `remote-only-untrusted`
  refuses boot on `allow_localhost = true` (`Seal.Tools.Exec.Untrusted`).
- The gateway holds `adSecurityConfig :: SecurityConfig` from boot; anything
  that must see a value written during the wizard has to read it afresh.
- `Seal.Setup.State` derives the wizard's steps (`deriveSetupState`,
  `classifyRepository` as the precedent for an optional step); `SetupInputs`
  takes values, not seams. `local` is implicit and is not a machine the
  operator added; an unparseable `machines.toml` must read as "could not be
  read", not "none yet".
- The step count is hard-coded in several places today:
  `frontend/src/ui/setup/rail.ts` (`STEPS`, `progress()`),
  `PasskeyStep.tsx:93`, `VaultStep.tsx:201`, `ProviderStep.tsx:120`,
  `RepositoryStep.tsx:189`, and `DoneStep.tsx`'s `ROW_STEP` map and four-cell
  `bar()`. `SetupGate.tsx` maps rail ids to back-links and `flow.ts` has
  `SetupPage` / `KNOWN_STEPS`.
- The e2e walkers that press **Finish setup** then **Not now** then **Open Seal
  without sending** — `frontend/e2e/fixtures.ts:83-87`,
  `setupToRepository.ts`, `01-setup.spec.ts`, `09-lifecycle.spec.ts`,
  `22-composer-restart.spec.ts`, `29-session-mark.spec.ts`,
  `34-live-without-reloading.spec.ts`, `42-setup-repository.spec.ts`, and
  `frontend/e2e/visual/scene-list.ts:206` — will need the extra "Not now".
- Visual reference images for the wizard (`Onb*`, `SetSetupCheck`) will change
  and need re-approval (`npm run visual:approve`).
