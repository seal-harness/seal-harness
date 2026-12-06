# Transcript level of detail — Design (rev 2)

**Requirements**: `docs/superpowers/requirements/2026-12-06-transcript-level-of-detail-requirements.md`
(approved 2026-12-06, frozen — all five defaults taken).
**Scope**: the web session transcript viewer, `frontend/src/{core,ui}/…`, served at
`?ui=new`. No backend change, no wire change.
**Status**: rev 2 — Design Review Gate round 1 returned 4 × NEEDS_REVISION and
1 × APPROVED (Security). All 22 in-scope findings are addressed below.

## 0. What changed in rev 2

Round 1 found the *shape* sound (Security: "the promised benefit is genuinely
delivered by the mechanism"; PM: "fails on execution details, not on premise")
and the *mechanisms* under-specified. Every change is a mechanism fix; no
requirement was reopened.

| Round-1 finding | Rev 2 change |
|---|---|
| Work line `minLevel 1` but omitted at 2–3 (monotonicity contradiction) | §2.4 — the work line is the turn's **header at every level**; only its *expanded* state follows the level |
| Resolver can't express turn scope / forced open / anchor | §2.3 — options object + `turnFloor` + `anchor` + `forcedOpen` |
| `prepare()` never called on a level change; `fix()` snaps the window to the session tail | §5 — `beforeLevel()` pre-commit ceremony in `Transcript` |
| Pinned rows must be **emitted**, not force-opened; per-step pinning | §5.3 — pinned rows always emitted at minimum shape; per-step pins |
| Level 2 must show steps **open**, one line per step | §3.2 — fixed to the frozen wording |
| Position 3 loses per-row timestamps | §3.3 — Time rule gated to 1–2 |
| Never-folded set misclassified by row `kind` (repo, skill) | §2.5 — explicit discriminators added; predicates removed |
| Streaming window `overflow:hidden` contradicts "scrolls within themselves" | §4 — `max-height` + `overflow:auto`, pin-when-at-bottom |
| `anchorTarget` searches rendered rows → dead links | §6 — resolved against turns, then revealed as overrides |
| Work line had no affordance spec while CSS is frozen | §3.4 — composition from existing classes only |
| `final` promotion misattributes an aborted reply | §3.2 — `final: null` when the turn failed |
| Hover hint dropped; long accessible name | §7 — `title`, short name, `aria-describedby` |
| Dispatch fallthrough crashes on a new kind; day heading undeclared | §3.6 — one new kind, exhaustive dispatch; day break is a **field** |
| `renderRows` untested; memo key can't work | §8.1, §8.3 — per-`turn.id` memo, element-wise; named RED tests |
| e2e + visual suites cannot stay unmodified | §9 — adaptation work unit (WU8) |
| Property tests need hand-rolled generators (no dependency, 1 s timeout) | §8.5 — seeded, capped, no new dependency |
| `place()` snaps to the session tail on a vanished key | §5.2 — re-anchor before the commit |
| Level-3 auto-opens shortened results → fetch burst on mount | §4.2 — lazy open on visibility, bounded concurrency |
| `durationText(NaN)`; `callLabel` unclipped | §3.4 — guards; clip |
| Cross-tab change and re-click don't clear overrides | §2.6 — clear on *value* change; `choose` no-op at the same level |
| `Disclosure` one-way latch: 3→1 would never close | §7.1 — two-way controlled form |
| Removing `.msg-meta` whole kills `RowTools` (fork unreachable) | §3.3 — gate the spans, never the line |
| `newBelow` counts synthesized rows as messages | §3.5 — rule + test |

### Constraint corrections (premises fixed, design unchanged)

1. **`MessageRow` has no `convLen`.** The field is `forkAt`
   (`core/transcript/messages.ts:66`, set from `e.convLen` at `:171`).
   `convLen` lives on `WireEntry` and on `Call`/`Result`. Rev 1 §1 misnamed it.
   The frozen requirements' *Notes* repeat the error. **Recorded as an erratum;
   the frozen document is not edited** — it changes no behaviour, because R4
   already forbids using either name for grouping.
2. **"Nothing is fetched" was already approximate.** `StepsRow`'s "Show result"
   fetches shortened tool-result slices today (`StepResult.tsx:20-24` →
   `fullResult.ts`). Position 3 changes *when* those fetches happen, not
   *whether* they can. §4.2 governs the when.

### Operator decisions taken at approval of rev 2 (all five defaults)

1. **A turn that ran no tools shows no work line** — just your message and the
   reply. A turn that only asked a question still shows its line.
2. **The end labels keep their words at every width;** nothing collapses to a
   chevron and the direction is never conveyed by shape alone.
3. **e2e**: affected specs set position 3 and keep their assertions; only
   toggle clicks that position 3 already opens are re-expressed as
   "open at 3, and closing then reopening works".
4. **The detail control is usable in an archived session** — it is a view
   setting, not a mutation.
5. **"What ran" is humanised** — `read 2 files, ran make check`.

## 1. Problem shape

The transcript's unit is the **model call**, not the conversation:
`messageRows` (`core/transcript/messages.ts`) emits one row per entry, so one
person's message yields N assistant rows and M steps rows, and `MessageRow`
prints sender/time/model/tokens on every one. Nothing groups them, so there is
nothing for a "show less" control to act on.

Two facts drive the design:

1. **Turn boundaries are already derivable from row order and `from: 'you'`**
   (`messages.ts:180-181`). `forkAt` is the branch anchor and is *not* used for
   grouping (see the erratum).
2. **No existing disclosure can be told what to do from outside.**
   `Disclosure` keeps `open` in `useState` and only ever opens
   (`Disclosure.tsx:8-11`); `StepsRow` keeps three `Set`s; thinking blocks each
   keep their own. Making the level authoritative is a state-ownership change,
   which is the bulk of the work.

## 2. The level as data

### 2.1 Positions

```ts
// core/transcript/detail.ts (new, pure)
export const LEVELS = 3
export const MOST = LEVELS
/** 1-based hints, index i is position i+1. A fourth position cannot be added without one. */
export const HINTS: readonly string[]
/** Total: null/""/"0"/"9"/"abc"/"2.5" all yield a valid position. */
export function readLevel(stored: string | null): number
```

`readLevel` is total — `1 ≤ readLevel(x) ≤ MOST` for every string (property
test). Unreadable → `1`; out of range → clamped.

### 2.2 The persisted preference — `core/transcript/detail.ts`

Modelled on `core/appearance/theme.ts` (the pattern the repo already uses for a
persisted view preference): `LEVEL_KEY`, `createDetail(storage)`,
`detailFor(storage)` memoised per storage, `storage.onChange` for cross-tab.

```ts
export type DetailChoice = { level: number; kept: boolean }
export type Detail = Store<DetailChoice> & { choose(level: number): void }
```

- `choose` **clamps**, is a **no-op when the level is unchanged** (so clicking
  the current position does not clear overrides), and sets `kept: false` when
  the store throws — `theme.ts:60-65`'s behaviour.
- `createDetail` **reads and does not write** until someone chooses, so a person
  who never touches the control has nothing stored (as `createAppearance` does).
- `sharedStore`, not `tabStore`: one level for the reader, across sessions, tabs
  and restarts.

### 2.3 Resolving what is open — `core/transcript/overrides.ts`

Rev 1's flat `resolveOpen(minLevel, level, overrides, id)` could not express
three behaviours the design itself requires. Replaced with one options object:

```ts
export type Overrides = ReadonlyMap<string, boolean>
/** Bumped on every mutation, so a memo can key on a number rather than a Map. */
export type OverrideVersion = number

export type ResolveInput = {
  minLevel: number
  level: number
  overrides: Overrides
  /** The turn's effective level (2 when the turn is open, else 1). */
  turnFloor: number
  /** This row/item contains the anchor a link led to. */
  forcedOpen: boolean
  /** This row/item holds focus or a selection. */
  pinned: boolean
  id: string
}
export function resolveOpen(i: ResolveInput): boolean
```

`resolveOpen` = `overrides.get(id) ?? (forcedOpen || pinned || i.turnFloor >= i.minLevel)`.

**Turn scope** — the piece rev 1 lacked:

```ts
export function turnOpen(level: number, overrides: Overrides, turnId: string): boolean {
  return overrides.get(`turn:${turnId}`) ?? level >= 2
}
/** A turn that is open behaves as at least position 2; a closed one as position 1. */
export function turnFloor(level: number, overrides: Overrides, turnId: string): number {
  return turnOpen(level, overrides, turnId) ? Math.max(level, 2) : 1
}
```

An override on `turn:${id}` therefore lifts or lowers **every** row of that turn
at once — which is what "opening the work line switches that turn to its
level-2 shape" means. A per-item override wins over both.

**Monotonicity holds for any fixed override set**, because `turnFloor` is
non-decreasing in `level` for a fixed override, and `turnFloor >= minLevel` is
then monotone. The property test asserts it over override-free states, which is
the only state a level change can be observed from (the level change clears
them — §2.6).

### 2.4 The work line: the turn's header, at every level

Rev 1 was self-contradictory here: `minLevel 1` in the table, absent at 2–3 in
the render table. Resolved in favour of **present at every level**, which is
both monotone and more useful:

- **A turn has a work line iff it has foldable content** — any steps row, any
  second-or-later agent reply, or any thinking. Operator decision 1: a turn with
  none shows no line, so a plain chat session has no interstitials. This
  predicate does not depend on the level, so visibility stays monotone.
- **Collapsed** (turn closed): the header only, plus the turn's `minLevel 1`
  rows — the person's message and the final reply.
- **Expanded** (turn open): the header, then the turn's rows at their own
  `minLevel`.
- At positions 2–3 every turn is open by default, so the header reads as the
  turn's **summary bar** above its content, and clicking it **closes** that turn
  to its conversation shape (Done-when 6's "closed on its own"). That is a
  useful gesture — "just the conversation, this turn" — and it is why the header
  is a control at every level rather than a level-1-only stub.

### 2.5 The rows the level never touches

Rev 1 claimed these were "distinct row kinds". **They are not** (verified):
repo setup is a bare `MessageRow` with `from: 'seal'` and no marker
(`messages.ts:190`), and a loaded skill is a `PreambleRow` (`messages.ts:167`) —
the same kind as System prompt and Tools, which *do* fold at position 3. A
resolver keyed on `kind` would silently drop the repo row and the skill row at
the new default position.

**Fix: explicit discriminators, so no implicit predicate can rot.**

- `MessageRow` gains `purpose?: 'repo'`.
- `PreambleRow` gains `what: 'system' | 'tools' | 'skill'`.

`messages.ts` sets them where those rows are built (`:147-152`, `:167`, `:190`).
A test asserts every never-folded row carries its marker, so a future row
landing in the same shape fails loudly instead of vanishing.

| Row | Never folded because |
|---|---|
| `DecisionRow` (question answered, approval decided) | an event the person is a party to |
| `MessageRow` with `note` | Seal's note (model change, stop) |
| `MessageRow` with `failed` | a turn failure, with cause and reference |
| `MessageRow` with `stopped` | a stopped reply, and its note |
| `MessageRow` with `purpose: 'repo'` | repository setup |
| `PreambleRow` with `what: 'skill'` | a loaded skill |
| `PreambleRow` with `what: 'system' \| 'tools'` | **not** in the set — folds at 3 |

None of the never-folded rows consults `resolveOpen`. A property test asserts
their rendered text is identical at 1, 2 and 3.

### 2.6 Overrides: where they live and when they clear

Overrides live in `SessionPage` beside the level, so the level change and the
clear are **one** `setState`. (Rev 1's stated reason — "`Transcript` unmounts
when the person switches session" — was wrong: `app/main.tsx:70` keys
`SessionPage` too. The real reason is the atomic update.)

- **Cleared whenever the level *value* changes, whoever changed it** — including
  a change arriving from another tab through `storage.onChange`. Rev 1 only
  cleared on the person's own click, so a cross-tab raise to 3 would leave a
  stale `false` override in place and position 3 would not show everything.
- `choose()` at the current position changes nothing, so it clears nothing.

## 3. Turns — `core/transcript/turns.ts` (new, pure)

### 3.1 `groupTurns`

```ts
export type Turn = {
  id: string                        // the first row's key
  rows: readonly TranscriptRow[]    // in order, never empty
  you: MessageRow | null
  final: MessageRow | null
  hasWork: boolean                  // any steps row, ≥2 agent replies, or thinking
}
export function groupTurns(rows: readonly TranscriptRow[]): Turn[]
```

- A turn **starts** at a `from: 'you'` message row. Rows before the first `you`
  row form an **opening turn** (`you: null`) — shown, never dropped.
- `final` is the turn's last `from: 'agent'` message row that is not a note…
- **…but `final` is `null` when the turn contains a `failed` row.** Rev 1
  promoted the last agent row regardless, which would show an intermediate
  blurb formatted as the turn's answer, immediately before the failure card —
  the one thing a folded view must not do. A **stopped** reply *is* `final`: it
  is genuinely the last thing said, and its own note explains.
- A turn ended on a tool call or a question has `final: null` and still shows
  its header.
- `decision` rows stay inside their turn and stay visible at every level.

`groupTurns` is pure and **conserves rows**: `groupTurns(rows).flatMap(t => t.rows)`
is `rows` in order (property test). No row can be lost by grouping.

### 3.2 What a turn renders at each position

| Position | A turn contributes |
|---|---|
| 1 | header (if `hasWork`), `you`, `final` |
| 2 | header (open), `you`, every agent reply, the steps rows **open with one line per step**, `final` |
| 3 | as 2, plus thinking open, each step's input and full result open, preambles (system/tools) open |

Rev 1 had position 2 rendering steps rows *closed*, which for a six-step turn is
one line — making position 2 identical to position 1 for tool-heavy turns. The
frozen wording is "its tool steps as one line each", so position 2 opens the
steps row; only inputs and results (`minLevel 3`) stay closed.

### 3.3 Metadata

- **Timestamp**: at positions 1–2 one row per turn wears the time, and a day
  break marks a change of day. **At position 3 every row keeps its `<time>`
  exactly as `MessageRow` renders it today** — position 3 must be at least what
  the viewer shows now. (Rev 1's rule had no gate, which would have lost it.)
- **Model and tokens**: gated to position 3 — **the spans only**. The
  `.msg-meta` line also holds `RowTools` (copy link, recorded JSON, fork);
  removing the line whole would make forking unreachable at positions 1–2
  (constraint 6). Verified: `RowTools.tsx` renders inside `.msg-meta` at
  `MessageRow.tsx:139`.
- **Day break is a field, not a row**: `MessageRow.dayChange?: string`, rendered
  inside that row's `Fragment`. A sixth union member would widen a dispatch that
  two files switch on, for one line of decoration that must not be a keyboard
  stop.

### 3.4 The work line's content and affordance

Content, in the requirements' own sample's phrasing (operator decision 5):

> `seal-coder worked 44 s · 6 steps · read 2 files, ran make check`

- **duration** — first to last row's `at`, via `durationText`. **Omitted when
  either endpoint does not parse, and for a single-row turn.** Rev 1 would have
  printed `NaN h NaN min` for any turn containing a Seal notice (`at: ''`),
  because `durationText` has no NaN guard (`steps.ts:77-85`) while `stepsRow`
  filters `!Number.isNaN(t)`.
- **count** — `stepsText` over the turn's steps.
- **what ran** — humanised from a small map (`read`, `ran`, `wrote`, …), falling
  back to the tool's own name; bounded by `ranText`'s four-label rule. The
  fallback path **must reuse `callLabel`'s clip**: `callLabel` clips only the
  `BIN_EXEC` binary path and returns other names unclipped (`tools.ts:70`), so a
  hostile tool name would be unbounded text in a row whose height the scroll
  model assumes is one line.
- **omitted clauses**, never `0 steps` or `under 1 s` for a turn that did nothing.

Affordance, **composed from existing classes only** (the requirements freeze
`seal.css`): a `<button>` styled as the faint one-line meta the app already has
(`t-meta`-weight text, a `ChevronRight`/`ChevronDown`, `min-height` from the
existing `.step` rhythm), wrapped in `.clip`/`.nowrap`/`.grow` as `StepsRow`'s
summary is. It is indented within the turn's `msg` gap so it reads as
subordinate to the two message bodies, not as a third card type. It carries
`aria-expanded`, `aria-controls` pointing at the turn's content, and a **short**
accessible name (`"Turn summary"`) whose summary text is a description — a long
hint as the accessible *name* is poor for voice control and is announced on
every press.

### 3.5 Synthesized rows and "new since you last looked"

`newBelow.ts:10` types a row as `{ key, streaming }`, so any non-streaming row
counts as a new message. Rule: **synthesized rows carry `entry: null` and are
skipped by `countNew`/`firstNew`/`markSeen`.** Covered by a test, not by
accident.

### 3.6 Dispatch

`Transcript.tsx:534-543` and `ForkDraftPage.tsx:136-138` both end in an
`else → <StepsRow>`, so an unhandled kind renders a steps row against a row with
no `steps` — a runtime crash. The union widens by **one** kind (`turnwork`);
both dispatches gain an explicit branch, and both are exhaustive switches. The
full consumer list the widening must satisfy:

`messages.ts:93` (union) · `Transcript.tsx:534-543` · `ForkDraftPage.tsx:31-43`
and `:136-139` · `notices.ts:29-34` (reads `entry`) · `session.ts:83-85`,
`:149-157`, `:291` (reads `entry`, `streaming`) · `audit.ts:69-79` (key-only) ·
`keys.ts:31-35` (keys only) · `sendAgain.ts:17-20` (skips non-messages) ·
`newBelow.ts` · `transcriptFixture.tsx:146` · tests.

Both new shapes carry `key`, `entry`, `at`, `streaming: false`, because
`session.ts:104` reads `streaming` on every row.

## 4. The in-progress reply

### 4.1 Bounded window

The streaming row renders in a window of a few lines that **scrolls within
itself** — `max-height` (not a computed height, so a taller Markdown block is not
silently clipped) with `overflow-y: auto`, pinned to its own bottom only while
the reader is already at the bottom. `overflow: hidden` plus a translate, which
rev 1 offered as an alternative, contradicts the requirement's own "scrolling
within themselves" and makes earlier lines of a long reply unreachable.

- The bound holds at **every position including 3** (frozen text): it is about
  growth in *time*, not depth. The window is not a function of `level`.
- A reader who scrolls up inside the window is not yanked back on the next
  token (constraint 2/3). Text selection inside it survives, because the window
  is never re-rendered wholesale — only its text grows.
- Pinning uses a layout effect reading `scrollTop`/`scrollHeight`; no timer, so
  the "no polling" lint rule is untouched.

### 4.2 Lazy shortened results at position 3

Auto-opening every step's result at position 3 means **mounting a row issues
fetches** with no click: `LoadingPart` calls `full.open()` on mount and loops
256 KiB slices (`StepResult.tsx:20-24` → `fullResult.ts`). With `INITIAL = 40`
rows and a many-step turn that is a burst, repeated whenever the virtual window
re-mounts those rows.

- **Open a shortened result only when it is visible** (IntersectionObserver),
  and cap concurrent part loads.
- The requirement — position 3 "shows each step's full result" — is still met;
  only the *eagerness* changes. No requirements edit.
- A deep link that targets a step inside a shortened result still opens and
  loads it on arrival, as today (`StepsRow`'s `target`).

### 4.3 Settling

When the turn ends, the "a finished reply stays open while the turn runs"
override is dropped, so the turn takes the position's shape. At position 1 that
removes rows and is a large height change — it goes through §5's ceremony, and
it is the case a reader is most likely to hit (reading a long reply when the
turn ends).

## 5. The reader's place

The three hard constraints (nothing moves; focus and selection never dropped;
the scrollbar stands for the session) are met by the machinery that already
exists, used **in the right order**. Rev 1's claim that the existing layout
effect "already covers" a level change was false: that effect runs *after*
commit, and `prepare()` — which records the pre-change `scrollTop` that
`settle()` needs when the browser clamps the position
(`controller.ts:81-85`) — is wired only to the transcript store subscription
(`Transcript.tsx:200`) and `showRange` (`:189-193`).

### 5.1 `beforeLevel()` — the pre-commit ceremony

`Transcript` installs a callback that `SessionPage`'s control calls
**synchronously**, before React commits:

1. `remember()` — measure the heights that are about to change.
2. `keeper.current?.prepare()` — record the pre-change `scrollTop` and the anchor.
3. Compute the new row list **purely** (`groupTurns` + `renderRows`) so the
   surviving key set is known.
4. **Re-anchor the range against the new keys**: the row at the top of the view
   if it survives, else the nearest surviving row; `endRange` when following.
   See §5.2 for why this must precede the commit.
5. Clear `heights` **and** `guess`.
6. Apply the level (the `setState` that also clears overrides — §2.6).

Then the existing layout effect settles with a valid `prepared`, and one
`redraw` after it re-measures so the stand-in space for off-page rows is
computed from the new level's heights.

**Required call order** (nothing may be reordered): `choose(n)` →
`beforeLevel(n)` [`remember` → `prepare` → re-anchor → clear] → `setLevel` →
commit → layout effect [`remember`, `goToGoal`, `goToPlace`, `apply`] → redraw.
Never `flushSync` before `prepare`.

### 5.2 Why the range must be re-anchored *before* the commit

`Transcript.tsx:259` runs `range.current = fix(keys, range.current)` **every
render**, and `place()` maps a vanished key to `-1` and then falls back to
`start = total - INITIAL` (`window.ts:33-38`). So a level change that removes
the range's first or last key does not merely drift the reader — it **replaces
the window with the session tail**. Re-deriving from the top-of-view anchor
inside `beforeLevel` (step 4), against the *new* key set, makes the subsequent
`fix()` a no-op.

### 5.3 Focus, selection and pinned rows

`pinnedKeys` maps focus and both ends of a selection to the nearest
`[data-scroll-key]` row (`scrollDom.ts:120-133`). Two rev-1 errors:

- **A row the level does not emit has no element to force open.** Rev 1 said
  "folding is by class and not by unmounting, so the element survives". At
  position 1 an intermediate reply is not emitted at all. Correct rule: **pinned
  rows are always emitted, at their minimum visible shape.** `renderRows` takes
  the pinned set and never withholds a row that is in it.
- **Pinning is per item, not per row.** A focused `<pre tabIndex={0}>` lives
  inside a step's *input* (`StepsRow.tsx:94`), gated on `inputs.has(s.key)`; the
  result is gated on `shown.has(s.key)`. Forcing the containing row open does not
  set those, so the focused element unmounts anyway. `pinnedKeys` therefore also
  reports the focused element's step id, and the resolver forces that step's
  input/result open.
- `pinnedKeys` is a **DOM read**, so it is sampled **before** the commit (in
  `beforeLevel`), not after the fold.

### 5.4 Heights and the stand-in space

`heightOf = heights.get(key) ?? guess ?? GUESS` (`Transcript.tsx:187`,
`GUESS = 120`). Clearing only `heights` leaves `guess` as the *old* level's
average, so off-page rows get stand-in space 3–6× too tall and the scrollbar
lies — the defect rev 1 named as most likely and then mis-mitigated. Both are
cleared in `beforeLevel`, and `guess` is re-derived by the redraw that follows,
from `remember()`'s measurements of the new level's rows. A browser test asserts
content height ≈ measured rows + stand-in within tolerance at each position.

## 6. Following a link

`anchorTarget` searches the **rendered** row list (`audit.ts:69-79`), so at
position 1 it finds nothing, `target` is null, and `goToGoal` falls through
without acting — the link silently goes nowhere. Permalinks to intermediate rows
and to steps exist today (`MessageRow`'s `anchor={row.key}`; `Step.anchor` is
`tc-${call.id}`).

Correct flow:

1. Resolve the anchor against the **pre-fold** row list (`groupTurns` →
   turns[].rows), not the rendered one.
2. Derive the **minimal reveal chain** as overrides: the turn containing it
   (`turn:${id}` = true), plus the step's input/result if the anchor names a
   step.
3. `renderRows` is then run with those overrides and with `anchor`, so the
   target row is emitted and `forcedOpen`.
4. The reveal is an **override**, not a level change: the level does not move
   (Done-when 9).

## 7. The control — `ui/session/DetailControl.tsx` (new)

```
  Less detail   [1] [2] [3]   More detail
```

- Numbered buttons in `PageHead`'s control row (beside Files / Copy ID /
  Archive), each `aria-pressed={level === n}` — the `aria-pressed` chip
  precedent (`FileView.tsx:92-93`), not a slider, so every position is exactly
  reachable by keyboard and touch.
- **The end labels keep their words at every width** (operator decision 2): the
  direction is never carried by shape or colour alone (constraint 7).
- **Name and description separated**: the accessible **name** is short (`"1 of
  3"`), the hint is a **description** — `aria-describedby` to a shared hint
  element, plus a `title` for the mouse. Rev 1 put the long hint in
  `aria-label` and dropped the hover half of the frozen decision entirely.
- Hints come from `HINTS`, exported beside `LEVELS`, so a fourth position cannot
  be added without one.
- Usable in an archived session (operator decision 4) — it is a view setting.
- It is a thin view: `useStore(detail)` in, `detail.choose(n)` out. All
  arithmetic is in `core/transcript/detail.ts`.

### 7.1 `Disclosure` — two-way

`Disclosure.tsx:8-11` only ever opens: `if (opened) setOpen(true)`. Making
`open` level-derived with that component means **3→1 would never close
anything**, so position 1 would not be what position 1 says.

```ts
{ open?: boolean; onToggle?: (next: boolean) => void }
```

- `onToggle` given → **fully controlled**: no `useState`, render from `open`,
  `onToggle(!open)` on click.
- `open` only → the latch form, fixed to react on **both** edges (keeps
  `PreambleRow`'s "a link opens it").
- neither → internal state, as today.

Call sites (verified exhaustive): `PreambleRow.tsx:19`, `MessageRow.tsx:91`.
Both become controlled; `StepsRow` and `DecisionRow` do not use `Disclosure`.
Overrides are resolved **before** passing `open`, so the prop is the single
source of truth.

## 8. Files, tests, work units

### 8.1 New core (pure, unit-tested)

| File | Contents |
|---|---|
| `core/transcript/detail.ts` | `LEVELS`, `MOST`, `HINTS`, `readLevel`, `LEVEL_KEY`, `createDetail`, `detailFor` |
| `core/transcript/overrides.ts` | `Overrides`, `OverrideVersion`, `resolveOpen`, `turnOpen`, `turnFloor` |
| `core/transcript/turns.ts` | `groupTurns`, `hasWork`, `turnWorkParts` (data, not a row), `dayBreaks` |
| `core/transcript/labels.ts` | the humanised "what ran" map (operator decision 5) |
| `core/transcript/render.ts` | `renderRows(turns, {level, overrides, pinned, anchor})` |

`render.ts` was in rev 1's "changed" list with no test, yet it is the subject of
the monotonicity property, the three position shapes, the never-folded rule and
the memoisation. It is **new core, unit-tested**, and `turnWorkParts` returns
data rather than a `TranscriptRow` so `turns.ts` need not depend on
`messages.ts`.

**Memoisation** (rev 1's key could not work): `messageRows` returns a fresh
`rows` array every tick, so `groupTurns` yields fresh `Turn` objects every tick,
and a memo keyed on the `Turn` object would miss for every turn — a full redraw
per delta. Memoise **per `turn.id`** in a `Map`, comparing the turn's rows
**element-wise by reference** (row objects *are* stable —
`messages.ts`'s `piecesOf`/`stepsCache` WeakMaps), plus `level` and the integer
`OverrideVersion`. Never hash the override map: ids embed model-authored tool-use
ids, and a crafted id containing the join delimiter could collide two maps.

### 8.2 Changed

`messages.ts` (one union member; `purpose`/`what` discriminators; `dayChange`)
· `Disclosure.tsx` (two-way) · `MessageRow.tsx` (spans gated, never the line;
thinking controlled) · `StepsRow.tsx` (level defaults + per-step pins) ·
`PreambleRow.tsx` (controlled, `minLevel 3`, `targeted` wins) ·
`StepResult.tsx` (lazy open) · `Transcript.tsx` (props, `beforeLevel`,
`beforeLevel`'s re-anchor, exhaustive dispatch) · `ForkDraftPage.tsx`
(exhaustive dispatch) · `SessionPage.tsx` (owns `detail` + overrides) ·
`PageHead.tsx` (threads the control). **Not changed**: `src/styles/seal.css`,
`?ui=old`, any Haskell.

### 8.3 Unit tests (core, the bulk)

1. `readLevel` totality (property).
2. `resolveOpen` / `turnOpen` / `turnFloor`: override wins both ways; a turn
   override lifts and lowers all its rows.
3. **Monotonicity** over `renderRows` output, every row kind: `visibleAt(n) ⇒
   visibleAt(n+1)`, and no row removed as the level rises.
4. `groupTurns` conservation (property); boundaries: opening turn, `final: null`
   on a tool-call ending, `final: null` **on a failed turn**, a stopped reply is
   `final`, a note is not, a decision stays inside its turn.
5. `renderRows`: conservation per position; the turn's row sequence at 1/2/3;
   **row identity** — a grow on the last turn leaves earlier turns' rows `===`;
   the anchor forces a turn and a step open at position 1.
6. `turnWorkParts`: with steps; without steps (`hasWork` false); a failed turn; a
   question; **a turn with `at: ''` omits the duration, never `NaN`**; a
   single-row turn omits it.
7. **Never-folded**: decisions, failures, notes, stopped notes, `purpose:'repo'`,
   `what:'skill'` identical at 1, 2 and 3, asserted on `renderRows` output; and
   every never-folded row carries its explicit marker.
8. `dayBreaks`: a change of day yields one; same-day does not; it is not a row.
9. `createDetail`: clamp; `kept:false` on a throwing store; cross-tab
   `onChange`; **`choose` at the current level is a no-op**; a fresh
   `createDetail` over the same storage **reads the level back**.
10. `newBelow`: synthesized rows are skipped by `countNew`/`firstNew`/`markSeen`.
11. `place`/`fix` with a vanished first/last key (the snap defect).

### 8.4 Component tests (jsdom)

12. `DetailControl`: three buttons; `aria-pressed`; Enter/Space; group labelled
    less→more at every width; **short name + description**; `title` present.
13. `MessageRow` at 1/2/3: thinking closed/closed/open; model+token spans only at
    3; **timestamp absent on a non-first row at 1–2 and present at 3**;
    `RowTools` present at every position (fork reachable).
14. `StepsRow` at 1/2/3 and with an individual override.
15. A turn at 1: header + `final`; opening the header reveals the rows without
    changing the level; closing it at 3 returns it to the conversation shape.
16. A deep link to a step inside folded content opens exactly that step.

### 8.5 Browser tests (real layout)

17. A level change keeps the row under the reader within 1px (`driftOf`), 3→1 and
    1→3, tracking a row that survives both.
18. A follower stays at the end across a level change.
19. Focus and selected text survive a level change that folds their row, **and** a
    focused step input survives at position 1.
20. Content height ≈ measured rows + stand-in within ±5 % at each position, and
    after scrolling away and back (the existing scrollbar test stays unmodified).
21. A long streaming reply stays within its bound on **chromium and webkit**, the
    previous message stays in view, and scrolling up inside it is not yanked back.
22. A finished reply in a running turn settles at position 1 without moving the
    reader.
23. Jump to latest and new-since work at position 1.

**Property tests are hand-rolled** — a seeded PRNG in the style of
`transcriptFixture.tsx`, fixed case count (200), explicit caps (strings ≤ 32
chars, ≤ 40 rows, text ≤ 200 chars), generators enumerated by row kind. **No
dependency is added** (versions are pinned exactly, and there is no property
library in the tree). The core group's `testTimeout` is 1000 ms, so the caps are
not optional.

### 8.6 Work units

Rev 1's §7 was one entangled change: nothing was observable until eleven files
moved together. Split, each with a RED test and a disjoint file scope:

| WU | Scope | Observable result |
|---|---|---|
| **WU1** | `detail.ts` | positions, totality, persistence, read-back |
| **WU2** | `overrides.ts` | resolving open/closed, turn scope |
| **WU3** | `turns.ts`, `labels.ts` | grouping, work parts, day breaks, humanised labels |
| **WU4** | `render.ts` + the union widening in `messages.ts` (type-only, so `messages.test.ts` stays green) | position shapes, conservation, monotonicity, identity, anchor |
| **WU5** | `DetailControl.tsx` | the control, standalone |
| **WU6** | two-way `Disclosure` + controlled `MessageRow`/`StepsRow`/`PreambleRow`/`StepResult` (new props optional, defaulting to today) | disclosures obey an outside decision |
| **WU7** | `Transcript.tsx`, `ForkDraftPage.tsx`, `SessionPage.tsx`, `PageHead.tsx`, `TurnWorkRow.tsx` + browser tests 17–23 | the feature, end to end |
| **WU8** | e2e helper + affected specs, visual approval, the human run | the suites and the verification |

Order: WU1, WU2, WU3, WU5, WU6 in parallel; WU4 after WU2/WU3; WU7 after
WU4/WU6; WU8 last.

## 9. Existing suites

`Transcript.browser.test.tsx`, `messages.test.ts`, `MessageRow.test.tsx`,
`StepsRow`/`RowTools`/`DecisionRow` specs stay **green unmodified**, because
WU6's new props default to today's behaviour and WU7's `Transcript` props default
to `MOST` with no overrides.

**The Playwright e2e and screenshot suites cannot stay unmodified** at the default
position 1 — verified: `e2e/21-transcript.spec.ts:42-59` asserts the Thinking
button, the System prompt group, a `2 steps` row and a `Show input` click;
`e2e/13-large-results.spec.ts:38-44` and `e2e/13-fork.spec.ts:72-79` do the same
kind of thing. Per operator decision 3:

- a `chooseDetail(page, n)` helper sets the position;
- affected specs **set position 3 and keep their assertions untouched**;
- only a toggle click that position 3 already opens is re-expressed as "open at
  3, and closing then reopening works" — the same user-visible behaviour, not a
  weaker claim;
- a **new** spec asserts position 1 on a multi-step turn (this also makes
  Done-when 3 machine-checked rather than human-only);
- the visual references change, so `npm run test:visual` then
  `npm run visual:approve` is an explicit, reviewable step, with the changed
  scenes listed in the PR.

## 10. Verification

- `make check`; `npm run test:browser` (chromium + webkit); `npm run
  test:visual` + `npm run visual:approve`.
- A human opens a real session with a multi-step turn and checks positions 1, 2
  and 3 against the requirements' sample (Done-when 13), recorded in the PR's
  *How this was verified* — a human must have run it, per `AGENTS.md`.

## 11. Risks

| # | Risk | Mitigation |
|---|---|---|
| R1 | Stale heights/guess make the scrollbar lie | Clear **both** in `beforeLevel`, re-derive in the redraw; browser test 20 |
| R2 | A folding row unmounts a focused element | Pinned rows always **emitted**; per-step pins; sampled pre-commit; browser test 19 |
| R3 | Row-identity churn redraws everything per tick | Memoise per `turn.id`, element-wise, + `OverrideVersion`; test 5 |
| R4 | Legacy rows without `convLen` group wrong | Grouping uses order and `from: 'you'` only |
| R5 | The work line is uninformative or claims work that did not happen | `hasWork` gate; duration omitted when unparseable; tests 6 |
| R6 | A level change during a stream fights the keeper | One ceremony, one order (§5.1); browser tests 17, 22 |
| R7 | Overrides leak between sessions | `SessionPage` is keyed by route (`main.tsx:70`), so a switch starts empty; asserted |
| R8 | Position 3 issues a fetch burst | Lazy open on visibility, bounded concurrency (§4.2) |
| R9 | A hostile tool name breaks the one-line row | Reuse the clip; `callLabel` clipped on both paths |

## 12. Out of scope

Live reasoning text (needs a gateway change); search; persisting individual
expansions; a remembered level **per session**; CLI/TUI and chat parity;
typography/spacing/colour; `src/styles/seal.css`; collapsing the dock, message
box or page head; repairing old sessions on disk.

**Pre-existing, noted not fixed:** folded content is invisible to browser
find-in-page (`Disclosure` unmounts closed children). Unchanged by this feature;
mitigated for conversation text at position 1 by keeping final replies in full.
