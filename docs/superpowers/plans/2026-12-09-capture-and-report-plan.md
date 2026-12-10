# Capture and report — Implementation Plan

**Design**: `docs/superpowers/specs/2026-12-09-capture-and-report-design.md` (Rev 1)
**Requirements**: `docs/superpowers/requirements/2026-12-09-bug-capture-requirements.md` (Rev 2)
**Branch**: `docs/capture-affordance-brainstorm`, rebased onto
`web/recording-button` before WU1.
**Units**: 7, in dependency order.
**Gate status**: **Rev 3 — round 2 of the plan review gate FAILed on Completeness
and Scope (Feasibility timed out).** Every blocking finding was verified against
the source and accepted; round 1's repairs are in §0, round 2's are marked inline
as "round 2". One disagreement is rebutted (§0.2). One question that would change
the requirements is raised rather than assumed (§6).

TDD throughout: each unit writes its failing test first, then the minimum
implementation, then commits. No `--no-verify`, no skipped gates.

---

## 0. Round 1 findings, and what changed

### 0.1 Accepted and fixed

| # | Finding | From | Fix |
|---|---|---|---|
| 1 | `scripts/lint-selftest.mjs` does not exist; the gate-wired script is `scripts/lint/selftest.mjs` under `frontend/` (`package.json:10`) | Feas | WU7 path corrected |
| 2 | `pngjs` cannot be imported in `*.browser.test.tsx` (no Node polyfill; `vite.config.ts` has no alias) — and the plan deferred the decision | Feas, Comp | **Decided:** the browser test proves compositing with `ctx.getImageData` (no pngjs); **e2e** proves the exported bytes with pngjs. Two tests, two claims, neither deferred. §WU5, §WU7 |
| 3 | `watchNetwork` is unexported inside a spec; importing it re-registers that spec's tests | Feas | Extracted to a new `e2e/net.ts`; WU7 file list updated |
| 4 | Per-item `support()` has no seam; `Recorder` exposes none and `RecorderEnv` carries none | Feas, Comp | `RecorderEnv` gains `supports` and `still`; `InjectedRecorderProvider` defaults them, so **`TopBar.test.tsx` needs no new provider** |
| 5 | Discard is required by §3.3 and Done-when 4 but absent from the compose screen | Comp, Scope | Added as a control and a test (WU6 test 13) |
| 6 | "Remove all" is required twice by §5 and has no plan work at all | Comp, Scope | `clear()` added to `marks.ts`, a button, and WU5 test 9 |
| 7 | The fixed "a video cannot be redacted" sentence has no home | Comp, Scope | WU6 test 14 |
| 8 | Done-when 8's distinctness/ordering/labelling half is unaddressed, and "Black boxes hide. Arrows only point." appears nowhere | Comp, Scope | WU5 test 10 and WU6 test 15 |
| 9 | Nothing assembles `BugFacts`; `browser` has no producer, and `versionText`/`utc` appear nowhere | Comp, Scope | New `core/bugreport/userAgent.ts` (pure) + `ui/capture/facts.ts` (WU6 files), WU6 test 16 |
| 10 | "Copy summary and comment" is a required standalone action with no home | Scope | WU6 test 17 |
| 11 | `43-recording.spec.ts` breaks more than its 8 lookups — `heading 'Recorded video'` (`:63`, `:90`), `Save` focused (`:67`), `Discard` (`:92`) | Comp | WU7 accounts for all of them; §0.3 |
| 12 | `e2e/06-layout.spec.ts:313-331` also sweeps `.topbar *` at 390 px and is unmentioned | Comp | WU7 file list and DoD |
| 13 | WU2's two RED steps are no-ops: `recorder.test.ts` already uses `MAX_RECORDING_MS`, and `:147` already clamps with it | Feas | Rewritten as one RED step and one new assertion |
| 14 | WU2's "three announcements" has no implementation in its GREEN — nothing announces today | Feas | GREEN now specifies the live-region markup |
| 15 | WU3 RED 1 needs an `isSecureContext` stub, unmentioned | Feas | Stated, following `recordingDevice.browser.test.tsx:108-112` |
| 16 | Unverified edge cases: 4K/over-size notice, `ok:false` → Copy-only, second capture while open, `createImageBitmap` absent, A3's "upload" word rule | Comp | WU3 test 6, WU5 test 11, WU6 tests 18-20 |

### 0.2 Rebutted

**"Scope creep: `MAX_STILL_BYTES` downscaling contradicts Out-of-scope."** The
reviewer is right that halving the long edge is an edit to the captured PNG beyond
marks, and that the baseline's Out-of-scope forbids it. **The finding is accepted,
not rebutted:** downscaling is **removed** from the plan and from the design. An
oversize still is reported and the person is told to re-take, which edits nothing.
This is an error I introduced in the design, not a baseline problem.

One genuine rebuttal remains. **"Three lint patterns where A2 mandates one."**
A2 says the *compose screen* must join the override set. It cannot: `ui/capture/**`
holds the compose screen, the canvas and the control, and `core/bugreport/**`
builds the URL that carries the person's words — that module needs the
no-request/narrowing rules at least as much as the compose screen does.
`ui/platform/screenshotDevice.ts` needs the `recordingDevice` treatment for the
same reason that file has it: it owns a captured stream. The count is three
because the code is in three places; the invariant is one.

### 0.3 The count that was wrong twice

Design §10 said the rename breaks "exactly four" assertions. Round 1 measured 22
name lookups **and** four non-name assertions in `43-recording.spec.ts` that break
because `ready` + bytes now routes to the compose screen:

| `43-recording.spec.ts` | Line | What breaks |
|---|---|---|
| `heading 'Recorded video'` | `:63`, `:90` | the compose screen's heading is "Report a problem" |
| `getByRole('button', { name: 'Save' })).toBeFocused()` | `:67` | focus lands on the summary field |
| `getByRole('button', { name: 'Discard' })` | `:92` | the compose screen's control is now present — see 0.1 #5 |

So the churn is **22 name lookups + 4 behaviour assertions across 3 files**
(`TopBar.test.tsx`, `RecorderButton.test.tsx`, `43-recording.spec.ts`, plus
`06-layout.spec.ts` untouched but now newly relevant). The plan budgets this
explicitly instead of calling it a rename.

### 0.4 Two lint facts that decide the shape of WU3 and WU5

- **`jsx-a11y/no-static-element-interactions`** with `handlers: ['onClick', …]`
  (`oxlint.config.ts:72,90`) bans `onClick` on a `<canvas>` or `<div>`. Pointer
  handlers are not in that list, so the canvas takes **pointer events only** and
  recognises a click as pointerdown+pointerup within a slop. No `eslint-disable`.
- **`requestAnimationFrame` is core-restricted** (`oxlint.config.ts:49-52`), so the
  still device's frame wait lives in `ui/platform/`, and
  `core/bugreport/marks.ts` stays pure geometry with no waiting.

---

## 1. Requirement → work unit

| Requirement (Rev 2) | Unit |
|---|---|
| US1 / US2a / US2b | WU4 (the control and its teaching lines) |
| §1 control, panel, hover/click/focus | WU4 |
| §2 screenshot path | WU3, WU5, WU6 |
| §3 recording path, §3.3 Save **and Discard**, §3.4 video sentence | WU2, WU6 |
| §4 compose screen, all four actions | WU6 |
| §4a two-button handoff | WU1 (URL), WU6 (buttons) |
| §5 redaction + annotation, distinctness, Remove all, pixel destruction | WU1 (model), WU5 (canvas) |
| §6 closed fact set, including browser **and OS family** | WU1 (pure), WU6 (gathering) |
| A1 keyboard | WU1, WU4, WU5, WU7 |
| A2 no implicit capture or transmission | WU7 (T-R3), WU6 |
| A3 public-means-public, and the word rule | WU6 |
| A4 layout at 390 px | WU4, WU6, WU7 |
| A5 human authorship | WU1 |
| Done-when 1-14 | §4 |

---

## WU0 — the version store (new in Rev 2)

**Files**: `ui/shell/version.ts` (new — a `Store<BuildInfo | null>` created once
per `Ports` in the `recorderFor` style), `version.test.ts` (new), and one provider
line where `RecorderProvider` is mounted.

Round 2 found the compose screen's `version` input had no producer that did not
break something. `getVersion` is a real `GET /api/version`
(`core/api/version.ts:8-9`), fetched per-mount by `ReportDialog.tsx:23`. Calling it
from the compose screen would make a request at exactly the moment WU6's DoD and
two e2e network assertions say nothing is requested.

So it is fetched **once at boot**, before any baseline those tests take, and read
from a store. **RED**: the store is `null` before the request resolves and holds
the `BuildInfo` after; a failed request leaves it `null` rather than throwing; the
request is made **once** however many times it is read; `TopBar`'s `VERSION =
'v0.1.0'` constant (`TopBar.tsx:41`) reads the store when it has a value and falls
back to the constant when it does not — which also removes a hardcoded string that
was already stale.

**DoD**: 4 assertions; exactly one `GET /api/version` at boot, asserted against the
fake ports' request list.

---

## WU1 — `core/bugreport/`: the pure half

**Files** (new): `report.ts`, `report.test.ts`, `marks.ts`, `marks.test.ts`,
`limits.ts`, `limits.test.ts`, `userAgent.ts`, `userAgent.test.ts`.

No DOM, no React, no `ports`, no `navigator`. Node group, `testTimeout: 1000`.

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
  browser: { name: string; major: string; os: string } | null
  capture: { kind: 'still' | 'video'; ms?: number; bytes?: number } | null
}

export function bugReport(f: BugFacts, summary: string, comment: string): BugReport
export type BugReport = { rows: [string, string][]; title: string; text: string; leftOut: string }
```

`rows` is a **closed literal list**, as `setupReport` does
(`core/setup/report.ts:75-86`): entries pushed only when non-null, no key loop.

**Note the corrected shape:** `browser` now carries `os`, because §6 requires
"Browser **and OS family** … name + major version only". Round 1 caught that the
first draft dropped it.

`title`: the trimmed summary, or `'A problem with Seal Harness'` when empty.

**RED** (`report.test.ts`):

1. `version` null → no version row.
2. All fields non-null → one row per §6 field, in declared order, and the browser
   row reads e.g. `Firefox 121 on macOS`.
3. **T-R4a**: build facts from an object carrying extra `title` and `url`
   properties; `JSON.stringify(report)` never contains either value.
4. **T-R4b**: `leftOut` names the title, the page address, file paths and the
   transcript.
5. `summary` trimmed → title; empty → fallback; a 300-char summary is **not**
   truncated here (`limits.ts` owns that; doing it twice is how they disagree).
6. **The body is comment-first, per §4a** (`requirements:192-195`): the summary
   as the title, **the comment as the first paragraph**, then an
   `## Automatic details` section, then a line telling the person to **drag the
   saved capture into the box**. The first draft put the rows first, had no
   heading and no drag line — round 2 caught all three. `text` is:

   ```
   <comment>

   ## Automatic details
   <rows, one `k: v` per line>

   Drag the saved capture into this box before filing — a link cannot carry the
   file.
   ```

   With an empty comment the paragraph is omitted and the heading kept, so a
   person who only wants the facts still gets a valid body.

### `userAgent.ts` — the reducer §6 needs, made pure

```ts
/** Reduced to a family name and a major version, plus an OS family. Anything
 *  unrecognised is null rather than the raw string. */
export function reduceUserAgent(ua: string): { name: string; major: string; os: string } | null
```

Pure `string → value`, so it is Node-testable and `report.ts` never touches
`navigator`. **RED**: Chromium, Firefox, Safari/WebKit and an iPhone UA each
reduce to the expected family + major + OS; an unrecognised string → `null`; a
version with no major → `major: '0'`; the output never contains the full UA.

### `marks.ts`

```ts
export type Mark =
  | { kind: 'redact'; x: number; y: number; w: number; h: number }
  | { kind: 'box'; x: number; y: number; w: number; h: number }
  | { kind: 'arrow'; x: number; y: number; tx: number; ty: number }
export type Point = { x: number; y: number }

export function clamp(p: Point): Point
export function nudge(p: Point, dx: number, dy: number, coarse: boolean, size: { w: number; h: number }): Point
export function normalise(a: Point, b: Point): { x: number; y: number; w: number; h: number } | null
export function addMark(list: Mark[], m: Mark): Mark[]
export function undo(list: Mark[]): Mark[]
export function clear(): Mark[]
/** Move a committed mark by a step in image pixels; `at` indexes the list. */
export function moveMark(list: Mark[], at: number, dx: number, dy: number, size: { w: number; h: number }): Mark[]
/** Grow or shrink a committed mark's far corner; redactions and boxes only. */
export function resizeMark(list: Mark[], at: number, dw: number, dh: number): Mark[]
/** Step the selection through the marks; -1 means "nothing selected". */
export function selectMark(at: number, by: 1 | -1, count: number): number
```

All normalised 0..1. `normalise` handles a drag from any corner and returns
`null` for a zero-area box, so a stray `Enter` adds nothing.

**`clear()` exists because §5 requires "Remove all", twice**
(`requirements:223,232`) — round 1's blocking finding 6.

**`box` and the three selection functions exist because round 2 found two gaps.**
§5 defines annotation as "**Boxes and arrows**" (`requirements:228`) and the
Out-of-scope list confirms "Boxes and arrows only" (`requirements:481`) — the
first draft's `redact | arrow` union shipped half the vocabulary. And §5 requires
a mark be "moved and resized with the arrow keys (with and without Shift)"
(`requirements:239-241`), which `nudge` did not do: `nudge` moves the *crosshair*
while placing, not a committed mark.

So a committed mark is **selected** (`selectMark`, Tab / Shift-Tab through the
list), then moved (`moveMark`) or resized (`resizeMark`). A redaction and a box
have a far corner to resize; an arrow has only two endpoints, so `resizeMark`
moves its tip — one rule, three kinds, no special case in the view.

**RED**: reversed drag yields positive `w`/`h`; zero-area → `null`; `clamp` pins
0..1; `nudge` moves 1 image px fine and 10 coarse; `undo` on empty is identity;
`clear` on any list is empty; a `box` normalises like a redaction; `moveMark`
translates every kind and clamps at the edges; `resizeMark` grows a box and moves
an arrow's tip but never lets a width or height go negative; `selectMark` wraps in
both directions and returns -1 for an empty list.

### `limits.ts`

```ts
export const URL_BUDGET = 7000
export const SUMMARY_MAX = 120
export type UrlOutcome =
  | { ok: true; href: string; truncated: null }
  | { ok: true; href: string; truncated: { dropped: 'comment' | 'details' } }
  | { ok: false; why: 'too-long' }

export function blankIssueUrl(repo: string, r: BugReport, budget?: number): UrlOutcome
export function formUrl(repo: string): string
```

**RED**: under budget with `truncated: null`; over budget truncates the comment on
a word boundary with the marker and `dropped:'comment'`; still over drops the
details section with `dropped:'details'`; a pathologically long summary is capped
at `SUMMARY_MAX` with no marker; still over → `{ok:false}`; **for every `ok:true`
case the unt truncated comment is still recoverable from `r.text`** (the invariant
that makes truncation safe, asserted not assumed); `formUrl` carries
`template=bug_report.yml` and **no `title=`/`body=`** (Done-when 10);
`encodeURIComponent` survives `&`, `#`, `+`, newlines and non-ASCII.

**DoD**: all four test files green in Node; `tsc` clean; no `window`, `document`,
`navigator`, `setTimeout`, `requestAnimationFrame` or `Date.now` in any of the
eight files.

---

## WU2 — the cap: 120 s and a visible countdown

**Files**: `core/recording/recorder.ts` (two constants),
`core/recording/recorder.test.ts`, `ui/recording/RecorderButton.tsx`, a new view
test.

```ts
export const MAX_RECORDING_MS = 120_000
export const COUNTDOWN_MS = 15_000
```

**RED** — corrected, because the first draft's two steps were no-ops
(`recorder.test.ts:2` already imports the constant and `:76-118` already use it;
`recorder.ts:147` already clamps with it):

1. The four existing cap cases pass **unchanged** with the new constant — proof
   the tests were written against the constant, not a literal. No edit to them.
2. New: a recording that runs to the cap settles with `ms === MAX_RECORDING_MS`,
   driven by the fake clock, in under 50 ms of real time (never wait 2 minutes).
3. View: `-0:15` … `-0:01` appears when `MAX_RECORDING_MS - elapsedMs <=
   COUNTDOWN_MS`, and the plain `mm:ss` figure before that.
4. View: the countdown element is **still `aria-hidden`**, and over a 120-second
   fake run there are **three** `role="status"` announcements — start, first
   countdown tick, stop — not 120.

**GREEN**: two constants; the countdown derived in render. `RecorderButton`
gains the live region the first draft assumed existed: it does not
(`RecorderButton.tsx:42-50` renders the timer `aria-hidden` with no status role,
and `note()` returns `null` for `recording`, `recorder.ts:70-76`). The markup is
one `role="status"` span whose text changes at start, at the first countdown tick
and at stop — **not** per second.

**Rejected (design, do not re-open)**: a `countdown` boolean in `RecorderState`.

**DoD**: existing cap cases green untouched; the three-announcement test green;
`43-recording.spec.ts`'s `time[data-clock]` assertions still pass unmodified — if
they fail, the countdown took over the element the test reads and must use its own.

---

## WU3 — the still device

**Files**: `ui/platform/captureRefusal.ts` (new), `captureRefusal.test.ts` (new),
`ui/platform/screenshotDevice.ts` (new),
`screenshotDevice.browser.test.tsx` (new).

### `captureRefusal.ts`

```ts
export function refusal(name: string | undefined): StartRefusal
```

Extracted from `recordingDevice.ts:49-51`'s inline ternary so the two devices
cannot disagree about which errors mean "you dismissed it". `recordingDevice.ts`
then imports it — a **two-line edit to a shipped file**, and the only one.

**RED**: `NotAllowedError`, `AbortError` → `'dismissed'`; `NotReadableError`,
`InvalidStateError`, `TypeError`, `undefined` → `'failed'`.

### `screenshotDevice.ts`

```ts
export const FRAME_DEADLINE_MS = 2000
export interface StillDevice {
  support(): RecordingSupport
  grab(): Promise<{ bitmap: ImageBitmap; width: number; height: number }>
}
export const browserStill: StillDevice
```

**No `MAX_STILL_BYTES` and no downscaling** — §0.2. An oversize still is handled
in WU6 by telling the person, not by editing the PNG.

**RED** (browser project, Chromium + WebKit, `canvas.captureStream()` stubbed in
for `getDisplayMedia` exactly as `43-recording.spec.ts:17-34` does):

1. `support()` is `'ok'` with the APIs present; `'unsupported'` when
   `getDisplayMedia` is absent; `'unsupported'` when **`createImageBitmap`** is
   absent while `getDisplayMedia` is present — the per-device distinction the
   design relies on (§3.2) and the first draft omitted. `'insecure'` is asserted
   with a `Object.defineProperty` stub on `isSecureContext`, because the existing
   precedent deliberately only asserts it *never* says insecure on localhost
   (`recordingDevice.browser.test.tsx:108-112`).
2. `grab()` returns a bitmap whose `width`/`height` equal the source canvas's.
3. **Every track is stopped on success** — `getTracks().every(t => t.readyState
   === 'ended')`.
4. **Every track is stopped when no frame ever arrives** — the deadline path.
   This is the leak the design calls out.
5. A rejected `getDisplayMedia` throws `'dismissed'` and creates no tracks.

**GREEN**: `getDisplayMedia({video:true, audio:false})` → detached `<video>` →
`play()` → wait for `videoWidth > 0 && readyState >= 2` on `requestAnimationFrame`
with a `FRAME_DEADLINE_MS` deadline → offscreen canvas → `createImageBitmap` →
`stopTracks` in a `finally`.

**Rejected (design)**: `ImageCapture.grabFrame()`, `preferCurrentTab`, grabbing
the first `MediaRecorder` chunk.

**DoD**: 5 assertions in both browsers.

---

## WU4 — the control and the panel

**Files**: `ui/capture/CaptureControl.tsx` (new), `CaptureControl.test.tsx` (new),
`ui/capture/CapturePanel.tsx` (new), `CapturePanel.test.tsx` (new),
`ui/capture/RecordingIndicator.tsx` (new — **round 2: it was used by the plan's
own structure and test rewrite but owned by no unit**), `RecordingIndicator.test.tsx`
(new), `ui/recording/context.tsx` (**edited** — `RecorderEnv` gains `supports` and
`still`), `ui/shell/TopBar.tsx`, `ui/recording/RecorderButton.tsx`,
`ui/shell/TopBar.test.tsx`, `ui/recording/RecorderButton.test.tsx`,
`src/styles/app.css`.

### The seam, fixed

Round 1's blocking finding 4: the panel must show per-item availability, and
neither `Recorder` (`recorder.ts:57-68`, which consults `support()` only inside
`start()`) nor `RecorderEnv` (`context.tsx:11`) exposes it. And finding 8 of
Completeness: a `Ports`-keyed `CaptureSession` would make `usePorts()` throw for
all nine tests in `TopBar.test.tsx:25-27`, which renders **without a
`PortsProvider`** (`bind/core.tsx:11-15`).

**Fix — one change that solves both:**

```ts
export type RecorderEnv = {
  recorder: Recorder
  address: string
  /** What each capture path can do here, resolved by the provider, not by Ports. */
  supports: { video: RecordingSupport; still: RecordingSupport }
  /** The still capture in flight or shown; null when there is none. */
  still: Store<StillState> | null
}
```

`RecorderProvider` (which *does* have `usePorts`) resolves both supports and
creates the still store. `InjectedRecorderProvider` **defaults** them —
`supports: { video: 'ok', still: 'ok' }, still: null` — so **`TopBar.test.tsx`
keeps working with no new provider and no `PortsProvider`.** That is the whole
point of putting the seam on the existing injected context rather than inventing
a second one.

```ts
export type StillState =
  | { s: 'idle' }
  | { s: 'grabbing' }
  | { s: 'still'; bitmap: ImageBitmap; marks: Mark[] }
  | { s: 'failed'; why: StartRefusal }
```

**A second press while `grabbing` is a no-op** (`start()`'s guard at
`recorder.ts:174` is the precedent); while `still` is open, the panel is not
reachable because the compose screen is modal. WU6 test 18 asserts it.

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

**No `aria-label`** (§0 of the design's revision): the accessible name is exactly
the visible text, glyph and chevron `aria-hidden`. The recording indicator
replaces the panel entirely, as today, so the frozen recording requirements keep
holding.

### RED

1. Accessible name is exactly `'Something wrong?'` — `getByRole('button', { name:
   'Something wrong?' })` finds it, and a `^…$` regex confirms no extra words.
2. `aria-haspopup="true"`, `aria-expanded` false then true.
3. Opens on pointer enter with `pointerType:'mouse'`; **not** with `'touch'`.
4. Opens on click when closed; a click never closes an open panel.
5. Opens on focus, and the panel's items are then reachable by Tab.
6. Escape closes, returns focus, and the panel does not reopen from the focus it
   restored (`afterEscape`).
7. An outside `pointerdown` closes it.
8. **The two teaching sentences appear verbatim**, one literal assertion each
   (D7) — so a copy edit fails a test rather than shipping.
9. `supports.video === 'unsupported'`, `supports.still === 'ok'` → the video item
   is `disabled` **with its reason in text**, the still item is enabled.
10. Both unsupported → both disabled, with the reason stated.
11. At 390 px no `.cap-panel` descendant exceeds `clientWidth` (approximated in
    jsdom; proven in WU7).

### `RecorderButton.test.tsx` — move, do not delete

Ten of its occurrences are the entry button, but six test *recording* behaviour
that survives: Stop replaces the button, focus moves to Stop, `00:03`, the name
never changes while recording, Stop ends it, the picker is held. **They must be
rewritten to drive `createRecorder` directly and render `<RecordingIndicator/>`.**
Deleting them would drop the only coverage of the `aria-hidden` timer that WU2's
three-announcement rule depends on.

### Adjacency test

`TopBar.test.tsx:79`'s `record.nextElementSibling` becomes an assertion on the
`.cap` wrapper, with a comment saying why the wrapper — not the button inside it —
is the thing in the row.

**DoD**: 11 red assertions green; the six moved state tests green; `TopBar`
renders the control in both layouts with **no new provider**; `tsc` clean.

---

## WU5 — the marks canvas

**Files**: `ui/capture/MarksCanvas.tsx` (new), `MarksCanvas.test.tsx` (new,
jsdom, structure only), `MarksCanvas.browser.test.tsx` (new).

**Pointer events only** — `onPointerDown/Move/Up`; `onClick` on a `<canvas>` fails
`no-static-element-interactions` (§0.4).

### The pixel proof, split in two (round 1's finding 2)

`pngjs` cannot be imported here. But this unit does not need it:

- **`MarksCanvas.browser.test.tsx` asserts `ctx.getImageData`** on the rendered
  canvas. Reading the composited pixels directly proves the canvas content is
  opaque black — which is exactly what a canvas bug would break — with no Node
  library and no export.
- **`e2e/44-capture-report.spec.ts` asserts the *downloaded* PNG** with `pngjs`,
  where the harness already decodes downloads. That proves the export path.

Neither claim is deferred. The design's §9 T-R1/T-R2 are split accordingly.

### RED (browser project)

1. **T-R1a**: after drawing a redaction over a region, `getImageData` in that
   region is `255,0,0,255`… i.e. **fully opaque `#000000`**, and a pixel
   immediately outside it is still the source colour.
   *Corrected:* the source is a canvas of a **known colour** (say `#33cc66`); the
   region must read exactly `[0, 0, 0, 255]` — opaque black, alpha 255 — and a
   pixel one row outside must still be `[0x33, 0xcc, 0x66, 255]`. All four
   channels, because a redaction painted `rgba(0,0,0,0.5)` would pass a
   three-channel test and hide nothing. The earlier `255,0,0,255` was opaque
   **red**, described as black; that test could not have passed.
2. **T-R2a**: an arrow plus a redaction → the region is black **and** the arrow's
   colour is present somewhere in the data.
3. Canvas backing store dimensions equal the source bitmap's.
4. Undo removes the last mark and the redraw shows the underlying pixel again.
5. A drag from any corner yields a positive-area box on screen.
6. **Keyboard**: focus, `2` selects the arrow tool, arrows move the crosshair,
   `Enter` twice commits, `Backspace` undoes. Model asserted; the live region's
   text changes at most 4× per second.
7. The bitmap is `close()`d on unmount (spied bitmap).
8. Two different bitmaps in sequence do not accumulate.
9. **"Remove all"** clears every mark, both kinds, in one action, and the canvas
   redraws to the unmarked image.
10. **Distinctness** (Done-when 8's first half): redaction is the **first** tool in
    DOM order; the two tools are different elements with different accessible
    names; the fixed sentence **"Black boxes hide. Arrows only point."** is
    rendered, and is *not* inside the annotation tool's control.
11. A `null` bitmap (a still that failed) renders an empty state, not a throw.
12. **A committed mark can be moved and resized with the keyboard** (§5,
    `requirements:239-241`; round 2 found this unimplemented). After committing,
    `Tab` selects the mark, arrows translate it, `Shift+arrows` resize a box or
    redaction (or move an arrow's tip), and the model and the canvas both reflect
    it. Asserted on `moveMark`/`resizeMark` output *and* on the pixels at the new
    position.
13. **A box annotation** can be placed and appears in the annotation colour — the
    `box` kind round 2 found missing, distinct from a redaction because it does
    not paint over what is inside it.

### GREEN

Backing store `bitmap.width × bitmap.height`; every paint is
`drawImage(bitmap)` then marks; export is `toBlob` **of that canvas**. Redactions
use `fillStyle '#000'` and **no `globalAlpha`**. One annotation colour, one width
scaled to the long edge.

**DoD**: 13 assertions in both browsers; `grep globalAlpha` in the file returns
nothing; no `onClick` on the canvas.

---

## WU6 — the compose screen, the facts, and the handoff

**Files**: `ui/capture/ComposeScreen.tsx` (new), `ComposeScreen.test.tsx` (new),
`ui/capture/CaptureFlow.tsx` (new), `ui/capture/facts.ts` (new — **the assembler
round 1 found missing**), `facts.test.ts` (new), `ui/shell/TopBar.tsx`.

### `facts.ts` — nobody built the §6 facts

§6 names its sources and round 1 found no unit owned assembling them. This is
that unit, and it is the only place in the feature that reads `navigator`.

**Round 2 found that its `version` input contradicted two other things in this
plan**, and the fix is a decision rather than a sentence: `getVersion` is a real
`GET /api/version` request (`core/api/version.ts:8-9`, fetched per-mount by
`ReportDialog.tsx:23`). Fetching it when the compose screen opens would
(a) contradict WU6's own DoD ("makes no request of its own"), (b) land in the
added-URL set that `43-recording.spec.ts:86-100` asserts is empty after Stop, and
(c) land in T-R3's "empty except one navigation".

**Decision: the version is fetched once at app boot, not by the compose screen.**
`App()` already has `Ports` and already talks to `/api/version` for the top bar's
`VERSION` constant (`TopBar.tsx:41`, hardcoded today) — so this is a small,
separate unit (§WU0) that does one thing: read `getVersion` once at boot into a
store the compose screen reads. Three consequences, all of them good:

- The compose screen makes no request, so WU6's DoD stays true.
- The fact is present on the **first** press, with no loading state in a dialog
  that must feel instant.
- `43-recording.spec.ts`'s baseline-before-Stop still holds, because the request
  happens at boot, before any baseline is taken.

The alternative — accept the request and widen both e2e assertions — is rejected
because it puts a network wait inside the "drop-dead simple" moment and weakens
the zero-request proof that this feature exists to keep.

```ts
export function gatherFacts(input: {
  version: BuildInfo | null      // from the boot store (WU0), not fetched here
  page: PageName                 // the route, name only — never the query
  sessionId: string | null
  at: number                     // ports.clock.now()
  failure: { code: string; sentence: string } | null   // see §WU0a
  capture: { kind: 'still' | 'video'; ms?: number; bytes?: number } | null
  userAgent: string              // passed in, so the test needs no browser
}): BugFacts
```

It calls `versionText()` (`core/setup/report.ts:21`), `utc()` (`:14`) and
`reduceUserAgent()` (WU1), and passes the route's **page name only**. It is the
single place where a leak like the session title or the URL query could be
introduced, so it is also the single place a test guards.

### §WU0a — the failure fact, and why it is a scope question

§6 lists "Last failure code and its sentence — the failed turn, if any"
(`requirements:263`). Round 2 found no unit wires a source, and it is right: the
failure lives in a transcript **row** (`Transcript.tsx:794-795` renders
`FailureRow` for `row.failed`), and `TopBar` receives only `route` and `theme`
(`TopBar.tsx:74`). Reaching it means either subscribing the control to transcript
state (which does not exist above the transcript) or lifting the last failure into
a store the shell can read.

**Both are real work outside this plan's file budget, so this is a decision for
the operator, not a repair.** The options, with my recommendation, are in
§6 (Open questions). Until it is answered, `failure` is `null` and Done-when 6 is
met for the other six fields only — stated plainly rather than claimed.

**RED** (`facts.test.ts`, jsdom): a route of `{page:'files'}` with a host path in
the query yields `page: 'files'` and nothing containing `/home/`; a session route
yields its id; `versionText` is used (stubbed `BuildInfo` → the expected string);
`utc` is used; an unrecognised UA yields `browser: null`; a capture with no ms
yields no length row; a non-null `failure` produces its row and a null one
produces none (the plumbing is tested even while the source is open).

### Layout order (§5.2)

`<h2>Report a problem</h2>` → public warning → capture → tools (still only) →
summary → comment → details `<details>` → actions.

**Actions, all four from §4 (`requirements:169`)**: **Copy summary and comment**,
**Copy image** (still only), **Save PNG / Save video**, and the two handoff
buttons. Plus **Discard** (§3.3, Done-when 4).

**Tools, all three kinds (§5)**: **Redact** (black box) | **Box** (annotation) |
**Arrow** (annotation) | **Undo** | **Remove all**. Round 2 found the plan had
only Redact and Arrow, while §5 says "Boxes and arrows" (`requirements:228`).

### RED

1. **T-R7 (Done-when 7)**: the public warning renders, is **not** inside the
   `<details>`, and precedes the summary input in DOM order.
2. The security-contact link's `href` equals the URL read from
   `.github/ISSUE_TEMPLATE/config.yml` at test time, so the two cannot drift.
3. Summary and comment start empty; nothing prefilled.
4. The `<details>` summary states the count; opened, it shows exactly
   `report.rows`.
5. **Done-when 6, both directions**: `report.text` contains **no** session title,
   `?` query, `/`-prefixed path or raw UA; **and** contains every §6 row that
   `gatherFacts` produced — the positive half round 1 found missing.
6. Save writes a file (still `seal-screenshot-*.png`, video
   `seal-recording-*.webm`) and the dialog stays open.
7. **Copy image is present only for a still, and it writes image bytes** — not
   merely that the button exists (round 2, finding 7). The clipboard helper is
   text-only (`ui/platform/clipboard.ts:7`), so this needs a small
   `copyImage(blob)` sibling using `ClipboardItem`, with its own refused path:
   when the browser refuses, the screen says so and points at Save. Asserted by
   a spy on the clipboard call receiving a `Blob` whose type is `image/png`.
8. **Copy summary and comment** is a standalone action that writes the text and
   does **not** navigate (round 1's blocking finding 10).
9. The primary handoff copies **before** navigating — asserted by call order.
10. Clipboard refused → inline textarea with the full text, and the handoff still
    works (reusing `ReportDialog`'s `copy === 'refused'` treatment).
11. Escape with text or marks present asks first; with neither, it closes.
12. Focus lands on the summary field on open.
13. **Discard** is present in the compose screen, is not the focused default, and
    on press drops the capture without saving (§3.3, Done-when 4).
14. **The fixed video sentence** renders for a video and is absent for a still:
    "A video cannot be redacted" (§3.4).
15. Redaction appears before annotation in DOM order and the "Black boxes hide."
    sentence is present — the screen-level half of Done-when 8.
16. `gatherFacts` output appears in the details card (§6 end to end).
17. `CaptureFlow`: `ready` + bytes → `ComposeScreen`; `ready` + `bytes === null` →
    `RecordingPreview`; otherwise → `RecorderNote`.
18. A second press of the still item while `grabbing` starts nothing.
19. `blankIssueUrl` returning `{ok:false}` degrades the primary button to
    **Copy only** with the reason shown, and does not navigate (design §6.3).
20. An oversize still (over 10 MB) is **reported and not edited** — the person is
    told to re-take; the PNG is unchanged (§0.2).
21. **A3's word rule**: no user-visible string in the compose screen uses
    "upload" in a way implying the app does it — asserted by scanning the
    rendered text for `upload`/`Upload` and requiring only the negative form.
22. **§2.2's promise**: before the compose screen opens, the screen states that
    the person will see the frame before anything is saved or shared. Round 2
    found this had no home; it is a fixed sentence on the compose screen's first
    line under the heading, asserted literal.
23. **A failed still picker has a UI.** `StillState.failed` was produced and never
    rendered (round 2). A dismissed or failed screenshot picker shows the same
    one quiet sentence the recorder uses ("Nothing was captured.") in the panel,
    and starts nothing; asserted for `'dismissed'` and `'failed'`.
24. **`RecordingIndicator` is the moved component**, rendering the dot, the
    `Recording.` label, the `aria-hidden` timer and Stop from recorder state —
    tested directly, which is what lets `RecorderButton.test.tsx`'s six state
    tests move rather than die.
25. **Done-when 10's two clauses**: the href is built **only** on the press (no
    URL exists before it), and decoding the produced href yields `title` equal to
    the summary and a `body` holding the comment plus the §6 facts.

**GREEN**: the dialog in `.scrim`/`.dialog`, `width: 720, maxWidth: 100%`, capture
pane `max-height: 40vh`; the two handoff buttons from `blankIssueUrl`/`formUrl`
with `repo = 'seal-harness/seal-harness'`; the clipboard-refused path reused.

**DoD**: 25 assertions green; `tsc` clean; the compose screen makes no request of
its own.

---

## WU7 — lint, e2e, styles

**Files**: `frontend/oxlint.config.ts` (three patterns),
`frontend/lint-fixtures/src/core/bugreport/**` (new),
`frontend/lint-fixtures/src/ui/capture/**` (new),
`frontend/lint-fixtures/src/ui/platform/screenshotDevice.ts` (new),
**`frontend/scripts/lint/selftest.mjs`** (new expectations — *this is the
gate-wired path*, `package.json:10`), **`frontend/e2e/net.ts`** (new — the
extracted `watchNetwork`), `frontend/e2e/44-capture-report.spec.ts` (new),
`frontend/e2e/43-recording.spec.ts`, `frontend/src/styles/app.css`.

### Lint

```ts
{ files: ['**/src/core/bugreport/**'], /* core set + no console, no upload, no api import */ },
{ files: ['**/src/ui/capture/**'], /* app set + no console/storage, no upload, no api import */ },
{ files: ['**/src/ui/platform/screenshotDevice.ts'], /* the recordingDevice treatment */ },
```

Repeat the **"did the override lose a rule"** check for each new pattern: add a
`fetch(` to a fixture, confirm it is rejected, remove it. That check is what
caught `ui/platform/**` letting `fetch` through.

### `e2e/net.ts`

`watchNetwork` moves here from `43-recording.spec.ts:36` **verbatim** and is
exported; `43-recording.spec.ts` imports it. Round 1's finding 3: it cannot be
imported from a spec, because importing a spec re-registers its `test()` calls.

### e2e — `44-capture-report.spec.ts`

1. **T-R3 (Done-when 9)**: baseline the URL set after boot, then panel → still →
   redact → annotate → type → hand off. The added set must be empty **except one
   navigation whose path is exactly
   `/seal-harness/seal-harness/issues/new`** — asserted by shape, not by
   substring filtering, or the test passes for the wrong reason.
2. **T-R6 (Done-when 11)**: keyboard only, `Tab` to the control through to the
   handoff, including `Enter`/arrows to place a redaction. No `page.click`.
3. **T-R8 (Done-when 10)**: the secondary opens `?template=bug_report.yml` with
   no `title` and no `body`.
4. **T-R7 (Done-when 12)**: at 390, 1100, 1440 px, panel open, no `.cap-panel *`
   exceeds `clientWidth`; then the same with the compose screen open.
5. **Done-when 13**: stubbed insecure context → both items explain themselves and
   start nothing.
6. **T-R1b / T-R2b**: the full chain in a real browser — stub `getDisplayMedia`
   with a canvas showing a known colour and a "secret" region, redact it, save,
   read the downloaded PNG with `pngjs`, assert the region is black and the arrow
   colour is present. **This is the export proof WU5 cannot make.**

### `43-recording.spec.ts` — the full cost

8 name lookups, **plus** the four behaviour assertions in §0.3: the heading
(`:63`, `:90`), `Save` focused (`:67`), `Discard` (`:92`). The recording flow now
ends in the compose screen, so those are rewritten to the compose screen's
markup — they are not deleted, because they are the only e2e proof that a real
`MediaRecorder` produces a downloadable file.

`06-layout.spec.ts:313-331` sweeps `.topbar *` at 390 px and needs **no change**,
but it must be run and must stay green with the longer label — D6 warns the label
may need to shorten at that width, and that spec is what decides it.

### Styles

`.cap { position: relative; display: flex; }`,
`.cap-panel { position: absolute; top: 100%; right: 0; z-index: 6; … }`,
`.seal.is-narrow .cap-panel { position: fixed; left: 8px; right: 8px; }`.
No new colour tokens.

**DoD**: the lint self-test proves all rules fire including the three new
patterns; 6 e2e tests in `44-*` green; `43-recording.spec.ts` green with its 8
lookups **and** 4 behaviour assertions updated; `06-layout.spec.ts` green
unchanged; `npm test` green.

---

## 2. The full-suite gate

- `npm test` — core, ui, pinned-deps, lint.
- `npm run test:browser` — Chromium **and** WebKit.
- `make e2e` — including `44-capture-report.spec.ts`.
- `npm run test:visual` — **cannot run here**: `e2e/visual/scene.ts:55` reads
  `reference/${process.platform}` and only `reference/linux` exists. The top bar
  appears in **every** scene, so this *will* be red on CI until `differences.md`
  is regenerated. Treat as expected output needing a decision (regenerate, or an
  `approved.json` entry naming who approved and why — `approval.ts:21-25`), not as
  a gate to loosen.
- `cabal build all && cabal test && hlint` — no Haskell changes, but the gate runs them.
- `make check`.

---

## 3. The human gate (Done-when 14)

Not automatable, not to be claimed by an agent. In a real browser at a real
origin: capture a screenshot showing something **that should not be shared**;
redact it; save; open the saved PNG and confirm the region is **gone** — not that
a box was drawn. Then record a reproduction, stop it, confirm the file plays. The
PR stays a draft until this is done, per `AGENTS.md`.

---

## 4. Done-when → evidence

| # | Evidence |
|---|---|
| 1 | WU4 tests 2-7; WU7 test 4 |
| 2 | WU4 tests 8-10 (literals) |
| 3 | WU5 T-R1a; WU7 T-R1b (the exported bytes) |
| 4 | WU6 tests 6, 13 (Save **and** Discard), 17 |
| 5 | WU2 tests 1-4 |
| 6 | WU1 T-R4a/b; WU6 tests 5, 16 (positive and negative) |
| 7 | WU6 T-R7 (test 1) |
| 8 | WU5 tests 9, 10; WU6 test 15; WU7 T-R2b |
| 9 | WU7 T-R3 (test 1) |
| 10 | WU1 limits test 7; WU7 T-R8 |
| 11 | WU5 test 6; WU7 T-R6 |
| 12 | WU4 test 11; WU7 T-R7 |
| 13 | WU7 test 5 |
| 14 | §3, by hand |

---

## 5. Risks

1. **`TopBar.test.tsx`'s adjacency test is the canary.** Fixed by asserting on
   the wrapper, not by loosening it.
2. **WU4 edits a shared context.** `RecorderEnv` is read by `TopBar`,
   `RecorderButton` and every test that injects it; the defaults in
   `InjectedRecorderProvider` are what keep the other harnesses compiling. Check
   every `InjectedRecorderProvider` call site before changing the type.
3. **The e2e URL-diff gets this wrong once before it gets it right.** The
   deliberate `github.com` navigation is a request the idle page never made;
   assert the one allowed entry's shape.
4. **The split pixel proof is now the load-bearing design** (WU5 `getImageData`,
   WU7 pngjs). If either half is skipped, the claim "redaction destroys pixels" is
   only half-evidenced. Both are required; neither substitutes for the other.
5. **The visual check will be red** (§2). Plan the decision, do not discover it.
6. **No real-time cap test.** The 120-second cap is proven on the fake clock only.
7. **The requirements are not yet frozen** — D4a, D5, D6, D7, D9 are marked open,
   and this plan proceeds on their recommendations. If any is decided differently,
   the affected unit changes: D4a → WU1/WU5, D5 → WU7, D6 → WU4, D7 → WU4,
   D9 → WU6.

---

## 6. Open question for the operator

### Q1 — §6's "last failure code and its sentence": include it, or drop it for v1?

Round 2 found this field has no producer, and it is right. The fact lives in a
transcript **row** (`Transcript.tsx:794-795` renders `FailureRow` for
`row.failed`), and `TopBar` receives only `route` and `theme` (`TopBar.tsx:74`).
Nothing above the transcript holds it, so it is deliverable only by:

- **(a) lifting the last failure into a shell-readable store** — `Transcript`
  writes it, the control reads it. A store, two edits and a test: half a unit.
  It would also make the fact available to the future transcript door.
- **(b) subscribing the control to transcript state**, which does not exist above
  the transcript — more invasive for the same result.
- **(c) dropping the field for v1**, so §6 carries six facts instead of seven.

**Recommend (a).** It is small, it is the shape the codebase already uses
everywhere else (a `Store` read with `useStore`), and a failed turn is *the* most
valuable automatic fact in the set — it tells a maintainer what to look for.
Dropping it (c) makes the report materially less useful to save half a unit.
(b) is (a) with worse seams.

This is the only question here that changes the requirements' §6 field list,
which is why it is asked rather than assumed.
