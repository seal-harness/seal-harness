# Setup wizard — skippable repository step, consistent buttons, four-step outline

**Status**: approved (2026-12-07, operator) — frozen. Changes require a scope
change request, not a review fix.
**Branch**: `feat/setup-repo-step`
**Scope**: Three reportable defects in the first-run setup wizard: the optional
repository step reads as a mandatory one, its buttons do not match the fields
beside them, and the outline counts a step that is not a separate task.

**Scope change this records** (operator-approved 2026-12-07): PR #419's frozen
requirements say "a fifth page, after 'Connect it'" and "the progress bar and
the 'Step N of …' wording count five steps". The operator has replaced that with
**four** steps, by merging the Connect page into the provider page. The
repository step becomes step 4, and the repository behaviour in #419's
requirements is otherwise unchanged. That document's repo-step behaviour still
governs; only its step *count* and the existence of a separate Connect page are
superseded here.

> **What this document is.** The operator's review surface: complete
> user-facing behaviour, nothing else. ~2 minutes to review.

## Needs your call (3)

All three were answered **"defaults"** by the operator on 2026-12-07, so the
decisions are frozen into the Behaviour section below:

1. **`Connect it` leaves the outline** — the provider page is the whole task.
2. **A failed provider test keeps its advice on one page**, collapsed under the
   outcome card, so fixing it is one click away.
3. **`Add repository` stays primary; `Not now` becomes an equal-size outlined
   button** beside it, and nothing on the page is greyed out as discouraged.

## Behaviour

### The optional repository step offers a real way out

- The step offers **Not now** beside **Add repository**, as a full-size
  button of the same height as every other button on the page. It is not
  smaller, not greyed out, not underlined, and not pushed to the far right
  away from the action it is an alternative to.
- **Not now** goes to the completion page and is not asked again in that
  visit, exactly as today.
- It is offered in **every** state of the step: the empty form, adding, added
  and checkable, a failed check, a failed add, a failed token replacement, a
  check that did not answer, and an unreadable repository list. No state is a
  dead end.
- On a narrow window the two buttons wrap rather than one being pushed out of
  reach. Both are reachable without scrolling the page sideways.

### Every button in the wizard is the same size as its neighbours

- A button that sits on the same row as a text field, a dropdown, or another
  button is the **same height** as it. The reference height is the fields':
  44 px.
- A button does not change size when its label changes. `Save and test`
  becoming `Save and test again`, or `Continue` becoming `Continue anyway`,
  does not make the button taller or shorter, and does not change the height of
  anything beside it or make the row wrap.

  **Operator-approved, 2026-12-07 (scope clarification, not an expansion; the
operator confirmed the withdrawal when asked):** the
  clause above originally read "…or push its neighbours sideways". That half is
  withdrawn, because it cannot be honoured: `.seal .btn` is
  `height:44px; padding:0 16px; white-space:nowrap; flex-shrink:0` with **no
  width** (`seal.css:80`), so a longer label necessarily widens the button —
  which is normal button behaviour and is what the requirement's own examples
  produce. What is kept is the part that protects the layout: the height never
  changes, no neighbour's height changes, and nothing wraps.
- The same action looks the same on every page: a primary action is the
  filled accent button, a secondary action is the outlined button, and an
  alternative to the primary is an outlined button, not underlined text.
- This covers, at least, `Use this model` beside the model dropdown, the
  `Check again` beside the replacement-token field, the `Check again` and
  `Copy report` on failure cards, and every footer button on every page.

### The outline counts four steps, not five

- The left outline reads: **Protect this page → Create your vault → Choose a
  provider → Add a repository**.
- **Connect it** is gone, because choosing a provider and connecting it are
  one task, done on one page.
- The provider page carries everything connect had: the key (or, for a local
  Ollama, no key), the optional address, the **Save and test** action, the
  test's outcome, the model chosen for new sessions, the vault-is-locked
  recovery, and the knowingly-continue options.
- **Finish setup** sits on the provider page and goes to the repository step.
- Every eyebrow reads "Step N of 4", and the progress bar has four cells.

### The completion page still reports everything it reported

- The completion page keeps all five of its rows: Access, Vault, Provider,
  Model, Repository. Merging two wizard pages does not merge two checks — the
  provider's outcome and the chosen model are still reported separately.
- Its eyebrow keeps counting the rows it shows ("N of 5 checks passed"), since
  that counts checks, not steps.

## What the user sees

The repository step, empty:

```
Step 4 of 4   ▬▬▬▬

Add a repository
Seal can clone a GitHub repository into a session's working directory.
Optional: you can add one later in Settings.
…
┌──────────────────────────────────────────────────────────────┐
│  [ Add repository ]      [ Not now ]                         │
└──────────────────────────────────────────────────────────────┘
```

The provider page, a local Ollama that needs no key, tested:

```
Step 3 of 4   ▬▬▬

Choose a provider
…
  ( ) Anthropic        Claude models. Needs an API key.
  (•) Ollama (local)   Models on this machine. No key needed.
…
┌──────────────────────────────────────────────────────────────┐
│  ✓ Connected to Ollama (local)   9 models · 41 ms            │
│  Model for new sessions [ gemma4:31b ▾ ] [ Use this model ]   │
└──────────────────────────────────────────────────────────────┘
┌──────────────────────────────────────────────────────────────┐
│  [ Finish setup ]   [ Back ]                                 │
└──────────────────────────────────────────────────────────────┘
```

## Constraints

- **No behaviour change beyond the layout.** The same requests are made, in
  the same order, with the same bodies. A person who knows the wizard can
  still do every task it offers today.
- **A failed provider test still says the same fixed words** and still never
  repeats what the provider said, and never shows a key.
- **No state is a dead end.** Every page offers a way forward and, where it
  offered one before, a way back.
- **The wizard never requires a repository**, and nothing about the repository
  step can block the completion page.
- **The token never appears** in a page, a log line, an API response or a
  report.
- **Narrow and short windows keep working**: at 420 px wide, and at 700 px
  tall, every page's primary action is reachable.

## Out of scope

- Changing what the setup steps *do* — the vault, the provider list, the
  repository form and their failure wordings are as they are.
- The completion page's content, beyond its eyebrow continuing to count rows.
- The old web app (`?ui=old`), which `docs/superpowers/plans/2026-12-07-remove-old-ui.md`
  retires separately.
- Adding a "Back" control to the vault step, or a fifth step for anything.
- The Settings pages' own buttons, which are not part of the wizard.

## Done when

1. The repository step offers **Not now** as a full-size, same-height button
   in every state, and pressing it reaches the completion page.
2. No button in the wizard differs in height from the field or button beside
   it, and no button changes size when its label changes.
3. `Use this model` is the same height as the model dropdown next to it.
4. The outline reads four steps, and no page is titled "Connect …" or shows a
   fifth step.
5. The provider page alone carries key, address, test, outcome, model choice,
   vault recovery, and **Finish setup**; a test on it reaches the repository
   step.
6. The completion page still shows five rows and still reports the provider
   and the model separately.
7. `make check` is green, the browser suite is green, and a person has walked
   the wizard and seen the three changes.

## Notes for the design phase (NOT requirements)

- Measured on the built app in Chromium at 1280×900: `.input`/`.select` are
  **44px**; `.btn-sm` is **32px** (`Use this model`, `Check again`,
  `Copy report`); footer buttons are 44px. `Not now` is currently
  `btn btn-quiet push` — muted grey, underlined, `margin-left:auto` — and at
  420×760 its box is at y=1341 in a 760px viewport.
- 33 `btn-sm` sites exist in `ui/setup/`; the merge must not simply promote
  them all, because inside a `.fail-actions` row a 32px button beside a 32px
  button is already consistent.
- `ConnectStep`'s state lives in `core/setup/flow.ts` as `ConnectState`, with
  `toConnect` / `back` / `toKey` / `reopenForKey` moving between pages.
  Merging the pages is mostly a question of which of those cease to exist.
- `ProviderStep` is 94 lines and `ConnectStep` is 132; `ConnectResult` is
  where the outcome is rendered and is already a separate component.
- The rail, the four eyebrows and `progress()` hardcode their counts
  (`rail.ts`, and one eyebrow literal per page).
- `DoneStep`'s row list is independent of the rail; `DoneStep.test.tsx:56`
  asserts "3 of 5 checks passed" over five rows.
- `SetupGate.test.tsx` drives `Continue with Anthropic` then `Save and test`
  across two pages; that becomes one page.
- Five e2e specs press `Continue with …` then `Use … and test`; each loses one
  press. `e2e/26-access-setup.spec.ts` also presses a rail "go back" link
  whose target disappears.
- The visual check's `Onb4*` scenes (9 of them) drive the connect page and
  will each need re-pointing; `approved.json` is empty, so they are reported,
  not gated — but `differences.md` is a CI gate and must be regenerated.
- `core/setup/report.ts` maps `connect` to the step name "Connect it"; the
  report's step name follows the outline.
