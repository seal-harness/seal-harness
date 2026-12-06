# Transcript level of detail — Implementation Plan (rev 2)

**Design**: `docs/superpowers/specs/2026-12-06-transcript-level-of-detail-design.md` (rev 4, gate-approved)
**Requirements**: `docs/superpowers/requirements/2026-12-06-transcript-level-of-detail-requirements.md` (frozen)
**Branch**: `feat/transcript-level-of-detail`
**Gate**: Plan Review Gate round 2 of 3. Round 1 returned FAIL from all three
reviewers (20 findings); every one is addressed below or explicitly rebutted.

TDD throughout: every work unit starts with a failing test, then the minimal
implementation, then a commit. `make check` is green at the end of every unit.
Tests are never weakened, deleted or skipped.

## 0. What changed in plan rev 2

Round 1 found **20 findings** across the three reviewers. The design survived
its own gate; the plan mis-transcribed it. Every change is a correction of that
transcription.

| # | Round-1 finding | Reviewer | Resolution |
|---|---|---|---|
| 1 | WU4.14 `entry === null` also matches the **live row** (`session.ts:75`) and **notice rows** (`notices.ts:11`) → drops `mark.live`, so a growing reply counts as new | Completeness | §WU4.14 → skip by **kind `turnwork`**, never by `entry === null` |
| 2 | WU3.14 `SECRET_MANAGE` test is unconstructible: the `HIDDEN` gate is already in `stepOf` (`steps.ts:99-104`), so a `Step` can never carry the sentinel | Feasibility | Rewritten as a **`Step`-shape** assertion (§WU3.14) |
| 3 | `callLabel`'s `HIDDEN` guard is creep — unreachable by this feature | Scope | **Cut** |
| 4 | Three spec files WU6 claimed exist do not (`StepsRow`, `PreambleRow`, `StepResult`) | Feasibility | §WU6 creates them, and names only the two that exist (`MessageRow`, `RowTools`, `DecisionRow`) |
| 5 | WU4 scoped `ForkDraftPage.tsx` to "dispatch branch only", but `:31-34` (`pointText`) is the `TS2339` site — WU4 could not pass `make check` | Feasibility | §WU4 owns `:31-44` **and** `:136-138`; `make check` green is the unit's DoD |
| 6 | WU4.12 asserted `.msg-meta` placement in the `core` (node) project, where there is no DOM | Feasibility | Moved to **WU6** (jsdom): `.msg-meta` lives in `MessageRow.tsx:119,131` |
| 7 | `running` never reaches `renderRows` | Feasibility | §WU2/§WU4 — `running` is a **`FoldBundle` field**; all row-shaping functions take the bundle |
| 8 | WU4.5 monotonicity vacuous ("every row emitted" ⇒ trivially monotone) | Completeness | `visible` **defined** as *open* (§WU4.5); conservation is **per position** |
| 9 | Done-when 2's "every row kind" absent from WU4.5 | Completeness | §WU4.5 names the generator's row-kind coverage |
| 10 | Done-when 6's turn toggle tested only as a collapse at position 3 | Completeness, Scope | §WU4.16 (opening at 1, level unchanged) **and** §WU7.10 (collapse at 3) |
| 11 | WU7.4 content-height test tautological (stand-ins from the same map) | Completeness | §WU7.4 now reads the **rendered** `[data-scroll-key]` heights, not `heights` |
| 12 | `READING_KEYS_HELP` unmapped | Completeness | §WU7.12 updates `keys.ts:26-27` and asserts folded rows are non-stops |
| 13 | Running-turn behaviours unmapped (running tool + elapsed; mid-turn finished reply persists) | Completeness | §WU7.13 — `WorkingLine` already receives `tool` (`SessionPage.tsx:164`); new test |
| 14 | Edge cases absent: empty, one-message, legacy/no-`forkAt`, archived, session-switch memo clear, pending reading place | Completeness | §WU4.17–4.20, §WU7.14 |
| 15 | Consumer list omitted 4 importers + 2 test files | Completeness | §WU4's consumer table extended |
| 16 | WU6.12/13 contradict: a global stub cannot also be absent | Feasibility | §WU6.12 deletes the global stub **around** the test (`vi.stubGlobal`/`unstubAllGlobals`) |
| 17 | WU1.2's property is satisfied by `() => 1` | Completeness | §WU1.2 splits: the property **and** a separate distribution assertion |
| 18 | WU3.1 conservation passes for a degenerate single-turn group | Completeness | §WU3.1 adds a multi-turn case assertion |
| 19 | WU5 hints: "never permanently on screen" unasserted | Completeness | §WU5.9 asserts the computed style hides them |
| 20 | `window.ts` scoped conditionally, with a conditional RED test | Scope | §WU4.15 is **unconditional**; `window.ts` is in WU4's files |
| 21 | `IntersectionObserver` semaphore + queued-drop are creep | Scope | **Removed.** Only the feature-detect eager fallback stays (§WU6.12), because without it position 3 issues a fetch per mounting row |
| 22 | Done-when 7's bounded window assigned to no file | Scope | §WU6 owns it: a `Markdown`/`MessageRow` streaming-only bound |
| 23 | Timestamp at a turn's start untested | Scope | §WU6.15 |
| 24 | `frontend/node_modules` absent; Verify lines need install | Feasibility | §Verify conventions |

**Rebuttals** (documented, not silently dropped): none — every round-1 finding was
either correct or a judgement call resolved in the reviewer's favour, except the
retention of the `IntersectionObserver` **fallback** alone (#21), which is kept
because it is the difference between one fetch and one fetch per mounting row.

## Ground truth (verified with file:line in this session)

| Fact | Evidence |
|---|---|
| Core tests: node env, `testTimeout: 1000`, `include: src/core/**/*.test.ts` | `vitest.config.ts:20-30` |
| UI tests: jsdom, 2000 ms, `setupFiles: src/test-setup.ts` | `vitest.config.ts:32-43` |
| Browser tests: chromium **and** webkit, 5000 ms, `src/**/*.browser.test.tsx` | `vitest.config.ts:58-70` |
| `test-setup.ts` stubs `scrollIntoView`, `scrollTo`, `WebSocket` — **no** `IntersectionObserver` | `test-setup.ts:3-32` |
| No property-testing dependency; hand-rolled seeded PRNG precedent | `window.test.ts:53-57`; `package.json` |
| `Transcript.browser.test.tsx` has **34** `mountTranscript(...)` calls, none with a level | grep count |
| `mountTranscript(rows, height, older, place, seen, slim)`; mounts `Transcript`, not `SessionPage` | `transcriptFixture.tsx:79-86` |
| `makeRows` emits only `kind:'message'` | `transcriptFixture.tsx:39-45` |
| Thinking blocks keyed by array index | `MessageRow.tsx:141` |
| `streaming: true` only on the live row | `session.ts:75` |
| `TranscriptView` = `{phase, rows, older, gap, replaced}` — no `running` | `session.ts:27-33` |
| `entry: null` on **both** the live row and notice rows | `session.ts:75`, `notices.ts:11` |
| Render dispatch falls through to `StepsRow` in two files | `Transcript.tsx:534-543`, `ForkDraftPage.tsx:136-138` |
| `pointText` reads `r.forkAt` on the non-steps branch | `ForkDraftPage.tsx:31-34` |
| `place()` maps a dead `first` to `total - INITIAL`, a dead `last` to `total` | `window.ts:33-38` |
| `HIDDEN` applied inside `stepOf` (label/input/full/parts) | `steps.ts:99-104` |
| `durationText` has no NaN guard; `stepsRow` filters `Number.isNaN` | `steps.ts:77-85`, `:118` |
| `Disclosure` only ever opens | `Disclosure.tsx:8-11` |
| `.qrow-text` is already in the hover state list; `.seal button` has no reset | `seal.css:95-96`, `:274`, `:32-33` |
| `app.css` loads after `seal.css` | `app/main.tsx:5-6` |
| `SessionPage` keyed by route id | `app/main.tsx:70` |
| `WorkingLine` already receives the running tool | `SessionPage.tsx:164` |
| `READING_KEYS_HELP` says "move between messages" | `keys.ts:26-27` |
| Existing specs in `ui/session`: `MessageRow`, `RowTools`, `DecisionRow` (**no** `StepsRow`/`PreambleRow`/`StepResult`/`Disclosure`) | `ls` |
| No `max-height`/`overflow-y` on the streaming reply today | grep over `Markdown.tsx`, `MessageRow.tsx` |
| No `chooseDetail` in e2e; `make check` = build test lint frontend-test | grep; `Makefile` |
| `frontend/node_modules` absent until `make frontend-install` | `test -d` |

**Verify convention**: every unit's Verify line assumes the dev shell has run
`make frontend-install` (or `make check`, which depends on it). Stated once here
rather than repeated.

## Work units

Order: WU1 → WU2 → WU3 → WU5 → WU6 → WU4 → WU7 → WU8.
(WU1 before WU5; WU4 after WU2+WU3; WU7 after WU4+WU6. WU2, WU3, WU6 are
parallel-capable.)

---

### WU1 — `core/transcript/detail.ts`

**Files**: create `detail.ts`, `detail.test.ts`. **Depends on**: nothing.

**RED**:
1. `readLevel(null|''|'0'|'9'|'abc'|'2.5'|'-1')` ∈ `1..MOST`.
2. **Two separate assertions, so neither is vacuous:**
   (a) seeded property (200 cases, strings ≤ 32 chars): `1 ≤ readLevel(x) ≤ MOST`;
   (b) **distribution**: over the same generator, `readLevel` returns more than
   one distinct value (so `() => 1` fails).
3. `HINTS.length === LEVELS`; every hint is non-empty.
4. `createDetail` with nothing stored → `level === 1`, `kept === true`, **and the
   store was never written**.
5. `choose(3)` → `level === 3`; a fresh `createDetail` over the same storage reads
   back `3`.
6. `choose(99)` → `MOST`; `choose(0)` → `1`.
7. `choose(current)` does not notify subscribers.
8. A throwing `set` → `kept === false`, level still changes in memory.
9. `onChange` (key or `null`) re-reads.

**GREEN**: `LEVELS`, `MOST`, `HINTS`, `readLevel`, `LEVEL_KEY`, `createDetail`,
`detailFor` (WeakMap per storage), modelled on `core/appearance/theme.ts`.

**DoD**: 9 pass; `make check` green; no dependency added.

---

### WU2 — `core/transcript/overrides.ts`

**Files**: create `overrides.ts`, `overrides.test.ts`. **Depends on**: nothing.

**RED**:
1. `resolveOpen` at `minLevel 3`: `level 1` → false, `level 3` → true.
2. An override opens at 1 and closes at 3.
3. `liveOverrides({level:1}, 3)` → empty (stale map inert).
4. `liveOverrides({level:3}, 3)` → the map.
5. `turnFloor(1, {}, id, running=false)` → 1; with `running=true` → 2.
6. `turnFloor(3, {'turn:'+id: false}, id, false)` → 1.
7. Seeded property (200 override sets): for a **fixed** override set,
   `turnFloor(n) ≤ turnFloor(n+1)`.
8. `pinned` opens regardless of level or override.
9. **`running` is a `FoldBundle` field, not on the row**: `turnFloor` takes it as a
   parameter, so a caller that has only rows cannot silently pass `false`
   (type-level: no default).

**GREEN**: `Overrides`, `OverrideMap`, `liveOverrides`, `ResolveInput` (**no
`forcedOpen`**), `resolveOpen`, `turnOpen`, `turnFloor`.

**DoD**: 9 pass; `make check` green.

---

### WU3 — `core/transcript/turns.ts` + `labels.ts`

**Files**: create `turns.ts`, `turns.test.ts`, `labels.ts`, `labels.test.ts`.
**Depends on**: existing `messages.ts` / `steps.ts` types only.

**RED — `turns.ts`**:
1. Conservation (seeded property, 200 cases, ≤ 40 rows, texts ≤ 200 chars):
   `groupTurns(rows).flatMap(t => t.rows)` deep-equals `rows`, **and** a separate
   case asserts a 3-turn input yields exactly 3 turns (so a single-turn
   degenerate implementation fails). Generators cover **every** row kind.
2. A turn starts at `from:'you'`; rows before the first form an opening turn.
3. `final` = the last non-note agent row.
4. **`final === null` when the turn contains a `failed` row.**
5. A **stopped** reply is `final`.
6. `hasWork` true for: steps row; `DecisionRow` only (question-only — `ASK_HUMAN`
   is excluded from steps at `messages.ts:301`); `failed` only; `stopped` only;
   thinking only; ≥ 2 agent replies. False for one `you` + one agent reply.
7. `header` = the `you` row, else the opening turn's first row.

**RED — `labels.ts`**:
8. With steps → duration, count, what-ran all present.
9. Without steps → **no count clause**.
10. `at: ''` on either endpoint → no duration clause, **and no `NaN` in the output**.
11. Single-row turn → no duration clause.
12. A failed turn produces a line; **a question-only turn's whole string is pinned**.
13. Sender = the turn's **first** agent sender.
14. **`SECRET_MANAGE` secrecy, as a `Step`-shape assertion** (round 1 #2 — the
    `HIDDEN` gate is applied in `stepOf` at `steps.ts:99-104`, so this asserts the
    *precondition `labels.ts` relies on*, not a reachability the type system
    already prevents): construct the `Step` for a `SECRET_MANAGE` call **through
    `stepOf`** and assert `label`/`input`/`full`/`parts` carry **nothing from the
    call's input**; then assert `turnWorkParts` over those steps produces a string
    that does not contain the sentinel. The test documents and pins the boundary;
    its own comment says it is a **shape guard, not a reachability guard**.
15. A 10 KB `Step.label` is bounded by `oneLine` (≤ 120) on both the humanised and
    fallback paths.
16. The map renders `read`/`ran`/`wrote`; an unmapped tool falls back to its
    clipped name.

**GREEN**: `Turn`, `groupTurns`, `hasWork`, `turnWorkParts` (returns **data**);
`labels.ts` consumes only `Step` fields and applies `oneLine` itself.
**No `callLabel` change** (round 1 #3: cut as creep).

**DoD**: 16 pass; `make check` green.

---

### WU5 — `ui/session/DetailControl.tsx`

**Files**: create `DetailControl.tsx`, `DetailControl.test.tsx`. **Depends on**: WU1.

**RED**:
1. Three buttons; `aria-pressed` on the current, `"false"` elsewhere.
2. Clicking button 3 calls `choose(3)`.
3. Enter and Space activate.
4. `role="group"`, `aria-label="Detail, less to more"`.
5. "Less detail" precedes the buttons, "More detail" follows, in DOM order.
6. Each button's accessible **name** is short (`"1 of 3"`); its **description**
   resolves to **its own** position's hint (not a shared element).
7. Each button has a `title`.
8. All three hint elements exist.
9. **The hints are visually hidden**: each hint element's computed style has
   `position: absolute` and a 1px box (round 1 #19 — "never permanently on
   screen" had no assertion).

**GREEN**: a thin view; `useStore(detail)` in, `choose` out.

**DoD**: 9 pass; `make check` green.

---

### WU6 — two-way `Disclosure`, controlled components, the streaming bound

**Files**: modify `Disclosure.tsx`, `MessageRow.tsx`, `StepsRow.tsx`,
`PreambleRow.tsx`, `StepResult.tsx`, `Markdown.tsx`; create
`StepsRow.test.tsx`, `PreambleRow.test.tsx`, `StepResult.test.tsx`,
`Disclosure.test.tsx` (**round 1 #4: these did not exist**); extend
`MessageRow.test.tsx`.
**Depends on**: WU2 (types).

**RED — `Disclosure`** (`Disclosure.test.tsx`, new):
1. With `onToggle`: controlled — renders `open`, calls `onToggle(!open)`, keeps
   no internal state (a rerender with the same prop does not change it).
2. With `open` only: the latch reacts on **both** edges (today it only opens).

**RED — `MessageRow`** (extend the existing `MessageRow.test.tsx`):
3. Thinking open at 3, closed at 1 and 2.
4. **Clicking Thinking at position 1 opens that block and leaves the level
   unchanged** (Done-when 6's thinking toggle).
5. Thinking ids are `${row.key}:think:${i}`: two rows at the same index differ.
6. Model and token spans absent at 1–2, present at 3.
7. **`RowTools` present at every position** (fork stays reachable).
8. **`<time>`**: a non-first row has none at 1–2; at 3 every row keeps its `<time>`.
9. **A turn's header row carries the time at 1–2** (round 1 #23).
10. **`dayChange` renders above the row's content, not inside `.msg-meta`**
    (round 1 #6 — this assertion needs the DOM, so it lives here, not in WU4).
11. **The streaming bound** (round 1 #22, Done-when 7): a `streaming` reply's
    container has a computed `max-height` and `overflow-y: auto`; a
    non-streaming reply has **no** bound. This is the only file that can assert
    it, and it implements it.

**RED — `StepsRow`** (`StepsRow.test.tsx`, new):
12. At 2 the row is open with one line per step; at 1 closed; at 3 inputs and
    results open.
13. A per-step "Show result" override works without changing the level.
14. A pinned step id opens that step's input.

**RED — `StepResult`** (`StepResult.test.tsx`, new):
15. **With `IntersectionObserver` removed around the test**, `full.open()` is
    called eagerly (the feature-detect fallback). The global stub is deleted
    inside this test with `vi.stubGlobal('IntersectionObserver', undefined)` —
    **round 1 #16: no global stub is added to `test-setup.ts` at all**, so there
    is no contradiction between "absent" and "stubbed".
16. With a per-test `IntersectionObserver` stub reporting `isIntersecting: true`,
    it opens on observe.

**GREEN**: `Disclosure` gains `{open?, onToggle?}`; the components take resolved
`open`/`onToggle` defaulting to today's behaviour; `MessageRow`/`Markdown` gain
the streaming-only bound; `StepResult` gains the feature-detect fallback.
**No semaphore, no queued-drop** (round 1 #21: creep, removed).
**No `test-setup.ts` change** (round 1 #16).

**DoD**: 16 pass; `MessageRow.test.tsx`, `RowTools.test.tsx`,
`DecisionRow.test.tsx` pass **unmodified**; `make check` green.

---

### WU4 — `core/transcript/render.ts`, the union, both dispatch sites, `newBelow`, `window`

**Files**: create `render.ts`, `render.test.ts`; modify `messages.ts` (union
member `turnwork`; `purpose?: 'repo'`; `what: 'system'|'tools'|'skill'`;
`dayChange?: string`), `newBelow.ts`, `window.ts`, `Transcript.tsx`
(**dispatch branch only**), `ForkDraftPage.tsx` (**`:31-44` `pointText` and
`:136-138` dispatch** — round 1 #5: both, or `make check` fails).
**Depends on**: WU2, WU3.

**Every row-shaping function takes the `FoldBundle`**, so `running` reaches the
render (round 1 #7): `renderRows(turns, bundle)`.

**RED** (all in the **core/node** project — no DOM assertions here, round 1 #6):
1. **Conservation per position**: for each position, every row of every turn
   appears exactly once, in order.
2. **Turn sequence at position 1**: `you` → `turnwork` → `final`; **no
   intermediate reply and no steps row is emitted**.
3. At position 2: `you` → `turnwork` → every agent reply → steps rows **open**
   with one line per step → `final`.
4. At position 3: as 2, with thinking, inputs, results and preambles open.
5. **Monotonicity, with `visible` defined** (round 1 #8): `visible(item, n)` ⇔
   `emitted(item, n) && open(item, n)`. Property (200 cases): `visible(n) ⇒
   visible(n+1)`; **and** a named case proves it can fail — at position 1 an
   intermediate reply is *not* visible while at 2 it is, so the predicate is not
   constant. Generators cover **every row kind** (round 1 #9).
6. **Row identity**: growing the last turn leaves every earlier turn's rows
   `===` (`toBe`).
7. A `version` bump invalidates; a `replaced` change invalidates.
8. The reveal: given an anchor, the containing turn and the anchored step are
   emitted and open at position 1, **and the level is unchanged**.
9. **A reveal followed by a level change to 1 leaves nothing forced open.**
10. **Never-folded** identical text at 1, 2 and 3 (decisions, failures, notes,
    stopped, `purpose:'repo'`, `what:'skill'`); every never-folded row carries
    its marker.
11. A skill preamble is emitted at every position, closed at 1–2, open at 3.
12. A `turnwork` row carries `key`, `entry: null`, `at`, `streaming: false`.
13. **`running` reaches the render**: `renderRows(turns, bundle)` with
    `bundle.running = true` keeps a finished agent reply visible at position 1.
14. **`newBelow` skips by KIND** (round 1 #1): `countNew`/`firstNew`/`markSeen`
    ignore `kind === 'turnwork'`; **and** the live row (`entry: null`,
    `streaming: true`) and notice rows (`entry: null`) are **still counted as
    today** — a regression test for exactly the round-1 defect.
15. **`window.ts` guard, unconditional** (round 1 #20): `place`/`fix` with a
    vanished `first` or `last` key must not snap to the session tail; the
    re-anchor rule keeps both endpoints live.
16. **A turn override opens at position 1** — the rows appear with the level
    unchanged (round 1 #10).
17. **Empty rows** → `renderRows` returns `[]` and `groupTurns` returns `[]`.
18. **A single-message session** renders one turn, no work line.
19. **Legacy rows with no `forkAt`** group correctly (grouping ignores it).
20. **A session switch clears the memo** (`renderRows` is given the session id;
    the previous Map is dropped).

**Consumer table (extended, round 1 #15)** — every reader of the union:

| File | Need |
|---|---|
| `messages.ts:93` | the union |
| `Transcript.tsx:534-543` | dispatch branch |
| `Transcript.tsx:470` | key-only (`mine`) — no change |
| `ForkDraftPage.tsx:31-44` | `pointText` must not read `forkAt` unguarded |
| `ForkDraftPage.tsx:136-138` | dispatch branch |
| `ForkDraftPage.tsx:175` | key-only — no change |
| `notices.ts:21-34` | reads `entry`, `kind`, `from` — `turnwork` has `entry: null` |
| `session.ts:83-87` | `drawKey`, `sameRows` — guards on `kind==='message'` |
| `audit.ts:69-79` | key-only — no change |
| `keys.ts:31-35` | keys only — no change |
| `sendAgain.ts:16-25` | skips non-messages — no change |
| `newBelow.ts` | `kind` skip (test 14) |
| `steps.test.ts`, `audit.test.ts`, `sendAgain.test.ts`, `notices.test.ts`, `session.test.ts` | existing tests over the union |

**GREEN**: `renderRows` with a per-`turn.id` Map memo in `render.ts` (rows
element-wise by reference, plus `version` and `replaced`), bounded per session;
the union member; both dispatch sites plus `pointText`; `newBelow`'s kind skip;
`window.ts`'s both-endpoint guard.

**DoD**: 20 pass; **`make check` green with the widened union** — the unit's
central claim (round 1 #5).

---

### WU7 — integration

**Files**: modify `Transcript.tsx` (bundle, `beforeFold`, re-anchor, default level
**1**), `SessionPage.tsx`, `PageHead.tsx`, `keys.ts`; create `TurnWorkRow.tsx`;
modify `transcriptFixture.tsx`; create `TranscriptLevel.browser.test.tsx`;
modify `src/styles/app.css` (**one** `.turn-work` base rule).
**Depends on**: WU4, WU6.

**Fixture support**:
- `mountTranscript(rows, height, older, place, seen, slim, level = MOST)` — the
  default in the **signature**, so the 34 existing mounts stay untouched.
- `makeTurns(rows)` emits message, steps, preamble and decision kinds.
- A level channel driving `choose → beforeFold → setLevel`.
- `finish()` ends the live row; `intersecting` knob; `renderedHeights()`.

**RED — browser (chromium + webkit)**:
1. A level change keeps the row under the reader within 1px (`driftOf`), 3→1 and
   1→3, tracking a row that survives both.
2. A follower stays at the end across a level change (`worstGapToEnd`).
3. Focus and selected text survive a folding level change, **and** a focused step
   input survives at position 1.
4. **Content height ≈ the sum of the *rendered* `[data-scroll-key]` heights plus
   the stand-in divs, within ±5 %** — reading the rendered rows, not `heights`
   (round 1 #11: the previous form was tautological).
5. A long streaming reply stays within its bound, the previous message stays in
   view, and scrolling up inside it is not yanked back.
6. A finished reply in a running turn settles at position 1 without moving the
   reader.
7. Jump to latest and new-since work at position 1.
8. The two end labels are visible and untruncated at a wide and a narrow viewport.
9. A non-intersecting shortened result does not fetch; an intersecting one does.
10. A per-turn toggle at position 3 collapses that turn without moving the reader.

**RED — unit (jsdom)**:
11. `beforeFold`'s re-anchor asserts both endpoints live and steps to the nearest
    surviving key.
12. **`READING_KEYS_HELP` is updated** (`keys.ts:26-27`) and a test asserts the
    tab-stop and arrow-stop sets at position 1 contain **no** `turnwork` row and
    **no** folded child row (round 1 #12).
13. **Running-turn behaviours** (round 1 #13): with `running`, the running tool
    and elapsed time are shown (`WorkingLine` already takes `tool`,
    `SessionPage.tsx:164`), **and** a finished intermediate reply is still on
    screen at position 1.
14. **Edge cases**: an archived session still shows a usable control; a session
    switch mid-fold starts with no overrides; a level change while a reading
    place is pending does not throw.

**GREEN**: `FoldBundle` + `beforeFold` via `useImperativeHandle`; the committed
bundle consumed by the render; `running := rows.some(r => r.streaming)` built in
`Transcript` and passed into the bundle; the ceremony keyed to the level **value**
(`detail`'s subscription), the turn toggle and the reveal; `TurnWorkRow` with
`className="turn-work qrow-text"` plus one `.turn-work` rule
(`align-self:flex-start; width:fit-content` mandatory).

**DoD**: 14 pass on both browsers; the 34 existing mounts untouched and green;
`make check` green.

---

### WU8 — suites, visual approval, human verification

**Files**: `frontend/e2e/*` (a `chooseDetail(page, n)` helper + affected specs),
`frontend/e2e/visual/approved.json` (via `visual:approve`), the PR body.
**Depends on**: WU7.

1. Add `chooseDetail(page, n)` and `detailPosition(page)`.
2. `21-transcript.spec.ts`, `13-large-results.spec.ts`, `13-fork.spec.ts`: set
   position 3, **keep every assertion**, and re-express only a toggle that
   position 3 already opens as "open at 3, then close and reopen" — **asserting
   the closed state**, so the reopen still proves the control works.
3. A **new** spec: position 1 on a multi-step turn asserts your message, one work
   line carrying duration/count/what-ran, and the final reply (machine-checks
   Done-when 3).
4. A **new** spec: `chooseDetail(3)` → `page.reload()` → button 3 still
   `aria-pressed`.
5. `npm run test:visual`, review, `npm run visual:approve`; the changed scenes are
   listed in the PR, and **the narrow-width control scene is an explicit approval
   item**.
6. A human runs a real session at positions 1/2/3 against the requirements'
   sample, **including a question turn and a failed turn** (neither is in the
   sample), recorded in the PR's *How this was verified*.

**DoD**: all suites green; the visual diff reviewed and approved; the human run
recorded.

## Done-when traceability

| Done-when | Test |
|---|---|
| 1 control, 3 positions, less→more, remembered after reload | WU1.4–1.9 · WU5.1–5.9 · WU8.4 |
| 2 monotone over every row kind | WU4.5 (defined `visible`, anti-vacuity case) · WU2.7 |
| 3 position 1 shape on a real multi-step session | WU4.2 · WU3.8–3.13 · WU8.3 |
| 4 position 2: each reply + one line per step | WU4.3 · WU6.12 |
| 5 position 3: thinking, input, result, per-row model/token/time | WU4.4 · WU6.3, 6.6, 6.8 |
| 6 per-item toggles on turn, thinking, input, result at every position | WU4.16 · WU6.4, 6.13, 6.14 · WU7.10 |
| 7 streaming bound, previous message, settles | WU6.11 · WU7.5, 7.6 |
| 8 questions/approvals/failures/notes/stops at every position | WU4.10 |
| 9 deep link opens exactly that item, level unchanged | WU4.8, 4.9 |
| 10 level change keeps the place; follower stays | WU7.1, 7.2, 7.11 |
| 11 existing browser tests still pass | WU7 fixture default `MOST` (34 mounts untouched) |
| 12 `make check`, browser tests, screenshot check | every WU's DoD · WU8.5 |
| 13 a human ran it at three positions | WU8.6 |

## Risks

| # | Risk | Mitigation |
|---|---|---|
| 1 | Stale heights/guess → scrollbar lies | clear both in `beforeFold`; WU7.4 measures **rendered** heights |
| 2 | A folding row unmounts a focused element | pinned rows always emitted; per-step pins pre-commit; WU7.3 |
| 3 | The ceremony is missed on a path | keyed on the change; WU7.1, 7.2, 7.6, 7.10, 7.14 |
| 4 | A test-only default diverges from production | `MOST` in the **fixture signature**; `Transcript` default is 1 |
| 5 | WU4 breaks `make check` alone | union + both dispatch sites + `pointText` ship together |
| 6 | `newBelow` regression on the live/notice rows | WU4.14 is a regression test for exactly that |
| 7 | Core 1000 ms budget exceeded | 200 cases, ≤ 40 rows, texts ≤ 200 chars |
| 8 | Plan claims a spec file that does not exist | WU6 creates the three missing specs; ground truth records `ls` |

## Rollback

View-only and additive: no wire, no backend, no `seal.css`. Reverting restores
today's transcript exactly. The single behaviour change is the default position
(1 rather than fully expanded) — one `createDetail` default plus one fixture
argument.

## Commit sequence

One commit per unit: WU1 → WU2 → WU3 → WU5 → WU6 → WU4 → WU7 → WU8. Each message
names the unit and its RED test count.
