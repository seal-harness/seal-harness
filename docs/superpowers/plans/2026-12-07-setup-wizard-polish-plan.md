# Implementation plan — setup wizard polish (skip affordance, buttons, four-step outline)

<!-- design: docs/superpowers/specs/2026-12-07-setup-wizard-polish-design.md (rev 6; design gate APPROVED 5/5) -->
<!-- requirements: docs/superpowers/requirements/2026-12-07-setup-wizard-polish-requirements.md (frozen, operator-approved) -->
<!-- branch: feat/setup-repo-step -->
<!-- drafted: 2026-12-07, revised after four plan-gate rounds -->

## Gate status

- **Design review gate: APPROVED, 5/5**, three rounds. Triage of all 48 findings
  in the design's §12.
- **Plan review gate, round 1: FAIL** (Feasibility, Completeness) / PASS (Scope).
- **Plan review gate, round 2: FAIL** (Feasibility 1, Completeness 4) / PASS (Scope).
- **Plan review gate, round 3: FAIL** (Scope 1 — the collapse, now withdrawn;
  Feasibility 2; Completeness 4) — addressed.
- **Plan review gate, round 4: FAIL** (all three) — addressed.
- **Plan review gate, round 5: FAIL** (all three) — addressed in this revision.
- Round 6 pending. This gate has now caught four design defects the design gate
  missed (the collapse, the deleted `Back`, the conditional `Back`, and the
  dead-end vault page); its remaining findings have been citation and ownership
  errors rather than product errors.

## 0. What the plan-gate rounds changed

| # | Finding | Revision |
|---|---|---|
| 1 | WU-2's "compiling intermediate state" does not exist | WU-2 became indivisible (rail + flow + merged page together) |
| 2 | `SetupGate.test.tsx:38,52` owned by no unit | WU-2 |
| 3 | `ConnectStep.test.tsx` imports a deleted module; nobody said it moves | WU-2 |
| 4 | **`26-access-setup.spec.ts:41-42` mis-cited** — the rail click is `:39` and its heading `:40`; `:42` is the *skip* press the rest of the spec depends on, so following the plan deleted the skip path | corrected to `:37-40`; explicitly **`42` and `43` are kept** |
| 5 | vault-locked/missing recovery unverified | B13 |
| 6 | the 420/700 constraint unverified | B14 (new e2e spec) |
| 7 | WU-4 had no rollback | every unit now has one |
| 8 | `connectFailed` defined at `ConnectResult.tsx:35`, imported by `SetupGate.tsx:7` | corrected |
| 9 | "lint fails on unreferenced `connectRail`" — oxlint has no unused-export rule | `tsc` is the check |
| 10 | browser/e2e runs need the Nix shell | §2 precondition |
| 11 | **WU-2 breaks the e2e suite and the visual scenes, whose edits were in WU-3, so "each commit is green" was false** | **all e2e and visual edits move into WU-2**; WU-3 is copy + bar + report only |
| 12 | **`SignIn.tsx:78`** — a `btn-quiet` alternative exit in `ui/setup/`, in no file list and no B1 state | WU-1 + B1 |
| 13 | **requirement-map rows 1 and 2 overclaimed** what B3/B4 and B1/B2 verify | map corrected; two new assertions named |
| 14 | **the merged page's `failed` (stages `default`/`test`) and `connected` with `verified:false`** were in no state list and no test | B1's state list and B13 |
| 15 | WU-2's expected-compile-error list omitted `SetupGate.tsx:61` and `:10`; `flow.test.ts:87` unlisted | listed |
| 16 | `ProviderStep`'s new props omitted `onFinish` and the address ref | listed |
| 17 | B14 needs `test.use({ setUpGateway: false })` and its own worker; `06-layout.spec.ts` is not the right template for walking the wizard | stated |
| 18 | `ProviderStep.tsx:68` is rewritten in WU-2, so WU-3's citation for it is stale | noted in WU-3 |

### Plan-gate round 5 -> this revision

Round 5: **all three FAILED again.** Five real findings, two of them my own
fixes being wrong in the same way as the thing they replaced:

| # | Finding | Revision |
|---|---|---|
| 40 | **Rev 5's `Back` was conditional on `vaultReady === false`** — but `firstPage` sends a ready-vault person straight to `'provider'` (`flow.ts:196-198`), so in requirements:117's own mock the vault *is* ready and the restored `Back` was invisible exactly there | `Back` renders **always**; §3.2 |
| 41 | Landing on a ready vault is a dead end — `VaultStep.tsx:184-190` falls through to `null`, no button, no rail link. `Back` makes that reachable in the normal case | `VaultStep` gains a forward `Continue to providers` (§3.2.1); B18. Not the out-of-scope "Back on the vault step" — a forward control, required by the baseline's own "no state is a dead end" |
| 42 | B14 asserted the foot is **inside the viewport** at 420×700, which the plan's own baseline (`y=1341`) and `.is-slim .onb-scroll{overflow:visible}` (`seal.css:377`) contradict | B14 asserts **reachable** (scrolled to and clicked), which is what requirements:134 says |
| 43 | B15 was claimed twice; it **already exists** at `flow.test.ts:310-318` | re-pointed by WU-2, not written by WU-1 |
| 44 | B1's states still omitted `hasLink` and `confirmSkip`, and `providers: []` | all three listed |
| 45 | B16 had no file and no post-merge owner; the width-clause record was attributed to a design section that did not contain it | B16 lives in `buttons.browser.test.tsx`, re-pointed by WU-2; the withdrawal is now recorded in the **requirements** (operator decision, 2026-12-07) and in design §4.3 |
| 46 | the "Step N of 4" eyebrow had no gate | a `git grep "of 5"` gate in WU-3's DoD |
| 47 | `ConnectResult`'s mount assigned to both `ProviderStep` and `ProviderFields` | `ProviderFields`, per design §3.3/§3.4 |

### Plan-gate round 4 -> this revision

Round 4: **all three FAILED**. Seven real findings, including one where I had
deleted a control the frozen requirements show:

| # | Finding | Revision |
|---|---|---|
| 30 | **The plan deleted the provider page's `Back`**, which the requirements' own mock shows (`[ Finish setup ] [ Back ]`, requirements:117) and the Constraints require ("where it offered one before, a way back"). The design justified it with "the rail's vault row is the way back", which is **false** — `SetupGate.tsx:68-73` never gives the vault row an `onOpen` | **`Back` restored**, retargeted at a new `backToVault()` (design §3.2) |
| 31 | B16 was unsatisfiable: `.btn` has no width (`seal.css:80`), so a longer label must widen the button | B16 restated to the honest half — height invariance, no neighbour reflow, no wrap — and the width clause is recorded as **not honoured literally** (design §4.3) |
| 32 | B15 sat in `RepositoryStep.test.tsx` behind a stub `onSkip`, so "reaches the completion page" was never exercised | B15 moves to **`flow.test.ts`**, through the real flow |
| 33 | B1's states never render `linkParts:52`, `PasskeyStep:142,145` | `hasLink` and `confirmSkip` states added |
| 34 | B7 claimed in two files; `providerHint` is module-private to `SetupGate.tsx`, so `ProviderStep.test.tsx` cannot exercise it | B7 lives in **`SetupGate.test.tsx` only** |
| 35 | The design still instructed the withdrawn `Change` control in §12 rows 13/24/38 and §3.4's narration | all marked moot |
| 36 | `ConnectResult`'s required `name` prop reads the `name` state (`ConnectStep.tsx:123`), which §3.3 moved to `ProviderFields` while assigning `:123` to `ProviderStep` | `:123` belongs to **`ProviderFields`**; §3.3 and §3.4 corrected |
| 37 | `ProviderStep.tsx:61-65`'s existing primary was never removed, so the merged foot would have had two | WU-2 step 5 removes `:61-65` |
| 38 | `ProviderStep.tsx:68`'s eyebrow owned by no unit | WU-2 owns it |
| 39 | stale `rev 4` headers; `ConnectResult.tsx:41-52` → `:38-45`; `rail.ts:24` → `:20`; B14 had no viewport mechanism | corrected; B14 specifies `test.use({ viewport: { width: 420, height: 700 } })` |

### Plan-gate round 3 -> this revision

Round 3: **Scope FAILED for the first time**, together with Feasibility and
Completeness. Six real findings:

| # | Finding | Revision |
|---|---|---|
| 19 | **The provider-list collapse hides the six providers on first paint** (`preselect` runs on every `reload`, `flow.ts:253,257`), contradicting the requirements' mock | **withdrawn from the design** (rev 5 §3.1): the radiogroup is always visible, no `Change` control |
| 20 | WU-1 changes button sizes in scenes recorded in `differences.md`, and CI fails on drift; no WU-1 `test:visual` | WU-1 gains `e2e/visual` + a `test:visual` run and the regenerated `differences.md` |
| 21 | `ConnectStep.tsx:88-128` is the wrong span for `ProviderFields` (it contains `ConnectResult` and `Details`) | corrected to `:26-44` (state) and `:88-121` (fields) |
| 22 | Done-when 2's label-change clause has no test and no valid proof | **B16** added: a width assertion across a label change |
| 23 | B1's state lists never render `linkParts:52`, `PasskeyStep:142,145`, `ProviderStep:28,29` | those three states added |
| 24 | `ConnectStep.tsx:77`'s `Continue anyway` → `btn` owned by no unit | WU-2 step 5 |
| 25 | `fixtures.ts:80-81` spans the press that must survive | marked "`:81` kept" |
| 26 | `SetupGate.test.tsx:52` is an assertion, not a click | corrected |
| 27 | the expected-compile-error list named string literals that cannot error | corrected |
| 28 | `flow.test.ts` has `page:'connect'` at `:87`, `:132`, `:204` | all three listed |
| 29 | `ProviderFields` is optional internal tidying | kept, and §3 now says why (the keyed subtree must own the state) |

The Scope reviewer passed rounds 1 and 2 and confirmed the two additions a
planner might have invented — the four-cell completion bar and the narrow-window
spec — are required by frozen text, not creep. **In round 3 it failed the plan
for real scope creep**: the provider-list collapse I had invented. It was not in
the requirements, it hid the six providers on first paint, and it was removed
from the design rather than argued away. That is the gate doing its job.

Its remaining warning — label-change size invariance had no test — is now B16.

## What this builds

Three user-reported defects in the first-run setup wizard:

1. The optional repository step's skip does not read as a way out.
2. A button is not the same height as the field or button beside it.
3. `Connect it` is a redundant fifth step in the left outline.

**The wizard stops presenting itself as longer and less optional than it is.**

## Verified baseline (measured on this branch, not assumed)

| Fact | How verified | Result |
|---|---|---|
| `.input`/`.select` height | computed style, built app | 44px (`seal.css:111`) |
| `.btn` / `.btn-sm` heights | computed style | 44px (`:80`) / 32px (`:84`) |
| `.btn` vs `.btn-sm` padding also differs | `seal.css:80,84` | `0 16px` vs `0 12px` |
| `btn-quiet` treatment | computed style | `rgb(70,84,110)`, underlined (`:83`) |
| `Use this model` beside the model `<select>` | rendered box | 32px vs 44px |
| `Not now` at 420×760 | rendered box | y=1341 in a 760px viewport; `margin-left:auto` |
| `Not now` present in all 10 repository states | rendered each | present in every one |
| `.onb-foot` wraps only when slim | `seal.css:338,379` | `flex-wrap:wrap` under `.is-slim` (<800px) |
| `btn-sm` sites in `ui/setup/` | `grep -o` | **32** |
| `DoneStep` bar `bad` cell | `DoneStep.tsx:139,143` | hardcoded index 4 |
| `toConnect` calls in `flow.test.ts` | `grep -c` | 12 |
| `Onb4*` visual scenes | `scene-list.ts:142-193` | 6 `Onb4*` + `OnbDoneCheckFailed` |
| `back()` / `toKey()` tests | `grep` | **none exist** |
| the wizard-walking e2e helper | `setupToRepository.ts` | the pattern B14 follows |
| e2e numbering collision exists | `40-favicon`, `40-new-session-branches`, `40-rail-status` | a new `44-` file collides with nothing |

## Work units

Three units. Each commit is green because each unit owns **everything its change
breaks**, including the e2e specs and visual scenes.

---

### WU-1 — The button rule and the skip affordance (items 1 and 2)

**Presentation only.** Independently valuable and independently revertable.

**Files — changes**
- `frontend/src/ui/setup/RepositoryStep.tsx` — `Not now` → `btn`, no `push`, in
  every state; `Continue anyway` (`:180`) → `btn`, no `push`; `btn-sm` → `btn`
  (`:41,98,114,115,267,283`)
- `frontend/src/ui/setup/ConnectResult.tsx` — `className` only (`:67,96,106,147`)
- `frontend/src/ui/setup/ReportButton.tsx:10`
- `frontend/src/ui/setup/VaultStep.tsx` (`:35,69,173,180,187`)
- `frontend/src/ui/setup/PasskeyStep.tsx` (`:50,122,132,134,142,145`), dropping
  `btn-quiet` at `:132,134,145`
- `frontend/src/ui/setup/ProviderStep.tsx` (`:20,21,22,28,29`), dropping
  `btn-quiet` at `:22,29`; `Continue with …` (`:61`) unchanged (already 44px)
- `frontend/src/ui/setup/linkParts.tsx` — `Use it` (`:36`), `Use a different
  link` (`:52`) → `btn`, no `-quiet`
- `frontend/src/ui/setup/SignIn.tsx:78` — `Add this device with an enrolment
  link` → `btn`, no `-quiet` (**an alternative exit rendered as link text**)
- `frontend/src/ui/setup/Unreachable.tsx:16`
- `frontend/src/ui/setup/SetupGate.tsx:37,43`
- `frontend/src/ui/setup/DoneStep.tsx:156,164`
- `frontend/src/ui/setup/parts.tsx` — **unchanged** (`Copy command` stays `btn-xs`)

**Files — new**
- `frontend/src/ui/setup/buttons.test.tsx` (B1)
- `frontend/src/ui/setup/buttons.browser.test.tsx` (B2)

**Files — visual**
- `frontend/e2e/visual/differences.md` — regenerated in this commit

**Files — tests changed**
- `frontend/src/ui/setup/RepositoryStep.test.tsx` — `:106`'s `btn-quiet` pin on
  `Continue anyway` becomes `btn`; new B3, B4 (B15 is not here — see step 3)

**Steps**

1. **Failing test first.** Write B1 over the states renderable now:
   `RepositoryStep` (all ten), `VaultStep` (create, yubikey, own-key, each failure
   kind, resume, reopen, needs-attention), `PasskeyStep` (first-run no link,
   `needsLink`, `needsLink`+`linkHidden`, add-device, each failure kind),
   `DoneStep` (all-ok, failing row, failed repo read), `SignIn` (both buttons),
   `SetupGate`'s two failure cards, `Unreachable`, `ReportDialog`, today's
   `ProviderStep` (nothing chosen, chosen, blocked Ollama, **`skipping` (renders
   `ProviderStep:28,29`)**, and **`providers: []`** — the "Seal offered no
   providers" branch, `:73`).
   Assertions: no rendered element carries `btn-sm`; no skip/exit carries
   `btn-quiet`; `Not now` is not underlined. Run it: **it must fail now.**
   The merged page's states are **added in WU-2** — this test grows.
2. Write B2 in `buttons.browser.test.tsx`, wrapped in
   `<div className="seal-app seal">`, importing `../../styles/seal.css`
   (precedent `MessageRow.browser.test.tsx:13,32`): `.btn` height === `.input`
   height, and `Use this model` height === its `<select>` height. Confirm it
   fails now (32 vs 44).
3. Add B3 (`Not now` is not `-quiet`, not underlined, shares the foot row with
   `Add repository`) and B4 (renders in all ten states) to
   `RepositoryStep.test.tsx`. **B15 already exists**: `flow.test.ts:310-318`
   (`it('F4: Finish setup lands on the repository step; Not now reaches the
   completion page')`) drives the real flow through `skipRepo()` to
   `page: 'done'`. It is **re-pointed** by WU-2 (its `toConnect()` call becomes
   `selectProvider`) and needs no new test. `RepositoryStep.test.tsx`'s
   `onSkip` is a stub, so a press there proves only that a callback fired — B15
   stays in the flow test.
4. Add **B16** to `buttons.browser.test.tsx` (the file already exists in this
   unit for B2): render the primary with the label changing
   (`Save and test` → `Save and test again`) and assert the button's **height**
   is unchanged, no neighbour's height changed, and nothing wrapped.
   **`seal.css:80` fixes height and padding but no width**, so a longer label
   *must* widen the button. The design's §4.3 records the requirements' "push
   its neighbours sideways" clause as **not honoured literally**, and B16 tests
   the half that is real. Claiming otherwise would ship a red test.
   **B16's first half (WU-1's `ConnectStep` primary) is written here; WU-2
   re-points it at the merged foot**, since `ConnectStep.tsx` is deleted there.
5. Change the classNames in the eleven files above. No logic, no copy, no props.
6. `npm test`, `npm run test:browser`, `npm run test:visual`, `npm run lint`
   green; commit the regenerated `differences.md`. WU-1 changes button sizes in
   scenes whose SHA-256 is committed (`differences.md:20-31`), and CI fails on
   drift (`gate.yml:298-303`) — so WU-1 owns its own regeneration.

**DoD**
- [ ] B1 green; `grep -o btn-sm frontend/src/ui/setup/*.tsx` (excluding `.test.`) returns 0
- [ ] B2 green in a real browser; it fails if the `.seal-app.seal` wrapper is removed
- [ ] B3, B4, B16 green
- [ ] `Not now` has no `push` and no `-quiet` in any state
- [ ] `Copy command` still `btn-xs`
- [ ] `npm run lint` reports no hints

**Rollback** — revert; `className` strings and test files only.

---

### WU-2 — The merge: four-step rail, flow surgery, merged provider page, and every spec it breaks

**Indivisible.** Dropping `'connect'` makes `SetupGate.tsx:81,82`'s
`onContinue`/`onOtherAddress` reference a deleted `flow.toConnect`, so no
compiling state exists between five steps and four. It also breaks nine e2e call
sites and seven visual scenes, so **those edits belong here, not in a later
unit** — that was round 2's finding #11.

**Files — the merge**
- `frontend/src/ui/setup/rail.ts` — `SetupStepId` loses `'connect'`; `STEPS` has
  four entries; `progress` maps `STEPS`
- `frontend/src/ui/setup/rail.test.ts` — four titles, four-cell `progress` (B5, B6)
- `frontend/src/core/setup/flow.ts` — `SetupPage` loses `'connect'`;
  `selectProvider` absorbs `savedName = null` + `connect:{phase:'idle'}`; new
  `toProvider()` **and `backToVault()`** (no-op when the vault is ready, else
  `page:'vault'`); delete `toConnect`, `back`, `toKey`; `reopenForKey` returns to
  the caller's page, `'vault'` on failure
- `frontend/src/core/setup/flow.test.ts` — 11 `toConnect` → `selectProvider`;
  the three `page:'connect'` expectations (`:87`, `:132`, `:204`) → `'provider'`;
  `:203`'s `toConnect(true)` deleted; new cases
  for the reset, `toProvider`, `reopenForKey`'s two paths, and B9
- New: `frontend/src/ui/setup/ProviderFields.tsx` — everything from
  `ConnectStep.tsx:26-44` (state, derived values, `submit`), `:88-121` (the three
  inputs), and **`:123-128` (`ConnectResult`'s mount and the idle `Details`)**.
  `ConnectResult`'s required `name` prop reads the `name`/`address` state, so the
  mount must live in the component that holds it — putting it in `ProviderStep`
  would either fail to compile or force the state back out, re-opening the
  cross-provider leak §3.4 closes.
- `frontend/src/ui/setup/VaultStep.tsx` — a new branch rendering a forward
  `Continue to providers` when `step.status === 'ready'` (§3.2.1 of the design),
  above the existing `actions.includes(...)` chain
- `frontend/src/ui/setup/VaultStep.test.tsx` (new) — B18
- `frontend/src/ui/setup/ProviderStep.tsx` — `{card ? <ProviderFields
  key={card.id} …/> : null}`, the footer logic plus `providerBlocked`, the idle
  `Details`; new props `onConnect`, `onTest`, `onFinish`, `onChooseModel`,
  `onReopen`, `onToVault`, `onBack`, `vaultReady`, and an `addressRef`. The
  radiogroup is unchanged.
- **Deleted:** `frontend/src/ui/setup/ConnectStep.tsx`
- **Moved:** `ConnectStep.test.tsx` → `ProviderStep.test.tsx`, both assertions
  verbatim, plus B8, B11, B12, B13 (**not** B7 — `providerHint` is
  module-private to `SetupGate.tsx`)
- `frontend/src/ui/setup/SetupGate.tsx` — `case 'provider'` renders the merged
  page with every handler it gave `ConnectStep` (`:86-87`); `case 'connect'`
  deleted; `connectRail` deleted; `providerHint` replaces `connectedHint` +
  `connectFailed` + `connectRail`; `done.connect` (`:61`) removed; the `provider`
  rail row's `onOpen` and `onFixProvider` become `flow.toProvider`
- `frontend/src/ui/setup/SetupGate.test.tsx` — `:38`'s click becomes
  select-then-`Save and test` on one page; `:52` is a `findByRole`
  **assertion**, not a click, and is re-pointed at the merged page; new
  rail-hint cases (B7 — the only file that can reach `providerHint`)
- `frontend/src/ui/setup/buttons.test.tsx` — **extended** with the merged page's
  states (design §4.2 rev 5): nothing chosen, chosen, connected (`verified` true
  and false), key-rejected, unreachable, rate-limited, `test-failed` with cause
  `other`,
  vault-locked, vault-missing, blocked Ollama, saving, testing, and
  `failed` with stages `save`/`default`/`test`

**Files — every spec the merge breaks (all in this unit)**
- `frontend/e2e/fixtures.ts:80` — drop the `Continue with …` press.
  **`:81`'s `Use Ollama (local) and test` is kept** (the same page now)
- `frontend/e2e/setupToRepository.ts:25,27` — drop the press and the
  `Connect Ollama (local)` heading assertion
- `frontend/e2e/01-setup.spec.ts:36,39` — same
- `frontend/e2e/09-lifecycle.spec.ts:48`
- `frontend/e2e/22-composer-restart.spec.ts:31`
- `frontend/e2e/29-session-mark.spec.ts:50`
- `frontend/e2e/34-live-without-reloading.spec.ts:32`
- `frontend/e2e/26-access-setup.spec.ts:34,37-40` — the blocked assertion becomes
  "no test action while Ollama is not running"; `:36`'s `Use Ollama on another
  machine` asserts the address field is focused; **`:39-40`'s rail "go back"
  click and heading assertion are deleted**; **`:42`'s
  `Continue without a working provider` and `:43`'s `Open Seal` are kept** — the
  rest of the spec depends on them
- `frontend/e2e/visual/scene-list.ts` — the `Onb4*`/`OnbDone*` scenes' `act`
  re-pointed at the merged page; `provider` fixture state gains nothing else
- `frontend/e2e/visual/notes.ts` — the onboarding grouping sentence and the
  connect copy it quotes
- `frontend/e2e/visual/differences.md` — regenerated

**Steps**

1. **Failing tests first:** `rail.test.ts` (B5, B6); `flow.test.ts` (the reset,
   `toProvider`, `reopenForKey`, B9, B15); `ProviderStep.test.tsx` (B12 first
   paint, B8 key-cleared-on-change, B11 focus, B13 vault recovery in both
   shapes); `SetupGate.test.tsx` (B7's six hints, B17 Back — rendered in every
   state and landing on the vault page); `VaultStep.test.tsx` (B18).
2. Remove `'connect'` from `SetupStepId` and `SetupPage`. Run `tsc` and
   **record every compile error** — the completeness check for this unit.
   Expect: `SetupGate.tsx:7` (the `connectFailed` import), `:10`, `:61`, `:70`,
   `:71`, `:81`, `:82`, `:85-87`, `:96`, `:118`; `rail.ts`'s `STEPS`; and
   `ConnectStep.tsx`'s test, which imports a module that no longer exists.
   String literals ("Step 4 of 5") and `progress(5)` are **not** compile errors
   — they are WU-2/WU-3's job and are caught by B5/B6 and a grep, not by `tsc`.
3. Apply the flow changes. `selectProvider` keeps `skipFailure: null`.
   `onContinue` disappears; `onOtherAddress` becomes the address-field focus.
4. Extract `ProviderFields` verbatim; render `{card ? <ProviderFields
   key={card.id} … /> : null}`.
5. Move the footer switch and the idle `Details`; **remove `ProviderStep.tsx:61-65`'s
   existing `Continue with …` primary** (the merged foot has one primary, not
   two); add `providerBlocked(card)` to the disabled condition; retarget the
   foot's `Back` at `backToVault()`; change the moved `Continue anyway`
   (`ConnectStep.tsx:77`) to `btn` with no `push`. Also set the eyebrow
   (`ProviderStep.tsx:68`) to "Step 3 of 4" / `progress(3)`, since this unit
   rewrites that file.
6. ~~Add the collapse~~ **withdrawn** (plan-gate round 3, finding 19): the
   radiogroup stays always visible and there is no `Change` control. Nothing in
   this step.
7. Delete `ConnectStep.tsx`; write `providerHint`; extend B1 with the merged
   page's states listed at §0 row 14.
8. Fix every e2e file and visual scene listed above; regenerate
   `differences.md` in the same commit.
9. `npm test`, `npm run test:browser`, `npm run test:e2e`, `npm run test:visual`,
   `npm run lint`, `tsc --noEmit` all green.

**DoD**
- [ ] `ConnectStep.tsx` gone; nothing imports it
- [ ] `SetupStepId` has four members; no `toConnect`/`back`/`toKey`/`connectRail` remains
- [ ] B5, B6, B7, B8, B9, B11, B12, B13, B15, B17, B18 green; B1 extended with the merged page's states and green
- [ ] `SetupGate.test.tsx`'s two rewritten cases green
- [ ] a typed key is empty after changing provider
- [ ] the footer has exactly one primary, disabled while `providerBlocked(card)`
- [ ] `Back` renders on the provider page in every state and lands on the vault page; a ready vault there offers `Continue to providers`
- [ ] `npm run test:e2e` green; `npm run test:visual` green with `differences.md` committed
- [ ] `tsc --noEmit` clean; `npm run lint` no hints

**Rollback** — one revert. This is why it is one unit.

---

### WU-3 — Eyebrows, the completion bar, the report name, the manual walk

Small, and independent of WU-2's internals: copy and two pure functions.

**Files**
- `frontend/src/ui/setup/PasskeyStep.tsx:93`, `VaultStep.tsx:120`,
  `RepositoryStep.tsx:189` — "of 4" and `progress(1..4)`.
  (`ProviderStep.tsx:68` is set in WU-2, which rewrites that file — recorded
  there so no eyebrow is unowned.)
- `frontend/src/ui/setup/DoneStep.tsx` — the derived four-cell bar (design §6)
- `frontend/src/ui/setup/DoneStep.test.tsx` — four-cell bar cases; "3 of 5 checks
  passed" unchanged
- `frontend/src/core/setup/report.ts:45` — `connect: 'Choose a provider'`
- `frontend/src/core/setup/report.test.ts` — one new case (B10)
- New: `frontend/e2e/44-setup-wizard-narrow.spec.ts` (B14), with
  `test.use({ setUpGateway: false })` and its own worker, walking the wizard via
  `setupToRepository.ts`
- `frontend/e2e/visual/scene-list.ts` / `notes.ts` / `differences.md` — only if
  the eyebrow or bar text shifts a scene; regenerate and commit

**Steps**

1. **Failing tests first:** B10, the `DoneStep` bar cases, B14.
2. Three eyebrow literals; `progress(1..4)`.
3. The `ROW_STEP` map and `bar()` in `DoneStep`.
4. `report.ts`'s `STEPS.connect` string.
5. **B14**: a new spec with `test.use({ setUpGateway: false, viewport: { width:
   420, height: 700 } })`, walking via `setupToRepository.ts`. It asserts each
   page's primary action and `Not now` are **reachable** — scrolled to and
   clicked successfully — not that they are inside the initial viewport. Under
   800px `.is-slim .onb-scroll` sets `overflow:visible` (`seal.css:377`), so the
   whole page scrolls and the foot is legitimately below the fold; that is
   normal, and the requirement says "reachable", not "visible without
   scrolling".
6. `npm run test:e2e` (includes B14), `npm run test:visual`, regenerate
   `differences.md` if it moved.
7. **A person walks the wizard** against a real gateway (requirements Done-when
   7) and records it in the PR's *How this was verified*.

**DoD**
- [ ] `git grep -n "of 5" frontend/src/ui/setup/*.tsx` returns nothing outside `.test.` (the eyebrow gate; B5/B6 cannot see a string literal)
- [ ] the completion bar has four cells and its `bad` cell follows the row
- [ ] the report's `Step` row reads "Choose a provider"
- [ ] `npm run test:e2e` green, including `44-setup-wizard-narrow`
- [ ] a person has walked vault → provider → repository → completion

**Rollback** — one revert; no data migration.

---

## 1. Requirement → work unit map

| Requirements "Done when" | Delivered by | Verified by |
|---|---|---|
| 1. skip is a full-size button in every state, **and reaches the completion page** | WU-1 steps 3–4 | B3, B4 (presence/class) **and B15 (through the real flow, in `flow.test.ts`)** |
| 2. no button differs in height from its neighbour **or changes size when its label changes** | WU-1 steps 1–5 | B1 (class), B2 (measured heights), **B16 (height invariance and no neighbour reflow across a label change)**. The requirement's "push its neighbours sideways" clause is **not honoured literally** — recorded in design §4.3 |
| 3. `Use this model` matches the dropdown | WU-1 step 2 | B2 |
| 4. four steps, no "Connect" page, no fifth step | WU-2 steps 2–3, WU-3 step 2 | B5, B6, B9 |
| 5. the provider page carries key/address/test/outcome/model/vault-recovery/Finish **and a way back** | WU-2 steps 4–6 | B7, B13, B9, **B17 (Back)**, e2e |
| 6. the completion page keeps five rows, provider and model separate | WU-3 step 3 | `DoneStep.test.tsx` |
| 7. `make check` green, browser suite green, **a person walked it** | WU-3 steps 6–7 | §2 gate + PR record |

## 2. Full-suite gate

Precondition: `npm run test:browser`, `test:e2e` and `test:visual` run inside
`nix develop`, because `scripts/check-browsers.mjs:8-10` checks the Playwright
browsers and `e2e/global-setup.ts:16-35` runs `cabal`.

- [ ] `make check` green (build `-Werror`, Haskell suite, `hlint` "No hints", frontend unit + lint)
- [ ] `npm run test:browser` green
- [ ] `npm run test:e2e` green (includes B14)
- [ ] `npm run test:visual` green, `differences.md` committed
- [ ] `git grep -n "Connect it"` returns only the historical design/requirements docs
- [ ] `git grep -n "btn-sm" frontend/src/ui/setup` returns nothing outside `.test.` files
- [ ] `git grep -n "Change provider\|is-collapsed" frontend/src/ui/setup` returns nothing (the collapse was withdrawn)
- [ ] PR #419's description corrected: it claims the progress bar and "Step N of …" count five steps, which is now false

## 3. Why `ProviderFields` is a separate component

The Scope reviewer called it optional tidying. It is not: §3.4's fix requires
the state that holds the API key to be **remounted** when the provider changes,
which means the `key` must sit on the component that owns the `useState`s. Put
the `key` on an inline wrapper and React remounts the wrapper's children only if
they are a distinct component; putting it on the existing `ProviderStep` would
remount the whole page, losing the selected row. A component that owns the state
and is keyed by `card.id` is the smallest structure that satisfies §3.4, and it
is where `ConnectStep`'s state already lives.

## 4. Why the class swap rather than a CSS override

The Scope reviewer raised this twice. It is smaller, and it is rejected for two
reasons:

1. **Not smaller in substance.** `.btn-sm` sets `height:32px` **and**
   `padding:0 12px` (`seal.css:84`); `.btn` sets `height:44px` and
   `padding:0 16px` (`:80`). An override that makes `btn-sm` render like `btn`
   inside the wizard must restate both — it becomes `.btn` under another name.
   Restating only `height` leaves the horizontal padding inconsistent, which is
   half of the "look and feel" reported.
2. **The source would still say "small".** A 44px element with
   `class="btn btn-sm"` is the class-vs-rendering disagreement that caused this
   bug: `.btn-sm` was consistent *by class* and 32px on screen. The class swap
   makes the code say what the control is, and B1 keeps it that way.

## 5. Risks

| Risk | Mitigation |
|---|---|
| The merge drops a connect outcome silently | `ConnectResult` keeps every branch; its test file is unchanged; only classNames differ |
| A typed key reaches the wrong provider | WU-2's `key={card.id}`; B8 fails loudly |
| The merge lands half-done | WU-2 is indivisible by construction and owns every spec it breaks |
| A rail row leads somewhere with no exit | `toProvider` always has a forward control; B7 pins the hints |
| The taller card buttons make a failure card scroll | `.onb-scroll` already scrolls; the visual scenes record the heights |
| A narrow window is broken by the size change | B14 walks 420×700 |
| `differences.md` drift fails CI | regenerated inside WU-2 and WU-3's own commits |

## 6. Out of scope (from the frozen requirements)

Deploy keys, bot accounts, the old web app, Settings' own buttons, the completion
page's content beyond its bar, a Back control on the vault step, and any new step.
