# Transcript View Density — Implementation Plan

**Requirements**: `docs/superpowers/requirements/2026-12-05-transcript-view-density-requirements.md` (frozen; amendments A1–A3)
**Design**: `docs/superpowers/specs/2026-12-05-transcript-view-density-design.md` (revision 4)
**Branch**: `web/transcript-view-density`
**Method**: TDD per unit — failing test first, minimal implementation, then commit.

Work units are ordered so that each is independently testable and leaves the
branch green. Nothing here is server-side; the whole change is `frontend/src`.

Ten units. Units 1–4 are pure `core/` modules; 5–7 are the UI wiring; 8–10 are
the real-layout, e2e and visual suites. **Revision 2** — incorporates the plan
review gate; the findings and how each was resolved are at the end.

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
`ui/session/SessionPage.test.tsx` (new).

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

`SessionPage.test.tsx` (new) — **DoD 8's tab half**. `createRowFields` is the
wrong model here: `rowFields.ts:78-94` reads once and writes on `set`, with no
`onChange`, so mirroring it would silently drop "changing it in one tab changes
it in the others" (requirements' DoD 8, and design §9).
9. `fakePorts.changeElsewhere('seal.transcriptView', 'everything')` flips the
   rendered view.
10. `fakePorts.changeElsewhere('seal.lastSeen.s1', '…')` does **not** re-render —
    the listener is key-guarded, because `lastSeen` writes on every scroll
    settle.

### GREEN

**`PageHead` gains a `className` seam.** `PageHead.tsx:140` hardcodes
`<div className="page-head">` and takes no class prop, and `SessionPage` renders
it unwrapped (`SessionPage.tsx:159-172`) — so "SessionPage adds `session-head` to
the head's class list" is not possible. `PageHead` instead takes an optional
`className` and renders `['page-head', className].filter(Boolean).join(' ')`;
`SessionPage` passes `className="session-head"`. ForkDraftPage's own head
(`ForkDraftPage.tsx:116`) is untouched.

`ViewControl` per design §4 (`row push` + `.chip`/`is-active`, no new `seal.css`
rule). `PageHead` gains the control and loses `push` from Files/Stop;
`SessionPage` adds `session-head` to the head's class list and owns the mode:
`createViewMode(ports.sharedStore)` in a `useState`, **plus a key-guarded**
`ports.sharedStore.onChange` subscription (`key === KEY || key === null`, as
`PerfPanel.tsx:48` does) that re-reads the store and sets state. That
subscription is the part `rowFields.ts` has no precedent for, and is why this
is not a straight mirror of it.

`app.css`: `.seal .session-head{flex-wrap:wrap;row-gap:8px}` — scoped, so the ~20
other `.page-head` users are untouched.

**DoD covered**: 1, 8 (tab half). **Verify**: `npm test -- ViewControl PageHead SessionPage`.

---

## Unit 6 — `Transcript`: filtering, reveal, and the open props

**Files**: `ui/session/Transcript.tsx`, `ui/session/MessageRow.tsx`,
`ui/session/StepsRow.tsx`, `ui/session/PreambleRow.tsx`,
`ui/session/Transcript.test.tsx` (new), `ui/session/StepsRow.test.tsx` (new),
`ui/session/PreambleRow.test.tsx` (new), `ui/session/MessageRow.test.tsx`.

### RED

`Transcript.test.tsx` (new; mount with a `TranscriptStore` over fixed rows, the
way `Transcript.browser.test.tsx` does):
1. `density="readable"`: no steps row, no preamble, **no `Thinking` control at
   all** for a reply that **has prose** (`getByRole('button', { name: 'Thinking' })`
   is null; no thinking text). The design's §10 wiring must be
   `show={density === 'everything' || row.key === open.thinking || row.text.trim() === ''}`
   — *not* `|| hasThinking(row)`, which would put a closed control on prose
   replies and violate "absent, not collapsed".
1a. `density="readable"`, **two prose-less replies**: the newest shows its
   thinking **expanded**, the earlier one shows a **closed** `Thinking` control.
   Neither renders a bare meta line — this is the DoD 7 / A1a regression test.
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
9. **The "New since you last looked" separator.** With the last-seen entry on a
   step row, the separator appears before the first **shown** row after it —
   not at `rows[at + 1]`, which is hidden (the completeness reviewer's gap).
10. **A2 end to end.** A turn whose only agent row is a `SHOW_HUMAN` message
    (`shown: true`) renders that message in Readable — the row survives
    filtering and reaches the page, not just the filter's unit test.

`ForkDraftPage.test.tsx` (new) — the fork page's behaviour is the acceptance
criterion for the `show`-default fix and had no test, which is exactly how that
default came to be wrong once:
12. Renders its steps rows and its **closed** `Thinking` disclosure, with **no**
    view control anywhere on the page.
13. Compiles with no new props passed — a compile-level assertion via the test
    rendering it unchanged.

`SessionPage.test.tsx` also carries (completeness finding 5):
11. The **question dock** renders in both densities — the dock lives outside
    `Transcript` (`SessionPage.tsx:162-…`) and is untouched by the filter, but
    the plan states the property rather than assuming it.

`JumpToLatest`'s "N new" count (rendered, `Transcript.tsx:562`) gets a
rendered-level assertion in `Transcript.test.tsx` case 11, not only the pure
`newBelow` unit test — the count must describe what the reader can see:
11. In Readable, with three new messages one of which is a filtered step row,
    the jump control reads "2 new messages below".

`StepsRow.test.tsx` / `PreambleRow.test.tsx` (new):
9. `openDefault` seeds the initial state; a reader's close is then honoured
   after a re-render.

`MessageRow.test.tsx` (extend):
10. Thinking absent when `show={false}`.
11. Flipping `open` true→false **collapses** (the two-way seed A3 needs).

### GREEN

**The "New since you last looked" separator.** `newSince` (`Transcript.tsx:417-425`)
resolves the mark by exact entry match against **unfiltered** `rows` and returns
`rows[at + 1]?.key`, which in Readable is usually a hidden step row — so the
separator would vanish. It joins §8's rule: resolve the mark's position in the
unfiltered list, then take the first following row present in `display`. Tested
in Unit 7 case 2 and rendered in `Transcript.test.tsx` case 9.

**The new props are optional, so every existing call site still compiles.**
This is not incidental: `ForkDraftPage.tsx:136-139` renders `MessageRow`,
`DecisionRow`, `PreambleRow` and `StepsRow` **directly**, with no `Transcript`
and no view control, and `ImageViewer.test.tsx`, `RowTools.test.tsx` and
`test/browser/transcriptFixture.tsx` render them too. So:

| Component | New prop | Default | Effect on the fork page |
|---|---|---|---|
| `MessageRow` | `show` | **`true`** | keeps the closed `Thinking` disclosure it shows today |
| `MessageRow` | `open` | `false` | closed, as today |
| `StepsRow` | `openDefault` | `false` | unchanged (it defaults closed today) |
| `PreambleRow` | `openDefault` | `false` | unchanged |
| `Transcript` | `density` | `'everything'` | the fork draft is *unchanged from today*: everything visible and collapsible. That is the right default for a page whose job is "here is what will be copied" |

**`show` must default to `true`, not `false`.** An earlier revision of this plan
defaulted it to `false` and claimed the fork page "shows none either" — which is
wrong. `MessageRow.tsx:131` renders `<Thinking>` for any row carrying thinking,
and `ForkDraftPage.tsx:136` renders `MessageRow` directly over copied response
entries, whose thinking `rows.ts:675` extracts and `copiedEntries`
(`fork.ts:4-6`) preserves. Defaulting `false` would have silently deleted the
fork page's Thinking disclosure while the plan asserted it was unchanged.

So every new prop defaults to **today's behaviour**, and `Transcript` is the only
caller that passes them. `ForkDraftPage` needs no code change at all; the
acceptance criterion is that its existing render compiles and behaves
identically, and a test asserts it still renders its steps rows and its closed
Thinking disclosure with no view control present.

`Transcript` computes `shown` → `display` (with one revealed row) → `open`, and
uses `display` for `keys`, the window, `EdgeLine`, `JumpToLatest` and the empty

`reveal()`'s `at < 0` guard lands here (a key absent from `keys` returns `true`
rather than redrawing) — its regression test is in Unit 4's `window.test.ts`
plus the browser test in Unit 8.

**DoD covered**: 2, 3, 5 (wiring), 6, 7, 9 (wiring). **Verify**: `npm test -- Transcript StepsRow PreambleRow MessageRow`.

---

## Unit 7 — place-keeping across a toggle

**Files**: `core/scroll/controller.ts`, `controller.test.ts`,
`ui/session/Transcript.tsx`, `core/transcript/newBelow.ts` (mark resolution),
`core/transcript/window.ts` (the `nearTop` guard), `Transcript.test.tsx`.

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

6. **The remembered place is hidden in the current view (scope blocker 3).**
   With a saved reading place on a step row and Readable on, opening the session
   does **not** call `loadOlder`; it places the reader at the nearest shown row.
   The existing branch at `Transcript.tsx:317-324` treats "key not found" as
   "older messages exist", which is wrong when the key exists but is filtered
   out — `goToPlace` must consult the **unfiltered** rows first.

7. **A short Readable page does not walk the history (scope blocker 2).**
   `Transcript.tsx:278-280` calls `transcript.loadOlder()` whenever the shown
   range starts at index 0 and the content above is under one screen — which a
   short Readable page always is. Readable is the **default**, so today that
   means every long-session open pulls the whole history. The load must trigger
   only when the reader can actually scroll further up (the content is taller
   than the view), not merely because the first shown row is the first row.
   Asserted as: `loadOlder` is not called when the displayed rows fit the view,
   and is still called when they overflow and the reader is at the top.

### GREEN

`captureRef` (Transcript-owned snapshot of `{key, offset, keysBefore}`), the
`capturePlace` pure read, `goToCaptured()` between `goToPlace()` and
`keeper.apply()`, reading `controller.mode()`; the `newBelow` mark resolved
against unfiltered rows; `mode` through a ref, never the effect's deps;
`goToPlace` consulting unfiltered rows before `loadOlder`; and the `nearTop`
load guarded by "the content is taller than the view".

**DoD covered**: 4, 8 (the anchor-shift fallback for the cross-tab path is
covered in Unit 5; this unit covers place-keeping). **Verify**:
`npm test -- controller newBelow window Transcript`.

---

## Unit 8 — browser tests: real layout

**Files**: `ui/session/Transcript.browser.test.tsx` (extend),
`test/browser/transcriptFixture.tsx` (extend with a density harness that clicks
the **real** control), plus the `PortsProvider`/`app.css` the harness needs.

**The harness needs more than the fixture has today.** `transcriptFixture.tsx`
mounts `Transcript` alone (`:100`) and imports only `seal.css` (`:6`); it has no
`PortsProvider`. Mounting the real `ViewControl` inside `PageHead` pulls in
`Title`/`CopyId`/`ChatAddress`, all of which call `usePorts()`
(`PageHead.tsx:107,140-160`, `ui/harness/ChatAddress.tsx:21`,
`ui/bind/core.tsx:11-15`), and the `session-head` rule lives in `app.css`. The
harness therefore wraps head and transcript in a `PortsProvider`
over `createFakePorts()` and imports `app.css` as well as `seal.css`.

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

## Unit 9 — repairing the e2e suite for the new default

**Files** (paths are under `frontend/`, as everywhere else):
`e2e/21-transcript.spec.ts`, `e2e/03-new-app.spec.ts`, `e2e/13-fork.spec.ts`,
`e2e/13-large-results.spec.ts`, `e2e/35-transcript-notes.spec.ts`,
`e2e/10-same-facts.spec.ts`, `e2e/sameFacts.ts`.

**Readable is the default, and seven existing specs assume the old all-visible
default.** `make e2e` runs the whole directory (`playwright.config.ts:16`), so
the branch cannot go green until these are updated.

**The repair is not a one-line "click Everything".** In Everything a steps row
and a `Thinking` block mount **open**, so every "assert closed, then click to
open" sequence inverts: the assertion becomes `aria-expanded="true"`, and the
click would *close* what it was meant to open. Each site must be rewritten, not
prefixed. Verified locations:

| Spec | What breaks |
|---|---|
| `10-same-facts.spec.ts:68,86,175,222` | `headButtons` (`sameFacts.ts:71`) collects **every** button in `.page-head` outside `h1`/`.chat-address`, so the two new view buttons join all four expected arrays. Fix in `sameFacts.ts:71` by excluding the group, so a future head control cannot break them again |
| `03-new-app.spec.ts:293-296` | asserts `aria-expanded="false"` and `list Steps` count 0, then clicks to open — Everything mounts it open |
| `35-transcript-notes.spec.ts:83-91` | asserts a loaded skill's `group` is visible and opens to its `<pre>` — a `preamble` row, which Readable never keeps |
| `21-transcript.spec.ts:41-42` | clicks `Thinking` then expects its text — already open in Everything |
| `21-transcript.spec.ts:44-48` | `group` named `System prompt` and `Tools` (preambles) |
| `21-transcript.spec.ts:56` | clicks `/2 steps/` to open — already open |
| `13-fork.spec.ts:72` | clicks `/2 steps/` on the session page — already open |
| `13-large-results.spec.ts:43` | clicks `/1 step/` to open, then reads a `listitem` — already open |

Two entries from an earlier revision are **withdrawn as false**:
`22-composer.spec.ts:165` matches `Tools used.`, the agent's closing *prose*
(`steps.test.ts:18`), which Readable keeps; and `13-fork.spec.ts:79` asserts
inside `region "Copied messages"`, which is `ForkDraftPage.tsx:125-142` — a page
with no `Transcript` and no view control, so no step can be added there.

1. Each spec above gets a shared `showEverything(page)` helper, and its
   closed→open assertions rewritten to "already open". Nothing else in those
   specs changes.
2. One **new** journey (DoD 8, end to end): open a session, confirm Readable
   hides steps, click Everything, confirm the steps are listed, reload, confirm
   the choice stuck.

**DoD covered**: 8 (e2e half). **Verify**: `make e2e`.

---

## Unit 10 — the visual references, and the human gate

**Files**: `e2e/visual/scene-list.ts`.

Two corrections the plan review forced, both factual:

1. **Not every `Work*` scene may be given an Everything click.**
   `WorkFirstSession.light` is the new-session page (`scene-list.ts:52-53` →
   `NewSessionPage.tsx:335`) and `WorkFork.light` is `ForkDraftPage`
   (`scene-list.ts:42-43` → `ForkDraftPage.tsx:116-142`); neither renders a
   transcript or a view control, so there is nothing to click. `WorkNarrowList`
   is `{...scenes[0], act: …}` with its own `act` (`scene-list.ts:213-217`), so a
   click added to `scenes[0].act` is silently dropped there and must be added to
   its own `act` too. The scenes that *do* need the click are the ones that draw
   a session transcript: `WorkSession`, `WorkSessionFailed`, and the narrow
   session scenes.
2. **A `WorkReadable` scene cannot be added in this change.** `drawScene` throws
   for a name absent from `reference/manifest.json` (`scene.ts:78`), and
   `reference()` needs `reference/<platform>/<name>.png` in `SHA256SUMS`
   (`scene.ts:53-60`); neither exists, and `draw-references.ts` reads an
   **external** design folder (`:5-9`) that is not in the repo. The operator
   chose to keep the scene, so it is added as a **stub scene in a follow-up
   issue** once the reference artefacts exist; this plan adds the Everything
   clicks only. Filing that issue is part of this unit.
3. **Approval is a human step with a specific command.**
   `approve.ts:22` prints the usage — one scene positional, `--by` **and**
   `--why`, and a TTY (`:47`); it also needs a prior `npm run test:visual`,
   because it reads that run's report (`:36-38`). An earlier revision of this
   plan omitted the scene and `--why`. The exact invocation is per scene:

   ```
   npm run test:visual
   npm run visual:approve -- WorkSession.light --by "Doug" --why "head gained the view control"
   ```

   This is a human's step, per AGENTS.md ("a human must have run the change").
   The visual gate only **reports** (`UNAPPROVED_REPORT_ONLY = true`,
   `approval.ts:39`; `approved.json` is `{}`), so it cannot serve as a
   failing-first test and must not be treated as one.

**DoD covered**: none of its own; it is the honesty pass on the visual suite.
**Verify**: `npm run test:visual` reports only the expected scenes, and a person
has approved them.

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

- A turn that called only tools and wrote no agent message at all is still
  invisible in Readable. Rare; the operator chose "last agent message + its
  thinking" over "last steps row, closed". Carried, not fixed.

Two risks from the design's §12 are **no longer carried**: the plan fixes both
in Unit 7, because the plan review gate showed they were frozen obligations
rather than acceptable risks.

- *Switching to Readable walks the history* is requirement §Constraints ("a long
  session stays usable in both views … same responsiveness as today") and is
  fixed by Unit 7's `nearTop` guard.
- *A remembered place on a hidden row loads everything* is a case the
  requirements name explicitly (§Notes for the design phase) and is fixed by
  Unit 7's unfiltered-row check in `goToPlace`.

## Deliberately not in this plan

Failed-step detail auto-expanded; a keyboard shortcut for the control; sticky
head in slim windows; per-session or per-channel defaults; a third view
position; `?ui=old`.

## Rollback

The change is a filter and a preference, not a migration — nothing is written
to disk except one localStorage key (`seal.transcriptView`), and removing that
key restores first-visit behaviour. Reverting the commits restores today's
transcript exactly, because the row builders are untouched apart from
`MessageRow.shown` (an optional marker) and every new prop is optional with a
default that reproduces current behaviour (see Unit 6).

The one thing a revert forces is **re-approving the visual references**, since
the approved PNGs are hashed per scene. Say so in the PR.

## Plan review gate — findings and disposition

Round 1: three reviewers, all FAIL. Every finding was verified against source
before acceptance.

| # | Finding | Reviewer | Disposition |
|---|---|---|---|
| 1 | DoD 8's cross-tab half neither wired nor tested; `rowFields.ts` has no `onChange` to mirror | Scope | Fixed: Unit 5 gains `SessionPage.test.tsx` + a key-guarded `onChange` subscription |
| 2 | A frozen usability constraint knowingly shipped broken: a short Readable page fires `loadOlder` and walks the history (`Transcript.tsx:278-280`) | Scope | Fixed: Unit 7 test 7 + the "content taller than the view" guard |
| 3 | The remembered place on a hidden row is not addressed (`Transcript.tsx:317-324`) | Scope | Fixed: Unit 7 test 6 + `goToPlace` consulting unfiltered rows |
| 4 | Empty-state copy and `WorkReadable` scene are not in the frozen baseline | Scope | **Operator kept both** (asked explicitly); recorded here so it is not re-litigated |
| 5 | `ForkDraftPage` renders `MessageRow`/`StepsRow`/`PreambleRow` directly and the plan never mentions it | Completeness | Fixed: Unit 6 states every new prop is optional with a today-preserving default; a test pins the fork page |
| 6 | Five existing e2e specs assert step rows, preambles and `Thinking` on the default view; `make e2e` cannot pass | Feasibility + Completeness | Fixed: **new Unit 9** repairs them |
| 7 | DoD 2's "thinking absent" asserted only as absence of text | Completeness | Fixed: Unit 6 test 1 asserts no `Thinking` button; **and a design bug fixed** — §10 said `show=… || hasThinking(row)`, which would render a closed control |
| 8 | The "New since you last looked" separator is unmapped and untested | Completeness | Fixed: §10 wiring note, Unit 6 test 9, Unit 7 test 2 |
| 9 | A2 has no rendered-level coverage | Completeness | Fixed: Unit 6 test 10 |
| 10 | `SessionPage` cannot add `session-head`: `PageHead.tsx:140` hardcodes the class, no prop | Feasibility | Fixed: Unit 5 adds a `className` seam to `PageHead` |
| 11 | "Every `Work*` scene gets an Everything click" is impossible for `WorkFirstSession` and `WorkFork`, and dropped for `WorkNarrowList` | Feasibility | Fixed: **new Unit 10** names the scenes that do need it and why the others cannot |
| 12 | `WorkReadable` cannot be created: `scene.ts:78` throws for a name absent from `manifest.json`, and no reference artefacts exist | Feasibility | Fixed: Unit 10 defers the scene to a follow-up issue; the operator's "keep it" is honoured as a filed issue, not a silent omission |
| 13 | No rollback/backward-compatibility statement | Completeness | Fixed: §Rollback above |
| 14 | An earlier prose-less turn renders a bare meta line: A1 keeps the row, A3 closes its thinking, DoD 7 says no empty rows | Scope (round 2) | Fixed by **A3a**: a non-newest prose-less reply keeps its thinking **closed**, per the operator's own word "collapse". Design §6 table, requirements A3a, Unit 6 test 1a |
| 15 | Unit 9 missed `35-transcript-notes.spec.ts:83-91` (a loaded skill's preamble asserted visible) | Scope (round 2) | Fixed: added to Unit 9's repair list |

Two reviewer claims were **rejected after checking the source**:

- "`--by` does not parse" — it does; `approve.ts:22` requires `--by` *and*
  `--why`. The real defect was the missing scene positional, which is what the
  plan now says.
- "Unit 2's `ViewMode` ordering is a forward reference" — it is not; Unit 2
  declares it and Unit 3's `view.ts` re-exports it, a backward import. The
  feasibility reviewer confirmed this itself.
