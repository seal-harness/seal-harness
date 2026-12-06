# Transcript level of detail — Implementation Plan (rev 3)

**Design**: `docs/superpowers/specs/2026-12-06-transcript-level-of-detail-design.md` (rev 4, gate-approved)
**Requirements**: `docs/superpowers/requirements/2026-12-06-transcript-level-of-detail-requirements.md` (frozen)
**Branch**: `feat/transcript-level-of-detail`
**Gate**: Plan Review Gate round 3 of 3. Rounds 1 and 2 returned FAIL from all
three reviewers (20 and 23 findings). Rev 3 addresses all of round 2.

## 0. Round-2 findings and their fixes

| # | Finding | Reviewer | Fix in rev 3 |
|---|---|---|---|
| 1 | WU4's "green alone" false: required `what` breaks `messages.test.ts:37-38` (`toEqual` literals) and `notices.test.ts:29` (tsc) | Feasibility | §WU4 **owns those two files' literals** — see the "union blast radius" table |
| 2 | WU6 ordered before WU4 but asserts `dayChange` | Feasibility | Order is now **WU4 before WU6** |
| 3 | `FoldBundle` required by WU2/WU4 but created in WU7 | Feasibility | **`FoldBundle` is defined in WU2** (§WU2), the first unit that needs it |
| 4 | WU5.9 / WU6.11 assert stylesheet computed styles in jsdom (no `css: true`, no stylesheet loaded) | Feasibility, Completeness | Both assert **inline `style`**, readable in jsdom — the pattern at `Transcript.tsx:41` (`UNSEEN`) |
| 5 | `renderRows(turns, bundle)` omits the session id WU4.20 needs | Feasibility | Signature is `renderRows(turns, bundle, sessionId)` |
| 6 | WU7's jsdom tests 11–14 and `TurnWorkRow` have no file | Feasibility | §WU7 names `Transcript.test.tsx` (new) and `TurnWorkRow.test.tsx` (new) |
| 7 | WU7.4 content-height arithmetic omits `GAP = 20` × 39 gaps = 780px | Completeness | §WU7.4 includes the gap term explicitly |
| 8 | WU1.2(b) distribution unpassable: random strings rarely equal `'1'`/`'2'`/`'3'` | Completeness | Generator draws from an alphabet **including** valid digits, so both assertions can hold |
| 9 | WU4.5 leaves `open()` undefined; tests rows not **blocks** | Completeness | §WU4.5 defines `open` and covers **block-level** monotonicity (thinking, input, result) at 1→2→3 |
| 10 | No unit computes `dayChange` | Completeness | §WU4 GREEN: `renderRows` **stamps** it; §WU4.21 asserts detection across two dates |
| 11 | Step-**input** toggle, thinking **collapse** at 3, turn toggle at **2** untested | Completeness | §WU6.17, 6.18, 6.19 |
| 12 | WU4 DoD self-contradicts with `MessageRow.test.tsx` "unmodified" | Completeness | §WU6 states plainly which specs it **extends** and which stay untouched |
| 13 | Consumer table omits `transcriptFixture.tsx`, `Transcript.tsx:289/415`, `TurnWorkRow` | Completeness | Table extended |
| 14 | A Seal note with `at: ''` **inside** a turn untested | Completeness | §WU3.17 |
| 15 | `StepResult` `IntersectionObserver` gating is creep; baseline constraint 8 says nothing is fetched | Scope | **Cut.** `StepResult` unchanged; the fetch volume is a filed follow-up, not this change |
| 16 | `window.ts` both-endpoint guard redundant (unreachable given `beforeFold`) and unmapped | Scope | **Cut.** `window.ts` untouched; the rule lives entirely in `beforeFold`'s re-anchor |
| 17 | `newBelow.ts` kind skip cites no constraint or Done-when | Scope | Mapped to **constraint 4** ("jump to latest and new-since keep working") — a `turnwork` row would be counted as a message |
| 18 | `keys.ts` change unrequired **and contradicts** the baseline ("the turn itself is" a stop) | Scope | Test corrected: the **turn row IS** a stop; the *hidden contents* are not. `READING_KEYS_HELP`'s "between messages" stays accurate and is **not** changed |
| 19 | `.turn-work` CSS rule falls inside Out-of-scope "how it looks" | Scope | **Kept, flagged.** The rule sets no typography, spacing or colour of the transcript; it makes the new control distinguishable from a card. Recorded in §Risks as an accepted operator decision |
| 20 | Done-when 6 unfulfilled at position 1: step-input toggle unreachable | Scope | §WU4.22 defines the **open-turn shape** at position 1 (a turn override renders the turn's level-2 rows), so the toggle is reachable |
| 21 | Decision 1's "restarts" unaddressed: storage port unnamed and untested | Scope | §WU1.10 asserts `detailFor` is called with **`sharedStore`** from `SessionPage` |
| 22 | WU3.1 weakly defeating (no rows-per-turn stated) | Completeness | §WU3.1 states the fixture has 2–3 rows per turn |
| 23 | Reverting silently resets a reader's stored level | Completeness (WARNING) | §Rollback states it |

**Genuine rebuttal (1):** #19 — the `.turn-work` rule is kept. The baseline's
out-of-scope line reads "Typography, spacing and colour changes. This is about
which detail is shown, not how it looks." That is a statement about the
transcript's look, and this rule changes none of it: it sets no font, colour,
padding or margin of the transcript, only that the new control is not a bordered
card. It is the operator's approved decision (rev 3 of the design). If the
reviewer disagrees a third time, it is escalated, not silently dropped.

**Ground truth** — unchanged from rev 2 and re-verified, plus:
`GAP = 20` and `ROWS` at `Transcript.tsx:32-33`; `INITIAL = 40` at `window.ts:32`;
vitest sets no `css: true`; `element.style` is readable in jsdom;
`UNSEEN` (`Transcript.tsx:41`) is an inline style; `messages.test.ts:36-41` uses
`toEqual` on preamble literals; `notices.test.ts:29` builds a preamble literal;
`useImperativeHandle`/`forwardRef` have zero uses in `src/`; `vi.stubGlobal` is
used at `useNarrow.test.ts:7`.

## Work-unit order (revised)

```
WU1 detail.ts ──→ WU5 DetailControl
WU2 overrides.ts + FoldBundle ─┐
WU3 turns.ts + labels.ts ──────┴─→ WU4 render.ts + union + blast radius + TurnWorkRow(min) 
                                        └─→ WU6 Disclosure + controlled components
                                              └─→ WU7 integration
                                                    └─→ WU8 suites
```

**WU4 now precedes WU6** (round 2 #2) and **owns `TurnWorkRow`** (round 2 #1, #5).

---

### WU1 — `core/transcript/detail.ts`

**Files**: create `detail.ts`, `detail.test.ts`. **Depends on**: nothing.

**RED**:
1. `readLevel(null|''|'0'|'9'|'abc'|'2.5'|'-1')` ∈ `1..MOST`.
2. **(a)** seeded property (200 cases): every generated string yields `1..MOST`.
   **(b)** the generator's alphabet **includes `'1'`,`'2'`,`'3'`**, so a correct
   `readLevel` yields ≥ 2 distinct values over the run; assert
   `new Set(cases.map(readLevel)).size >= 2` (round 2 #8: the previous form was
   unpassable).
3. `HINTS.length === LEVELS`; every hint non-empty.
4. `createDetail` with nothing stored → `level === 1`, `kept === true`, **and the
   store was never written**.
5. `choose(3)` → `level === 3`; a fresh `createDetail` over the same storage reads
   back `3`.
6. `choose(99)` → `MOST`; `choose(0)` → `1`.
7. `choose(current)` does not notify.
8. A throwing `set` → `kept === false`; level still changes in memory.
9. `onChange` (key or `null`) re-reads.
10. **`sharedStore`, not `tabStore`** (round 2 #21, Decision 1's "restarts"): a
    test asserts `SessionPage` wires `detailFor(ports.sharedStore)` — a
    `tabStore` implementation must fail this (the two ports are distinct objects
    in the test's fake `Ports`).

**GREEN**: `LEVELS`, `MOST`, `HINTS`, `readLevel`, `LEVEL_KEY`, `createDetail`,
`detailFor` (WeakMap per `SharedKeyValuePort`), modelled on `core/appearance/theme.ts`.

**DoD**: 10 pass; `make check` green; no dependency added.

---

### WU2 — `core/transcript/overrides.ts` **and the `FoldBundle` type**

**Files**: create `overrides.ts`, `overrides.test.ts`. **Depends on**: WU1's `level`
type only.

**RED**:
1. `resolveOpen` at `minLevel 3`: level 1 → false, level 3 → true.
2. An override opens at 1 and closes at 3.
3. `liveOverrides({level:1}, 3)` → empty; `{level:3}` → the map.
4. `turnFloor(1, {}, id, running=false)` → 1; `running=true` → 2.
5. `turnFloor(3, {'turn:'+id: false}, id, false)` → 1.
6. Seeded property (200 sets): for a fixed override set, `turnFloor` is
   non-decreasing in level.
7. `pinned` opens regardless of level or override.
8. **`FoldBundle` is defined here** (round 2 #3) and its `running` field is
   **required** (no default), so a caller holding only rows cannot pass it
   silently.

**GREEN**: `Overrides`, `OverrideMap`, `liveOverrides`, `ResolveInput` (no
`forcedOpen`), `resolveOpen`, `turnOpen`, `turnFloor`, and
`export type FoldBundle = { level; overrides; pinned; anchor; running; version }`.

**DoD**: 8 pass; `make check` green.

---

### WU3 — `core/transcript/turns.ts` + `labels.ts`

**Files**: create `turns.ts`, `turns.test.ts`, `labels.ts`, `labels.test.ts`.
**Depends on**: existing `messages.ts` / `steps.ts` types only.

**RED — `turns.ts`**:
1. Conservation (seeded, 200 cases, ≤ 40 rows, ≤ 200 chars) **with 2–3 rows per
   turn** (round 2 #22), and a case asserting a 3-turn input yields exactly 3
   turns with the stated rows each. Generators cover every row kind.
2. A turn starts at `from:'you'`; rows before the first form an opening turn.
3. `final` = the last non-note agent row.
4. `final === null` when the turn contains a `failed` row.
5. A **stopped** reply is `final`.
6. `hasWork` true for: steps row; `DecisionRow` only (question-only);
   `failed` only; `stopped` only; thinking only; ≥ 2 agent replies. False for one
   `you` + one agent reply.
7. `header` = the `you` row, else the opening turn's first row.

**RED — `labels.ts`**:
8. With steps → duration, count, what-ran present.
9. Without steps → no count clause.
10. `at: ''` on either **endpoint** → no duration clause, no `NaN`.
11. Single-row turn → no duration clause.
12. A failed turn produces a line; a question-only turn's whole string is pinned.
13. Sender = the turn's **first** agent sender.
14. **`SECRET_MANAGE` shape guard**: build the `Step` **through `stepOf`** and
    assert `label`/`input`/`full`/`parts` carry nothing from the call's input, then
    assert `turnWorkParts` over those steps omits the sentinel. The test's comment
    says it is a **shape guard**: `HIDDEN` is applied in `stepOf` (`steps.ts:99-104`),
    so this pins the boundary `labels.ts` relies on rather than a reachability the
    types already prevent.
15. A 10 KB `Step.label` is bounded by `oneLine` (≤ 120) on both paths.
16. The map renders `read`/`ran`/`wrote`; an unmapped tool falls back clipped.
17. **A Seal note with `at: ''` *inside* the turn** (round 2 #14): the composed
    line has no duration clause and no `NaN`.

**GREEN**: `Turn`, `groupTurns`, `hasWork`, `turnWorkParts` (data, not a row);
`labels.ts` consumes only `Step` fields and applies `oneLine`. **No `callLabel`
change.**

**DoD**: 17 pass; `make check` green.

---

### WU4 — `render.ts`, the union, its whole blast radius, and `TurnWorkRow`

**Files**: create `render.ts`, `render.test.ts`, `TurnWorkRow.tsx`,
`TurnWorkRow.test.tsx`; modify `messages.ts` (union member `turnwork`;
`purpose?: 'repo'`; `what: 'system'|'tools'|'skill'`; `dayChange?: string`),
`newBelow.ts`, `Transcript.tsx` (**dispatch branch only**),
`ForkDraftPage.tsx` (**`:31-44` and `:136-138`**), **`messages.test.ts`** and
**`notices.test.ts`** (their preamble literals gain `what` — round 2 #1).
**Depends on**: WU2 (`FoldBundle`), WU3.

**Why WU4 owns those test literals**: adding a required `what` field makes
`messages.test.ts:37-38` fail at runtime (`toEqual` on exact objects) and
`notices.test.ts:29` fail `tsc`. Updating a literal to include a new required
field is **maintaining** a test, not weakening it: every assertion is otherwise
untouched, and the change is mechanical.

**`renderRows(turns, bundle, sessionId)`** (round 2 #5).

**RED** (core/node — no DOM here):
1. Conservation **per position**: every row of every turn appears exactly once, in order.
2. Position 1: `you` → `turnwork` → `final`; **no** intermediate reply, **no** steps row.
3. Position 2: `you` → `turnwork` → every agent reply → steps rows **open** (one line per step) → `final`.
4. Position 3: as 2, with thinking, inputs, results and preambles open.
5. **Monotonicity with `visible` and `open` both defined** (round 2 #9):
   `emitted(item,n)` = the item is in `renderRows`' output at n;
   `open(item,n)` = its resolved disclosure state at n (thinking block, step
   input, step result, row). Property (200 cases): `visible(n) ⇒ visible(n+1)`
   where `visible = emitted && open`. **Block-level**: the property runs over
   rows **and** blocks (thinking, step input, step result), so a 2→3 block
   regression fails. Anti-vacuity: a named case where an intermediate reply is
   *not* visible at 1 and *is* at 2.
6. Row identity: growing the last turn leaves every earlier turn's rows `===`.
7. `version` bump invalidates; `replaced` change invalidates.
8. The reveal: the containing turn and anchored step are emitted and open at 1, **level unchanged**.
9. A reveal followed by a level change to 1 leaves nothing forced open.
10. Never-folded identical at 1, 2, 3; every one carries its marker.
11. A skill preamble is emitted at every position, closed at 1–2, open at 3.
12. A `turnwork` row carries `key`, `entry: null`, `at`, `streaming: false`.
13. `running` reaches the render: `bundle.running` keeps a finished reply visible at 1.
14. **`newBelow` skips by KIND** (constraint 4, round 2 #17): `turnwork` ignored;
    **and** the live row (`entry: null`, `streaming: true`) and notice rows
    (`entry: null`) are still counted exactly as today — a regression test.
15. Empty rows → `[]` from both `groupTurns` and `renderRows`.
16. A single-message session → one turn, no work line.
17. Legacy rows with no `forkAt` group correctly.
18. A session switch clears the memo (`renderRows` takes `sessionId`).
19. A turn override **opens** at position 1: the turn's level-2 rows appear, level unchanged.
20. `TurnWorkRow`: `aria-expanded`, `aria-controls`, short accessible name,
    state-flipping description, `className` includes `turn-work qrow-text`.
21. **`dayChange` is stamped by `renderRows`** (round 2 #10): two turns a day apart
    → the later turn's header row carries `dayChange`; same day → none.
22. **The open-turn shape at position 1** (round 2 #20): a turn with
    `turn:id = true` at level 1 emits its steps rows **open**, so a step's input
    toggle is reachable — the precondition Done-when 6's "at every position" needs.

**The union's whole blast radius** (round 2 #13, all verified):

| File | Change |
|---|---|
| `messages.ts:93` | union member + `purpose`/`what`/`dayChange` |
| `messages.test.ts:36-41`, `:209-213` | preamble literals gain `what` |
| `notices.test.ts:29` | preamble literal gains `what` |
| `Transcript.tsx:534-543` | dispatch branch → `TurnWorkRow` |
| `Transcript.tsx:289`, `:415` | read `entry` — `turnwork` has `null`; **no change needed**, listed for verification |
| `ForkDraftPage.tsx:31-44` | `pointText` must not read `forkAt` unguarded |
| `ForkDraftPage.tsx:136-139` | dispatch branch |
| `notices.ts:21-34` | reads `entry`, `kind` — no change, verified |
| `session.ts:83-87` | `drawKey`/`sameRows` guard on `kind==='message'` — no change |
| `audit.ts:69-79`, `keys.ts:31-35`, `sendAgain.ts:16-25` | key/message-only — no change |
| `newBelow.ts` | kind skip (test 14) |
| `transcriptFixture.tsx:11,39,146` | imports the types; `grow()` builds a live row — **compiles unchanged**, listed for verification |
| `TurnWorkRow.tsx` | the new row |

**GREEN**: `renderRows` with a per-`turn.id` Map memo (element-wise by reference,
plus `version` and `replaced`), bounded per session; the union member and its
fields; both dispatch sites and `pointText`; `TurnWorkRow`; `newBelow`'s kind
skip; the `dayChange` stamp. **`window.ts` untouched** (round 2 #16).

**DoD**: 22 pass; **`make check` green** — the unit's central claim, now true
because it owns the two test literals.

---

### WU5 — `ui/session/DetailControl.tsx`

**Files**: create `DetailControl.tsx`, `DetailControl.test.tsx`. **Depends on**: WU1.

**RED**:
1. Three buttons; `aria-pressed` on the current, `"false"` elsewhere.
2. Clicking 3 calls `choose(3)`.
3. Enter and Space activate.
4. `role="group"`, `aria-label="Detail, less to more"`.
5. "Less detail" precedes, "More detail" follows, in DOM order.
6. Short accessible **name** (`"1 of 3"`); **description** resolves to **its own**
   position's hint.
7. Each button has a `title`.
8. All three hint elements exist.
9. **The hints are visually hidden by INLINE STYLE** (round 2 #4): assert
   `el.style.position === 'absolute'` and `el.style.width === '1px'` — readable in
   jsdom, unlike a stylesheet rule. Uses the same object shape as
   `UNSEEN` (`Transcript.tsx:41`).

**GREEN**: a thin view; `useStore(detail)` in, `choose` out, props only.

**DoD**: 9 pass; `make check` green.

---

### WU6 — two-way `Disclosure`, controlled components, the streaming bound

**Files**: modify `Disclosure.tsx`, `MessageRow.tsx`, `StepsRow.tsx`,
`PreambleRow.tsx`; create `Disclosure.test.tsx`, `StepsRow.test.tsx`,
`PreambleRow.test.tsx`; **extend** `MessageRow.test.tsx`.
**Depends on**: WU4 (needs `dayChange`, `turnwork`).

**Spec status, stated plainly** (round 2 #12): `MessageRow.test.tsx` is
**extended**, not left unmodified. `RowTools.test.tsx` and `DecisionRow.test.tsx`
stay **unmodified**. `StepResult.tsx` is **untouched** (round 2 #15).

**RED**:
1. `Disclosure` with `onToggle`: controlled — renders `open`, calls
   `onToggle(!open)`, keeps no internal state.
2. With `open` only: the latch reacts on **both** edges.
3. Thinking open at 3, closed at 1 and 2.
4. **Clicking Thinking at position 1 opens it and leaves the level unchanged.**
5. Thinking ids are `${row.key}:think:${i}`.
6. Model and token spans absent at 1–2, present at 3.
7. `RowTools` present at every position.
8. `<time>`: absent on a non-first row at 1–2; present on every row at 3.
9. A turn's header row carries the time at 1–2.
10. **`dayChange` renders above the row's content, not inside `.msg-meta`.**
11. **The streaming bound, asserted inline** (round 2 #4): a `streaming` reply's
    container has `style.maxHeight` set and `style.overflowY === 'auto'`; a
    non-streaming reply has neither.
12. `StepsRow` at 2: open, one line per step; at 1 closed; at 3 inputs and results open.
13. A per-step **"Show result"** override works without changing the level.
14. A pinned step id opens that step's input.
15. `PreambleRow` open at 3, closed at 1–2, `targeted` still wins.
16. `Disclosure`'s `open`-only form has **no caller** in `src/` after this change
    (asserted by a comment + the two call sites being controlled).
17. **A step's INPUT toggle** at position 1, on a turn opened by its work line,
    works without changing the level (round 2 #11).
18. **Thinking COLLAPSES at position 3** when its toggle is clicked (round 2 #11).
19. **A turn's work line toggles at position 2** (both directions) (round 2 #11).

**GREEN**: `Disclosure` gains `{open?, onToggle?}`; the four components take
resolved `open`/`onToggle` defaulting to today's behaviour; `MessageRow`/`Markdown`
gain the streaming-only bound as an **inline style** (so no CSS file is involved).

**DoD**: 19 pass; `RowTools.test.tsx` and `DecisionRow.test.tsx` unmodified;
`make check` green.

---

### WU7 — integration

**Files**: modify `Transcript.tsx` (bundle, `beforeFold`, re-anchor, default level
**1**), `SessionPage.tsx`, `PageHead.tsx`; modify `transcriptFixture.tsx`; create
`Transcript.test.tsx` (jsdom — round 2 #6) and `TranscriptLevel.browser.test.tsx`;
modify `src/styles/app.css` (**one** `.turn-work` base rule).
**Depends on**: WU4, WU6.

**Fixture support**: `mountTranscript(…, level = MOST)` (default in the
**signature**, so the 34 existing mounts stay untouched); `makeTurns`;
a level channel driving `choose → beforeFold → setLevel`; `finish()`;
`renderedHeights()`.

**RED — browser (chromium + webkit)**:
1. A level change keeps the row under the reader within 1px, 3→1 and 1→3,
   tracking a row that survives both.
2. A follower stays at the end across a level change.
3. Focus and selected text survive a folding level change; a focused step input
   survives at position 1.
4. **Content height arithmetic** (round 2 #7): content ≈ Σ(rendered row heights)
   **+ GAP × (rows − 1) + stand-ins**, within ±5%. `GAP = 20`
   (`Transcript.tsx:32`); with 40 rows the gap term is 780px and must be included,
   or the test is red on correct code.
5. A long streaming reply stays within its bound; the previous message stays in
   view; scrolling up inside it is not yanked back.
6. A finished reply in a running turn settles at position 1 without moving the reader.
7. Jump to latest and new-since work at position 1.
8. The two end labels are visible and untruncated at a wide and a narrow viewport.
9. A per-turn toggle at position 3 collapses that turn without moving the reader.

**RED — jsdom (`Transcript.test.tsx`, new)**:
10. `beforeFold`'s re-anchor steps to the nearest surviving key on each side.
11. **Keyboard stops** (round 2 #18, corrected): at position 1 the arrow/tab-stop
    set **includes the turn's `turnwork` row** ("the turn itself is" a stop) and
    **excludes** every folded child row; `READING_KEYS_HELP` is **unchanged**
    because "move between messages" remains accurate.
12. Running-turn behaviours: with `running`, the running tool and elapsed time are
    shown (`WorkingLine` takes `tool`, `SessionPage.tsx:164`), and a finished
    intermediate reply is still on screen at position 1.
13. Edge cases: an archived session shows a usable control; a session switch
    mid-fold starts with no overrides; a level change with a pending reading place
    does not throw.

**GREEN**: `FoldBundle` (from WU2) + `beforeFold` via `useImperativeHandle`; the
committed bundle consumed unchanged by the render;
`running := rows.some(r => r.streaming)` built in `Transcript` and placed in the
bundle; the ceremony keyed to the level **value** (`detail`'s subscription), the
turn toggle and the reveal; `TurnWorkRow` styled by `className="turn-work qrow-text"`
plus one `.turn-work` rule (`align-self:flex-start; width:fit-content` mandatory).

**DoD**: 13 pass on both browsers; the 34 existing mounts untouched and green;
`make check` green.

---

### WU8 — suites, visual approval, human verification

**Files**: `frontend/e2e/*` (`chooseDetail(page, n)` + affected specs),
`frontend/e2e/visual/approved.json` (via `visual:approve`), the PR body.
**Depends on**: WU7.

1. Add `chooseDetail(page, n)` and `detailPosition(page)`.
2. `21-transcript.spec.ts`, `13-large-results.spec.ts`, `13-fork.spec.ts`: set
   position 3, keep every assertion, re-express only a toggle position 3 already
   opens as "open at 3, then close and reopen", **asserting the closed state**.
3. A new spec: position 1 on a multi-step turn (machine-checks Done-when 3).
4. A new spec: `chooseDetail(3)` → reload → button 3 still `aria-pressed`.
5. `npm run test:visual`, review, `npm run visual:approve`; changed scenes listed in
   the PR; the narrow-width control scene is an explicit approval item.
6. A human runs a real session at 1/2/3 against the requirements' sample,
   **including a question turn and a failed turn**, recorded in *How this was verified*.

**DoD**: all suites green; visual diff approved; human run recorded.

## Done-when traceability

| Done-when | Test |
|---|---|
| 1 control, 3 positions, less→more, remembered after reload | WU1.4–1.10 · WU5.1–5.9 · WU8.4 |
| 2 monotone over every row **and block** | WU4.5 (defined, anti-vacuity, block-level) · WU2.6 |
| 3 position 1 shape on a real multi-step session | WU4.2 · WU3.8–3.13 · WU8.3 |
| 4 position 2: each reply + one line per step | WU4.3 · WU6.12 |
| 5 position 3: thinking, input, result, per-row model/token/time | WU4.4 · WU6.3, 6.6, 6.8 |
| 6 per-item toggles at every position | WU4.19, 4.22 · WU6.4, 6.13, 6.14, 6.17, 6.18, 6.19 · WU7.9 |
| 7 streaming bound, previous message, settles | WU6.11 · WU7.5, 7.6 |
| 8 questions/approvals/failures/notes/stops at every position | WU4.10 |
| 9 deep link opens exactly that item, level unchanged | WU4.8, 4.9 |
| 10 level change keeps the place; follower stays | WU7.1, 7.2, 7.10 |
| 11 existing browser tests still pass | WU7 fixture default `MOST` (34 mounts untouched) |
| 12 `make check`, browser tests, screenshot check | every WU's DoD · WU8.5 |
| 13 a human ran it at three positions | WU8.6 |

## Risks

| # | Risk | Mitigation |
|---|---|---|
| 1 | Stale heights/guess → scrollbar lies | clear both in `beforeFold`; WU7.4 includes the gap term |
| 2 | A folding row unmounts a focused element | pinned rows always emitted; per-step pins pre-commit; WU7.3 |
| 3 | The ceremony is missed on a path | keyed on the change; WU7.1, 7.2, 7.6, 7.9, 7.13 |
| 4 | A test-only default diverges from production | `MOST` in the fixture signature; `Transcript` default 1 |
| 5 | WU4 breaks `make check` alone | it owns the two test literals and `TurnWorkRow` |
| 6 | `newBelow` regression on live/notice rows | WU4.14 is that regression test |
| 7 | Core 1000 ms budget exceeded | 200 cases, ≤ 40 rows, ≤ 200 chars |
| 8 | Plan claims a file that does not exist | WU4/WU6 create them; ground truth records `ls` |
| 9 | **Accepted operator decision**: one `.turn-work` rule in `app.css` | §0 rebuttal #19 — flagged, not hidden |
| 10 | Position 3 auto-opening results issues a fetch per mounting row | **Filed as a follow-up issue**, not fixed here (round 2 #15). Note the volume in the PR |

## Rollback

View-only and additive: no wire, no backend, `seal.css` untouched, `window.ts`
untouched, `StepResult` untouched. Reverting restores today's transcript. Two
persistent edits revert too: the `.turn-work` rule and the fixture's `level`
parameter. **One behaviour does not revert silently**: a reader who chose a
position keeps it in `sharedStore`, so a rollback leaves the stored key inert —
stated rather than surprising (round 2 #23).

## Commit sequence

One commit per unit: WU1 → WU2 → WU3 → WU4 → WU5 → WU6 → WU7 → WU8. Order matters:
WU2 defines `FoldBundle` before WU4 uses it; WU4 precedes WU6 because WU6 asserts
`dayChange`.
