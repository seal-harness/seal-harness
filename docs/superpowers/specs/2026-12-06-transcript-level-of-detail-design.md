# Transcript level of detail — Design (rev 4)

**Requirements**: `docs/superpowers/requirements/2026-12-06-transcript-level-of-detail-requirements.md`
(approved 2026-12-06, frozen — all five defaults taken).
**Scope**: the web session transcript viewer, `frontend/src/{core,ui}/…`, served at
`?ui=new`. No backend change, no wire change.
**Status**: rev 4 — **round 3 returned 3 × APPROVED (PM, Security, Designer) and
2 × NEEDS_REVISION (Architect, CTO) with 3 blockers and no scope changes.**
All three are applied below; rev 4 is the gate-approved design.

## 0a. What changed in rev 4

Round 3 found the design sound in shape, mechanism and benefit: PM confirmed the
`hasWork` fix in code (`messages.ts:301` excludes `ASK_HUMAN` from the steps
group, but the answer arrives as a `DecisionRow` inside the same turn, so a
question-only turn is correctly `hasWork: true`); Security re-verified the
`HIDDEN` boundary, the tagged map and the memo; Designer confirmed position 1
renders the frozen sample and no section still reads as chrome.

| Round-3 blocker | Rev 4 |
|---|---|
| `FoldBundle.running` **has no producer** — `session.ts:75` sets `streaming: true` only on the live row, and `TranscriptView` (`session.ts:27-33`) exposes nothing else | §2.3 — `running := rows.some(r => r.streaming)`; §5.5 names the existing transcript subscription as the carrier. No new file; `session.ts` stays out of scope |
| A thinking block has **no override id**, and `MessageRow.tsx:141` keys thoughts by array index — unstable across a streaming update | §2.3 — id is `${row.key}:think:${i}`, owned by `render.ts`; §8.4 test 14 clicks the Thinking button at position 1 and asserts the level did not move |
| §9's "the fixture passes `level={MOST}` where needed" means editing **all 34** `mountTranscript` call sites | §8.6 — the default lives in the fixture **signature**: `mountTranscript(…, level = MOST)` |

**Round-3 suggestions applied:** the work line needs **no CSS at all** (§3.4 —
`className="turn-work qrow-text"` inherits the existing hover/press states from
`seal.css:95-96`); the semaphore re-checks `state === 'loading'` so a queued
request drops on close (§4.2); the `render.ts` memo Map is bounded (§8.1);
`forcedOpen` is **deleted** from the resolver (§2.3) as a round-2 footgun;
`callLabel` gains a `HIDDEN` guard in `tools.ts` (§3.4); the question-only work
line **omits** the count clause (§3.4); an override made at 1 is not live after
`1→3→1` (§2.6, test 9); `WU1` precedes `WU5` (§8.6); the e2e spec asserts a
chosen level survives a `reload()` (§9); `dayChange`, `purpose` and `what` are
owned by WU4 (§8.6).

## 0. The organising rule of rev 3

Round 1 found defects in the design's *shape*. Round 2 found that **each of
rev 2's fixes leaked state past the fold ceremony** — six independent instances,
found by four reviewers from four different directions:

| Leak | Found by |
|---|---|
| `prepare()` wired to the click, so a cross-tab level change skips it | Architect, Security |
| A per-turn toggle removes rows but never calls the ceremony | Designer |
| The running-turn "stay open" stored as an override → cleared mid-turn | PM |
| The deep-link `anchor` never released → a row welded open forever | PM |
| `pinned`/`anchor` missing from the memo key → a stale render drops pinned rows | Security |
| `beforeLevel` and the render sampling inputs separately → old key set | Architect |

Rev 3 replaces the ad-hoc "clear the map on level change" rule with **one
invariant**, stated once and relied on everywhere:

> **FOLD INVARIANT.** Everything that decides what is open is either
> **(a) derived** from inputs the clear cannot reach — the level, the turn's
> `running` state, `pinned`, `anchor`; or **(b) tagged** with the level it was
> made at, so a stale map is **inert by construction**. Nothing that decides
> what is open lives as a plain entry in a map that is cleared on a level
> change.
>
> **CEREMONY INVARIANT.** Every change that adds or removes rows goes through
> **one** pre-commit ceremony, keyed on the **change**, not on the control that
> caused it: the level value (whoever changed it), a turn toggle, or a reveal.

### Round-2 findings and where they are fixed

| Round-2 finding | Rev 3 |
|---|---|
| Turn render order backwards (`header, you, final`) | §3.2 — `you` → work line → rest → `final` |
| `hasWork` breaks the operator's question carve-out | §3.1 — predicate widened to decisions/failed/stopped |
| Running-turn stay-open cleared mid-turn | §2.3 — derived from `running`, not stored |
| `anchor`/`forcedOpen` never released | §6 — reveal is overrides only; anchor never enters the resolver |
| `pinned`/`anchor` missing from the memo key | §8.1 — the memo keys on the **bundle version** |
| `beforeLevel` and render sample separately | §5.1 — one committed bundle, consumed by both |
| Ceremony only on the control | §5.1 — ceremony keyed on the level *value*; §5.5 on any fold |
| `labels.ts` clip unimplementable; bypasses `HIDDEN` | §3.4 — bound applied in `labels.ts`; consumes `Step` only |
| Cross-tab stale override map | §2.6 — level-tagged map, inert when stale |
| `MOST` as the production default | §9 — default is position 1; the fixture passes `MOST` |
| Tests 17–23 unimplementable; 3 files unowned | §8.6 — fixture + `newBelow.ts` + `window.ts` given owners |
| Width claim asserted in jsdom (vacuous) | §8.5 — moved to a browser test at two widths |
| e2e re-expression can pass with a dead control | §9 — the closed state must be asserted |
| No `IntersectionObserver` in the tree or in jsdom | §4.2 — feature-detected eager fallback + a test-setup stub |
| WU4 cannot pass `make check` alone (`ForkDraftPage.tsx:33`) | §8.6 — the union member ships with its two branches |
| Work line has no subordinate treatment under a frozen `seal.css` | §3.4 — one rule in `app.css` (operator decision) |

### Constraint corrections (premises fixed, design unchanged)

1. **`MessageRow` has no `convLen`.** The field is `forkAt` (`messages.ts:66`,
   set from `e.convLen` at `:171`). Recorded as an erratum; the frozen
   requirements are **not** edited — it changes no behaviour, because grouping
   uses neither name.
2. **"Nothing is fetched" was already approximate.** `StepsRow`'s "Show result"
   fetches shortened slices today (`StepResult.tsx:20-24`). Position 3 changes
   *when*, not *whether*. §4.2 governs the when.

### Operator decisions (all defaults taken)

**At requirements approval:** one level for the reader across all sessions; the
level change clears individual overrides; numbered positions 1/2/3 with "Less
detail"/"More detail" ends; no position names; sessions open at position 1.

**At rev 2 approval:** a turn that ran no tools shows no work line; the end
labels keep their words at every width; e2e sets position 3 and keeps its
assertions; the control is usable in an archived session; "what ran" is
humanised.

**At rev 3 approval:** the work line's treatment is a rule in
`src/styles/app.css` (not the bordered `.step` compromise). **Superseded in
rev 4 by something strictly smaller:** Designer found that
`className="turn-work qrow-text"` inherits the existing hover/press states from
`seal.css:95-96` and needs **no CSS at all**. That is less change than was
approved, so it needs no new sign-off — but it is recorded here because it
removes the only reason to touch `app.css`.

## 1. Problem shape

The transcript's unit is the **model call**, not the conversation:
`messageRows` emits one row per entry, so one person's message yields N assistant
rows and M steps rows, and `MessageRow` prints sender/time/model/tokens on every
one. Nothing groups them, so nothing can "show less".

Two facts drive the design:

1. **Turn boundaries come from row order and `from: 'you'`**
   (`messages.ts:180-181`). `forkAt` is the fork anchor and is not used for
   grouping.
2. **No disclosure can be told what to do from outside.** `Disclosure` keeps
   `open` in `useState` and only ever opens (`:8-11`); `StepsRow` keeps three
   `Set`s; each thinking block keeps its own. Making the level authoritative is
   a state-ownership change — the bulk of the work.

## 2. The level as data

### 2.1 Positions — `core/transcript/detail.ts` (new, pure)

```ts
export const LEVELS = 3
export const MOST = LEVELS
/** 1-based hints: index i is position i+1. A fourth position cannot be added without one. */
export const HINTS: readonly string[]
/** Total: null/""/"0"/"9"/"abc"/"2.5" all yield a valid position. */
export function readLevel(stored: string | null): number
```

`readLevel` is total — `1 ≤ readLevel(x) ≤ MOST` for every string (property test).

### 2.2 The persisted preference

Modelled on `core/appearance/theme.ts`: `LEVEL_KEY`, `createDetail(storage)`,
`detailFor(storage)` (one per storage), `storage.onChange` for cross-tab.

```ts
export type DetailChoice = { level: number; kept: boolean }
export type Detail = Store<DetailChoice> & { choose(level: number): void }
```

- `choose` clamps; is a **no-op at the current level** (clicking the current
  position must not clear overrides); sets `kept: false` when the store throws.
- `createDetail` **reads and never writes** until someone chooses, so a person
  who never touches the control has nothing stored.
- `sharedStore` — one level for the reader, across sessions, tabs and restarts.

### 2.3 What is open: derived inputs, never stored

```ts
// core/transcript/overrides.ts
export type Overrides = ReadonlyMap<string, boolean>

/** A person's choices, valid only at the level they were made at. */
export type OverrideMap = { level: number; map: Overrides; version: number }

/** A stale map is inert by construction: nothing in it is consulted. */
export function liveOverrides(m: OverrideMap | null, level: number): Overrides {
  return m !== null && m.level === level ? m.map : EMPTY
}

export type ResolveInput = {
  minLevel: number
  level: number
  overrides: Overrides        // already filtered through liveOverrides
  /** The turn is running, so its finished replies stay as shown. DERIVED, not stored. */
  running: boolean
  /** This row or item holds focus or a selection. */
  pinned: boolean
  id: string
}
export function resolveOpen(i: ResolveInput): boolean
export function turnOpen(level: number, overrides: Overrides, turnId: string): boolean
export function turnFloor(level: number, overrides: Overrides, turnId: string, running: boolean): number
```

`resolveOpen` = `overrides.get(id) ?? (pinned || turnFloor(...) >= minLevel)`.

**`forcedOpen` is deliberately absent.** Rev 3 declared it although §6 says the
anchor never enters the resolver — it was dead code *and* the exact round-2 weld
that left a row open forever. Deleting the field is the guard; a reveal is an
override in the level-tagged map (§6).

### 2.3.1 Where the inputs come from

| Input | Producer |
|---|---|
| `level` | `detailFor(sharedStore)` (§2.2) |
| `overrides` | `liveOverrides(taggedMap, level)` (§2.6) |
| **`running`** | **`rows.some(r => r.streaming)`** — the live row is the only row with `streaming: true` (`session.ts:75`); it is appended when a response starts and replaced when it finishes (`session.ts:139-146`), so the flag flips exactly with the turn |
| `pinned` | `pinnedKeys(content)` sampled **pre-commit**, in `beforeFold` (§5.3) |

`turnFloor` = `running ? Math.max(level, 2) : turnOpen(...) ? Math.max(level, 2) : 1`.

Rev 3 declared `running` "derived from the live stream" and gave it **no
producer**: `TranscriptView` (`session.ts:27-33`) carries only
`{phase, rows, older, gap, replaced}`, and `Transcript` has no stream store. The
row flag is the signal that is actually reachable, and it is exact.

### 2.3.2 Item ids

Stable ids, computed by `render.ts` (which emits the items), never by the view:

| Item | id |
|---|---|
| the person's message / any row | `r:${row.key}` |
| the turn's control (work line) | `turn:${turn.id}` |
| a step's input / result | `i:${step.key}`, `p:${step.key}` |
| **a thinking block** | **`${row.key}:think:${i}`** |

The thinking id is `${row.key}:think:${i}` and not the array index alone
(`MessageRow.tsx:141` keys thoughts by `i`): row keys are stable, and thinking
blocks do not reorder within a row, so the id survives a streaming update. An
index-only id would let an override open the wrong block or leak onto another
row's thought.

**The two inputs round 2 caught as leaks are now safe by construction:**

- **`running` is a parameter**, derived from the live stream. A level change
  cannot clear it, so a reply the person watched arrive cannot vanish when they
  move the level mid-turn.
- **The override map is level-tagged.** A cross-tab change that arrives through
  the store, one frame before any effect can clear anything, leaves a map whose
  `level` no longer matches — `liveOverrides` returns empty and the stale
  entries are **unreachable**, not merely cleared.

**The monotonicity invariant, stated precisely** (Architect Q5), for a fixed
`(overrides, pinned, running)` set — `forcedOpen` is not part of it (§2.3: the
anchor is an override):

1. **Emission is monotone in level.** `emitted(row, n) ⇒ emitted(row, n+1)`,
   because `turnOpen` is non-decreasing in `level` and a closed turn emits only
   its `minLevel 1` rows.
2. **Opening is monotone for emitted items.** `resolveOpen` is consulted only
   for items whose containing row is emitted, and a nested item (step
   input/result, thinking) is visible only if its row is emitted.
3. A per-item override can leave an entry *latent* — clicking a turn header
   closed at position 3 leaves step-input overrides set but unreachable until
   the turn reopens. Latent is not visible, so constraint 1 is (1)+(2).

Stated because `resolveOpen`'s formula alone does not imply monotonicity.

### 2.4 The work line: the turn's control, after the person's message

Rev 2 rendered the work line **before** the person's message. That contradicts
the frozen sample and Done-when 3 (`you → ▸ line → reply`), and it would insert
rows above the click point. Correct order is §3.2.

- **A turn has a work line iff it has something to fold** (§3.1 `hasWork`). The
  predicate does not depend on the level, so visibility is monotone.
- **Collapsed** (turn closed): the header, plus the turn's `minLevel 1` rows.
- **Expanded** (turn open): the header, then the turn's rows at their own
  `minLevel`.
- At positions 2–3 every turn starts open, so the header acts as the turn's
  summary bar and clicking it **closes** that turn to its conversation shape —
  Done-when 6's "closed on its own", and a genuinely useful "just the
  conversation, this turn" gesture.
- **The chevron follows the resolved open state**, never the level: a turn
  closed at position 3 shows a right chevron, or the control mis-signals.

A no-work turn loses only its header; its start stays visible because the `you`
row carries "You" and the turn's time (`MessageRow.tsx:135-140`).

### 2.5 The rows the level never touches

Rev 1 claimed these were distinct `kind`s. They are not (verified): repo setup is
a bare `MessageRow` with `from: 'seal'` and no marker (`messages.ts:190`); a
loaded skill is a `PreambleRow` (`messages.ts:167`) — the same kind as System
prompt and Tools, which *do* fold at 3. **Explicit discriminators**, set where
those rows are built:

- `MessageRow` gains `purpose?: 'repo'`.
- `PreambleRow` gains `what: 'system' | 'tools' | 'skill'`.

They are typed literals set inside branches gated on payload shape, never echoed
from transcript data (security-verified: a message payload cannot reach them).
A test asserts every never-folded row carries its marker, so a future row in the
same shape fails loudly instead of vanishing.

| Row | Never folded because |
|---|---|
| `DecisionRow` (question answered, approval decided) | an event the person is party to |
| `MessageRow` with `note` | Seal's note |
| `MessageRow` with `failed` | a turn failure, with cause and reference |
| `MessageRow` with `stopped` | a stopped reply and its note |
| `MessageRow` with `purpose: 'repo'` | repository setup |
| `PreambleRow` with `what: 'skill'` | a loaded skill |
| `PreambleRow` with `what: 'system' \| 'tools'` | **not** in the set — folds at 3 |

"Never folded" means **always emitted, never hidden by the level** — it does not
mean "open". A skill preamble is emitted as its summary line at every position
and its body opens at 3, like the system prompt. A test pins the distinction.

### 2.6 Where overrides live and when they die

They live in `SessionPage` beside the level, so a level change and the new
tagged map are one `setState`. (`Transcript` unmounts on navigation, but so does
`SessionPage` — `app/main.tsx:70` keys it by route — so the hoist exists for the
atomic update, not for persistence.) A session switch therefore starts empty.

- A level change retires the previous map **by tag** (§2.3), so there is no
  window in which stale entries are reachable — including the one frame a
  cross-tab change spends before any effect runs.
- `choose()` at the current level changes nothing and retires nothing.

## 3. Turns — `core/transcript/turns.ts` (new, pure)

### 3.1 `groupTurns` and `hasWork`

```ts
export type Turn = {
  id: string
  rows: readonly TranscriptRow[]   // never empty
  you: MessageRow | null
  final: MessageRow | null
  header: MessageRow | null        // the row that wears the turn's control
  hasWork: boolean
}
export function groupTurns(rows: readonly TranscriptRow[]): Turn[]
```

- A turn **starts** at a `from: 'you'` message row; rows before the first form
  an **opening turn** (`you: null`), shown and never dropped.
- `final` is the turn's last `from: 'agent'` message row that is not a note —
  **but `final` is `null` when the turn contains a `failed` row**, or the reader
  would be shown an intermediate blurb as the turn's answer, immediately before
  the failure card. A **stopped** reply is `final`: it is the last thing said,
  and its own note explains.
- **`hasWork` is "has something to fold"**, and rev 2's predicate was wrong: it
  omitted the rows the operator's own decision names.
  `hasWork` ⇔ the turn contains **any** of: a steps row, a `DecisionRow`, a
  `failed` or `stopped` row, any thinking, or ≥ 2 agent replies.
  (`messages.ts:301` excludes `ASK_HUMAN` from the steps group, so a
  question-only turn has no steps row — rev 2 would have given it no line,
  contradicting §0's recorded decision and the frozen text.)
- `header` is the row the work line renders after — the `you` row when present,
  else the opening turn's first row.
- `decision` rows stay inside their turn and stay visible at every position.

`groupTurns` is pure and **conserves rows**:
`groupTurns(rows).flatMap(t => t.rows)` is `rows` in order (property test).

### 3.2 What a turn renders at each position

Row order inside a turn, top to bottom:

```
you                       ← the person's message
▸ work line               ← only if hasWork
  (intermediate replies / steps, by position)
final                     ← the turn's reply
```

| Position | A turn contributes |
|---|---|
| 1 | `you`, work line (collapsed; clicking opens this turn), `final` |
| 2 | `you`, work line (open), every agent reply, the steps rows **open with one line per step**, `final` |
| 3 | as 2, plus thinking open, each step's input and full result open, preambles (system/tools) open as bodies |

Rev 1 rendered steps rows *closed* at position 2, making position 2 identical to
position 1 for a tool-heavy turn. The frozen wording is "its tool steps as one
line each", so position 2 opens the steps row; only inputs and results
(`minLevel 3`) stay closed.

**Never-folded rows sort inside the turn's slot, not after `final`**, so a
failure stays adjacent to what it interrupted.

### 3.3 Metadata

- **Timestamp**: at 1–2 the turn's header row wears the time and a day break
  marks a change of day; **at 3 every row keeps its `<time>` exactly as
  `MessageRow` renders it today** (position 3 must be at least what the viewer
  shows now).
- **Model and tokens**: gated to 3 — **the spans only**. `.msg-meta` also holds
  `RowTools` (copy link, recorded JSON, fork); removing the line whole would make
  forking unreachable at 1–2 (constraint 6). Verified: `RowTools` renders inside
  `.msg-meta` (`MessageRow.tsx:139`).
- **The day break is a field, not a row:** `MessageRow.dayChange?: string`,
  rendered **above** the row's own content, never inside `.msg-meta` (that line
  is baseline-aligned and would push `RowTools`). It is stamped by `render.ts`
  after grouping (it cannot be `messages.ts`, which runs before grouping), and
  it is not a keyboard stop.

### 3.4 The work line's content and treatment

Content — the requirements' sample's phrasing (humanised, operator decision):

> `seal-coder worked 44 s · 6 steps · read 2 files, ran make check`

- **duration** — first to last row's `at`, via `durationText`. **Omitted when
  either endpoint does not parse, and for a single-row turn.** `durationText`
  has no NaN guard (`steps.ts:77-85`) while `stepsRow` filters
  `!Number.isNaN(t)`; a turn containing a Seal notice (`at: ''`) would otherwise
  print `NaN h NaN min`.
- **count** — `stepsText`; **omitted entirely when the turn ran no tools.** Rev
  3 said `no tools`, but a question-only turn *did* do something (it asked), and
  the adjacent `DecisionRow` already says what — so the clause is dropped rather
  than printing an oddity next to a question. A thinking-only turn therefore
  reads as `seal-coder worked 12 s` with no count, which is honest.
- **what ran** — humanised from a small map (`read`, `ran`, `wrote`, …), falling
  back to the tool's own name.
- **Every clause omitted rather than falsified** — never `0 steps`, never
  `under 1 s` for a turn that did nothing.

**`labels.ts` bound and secrecy obligation** (`core/transcript/labels.ts`, new):

- It derives labels **only from `Step`** — `Step.label` and `Step.input` — which
  `stepOf` (`steps.ts:96-110`) already gates through `HIDDEN`, `inputLine` and
  `inputText`. It **never reads `Call.name` or `Call.input`** directly. Rev 2
  said "reuse `callLabel`'s clip", which does not exist: `callLabel` clips only
  the `BIN_EXEC` binary basename and returns every other tool name at full
  length (`tools.ts:64-73`).
- **It applies the bound itself** — `oneLine` (`LINE = 120`, `tools.ts:24-31`)
  to both the humanised label and the fallback tool name.
- Test: **a `SECRET_MANAGE` step contributes its name and nothing from its
  input** — pinning the gate at the new module rather than trusting it.

**Treatment — no CSS at all.** `className="turn-work qrow-text"` plus one base
rule in `src/styles/app.css`:

- **`qrow-text`** (`seal.css:274`) already gives a faint, borderless,
  radius-4, transparent, left-aligned, ellipsised one-line control, and — the
  part that cannot be had for free — it is already in the state list at
  `seal.css:95-96`, so it inherits the app's `:hover`/`:active` treatment.
  `app.css` loads after `seal.css` (`main.tsx:5-6`), so a later rule wins.
- The `.turn-work` base rule carries the properties `qrow-text` does not set:
  `display:flex; align-items:center; gap:6px; align-self:flex-start;
  width:fit-content; max-width:100%; min-height:20px; margin-left:8px;
  font-size:12px; line-height:16px; color:var(--faint); border-radius:4px`.
  **`align-self:flex-start` and `width:fit-content` are not optional**: the row
  is a stretched item in `Transcript.tsx:33`'s column flex, so without them the
  hover fill becomes a full-width band.
- **Focus is free** (`.seal button:focus-visible`, `seal.css:39`), so
  constraint 6 holds without a rule.
- The precedent for this shape is `seal.css`'s own `button.list-group`
  (borderless, `font:inherit`, 12px, `var(--faint)`, left-aligned).

It carries `aria-expanded`, `aria-controls` pointing at the turn's content, a
**short** accessible name naming what it does (`"Turn work"`), and a
description that **flips with state** (`"Show this turn's work"` /
`"Show only the conversation of this turn"`). A long hint as the accessible
*name* is poor for voice control and is announced on every press.

**The chevron and the label are the only folded-vs-short cue**, and `▸` alone is
subtle at 12px — stated because a no-work turn has no line at all, so "folded"
is exactly "line present, chevron right".

**`callLabel` gains a `HIDDEN` guard** (`tools.ts:64`): defence in depth, so a
future tool added to `HIDDEN` cannot yield a label derived from its input.

### 3.5 Synthesized rows and "new since you last looked"

`newBelow.ts:10` types a row as `{ key, streaming }`, so any non-streaming row
counts as a new message. Rule: **synthesized rows carry `entry: null` and are
skipped by `countNew`/`firstNew`/`markSeen`.** `newBelow.ts` is changed by this
feature and is owned by WU4 (§8.6). Tested, not incidental.

### 3.6 Dispatch

`Transcript.tsx:534-543` and `ForkDraftPage.tsx:136-138` both end in
`else → <StepsRow>`, so an unhandled kind renders a steps row against a row with
no `steps` — a crash. The union widens by **one** kind (`turnwork`); both
dispatches gain an explicit branch and become exhaustive switches.

Complete consumer inventory (verified by grep):

| Consumer | Needs |
|---|---|
| `messages.ts:93` | the union |
| `Transcript.tsx:534-543`, `:470` | a branch; `:470` is key-only |
| `ForkDraftPage.tsx:31-43`, `:136-139`, `:175` | a branch; `:33` reads `r.forkAt` on the non-steps branch → **`TS2339`** if the union widens first (§8.6) |
| `notices.ts:29-34` | `entry` |
| `session.ts:83-85`, `:149-157` | `entry`, `streaming` |
| `audit.ts:69-79` | key only |
| `keys.ts:31-35` | keys only |
| `sendAgain.ts:17-20` | skips non-messages |
| `newBelow.ts` | `key`, `streaming` |
| `render.ts` (new) | `key`, `entry`, `at`, `streaming: false` |

Every new shape carries `key`, `entry`, `at`, `streaming: false`.

## 4. The in-progress reply

### 4.1 Bounded window

A window of a few lines that **scrolls within itself**: `max-height` (not a
computed height, so a taller Markdown block is not silently clipped) with
`overflow-y: auto`, pinned to its own bottom **only while the reader is already
at the bottom**. `overflow: hidden` plus a translate — which rev 1 offered —
contradicts "scrolling within themselves" and makes earlier lines unreachable.

- The bound holds at **every position including 3** (frozen): it is about growth
  in *time*, not depth, so it is not a function of `level`.
- A reader who scrolls up inside it is not yanked back on the next token.
  Selection inside it survives, because only its text grows.
- Pinning reads `scrollTop`/`scrollHeight` in a layout effect; **no timer**, so
  the "no polling" rule is untouched.

### 4.2 Lazy shortened results at position 3

Auto-opening every result at position 3 means **mounting a row issues fetches**:
`LoadingPart` calls `full.open()` on mount and loops 256 KiB slices
(`StepResult.tsx:20-24`).

- **Feature-detect and degrade eagerly:**
  `if (typeof IntersectionObserver === 'undefined') { full.open(); return }`.
  Today's behaviour becomes the no-observer behaviour, which keeps jsdom honest.
  **There is no `IntersectionObserver` anywhere in `frontend/src`** and none in
  `test-setup.ts` (which stubs `scrollIntoView`, `scrollTo`, `WebSocket`), and
  jsdom 31.0.1 does not implement it — so without this every jsdom test mounting
  a position-3 shortened result would throw.
- **A test-setup stub reports `isIntersecting: true` on observe**, so component
  tests exercise the mount→open path.
- **Concurrency is capped by a module-level semaphore**, not per row: the burst
  is per re-mount, so a per-row cap would not bound it (Architect Q). The cap
  value is **4**.
- **A queued entry re-checks `state === 'loading'` before it issues**, so
  `close()`/unmount **drops** queued work rather than merely discarding late
  answers — otherwise a queue from a session the reader left survives
  `SessionPage`'s remount and starves the current session's results
  (Security round 3).
- **The burst is already bounded in fact** by `place()`'s window (`INITIAL = 40`,
  `BATCH = 10`) plus pinned rows, and a reveal is a bounded chain (a turn plus
  one step). The semaphore is a second belt, not the only one — stated so its
  value is understood as a tuning constant, not a correctness boundary.
- A **browser test** proves the lazy path: a non-intersecting row does not fetch.
- A deep link that targets a step inside a shortened result still opens and
  loads it on arrival, under the same rule and cap. A reload refetches (no
  cache); that is today's behaviour.

**A shortened result over a size ceiling stays behind a click** even at position
3 (Security round 3): "shows each step's full result" is met by the button being
present and one click away, and an unbounded auto-fetch of a very large result is
egress the reader did not ask for.

### 4.3 Settling

When the turn ends, `running` becomes false, so the derived stay-open ends and
the turn takes the position's shape. At position 1 that removes rows — a large
height change, so it goes through §5's ceremony (a turn ending is a fold
change), and it is the case a reader is most likely to hit.

## 5. The reader's place

### 5.1 One bundle, one ceremony

Rev 2 ran the ceremony from the control and let the render sample its own
inputs, so the two could disagree — and a disagreeing pair makes the re-anchored
range name a key the render never emits, which is exactly the tail-snap §5.2
documents.

```ts
/** Everything that decides what is open, computed ONCE per fold. */
export type FoldBundle = {
  level: number
  overrides: OverrideMap | null
  pinned: readonly string[]      // keys AND step ids, sampled from the DOM pre-commit
  anchor: { key: string; step: string | null } | null
  running: boolean
  version: number                // bumped on every fold; the memo key
}
```

**`beforeFold(next: FoldBundle)`** is a `useImperativeHandle` method on
`Transcript` (named so WU7's file scope is unambiguous), called synchronously:

1. `remember()` — measure the heights about to change.
2. `keeper.current?.prepare()` — record the pre-change `scrollTop` and anchor.
3. Compute the new rows **once**: `renderRows(turns, bundle)`.
4. **Re-anchor the range against the new keys.** Both endpoints must be live in
   the new key set, else step to the nearest surviving key on that side —
   `place()` maps a dead `first` to `total - INITIAL` *and* a dead `last` to
   `total` (`window.ts:33-38`), so fixing one endpoint silently widens the range
   to the session tail. `endRange` when following.
5. Clear `heights` **and** `guess`.
6. Commit the bundle to state (with its `version`).

Then the render consumes the **committed** bundle — `renderRows` never samples
`pinned` or reads overrides itself. The existing layout effect settles with a
valid `prepared`, and one `redraw` re-measures so off-page stand-ins use the new
level's heights. The memo keys on `version`, so the two calls are distinct
entries. **(Architect round 3, wording):** the second call is in fact a memo
*hit* under the same version, not a distinct entry — which is the correct
outcome, since identical rows and identical keys make
`fix(keys, range.current)` round-trip and §5.1 step 4's re-anchor stays valid.
Because `version` is in the key, a fold forces every turn to recompute rather
than serve pre-fold rows. Stated so an implementer does not insert a pointless
version bump between the two calls.

**Required order, never reordered:**
`beforeFold` [`remember` → `prepare` → render → re-anchor → clear] →
commit → layout effect [`remember`, `goToGoal`, `goToPlace`, `apply`] → redraw.
Never `flushSync` before `prepare`.

### 5.2 Why the range must be re-anchored before the commit

`Transcript.tsx:259` runs `range.current = fix(keys, range.current)` **every
render**. `fix()`→`place()`→`rangeOf()` round-trips exactly when both endpoints
are live; with one dead it snaps. So the re-anchor must happen pre-commit,
against the new key set, with both endpoints checked (§5.1 step 4).

### 5.3 Focus, selection and pinned rows

`pinnedKeys` maps focus and both selection ends to the nearest
`[data-scroll-key]` row (`scrollDom.ts:120-133`). Two rev-1/2 errors, corrected:

- **A row the level does not emit has no element to force open.** Pinned rows
  are **always emitted**, at their minimum visible shape.
- **Pinning is per item.** A focused `<pre tabIndex={0}>` lives inside a step's
  input (`StepsRow.tsx:94`), gated on `inputs.has(s.key)`; forcing the containing
  row open does not set that. `pinned` therefore carries **step ids as well as
  row keys**, and the resolver forces those items open.
- **Sampled pre-commit**, in `beforeFold`, and carried in the bundle — because a
  post-commit sample sees the folded DOM.

### 5.4 Heights and the stand-in space

`heightOf = heights.get(key) ?? guess ?? GUESS` (`Transcript.tsx:187`,
`GUESS = 120`). Clearing only `heights` leaves `guess` as the old level's
average, so off-page rows get stand-ins 3–6× too tall and the scrollbar lies.
Both are cleared in `beforeFold`; `guess` is re-derived from `remember()`'s
measurements of the new level's rows before the next paint. A browser test
asserts content height ≈ measured rows + stand-ins within tolerance.

### 5.5 Every fold change, not just the level

The ceremony is keyed on **the change**, not the control:

| Change | Who calls `beforeFold` |
|---|---|
| The level value changes — the control, or **a cross-tab `onChange`** | `SessionPage`'s `detail` subscription, synchronously outside React (the same shape as `transcript.subscribe(() => k.prepare())`, `Transcript.tsx:200`) |
| A turn's work line is toggled | `TurnWorkRow`'s `onToggle` |
| A deep link reveals folded content | the anchor effect |
| A turn starts or finishes (`running` flips) | the stream subscription, before the render |

Rev 2 wired only one of these. A cross-tab change and a per-turn toggle both
remove as many rows as a level change and would have hit the tail-snap defect.

## 6. Following a link

`anchorTarget` searches the **rendered** list (`audit.ts:69-79`), so at position 1
it finds nothing and `goToGoal` silently does nothing. Permalinks to
intermediate rows and steps exist today (`MessageRow`'s `anchor={row.key}`;
`Step.anchor` is `tc-${call.id}`).

1. Resolve the anchor against the **pre-fold** list (`groupTurns` →
   `turns[].rows`), not the rendered one.
2. Derive the **minimal reveal chain as overrides** — `turn:${id}`, plus the
   step's input/result — inside the bundle's tagged override map.
3. `renderRows` emits the target row; the anchor is used only to scroll to it.
4. **The anchor never enters `resolveOpen`.** Rev 2 passed it as a separate
   `forcedOpen` input that nothing released, so after a later move to position 1
   the row stayed welded open and position 1 stopped being what position 1 says.
   As an override in the level-tagged map it retires with the map (§2.3), and a
   test asserts that a deep link followed by a level change to 1 leaves nothing
   forced open.
5. **The level does not change** (Done-when 9), asserted.

## 7. The control — `ui/session/DetailControl.tsx` (new)

```
  Less detail   [1] [2] [3]   More detail
```

- Numbered buttons in `PageHead`'s control row, each `aria-pressed={level === n}`
  — the `aria-pressed` chip precedent (`FileView.tsx:92-93`), not a slider, so
  every position is exactly reachable by keyboard and touch.
- **The end labels keep their words at every width** (operator decision), as
  DOM-ordered visible text, so the direction survives `.page-head` wrapping.
  It is never carried by shape or colour alone (constraint 7).
- **`<div role="group" aria-label="Detail, less to more">`** — named, and
  asserted by a test.
- **Name and description separated:** the accessible **name** is short
  (`"1 of 3"`); the hint is a **description** — one hidden element **per
  position** (`${id}-hint-${n}`), each button's `aria-describedby` pointing at
  its own, plus a per-button `title` for the mouse. The hint container is hidden
  with the **existing inline `UNSEEN` pattern** (`Transcript.tsx:41`:
  `position:absolute; width:1px; height:1px; overflow:hidden; clip:rect(0 0 0 0)`);
  `seal.css` has no visually-hidden utility (verified: zero matches), and
  `hidden`/`display:none` would remove it from AT.
- Hints come from `HINTS`, exported beside `LEVELS`.
- Usable in an archived session (operator decision) — a view setting, not a
  mutation.
- A thin view: `useStore(detail)` in, `detail.choose(n)` out.

### 7.1 `Disclosure` — two-way

`Disclosure.tsx:8-11` only ever opens (`if (opened) setOpen(true)`), so a
level-derived `open` would mean **3→1 never closes anything**.

```ts
{ open?: boolean; onToggle?: (next: boolean) => void }
```

- `onToggle` given → **fully controlled**: no `useState`, render from `open`.
- `open` only → the latch form, fixed to react on **both** edges.
- neither → internal state, as today.

Call sites (verified exhaustive): `PreambleRow.tsx:19`, `MessageRow.tsx:91`.
**Both become fully controlled**, so the `open`-only latch form has **no
caller** in this change — it is kept only so the component's existing contract
is not narrowed. Stated so a dead branch is not shipped with a test for
behaviour nothing uses.

## 8. Files, tests, work units

### 8.1 New core (pure, unit-tested)

| File | Contents |
|---|---|
| `core/transcript/detail.ts` | `LEVELS`, `MOST`, `HINTS`, `readLevel`, `LEVEL_KEY`, `createDetail`, `detailFor` |
| `core/transcript/overrides.ts` | `Overrides`, `OverrideMap`, `liveOverrides`, `resolveOpen`, `turnOpen`, `turnFloor` |
| `core/transcript/turns.ts` | `groupTurns`, `hasWork`, `turnWorkParts` (data, not a row) |
| `core/transcript/labels.ts` | the humanised map; derives from `Step` only; applies `oneLine` |
| `core/transcript/render.ts` | `renderRows(turns, bundle)`, `dayBreaks`, per-turn memo |

`render.ts` was in rev 1's "changed" list with no test, yet it is the subject of
monotonicity, the three position shapes, the never-folded rule and the
memoisation. It is **new core, unit-tested**. `turnWorkParts` returns data, so
`turns.ts` need not depend on `messages.ts`.

**Memoisation** — rev 1's key could not work. `messageRows` returns a fresh
`rows` array every tick, so `groupTurns` yields fresh `Turn` objects every tick;
a memo keyed on the `Turn` object misses for every turn. Memoise **per
`turn.id`** in a `Map` **in `render.ts`** (a core test asserts `===`, so a React
`useMemo` would make the test meaningless), comparing the turn's rows
**element-wise by reference** — row objects *are* stable
(`piecesOf`/`stepsCache` WeakMaps; the live row is memoised via
`liveSeen`/`liveMade`, `session.ts:139-146`) — plus the bundle's `version`
(which covers level, overrides, pinned, anchor and running) and `replaced`
(`session.ts:84`, `drawKey`), so a reply that finishes under a replaced key does
not reuse a row drawn under the old one. Never hash override ids: they embed
model-authored `tool_use` ids.

**The Map is bounded**: cleared when the session changes (`renderRows` is given
the session id, and `render.ts` keeps one Map per session, dropping the previous
one), so it cannot grow across every session viewed in a tab (Security round 3).
`turn.id` is only a bucket, so a colliding bucket yields a reference mismatch
and recomputes — it is never a correctness boundary. `turn.id` derives from the
server-generated row key, never from a model-authored `tool_use` id.

### 8.2 Changed

`messages.ts` (one union member; `purpose`/`what`; `dayChange`) ·
`newBelow.ts` (skip `entry === null`) · `Disclosure.tsx` (two-way) ·
`MessageRow.tsx` (spans gated, never the line; thinking controlled) ·
`StepsRow.tsx` (level defaults + per-step pins) · `PreambleRow.tsx`
(controlled, `minLevel 3`, `targeted` wins) · `StepResult.tsx` (lazy open) ·
`StepResult`'s observer + `test-setup.ts` (stub) · `Transcript.tsx` (bundle,
`beforeFold`, re-anchor, exhaustive dispatch, default level **1**) ·
`ForkDraftPage.tsx` (exhaustive dispatch) · `SessionPage.tsx` (owns `detail` +
tagged overrides) · `PageHead.tsx` (threads the control) ·
`TurnWorkRow.tsx` (new) · `src/styles/app.css` (one rule) ·
`src/test/browser/transcriptFixture.tsx` (level channel, `makeTurns`,
stand-in reader, `finish()`) · `window.ts` (only if test 11 requires a guard;
stated in WU4).

**The fixture's default lives in its signature** —
`mountTranscript(rows, height, older, place, seen, slim, level = MOST)` — so the
34 existing mounts stay genuinely untouched (§9) rather than all being edited.

**Not changed**: `src/styles/seal.css`, `?ui=old`, any Haskell, the wire.

### 8.3 Unit tests (core)

1. `readLevel` totality (property).
2. `resolveOpen`/`turnOpen`/`turnFloor`: an override wins both ways; a turn
   override lifts and lowers all its rows; **`running` survives a level change**.
3. **Monotonicity** over `renderRows` output, every row kind:
   `visibleAt(n) ⇒ visibleAt(n+1)`, and no row removed as the level rises.
4. `groupTurns` conservation (property); boundaries: opening turn; `final: null`
   on a tool-call ending; `final: null` **on a failed turn**; a stopped reply is
   `final`; a note is not; a decision stays inside its turn;
   **`hasWork` true for a question-only turn, a failed turn, a stopped turn**.
5. `renderRows`: conservation per position; the turn's row sequence at 1/2/3
   **in order `you` → work line → rest → `final`**; **row identity** — a grow on
   the last turn leaves earlier turns' rows `===`; the reveal forces a turn and
   a step open at position 1.
6. `turnWorkParts`: with steps; without steps; a failed turn; a question; **a
   turn with `at: ''` omits the duration, never `NaN`**; a single-row turn omits
   it; a thinking-only turn has no count clause; **a question-only turn's whole
   string is pinned** (PM round 3 — so a later clause reorder is caught), and
   that string carries no count clause (§3.4); the turn's sender is the turn's
   **first** agent sender, fixed here so WU3 does not guess (PM round 3).
7. **Never-folded**: decisions, failures, notes, stopped notes,
   `purpose:'repo'`, `what:'skill'` identical at 1, 2 and 3 — asserted on
   `renderRows` output; every never-folded row carries its marker; **a skill
   preamble is emitted but closed at 1–2 and open at 3**.
8. `labels.ts`: **assert on the composed work-line string** with a sentinel
   secret in a `SECRET_MANAGE` step's input, so "nothing from its input" is a
   positive check rather than an absence (Security round 3); a 10 KB tool name
   is bounded by `oneLine`; `callLabel`'s new `HIDDEN` guard holds.
9. `createDetail`: clamp; `kept:false`; cross-tab `onChange`; `choose` at the
   current level is a no-op; a fresh `createDetail` reads the level back;
   **a stale-tagged map reveals nothing**; **an override made at position 1 is
   not live after `1→3→1`** (Security round 3: retire-by-tag is one-way, so the
   wholesale replacement must be asserted, not assumed).
10. `newBelow`: synthesized rows skipped by `countNew`/`firstNew`/`markSeen`.
11. `place`/`fix` with a vanished first/last key (the snap defect), and the
    re-anchor's both-endpoint rule.
12. `renderRows` memo: an unchanged turn's rows are `===` across a tick; a
    `version` bump invalidates; a `replaced` change invalidates.

### 8.4 Component tests (jsdom)

13. `DetailControl`: three buttons; `aria-pressed`; Enter/Space; `role="group"`
    named; **short name + per-position description**; `title` present.
14. `MessageRow` at 1/2/3: thinking closed/closed/open; model+token spans only
    at 3; **timestamp absent on a non-first row at 1–2, present at 3**;
    `RowTools` present at every position; **clicking the Thinking button at
    position 1 opens that block and leaves the level unchanged** (CTO round 3 —
    Done-when 6 names a thinking block's own toggle, and rev 3 had no test that
    could fail for it).

15. `StepsRow` at 1/2/3 and with an individual override.
16. A turn at 1: `you` → work line → `final`; opening the work line reveals the
    rows **without changing the level**; closing it at 3 returns the turn to its
    conversation shape **and the content is asserted gone while closed**.
17. A deep link to a step inside folded content opens exactly that step, **and
    the level is unchanged**; a later level change to 1 leaves nothing forced
    open.

### 8.5 Browser tests (real layout) and width

18. A level change keeps the row under the reader within 1px (`driftOf`), 3→1
    and 1→3, tracking a row that survives both.
19. A follower stays at the end across a level change.
20. Focus and selected text survive a level change that folds their row, **and**
    a focused step input survives at position 1.
21. Content height ≈ measured rows + stand-ins within ±5 % at each position, and
    after scrolling away and back. (The existing scrollbar test stays unmodified.)
22. A long streaming reply stays within its bound on **chromium and webkit**, the
    previous message stays in view, and scrolling up inside it is not yanked
    back.
23. A finished reply in a running turn settles at position 1 without moving the
    reader.
24. Jump to latest and new-since work at position 1.
25. **The two end labels are visible and untruncated at a wide and a narrow
    viewport** — the width claim cannot be asserted in jsdom, which has no
    layout. (This is the test that can fail for operator decision 2.)
26. A non-intersecting shortened result does not fetch; an intersecting one does.

**Property tests are hand-rolled** — a seeded PRNG in the style of
`transcriptFixture.tsx`, fixed case count (200), explicit caps (strings ≤ 32
chars, ≤ 40 rows, text ≤ 200 chars), generators enumerated by row kind. **No
dependency is added** (versions are pinned exactly; no property library in the
tree). The core group's `testTimeout` is **1000 ms** (verified), so the caps are
not optional.

### 8.6 Work units

Rev 1's §7 was one entangled change. Rev 2's split could not pass `make check`
alone, because widening `TranscriptRow` breaks `ForkDraftPage.tsx:33` (`TS2339`)
immediately.

| WU | Scope | Observable result |
|---|---|---|
| **WU1** | `detail.ts` | positions, totality, persistence, read-back |
| **WU2** | `overrides.ts` | resolving open/closed; turn scope; tagged map; `running` |
| **WU3** | `turns.ts`, `labels.ts` | grouping, `hasWork`, work parts, humanised bounded labels |
| **WU4** | `render.ts` + `messages.ts` union member **and both exhaustive dispatch branches** (`Transcript.tsx`, `ForkDraftPage.tsx`) + `newBelow.ts` + `window.ts` if test 11 needs a guard | position shapes, conservation, monotonicity, identity, reveal, new-since |
| **WU5** | `DetailControl.tsx` | the control, standalone |
| **WU6** | two-way `Disclosure` + controlled `MessageRow`/`StepsRow`/`PreambleRow` + `StepResult` lazy open + `test-setup.ts` stub | disclosures obey an outside decision |
| **WU7** | `Transcript.tsx` (bundle, `beforeFold`, re-anchor, default **1**), `SessionPage.tsx`, `PageHead.tsx`, `TurnWorkRow.tsx`, `transcriptFixture.tsx` (level channel, `makeTurns`, stand-ins, `finish()`), `app.css` rule + browser tests 18–26 | the feature end to end |
| **WU8** | e2e helper + affected specs, visual approval, the human run | suites and verification |

Order: WU1, WU2, WU3, WU5, WU6 in parallel; WU4 after WU2/WU3 (it owns the
union widening **and** the two branches that break with it, so it alone passes
`make check`); WU7 after WU4/WU6; WU8 last.

**Corrected in rev 4:** **WU1 before WU5** — `DetailControl` needs `Detail`,
`MOST` and `HINTS`, so they are not independent (CTO round 3). WU2, WU3 and
WU6 remain parallel.

**Ownership settled:** `messages.ts`'s `purpose`/`what`/`dayChange` belong to
**WU4** (they are that file's edits), so WU7 never touches the union file. The
thinking override id belongs to `render.ts` (WU4), not `MessageRow`.

## 9. Existing suites

`Transcript.browser.test.tsx`, `messages.test.ts`, `MessageRow.test.tsx`,
`StepsRow`/`RowTools`/`DecisionRow` specs stay green **unmodified** — but
**`Transcript`'s production default is position 1**, and the *fixture* passes
`level={MOST}` explicitly where a legacy test needs it. Rev 2 defaulted the
component to `MOST` so the old suite stayed green; that would have made
Done-when 11 guard a configuration no user gets, and flipping the default later
would silently break ~30 tests. A test-only default must not diverge from the
shipped behaviour.

**The Playwright e2e and screenshot suites cannot stay unmodified** at position
1 — verified: `e2e/21-transcript.spec.ts:42-59` asserts the Thinking button, the
System prompt group, a `2 steps` row and a `Show input` click;
`e2e/13-large-results.spec.ts:38-44` and `e2e/13-fork.spec.ts:72-79` do the
same kind of thing. Per operator decision:

- a `chooseDetail(page, n)` helper sets the position;
- affected specs **set position 3 and keep their assertions**;
- a toggle click that position 3 already opens is re-expressed as "open at 3,
  then close and reopen" — **and the closed state must be asserted** (the item is
  gone, or the label flips back), so the reopen still proves the control works.
  Without that assertion the test passes with a dead control, which is a
  weakened test;
- the turn header's role (`article` or not) is decided in WU7 and stated, because
  `21-transcript.spec.ts` counts `getByRole('article')`;
- a **new** spec asserts position 1 on a multi-step turn (making Done-when 3
  machine-checked, not human-only);
- the visual references change: `npm run test:visual` then
  `npm run visual:approve`, with the changed scenes listed in the PR — **and
  the narrow-width control scene is an explicit approval item** (test 25).
- **the e2e spec asserts a chosen position survives `page.reload()`**
  (`chooseDetail(3)` → reload → button 3 still `aria-pressed`): test 9 proves
  the store round-trips, but nothing else proves the click reaches
  `sharedStore` (CTO round 3).

## 10. Verification

`make check` · `npm run test:browser` (chromium + webkit) · `npm run
test:visual` + `npm run visual:approve` · a human opens a real session with a
multi-step turn and checks positions 1, 2 and 3 against the requirements' sample
(Done-when 13), recorded in the PR's *How this was verified* — `AGENTS.md`
requires a human to have run it.

## 11. Risks

| # | Risk | Mitigation |
|---|---|---|
| R1 | Stale heights/guess make the scrollbar lie | Clear **both** in `beforeFold`; re-derive before the next paint; test 21 |
| R2 | A folding row unmounts a focused element | Pinned rows always **emitted**; per-step pins; sampled pre-commit; test 20 |
| R3 | Row-identity churn redraws everything per tick | Memoise per `turn.id` in `render.ts` on `version` + `replaced`; test 12 |
| R4 | Legacy rows without `convLen` group wrong | Grouping uses order and `from: 'you'` only |
| R5 | The work line is uninformative or lies | `hasWork` (incl. questions/failures/stops); duration omitted when unparseable; tests 4, 6 |
| R6 | A fold during a stream fights the keeper | One ceremony, one order, keyed on the change (§5.1, §5.5); tests 18, 23 |
| R7 | Overrides leak between sessions or across a level change | Tagged map, inert when stale; `SessionPage` keyed by route; test 9 |
| R8 | Position 3 issues a fetch burst | Feature-detected lazy open, module-level cap (§4.2); test 26 |
| R9 | A hostile tool name breaks the one-line row | `labels.ts` bounds both paths with `oneLine`; test 8 |
| R10 | `labels.ts` bypasses `HIDDEN` | It consumes `Step` only, never `Call`; test 8 pins the `SECRET_MANAGE` case |
| R11 | The ceremony is missed on a path | Keyed on the change, not the control (§5.5); tests 18–24 exercise cross-tab, toggle and settle |

## 12. Out of scope

Live reasoning text (needs a gateway change); search; persisting individual
expansions; a remembered level **per session**; CLI/TUI and chat parity;
typography/spacing/colour beyond the one `app.css` rule for the work line;
`src/styles/seal.css`; collapsing the dock, message box or page head; repairing
old sessions on disk.

**Pre-existing, noted not fixed:** folded content is invisible to browser
find-in-page (`Disclosure` unmounts closed children). Unchanged by this feature;
mitigated for conversation text at position 1 by keeping final replies in full.
