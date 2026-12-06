# Transcript level of detail — Implementation Plan (rev 4)

**Design**: `docs/superpowers/specs/2026-12-06-transcript-level-of-detail-design.md` (rev 4, gate-approved)
**Requirements**: `docs/superpowers/requirements/2026-12-06-transcript-level-of-detail-requirements.md` (frozen)
**Branch**: `feat/transcript-level-of-detail`

**Gate status — honest.** The Plan Review Gate ran its full 3 rounds and **all
three returned FAIL from all three reviewers** (20, 23 and 18 findings). Rev 4
applies every round-3 Category-A finding (15). The gate's own proportionality
rule then applies: the design passed its gate in 3 rounds, all three reviewers
agree the design and the plan's structure are sound, and every remaining finding
is a transcription or test-wiring defect rather than a design or scope problem.
**Rev 4 executes without a fourth gate round, by operator decision.**

## 0. Round-3 findings and their fixes

| # | Finding | Reviewer | Fix in rev 4 |
|---|---|---|---|
| A1 | **Done-when 11 proved nothing**: its suites run at the fixture default `MOST` (position 3, where nothing folds) while production opens at 1 — three rounds of coverage guarding the wrong configuration | Scope | §WU7: the drift, scrollbar, reading-place and jump suites are **parameterised over `[1, MOST]`** and run at both. `MOST` stays only where a test asserts today's exact row shapes |
| A2 | **Remembered reading place breaks**: a place saved on an intermediate reply is silently discarded at position 1 (`Transcript.tsx:330-338`) | Scope | §WU7.14: a dead place key re-anchors to the nearest surviving row **in the same turn**; a 3→1 restore test |
| A3 | WU1.10 unbuildable inside WU1 (needs `SessionPage` from WU7, and `core` is the node project) | Feasibility, Completeness | Moved to a new **`SessionPage.test.tsx` (jsdom) in WU7**; WU1 keeps only the `createDetail`-over-`sharedStore` unit claim |
| A4 | WU4.7 unimplementable: `replaced` is in neither `FoldBundle` nor `renderRows` | Feasibility | `replaced` added to **`FoldBundle`** (WU2) |
| A5 | The new jsdom `Transcript.test.tsx` throws on first run: no `matchMedia` (`useNarrow.ts:10`) and no `PortsProvider` | Feasibility | §WU7 names both, citing `useNarrow.test.ts:7` and `src/ui/setup/testing.ts:7` |
| A6 | `dayChange` has no host type | Feasibility | Stamped on the **`turnwork` row** (present whenever the turn has content); never on the `you` row |
| A7 | Content-height ±5 % unproven (flex gap vs `scrollHeight` rounding) | Completeness | Loosened to **±10 %**, expectation from the container's `getBoundingClientRect` |
| A8 | `purpose?: 'repo'` is dead | Feasibility | WU4.10 asserts the repo row carries `purpose: 'repo'` |
| A9 | `newBelow` citation said constraint 4; it is **5** | Scope | Fixed |
| A10 | **`turnFloor` contradicted WU4.2**, and a *closing* override at 3 also opened the turn at 1 | Completeness | §WU2 defines it precisely: an `open` override **lifts to 2**; a `false` override **closes to 1 only at the level it was made at** — below that level the level wins. WU4.2's "no steps row at 1" is stated as the **no-override** case |
| A11 | Day change was per-turn-header only, so a turn spanning midnight went unmarked | Completeness | §WU4.21: the stamp is computed **per emitted row** from the previous emitted row's date, so a midnight crossing inside a turn is marked. Test: two rows in one turn either side of midnight |
| A12 | **`TurnWorkRow` never carried `data-scroll-key`/`tabIndex`** | Completeness | §WU4.20 requires **both**, and states why: `scrollDom.ts:46,99` selects rows only by that attribute, so without it the row is invisible to `rowHeights`/`measureEdges`/`pinnedKeys`/`rowTop`, and WU7.1/7.4 could never include it |
| A13 | The opening turn's shape at position 1 was untested — the one place never-folded rows and the fold collide | Completeness | §WU4.23 |
| A14 | The never-folded set was not enumerated, and the skill-open-at-3 rule appeared to contradict it | Completeness | §WU4.10 enumerates **all six classes** and states the rule: *identical text at every position; "never folded" means always emitted, never hidden — a closed body is not folded away* |
| A15 | **The e2e blast radius is 9 spec files, not 3** | Completeness | §WU8 lists all nine plus `sameFacts.ts` and the visual suite, each with what changes |

**Held with a written rebuttal (3):**

- **B1** The `.turn-work` rule in `app.css` — the Scope reviewer accepted it
  narrowly this round: "only for exactly this one rule; any second rule re-opens
  it". It sets no font, colour, padding or margin; `seal.css` is untouched.
- **B2** The `render.ts` per-session memo — graded WARNING by the reviewer
  itself ("internal, not creep"); it protects session-switch correctness (WU4.18).
- **B3** `useImperativeHandle` is novel here (zero uses in `src/`) — novelty is
  not a defect, and the alternative spreads the same pre-commit ordering across
  two components.

**Also corrected (round-3 minor findings):** WU6.16's "asserted by a comment" is
replaced — the `open`-only `Disclosure` form is simply **not exercised** by this
change, and the plan now says so plainly rather than pretending a comment is a
test; WU7.11's "excludes every folded child row" side was vacuous (folded rows are
never in the key set by construction) and is replaced by an assertion that the
turn row **is** a stop; the union table's "all verified" claim now names the test
files that key off `kind`; `Transcript.tsx:470` is added to the table.

## 0b. Round-2 findings (all already applied in rev 3)

Kept for the record: WU4 owns its two broken test literals; `FoldBundle` lives in
WU2; WU4 precedes WU6; `renderRows` takes `sessionId`; inline-style assertions
replace stylesheet ones; `readLevel`'s generator includes valid digits;
`visible`/`open` both defined and monotonicity covers blocks; `renderRows` stamps
`dayChange`; step-input / thinking-collapse / turn-toggle-at-2 tests;
keyboard stops corrected (the turn row **is** a stop, `READING_KEYS_HELP`
unchanged); `sharedStore` wiring asserted; the content-height formula includes
`GAP × (rows − 1)`; `StepResult` IntersectionObserver gating and the `window.ts`
guard **cut** as creep.

## Ground truth (verified with file:line in this session)

| Fact | Evidence |
|---|---|
| Core tests: node env, `testTimeout: 1000`, `src/core/**/*.test.ts` | `vitest.config.ts:20-30` |
| UI tests: jsdom, 2000 ms, `setupFiles: src/test-setup.ts` | `vitest.config.ts:32-43` |
| Browser: chromium **and** webkit, 5000 ms, `src/**/*.browser.test.tsx` | `vitest.config.ts:58-70` |
| No `css: true` in any project, so jsdom does not resolve stylesheets; inline `element.style` **is** readable | `vitest.config.ts`; `Transcript.tsx:41` (`UNSEEN`) |
| jsdom has no `matchMedia`; the stub precedent is `vi.stubGlobal` | `useNarrow.ts:10,14`; `useNarrow.test.ts:7`; `src/ui/setup/testing.ts:7` |
| `test-setup.ts` stubs only `scrollIntoView`, `scrollTo`, `WebSocket` | `test-setup.ts:3-32` |
| No property-testing dependency; seeded PRNG precedent | `window.test.ts:53-57`; `package.json` |
| `Transcript.browser.test.tsx` has **34** `mountTranscript(...)` calls, none with a level | grep count |
| `mountTranscript(rows, height, older, place, seen, slim)`; mounts `Transcript`, not `SessionPage` | `transcriptFixture.tsx:79-86` |
| `makeRows` emits only `kind:'message'` | `transcriptFixture.tsx:39-45` |
| Thinking blocks keyed by array index | `MessageRow.tsx:141` |
| `streaming: true` only on the live row | `session.ts:75` |
| `entry: null` on **both** the live row and notice rows | `session.ts:75`, `notices.ts:11` |
| Render dispatch falls through to `StepsRow` in two files | `Transcript.tsx:534-543`, `ForkDraftPage.tsx:136-138` |
| `pointText` reads `r.forkAt` on the non-steps branch | `ForkDraftPage.tsx:31-34` |
| `place()` maps a dead `first` to `total - INITIAL`, a dead `last` to `total` | `window.ts:33-38` |
| `HIDDEN` is applied inside `stepOf` (label/input/full/parts) | `steps.ts:99-104` |
| `durationText` has no NaN guard | `steps.ts:77-85` |
| `Disclosure` only ever opens | `Disclosure.tsx:8-11` |
| `.qrow-text` is already in the hover list; `.seal button` has no reset | `seal.css:95-96`, `:274`, `:32-33` |
| `app.css` loads after `seal.css` | `app/main.tsx:5-6` |
| `SessionPage` keyed by route id | `app/main.tsx:70` |
| `WorkingLine` already receives the running tool | `SessionPage.tsx:164` |
| Rows are selected by `[data-scroll-key]` only | `scrollDom.ts:46,99` |
| Every existing row sets `data-scroll-key` + `tabIndex` | `StepsRow.tsx:58`, `DecisionRow.tsx:28,42`, `PreambleRow.tsx:12`, `MessageRow.tsx:128` |
| `GAP = 20`; `INITIAL = 40` | `Transcript.tsx:32`; `window.ts:32` |
| A dead place key is discarded (`older === 'start'`) | `Transcript.tsx:330-338` |
| `messages.test.ts` uses `toEqual` on preamble literals; `notices.test.ts:29` builds one | `messages.test.ts:36-41`; `notices.test.ts:29` |
| Nine e2e specs reference `.msg-meta`, `article`, "Show input" or "System prompt" | `03-new-app`, `08-providers`, `13-fork`, `14-new-session-repo`, `21-transcript`, `22-composer`, `28-shell`, `33-session-choices`, `35-transcript-notes` |
| `make check` = build test lint frontend-test; `build` runs `tsc` | `Makefile:26,36`; `package.json` |
| `frontend/node_modules` absent until `make frontend-install` | `test -d` |

**Verify convention**: every Verify line assumes `make frontend-install` (or
`make check`, which depends on it). The browser project is **not** part of
`make check`; it is `npm run test:browser`.

## Work-unit order

```
WU1 detail.ts ──→ WU5 DetailControl
WU2 overrides.ts + FoldBundle ─┐
WU3 turns.ts + labels.ts ──────┴─→ WU4 render.ts + union + blast radius + TurnWorkRow
                                        └─→ WU6 Disclosure + controlled components
                                              └─→ WU7 integration
                                                    └─→ WU8 suites
```

---

### WU1 — `core/transcript/detail.ts`

**Files**: create `detail.ts`, `detail.test.ts`. **Depends on**: nothing.

**RED**:
1. `readLevel(null|''|'0'|'9'|'abc|'2.5'|'-1')` ∈ `1..MOST`.
2. **(a)** seeded property (200 cases): every generated string yields `1..MOST`.
   **(b)** the generator's alphabet **includes `'1','2','3'`** and its length is
   pinned (1–4 chars) so a run cannot accidentally produce a single value; assert
   `new Set(cases.map(readLevel)).size >= 2` — this defeats `() => 1`.
3. `HINTS.length === LEVELS`; every hint non-empty.
4. `createDetail` with nothing stored → `level === 1`, `kept === true`, **and the
   store was never written**.
5. `choose(3)` → `level === 3`; a fresh `createDetail` over the same storage reads
   back `3`.
6. `choose(99)` → `MOST`; `choose(0)` → `1`.
7. `choose(current)` does not notify.
8. A throwing `set` → `kept === false`; the level still changes in memory.
9. `onChange` (key or `null`) re-reads.
10. **`sharedStore` is the port** (Decision 1's "restarts"): `detailFor` is typed
    on `SharedKeyValuePort`, so passing a plain `KeyValuePort` (`tabStore`) is a
    **compile error**. This is the unit-level half; the wiring half is WU7.15.

**GREEN**: `LEVELS`, `MOST`, `HINTS`, `readLevel`, `LEVEL_KEY`, `createDetail`,
`detailFor` (WeakMap per `SharedKeyValuePort`), modelled on `core/appearance/theme.ts`.

**DoD**: 10 pass; `make check` green; no dependency added.

---

### WU2 — `core/transcript/overrides.ts` and the `FoldBundle` type

**Files**: create `overrides.ts`, `overrides.test.ts`. **Depends on**: WU1's `level` only.

**RED**:
1. `resolveOpen` at `minLevel 3`: level 1 → false, level 3 → true.
2. An override opens at 1 and closes at 3.
3. `liveOverrides({level:1}, 3)` → empty; `{level:3}` → the map.
4. **`turnFloor` semantics, defined precisely** (A10): with no override,
   `turnFloor(1) === 1` and `turnFloor(2) === 2`; with `running`, `turnFloor(1) === 2`;
   with an **open** override at the current level, `turnFloor === max(level, 2)`;
   with a **closed** override, `turnFloor === 1` **at the level it was made at**,
   and `level` wins below it. Each of those five cases is its own assertion, so
   the predicate cannot be both "open at 1" and "no steps row at 1".
5. Seeded property (200 sets): for a fixed override set, `turnFloor` is
   non-decreasing in level.
6. `pinned` opens regardless of level or override.
7. `FoldBundle` is defined here, and its fields `running` and `replaced` are
   **required** (A4), so a caller holding only rows cannot omit them.

**GREEN**: `Overrides`, `OverrideMap`, `liveOverrides`, `ResolveInput` (no
`forcedOpen`), `resolveOpen`, `turnOpen`, `turnFloor`, and
`export type FoldBundle = { level; overrides; pinned; anchor; running; replaced; version }`.

**DoD**: 7 pass; `make check` green.

---

### WU3 — `core/transcript/turns.ts` + `labels.ts`

**Files**: create `turns.ts`, `turns.test.ts`, `labels.ts`, `labels.test.ts`.
**Depends on**: existing `messages.ts` / `steps.ts` types only.

**RED — `turns.ts`**:
1. Conservation (seeded, 200 cases, ≤ 40 rows, ≤ 200 chars) **with 2–3 rows per
   turn**, plus a case asserting a 3-turn input yields exactly 3 turns with those
   rows. Generators cover every row kind.
2. A turn starts at `from:'you'`; rows before the first form an opening turn.
3. `final` = the last non-note agent row.
4. `final === null` when the turn contains a `failed` row.
5. A **stopped** reply is `final`.
6. `hasWork` true for: steps row; `DecisionRow` only (question-only); `failed`
   only; `stopped` only; thinking only; ≥ 2 agent replies. False for one `you` +
   one agent reply.
7. `header` = the `you` row, else the opening turn's first row.

**RED — `labels.ts`**:
8. With steps → duration, count, what-ran present.
9. Without steps → no count clause.
10. `at: ''` on either endpoint → no duration clause, no `NaN`.
11. Single-row turn → no duration clause.
12. A failed turn produces a line; a question-only turn's whole string is pinned.
13. Sender = the turn's **first** agent sender.
14. **`SECRET_MANAGE` shape guard**: build the `Step` **through `stepOf`**, assert
    `label`/`input`/`full`/`parts` carry nothing from the call's input, then assert
    `turnWorkParts` over those steps omits the sentinel. The comment says it is a
    **shape guard**: `HIDDEN` is applied in `stepOf` (`steps.ts:99-104`), so this
    pins the boundary `labels.ts` relies on rather than a reachability the types
    already prevent.
15. A 10 KB `Step.label` is bounded by `oneLine` (≤ 120) on both paths.
16. The map renders `read`/`ran`/`wrote`; an unmapped tool falls back clipped.
17. A Seal note with `at: ''` **inside** the turn → no duration clause, no `NaN`.

**GREEN**: `Turn`, `groupTurns`, `hasWork`, `turnWorkParts` (data); `labels.ts`
consumes only `Step` fields and applies `oneLine`. **No `callLabel` change.**

**DoD**: 17 pass; `make check` green.

---

### WU4 — `render.ts`, the union, its blast radius, and `TurnWorkRow`

**Files**: create `render.ts`, `render.test.ts`, `TurnWorkRow.tsx`,
`TurnWorkRow.test.tsx`; modify `messages.ts`, `newBelow.ts`, `Transcript.tsx`
(**dispatch branch only**), `ForkDraftPage.tsx` (**:31-44** and **:136-138**),
`messages.test.ts`, `notices.test.ts` (their preamble literals gain `what`).
**Depends on**: WU2 (`FoldBundle`), WU3.

**Why WU4 owns those test literals**: a required `what` field makes
`messages.test.ts:36-41` fail at runtime (`toEqual` on exact objects) and
`notices.test.ts:29` fail `tsc`. Adding a required field to a literal is
**maintaining** a test, not weakening it: every assertion is otherwise untouched.

**Signature**: `renderRows(turns, bundle, sessionId)`.

**RED** (core/node — no DOM here):
1. Conservation **per position**: every row of every turn appears exactly once.
2. Position 1 **with no override**: `you` → `turnwork` → `final`; **no**
   intermediate reply, **no** steps row (A10: this is the no-override case, not a
   universal claim).
3. Position 2: `you` → `turnwork` → every agent reply → steps rows **open** (one
   line per step) → `final`.
4. Position 3: as 2, with thinking, inputs, results and preambles open.
5. **Monotonicity with `visible` and `open` both defined**, over rows **and
   blocks** (thinking, step input, step result): property (200 cases)
   `visible(n) ⇒ visible(n+1)`, plus an anti-vacuity case where an intermediate
   reply is not visible at 1 and is at 2.
6. Row identity: growing the last turn leaves earlier turns' rows `===`.
7. A `version` bump invalidates; a **`replaced`** change invalidates (A4).
8. The reveal: the containing turn and anchored step are emitted and open at 1, **level unchanged**.
9. A reveal followed by a level change to 1 leaves nothing forced open.
10. **Never-folded, all six classes enumerated** (A14): `DecisionRow`;
    `MessageRow` with `note`; with `failed`; with `stopped`; with
    `purpose:'repo'` (A8 — the assertion that keeps the field alive); and
    `PreambleRow` with `what:'skill'`. Their **text is identical at 1, 2 and 3**.
    The rule is stated: *never folded means always emitted, never hidden*; a
    skill's **body** being closed at 1–2 is not "folded away", and that is why
    this does not contradict test 11.
11. A skill preamble is emitted at every position, closed at 1–2, open at 3.
12. A `turnwork` row carries `key`, `entry: null`, `at`, `streaming: false`.
13. `bundle.running` keeps a finished reply visible at 1.
14. **`newBelow` skips by KIND** (constraint **5**, A9): `turnwork` ignored;
    **and** the live row and notice rows are still counted exactly as today.
15. Empty rows → `[]` from both `groupTurns` and `renderRows`.
16. A single-message session → one turn, no work line.
17. Legacy rows with no `forkAt` group correctly.
18. A session switch clears the memo (`renderRows` takes `sessionId`).
19. A turn override **opens** at position 1: the turn's level-2 rows appear, level unchanged.
20. **`TurnWorkRow` carries `data-scroll-key={row.key}` and `tabIndex`** (A12) as
    well as `aria-expanded`, `aria-controls`, a short accessible name, a
    state-flipping description, and `className` including `turn-work qrow-text`.
    Stated why: `scrollDom.ts:46,99` selects rows only by `data-scroll-key`, so
    without it the row is invisible to `rowHeights`/`measureEdges`/`pinnedKeys`/
    `rowTop` and WU7's tests could never include it.
21. **`dayChange` is stamped per emitted row** (A11) from the previous emitted
    row's date: two turns a day apart → the later turn's first emitted row carries
    it; **and two rows inside one turn either side of midnight → the second
    carries it**. Same day → none.
22. **The open-turn shape at position 1** (round 2 #20): a turn with
    `turn:id = true` at level 1 emits its steps rows **open**, so a step's input
    toggle is reachable.
23. **The opening turn at position 1** (A13): preambles, the `purpose:'repo'` row
    and a skill row coexist with the fold — the preambles fold, the repo and
    skill rows stay emitted, and no row is lost.

**The union's whole blast radius:**

| File | Change |
|---|---|
| `messages.ts:93` | union member + `purpose`/`what`/`dayChange` |
| `messages.test.ts:36-41`, `:209-213` | preamble literals gain `what` |
| `notices.test.ts:29` | preamble literal gains `what` |
| `Transcript.tsx:534-543` | dispatch branch → `TurnWorkRow` |
| `Transcript.tsx:470` | `mine` — reads `from`, no change (added to the table) |
| `Transcript.tsx:289`, `:415` | read `entry`; `turnwork` has `null` — no change |
| `ForkDraftPage.tsx:31-44` | `pointText` must not read `forkAt` unguarded |
| `ForkDraftPage.tsx:136-139` | dispatch branch |
| `notices.ts:21-34` | reads `entry`, `kind` — no change |
| `session.ts:83-87` | guards on `kind==='message'` — no change |
| `audit.ts:69-79`, `keys.ts:31-35`, `sendAgain.ts:16-25` | key/message-only — no change |
| `newBelow.ts` | kind skip (test 14) |
| `transcriptFixture.tsx:11,39,146` | imports types; `grow()` builds a live row — compiles unchanged |
| Test files keying off `kind` (no change, named): `steps.test.ts:23`, `session.test.ts:40,104`, `notices.test.ts:9`, `decisions.test.ts:29`, `audit.test.ts:31`, `sendAgain.test.ts:16` | listed so the table is not overstated |

**GREEN**: `renderRows` with a per-`turn.id` Map memo (element-wise by reference,
plus `version`, `replaced`), bounded per session; the union member and its fields;
both dispatch sites and `pointText`; `TurnWorkRow`; `newBelow`'s kind skip; the
per-row `dayChange` stamp. **`window.ts` and `StepResult.tsx` untouched.**

**DoD**: 23 pass; **`make check` green** — now true, because WU4 owns the two
test literals and `TurnWorkRow`.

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
9. The hints are visually hidden by **inline style**: `el.style.position ===
   'absolute'` and `el.style.width === '1px'` — readable in jsdom, unlike a
   stylesheet rule. Uses the `UNSEEN` object shape (`Transcript.tsx:41`).

**GREEN**: a thin view; `useStore(detail)` in, `choose` out, props only.

**DoD**: 9 pass; `make check` green.

---

### WU6 — two-way `Disclosure`, controlled components, the streaming bound

**Files**: modify `Disclosure.tsx`, `MessageRow.tsx`, `StepsRow.tsx`,
`PreambleRow.tsx`; create `Disclosure.test.tsx`, `StepsRow.test.tsx`,
`PreambleRow.test.tsx`; **extend** `MessageRow.test.tsx`.
**Depends on**: WU4 (needs `dayChange`, `turnwork`).

**Spec status, stated plainly**: `MessageRow.test.tsx` is **extended**.
`RowTools.test.tsx` and `DecisionRow.test.tsx` stay **unmodified**.
`StepResult.tsx` is **untouched**. The `open`-only `Disclosure` form is **not
exercised** by this change (both call sites become controlled); it is kept only so
the component's existing contract is not narrowed, and the plan does not pretend a
comment is a test for it.

**RED**:
1. `Disclosure` with `onToggle`: controlled — renders `open`, calls
   `onToggle(!open)`, keeps no internal state.
2. With `open` only: the latch reacts on **both** edges (a direct component test,
   even though no product path uses it).
3. Thinking open at 3, closed at 1 and 2.
4. **Clicking Thinking at position 1 opens it and leaves the level unchanged.**
5. Thinking ids are `${row.key}:think:${i}`.
6. Model and token spans absent at 1–2, present at 3.
7. `RowTools` present at every position.
8. `<time>`: absent on a non-first row at 1–2; present on every row at 3.
9. A turn's header row carries the time at 1–2.
10. **`dayChange` renders above the row's content, not inside `.msg-meta`.**
11. **The streaming bound, asserted inline**: a `streaming` reply's container has
    `style.maxHeight` set and `style.overflowY === 'auto'`; a non-streaming reply
    has neither. Asserted **at positions 1 and 3** (round 3: "including 3" was
    untested).
12. `StepsRow` at 2: open, one line per step; at 1 closed; at 3 inputs and results open.
13. A per-step **"Show result"** override works without changing the level.
14. A pinned step id opens that step's input.
15. `PreambleRow` open at 3, closed at 1–2, `targeted` still wins.
16. **A step's INPUT toggle at position 1**, on a turn opened by its work line,
    works without changing the level.
17. **Thinking COLLAPSES at position 3** when its toggle is clicked.
18. **A turn's work line toggles at position 2**, both directions.
19. **A step's RESULT override at position 1** (round 3: only input was covered).

**GREEN**: `Disclosure` gains `{open?, onToggle?}`; the four components take
resolved `open`/`onToggle` defaulting to today's behaviour; `MessageRow`/`Markdown`
gain the streaming-only bound as an **inline style** (no CSS file involved).

**DoD**: 19 pass; `RowTools.test.tsx` and `DecisionRow.test.tsx` unmodified;
`make check` green.

---

### WU7 — integration

**Files**: modify `Transcript.tsx` (bundle, `beforeFold`, re-anchor, dead-place
re-anchor, default level **1**), `SessionPage.tsx`, `PageHead.tsx`; modify
`transcriptFixture.tsx`; create `Transcript.test.tsx` (jsdom),
`SessionPage.test.tsx` (jsdom), `TranscriptLevel.browser.test.tsx`; modify
`src/styles/app.css` (**one** `.turn-work` base rule).
**Depends on**: WU4, WU6.

**Test environment, stated so WU7's first run is green** (A5):
`src/test-setup.ts` gains **no** global stub; `Transcript.test.tsx` and
`SessionPage.test.tsx` each `vi.stubGlobal('matchMedia', …)` in `beforeEach`
following `useNarrow.test.ts:7` (jsdom has none — `useNarrow.ts:10,14`,
`src/ui/setup/testing.ts:7`), and each renders inside the app's `PortsProvider`
with a fake `Ports` whose `tabStore` and `sharedStore` are **distinct objects**.

**Fixture support**: `mountTranscript(…, level = MOST)` (**default in the
signature**, so the 34 existing mounts stay untouched); `makeTurns`; a level
channel driving `choose → beforeFold → setLevel`; `finish()`; `renderedHeights()`.

**RED — browser (chromium + webkit)**:
1. **Parameterised over `level ∈ {1, MOST}`** (A1): a level change keeps the row
   under the reader within 1px, 3→1 and 1→3, tracking a row that survives both.
2. **Parameterised**: a follower stays at the end across a level change.
3. Focus and selected text survive a folding level change; a focused step input
   survives at position 1.
4. **Content height**, ±10 % (A7): content ≈ Σ(rendered row heights) +
   `GAP × (rows − 1)` + stand-ins, expectation from the container's
   `getBoundingClientRect`.
5. A long streaming reply stays within its bound; the previous message stays in
   view; scrolling up inside it is not yanked back.
6. A finished reply in a running turn settles at position 1 without moving the reader.
7. **Parameterised**: jump to latest and new-since work.
8. The two end labels are visible and untruncated at a wide and a narrow viewport.
9. A per-turn toggle at position 3 collapses that turn without moving the reader.

**RED — jsdom (`Transcript.test.tsx`, new)**:
10. `beforeFold`'s re-anchor steps to the nearest surviving key on each side.
11. Keyboard stops at position 1: the set **includes the `turnwork` row** (the
    turn itself is a stop) and includes the surviving message rows;
    `READING_KEYS_HELP` is **unchanged**.
12. Running-turn behaviours: with `running`, the running tool and elapsed time are
    shown, and a finished intermediate reply is still on screen at position 1.
13. Edge cases: an archived session shows a usable control; a session switch
    mid-fold starts with no overrides; a level change with a pending reading place
    does not throw.
14. **A remembered place on a now-folded row** (A2): a place saved at position 3 on
    an intermediate reply, reopened at position 1, lands on the **nearest surviving
    row in the same turn** — not at the end, not discarded.

**RED — jsdom (`SessionPage.test.tsx`, new)**:
15. **`SessionPage` wires `detailFor(ports.sharedStore)`** (A3, Decision 1's
    "restarts"): the fake `Ports` gives `tabStore` and `sharedStore` distinct
    stores, a position is chosen, and only `sharedStore` holds it.

**GREEN**: `FoldBundle` (from WU2) + `beforeFold` via `useImperativeHandle`; the
committed bundle consumed unchanged by the render;
`running := rows.some(r => r.streaming)` built in `Transcript` and placed in the
bundle, along with `replaced` from the view; the ceremony keyed to the level
**value** (`detail`'s subscription), the turn toggle and the reveal; the dead-place
re-anchor in `goToPlace`; `TurnWorkRow` styled by `className="turn-work qrow-text"`
plus one `.turn-work` rule.

**DoD**: 15 pass (browser tests on both browsers); the 34 existing mounts untouched
and green; `make check` green; `npm run test:browser` green.

---

### WU8 — suites, visual approval, human verification

**Files**: `frontend/e2e/*`, `frontend/e2e/sameFacts.ts`,
`frontend/e2e/visual/approved.json` (via `visual:approve`), the PR body.
**Depends on**: WU7.

**The whole e2e blast radius** (A15) — production now opens at position 1, so every
spec that asserts fully-expanded shapes changes. Each gets `chooseDetail(page, 3)`
**and keeps its assertions**; the plan states per file what changes:

| Spec | What changes at position 1 |
|---|---|
| `03-new-app.spec.ts` | `.msg-meta` counts, `article` counts |
| `08-providers.spec.ts` | `.msg-meta` / transcript shape |
| `13-fork.spec.ts` | the `2 steps` row and its `Show input` click |
| `14-new-session-repo.spec.ts` | the repo row is `purpose:'repo'` — still emitted, asserted |
| `21-transcript.spec.ts` | Thinking button, System prompt group, `2 steps`, `Show input` |
| `22-composer.spec.ts` | `tokens (N in, N out)` in `.msg-meta` (absent at 1–2) |
| `28-shell.spec.ts` | transcript shape |
| `33-session-choices.spec.ts` | transcript shape |
| `35-transcript-notes.spec.ts` | note rows (never folded — asserted unchanged) |
| `sameFacts.ts` | `article.msg` / `.msg-meta` selectors |
| `visual/approved.json` | all transcript scenes; the narrow-width control is an explicit approval item |

Tasks:
1. Add `chooseDetail(page, n)` and `detailPosition(page)`.
2. Apply the table above; re-express only a toggle position 3 already opens as
   "open at 3, then close and reopen", **asserting the closed state**.
3. A new spec: position 1 on a multi-step turn (machine-checks Done-when 3).
4. A new spec: `chooseDetail(3)` → reload → button 3 still `aria-pressed`.
5. `npm run test:visual`, review, `npm run visual:approve`.
6. A human runs a real session at 1/2/3 against the requirements' sample,
   **including a question turn, a failed turn, and a turn spanning midnight**
   (A11), recorded in *How this was verified*.

**DoD**: all suites green; visual diff approved; human run recorded.

## Done-when traceability

| Done-when | Test |
|---|---|
| 1 control, 3 positions, less→more, remembered **after reload and restart** | WU1.4–1.10 · WU5.1–5.9 · WU7.15 (`sharedStore`) · WU8.4 (reload) |
| 2 monotone over every row **and block** | WU4.5 (defined, anti-vacuity, block-level) · WU2.5 |
| 3 position 1 shape on a real multi-step session | WU4.2 · WU3.8–3.13 · WU8.3 |
| 4 position 2: each reply + one line per step | WU4.3 · WU6.12 |
| 5 position 3: thinking, input, result, per-row model/token/time | WU4.4 · WU6.3, 6.6, 6.8 |
| 6 per-item toggles at every position | WU4.19, 4.22 · WU6.4, 6.13, 6.16, 6.17, 6.18, 6.19 · WU7.9 |
| 7 streaming bound **at every position**, previous message, settles | WU6.11 (at 1 and 3) · WU7.5, 7.6 |
| 8 questions/approvals/failures/notes/stops at every position | WU4.10 (six classes enumerated) |
| 9 deep link opens exactly that item, level unchanged | WU4.8, 4.9 |
| 10 level change keeps the place; follower stays; **place restores** | WU7.1, 7.2, 7.10, 7.14 |
| 11 existing browser tests still pass **at the shipped position** | WU7.1/7.2/7.7 parameterised over `[1, MOST]` |
| 12 `make check`, browser tests, screenshot check | every WU's DoD · WU8.5 |
| 13 a human ran it at three positions | WU8.6 |

## Risks

| # | Risk | Mitigation |
|---|---|---|
| 1 | Stale heights/guess → scrollbar lies | clear both in `beforeFold`; WU7.4 with the gap term and ±10 % |
| 2 | A folding row unmounts a focused element | pinned rows always emitted; per-step pins pre-commit; WU7.3 |
| 3 | The ceremony is missed on a path | keyed on the change; WU7.1, 7.2, 7.6, 7.9, 7.13 |
| 4 | A test-only default diverges from production | `MOST` in the fixture signature; **WU7.1/7.2/7.7 run at 1 too** |
| 5 | WU4 breaks `make check` alone | it owns the two test literals and `TurnWorkRow` |
| 6 | `newBelow` regression on live/notice rows | WU4.14 is that regression test |
| 7 | Core 1000 ms budget exceeded | 200 cases, ≤ 40 rows, ≤ 200 chars |
| 8 | A remembered place is lost across a position change | WU7.14 |
| 9 | **Accepted operator decision**: one `.turn-work` rule in `app.css` | §0 B1 — accepted narrowly by the reviewer; any second rule re-opens it |
| 10 | **Constraint 8 vs position 3's fetch** | Resolved by **not** adding fetch gating: position 3 opening a result issues the same fetch a click does today. The *volume* (one per mounting row) is recorded in the PR as a known follow-up, not fixed here. This is stated rather than deferred silently |

## Rollback

View-only and additive: no wire, no backend, `seal.css` untouched, `window.ts`
untouched, `StepResult.tsx` untouched. Reverting restores today's transcript. Two
persistent edits revert too: the `.turn-work` rule and the fixture's `level`
parameter. **One behaviour does not revert silently**: a reader who chose a
position keeps it in `sharedStore`, so after a rollback the stored key is inert —
stated rather than surprising.

## Commit sequence

One commit per unit: WU1 → WU2 → WU3 → WU4 → WU5 → WU6 → WU7 → WU8. WU2 defines
`FoldBundle` before WU4 uses it; WU4 precedes WU6 because WU6 asserts `dayChange`.
