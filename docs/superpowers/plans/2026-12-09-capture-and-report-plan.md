# Capture and report — Implementation Plan

**Design**: `docs/superpowers/specs/2026-12-09-capture-and-report-design.md` (Rev 1)
**Requirements**: `docs/superpowers/requirements/2026-12-09-bug-capture-requirements.md` (Rev 2)
**Branch**: `docs/capture-affordance-brainstorm`, to be rebased onto
`web/recording-button` before WU1.
**Units**: 7, in dependency order.

TDD throughout: each unit writes its failing test first, then the minimum
implementation, then commits. No `--no-verify`, no skipped gates.

**Gate status**: this plan needs the `plan-review-gate` (feasibility,
completeness, scope) before execution, per `AGENTS.md`. It has not been through
it yet.

---

## 0. What this plan revises, and two errors it corrects

Three things were found while planning, and none of them are cosmetic.

### 0.1 The test-churn count in the design is wrong — it is 22, not 4

Design §10 says the rename breaks "exactly four" lookups on
`{ name: 'Record a video' }`. Measured:

| File | Occurrences |
|---|---|
| `src/ui/shell/TopBar.test.tsx` | 4 |
| `src/ui/recording/RecorderButton.test.tsx` | 10 |
| `e2e/43-recording.spec.ts` | 8 |
| **Total** | **22** |

`RecorderButton.tsx` holds the other 2 (`aria-label` and a doc comment). The
design's sentence must be corrected before review, and the plan's WU4 budget
reflects 22.

### 0.2 The design overrides the accessible name; it should not

Design §7.1 gives the control
`aria-label="Something wrong? Show what went wrong"` over visible text
"Something wrong?". That is legal (the accessible name contains the visible
string) but it is a needless second string to keep in sync, and it is the exact
mechanism that makes WCAG 2.5.3 violations easy to introduce later.

**Revision: no `aria-label` at all.** The visible text is "Something wrong?"; the
chevron is `aria-hidden`; `aria-haspopup="true"` and `aria-expanded` say it opens
something. Accessible name is then exactly the visible text, which satisfies
Label in Name by construction.

### 0.3 Two lint rules decided the shape of WU3 and WU5

Read `frontend/oxlint.config.ts` before writing either, because both would have
been written wrong:

- **`jsx-a11y/no-static-element-interactions` with `handlers: ['onClick', …]`**
  (`oxlint.config.ts:87-89`). A `<canvas>` or `<div>` may **not** carry
  `onClick`. It may carry `onPointerDown`/`onPointerMove`, which are not in the
  handler list. So the marks canvas takes **pointer events only**, and a click
  is recognised as pointerdown+pointerup within a slop distance. Do not reach for
  `onClick` and then add an eslint-disable.
- **`requestAnimationFrame` is a restricted global in `core/`**
  (`oxlint.config.ts:51`). The still device's frame wait therefore lives in
  `ui/platform/`, not in `core/`. `core/bugreport/marks.ts` stays pure geometry
  with no waiting at all.

---

## 1. Requirement → work unit

| Requirement (Rev 2) | Unit |
|---|---|
| §1 control: label, panel, hover/click/focus, teaching lines | WU4 |
| §2 screenshot path | WU3 (device), WU5 (canvas), WU6 (screen) |
| §3 recording path | WU2 (cap), WU6 (screen) |
| §3.5 / D1 cap 120 s + countdown | WU2 |
| §4 compose screen | WU6 |
| §4a handoff, two buttons | WU1 (URL), WU6 (buttons) |
| §5 redaction + annotation, pixel destruction | WU1 (model), WU5 (canvas) |
| §6 closed fact set | WU1 |
| A1 keyboard | WU1 (stepping), WU4, WU5, WU7 |
| A2 no implicit capture/transmission | WU7 (T-R3), WU6 (URL discipline) |
| A3 public-means-public | WU6 |
| A4 layout at 390 px | WU4 (panel), WU7 (check) |
| A5 human authorship | WU1 (no prose generation) |
| Done-when 1-14 | §4 below |

---

## WU1 — `core/bugreport/`: the pure half

**Files** (all new): `core/bugreport/report.ts`, `report.test.ts`, `marks.ts`,
`marks.test.ts`, `limits.ts`, `limits.test.ts`.

No DOM, no React, no `ports`. Node test group, `testTimeout: 1000`.

### `report.ts`

```ts
export type PageName = 'start' | 'session' | 'fork' | 'automation' | 'settings'
  | 'health' | 'files' | 'machines' | 'harness' | 'tab'

export type BugFacts = {
  version: string | null
  page: PageName
  sessionId: string | null
  at: number
  failure: { code: string; sentence: string } | null
  browser: { name: string; major: string } | null
  capture: { kind: 'still' | 'video'; ms?: number; bytes?: number } | null
}

export function bugReport(f: BugFacts, summary: string, comment: string): BugReport
export type BugReport = { rows: [string, string][]; title: string; text: string; leftOut: string }
```

`rows` is built from a **closed literal list**, exactly as `setupReport` does
(`core/setup/report.ts:71-89`): each entry is pushed only when non-null, and
there is no loop over object keys. A field that is not in the literal cannot
appear.

`title`: the trimmed summary, or `'A problem with Seal Harness'` when empty.
Never generated prose.

**RED** — `report.test.ts`, and the negative assertions are the point:

1. `version` null → no version row, and `text` has no `Version:` line.
2. All seven fields non-null → exactly seven rows, in the declared order.
3. **T-R4a**: `text` does not contain the string `'session title'` and does not
   contain a title passed nowhere — this is really an absence test, so instead
   assert: given a `BugFacts` built from an object that *has* a `title` and a
   `url` property, `JSON.stringify` of the result never contains them. (Type
   excess-property checking does the rest; the test pins the runtime shape.)
4. **T-R4b**: `leftOut` names the title, the page address, file paths and the
   transcript.
5. `summary` with surrounding whitespace becomes the trimmed title; empty
   summary becomes the fallback; a 300-character summary is **not** truncated
   here (that is `limits.ts`'s job, and doing it twice is how the two disagree).
6. `comment` appears after the rows, separated by a blank line.

### `marks.ts`

```ts
export type Mark =
  | { kind: 'redact'; x: number; y: number; w: number; h: number }
  | { kind: 'arrow'; x: number; y: number; tx: number; ty: number }

/** A point in 0..1 of the image. */
export type Point = { x: number; y: number }

export function clamp(p: Point): Point
export function nudge(p: Point, dx: number, dy: number, coarse: boolean, size: { w: number; h: number }): Point
export function normalise(a: Point, b: Point): { x: number; y: number; w: number; h: number }
export function addMark(list: Mark[], m: Mark): Mark[]
export function undo(list: Mark[]): Mark[]
```

Everything is normalised coordinates. `normalise` handles a drag from any corner
(the second point may be up and to the left), and a zero-area box is rejected so
a stray `Enter` does not add an invisible mark.

`nudge` moves by a step expressed in **image pixels** and converted using `size`,
so a 1-pixel move is 1 image pixel at any zoom.

**RED**: a drag from bottom-right to top-left yields a positive `w`/`h`; `clamp`
pins 0..1; `nudge` with `coarse` moves 10 image px and fine moves 1; `undo` on an
empty list returns the same list; a zero-area `normalise` is rejected.

### `limits.ts`

```ts
export const URL_BUDGET = 7000
export type UrlOutcome =
  | { ok: true; href: string; truncated: null }
  | { ok: true; href: string; truncated: { dropped: 'comment' | 'details' } }
  | { ok: false; why: 'too-long' }

export function blankIssueUrl(repo: string, r: BugReport, budget?: number): UrlOutcome
export function formUrl(repo: string): string
```

**RED**:

1. A small report produces a URL under budget with `truncated: null`, containing
   `title=` and `body=`, both percent-encoded.
2. A long comment truncates on a word boundary, sets `truncated.dropped ===
   'comment'`, and appends the fixed marker.
3. A comment that still overflows after truncation drops the details section and
   sets `'details'`.
4. A pathologically long summary — summary is **truncated last**, and the title
   is capped at `SUMMARY_MAX = 120` characters with no marker (a title with
   "[cut here]" is worse than a short one).
5. Over budget even after everything → `{ ok: false, why: 'too-long' }`.
6. **The full text is never lost**: for every case above that returns `ok: true`,
   the *unt truncated* comment is recoverable from `r.text` — asserted by
   checking `r.text` still contains the original comment. This is the invariant
   that makes truncation safe, and it is asserted rather than assumed.
7. `formUrl` contains `template=bug_report.yml` and **no `body=` and no
   `title=`** (Done-when 10).
8. `encodeURIComponent` handles `&`, `#`, `+`, newlines and non-ASCII in the
   comment without breaking the query.

**DoD**: all three test files pass in Node with no DOM; `tsc` clean; the four
files contain no `window`, `document`, `navigator`, `setTimeout`,
`requestAnimationFrame` or `Date.now`.

---

## WU2 — the cap: 120 s and a visible countdown

The only unit that touches a shipped file. It is first because it is independent
of everything else and it is the one requirement that changes an existing
constant with existing tests.

**Files**: `core/recording/recorder.ts` (two constants),
`core/recording/recorder.test.ts` (the cap cases),
`ui/recording/RecorderButton.tsx` (the countdown), a new view test.

```ts
export const MAX_RECORDING_MS = 120_000
/** The final stretch, counted down visibly. */
export const COUNTDOWN_MS = 15_000
```

**RED**:

1. `recorder.test.ts` — the four existing cap cases (`:76-118`) move from
   `60_000` to `MAX_RECORDING_MS` and keep passing. **Do not hardcode 120_000 in
   the tests**; the original bug this prevents is a test that agrees with a
   constant it duplicates.
2. New: `elapsedMs` is clamped to `MAX_RECORDING_MS` exactly, not `60_000`.
3. View: `RecorderButton` shows `-0:15` … `-0:01` when `MAX_RECORDING_MS -
   elapsedMs <= COUNTDOWN_MS`, and the plain `mm:ss` figure before that.
4. View: the countdown element is **still `aria-hidden`**, and the number of
   `role="status"` announcements over a 120-second fake run is **three** (start,
   first countdown tick, stop) — not 120. This is the regression the design §4
   decision exists to prevent, and it needs a test because the easiest
   implementation is to announce the timer.

**GREEN**: two constants; the countdown derived in render from
`MAX_RECORDING_MS - elapsedMs`; a `countdownNote()` pure helper in the view's own
module if the threshold logic needs more than one condition.

**Rejected in the design, do not re-open**: a `countdown` boolean in
`RecorderState`.

**DoD**: `recorder.test.ts` green with the new constant; the three-announcement
test passes; `43-recording.spec.ts`'s existing timer assertions
(`time[data-clock]` reads `00:00` then changes) still pass unmodified — if they
do not, the countdown changed the element the test reads and the element must be
kept separate.

---

## WU3 — the still device

**Files**: `ui/platform/captureRefusal.ts` (new), `captureRefusal.test.ts` (new),
`ui/platform/screenshotDevice.ts` (new),
`screenshotDevice.browser.test.tsx` (new).

### `captureRefusal.ts`

```ts
export function refusal(name: string | undefined): StartRefusal
```

One function, extracted from `recordingDevice.ts:52-54`'s inline ternary, so the
two devices cannot disagree about which browser errors mean "you dismissed it".
`recordingDevice.ts` then imports it — a **two-line edit to a shipped file**, and
the only one.

**RED**: `NotAllowedError` and `AbortError` → `'dismissed'`; `NotReadableError`,
`InvalidStateError`, `TypeError`, `undefined` → `'failed'`.

### `screenshotDevice.ts`

```ts
export const FRAME_DEADLINE_MS = 2000
export const MAX_STILL_BYTES = 8_000_000
export const STILL_TYPES: readonly ['image/png']

export interface StillDevice {
  support(): RecordingSupport
  grab(): Promise<{ bitmap: ImageBitmap; width: number; height: number }>
}
export const browserStill: StillDevice
```

**RED** (browser project, real Chromium + WebKit, `canvas.captureStream()`
stubbed in for `getDisplayMedia` as `43-recording.spec.ts` already does):

1. `support()` is `'ok'` with the APIs present; `'insecure'` when
   `isSecureContext` is false; `'unsupported'` when `getDisplayMedia` is absent.
2. `grab()` returns a bitmap whose `width`/`height` equal the source canvas's.
3. **Every track is stopped on success** — assert via the stub's
   `getTracks().every(t => t.readyState === 'ended')`.
4. **Every track is stopped when the frame never arrives** — a stream whose video
   track never produces a frame hits `FRAME_DEADLINE_MS` and throws `'failed'`,
   and the tracks are still stopped. This is the leak the design calls out.
5. A rejected `getDisplayMedia` throws `'dismissed'` and creates no tracks.

**GREEN**: `getDisplayMedia({video: true, audio: false})` → detached `<video>` →
`play()` → wait for `videoWidth > 0 && readyState >= 2` on `requestAnimationFrame`
with a `FRAME_DEADLINE_MS` deadline → `drawImage` into an offscreen canvas →
`createImageBitmap` → `stopTracks` in a `finally`.

**Rejected in the design, do not re-open**: `ImageCapture.grabFrame()`,
`preferCurrentTab`, grabbing the first `MediaRecorder` chunk.

**DoD**: 5 assertions in both browsers; `grab()` is never called by anything yet.

---

## WU4 — the control and the panel

**Files**: `ui/capture/CaptureControl.tsx` (new), `CaptureControl.test.tsx` (new),
`ui/capture/CapturePanel.tsx` (new), `CapturePanel.test.tsx` (new),
`ui/capture/context.tsx` (new — the `CaptureSession` store),
`ui/shell/TopBar.tsx` (swap one component),
`ui/recording/RecorderButton.tsx` (becomes the recording *item*: export a
`startRecording` action and the recording indicator, delete the entry button),
`ui/shell/TopBar.test.tsx` (4 lookups + the adjacency test),
`ui/recording/RecorderButton.test.tsx` (**10 lookups; keep the 6 state-machine
tests by driving the recorder directly rather than through the entry button**),
`src/styles/app.css` (`.cap`, `.cap-panel`).

### Structure

```tsx
<div className="cap" onPointerEnter={…} onPointerLeave={…} onFocus={…} onBlur={…} onKeyDown={…}>
  {recording ? <RecordingIndicator/> : (
    <>
      <button className="btn btn-sm" aria-haspopup="true" aria-expanded={open}>
        <AlertGlyph/>Something wrong?<ChevronDown/>
      </button>
      {open ? <CapturePanel/> : null}
    </>
  )}
</div>
```

**The recording indicator replaces the panel entirely, as today.** Frozen
requirement §3 says the dot, the timer and Stop appear while recording; the panel
must not be reachable then. This keeps `43-recording.spec.ts`'s `'Recording.'` and
`'Stop recording'` assertions and the focus-moves-to-Stop test working unchanged.

**RED**:

1. The control's accessible name is exactly `'Something wrong?'` — no
   `aria-label` override (revision 0.2), so `getByRole('button', { name:
   'Something wrong?' })` finds it and a regex `^Something wrong\?$` confirms no
   extra words.
2. `aria-haspopup="true"`, `aria-expanded` false then true.
3. Opens on **pointer enter** with `pointerType: 'mouse'`; does **not** open on
   enter with `pointerType: 'touch'` (the tap-open-then-close bug).
4. Opens on **click** when closed; a click never closes an open panel.
5. Opens on **focus** (Tab to it) and the panel's items are then reachable by
   Tab.
6. Escape closes and returns focus to the button, and **the panel does not
   reopen from the focus it just restored** (the `afterEscape` latch).
7. An outside `pointerdown` closes it.
8. The two teaching sentences appear **verbatim** (D7): asserted as literal
   strings, one test each, so a copy edit fails a test rather than shipping.
9. Both items present; with `support() === 'unsupported'` for video and `'ok'`
   for still, the video item is `disabled` **with its reason in text** and the
   still item is enabled.
10. Neither supported → both disabled, and `.rec-note` is not rendered by the
    panel (it is `CaptureFlow`'s, WU6) but `CapturePanel` does not pretend.
11. At 390 px, no descendant of `.cap-panel` has
    `getBoundingClientRect().right > clientWidth` — the panel's own assertion,
    in a jsdom-level approximation here and for real in WU7.

**GREEN**: adopt `SessionMarkMenu`'s structure exactly —
`pointerType === 'mouse'` gate, `onFocus`/`onBlur`, `afterEscape` latch,
outside-`pointerdown` listener, `role="group"`, Escape restores focus. **No close
delay** (design §7.1 correction). Wide layout: `position: absolute; top: 100%;
right: 0` against a `position: relative` wrapper. Narrow: `position: fixed;
left: 8px; right: 8px`.

### The `RecorderButton.test.tsx` problem, and how to keep the coverage

Ten of its occurrences are the entry button. Six of its tests are about the state
machine's *view* (Stop replaces the button, focus moves, `00:03`, the name never
changes while recording, Stop ends it). Those are still true and still valuable;
they should be rewritten to drive `createRecorder` directly and render
`<RecordingIndicator/>`, rather than deleted with the button. **Deleting them
would silently drop the `aria-hidden` timer coverage that WU2 relies on.**

### Adjacency test

`TopBar.test.tsx:79`'s `record.nextElementSibling` must become an assertion on
the `.cap` wrapper, with a comment saying why the wrapper — and not the button
inside it — is the thing that sits in the row.

**DoD**: 11 red assertions green; the six rewritten state tests green; `TopBar`
renders the control in both layouts; `tsc` clean.

---

## WU5 — the marks canvas

**Files**: `ui/capture/MarksCanvas.tsx` (new), `MarksCanvas.test.tsx` (new, jsdom
for structure), `MarksCanvas.browser.test.tsx` (new — the real assertions).

**Pointer events only** — `onPointerDown`/`onPointerMove`/`onPointerUp`. `onClick`
on a `<canvas>` fails `no-static-element-interactions` (see 0.3).

**RED** (browser project, because jsdom has no real canvas):

1. **T-R1** — a redaction over a region: export, decode the PNG with `pngjs`
   (already a devDependency), and assert the pixels in that region are exactly
   `#000000` **and** that the pixel underneath is no longer the source colour.
   Asserting "a rectangle exists in the model" is the bug this test exists to
   catch.
2. **T-R2** — an annotation plus a redaction: the decoded PNG contains the
   mark's colour **and** the black region.
3. Export is `image/png` and its dimensions equal the source's.
4. Undo removes the last mark and the redraw shows the underlying pixel again.
5. A drag from any corner yields a positive-area box on screen.
6. **Keyboard**: focus the canvas, `2` selects the arrow tool, arrows move the
   crosshair, `Enter` twice commits, `Backspace` undoes. Asserted on the model,
   plus on a live region's text changing at most 4 times per second.
7. `bitmap.close()` is called on unmount — asserted with a spied bitmap.
8. Rendering the canvas twice with two different bitmaps does not accumulate
   (design risk 3).

**GREEN**: the canvas's backing store is `bitmap.width × bitmap.height`; every
paint is `drawImage(bitmap)` then marks; export is `toBlob` **of that canvas**.
Marks are painted with `fillStyle '#000'` and **no** `globalAlpha`. The annotation
colour is one constant.

**DoD**: 8 assertions in both browsers; no `onClick` on the canvas; `grep` for
`globalAlpha` in the file returns nothing.

---

## WU6 — the compose screen and the handoff

**Files**: `ui/capture/ComposeScreen.tsx` (new), `ComposeScreen.test.tsx` (new),
`ui/capture/CaptureFlow.tsx` (new — replaces `TopBar`'s preview decision),
`ui/shell/TopBar.tsx` (second swap), `ui/capture/context.tsx` (store wiring).

### Layout order (design §5.2)

`<h2>Report a problem</h2>` → public warning → capture → tools → summary →
comment → details `<details>` → actions.

**RED**:

1. **T-R7 (Done-when 7)**: the public warning's text is rendered, and it is
   **not** inside the `<details>` element — asserted by
   `expect(details).not.toContainElement(warning)`. Also asserted to come before
   the summary input in DOM order.
2. The security-contact link's `href` equals the URL in
   `ISSUE_TEMPLATE/config.yml` (read from the file at test time, so the two
   cannot drift).
3. **Summary and comment start empty**; nothing is prefilled.
4. The `<details>` summary states the number of facts; opened, it shows exactly
   the rows in `report.rows`.
5. **Done-when 6**: the report text contains none of: a session title, a `?`
   query, a `/` -prefixed path, the raw user agent. One assertion per exclusion,
   against `report.text` **and** against the URL built for the handoff.
6. Save writes a file (still: `seal-screenshot-*.png`; video:
   `seal-recording-*.webm`), and the dialog stays open (Save is not Close).
7. Copy image is present only for a still.
8. The primary handoff **copies first, then navigates** — asserted by ordering:
   the clipboard write is called before `open`.
9. When the clipboard is refused, an inline textarea appears with the full text
   and the handoff button still works.
10. Escape with text or marks present **asks** before closing; with neither, it
    closes.
11. Focus lands on the summary field on open.
12. `CaptureFlow`: `ready` + bytes → `ComposeScreen`; `ready` + `bytes === null` →
    `RecordingPreview` (unchanged); otherwise → `RecorderNote`.

**GREEN**: the dialog in `.scrim`/`.dialog`; `width: 720, maxWidth: 100%`; the
capture pane `max-height: 40vh`; `MAX_STILL_BYTES` downscaling once with a notice;
the two handoff buttons built from `blankIssueUrl`/`formUrl` with
`repo = 'seal-harness/seal-harness'`; the clipboard-refused path reusing
`ReportDialog`'s treatment.

**DoD**: 12 assertions green; `tsc` clean; the compose screen imports
`blankIssueUrl`/`formUrl` from core and makes no request of its own.

---

## WU7 — lint, e2e, styles, and the checks only e2e can make

**Files**: `frontend/oxlint.config.ts` (three patterns),
`lint-fixtures/src/core/bugreport/**` (new), `lint-fixtures/src/ui/capture/**`
(new), `lint-fixtures/src/ui/platform/screenshotDevice.ts` (new),
`scripts/lint-selftest.mjs` (new expectations), `e2e/44-capture-report.spec.ts`
(new), `e2e/43-recording.spec.ts` (8 lookups), `frontend/src/styles/app.css`
(final `.cap`/`.cap-panel`/`.compose` rules).

### Lint

```ts
{ files: ['**/src/core/bugreport/**'], /* core set + no console, no upload, no api import */ },
{ files: ['**/src/ui/capture/**'], /* app set + no console/storage, no upload, no api import */ },
{ files: ['**/src/ui/platform/screenshotDevice.ts'], /* the recordingDevice treatment */ },
```

**Do not forget the "did the override lose a rule" check.** Adding a `fetch(` to
a fixture under `core/bugreport/` must be rejected, then removed. That check is
what caught `ui/platform/**` letting `fetch` through, and each new pattern needs
it repeated.

**RED**: the self-test fails until the three fixtures and their expectations
exist; it passes when every rule fires.

### e2e — `44-capture-report.spec.ts`

1. **T-R3 (Done-when 9)**: reuse `43-recording.spec.ts`'s `watchNetwork` and its
   URL-diff technique. Baseline after boot, then open the panel, take a still,
   redact, annotate, type, hand off — and assert the added-URL set is empty
   **excluding the deliberate `github.com` navigation**, which must be asserted
   to be exactly one navigation to a URL whose path is `/seal-harness/seal-harness/issues/new`.
   The exclusion is the delicate part: assert the *shape* of the one allowed
   entry rather than filtering by substring, or the test passes for the wrong
   reason.
2. **T-R6 (Done-when 11)**: keyboard only, from `Tab` to the control through to
   the handoff — including `Enter`/arrows to place a redaction box. No
   `page.click` anywhere in the test.
3. **T-R8 (Done-when 10)**: the secondary button opens
   `?template=bug_report.yml` with no `title` and no `body`.
4. **T-R7 (Done-when 12)**: at 390, 1100 and 1440 px, open the panel and assert
   no `.cap-panel *` right edge exceeds `clientWidth`; then repeat with the
   compose screen open.
5. **Done-when 13**: on a stubbed insecure context, both items explain themselves
   and start nothing. (`43-recording.spec.ts` covers the video half today.)
6. The screenshot path end to end: stub `getDisplayMedia` with a canvas showing
   **a known colour and a known "secret" region**, redact the region, save, read
   the downloaded PNG with `pngjs`, and assert the region is black. This is the
   only test that proves the whole chain in a real browser.

### Styles

`.cap { position: relative; display: flex; }`,
`.cap-panel { position: absolute; top: 100%; right: 0; z-index: 6; … }`,
`.seal.is-narrow .cap-panel { position: fixed; left: 8px; right: 8px; }`.
No new colour tokens; reuse `--surface`, `--control`, `--warn`.

**DoD**: lint self-test proves all rules fire including the three new patterns;
7 e2e tests green; `npm test` green; `43-recording.spec.ts` green with only its
8 name lookups changed.

---

## 2. The full-suite gate

Before the PR, on this branch, all of:

- `npm test` — core, ui, and the pinned-deps + lint steps.
- `npm run test:browser` — Chromium **and** WebKit.
- `make e2e` — including the new `44-capture-report.spec.ts`.
- `npm run test:visual` — **cannot run here**: `scene.ts:54` reads
  `reference/${process.platform}` and only `reference/linux` exists, and the
  check runs only on Linux in CI. The top bar changes in **every** scene, so this
  check *will* fail on CI until `differences.md` is regenerated. Treat that as
  expected output requiring a decision (regenerate and record why, or add an
  `approved.json` entry with a name and a reason — `approval.ts:21-25`), not as a
  failure to fix by loosening the gate.
- `cabal build all && cabal test && hlint` — no Haskell changes, but the gate
  runs them.
- `make check`.

---

## 3. The human gate (Done-when 14)

Not automatable, and not to be claimed by an agent. A person must, in a real
browser at a real origin:

1. Take a screenshot of a page showing something that **should not be shared**.
2. Redact it, save it, open the saved PNG, and confirm the region is gone —
   **not** that the app drew a box.
3. Record a reproduction with the panel, stop it, and confirm the file plays.
4. File nothing; just confirm the URL it offers carries the summary and comment.

The PR stays a draft until this is done, per `AGENTS.md`.

---

## 4. Done-when → evidence

| # | Requirement | Evidence |
|---|---|---|
| 1 | control in both layouts, hover/click/focus, Escape | WU4 tests 2-7; WU7 §7 |
| 2 | both paths + teaching lines verbatim | WU4 tests 8, 9 |
| 3 | redaction changes exported pixels | WU5 T-R1; WU7 §6 end to end |
| 4 | video reaches compose, Save/Discard | WU6 test 6, 12 |
| 5 | cap 120 s + countdown, 3 announcements | WU2 |
| 6 | exactly §6 facts, no title/query/path/UA | WU1 T-R4; WU6 test 5 |
| 7 | public note visible, contact link | WU6 T-R7 |
| 8 | tools distinct, both in the file | WU5 T-R2; WU6 test 7 |
| 9 | no request carries bytes | WU7 T-R3 |
| 10 | handoff against the real tracker | WU1 test 7; WU7 T-R8 |
| 11 | keyboard-only | WU5 test 6; WU7 T-R6 |
| 12 | 390 px with panel open | WU4 test 11; WU7 T-R7 |
| 13 | `http://` explains, starts nothing | WU7 §5 |
| 14 | a human did it | §3, by hand |

---

## 5. Risks during execution

1. **`TopBar.test.tsx`'s adjacency test is the canary.** If it is "fixed" by
   loosening it rather than by asserting on the wrapper, the intent ("the control
   is immediately left of Sign out") is lost. Rewrite the mechanism, keep the
   intent, say so in a comment.
2. **WU4 deletes a component other tests import.** `RecorderButton` is imported
   by `TopBar.tsx` and its own test only. Check for others before deleting; the
   six state tests must be *moved*, not dropped.
3. **The e2e URL-diff will get this wrong once before it gets it right.** The
   deliberate `github.com` navigation is a request the idle page never made, so a
   naive diff fails. Assert the one allowed entry's shape; do not filter by
   substring.
4. **`pngjs` decoding in the browser project** — `pngjs` is a Node library.
   `MarksCanvas.browser.test.tsx` runs in a real browser and cannot import it
   directly. Options: assert on `canvas.toDataURL()` parsed in the Node-side
   harness, or move the pixel assertion to e2e (where `pngjs` already works in
   `43-recording.spec.ts`'s download path). **Decide this in WU5, before writing
   the test** — it is the one place this plan could stall.
5. **The visual check will be red** (§2). Plan for the decision, do not discover
   it at PR time.
6. **The 120-second cap means a longer recording e2e** if anyone writes one.
   Keep the fake clock for cap tests; do not wait two real minutes in a test.
