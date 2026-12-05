# Transcript View Density — Design

**Requirements**: `docs/superpowers/requirements/2026-12-05-transcript-view-density-requirements.md` (approved & frozen 2026-12-05)
**Branch**: `web/transcript-view-density`
**Scope**: a two-position view control — Readable / Everything — at the top of a session transcript.

**Revision 4** — incorporates Design Review Gate rounds 1 and 2, plus the
operator's two approved amendments (A1: a prose-less ending shows its thinking;
A2: `SHOW_HUMAN` always kept).
Round 1: Security APPROVED, Designer NEEDS_REVISION (6 blockers). Round 2: PM
NEEDS_REVISION (2), CTO NEEDS_REVISION (1), Designer NEEDS_REVISION (1 — its own
B1 only half-closed), Architect NEEDS_REVISION (3). Every blocker was verified
against source before being accepted; full triage in §13.

The operator then answered the two open questions and **changed the feature**:
a prose-less ending shows its thinking expanded (A1), and `SHOW_HUMAN` messages
are always kept (A2). Both are recorded in the requirements' Amendment section.

---

## 1. Shape of the change

Four new pure modules in `core/`, one extension to `core/scroll`, and six UI
files touched. No server change: the transcript already carries everything both
views need.

| Piece | Where | New? |
|---|---|---|
| The view's two positions, and the remembered choice | `core/transcript/view.ts` | new |
| The Readable filter over `TranscriptRow[]` | `core/transcript/readable.ts` | new |
| Which rows are open by default | `core/transcript/openness.ts` | new |
| Which rows a link must force into view | `core/transcript/reveal.ts` | new |
| A place that survives rows disappearing | `core/scroll/position.ts`, `core/transcript/window.ts` | extended |
| The control itself | `ui/session/ViewControl.tsx` | new |
| Wiring | `ui/session/SessionPage.tsx`, `Transcript.tsx`, `MessageRow.tsx`, `StepsRow.tsx`, `PreambleRow.tsx`, `styles/app.css` | edited |

### What is deliberately *not* claimed any more

Revision 1 claimed "keys, anchors and permalinks need no change". **That was
false**, and it is the root of the worst bug in this feature (round-1 finding
B1). A filter that removes step rows also removes the row a `#tc-…` permalink
names — and, as round 2 found, every *interim* agent reply it drops is also
linkable. §7 makes reveal explicit and kind-agnostic; it is a first-class piece
of the design, not an afterthought.

## 2. The filter — `core/transcript/readable.ts`

```ts
export function readableRows(rows: readonly TranscriptRow[]): TranscriptRow[]
```

Pure, `O(n)`. Two backward passes, no per-row allocation.

### Amendment A2 — `SHOW_HUMAN` rows are always kept

The operator's answer to finding 30: the agent's direct messages to the reader
are never hidden by Readable, however many a turn has. They are the one kind of
message written *to* a person rather than about the work.

**They are not currently distinguishable.** `shownRow` (`messages.ts:241-250`)
emits an ordinary `MessageRow` — `from: 'agent'`, `sender: null` — whose only
trace is its key shape `${entry}-show-${id}`. Reading a key format would be
fragile. `MessageRow` therefore gains one optional field:

```ts
/** The agent's own message to the person (SHOW_HUMAN), not a reply about the work. */
shown?: true
```

set in `shownRow`, and §2 keeps those rows unconditionally. `messages.test.ts`
pins that a `SHOW_HUMAN` row carries it and an ordinary reply does not.

**Kept** — written as an exhaustive `switch` on `row.kind`, so a future row
variant is a **compile error** rather than something silently kept. This is a
suppression view: it must fail closed (round-1 Security suggestion 3).

| Row | Kept? | Why |
|---|---|---|
| `message`, `from: 'you'` | always | the anchor the whole view exists for |
| `message`, `from: 'agent'`, `shown: true` | always (amendment A2) | the agent's direct words to the reader |
| `message`, `from: 'agent'` | iff it is the last agent message before the next kept `you` row, or the last agent message overall; **and** it has something to show: `text.trim()`, `row.thinking`, or `row.stopped` | the turn's conclusion — prose, else its thinking (amendment A1), else the Stopped marker |
| `message`, `from: 'seal'` | always | notes, a failed turn (carries *Continue* / *Send again*), a repository set up, and live notices — all one line, all needed |
| `decision` | always | an answered question or approval; includes the negative outcomes (`Not answered`, `Rejected`), so a question that went unanswered still says so |
| `steps` | never | tool detail |
| `preamble` | never | system prompt, tools, skills |

Two corrections to revision 1, both round-1 findings:

- **B2 — "nothing to show" is the filter's job.** Revision 1 claimed `toRow`
  already returns `null` for a thinking-only reply. It does not: `messages.ts`
  returns `null` only when text **and** thinking are both empty. So the filter
  must decide. Revision 2 decided "text only" and was wrong twice: it deleted a
  stopped turn (PM blocker 1) and it deleted the prose-less ending, which under
  amendment A1 is exactly the turn the reader most needs to see. The test above
  is now "has something to show", and
  `readable.test.ts` pins it.
- **S2 — every `from: 'seal'` row is kept, including live notices.** Revision 1
  described `seal` rows as "note, failure, setup". `noticeRow`
  (`notices.ts:12`) is also `from: 'seal'` with `entry: null`. The rule is now
  stated as *every* seal row, and a notices case is in the tests.

Three further corrections, all from round 2:

- **A stopped turn is not an empty row (PM blocker 1).** The `text` guard as
  written in revision 2 would delete a reply that was stopped before it emitted
  any text: `toRow` keeps it because it has thinking, but `MessageRow`'s
  visible body for it is the *"Stopped at 08:24 — the reply is incomplete"*
  marker (`MessageRow.tsx:118`). Deleting it would erase the record of an
  action the person took. Hence `|| row.stopped` above.
- **The two passes overlap and must dedupe (PM suggestion).** "The last agent
  message before the next `you` row" and "the last agent message overall" are
  the same row when the session ends with a reply. The implementation writes
  kept indices into a `Set` and emits in order, so no row can appear twice; a
  test pins it.
- **The rule hides interim agent replies, and that is intended.** In a
  tool-heavy turn the agent often narrates before each tool call, so Readable
  shows only the closing reply (PM's S3, Designer's S4). This follows the
  frozen requirement ("the last agent message before each of your messages")
  exactly; it is called out here so it is not later read as a bug.

The live reply (`entry: null`, `streaming: true`) is the last agent message, so
it is kept and Readable shows the reply as it is written.

## 3. Openness — `core/transcript/openness.ts`

```ts
export type Openness = {
  /** Every step list and preamble is open. */
  all: boolean
  /** The key of the one agent row whose thinking is expanded, in Readable; null in Everything. */
  thinking: string | null
}
export const opennessOf = (mode: ViewMode, rows: readonly TranscriptRow[]): Openness =>
  mode === 'everything' ? { all: true, thinking: null } : { all: false, thinking: newestThinking(rows) }
```

Two modes must not mean two ad-hoc booleans threaded through JSX; they mean one
mapping that can be unit-tested without a DOM.

### Amendment A3 — one moving window of thought

The operator's rule: in Readable **at most one** thinking block is expanded, and
it is the newest. As a new one appears below, the previous collapses. So the
`open` state of a thinking block is not local to the block — it is *derived from
the row list*, which is why it belongs here and not in `Thinking`'s `useState`.

```ts
/** The key of the last row in `rows` that has thinking; null when none has. */
export function newestThinking(rows: readonly TranscriptRow[]): string | null
```

One backward scan, `O(n)`, no allocation. "Newest" is by position in the
displayed list, so it follows the reply being written: while a new turn streams,
the row that gains thinking becomes the newest and the previous block collapses
in the same render. A row that keeps thinking but is later filtered out simply
stops being the newest.

This is why `Thinking` takes its expanded state **as a prop** rather than owning
it: a component cannot collapse itself because a sibling appeared below it.

**The reader's own toggle must survive a re-render, but not a slide.** `Thinking`
keeps a `useState` seeded from the prop and re-seeds only when the *prop*
changes — the `if (opened !== was)` shape `Disclosure` already uses, made
two-way:

```tsx
const [open, setOpen] = useState(opened)
const [was, setWas] = useState(opened)
if (opened !== was) { setWas(opened); setOpen(opened) }   // both directions: A3 must close
```

A reader who expands an older thinking block keeps it expanded through any
number of renders; it closes only when the newest thinking moves elsewhere —
exactly A3's rule, and the one thing allowed to override them. A streaming reply
updating on every chunk does not flip any block, because `opened` for it stays
true while it is newest.

`Thinking` stays distinct from `Disclosure` on purpose: `Disclosure` is open-only
(a link opens it; nothing closes it from outside), which is still right for
preambles. Only `Thinking` needs the two-way seed.

**Revised from round 1 (S5): the view change mounts and unmounts, it does not
re-seed.** Revision 1 proposed re-seeding `useState` inside `Disclosure`,
`StepsRow` and `PreambleRow` from an `open` prop. That is wrong twice over:
`Disclosure`'s existing pattern only ever *opens* (`if (opened) setOpen(true)`),
and `PreambleRow` passes `open={targeted}`, so a two-way re-seed would slam a
reader-opened preamble shut when the anchor cleared.

Readable removes `steps` and `preamble` rows from the row list outright (§2),
so those components **do not exist** in that view. Their state is created fresh
when Everything mounts them. Thinking is different: it lives inside
`MessageRow`, which survives a view change, so `Thinking` takes `show` and
`open` props and returns `null` when `show` is false. No `useState` re-seeding is
required anywhere; `Disclosure` keeps its existing contract.

**Correction (round 2, CTO blocker): "mounts fresh" is not the same as "mounts
open".** Both components default *closed* today — `StepsRow.tsx:34` is
`useState(target !== null)` and `PreambleRow.tsx:19` passes `open={targeted}` —
so a fresh mount in Everything would render the step list and every preamble
**shut**, which is DoD 3 backwards. `openness.steps` and `openness.preamble`
therefore need a real consumer, and §10 specifies it:

```tsx
// StepsRow / PreambleRow
export function StepsRow({ row, tabIndex = -1, target = null, openDefault = false }) {
  const [open, setOpen] = useState(openDefault || target !== null)
```

`openDefault` is the *initial* state only; after mount the component owns it, so
a reader who closes a step list keeps it closed, and a link's `target` still
opens it. `opennessOf` is therefore kept as a module — it is the mapping, not a
test scaffold — and `StepsRow.test.tsx` / `PreambleRow` tests assert the initial
state for both modes.
## 4. The control — `ui/session/ViewControl.tsx`

A two-button segmented control. **Revised from round 1 (B3):** revision 1 cited
the *old app's* `.view-mode-toggle` (out of scope) and specified no selected
state at all, so "shows which one is on" was unverifiable. The current app
already has this exact control for this exact shape:

```tsx
<span className="row push" role="group" aria-label="How much of the session to show" style={{ gap: 4 }} aria-describedby={hintId}>
  <button type="button" className={`chip${mode === 'readable' ? ' is-active' : ''}`}
          aria-pressed={mode === 'readable'} title="Only your messages and each turn's final reply"
          onClick={() => onChange('readable')}>Readable</button>
  <button type="button" className={`chip${mode === 'everything' ? ' is-active' : ''}`}
          aria-pressed={mode === 'everything'} title="Every row, opened"
          onClick={() => onChange('everything')}>Everything</button>
</span>
```

This is `FileView.tsx:92` verbatim in shape: `.chip` (32 px, fits the 56 px
head, `seal.css:257`) plus `.chip.is-active` (`:258`, `--acc` border and
`--raised` background — legible in both themes). No new class is needed, and
no rule is added to `seal.css`; anything further goes in `styles/app.css`.

- Two buttons, not one cycling toggle: the current view is readable at a
  glance and either view is one click away.
- `aria-pressed` on each, not `aria-expanded`: this selects a view; it does not
  disclose a part.
- The `title` strings are fixed above — they are the only place "filtered" and
  "expanded" are explained to a reader (round-1 S1).
- Rendered by `SessionPage` into `PageHead`, **not** by `Transcript`, so
  `ForkDraftPage` does not get one (per requirements).

### Placement — revised from round 1 (B4)

Revision 1 said "before the Files button", which is wrong: `.push` is
`margin-left:auto` (`seal.css:66`) and `PageHead` puts it on **Files when idle
and on Stop while a turn runs**, so a control placed before Files sits at the
end of the left cluster when idle and immediately right of Stop while running —
it visibly jumps sides when a turn starts.

The control **takes `push` itself**, and `PageHead` drops `push` from Files and
from Stop. Result: Title, pill, address, forked-from, then *everything after*
`push` is the right-hand cluster, in a fixed order — View, Stop (only while
running), Files, Copy ID, Archive. The control keeps one slot whether or not a
turn is running.

Revision 1 also claimed "`flex-wrap` already on `.page-head`". That is true only
under `.is-narrow` (`seal.css:351`); the base rule (`:208`) has none, and the
buttons are `flex-shrink:0`. `is-narrow` starts at 1099.98 px (`useNarrow.ts`),
so between roughly 1100 px and the width at which the head runs out of room the
head cannot wrap and something overflows. Mitigation: the View control is
**hidden below 1100 px is not acceptable** (the requirement says it appears in
both widths), so instead `app.css` gives `.page-head` `flex-wrap:wrap` for all
widths, plus `row-gap:8px`. That is a one-rule change scoped to the session
page's head, and the narrow visual scenes will show it.

**Correction (round 2, CTO): that rule must not be scoped to `.page-head`.**
`.page-head` is shared by roughly twenty pages (Settings, Harness, FileView,
Health, …); an unscoped `flex-wrap` would reflow every one of them and churn
their screenshots for no reason. The session page's head carries an extra class
— `page-head session-head` — and the rule is `.seal .session-head{flex-wrap:wrap;row-gap:8px}`
in `app.css` (`.seal`-prefixed, per that file's convention). Only the session
page's head changes.

The hint text behind `aria-describedby` is the same pair of sentences as the
button `title`s, visually hidden, so the meaning of the two views does not
depend on hovering (round-2 PM suggestion): "Readable shows only your messages
and each turn's final reply. Everything shows every row, opened."

## 5. What stays behind its own button, in both views

A step's `full` input and `parts` result keep their own per-step
`inputs`/`shown` state in `StepsRow`, untouched by the view. Opening Everything
opens the step *list*; each step shows its one-line input and one-line result,
and the whole input and whole result remain one click away per step, per the
requirement. This is also why toggling to Everything issues no extra network
requests: `StepResult`'s `LoadingPart` only mounts when a result is shown.

`SECRET_MANAGE` remains invisible in both views because `HIDDEN`
(`tools.ts:17`) blanks `inputLine`/`inputText`/`resultLine` at **row-construction**
time and `steps.ts:83` sets `parts: null` — so Everything cannot open what the
collapsed view hides. A test asserts it (§10).

## 6. What `Thinking` does in Readable

**How A1 and A3 combine.** A1 says a prose-less turn shows its thinking; A3 says
at most one thinking block is *expanded*, the newest. Read as one rule:

| The agent reply | Readable shows |
|---|---|
| has prose | the prose; **no** thinking line (DoD 2's "not shown at all") |
| no prose, is the newest | its thinking, **expanded** |
| no prose, is not the newest | its thinking, **closed** — one line, not an empty row |
| no prose, stopped | the "Stopped at …" marker |

The third row is what reconciles A1 with DoD 7. The operator said the previous
block should **collapse**, not disappear, and collapse is exactly what keeps a
turn from reducing to a bare meta line. A first draft of this section said
thinking was absent except the newest, which left every earlier prose-less turn
rendering nothing at all; the plan review gate caught it. A long session is
therefore one moving window of *expanded* thought, with earlier thought one
click away.

`MessageRow` keeps rendering; its `Thinking` child takes `show`. In Readable
`show` is false and `Thinking` returns `null` — thinking is **absent**, not
collapsed. In Everything it is present and open.

### Amendment A1 — a prose-less ending shows its thinking (operator, 2026-12-05)

The case the operator's screenshot is made of: a turn that thinks and calls
tools but writes no closing prose. Revision 2 dropped that reply entirely, and
with the step rows also gone the turn became invisible — the blank page the
whole feature exists to fix. Worse, PM blocker 1 showed the same guard deletes a
stopped turn, whose only visible body is its "Stopped" marker.

The rule is therefore: in Readable, a kept agent message shows its thinking
**expanded** when it has no prose (`text.trim() === ''`), and not at all when it
does. So:

| The turn's final agent message | Readable shows |
|---|---|
| has prose | the prose; thinking absent (closed if asked for) |
| prose-less, has thinking | **the thinking, expanded** |
| prose-less, stopped | the "Stopped at …" marker |
| prose-less, neither | not kept by §2's guard — and cannot arise, since a row with no text, no thinking and no stop is not emitted |

This is the one place thinking is visible in Readable, and it is deliberate: it
is the turn's only content. `Thinking` therefore takes `show` (whether to render
a disclosure at all) and `open` (whether it starts expanded), which is what §3
already specifies.

Note this removes the "Readable renders no empty rows" hazard revision 2 was
guarding against: the guard is now "keep the row iff it has *something* to
show", not "iff it has prose".

**No exception is needed for thinking, and none is possible.** `Thinking`
renders no `RowTools` and so carries no anchor (`MessageRow.tsx:85-90`); no
permalink can name a thinking block today. The requirements' sentence "a
permalink to a step, a thinking block or any other row" named one row type too
many: a *thinking block* is not separately addressable. A permalink to a reply
that carries thinking names the **reply row** — and if that reply was an interim
one, Readable hides it too, which §7 covers like any other row.

This narrows the requirement's wording and is recorded in §13 as a constraint
correction. It does **not** narrow §7, which is kind-agnostic.

## 7. Links win — `core/transcript/reveal.ts`

This is the piece revision 1 got wrong (B1). The constraint it broke is
explicit: *a link always shows what it names, without changing the view*.

**Revision 2 got this half-right; round 2 caught it. The rule must be
kind-agnostic.** Revision 2 said the hideable-and-linkable rows were "exactly
two" — a `steps` row and a `preamble` row. That is false. Every *interim* agent
reply is also both: `toRow` emits one `agent` row per response that carries
text (`messages.ts:190-199`), each with `entry !== null` and therefore its own
`RowTools anchor={row.key}` (`MessageRow.tsx:129`), and §2 keeps only the last
one before the next `you` row. A tool-heavy turn normally has several. A
stopped or thinking-only reply is another. So the module resolves and splices
**whatever row the anchor names, whatever its kind** — no enumeration.

```ts
/** The row a link names, from the UNFILTERED rows. */
export function revealedRow(rows: readonly TranscriptRow[], shown: readonly TranscriptRow[], anchor: string): TranscriptRow | null
```

- Resolve `anchor` against the **unfiltered** `rows`, reusing today's
  `anchorTarget` (`audit.ts:69-76`), which already matches `r.key === anchor`
  for **any** row and additionally resolves a step's `#tc-…` to its steps row.
  (Revision 2 wrongly said a preamble anchor "needs adding"; it already works.)
- If the named row is already in `shown`, nothing special happens.
- If it is **not** in `shown` — a steps row, a preamble row, an interim agent
  reply, a stopped reply — that one row is spliced into the displayed list at
  its position in `rows`, and rendered in its **opened** form where it has one:
  a steps row opens its list, a preamble opens, thinking inside a revealed reply
  opens.
- The view setting does not change. The pressed label stays truthful: the page
  is still in Readable, showing one row it was asked to show.

### The revealed row must be pinned (round 2, Architect blocker 3)

Splicing the row into `display` before `keys` keeps `window.ts`'s
"one continuous range" invariant intact — but it is not enough. `nextRange`
(`window.ts:78-90`) may move `start` past the revealed row's index on the very
next `look()`, and `fix(keys, r)` (`:39-43`) may drop it too, unmounting the row
the permalink names while the hash still names it. `goal.current` is already
null by then (`Transcript.tsx:382`), so nothing would reveal it again.

Fix with machinery that already exists: the revealed row's key joins the
`pinned` set that `nextRange` (`:96-110`) and `around` (`:112-120`) already
refuse to drop, and it is passed to the `fix(...)` call at
`Transcript.tsx:259` as well.

`Transcript` therefore renders `shown ∪ revealed` (one row, by key), and
`keys`, the window range, `reveal()` and `around()` all operate on that union so
scrolling and focus reach the row. The splice is recomputed from the anchor each
render, so navigating away or clearing the hash drops the exception.

### The render loop this must not reintroduce (round-2 B1)

`reveal()` (`Transcript.tsx:351-358`) is:

```ts
if (rowTop(scroller, content, key) !== null) return true
const at = keys.indexOf(key)
range.current = around(keys, at)      // at === -1 when the key is not on the list
redraw((n) => n + 1)
return false
```

`goToGoal` calls it from a **dependency-free** `useLayoutEffect`
(`Transcript.tsx:487-489`), so a key that is absent from `keys` makes every
render re-`around(keys, -1)` and re-`redraw` — an unbounded render loop — and
`goToGoal` never clears the goal because `reveal` keeps returning false. On the
unfiltered list that could not happen; with a filter it can, for any hidden key.

Two guards, both required:

1. The anchor's row is always in the displayed list (§7), so `keys.indexOf` is
   never -1 for a resolvable anchor.
2. `reveal` returns `true` — "nothing more to do" — when `at < 0`, rather than
   redrawing. A key that is genuinely absent (an anchor naming nothing, or an
   entry not loaded yet) then fails quietly instead of looping.

`revealedRow` is pure and unit-tested: anchor on a steps row; on a preamble; on
an **interim** agent reply; on a **stopped** reply; on a thinking-only reply
(returns the row, since such a row exists — the *thinking* is not separately
addressable, per §6); anchor already shown; anchor naming nothing; no anchor.

## 8. Keeping the reader's place — revised (B6, B5)

Revision 1 put the transition in a `useLayoutEffect` keyed on `mode` and
claimed "React's render order gives this for free". It does not: a layout effect
runs *after* the DOM holds the new rows, so measuring there reads the **new**
layout — the exact thing the design says must not happen. And adding `mode` to
the `keepScroll` effect's deps (`[controller, transcript, slim]`, line 217) would
re-run it, whose cleanup calls `savePlace()` and `k.detach()` and whose body
re-`record`s the controller, wiping the anchor.

The fix has two parts, both at the point the change originates:

1. **Capture before the change.** `ViewControl`'s click handler calls
   `captureRef.current?.()` *before* `onChange(density)` sets state. That reads
   the current place as a row key + offset via the existing `rowAtTop`,
   synchronously, against the layout that is still on screen.

   **The seam, corrected (round 2, Architect B1).** `SessionPage` cannot reach
   the keeper: `Transcript` owns it as a private `useRef`
   (`Transcript.tsx:156`). And the keeper is the wrong owner anyway, because
   `placeAfter` needs the *display* key list, which is `Transcript`'s
   (`:257`). So the handle is a **Transcript-owned** snapshot:

   ```ts
   // SessionPage
   const captureRef = useRef<(() => void) | null>(null)   // passed to PageHead -> ViewControl and to Transcript
   // Transcript, in the effect that installs the keeper
   captureRef.current = () => { captured.current = { ...rowAtTop(scroller, content)!, keysBefore: keys } }
   ```

   `captured` snapshots `{key, offset, keysBefore}` **together, at capture
   time**. It must not be a ref assigned during render: the render caused by the
   density change would clobber it before the effect reads it.

   **It must be a pure read (round-2 Architect B2).** If capture were implemented
   as `prepare(measure())` it would set `prepared`, `settledTop` and `anchor`;
   clicking the already-active chip would then bail out of React with `prepared`
   still set, and the next unrelated `settle` would treat the reader's scroll as
   a browser clamp (`controller.ts:82-85`). Capture touches no controller state,
   and `ViewControl` also skips `onChange` when the mode is unchanged.


2. **Restore after the change**, in the existing post-change
   `useLayoutEffect` (the one that already calls `goToGoal`/`goToPlace`), which
   now also runs `goToCaptured()`: find the key in the new key list; if present,
   `placeAt(top + offset, mode === 'reading')`; if absent, the nearest *shown*
   row at or above it in the old order (`placeAfter`); if the reader was
   `following`, do nothing — `settle` keeps the end in view, which is what
   "stays at the end and keeps following" means.

   That effect runs on **every** render, so the captured place is consumed once
   and cleared (round-2 Designer loose end a).

   **Restore must re-range before measuring (round-2 Architect B3).** On a
   density change `keys` shortens and `fix(keys, range.current)` runs *during
   render* (`Transcript.tsx:259`); `place()`'s fallback for a now-missing `first`
   is `total - INITIAL` (`window.ts:39-43`), so the mounted window jumps to the
   **tail** of the Readable list and `rowTop(capturedKey)` returns null. So
   `goToCaptured` first calls `showRange(around(keys, at, pinned))` when the
   captured key is not mounted — exactly what `reveal()` does
   (`:351-360`) — and passes `pinnedKeys(content)` so a focused or selected row
   survives the toggle.

   **Order, and the rest (round-2 Architect):**

   - `goToCaptured()` goes **between** `goToPlace()` and
     `keeper.current?.apply()`. After `placeAt` the settle is a no-op; before it,
     settle would shift by the anchor and be overwritten.
   - It reads `controller.mode()`, not the render-time `mode` state
     (`Transcript.tsx:158`), which can be a commit stale.
   - A clamped restore (`top + offset` beyond the new `scrollHeight`) reuses
     `goToPlace`'s `reachable`/`pending`/`placedAt` machinery (`:338-347`)
     rather than doing nothing.
   - It **must stay in a layout effect**, never a passive one: the passive scroll
     effect re-runs on a `keys` change and calls `savePlace()`
     (`:306-313`), which would write the clamped place first.

   **The cross-tab path has no click to capture (round-2 Architect B4).** When
   another tab changes the mode, `storage.onChange` → `setState` with no
   capture. That is survivable because `settle`'s anchor shift
   (`controller.ts:88-97`, `anchor.ts:36-46`) keeps the top box still — **but
   only when the anchor box survives the filter**. That is stated here as the
   documented fallback, not an accident, and a test covers the ordinary case.

`mode` reaches the `keepScroll` effect through a **ref**, never its dependency
list, so toggling never tears the keeper down.

New pure function in `window.ts`:

```ts
/** The key to show after a relayout; null when following or nothing matches. */
export function placeAfter(keysBefore: readonly string[], keysAfter: readonly string[], top: string | null): string | null
```

(The "following" case is the caller's decision, not `placeAfter`'s — it takes
`top` and answers about keys only.)

### The remembered place

`goToPlace` treats "key not found" as "load earlier messages". With Readable on,
a remembered key can name a step row the view hides, and the page would load the
whole history and still not find it. `goToPlace` now checks the **unfiltered**
rows first: if the key exists there but is hidden, it does not load earlier
messages, and the reader is placed by `placeAfter` instead.

### "New since you last looked" — revised (B5)

Revision 1 claimed computing `newSince` over `shown` is sufficient. It is not:
`Transcript.tsx` matches `r.entry === seenBefore` exactly and returns `null` on
no match, and `countNew`/`firstNew` (`newBelow.ts:33`) return `0`/`null` when the
mark's key is absent. The last row a reader actually saw is very often a step
row, which Readable filters out — so the separator would vanish and
JumpToLatest would read "0 new".

Resolve the mark's position in the **unfiltered** sequence, then take the first
following row present in `shown`, and count `shown` rows after that position.
The separator and the count then describe what the reader can see, from a
position they really had.

## 9. Remembering it — `core/transcript/view.ts`

Shaped like `createRowFields` (`core/sessions/rowFields.ts`), the established
precedent for a browser-remembered preference:

```ts
const KEY = 'seal.transcriptView'
export type ViewMode = 'readable' | 'everything'
export const DEFAULT_VIEW_MODE: ViewMode = 'readable'
export function parseViewMode(raw: string | null): ViewMode
export function createViewMode(storage: SharedKeyValuePort): WritableStore<ViewMode>
```

- `sharedStore`, not `tabStore`: the choice is shared with the browser's other
  tabs. `SessionPage` subscribes with `storage.onChange`.
- **Revised from round 1 (Security suggestion 1): the listener is key-guarded**
  — `key === KEY || key === null` — as `PerfPanel.tsx:48` does. `lastSeen` writes
  on every scroll settle, so an unguarded handler would re-read and re-render
  the session page whenever another tab scrolled.
- `parseViewMode` returns `DEFAULT_VIEW_MODE` for anything unrecognised,
  missing, or thrown — including near-misses (`'Everything'`,
  `'"everything"'`), which are test cases. Defaulting to `everything` on
  garbage would silently invert the safer default.
- The key does not collide with the old app's `seal.transcriptViewMode`
  (raw/rendered markdown), a different axis.

## 10. Wiring

`SessionPage` owns the mode (`createViewMode(ports.sharedStore)` in `useState`,
plus a key-guarded `onChange` subscription) and passes it to `PageHead` (for the
control) and `Transcript`.

**The prop is named `density`, not `mode`** — `Transcript` already has a local
`mode: ScrollMode` state (`Transcript.tsx:205`). Overloading it would be a real
bug in this file.

`Transcript` then:

1. builds `rows` as today (`view.rows`);
2. `const shown = density === 'readable' ? readableRows(rows) : rows`;
3. `const display = revealed ? spliceRevealed(shown, revealed, rows) : shown`;
4. uses `display` for rendering and `display`'s keys for `keys`, the window,
   reading keys, `EdgeLine` and `JumpToLatest` counts;
5. computes `const open = opennessOf(density, display)` once and passes
   `open.all` to `StepsRow`/`PreambleRow` as `openDefault`, and
   to `MessageRow` → `Thinking`:

   ```tsx
   show={density === 'everything' || row.key === open.thinking || row.text.trim() === ''}
   open={density === 'everything' || row.key === open.thinking}
   ```

   The `row.text.trim() === ''` term is load-bearing: it stops a **prose-less
   reply that is not the newest** from becoming an empty row. The operator's
   words were "collapse the previous one", not "remove it" — so a thinking block
   that has slid out of the newest position stays **present and closed**, and a
   reply whose only content is thinking always draws its one-line `Thinking`
   control. Without this term it would draw nothing but its `.msg-meta` line,
   breaking DoD 7 and amendment A1.

   A reply that *has* prose shows no thinking in Readable at all, which keeps
   DoD 2's "not shown at all" for the ordinary case.

   **Not** `|| hasThinking(row)`. That was a bug in an earlier revision of this
   section: it would render a closed `Thinking` control on every kept reply that
   carries thinking, contradicting "thinking is *absent* in Readable, not
   collapsed" (§6 and the requirements' "Not shown at all"). The only thinking
   Readable renders is the newest one, and it is expanded — A1 and A3 are the
   same block. One `newestThinking` scan per render, not one per row.

`keys` is `useMemo`'d on `display`; `target` resolves against unfiltered `rows`
(§7). The empty-state check becomes `display.length === 0` (round-1 S4), so a
session of only steps and preambles is not a blank page.

### The empty state must not lie (round 2, PM blocker 2)

`Transcript.tsx:523` renders `empty ?? "No messages yet."`, and `SessionPage`
passes `empty={setup}`, which is `undefined` once the session has run. So with
Readable as the default, a reader opening an old tool-heavy session whose turns
ended in steps rather than prose would be told **"No messages yet."** on a
session with hundreds of rows — the worst possible first impression for a
density feature, and on the default view.

When `density === 'readable'` and `display.length === 0` but `rows.length > 0`,
the page says instead:

> **Nothing to read here.** This session's turns left no message for this view
> to show. [**Show everything**]

where the button switches to Everything. The visible copy is the accessible
name; no `title`-only affordance (round-2 PM suggestion). `rows.length === 0`
keeps today's copy unchanged, so a genuinely empty session still says "No
messages yet."

The sentence is user-facing copy and is one of the two items in §13 awaiting the
operator's one-line sign-off.

## 11. Tests

Every one of the ten DoD items has a test that can be written first and fail.
The four round 2 added are marked ⬅.

Unit (`core/`, Vitest):

- `readable.test.ts` — your messages always kept; only the last reply of a turn;
  two replies in a turn; **thinking-only reply dropped** (B2); steps and
  preambles dropped; decisions kept including `Not answered`/`Rejected`; every
  seal row kept including a notice (S2); the live reply kept; empty session;
  agent message with no `you` row; **an unknown row kind fails to compile**
  (asserted by the exhaustive switch, not a runtime test).
  Also ⬅: **a stopped reply with no text is kept** (PM blocker 1); **the two
  passes dedupe** when the turn's reply is also the session's newest (PM
  suggestion).
  **Amendments:** a prose-less final reply **is kept** and its thinking renders
  expanded (A1); a `shown: true` row is kept at any position in the turn, not
  only last (A2); a turn of tools only, with no agent message at all, still
  yields no row — §12's risk note covers that shape.
- `openness.test.ts` — the two mappings.
  **Amendment A3:** `newestThinking` returns the last row with thinking; null
  when none; null in Everything (all open instead); with two thinking rows only
  the second is expanded; when a third arrives the second **closes** and the
  third opens — the slide, which is the whole point; a prose-less ending that is
  newest is expanded (A1 ∩ A3).
- `view.test.ts` — parse/default/round-trip/storage-failure, including
  `'Everything'` and `'"everything"'` → `readable`.
- `reveal.test.ts` — step anchor; preamble anchor; already-shown anchor; no
  match; no anchor.
  Also ⬅: **anchor on an interim agent reply**; **anchor on a stopped reply**;
  **anchor on a thinking-only reply**; and `reveal`'s `at < 0` guard returns
  true (no redraw), which is the render-loop regression test.
- `window.test.ts` — `placeAfter`: key present; key hidden; key above all; key
  below all; following.
- `newBelow.test.ts` — mark on a hidden row: first shown row after it, count
  over shown rows only.
- `controller.test.ts` — `capturePlace` leaves the mode as it was.

UI (jsdom):

- `ViewControl.test.tsx` — both labels, both titles, `is-active` + `aria-pressed`
  follow the mode, a click reports the other mode.
- `Transcript.test.tsx` (new file — none exists today) — Readable renders no step
  row, no preamble, no thinking text; Everything renders all three; **a
  `SECRET_MANAGE` step in Everything shows no input button, no result button and
  no result text** (Security suggestion 2); a session of only steps shows the
  empty state, not a blank page; a `#tc-…` anchor in Readable renders that one
  step row, opened.
  Also ⬅: **DoD 6** — Readable + a failed turn renders the *Continue* and *Send
  again* buttons enabled (`FailureRow` needs `sendAgain`/`cont` non-null,
  `Transcript.tsx:534`, which keeping the seal row alone does not prove); and
  ⬅ the Readable empty state names the other view and its button switches.
- `SessionPage.test.tsx` ⬅ (**DoD 8**) — the cross-tab path: drive
  `fakePorts.changeElsewhere(KEY, 'everything')` and assert the view flips; then
  `changeElsewhere('seal.lastSeen.s1', …)` and assert it does **not** re-render
  (the key guard).
- `PageHead.test.tsx` ⬅ (**DoD 1**) — the control renders inside `.page-head`,
  in both the boxed and slim layouts, and the group carries `aria-describedby`.
- `MessageRow.test.tsx` — thinking absent in Readable, open in Everything.
  **A3:** with `open={false}` the thinking text is not in the DOM; with
  `open={true}` it is; flipping `open` false→true expands, and true→false
  **collapses** — the seed is two-way for `Thinking`, unlike `Disclosure`.
- `StepsRow.test.tsx` (new file — none exists today) — the step list opens with
  Everything; a step's own Show input / Show result stays independent.
- `StepsRow.test.tsx` / `PreambleRow.test.tsx` — `openDefault` seeds the initial
  state in Everything and not in Readable (the round-2 CTO blocker), and a
  reader's own close is then honoured.

Browser (`src/test/browser`, real layout):

- toggling keeps your place — zero drift via `driftOf` for the row under the top
  edge, or its nearest shown ancestor;
- ⬅ the same test **in the slim (page-scrolling) layout**, which is a different
  scroll container (`Transcript.browser.test.tsx:441`; `Transcript.tsx:223`
  keys the keeper on `slim`) — round-2 PM caveat;
- ⬅ (**DoD 9**) pressing ↓ repeatedly in Readable never lands on a hidden row,
  and Go to start goes to the first displayed row;
- at the end, toggling keeps following — `gapToEnd` after a toggle then `grow()`;
- a link reveals a hidden step. ⬅ The toggle tests click the **real
  `ViewControl`** (a harness mounting `SessionPage`'s head plus `Transcript`),
  so the `capturePlace()`-before-`onChange` ordering is exercised, not bypassed
  (round-2 CTO suggestion).

E2E: extend `21-transcript.spec.ts` — Readable hides steps, Everything lists
them, reload keeps the choice.

**Visual, corrected (round 2, CTO).** Two facts the plan must carry:
`e2e/visual/approved.json` is `{}` and `UNAPPROVED_REPORT_ONLY = true`
(`approval.ts:39,83`), so the visual gate **reports, it cannot fail** — it is
not a failing-first test for anything here, and approval
(`npm run visual:approve -- --by "<name>"`) is a **human-gated final step**, not
an implementation unit. And the claim that existing scenes keep their meaning
was wrong twice: `WorkStepOpen` is a reference PNG with no scene in
`scene-list.ts`, and since the default is now Readable, **every existing `Work*`
scene would render Readable** unless its `act:` explicitly clicks Everything.
Add that click, add a `WorkReadable` scene, and re-approve once, by a person.

## 12. Risks

| Risk | Mitigation |
|---|---|
| Placing the view by a row key fails when that row is filtered out | capture before, `placeAfter` after (§8); browser drift test |
| Load-earlier loop when the remembered place is hidden | §8; `goToPlace` consults unfiltered rows |
| Head overflow above 1100 px | `flex-wrap` + `row-gap` on `.seal .session-head` in `app.css` (§4); narrow visual scenes |
| Everything mounts megabytes of step text | §5 — whole input/result stay per-step buttons |
| Every Work visual reference shifts | one re-approval commit (§11) |
| Readable hides a failure someone needed | failed turns and decision rows are kept; failed *steps* are not, by operator decision |
| A revealed row is confusing (view says Readable, a step shows) | §7 — it is the row the link named; toggling or navigating away clears it |
| Switching to Readable on a long session walks the history | a short Readable page puts the reader near the top, so `nearTop` fires `transcript.loadOlder()` (`Transcript.tsx:280`) and walks back to `older === 'start'` — today's top-of-page behaviour, but it bites at once in the default view; noted, not fixed |
| A turn that called only tools and wrote no agent message at all is still invisible in Readable | it has no agent row to keep, and amendment A1 covers only a *prose-less agent message*, not an absent one. In practice every OpenAI/Anthropic response that calls a tool also emits a row, so this is rare; if it matters, the fix is to keep the turn's last *steps row* closed, which the operator declined in favour of "last agent message + its thinking" |
| The prose-less ending shows its thinking by default, which can be long | that is the operator's explicit choice (A1); the disclosure is still a disclosure, so it collapses on request, and Everything is unaffected |

## 13. Design Review Gate — triage

| # | Finding | Reviewer | Bucket | Action |
|---|---|---|---|---|
| 1 | Anchors/permalinks cannot reveal a filtered row; thinking permalink impossible (B1) | Designer | IN SCOPE | §7 new module + §1 correction |
| 2 | Thinking-only reply renders an empty row (B2) | Designer | IN SCOPE | §2 text guard |
| 3 | No selected state; cites the old app (B3) | Designer | IN SCOPE | §4 reuses `.chip.is-active` |
| 4 | Control jumps clusters; wrap claim false (B4) | Designer | IN SCOPE | §4 takes `push`, adds wrap |
| 5 | `newSince`/`countNew` exact match (B5) | Designer | IN SCOPE | §8 resolve against unfiltered |
| 6 | `relayout` in a `mode`-keyed effect measures the new layout (B6) | Designer | IN SCOPE | §8 capture-then-restore via ref |
| 7 | Unguarded `onChange` listener | Security | IN SCOPE | §9 key-guided |
| 8 | Fail closed on unknown row kinds | Security | IN SCOPE | §2 exhaustive switch |
| 9 | Pin `SECRET_MANAGE` in Everything | Security | IN SCOPE | §11 test |
| 10 | `noticeRow` is also `from: 'seal'` (S2) | Designer | IN SCOPE | §2 rule + test |
| 11 | Empty branch tests `rows`, not `shown` (S4) | Designer | IN SCOPE | §10 |
| 12 | Re-seed direction ambiguous (S5) | Designer | IN SCOPE | §3 mount/unmount instead |
| 13 | "Show raw" renders `entryJson` unfiltered — a `SECRET_MANAGE` value one click away | Security | PRE-EXISTING | filed separately (#384 covers the read-path backstop); outside frozen scope ("Show raw behaves identically") |
| 14 | Labels `Readable`/`Everything` mix axes | Designer | NEW REQUIREMENT | declined — they are the requirements' own words; the `title` copy carries the meaning (§4) |
| 15 | Head scrolls away under 800 px (slim) | Designer | NEW REQUIREMENT | declined — "stays visible while the transcript scrolls" is satisfied in the scrolling-box layout; making the head sticky in slim is separate work |
| 16 | Policy denials and `SECRET_MANAGE delete` never reach a decision row | Security | PRE-EXISTING | not this feature's; unchanged by it |

### Round 2

| # | Finding | Reviewer | Bucket | Action |
|---|---|---|---|---|
| 17 | A stopped reply with no text is deleted by the `text` guard (blocker 1) | PM | IN SCOPE | §2 adds `\|\| row.stopped` |
| 18 | Readable's empty state says "No messages yet." on a session with hundreds of rows (blocker 2) | PM | IN SCOPE (copy needs a one-line sign-off) | §10 new sentence + a **Show everything** button |
| 19 | Interim agent replies are hidden *and* linkable, so §7's "exactly two" was false (its own B1, half-closed) | Designer | IN SCOPE | §7 made kind-agnostic + §8 render-loop guard on `at < 0` |
| 20 | `anchorTarget` already resolves a preamble anchor; §7 said it needed adding | Designer | CONSTRAINT CORRECTION | §7 corrected |
| 21 | Fresh mount renders `StepsRow`/`PreambleRow` **closed** in Everything, the opposite of DoD 3 | CTO | IN SCOPE | §3 `openDefault` seeding + tests |
| 22 | No failing-first test for DoD 1, 6, 8, 9 | CTO | IN SCOPE | §11 adds four |
| 23 | `.page-head` wrap rule would reflow ~20 pages | CTO | IN SCOPE | §4 scoped to `.seal .session-head` |
| 24 | The visual gate reports, never fails; `WorkStepOpen` has no scene; every `Work*` scene would now render Readable | CTO | IN SCOPE | §11 corrected; approval is a human-gated final step, not a unit |
| 25 | No wiring from `ViewControl` to the capture; it needs `keysBefore` (B1) | Architect | IN SCOPE | §8 Transcript-owned snapshot handle |
| 26 | Capture as `prepare()` leaves `prepared` set and corrupts the next `settle` (B2) | Architect | IN SCOPE | §8 pure read + no-op guard |
| 27 | Restore does not re-range, so `fix()` lands the reader at the tail (B3) | Architect | IN SCOPE | §8 `around(...)` + `pinnedKeys` first |
| 28 | The revealed row is evicted by `nextRange`/`fix` (blocker 3) | Architect | IN SCOPE | §7 pins it |
| 29 | No capture on the cross-tab path (B4) | Architect | IN SCOPE | §8 documents the anchor-shift fallback + test |
| 30 | `SHOW_HUMAN` rows are `from: 'agent'`, so a turn's direct addresses to the reader are hidden unless one is the closing reply | PM | NEW REQUIREMENT | **awaiting operator** — the frozen text authorises the current rule ("the last agent message before each of your messages") |
| 31 | A1's expanded thinking on every prose-less turn is a lot of text on a long session | operator (on reading the design) | APPROVED AMENDMENT | **A3** — at most one thinking block expanded, the newest; the previous collapses as the next appears |
| 32 | A2 needs a marker to tell a `SHOW_HUMAN` row from an ordinary reply | orchestrator (self-check) | IN SCOPE | §2 adds `shown?: true` to `MessageRow`; key-shape sniffing rejected |

### Decided by the operator

Both open questions were answered on 2026-12-05, and both changed the feature:

1. **Finding 30 → amendment A2.** `SHOW_HUMAN` messages are always kept.
2. **Empty state → §10.** The operator's own words for it were "show the last
   non-tool-call step"; asked which of four readings they meant, they chose
   *the turn's last agent message with its thinking expanded*, which became
   amendment **A1**, and the empty-state sentence in §10 remains as written.
   On reading it back they then added **A3** — only the newest thinking expanded
   — which is why A1 and A3 are stated together in §6.

Nothing is outstanding from the review.
| 17 | "a permalink to a thinking block" — thinking carries no anchor | orchestrator (self-check) | CONSTRAINT CORRECTION | the requirement named a row type that cannot be linked (no `RowTools` on `Thinking`); §7 stays kind-agnostic and simply never sees one |

## 14. Out of scope, restated

A third intermediate position; per-session or per-channel defaults;
auto-expanding failed step detail; a keyboard shortcut for the control;
reworking step rows; `?ui=old`; sticky head in slim windows; relabelling the two
views.
