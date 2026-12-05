# Transcript View Density — Implementation Plan

**Requirements**: `docs/superpowers/requirements/2026-12-05-transcript-view-density-requirements.md` (frozen; amendments A1–A3)
**Design**: `docs/superpowers/specs/2026-12-05-transcript-view-density-design.md` (revision 4)
**Branch**: `web/transcript-view-density`
**Method**: TDD per unit — failing test first, minimal implementation, then commit.

Work units are ordered so that each is independently testable and leaves the
branch green. Nothing here is server-side; the whole change is `frontend/src`.

---

## Unit 1 — `core/transcript/readable.ts`: the Readable filter

**Files**: `frontend/src/core/transcript/readable.ts` (new),
`frontend/src/core/transcript/readable.test.ts` (new),
`frontend/src/core/transcript/messages.ts` (add `shown?: true`),
`frontend/src/core/transcript/messages.test.ts` (extend).

`MessageRow` gains `shown?: true`, set by `shownRow` for a `SHOW_HUMAN` message.
The row builders are otherwise untouched.

### RED

`readable.test.ts`, with a small `row()` helper per kind:

1. `you` rows are always kept, whatever else is around them.
2. In a turn with three agent replies and one `you` row after, only the last
   reply is kept.
3. The two passes dedupe: a session whose only agent reply is both "the reply
   before the next `you` row" and "the newest overall" yields it **once**.
4. A prose-less reply that has thinking **is kept** (A1).
5. A prose-less reply that has thinking and is followed by a newer one is still
   kept (A1 keeps it; A3 only closes its thinking).
6. A stopped reply with no text is kept.
7. A reply with no text, no thinking and no stop is not kept — and cannot arise.
8. `steps` and `preamble` rows are never kept.
9. `decision` rows are always kept, including `outcome: 'Not answered'` and
   `'Rejected'`.
10. Every `from: 'seal'` row is kept, **including a live notice** (`entry: null`,
    `at: ''`).
11. A `shown: true` agent row is kept at any position in the turn, not only last
    (A2).
12. An empty list yields an empty list.
13. An agent reply with no `you` row anywhere is kept (it is the newest).

Plus `messages.test.ts`: a `SHOW_HUMAN` row carries `shown: true`; an ordinary
reply does not.

### GREEN

`readableRows` as an exhaustive `switch (row.kind)` whose `default` narrows to
`never`, so a new row kind is a compile error. Two backward passes writing kept
indices into a `Set`; emit in order.

**DoD covered**: 2, 7. **Verify**: `npm test -- readable messages`.

---

## Unit 2 — `core/transcript/openness.ts`: the mode mapping and A3

**Files**: `core/transcript/openness.ts` (new), `openness.test.ts` (new),
`core/transcript/view.ts` (new, part of Unit 3 — but `ViewMode` is needed here,
so declare it in `openness.ts` and re-export from `view.ts`).

### RED

1. `opennessOf('everything', rows)` is `{ all: true, thinking: null }`.
2. `opennessOf('readable', rows)` is `{ all: false, thinking: <newest key> }`.
3. `newestThinking([])` is `null`.
4. `newestThinking` returns the **last** row with non-empty thinking.
5. With two thinking rows, the second's key is returned and the first is not.
6. With three, the third's key is returned; adding it means the second no longer
   matches — i.e. the second **closes** (A3's slide, asserted as the mapping).
7. A prose-less ending that is newest is expanded (A1 ∩ A3).
8. A row whose `thinking` is an empty array is not "newest".

### GREEN

`newestThinking` is one backward scan. `opennessOf` composes.

**DoD covered**: 3 (the mapping half), A1, A3. **Verify**: `npm test -- openness`.

---

## Unit 3 — `core/transcript/view.ts`: the remembered choice

**Files**: `core/transcript/view.ts` (new), `view.test.ts` (new).

### RED

1. `parseViewMode(null)` is `'readable'`.
2. `parseViewMode('everything')` is `'everything'`.
3. `parseViewMode('Everything')`, `parseViewMode('"everything"')`,
   `parseViewMode('{"mode":"everything"}')`, `parseViewMode('')` are all
   `'readable'` — garbage must not invert the safer default.
4. `createViewMode` reads a stored value and persists on `set`.
5. A `set` that throws does not propagate (storage full/blocked).
6. Round-trip: a new `createViewMode` over the same storage sees the value.

### GREEN

`parseViewMode` + `createViewMode(storage: SharedKeyValuePort)` over
`createStore`, mirroring `core/sessions/rowFields.ts`. Key `seal.transcriptView`.

**DoD covered**: 8 (unit half). **Verify**: `npm test -- view`.

---

## Unit 4 — `core/transcript/reveal.ts` and the pinning rule

**Files**: `core/transcript/reveal.ts` (new), `reveal.test.ts` (new),
`core/transcript/window.ts` (`placeAfter`), `window.test.ts` (extend).

### RED — reveal

1. An anchor naming a `steps` row's `#tc-…` returns that steps row.
2. An anchor naming a `preamble` row returns it.
3. An anchor naming an **interim** agent reply (not the turn's last) returns it.
4. An anchor naming a **stopped** reply returns it.
5. An anchor naming a **thinking-only** reply returns it.
6. An anchor whose row is already in `shown` returns `null` (nothing to splice).
7. An anchor naming nothing returns `null`.
8. No anchor returns `null`.

### RED — `placeAfter`

9. Key present in both lists → that key.
10. Key hidden → the nearest key **at or above** it in the old order that is
    present in the new list.
11. Key above every shown row → the first shown row.
12. Key below every shown row → the last shown row.
13. `top === null` → `null`.

**DoD covered**: 5 (unit half), 4 (unit half). **Verify**: `npm test -- reveal window`.

---

## Unit 5 — the control and the page head

**Files**: `ui/session/ViewControl.tsx` (new), `ViewControl.test.tsx` (new),
`ui/session/PageHead.tsx`, `ui/session/SessionPage.tsx`,
`ui/session/PageHead.test.tsx` (new), `styles/app.css`.

### RED

`ViewControl.test.tsx`:
1. Renders both labels, "Readable" and "Everything".
2. The active button carries `is-active` and `aria-pressed="true"`; the other
   `aria-pressed="false"` — so "shows which one is on" is testable.
3. The group carries `aria-describedby`, and the described element's text
   contains "Readable shows only your messages" — the meaning does not depend on
   `title`.
4. A click on the inactive button reports the other mode **once**.
5. A click on the **already-active** button reports nothing (no-op guard).

`PageHead.test.tsx`:
6. The control renders **inside** `.page-head` (DoD 1).
7. It renders in the boxed layout and in the slim layout.
8. `push` is on the control, and off Files — so its slot does not move between
   idle and running.

### GREEN

`ViewControl` per design §4 (`row push` + `.chip`/`is-active`, no new `seal.css`
rule). `PageHead` gains the control and loses `push` from Files/Stop;
`SessionPage` adds `session-head` to the head's class list and owns the mode.

`app.css`: `.seal .session-head{flex-wrap:wrap;row-gap:8px}` — scoped, so the ~20
other `.page-head` users are untouched.

**DoD covered**: 1. **Verify**: `npm test -- ViewControl PageHead`.

---

## Unit 6 — `Transcript`: filtering, reveal, and the open props

**Files**: `ui/session/Transcript.tsx`, `ui/session/MessageRow.tsx`,
`ui/session/StepsRow.tsx`, `ui/session/PreambleRow.tsx`,
`ui/session/Transcript.test.tsx` (new), `ui/session/StepsRow.test.tsx` (new),
`ui/session/PreambleRow.test.tsx` (new), `ui/session/MessageRow.test.tsx`.

### RED

`Transcript.test.tsx` (new; mount with a `TranscriptStore` over fixed rows, the
way `Transcript.browser.test.tsx` does):
1. `density="readable"`: no steps row, no preamble, and no thinking text.
2. `density="everything"`: the steps row is present **and its list is open**
   (round-2 CTO blocker), the preamble is present **and open**, and the thinking
   text is visible.
3. A `SECRET_MANAGE` step in Everything renders **no** input button, **no**
   result button and no result text.
4. Readable with a failed turn renders *Continue* and *Send again* enabled
   (DoD 6 — the buttons need `sendAgain`/`cont` non-null).
5. Readable with rows but nothing displayed shows the §10 empty state, and its
   **Show everything** button calls `onChange('everything')`.
6. A session with genuinely no rows still says "No messages yet.".
7. A `#tc-…` anchor in Readable renders that one steps row, opened.
8. A8/A3: with two thinking rows in Readable, only the newest one's text is in
   the DOM.

`StepsRow.test.tsx` / `PreambleRow.test.tsx` (new):
9. `openDefault` seeds the initial state; a reader's close is then honoured
   after a re-render.

`MessageRow.test.tsx` (extend):
10. Thinking absent when `show={false}`.
11. Flipping `open` true→false **collapses** (the two-way seed A3 needs).

### GREEN

`Transcript` computes `shown` → `display` (with one revealed row) → `open`, and
uses `display` for `keys`, the window, `EdgeLine`, `JumpToLatest` and the empty
check. `MessageRow`/`StepsRow`/`PreambleRow` take the props the tests demand;
`Thinking` gets the two-way seed.

`reveal()`'s `at < 0` guard lands here (a key absent from `keys` returns `true`
rather than redrawing) — its regression test is in Unit 4's `window.test.ts`
plus the browser test in Unit 8.

**DoD covered**: 2, 3, 5 (wiring), 6, 7, 9 (wiring). **Verify**: `npm test -- Transcript StepsRow PreambleRow MessageRow`.

---

## Unit 7 — place-keeping across a toggle

**Files**: `core/scroll/controller.ts`, `controller.test.ts`,
`ui/session/Transcript.tsx`, `core/transcript/newBelow.ts` (mark resolution).

### RED

`controller.test.ts`:
1. `capturePlace` is a **pure read**: after it, `mode()` is unchanged and a
   following `settle` with an unchanged layout returns `null` (it must not leave
   `prepared` set — round-2 Architect B2).

`newBelow.test.ts`:
2. The mark's key is on a filtered-out row: `firstNew` returns the first **shown**
   row after it, and `countNew` counts shown rows only.

`Transcript.test.tsx`:
3. `goToCaptured` re-ranges before measuring: after a toggle that shortens
   `keys`, the captured key is mounted (round-2 Architect B3).
4. A captured key that is hidden in the new view places at its nearest shown
   ancestor.
5. Following stays following: the captured place is not applied.

### GREEN

`captureRef` (Transcript-owned snapshot of `{key, offset, keysBefore}`), the
`capturePlace` pure read, `goToCaptured()` between `goToPlace()` and
`keeper.apply()`, reading `controller.mode()`; the `newBelow` mark resolved
against unfiltered rows; `mode` through a ref, never the effect's deps.

**DoD covered**: 4, 8 (cross-tab falls back to the anchor shift). **Verify**:
`npm test -- controller newBelow Transcript`.

---

## Unit 8 — browser tests: real layout

**Files**: `ui/session/Transcript.browser.test.tsx` (extend),
`test/browser/transcriptFixture.tsx` (extend with a density harness that clicks
the **real** control).

### RED

1. Toggling keeps your place — zero drift via `driftOf` for the row under the top
   edge, or its nearest shown ancestor (boxed layout).
2. The same in the **slim** layout, a different scroll container.
3. At the end, toggling keeps following: `gapToEnd` after a toggle then `grow()`.
4. A link reveals a hidden step, and the row is **still mounted after one scroll**
   (the pinning rule, Architect blocker 3).
5. DoD 9: pressing ↓ repeatedly in Readable never lands on a hidden row, and
   Go to start goes to the first displayed row.
6. A3 end-to-end: with two prose-less turns, only the newest thinking text is in
   the DOM; grow a third and the second's text goes away.

Wait for what the page shows, never a fixed time.

**DoD covered**: 4, 5, 9, A3. **Verify**: `npm run test:browser`.

---

## Unit 9 — the e2e journey, then the human gate

**Files**: `e2e/21-transcript.spec.ts` (extend), `e2e/visual/scene-list.ts`.

1. E2E against a real gateway: open a session, confirm Readable hides steps,
   click Everything, confirm the steps are listed, reload, confirm the choice
   stuck (DoD 8, end to end).
2. Every existing `Work*` scene gets an explicit **Everything** click in its
   `act:`, since the default is now Readable; a `WorkReadable` scene is added.
3. `npm run visual:approve -- --by "<name>"` — **this step is a human's**, per
   AGENTS.md. The visual gate reports rather than fails
   (`UNAPPROVED_REPORT_ONLY = true`), so it cannot be a failing-first test and
   must not be treated as one.

**DoD covered**: 8 (e2e half). **Verify**: `make e2e`, then a person approves the
references and runs the change.

---

## Final gate

- `make check` — build, Haskell tests, hlint, frontend unit tests and lint.
- `make coverage` — the gated measurement. Current frontend-core thresholds are
  lines 90 / branches 76 / functions 86 / statements 86; Units 1–4 are pure
  `core/` modules and should raise them, not lower them. Frontend-ui is lines 17,
  reported.
- `make e2e`.
- A human runs the feature and confirms what *User impact* will claim.

## Risks carried from the design (§12)

- Switching to Readable on a long session can walk the history, because a short
  page puts the reader near the top and `nearTop` fires `loadOlder`. Not fixed;
  watch it in the e2e journey and raise it if it bites.
- A turn that called only tools and wrote no agent message at all is still
  invisible in Readable. Rare; the operator chose "last agent message + its
  thinking" over "last steps row, closed".

## Deliberately not in this plan

Failed-step detail auto-expanded; a keyboard shortcut for the control; sticky
head in slim windows; per-session or per-channel defaults; a third view
position; `?ui=old`.
