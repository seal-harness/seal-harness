
# Setup wizard — skippable repository step, consistent buttons, four-step outline

**Requirements**: `docs/superpowers/requirements/2026-12-07-setup-wizard-polish-requirements.md` (approved 2026-12-07, frozen)
**Branch**: `feat/setup-repo-step`
**Date**: 2026-12-07
**Status**: Design — revision 6. **Design review gate: APPROVED, 5/5**, after
three rounds (round 1: 5/5 NEEDS_REVISION; round 2: 2 APPROVED / 3 NEEDS_REVISION;
round 3: 5/5 APPROVED). Revisions 5 and 6 are corrections forced by the **plan**
review gate, which found three design defects the design gate had missed: the
invented provider-list collapse (withdrawn), the deleted `Back` control
(restored), and `ConnectResult`'s `name` prop losing its state owner. Triage in
§12, revision log at the top.

## Revision log

### Round 1 → rev 2

All five reviewers returned NEEDS_REVISION. Every blocker was real and was
re-verified against the tree. The substantive corrections:

| # | Rev 1 said | Rev 2 says | Why |
|---|---|---|---|
| 1 | `toConnect`/`back`/`toKey` are deleted, "`reload` gains nothing" | a new `toProvider()`; the connect-state reset moves into `selectProvider` | `flow.back` is the provider rail row's back-link (`SetupGate.tsx:70`) and `flow.toKey` is DoneStep's `Fix this` (`:96`). `toConnect` was the only place `savedName = null` and `connect:{phase:'idle'}` happened — without it a provider change renders the new provider's name over the old provider's failure card. |
| 2 | `reopenForKey` "always lands on `'provider'`" | it returns to **the page it was called from**, `'vault'` on failure | `flow.ts:292-294` routes to `'vault'` on failure — the vault-failure card. And `SetupGate.tsx:92` calls it from the repository step. |
| 3 | `done.connect` stays | the rail's provider hint is one `providerHint()`; `connectFailed`/`connectRail` fold in | `done` is `Partial<Record<SetupStepId, …>>` (`rail.ts:20`), so dropping `'connect'` makes `done.connect` a compile error. |
| 4 | a typed API key can never reach the wrong provider | the field block is **keyed by `card.id`** | **Security blocker.** `apiKey` is cleared only on submit (`ConnectStep.tsx:26,47`). Today freshness is incidental: changing provider remounts `ConnectStep`. After the merge it does not. |
| 5 | `SetupFacts`' union loses `'connect'` | the union is **unchanged**; only the display string is renamed | `ConnectResult.tsx:92,114,210,223` and `ReportDialog.test.tsx:8` pass `step:'connect'`. |
| 6 | §4.3 promotes `RepositoryStep.tsx:115` out of a `.fail-actions` row | the button rule is **one clause with no exemptions** (§4.1) | `:115`'s row also holds `:114`; promoting one created the defect being fixed. |

### Round 2 → rev 3

Round 2: **Security APPROVED, PM APPROVED**, Designer/Architect/CTO NEEDS_REVISION
with 8 narrow findings, all real and all in scope. The decisive one is a
structural lesson rather than a patch:

| # | Rev 2 said | Rev 3 says | Why |
|---|---|---|---|
| 7 | three clauses (R1 row-with-field, R2 row-uniform, R3 no-quiet-skips) with `.fail-actions`/`.notice` exemptions | **one clause: every button in the wizard is 44px.** No exemptions. | Every single round-2 finding came from an exemption or a two-clause interaction. R1 vs R2 disagreed about `RepositoryStep:115`; the `.notice` exemption let `Continue without a working provider` regress; and where no field and no peer existed — `PasskeyStep:122`, `VaultStep:187`, `SetupGate:37` — nothing applied, so one `Check again` shipped at 44px on one page and 32px on the next. That last one *is* the operator's report, re-created by my own rule. One rule cannot disagree with itself. |
| 8 | §5's per-state foot table | corrected from the render condition at `RepositoryStep.tsx:168-185` | The table named buttons that are not in the foot. `failed` add/replace renders **`Add repository`**, not `Try again` (`:115` is a body `FailCard` button); `failed` check renders **`Continue`**, not `Check again`; R0 renders **`Not now` alone** (`:170` suppressed by `!unreadable`). Read literally the table would have added and removed foot buttons — a behaviour change. |
| 9 | the merged page's foot is "`ConnectStep`'s, verbatim" | the no-card foot is stated explicitly | `ConnectStep` requires a card (`:16`) and dereferences it (`:88`); `SetupGate.tsx:84` returns null without one. So rev 2's "#17 already renders with no card" was false, and first paint — nothing chosen — had no defined foot. |
| 10 | the provider rail row's `onOpen` → `toVault` | → **`toProvider`** | `back()` patches `page:'provider'` (`flow.ts:304`), not vault, so rev 2 named the wrong destination; and `toVault` on a *ready* vault is a genuine dead end — every body branch falls through to `null` (`VaultStep.tsx:184-190`) leaving only a `Details` and a hint, with no button, and no rail back-link (`parts.tsx:50`). |
| 11 | B2 measures "the `Check again` beside the replacement-token input (`RepositoryStep:283`)" | B2 asserts `.btn` equals `.input` height, and is pointed at a real pairing | `:283` is a lone button inside a `Notice`; the replacement input's row holds `Replace the token` (`:143`), already 44px. There was no 32-beside-44 pair to measure. |
| 12 | B2 runs in the `browser` project | and **must wrap in `.seal-app.seal`** | Every size in `seal.css` is `.seal .btn{height:44px}` (`:80`). Rendered bare, both heights are `auto` and the test passes at `0 === 0` — the same vacuity that moved it out of jsdom. `MessageRow.browser.test.tsx:32` wraps for exactly this reason. |
| 13 | `Change` sits inside the chosen row | **moot** — the `Change` control is withdrawn (plan gate round 3) | n/a |
| 14 | `ConnectResult` is "not edited at all" | `ConnectResult` is **not restructured**; its `btn btn-sm` classNames become `btn`, and nothing else changes | The one-clause rule does change its classNames. Overclaiming that it was untouched, while §4.3 listed it, was a contradiction. Its logic, sentences and `step:'connect'` literals are untouched, and its test file is unchanged. |
| 15 | `providerBlocked` gates the test button, unmentioned in §3.2 | §3.2 marks it as an **addition** to the moved footer logic | `e2e/26-access-setup.spec.ts:34` proves a blocked Ollama must disable the test action. |
| 16 | §12 #17 "the footer already renders with no card" | struck; replaced by §3.2's explicit no-card rules | False, per #9. |
| 17 | §2.3's four rail behaviours are "pinned by a rail assertion in `SetupGate.test.tsx`" | pinned by **B7** | That file has no rail-hint assertion. |
| 18 | all 12 `flow.test.ts` `toConnect` calls become `selectProvider` | 11 do; **`:203`'s `toConnect(true)` is deleted** | Its behaviour became a ref focus (§3.5), so there is nothing to call. |
| 19 | eyebrow renames implied by §2.1 | every call site listed, with its `progress(n)` | `ProviderStep.tsx:68` says "Step 3 of 5" and `VaultStep.tsx:120` "Step 2 of 5"; `progress(5)` is called at `RepositoryStep.tsx:189`. Renaming the rail alone leaves four stale literals and one five-slot bar. |
| 20 | revision log row 12 said fields render "above" the list | they render **after** it | §3.1 and its diagram already said after; the log disagreed with the normative text. |

### Plan-gate round 3 -> rev 5

The **plan** review gate caught a defect three rounds of design review had not:
rev 4's collapse of the provider list behind a `Change` button. `reload()`
preselects on every load (`flow.ts:253,257`), so the page would have rendered
collapsed on first paint and a first-run person would never have seen the six
providers, contradicting the requirements' own mock. **The collapse and the
`Change` control are withdrawn**; §3.1 keeps the radiogroup always visible. The
narrow-width case is handled by B14 (both controls reachable at 420x700) rather
than by hiding content.

### Round 3 -> rev 4

Round 3: **all five APPROVED** (Designer, Architect and CTO after Security and PM
in round 2). Three doc-level corrections were raised and are folded in; none of
them ships a defect, but one would have misled the implementer:

| # | Rev 3 said | Rev 4 says | Why |
|---|---|---|---|
| 21 | the footer's `Back` "moves" from `ConnectStep` to the merged page | `Back` **stays**, retargeted at `backToVault()` | It calls `flow.back`, which is deleted, so it needs a destination. Rev 4 deleted the control; **rev 6 restores it** — the requirements' mock shows it and the Constraints require it. See §3.2. |
| 22 | `linkParts.tsx:52` becomes `btn btn-quiet` | `btn`, with no `-quiet` | It is a 44px control inline inside a `<p className="hint">`; underlined muted text at that size in a hint paragraph reads as prose pretending to be a button. |
| 23 | "33 call sites" | **32** | `grep -o btn-sm src/ui/setup/*.tsx` finds 32. A count, not a rule, so B1 is unaffected, but a wrong number in a table invites someone to find a 33rd. |

§12 buckets every round-1 and round-2 finding.

## 0. What this design decides

Three defects, one theme: the wizard presents itself as longer and less optional
than it is.

- **D1 — "Connect it" becomes part of the provider page.** The provider page has
  the list and the choice; the connect page has the key field, the test, the
  outcome and the model choice. One task, one page, four rail entries.
- **D2 — `SetupPage` loses `'connect'` outright.** `selectProvider` absorbs the
  connect-state reset that `toConnect` performed, and one `toProvider()` replaces
  `toKey`.
- **D3 — Every button in the wizard is 44px.** One rule, no exemptions, encoded
  in a test.
- **D4 — No *skip* or *exit* is `btn-quiet`.** Underlined muted text is not used
  for "not now", "continue without", "go back" or "continue anyway".
- **D5 — A typed API key is bound to the provider it was typed for.** §3.4.

## 1. Measured baseline (verified on the built app, not assumed)

Chromium 156.0.8078.4, 1280×900 and 420×760, the real wizard driven by the
visual harness's fixtures.

| Fact | How verified | Result |
|---|---|---|
| Field height | computed style of `.input`/`.select` | **44px** (`seal.css:111`) |
| `btn` height | computed style | **44px** (`seal.css:80`) |
| `btn-sm` height | computed style | **32px** (`seal.css:84`) |
| `btn-quiet` | computed style | `color: rgb(70,84,110)`, `text-decoration: underline` (`seal.css:83`) |
| `Use this model` beside the 44px model `<select>` | rendered box | **32px vs 44px** |
| `Check again` in the repository `Notice`s | rendered box | **32px**, alone |
| `Check again` in `VaultStep`/`PasskeyStep` notices | rendered box | **32px** — the same label and action as the 44px one above |
| `Not now` box at 420×760 | rendered box vs viewport | **y=1341 in a 760px viewport** — `margin-left:auto` puts it there, and `btn-quiet` makes it read as a link |
| `Not now` in all ten repository states | rendered each state | present in **every** one: the defect is the affordance, not a missing control |
| `DoneStep` eyebrow and progress bar | `DoneStep.tsx:139,143` | denominator is `list.length` (**rows**); the `bad` cell is **hardcoded** index 4 |

## 2. The four-step rail

### 2.1 `ui/setup/rail.ts`

```ts
export type SetupStepId = 'passkey' | 'vault' | 'provider' | 'repository'

const STEPS: { id: SetupStepId; title: string; todo: string }[] = [
  { id: 'passkey', title: 'Protect this page', todo: 'Passkey' },
  { id: 'vault', title: 'Create your vault', todo: 'Where keys are kept' },
  { id: 'provider', title: 'Choose a provider', todo: 'Who runs the model' },
  { id: 'repository', title: 'Add a repository', todo: 'Optional' },
]

export const progress = (n: number, failed = false): ('on' | 'bad' | 'off')[] =>
  STEPS.map((_, i) => (i + 1 < n ? 'on' : i + 1 === n ? (failed ? 'bad' : 'on') : 'off'))
```

Dropping `'connect'` from `SetupStepId` makes every `done.connect` and every
`case 'connect'` a **compile error** until it is dealt with — the mechanism by
which nothing is missed.

The eyebrow and `progress` call sites, each of which changes:

| File | Now | After |
|---|---|---|
| `PasskeyStep.tsx:93` | `'Step 1 of 5'`, `progress(1)` | `'Step 1 of 4'` |
| `VaultStep.tsx:120` | `'Step 2 of 5'`, `progress(2, …)` | `'Step 2 of 4'` |
| `ProviderStep.tsx:68` | `'Step 3 of 5'`, `progress(3)` | `'Step 3 of 4'` |
| `RepositoryStep.tsx:189` | `'Step 5 of 5'`, `progress(5, …)` | `'Step 4 of 4'`, `progress(4, …)` |

### 2.2 `ui/setup/SetupGate.tsx`

- `case 'connect'` and `connectRail` (`:118-121`) are **deleted**. `connectRail`'s
  one job — patching the last rail row when a test was throttled — folds into
  `providerHint` (§2.3). Left in place it would be unreferenced, and
  `npm run lint` runs `oxlint --deny-warnings`.
- `case 'provider'` renders the merged page (§3).
- **The `provider` rail row's `onOpen` becomes `flow.toProvider`**, and
  `done.provider` is fed by `providerHint`. `done.connect` is gone.
- `back()` has no caller and no successor name; it is **deleted**. (`back()`
  patched `page:'provider'`; the provider rail row wanted exactly that, which is
  `toProvider`.)
- `onFixProvider` (`:96`) → `flow.toProvider`.

### 2.3 The provider rail row's hint

One total function replaces `connectedHint` + `connectFailed` + `connectRail`:

```ts
/** The rail's line for the provider step: the chosen provider and how its key
 *  stands. A throttled test is not a failure — it reads "not tested". */
function providerHint(state: ConnectState, card: ProviderCard | undefined): { hint: string; tone?: 'warn' } {
  if (!card) return { hint: 'Chosen' }
  const closed = vaultClosed(state)
  if (closed) return { hint: closed === 'locked' ? 'Key not saved (vault locked)' : 'Key not saved (no vault)', tone: 'warn' }
  switch (testOutcome(state)) {
    case 'key-rejected': return { hint: 'Key rejected', tone: 'warn' }
    case 'unreachable': return { hint: `${state.phase === 'test-failed' && state.saved ? 'Key saved · ' : ''}Couldn’t reach it`, tone: 'warn' }
    case 'rate-limited': return { hint: state.phase === 'test-failed' && state.saved ? 'Key saved · not tested' : 'Not tested', tone: 'warn' }
    case 'other': return { hint: 'Needs attention', tone: 'warn' }
  }
  if (state.phase === 'connected') {
    if (!state.verified) return { hint: 'Saved, not checked', tone: 'warn' }
    return { hint: state.models !== null ? `${providerName(card)} · ${state.models} ${state.models === 1 ? 'model' : 'models'}` : providerName(card) }
  }
  return { hint: providerName(card) }
}
```

`providerHint` reproduces `connectFailed`'s existing wording, including the
`Key saved · ` prefix on an unreachable provider (`ConnectResult.tsx:38-45`), so
the rail says today's words in today's situations. What it adds is the
throttled case `connectRail` used to patch, and the `Connected · N models` case
`connectedHint` used to supply — both now in one function.

`connectFailed` stays in `ConnectResult.tsx` and is used by exactly one place —
now `providerHint`. §10 records that it is kept, not replaced.

Every behaviour above is pinned by **B7** (§8.2), not by an existing test: no
rail-hint assertion exists today.

## 3. The merged provider page

### 3.1 Shape

```
Frame
  Heading  "Step 3 of 4" + 4-cell progress + "Choose a provider"
  body
    the six-row radiogroup, always visible, with the chosen row selected
    ProviderFields  key={card.id}      ← only when a card is chosen
    ConnectResult
    the idle Details block (from ConnectStep:124-128)
  foot
    the primary action (§3.2)
    Back (from ConnectStep:71, retargeted) / Continue anyway (from ConnectStep:77)
```

- **The provider list stays a radiogroup and is always visible.** Rev 4
  proposed collapsing it behind a `Change` button once a provider was chosen.
  That is withdrawn: `reload()` preselects on every load (`flow.ts:253,257`), so
  the page would have rendered **collapsed on first paint** and a first-run
  person would never have seen the six choices — contradicting the
  requirements' own mock, which shows the radiogroup with `(•) Ollama (local)`
  and the outcome card below it. The collapse was invented to make room at
  420×760; the narrow case is instead handled by the requirement that both
  controls stay reachable (`B14`), and by the fact that the foot is pinned
  outside the scrolling body at every width except slim, where the whole page
  scrolls (`seal.css:332,375-379`).
- **No `Change` control exists.** Selecting a provider is the radio, as today.
- **The fields render after the list**, so the page reads: choose, then
  configure, then see the outcome. `ProviderFields` is keyed by `card.id` (§3.4)
  so choosing another provider remounts it.

**First paint.** `reload()` preselects, so a card is normally chosen and the
fields show. When nothing is chosen the body renders the list and **no**
`ProviderFields` and **no** `ConnectResult`; the foot renders one disabled
primary (labelled `Save and test`) and the hint "Pick a provider to start." —
the shape `ProviderStep`'s footer has today (`:60-64`).

### 3.2 Foot

The foot's primary-action switch and its hint/`Continue anyway` branch move from
`ConnectStep.tsx:50-79`, with **one addition**: `providerBlocked(card)` joins the
disabled condition. Today that gate lives in `ProviderStep`'s Continue button
(`:61`) and is proven necessary by `e2e/26-access-setup.spec.ts:34`. Without it,
the merged page would let a person test an Ollama that is not running.

`Continue anyway` (`:77`) drops `btn-quiet push` for `btn` (D4). The foot's
**`Back` (`:71`) stays, and is retargeted at the vault page.** It called
`flow.back`, which no longer exists — but deleting it would lose a control the
requirements' own mock shows (`[ Finish setup ] [ Back ]`) and the Constraints
require ("where it offered one before, a way back"). Rev 4 deleted it on the
claim that "the rail's vault row is the way back"; that is false —
`SetupGate.tsx:68-73` gives `onOpen` only to the `provider`, `connect` and
`repository` rows, so the vault rail row is never clickable. And `toVault()` on
a *ready* vault is a dead end (`VaultStep.tsx:184-190` falls through to `null`:
no button, no rail link). So Back must be given a destination that works.

The destination is the vault page, **unconditionally**:

```ts
    /** Back from the provider page: the vault is the step before it. */
    backToVault: () => patch({ page: 'vault', vaultFailure: null }),
```

Rev 5 rendered `Back` only while the vault was *not* ready, on the reasoning that
a ready vault has no page to act on. **That was wrong in the one state that
matters:** `firstPage` sends a person straight to `'provider'` when the vault is
ready (`flow.ts:196-198`), so in the requirements' own mock
(`[ Finish setup ] [ Back ]`, requirements:117) the vault is *necessarily* ready
and Rev 5's `Back` was invisible exactly there. A control that exists only where
the mock does not draw it does not satisfy "a way back where it offered one
before".

So `Back` renders **always**, and the vault page it lands on is made a real page
rather than a dead end — see §3.2.1. Both halves are B17.

### 3.2.1 The ready-vault page gets a forward control

Today, arriving at `VaultStep` with a ready vault renders no button at all
(`VaultStep.tsx:184-190` falls through to `null`), so it is a dead end. That is
reachable today only through `toVault` from a *failed* vault row, which is why
nobody noticed; `Back` makes it reachable in the normal case, so it must be
fixed in the same change.

`VaultStep` gains one branch, above the existing chain:

```tsx
) : step?.status === 'ready' ? (
  <Notice title="The vault is open">
    <p>{step.detail ?? 'Seal can use the keys in it.'}</p>
    <div><button type="button" className="btn btn-primary" onClick={onNext}>Continue to providers</button></div>
  </Notice>
) : actions.includes('resume') ? (
```

This is **not** the "Back control on the vault step" the requirements put out of
scope: it is a forward control, and the baseline's own constraint — "No state is
a dead end", listed under Constraints — requires it. It is B18.

### 3.3 What moves, and from where

| From `ConnectStep` | To |
|---|---|
| `apiKey`/`name`/`address`/`sentAddress` state (`:26-29`), `keyed` (`:35`), `submit` (`:46-50`) | `ProviderFields` — **it must travel with the state it reads** |
| name field (`:88-92`) | `ProviderFields`, verbatim including `is-bad`, `aria-describedby`, `disabled={working \|\| saved}` |
| address field, both variants (`:94-106`) | same, verbatim |
| key field + its three hint branches (`:109-121`) | same, verbatim |
| footer primary switch (`:50-63`) | `ProviderStep`'s foot, plus `providerBlocked` (§3.2) |
| footer `Back` (`:71`) + hints / `Continue anyway` (`:65-79`) | `ProviderStep`'s foot. `Back` is retargeted at `backToVault()` (§3.2); `Continue anyway` → `btn`. |
| `ConnectResult`'s mount (`:123`) **and** the idle `Details` (`:124-128`) | `ProviderFields`, **not** `ProviderStep` |

**`ConnectStep.tsx` is deleted.** `ConnectStep.test.tsx` becomes
`ProviderStep.test.tsx`, both cases' assertions kept verbatim.

### 3.4 A typed key is bound to the provider it was typed for

`ConnectStep` holds `apiKey` in `useState('')` and clears it only on submit
(`:26,47`). Today the value cannot outlive its provider because changing provider
unmounts the component. **After the merge it can**, and that is a credential sent
to a vendor it was not issued for: type a key for Anthropic, click
OpenRouter's radio, submit — `saveProvider` posts
`{name:'openrouter', api_key:<Anthropic's key>}` and the test request goes to
OpenRouter.

The fix is structural:

```tsx
{card ? (
  /* Keyed by the provider's id: a different provider is a different field
     subtree, so a key typed for one can never be submitted under another. */
  <ProviderFields key={card.id} card={card} … />
) : null}
```

`key={card.id}` also fixes the second-order problem: `keyed` was
`useState(() => needsKey(card))` (`:35`), read **once per mount**, which under
the merge would be read before any provider was chosen. Keyed per provider, each
gets its own correct read.

`ProviderFields` is the literal body of `ConnectStep` from `:26-50` (state,
derived values, `submit`) and `:88-128` (the three inputs, `ConnectResult`'s
mount, and the idle `Details`), moved, not rewritten. It must own `:123` as well
as the fields: `ConnectResult`'s required `name` prop is
`card.requires_name ? name.trim() : card.id` (`:123`), which reads the `name`
state — so the mount cannot live in a component that does not hold it.

### 3.5 `Use Ollama on another machine`

`onOtherAddress` was `flow.toConnect(true)` — it opened the connect page so the
person could type another address. `toConnect` is deleted, so without a new
meaning this becomes an inert outlined control that still looks interactive.

It keeps its purpose by **focusing the address field**, which is now on the same
page: `onOtherAddress={() => addressRef.current?.focus()}`. `ProviderStep` holds
the ref and passes it down. `e2e/26-access-setup.spec.ts:36-40` asserts the
address field is available after pressing it; its assertion becomes "the address
field is focused".

## 4. Buttons: one rule, no exemptions

### 4.1 The rule

> **Every button in the setup wizard is 44px (`btn`).** `btn-sm` is not used
> anywhere in `ui/setup/`. `btn-xs` survives only in `CopyCommand`, whose sunken
> mono row has no peer control. **No skip or exit is `btn-quiet`.**

That is the whole rule. Rev 2's three clauses with `.fail-actions`/`.notice`
exemptions are withdrawn, for a reason worth recording: **every round-2 finding
traced to an exemption or to two clauses disagreeing.** Where an exemption
applied, a 32px control was left beside a 44px one (the defect). Where no clause
applied — a lone `Check again` in a notice — the same label shipped at 32px on
one page and 44px on the next, which is the operator's report re-created by the
rule meant to remove it. One rule cannot disagree with itself.

The cost is that secondary actions inside cards (`Copy report`, `Check again`)
grow from 32px to 44px, making failure cards taller. That is the deliberate
trade: the frozen requirement says "a button that sits on the same row as a
text field, a dropdown, **or another button** is the same height as it", and
"the same action looks the same on every page".

### 4.2 The mechanism

- **B1 (class assertion, `ui` project, jsdom).** Renders every wizard page in
  every state and asserts **no element carries `btn-sm`** and no skip/exit
  carries `btn-quiet`. Checkable in jsdom because it compares class names.
- **B2 (measurement, `.browser.test.tsx`).** Asserts a `.btn` and an `.input`
  render the same height, and that `Use this model` equals the `<select>` beside
  it. **Wrapped in `<div className="seal-app seal">`**, because every size in
  `seal.css` is `.seal .btn` (`:80`) and rendered bare both boxes are `auto` —
  `0 === 0`, the vacuity that moved it out of jsdom. Precedent for both the
  project and the wrapper: `src/ui/session/MessageRow.browser.test.tsx:13,32`.

Pages and states B1 renders: `ProviderStep` (nothing chosen, chosen, connected
with `verified` true and false, key-rejected, unreachable, rate-limited,
`test-failed` with cause `other`, vault-locked, vault-missing, blocked Ollama,
saving, testing, and `failed` with stages `save`/`default`/`test`); `RepositoryStep` (all ten states of §5);
`VaultStep` (create, yubikey, own-key, each failure kind, resume, reopen,
needs-attention); `PasskeyStep` (**first-run with no link, `needsLink`,
`needsLink` + `linkHidden`**, add-device, each failure kind — `needsLink` is the
only state where `LinkField`'s `Use it` renders); `DoneStep` (all-ok, with a
failing row, with a failed repo read); `SetupGate`'s two failure cards;
`Unreachable`; `ReportDialog`.

### 4.3 Sites this changes

Every `btn-sm` in `ui/setup/` becomes `btn` — 32 call sites. The ones whose
clause is not obvious:

| Site | Now | After |
|---|---|---|
| `Use this model` (`ConnectResult.tsx:67`) | `btn btn-sm` | `btn` |
| `Go back to step 2` (`ConnectResult.tsx:96,106`), `Test again` (`:147`) | `btn btn-sm` | `btn` |
| `Copy report` (`ReportButton.tsx:10`) | `btn btn-sm` | `btn` |
| `Check again` in `CheckLine`'s notices (`RepositoryStep.tsx:267,283`) | `btn btn-sm` | `btn` |
| `Reopen the vault` (`RepositoryStep.tsx:41`), `Try again`/`Check again` (`:114-115`) | `btn btn-sm` | `btn` |
| `Check again` on the R0 card (`RepositoryStep.tsx:98`) | `btn btn-sm` | `btn` |
| `Use it` (`linkParts.tsx:36`) | `btn btn-sm` | `btn` |
| `Check again`/`Try again`/`Resume`/`Reopen` in `VaultStep` (`:35,69,173,180,187`) | `btn btn-sm` | `btn` |
| `Check again`/`Continue unprotected`/`Go back` (`PasskeyStep.tsx:50,122,142,145`) | `btn btn-sm` | `btn` |
| `Check again`/`Try again` in `SetupGate` (`:37,43`), `Try again` in `Unreachable` (`:16`) | `btn btn-sm` | `btn` |
| `Continue with <provider>` (`ProviderStep.tsx:61`) | `btn btn-primary` | unchanged — already 44 |
| `Continue without a working provider` (`ProviderStep.tsx:22`) | `btn btn-sm btn-quiet` | `btn` |
| `Go back` in the passkey confirm (`PasskeyStep.tsx:145`) | `btn btn-sm btn-quiet` | `btn` |
| `Use a different link` (`linkParts.tsx:52`) | `btn btn-sm btn-quiet` | `btn` |
| `Continue without a passkey` / `Not now` (`PasskeyStep.tsx:132,134`) | `btn btn-quiet` | `btn` |
| `Not now` (`RepositoryStep.tsx:185`) | `btn-quiet push` \| `btn` | `btn`, no `push`, always |
| `Continue anyway` (`RepositoryStep.tsx:180`) | `btn btn-quiet push` | `btn`, no `push` — pins at `RepositoryStep.test.tsx:106` **change** |
| `Continue anyway` (`ConnectStep.tsx:77` → `ProviderStep`) | `btn btn-quiet push` | `btn`, no `push` |
| `Copy command` (`parts.tsx:152`) | `btn btn-xs` | **unchanged** |

`DoneStep`'s `Fix this` (`:156`) and `Check again` (`:164`) become `btn` too:
under one rule there is no row to exempt, and a 44px button in a `.card-row`
grows the row rather than breaking it (`seal.css:137`, `padding:12px 16px`).

`ConnectResult`'s **only** change is these classNames. Its logic, its sentences,
its `step:'connect'` literals and its test file are untouched.

**On the label-change clause.** The requirements originally read "does not make
the button taller, shorter, **or push its neighbours sideways**". The width half
cannot be honoured: `.seal .btn` is `height:44px; padding:0 16px;
white-space:nowrap; flex-shrink:0` with **no width** (`seal.css:80`), so a longer
label necessarily widens the button. That is normal button behaviour, and it is
what the requirement's own two examples produce.

The **operator withdrew the width half on 2026-12-07** (requirements, *Every
button in the wizard is the same size as its neighbours*, recorded there as a
scope clarification, not an expansion). What remains, and what B16 asserts, is
the part that protects the layout: **the height never changes, no neighbour's
height changes, and nothing wraps.**

## 5. The repository step's exit

`Not now` renders as `btn` in every state, in the `onb-foot` row, with no `push`
on itself and none on any sibling in that row. The foot is derived from the
render condition at `RepositoryStep.tsx:168-185` — `canContinue` is
`phase === 'added'`, `failedCheck` needs `added` plus a settled, unhappy check:

| State | Foot (from `:168-185`) |
|---|---|
| `idle` | **Add repository** (primary) · Not now |
| `adding` | **Add repository** (busy, disabled) · Not now (**disabled**, see below) |
| `added` + checking | **Continue** (primary) · Add another repository · Not now |
| `added` + ok | **Continue** (primary) · Add another repository · Not now |
| `added` + failed check | **Continue** (primary) · Continue anyway · Not now |
| `added` + check did not answer | **Continue** (primary) · Continue anyway · Not now |
| `failed` add / replace | **Add repository** (primary) · Not now |
| `failed` check | **Add repository** (primary) · Not now |
| R0 unreadable | Not now (alone) |

The three `failed`/R0 rows correct rev 2, which named `Try again`/`Check again`
in the foot. Those live in the body's `FailCard` (`:114-115`) and `Notice`
(`:98`); the foot's primary is `Add repository` (`:170`), suppressed only when
`unreadable`.

`Not now` is `disabled` **only** while a request is in flight (`adding`). That is
not a dead end — the state resolves itself in seconds — and it is recorded here
because the requirements say "no state is a dead end" and a reviewer would
otherwise read it as one.

`Add another repository` stays `btn`. Nothing else about the step changes.

## 6. The completion page

- Row list unchanged: Access, Vault, Provider, Model, Repository. The eyebrow
  keeps `${passed} of ${list.length} checks passed`, so it stays "N of 5" — it
  counts **checks**, not steps.
- The progress bar has **four** cells, and the `bad` cell is derived from the
  failing row:

```ts
/** Which of the four steps a check row belongs to. Access is step 1; Model
 *  belongs to the provider step, because the model is chosen there. */
const ROW_STEP: Record<string, 1 | 2 | 3 | 4> = {
  Access: 1, Vault: 2, Provider: 3, Model: 3, Repository: 4,
}
const bar = (bad: Row[]): ('on' | 'bad' | 'off')[] => {
  const cells: ('on' | 'bad' | 'off')[] = ['on', 'on', 'on', 'on']
  for (const r of bad) cells[(ROW_STEP[r.name] ?? 1) - 1] = 'bad'
  return cells
}
```

  Two failing rows in one step mark that one cell. This replaces both hardcoded
  literals (`:139`, `:143`).

## 7. The report's step name

`core/setup/report.ts:45` maps `step: 'connect'` to the display string
**"Connect it"**, which now names a page nobody can see:

```ts
const STEPS = { vault: 'Create your vault', connect: 'Choose a provider' } as const
```

**Only the string changes.** `SetupFacts` keeps `'connect'`, because
`ConnectResult.tsx:92,114,210,223` and `ReportDialog.test.tsx:8` pass it.
`report.test.ts` is unaffected: its connect cases assert `not.toContain(MARK)`
and specific provider/request/cause rows, never a `Step` row (`:22`, `:29-33`).
A new case pins the display string, because the rename is otherwise untested.

## 8. Test plan

### 8.1 Changed because the page they drive is gone

| File | Change |
|---|---|
| `ui/setup/ConnectStep.test.tsx` | becomes `ProviderStep.test.tsx`; both assertions kept verbatim |
| `ui/setup/ConnectResult.test.tsx` | **unchanged** |
| `ui/setup/report.test.ts` | **unchanged**, plus one case for the display string |
| `ui/setup/ReportDialog.test.tsx` | **unchanged** — `step:'connect'` still type-checks |
| `core/setup/flow.test.ts` | 11 `toConnect()` → `selectProvider(…)`; `:203`'s `toConnect(true)` **deleted**; `page:'connect'` → `'provider'`; no `back()`/`toKey()` test exists to delete (verified: `grep` finds none in `flow.test.ts` or `SetupGate.test.tsx`); new cases: `selectProvider` resets `savedName` and the connect state, `toProvider` lands on `'provider'`, `reopenForKey` returns to `'repository'` when called from there and to `'vault'` on failure |
| `ui/setup/SetupGate.test.tsx` | both cases clicking `Continue with Anthropic` (`:38` **and** `:52`) become select-then-`Save and test` on one page |
| `ui/setup/rail.test.ts` | four titles; `progress` gives four cells |
| `ui/setup/DoneStep.test.tsx` | "3 of 5 checks passed" still holds; the bar cases become four cells with the row→step map |
| `ui/setup/RepositoryStep.test.tsx` | `:106`'s `btn-quiet` pin on `Continue anyway` becomes `btn` |

### 8.2 New cases

| # | Case | Guards |
|---|---|---|
| B1 | no `btn-sm` anywhere in the wizard; no skip/exit is `btn-quiet` — over §4.2's state list | the button report, D3/D4 |
| B2 | in a browser, wrapped in `.seal-app.seal`: `.btn` and `.input` render the same height; `Use this model` equals its `<select>` | the reported instance, measured |
| B3 | `Not now` is not `btn-quiet`, is not underlined, and shares the foot row with `Add repository` | the skip affordance |
| B4 | `Not now` renders in all ten repository states | no dead end |
| B5 | the rail has four entries and no `connect` | the outline |
| B6 | `progress(3)` has four cells | the bar |
| B7 | `providerHint` gives each of its six hints, including throttled ≠ failed | §2.3 |
| B8 | changing provider after typing a key clears the field (the keyed subtree) | the security blocker |
| B9 | `Finish setup` on the merged page lands on `'repository'` | the wiring |
| B10 | the report's `Step` row reads "Choose a provider", never "Connect it" | §7 |
| B11 | `Use Ollama on another machine` focuses the address field | §3.5 |
| B12 | the merged page with nothing chosen renders a disabled primary and no fields | §3.1's first paint |
| B13 | the merged page renders each vault-closed recovery — `Reopen the vault` when locked, `Go back to step 2` when missing — and each of the three `failed` stages | §3.3's "what the merge must not change" |
| B14 | at 420x700, every wizard page's primary action and `Not now` are **reachable** (scrolled to and clicked), not necessarily visible without scrolling | the requirements' narrow-window constraint |
| B15 | pressing `Not now` **through the flow** reaches `page: 'done'` | the skip works, end to end |
| B16 | the label `Save and test` vs `Save and test again` does not change the button's **height**, and no neighbour changes height or wraps | Done-when 2 at its true limit (see below) |
| B17 | `Back` renders on the provider page **in every state**, and pressing it lands on the vault page; from a ready vault that page offers `Continue to providers`, which returns to the provider page | §3.2, §3.2.1 |
| B18 | the vault page with a **ready** vault renders a forward control, not an empty page | §3.2.1, the baseline's "no state is a dead end" |

### 8.3 e2e

| File | Change |
|---|---|
| `e2e/fixtures.ts:80-84` | remove the `Continue with Ollama (local)` press; `Use Ollama (local) and test` then `Finish setup` on one page |
| `e2e/setupToRepository.ts:26-33` | same |
| `e2e/01-setup.spec.ts:36-42` | same; the "Connect Ollama (local)" heading assertion goes |
| `e2e/09-lifecycle.spec.ts:48-51`, `22-composer-restart.spec.ts:31-34`, `29-session-mark.spec.ts:50-53`, `34-live-without-reloading.spec.ts:32-35` | same |
| `e2e/26-access-setup.spec.ts:34-40` | "Continue with Ollama (local) is disabled" becomes "no test action while Ollama is not running"; `Use Ollama on another machine` asserts the address field is focused; the `Go back to Choose a provider` rail assertion is deleted with the rail row |

### 8.4 Visual baselines

Six `Onb4*` scenes plus `OnbDoneCheckFailed` (`scene-list.ts:142-193`) drive the
connect page; each `act` is re-pointed at the merged page, and
`OnbDoneCheckFailed`'s completion page gains the derived four-cell bar.
`approved.json` is **empty**, so no scene is hash-gated, but `differences.md` is
a CI gate and must be regenerated with `npm run test:visual` in the same commit.
`notes.ts:137,148` group the onboarding scenes and quote the connect copy.

Because every wizard button grows by 12px, the `Onb2*` vault-failure scenes move
too, not only the `Onb4*`/`OnbDone*` ones.

## 9. Security

No opcode, no new request, no new field, no `~/.seal/` path. Four statements:

- **§3.4 is the one real security consequence of the merge**, and it is a fix:
  keying the field subtree by `card.id` is what stops a typed API key being
  submitted under a different provider.
- **The token discipline is untouched.** `RepositoryStep` clears its token on
  dispatch and on replace; the provider key keeps `type="password"`,
  `autoComplete`, and clear-on-submit.
- **The report still carries no free text.** §7 renames a display string; it adds
  no field, and `provider` stays restricted to the built-in allow-list
  (`report.ts:46`).
- **No new copy interpolates a request value.** The merged page composes existing
  fixed sentences only.

**PRE-EXISTING, not this change's:** `ProviderStep.tsx:35` interpolates
`skipFailure.message` (server text) into a notice. Not in the report, not
touched here; filed separately if it is worth tightening.

## 10. What this does not change

- The vault step, the passkey step, the repository form and check, the
  completion page's rows, `Seal.Setup.State`, every server route, `handleRepo*`.
- `ConnectResult`'s logic, sentences and `step:'connect'` literals — only its
  `className`s (§4.3), and its test file is untouched.
- `SetupFacts`' union.
- `connectFailed` and `testOutcome` stay in `ConnectResult.tsx`; `providerHint`
  uses them, it does not replace them.
- The old app's wizard (retired separately).

## 11. Risks

| Risk | Mitigation |
|---|---|
| A typed API key reaches the wrong provider | §3.4's `key={card.id}`; B8 |
| The merge drops a connect outcome | `ConnectResult` keeps every branch and its test file is unchanged; only its container moves |
| A provider change leaves stale connect state | the reset moves into `selectProvider` (§3.3); a flow case pins it |
| The merged page pushes the key field below the fold | the list is always visible and the fields follow it (§3.1); the foot is pinned outside the scroll; B14 walks 420x700 |
| `btn-sm` re-appears in a new site | B1 renders every page and state; one rule, no exemptions |
| The taller failure cards make a page scroll | they already scroll (`.onb-scroll`); the visual scenes record the new heights |
| `Not now` becomes as prominent as Add | it is outlined, Add is filled |
| `differences.md` drift fails CI | regenerated in the same commit |
| A rail row leads somewhere with no exit | the provider row goes to `toProvider`, which always has a forward control (§2.2) |

## 12. Design review gate — triage

**Round 1** — PM, Architect, Designer, Security, CTO all NEEDS_REVISION.

| # | Finding | Reviewer(s) | Bucket | Action |
|---|---|---|---|---|
| 1 | `toConnect`/`back`/`toKey` deletion strands `SetupGate:70,96` and loses the connect reset | Architect (B1), CTO (4) | **IN SCOPE** | `toProvider`, reset into `selectProvider` (§3.3) |
| 2 | `reopenForKey` loses the vault card and yanks off the repo step | Architect (B2) | **IN SCOPE** | returns to caller, `'vault'` on failure (§3.3) |
| 3 | `done.connect` contradicts `SetupStepId`; three rail functions unassigned | Architect (B3), Designer (Q1), CTO (7) | **IN SCOPE** | `providerHint` (§2.3) |
| 4 | typed API key survives a provider change | Security (blocker) | **IN SCOPE** | `key={card.id}` (§3.4), B8 |
| 5 | `SetupFacts` union removal breaks `ConnectResult`/`ReportDialog.test` | Security, CTO (5) | **IN SCOPE** | union kept; string renamed (§7) |
| 6 | promoting `RepositoryStep:115` out of `.fail-actions` creates the defect | PM (1), Designer (B1) | **IN SCOPE** | one rule, no exemptions (§4.1) |
| 7 | `.notice` exemption hides the `Continue without a working provider` case | PM (1) | **IN SCOPE** | idem |
| 8 | `Not now` still pushed right in the `failedCheck` foot | Designer (B2) | **IN SCOPE** | per-state foot table (§5) |
| 9 | `DoneStep` bar hardcodes index 4; 5 rows → 4 cells undefined | Architect (B4), CTO | **IN SCOPE** | explicit map (§6) |
| 10 | B2 unwritable in jsdom | CTO (1), Designer | **IN SCOPE** | `.browser.test.tsx` (§4.2) |
| 11 | B1 red on `DoneStep:156,164`, `linkParts:36` | CTO (2), PM (2) | **IN SCOPE** | one rule covers them (§4.3) |
| 12 | `PasskeyStep` listed with no states, so B1 misses `needsLink` | PM (2) | **IN SCOPE** | state list (§4.2) |
| 13 | `Use Ollama on another machine` has no successor | Architect, Designer (B4), CTO (3) | **IN SCOPE** | focuses the address field (§3.5), B11 |
| 14 | collapse on `configured` is backwards | PM, Designer (B3) | **IN SCOPE** | moot — the collapse is withdrawn (plan gate); the list is always visible |
| 15 | D4 contradicts `Continue anyway` staying `-quiet` | PM, Designer (B5) | **IN SCOPE** | `btn` (§4.3) |
| 16 | `ConnectStep`'s idle `Details` unassigned | Architect | **IN SCOPE** | §3.3 table |
| 17 | empty `providers`: footer must survive | Architect | **IN SCOPE** | §3.1's first-paint rules |
| 18 | `Not now` disabled during `adding` | Designer | **IN SCOPE** | §5 |
| 19 | `keyed` read once per mount is wrong post-merge | Security (blocker) | **IN SCOPE** | §3.4 |
| 20 | stale citations | PM, Architect (B5), CTO | **IN SCOPE** | corrected |
| 21 | `SetupGate.test.tsx:52` also breaks | CTO (6) | **IN SCOPE** | §8.1 |
| 22 | 12 `toConnect` not ~15; 6 `Onb4*` scenes not 9 | CTO | **IN SCOPE** | §8.1, §8.4 |
| 23 | `RepositoryStep.test.tsx` pins `Continue anyway` as `btn-quiet` | CTO | **IN SCOPE** | §8.1 |
| 24 | `Change provider` among 48px rows reads as a row | Designer | **IN SCOPE** | moot — no `Change` control |
| 25 | name a success number (time provider→finish) | PM | **NEW REQUIREMENT** — declined | not requested, no instrumentation exists, DoD 7 covers it |
| 26 | show the model picker before a successful test | PM (Q1) | **CONSTRAINT CORRECTION** | `ConnectResult` renders it only under `case 'connected'` (`:172,194-195`) |
| 27 | should re-selecting a provider confirm | PM (Q2) | **CONSTRAINT CORRECTION** | it never has; confirming would be a new behaviour |
| 28 | rail hint for a returning operator | Architect (Q2) | **CONSTRAINT CORRECTION** | an already-complete setup never shows the wizard |
| 29 | `configured` or `selected` as the collapse trigger | Designer (Q2) | **IN SCOPE** | moot — no collapse; same as #14 |

**Round 2** — Security APPROVED, PM APPROVED, Designer/Architect/CTO NEEDS_REVISION.

| # | Finding | Reviewer(s) | Bucket | Action |
|---|---|---|---|---|
| 30 | a lone action button's height is undecided, so one `Check again` ships at 44 and 32 | Designer (B1) | **IN SCOPE** | one rule, no exemptions (#7) |
| 31 | §5's foot table names buttons not in the foot, in three of nine rows | Designer (B2) | **IN SCOPE** | derived from `:168-185` (#8) |
| 32 | the merged page's first-paint foot is undefined; `ConnectStep` requires a card | Designer (B3), Architect (1), PM (1) | **IN SCOPE** | §3.1's first-paint rules (#9), B12 |
| 33 | B2's second assertion has no row to measure; `:283` is a lone notice button | Designer (B4), CTO (1) | **IN SCOPE** | B2 re-pointed (#11) |
| 34 | the provider rail row → `toVault` is a dead end on a ready vault | Architect (blocker) | **IN SCOPE** | → `toProvider` (#10) |
| 35 | B2 needs the `.seal-app.seal` wrapper or it passes at `0 === 0` | CTO (2) | **IN SCOPE** | §4.2 (#12) |
| 36 | `flow.test.ts:203`'s `toConnect(true)` cannot become `selectProvider` | CTO | **IN SCOPE** | deleted (#18) |
| 37 | the eyebrow/`progress` call sites are not listed | CTO | **IN SCOPE** | §2.1 table (#19) |
| 38 | `Change` inside a `<label>` joins the radio's name | Designer | **moot** — no `Change` control | n/a |
| 39 | `ConnectResult` "not edited" contradicts §4.3 | PM (2), CTO | **IN SCOPE** | restated as className-only (#14) |
| 40 | §12 #17 "already renders with no card" is false | Architect (1), PM (1) | **IN SCOPE** | struck (#16) |
| 41 | §2.3's "pinned by a rail assertion in SetupGate.test" — there is none | Architect (2) | **IN SCOPE** | pinned by B7 (#17) |
| 42 | §3.2 "verbatim" hides the `providerBlocked` addition | Architect (3) | **IN SCOPE** | stated (#15) |
| 43 | §10 should say `connectFailed` is kept, not replaced | Architect (3) | **IN SCOPE** | §10 (#3) |
| 44 | state lives in `ProviderFields`, not `ProviderStep`; `submit` must travel with it | Security (1) | **IN SCOPE** | §3.3 (#14) |
| 45 | revision log row 12 says "above", §3.1 says after | PM (3) | **IN SCOPE** | log corrected (#20) |
| 46 | B8 should assert "no `api_key` in the saved body", not only "field empty" | Security (sugg) | **IN SCOPE** | B8 sharpened |
| 47 | `Continue` and `Continue anyway` both call `onNext`, so R3 makes two equal routes to one destination | Designer (sugg) | **NEW REQUIREMENT** — declined | merging them changes the failure copy; the requirements keep both |
| 48 | `ProviderStep.tsx:35` interpolates `skipFailure.message` | Security | **PRE-EXISTING** | §9; not in the report, not touched |

Counts across both rounds: **42 IN SCOPE, 4 CONSTRAINT CORRECTION, 1 PRE-EXISTING,
2 NEW REQUIREMENT (both declined)**.

Two rounds of review, and the most useful thing round 2 produced was the
observation that rev 2's own rule was re-creating the reported defect wherever it
did not apply. The revision above is smaller than rev 2, not larger.
