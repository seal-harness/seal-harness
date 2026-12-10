# Capture and report — Design

**Status**: Rev 1 — for design review.
**Date**: 2026-12-09
**Requirements (baseline)**: `docs/superpowers/requirements/2026-12-09-bug-capture-requirements.md`
(Rev 2, D1/D2/D3 settled). Read it first; this document does not restate it.
**Amends**: `docs/superpowers/specs/2026-12-07-session-recording-design.md` — §4
(the button), the cap, and §6 (the preview).
**Branch**: `docs/capture-affordance-brainstorm`, to be rebased onto
`web/recording-button` before any UI work.
**Predecessor**: `specs/2026-12-09-capture-affordance-brainstorm.md`.

---

## 1. What this design decides

Five things, in the order they constrain each other.

1. **The recorder is not rewritten.** The only change to
   `core/recording/recorder.ts` is `MAX_RECORDING_MS`: `60_000` → `120_000`, plus
   a `COUNTDOWN_MS` constant. Rationale in §3.1. The state machine, timeslice,
   stop deadline and track cleanup stay exactly as PR #429 left them.
2. **A second device, for stills only.** `getDisplayMedia` → one frame → an
   `ImageBitmap`. It is a separate file from `recordingDevice.ts` and repeats the
   picker and the refusal mapping, because the alternative is editing the one
   file in this feature that is finished. §3.2.
3. **One canvas, drawn from a bitmap, exported from the same canvas.** Redaction
   and annotation are composited into a canvas whose backing store is the image's
   natural size; export is `toBlob` of *that* canvas. WYSIWYG and
   pixel-destroying by construction, not by a second pass. §4.
4. **The compose screen reads the recorder's `ready.bytes` rather than gaining a
   `keep()` API.** The bytes are already in the recorder's `ready` state and
   `save()` already exists. Nothing in the recorder moves. §5.
5. **The handoff is a pure function producing a URL.** Truncation, encoding and
   the field allowlist all live in `core/`, testable in Node with no DOM. §6.

### What is deliberately not decided here

- Wording beyond the two teaching lines the requirements fix.
- Whether the panel is a popover or a small modal. §7.2 recommends popover and
  says why, but it is reversible.
- Anything about D7's final copy.

---

## 2. Shape

```
ui/shell/TopBar.tsx
  └── CaptureControl            (replaces <RecorderButton/>)   ← the top-bar control
        └── CapturePanel        (the hover/click/focus panel)
  └── CaptureFlow               (replaces <RecorderNote/> and the preview
                                 decision, still a sibling of <header>)
        ├── RecorderNote        (unchanged wording, widened conditions)
        ├── RecordingPreview    (kept: the "just give me the file" path)
        └── ComposeScreen       (video or still, + report + handoff)

core/bugreport/report.ts        pure: the closed fact set, text, title, URL
core/bugreport/marks.ts         pure: normalised geometry + keyboard stepping
core/bugreport/limits.ts        pure: URL budget, truncation, and what was cut
core/recording/recorder.ts      MAX_RECORDING_MS 120_000, COUNTDOWN_MS 15_000

ui/platform/captureRefusal.ts   the picker's error → 'dismissed' | 'failed'
ui/platform/screenshotDevice.ts one frame out of getDisplayMedia
ui/capture/MarksCanvas.tsx      the canvas: draws bitmap + marks, exports PNG
ui/capture/ComposeScreen.tsx    the dialog
```

Everything in `core/bugreport/` is DOM-free and runs in the Node test group.
Everything in `ui/capture/` and `ui/platform/screenshotDevice.ts` joins the
recording lint override set (§8).

---

## 3. The two devices

### 3.1 The recorder: two constants

```ts
export const MAX_RECORDING_MS = 120_000
/** The final stretch of a recording, counted down visibly. */
export const COUNTDOWN_MS = 15_000
```

No new state, no new method. `RecordingPreview` does not change. The countdown is
derived in the view from `recorder.get()`:

```ts
const left = MAX_RECORDING_MS - state.elapsedMs
const counting = state.s === 'recording' && left <= COUNTDOWN_MS
```

`RecorderButton`'s timer already renders `elapsedText(elapsedMs)` inside an
`aria-hidden` `<time>`; the countdown is the same element with `bad strong`
applied and its text switched to `-Ns`. **It stays `aria-hidden`.** The design §4
decision that a 1 Hz live region is unbroken speech still holds; the announcement
is start, the countdown's first tick, and stop — three `role="status"` messages
in total, not 120.

**Rejected:** a `countdown` boolean in `RecorderState`. It would put a
presentation concern into the state machine, and it would need a new transition
test for something the view can compute.

**Rejected:** extending the cap silently. The requirements make the countdown
normative and the reason is real — a recording that stops when a person is still
reproducing the bug is the failure this whole story is about.

### 3.2 The screenshot device

```ts
export type StillSupport = 'ok' | 'insecure' | 'unsupported'
export interface StillDevice {
  support(): StillSupport
  /** One frame. Stops every track before it resolves, on every path. */
  grab(): Promise<{ bitmap: ImageBitmap; width: number; height: number }>
}
```

`support()` is the same three checks `recordingDevice.support()` makes —
`isSecureContext`, `getDisplayMedia` present, and (for stills) `createImageBitmap`
present. Both are needed: a still does not need `MediaRecorder`, so a browser
without it can still screenshot, and the panel must reflect that per-option
rather than as one blanket "can't capture" (§7.3).

`grab()`:

1. `getDisplayMedia({ video: true, audio: false })` — same call, same refusal
   mapping (`captureRefusal.ts`).
2. Attach the stream to a **detached, unmuted-free `<video>`** created in the
   device file, never in the DOM. `await` `loadedmetadata`, then one decoded
   frame.
3. Draw with `drawImage(video, 0, 0)` into an offscreen canvas at the video's
   `videoWidth`/`videoHeight`, and `createImageBitmap(thatCanvas)`.
4. **`stopTracks(stream)` in a `finally`.** Every exit, including the failure
   paths — this is the same rule `recordingDevice.ts` documents, and it matters
   more here because the whole interaction is under a second, so a leaked track
   leaves the browser's sharing indicator up with nothing visibly happening.

**How to wait for a frame, and why it is not `requestVideoFrameCallback`.**
`rVFC` is the right API and is unavailable in WebKit as of this writing. The
sequence that works everywhere: `loadedmetadata` → `video.play()` → one
`requestAnimationFrame` → check `videoWidth > 0 && readyState >= 2`, retry up to a
deadline. The deadline is `FRAME_DEADLINE_MS = 2000`, mirroring
`STOP_DEADLINE_MS`; on expiry, throw `'failed'` and stop tracks. **A still that
silently never arrives is worse than one that fails**, because the person has
already answered a permission prompt.

**Rejected:** `ImageCapture.grabFrame()`. Cleaner, but not in WebKit, and the
fallback would be this code anyway.

**Rejected:** reusing the `MediaRecorder` pipeline and grabbing the first chunk.
It re-encodes a video to throw it away, and the first chunk is not guaranteed to
be a complete frame.

**Rejected:** `preferCurrentTab: true`. Chromium-only, and it is a *hint*: a
person who picks the whole screen when they meant the window gets a correct
screenshot of the wrong thing, and the app cannot tell. The requirements' design
note says to treat it as an optimisation at most. I recommend **not** passing it,
because a hint that half the browsers ignore produces two different behaviours to
explain and test, for a benefit the panel's "pick this window" line already
provides.

**Sizes.** A 4K still is a large PNG. `.seal` has no stated limit, but the tracker
does. §6.3 handles the URL budget.

**The still is never downscaled, cropped or re-encoded for size.** An earlier
revision proposed halving the long edge above `MAX_STILL_BYTES = 8_000_000`. That
was wrong: the requirements put "editing the captured PNG beyond redaction
rectangles and annotations" out of scope, and halving the image is exactly that,
whatever the notice says. It would also destroy the thing a screenshot exists for
— legible text.

Instead, a still over the limit is **reported and left alone**: the compose screen
says the image is too large for the tracker and offers the two honest routes
already available — save it and attach it by hand, or retake a smaller window.
Nothing is edited, and the person is never handed a file that silently differs
from what they saw.

---

## 4. Marks: redaction and annotation

### 4.1 One model, two kinds

```ts
export type Mark =
  | { kind: 'redact'; x: number; y: number; w: number; h: number }
  | { kind: 'arrow'; x: number; y: number; tx: number; ty: number }

export type Marks = { list: Mark[]; undoing: boolean }
```

**Coordinates are normalised to `0..1` of the image, not pixels.** That is the
one decision in this section worth defending: the canvas is CSS-scaled to the
dialog's width, so a pixel coordinate recorded at one window size is wrong at
another, and the failure is silent — the box stays where it was drawn in the
model and jumps on screen. Normalised coordinates are resolution-independent and
survive a resize for free.

**Rejected:** storing pixel coordinates and re-scaling on resize. Two sources of
truth for the same rectangle.

### 4.2 Drawing and export, in one canvas

`MarksCanvas` renders to a `<canvas>` whose backing store is `bitmap.width ×
bitmap.height`, with `style="max-width:100%"`. Every paint:

1. `ctx.drawImage(bitmap, 0, 0)` — **from the bitmap, not from a canvas that
   already has marks on it**, so undoing is redrawing.
2. For each `redact` mark: `fillStyle = '#000'`, `fillRect`. Opaque. No
   `globalAlpha`, ever — that is the entire privacy property and it is one
   attribute away from being wrong.
3. For each `arrow` mark: a stroked line plus a head, one colour
   (`--bad` is wrong here; use a single high-contrast yellow that reads on both
   light and dark UI screenshots), `lineWidth` scaled to the image's long edge so
   it looks the same at any resolution.

Export is `canvas.toBlob(cb, 'image/png')` **on that same canvas**. There is no
second rendering pass, so "what the person saw" and "what the file holds" cannot
drift, and the requirement that redaction destroys pixels is satisfied
structurally rather than by care.

The decoded `ImageBitmap` is the only unmarked copy in memory. It is
`bitmap.close()`d when the compose screen unmounts, on every path including the
Escape path — a `useEffect` cleanup, not a `finally` in one handler.

**Rejected:** keeping the original `Blob` as the source and compositing only at
export. It is the same bytes but it invites the classic bug (export the original,
overlay at display time) because the original is right there.

**Rejected:** a `<canvas>` per mark. Unbounded, and hit-testing becomes the DOM's
job.

### 4.3 Keyboard

The requirement is that a mark can be placed, moved and resized without a mouse.
The canvas is `tabIndex={0}` with `role="application"` and an `aria-label` naming
the tool in force. A crosshair starts at the centre.

| Key | Effect |
|---|---|
| `1` / `2` | redaction tool / arrow tool |
| Arrow keys | move the crosshair (1 px, or 10 px with Shift) |
| `Enter` | place the origin; a rubber-band mark follows the crosshair |
| `Enter` again | commit the mark |
| `Escape` | cancel the mark in progress; with none in progress, close |
| `Backspace` | undo the last mark (same as the Undo button) |

The crosshair and the mark in progress are drawn in the same canvas, so the
person can see where it is. A one-line live region reports "Redaction 40% wide"
as it grows — throttled to 4 Hz, because at 1 px per keypress it would otherwise
speak on every arrow.

**Rejected:** `role="application"` plus a custom roving-focus scheme over DOM
handles. More accessible in theory; a canvas the browser cannot see into is
already opaque to a screen reader, so the live region is doing the work either
way, and DOM handles would have to be positioned in step with the canvas.

### 4.4 The two tools must not look alike

Per requirements §5: different icons, different sections, redaction listed first,
and nothing in the annotation tool's copy suggests safety. Concretely, a static
sentence sits under the tool row and never changes:

> **Black boxes hide. Arrows only point.** Hide anything private before you report.

That sentence is a requirement in the requirements doc (§5, D4a); its placement
is this design's choice, and it goes above the canvas, not below the buttons.

---

## 5. The compose screen

### 5.1 Where it lives, and how it gets the bytes

`TopBar` currently renders `RecorderNote` (a band) and, when
`state.s === 'ready'`, `RecordingPreview` (a dialog). Both move behind one
component, `CaptureFlow`, which renders exactly one of:

| recorder state | `CaptureFlow` renders |
|---|---|
| `ready` with bytes | `ComposeScreen`, playing the video |
| `ready` with `bytes === null` | `RecordingPreview`, wording "Nothing was captured." |
| anything else | `RecorderNote` only |

**`RecordingPreview` survives, but only for the empty case.** It is otherwise
unreachable: the compose screen contains Save and Discard, so the record path no
longer needs a separate preview. Keeping it for `bytes === null` makes "a capture
that produced nothing is not a report" structural rather than a branch inside the
compose screen — there is no capture to show and nothing to attach, so a screen
whose whole job is assembling a report is the wrong shape. It also leaves that
sentence and its empty-bytes test where they already are.

The escape hatch a person might want — *give me the file and leave me alone* —
survives as Save followed by Close inside the compose screen: one click more than
today, and no form in the way.

**Rejected:** deleting `RecordingPreview` and folding "Nothing was captured."
into the compose screen. One fewer component, but it makes the empty case a
special branch in a screen that is otherwise about content, and it invites the
compose screen to render with an empty capture pane.

**Bytes.** The compose screen reads `ready.bytes` from the recorder's state. It
calls `recorder.save()` for Save and `recorder.discard()` on close-without-save.
**No new recorder API.** A `keep(): RecordingBytes | null` that resets to `idle`
would duplicate what `save` and `discard` already mean, and would move the bytes
out of the one place that is type-constrained against them leaving.

For a **still**, there is no recorder state at all. The still's bitmap is owned by
a `CaptureSession` store created by the control when the panel's screenshot item
is pressed:

```ts
type CaptureSession =
  | { s: 'grabbing' }
  | { s: 'still'; bitmap: ImageBitmap; marks: Mark[] }
  | { s: 'closed' }
  | { s: 'failed'; why: StartRefusal }
```

It is created in `recorderFor`'s style — one per `Ports`, in a `WeakMap` — so a
resize that swaps the top bar's markup cannot lose a screenshot in progress. That
is not a theoretical risk: `TopBar` renders two different trees for `narrow`, and
the recorder's context was written to survive exactly this.

### 5.2 Layout, and the 390 px problem

The compose screen is a dialog, not a page: `.scrim` + `.dialog`, the same shape
as `ReportDialog`, at `width: 720, maxWidth: 100%`.

At 390 px that is a full-width sheet. The parts, top to bottom:

1. `<h2>` — "Report a problem".
2. **The public warning** (requirements §A3, D9). `role="note"`, `--warn`
   treatment, above the fields, not collapsible.
3. **The capture** — the canvas (still) or the `<video>` (recording). Capped at
   `max-height: 40vh` and `max-width: 100%` so the fields below are reachable
   without a scroll on a laptop; on a phone the dialog body scrolls.
4. **Tools** (still only) — Redact | Arrow | Undo | Remove all, then the
   "Black boxes hide. Arrows only point." sentence.
5. **Summary** — one `<input>`, labelled, `maxLength` set from §6.3.
6. **Comment** — one `<textarea>`.
7. **Automatic details** — a `<details>` card listing the §6 facts, closed. Its
   summary line states the count: "5 details will be included". The contents are
   the same text the report carries, so nothing is attached unseen.
8. **Actions** — Save PNG / Save video, Copy image (still only), and the two
   handoff buttons (§6.2).

**Focus on open:** the summary field. Not the canvas, not Save. The person has
already decided to report; the first thing they need is to type. Escape closes
and, if there are marks or text, **asks** — a nested confirm, because losing a
redacted screenshot to a stray Escape is the same class of mistake the preview
already protects against by focusing Save.

**Rejected:** focusing the canvas so redaction is discoverable first. It makes the
first action a mode switch for the majority who will not redact anything.

---

## 6. The report and the handoff

### 6.1 The closed fact set

`core/bugreport/report.ts`:

```ts
export type BugFacts = {
  version: string | null          // versionText(build)
  page: PageName                  // 'session' | 'files' | ... — never the query
  sessionId: string | null
  at: number
  failure: { code: string; sentence: string } | null
  browser: { name: string; major: string } | null
  capture: { kind: 'still' | 'video'; ms?: number; bytes?: number } | null
}

export function bugReport(f: BugFacts, summary: string, comment: string): BugReport
export type BugReport = {
  rows: [string, string][]
  title: string        // the summary, trimmed, or a fixed fallback
  text: string         // rows + comment, exactly what Copy puts on the clipboard
  leftOut: string      // the ReportDialog sentence, extended
}
```

`rows` is built from a **closed list**, in the same style as `setupReport`: each
field is added only when non-null, and a field not in the list has no way to
appear. That is the mechanism, not a filter — a filter invites a future field
being added and forgetting the filter.

**Two things get an explicit exclusion function rather than an omission,** because
they are the fields a future contributor will most want to add:

```ts
/** A session's title is never included: it is authored by a person or a model
 *  and may hold anything, including a secret. Not a filter — an absence. */
/** The URL query is never included: this app puts host paths there
 *  (core/routes.ts, `/files?path=/home/…`), so a copied address is a host path. */
```

They are comments on an absent field, and they are asserted by tests (§9, T-R4).

`leftOut` extends `ReportDialog`'s sentence:

> Left out: your session's title, the page address, file paths, and anything in
> the transcript.

### 6.2 The URL

```ts
export function blankIssueUrl(repo: string, r: BugReport, budget = URL_BUDGET): UrlOutcome
export function formUrl(repo: string): string

export type UrlOutcome =
  | { ok: true; href: string; truncated: null }
  | { ok: true; href: string; truncated: { dropped: number } }
```

`blankIssueUrl` returns `https://github.com/<repo>/issues/new?title=…&body=…`.

`formUrl` returns `https://github.com/<repo>/issues/new?template=bug_report.yml`
— **with no body and no title.** The requirement's Done-when 10 tests exactly
this: that the secondary opens the form empty, which is also the honest thing to
do since a form ignores a body anyway.

Both are pure, take `repo` as an argument, and are unit-tested with no browser.
Repo is a constant in the UI layer (`'seal-harness/seal-harness'`), not in the
core, so the core does not learn a project's identity.

**The button copies first, then navigates.** The clipboard write is a user
gesture and must be in the click handler; `window.open` follows synchronously so
no popup blocker eats it. If the clipboard is refused, `copyText`'s existing
fallback (a selected textarea) is *behind the dialog*, so the compose screen
shows an inline notice with its own textarea — reusing `ReportDialog`'s
`copy === 'refused'` treatment verbatim. The person can always get the text, and
the URL is never the only copy of it.

### 6.3 The budget, and truncation

GitHub's `?body=` limit is undocumented and fails with an HTML error page that
names nothing. So the budget is ours, not theirs:

```ts
/** Characters of the *encoded* URL we will produce. A margin under the 8 KiB
 *  that is the common server-side default, chosen because exceeding it produces
 *  an error page rather than a diagnostic. */
export const URL_BUDGET = 7000
```

Truncation, in order, and each step is stated to the person:

1. If over budget: truncate the **comment**, on a word boundary, and append
   `…[cut here: open the copied text for the rest]`.
2. Still over: drop the automatic-details section from the body and say so —
   `## Automatic details` is replaced by "See the copied text for details."
3. Still over: `ok: false` and the primary button degrades to **Copy only**, with
   the reason. The requirement to *say what was truncated* is why `UrlOutcome`
   carries `dropped`.

The full text is **always** on the clipboard first, so every truncation path has
a complete fallback. That is the invariant that makes this safe: the URL is a
convenience, the clipboard is the record.

**Rejected:** silently truncating at a byte count. It produces an issue whose
body stops mid-sentence with no explanation, which reads as a broken tool.

**Rejected:** POSTing the body and redirecting. Needs an endpoint, a token, and
it breaks the no-network property §8 enforces.

---

## 7. The top-bar control

### 7.1 Markup

```tsx
<div className="cap"                       // the wrapper: hover scope, and the positioning anchor
     onPointerEnter={…} onPointerLeave={…} onFocus={…} onBlur={…} onKeyDown={…}>
  <button className="btn btn-sm" aria-haspopup="true" aria-expanded={open}>
    <AlertGlyph />Something wrong?<ChevronDown />
  </button>
  {open ? <CapturePanel … /> : null}
</div>
```

**No `aria-label` on the control.** The accessible name is exactly the visible
text, "Something wrong?", with the glyph and chevron `aria-hidden`.
`aria-haspopup="true"` and `aria-expanded` say it opens something. An earlier
revision of this document gave it a longer `aria-label`; that is legal (the
accessible name contained the visible string) but it is a second string to keep
in sync, and it is the exact mechanism by which a future copy edit becomes a
WCAG 2.5.3 violation. Label in Name is satisfied structurally when the name *is*
the text.

This is `SessionMarkMenu`'s structure, adopted deliberately, including the parts
that look like ceremony:

- The hover handlers are on the **control and the panel**, not the wrapper.
  `SessionMarkMenu`'s comment explains why: a wrapper-scoped `pointerenter`
  opens the menu when the pointer crosses *any* descendant gap, which on a rail
  of rows means opening on every row the pointer passes. Here the wrapper has one
  child, so the distinction is small — but the panel is rendered as a sibling
  inside the wrapper, so keeping the same scoping means the
  pointer can travel from button to panel without a `pointerleave`.
- `pointerType === 'mouse'` gates hover. Without it a tap fires `pointerenter`
  then `click`, opening and immediately closing.
- `onFocus`/`onBlur` rather than `onClick` alone, so Tab reaches the panel.
- Escape closes, restores focus to the button, and suppresses the one focus event
  that would reopen it (`afterEscape`).
- `role="group"` with plain buttons and Tab order — **not `role="menu"`**. A menu
  owes arrow-key roving focus; `RowFieldsChooser` already set the house precedent
  for a group.

**No close delay. Mirror `SessionMarkMenu` exactly.** This corrects the
brainstorm, where I assumed a gap between a button in the top bar and a panel
hanging below it. There is none, provided the panel is positioned flush.
`.srow-mark-panel` sits at `top: 100%` against a `position: relative` wrapper
(`app.css:180,190`), which is why the pointer never crosses non-descendant space
and why that component needs no timer. The same construction works here: the
wrapper is `position: relative`, the panel `absolute; top: 100%; right: 0`.
`.topbar` has **no `overflow` rule** (`seal.css:180`) and `.seal` clips only the
outermost box (`seal.css:30`), so a panel escaping the bar is not clipped.

The accidental-open concern from the brainstorm is smaller than a timer would be:
the panel opens only on `pointerenter` of the control *or* the panel, so crossing
the bar horizontally at the wrong height does nothing. A delay would trade a rare
flash for a reliable feeling of lag.

**Rejected:** a 120 ms close delay, designed around a gap that does not exist.

**Rejected:** opening on hover after a 500 ms dwell. It makes the control feel
broken — you hover, nothing happens, you move on.

### 7.2 Panel geometry

`absolute; top: 100%; right: 0` against the `position: relative` wrapper — the
`.srow-mark-panel` construction (`app.css:180,190`), with `min-width: 320px` and
`max-width: min(320px, calc(100vw - 16px))`. Two items, a separator, then the
teaching lines.

**The narrow layout needs a different rule, and this part is not copied from the
rail.** At 390 px the bar wraps (`seal.css:352`) and the control sits far from the
right edge, so `right: 0` would push a 320 px panel off the left side. There the
panel is `position: fixed; left: 8px; right: 8px` — full width minus margins,
which cannot overflow at any width.

**This is why the 390 px check must run with the panel open** (requirements
Done-when 12): `e2e/43-recording.spec.ts`'s existing sweep only inspects
`.topbar *`, and in the wide layout the panel escapes the header's box. Its own
assertion: no descendant of `.cap-panel` has
`getBoundingClientRect().right > clientWidth`.

**Rejected:** one rule for both layouts. `absolute; right: 0` anchors the panel to
the control in the wide bar, and that anchor is what lets the pointer travel from
button to panel; `fixed` with 8 px margins is what makes the narrow layout fit.
These are two cases, not one rule with a breakpoint.

### 7.3 Per-option availability

The panel's two items answer to different support checks, because a still needs
`createImageBitmap` and a video needs `MediaRecorder`. When only one works, the
other is `disabled` with the reason inline — not hidden, because a person who
expected two options and sees one learns nothing. When neither works, both are
disabled and the existing `.rec-note` band says the one sentence it already says.

This means `RecorderNote`'s `note()` needs its wording widened from "Recording
needs https:// or localhost" to cover stills too. It stays a pure function in
`core/recording/recorder.ts` with its existing tests, plus one case. **The
sentence stays as it is**; only the conditions that reach it widen.

---

## 8. Lint

Three new file patterns join the override set in `frontend/oxlint.config.ts`, with
the same shape as the existing three:

```ts
{ files: ['**/src/core/bugreport/**'], /* core set + no console, no upload, no api import */ },
{ files: ['**/src/ui/capture/**'], /* app set + no console/storage, no upload, no api import */ },
{ files: ['**/src/ui/platform/screenshotDevice.ts'], /* the recordingDevice treatment */ },
```

`core/bugreport/**` is the interesting one: it builds the URL that carries the
person's words, so it must not *also* be able to make a request. `httpCall`,
`socketCall` and the `**/api/**` import ban all apply. The only thing it may do
with the report is return a string.

**A fourth entry is required and is not obvious:** `ui/capture/**` must be banned
from `window.open`? No — it needs `window.open` to hand off. So the `appGlobals`
set is used unchanged, and the *narrowing* is `console`, `localStorage`,
`sessionStorage`, `fetch`, `XMLHttpRequest`, `WebSocket`, `EventSource` and the
`upload` property — the same list `ui/recording/**` uses. The handoff uses
`window.open(href)` on a string that came from a pure core function, so the only
reachable egress carries exactly §6's fields.

**Test:** `lint-fixtures/` gains a `core/bugreport/` and `ui/capture/` pair, and
the self-test that proves all rules fire grows the new cases. The existing
"prove the overrides did not *lose* rules" check must be repeated for each new
pattern — that check is what caught the permissive `ui/platform/**` override
letting `fetch` through.

---

## 9. Tests

Mapped to the requirements' Done-when, so a reviewer can see coverage without
reading both documents.

| Requirement | Test | Group |
|---|---|---|
| 1 — control in both layouts, hover/click/focus, Escape returns focus | `CaptureControl.test.tsx` | ui |
| 2 — both paths, teaching lines verbatim | `CaptureControl.test.tsx` asserts the two sentences as literals | ui |
| 3 — redaction changes exported pixels | **T-R1**: browser test, decode the PNG, assert the region is `#000` and the pixel *under* the box is gone | browser |
| 4 — video reaches compose, Save/Discard present | `CaptureFlow.test.tsx` over a fake recorder | ui |
| 5 — cap 120 s + countdown in final 15 s | `recorder.test.ts` (existing, new constant) + view test on `-15s` | core, ui |
| 6 — exactly §6's facts, no title/query/path/UA | **T-R4** | core |
| 7 — public note visible, contact link present | `ComposeScreen.test.tsx` asserts not inside `<details>` | ui |
| 8 — redaction and annotation distinct, both in the file | **T-R2**: browser test decodes the PNG and finds both the black box and the mark's colour | browser |
| 9 — no request carries bytes | **T-R3**: e2e, `page.on('request')`, assert zero while the compose screen is open and after handoff | e2e |
| 10 — handoff against the real tracker | **T-R5**: core asserts the URL; e2e asserts the secondary opens `?template=bug_report.yml` with no `title`/`body` | core, e2e |
| 11 — keyboard-only through the flow | **T-R6**: e2e, keyboard only, including placing a box with arrows+Enter | e2e |
| 12 — 390 px with the panel open | **T-R7** | e2e |
| 13 — `http://` explains itself, starts nothing | existing `43-recording.spec.ts` case, extended to the still | e2e |
| 14 — a human did it | manual, and named as not done until done | — |

Three tests deserve naming because they are the ones that will be skipped if
nobody writes them down:

- **T-R1 / T-R2 decode the exported bytes.** Asserting "a rectangle was drawn" is
  the bug. The assertion is on the file.
- **T-R4 is a negative test** and must assert on `report.text` *and* on the URL,
  because §6.2 puts the text in two places.
- **T-R3** extends the existing zero-request diff from `43-recording.spec.ts`. It
  must cover the period *after* the handoff too, since that is the first moment
  the app opens a page.

---

## 10. What changes in existing files

| File | Change | Risk |
|---|---|---|
| `core/recording/recorder.ts` | two constants | nil |
| `ui/shell/TopBar.tsx` | `RecorderButton` → `CaptureControl`; add `CaptureFlow` | low |
| `ui/recording/RecorderButton.tsx` | becomes the recording *item* inside the panel, or is deleted | low |
| `ui/recording/RecordingPreview.tsx` | kept, for the empty-bytes case only | low |
| `oxlint.config.ts` | three patterns | medium — must prove rules fire |
| `e2e/43-recording.spec.ts` | the `{ name: 'Record a video' }` lookups → the panel's item | medium |
| `ui/shell/TopBar.test.tsx` | `record.nextElementSibling` no longer means what it did | medium |

**The last two are the real cost of D6** and they are worth stating plainly. The
frozen test asserts DOM adjacency:

```ts
expect(record.nextElementSibling).toBe(screen.getByRole('button', { name: 'Sign out' }))
```

After this change the control is a **wrapper containing a button and a panel**, so
the control's `nextElementSibling` is Sign out but the *item* the person presses
is nested. The test's intent — "the capture control sits immediately left of Sign
out" — survives; its mechanism does not. It should assert on the wrapper, and the
comment should say why the wrapper is the thing in the row.

**The rename breaks 22 assertions, not four.** Measured on this branch:
`TopBar.test.tsx` 4, `RecorderButton.test.tsx` 10, `43-recording.spec.ts` 8 —
plus the 2 in `RecorderButton.tsx` itself (the `aria-label` and a doc comment).
An earlier revision of this document said "exactly four", which was wrong and
would have made the unit look cheaper than it is.

The 10 in `RecorderButton.test.tsx` are not all renames: six test *recording*
behaviour (Stop replaces the button, focus moves to Stop, the timer reads
`00:03`, the name never changes while recording) that survives the change. Those
must be **moved** to drive the indicator, not deleted — they are the only
coverage of the `aria-hidden` timer that the 120-second cap relies on.

---

## 11. Risks

1. **The still path prompts for a screen picker like the video does**, which is a
   heavy interaction for a screenshot and will surprise people who expected
   something instant. Mitigation is copy and the existing paste path; the design
   accepts the cost because redaction is the value, and redaction requires the
   app to hold the pixels. **If this proves to be a real blocker in use**, the
   answer is a paste-shaped entry ("drop a screenshot here") before and after the
   picker, not a lighter picker — there isn't one.
2. **Undocumented GitHub URL limit.** §6.3's budget is a guess with a margin. The
   mitigation is structural (clipboard always complete), not a correct guess.
3. **`ImageBitmap` lifetime.** A missed `close()` is a leak of a full-resolution
   bitmap per screenshot. Cleanup is in a `useEffect` return, and there should be
   a test that a second screenshot does not accumulate bitmaps.
4. **The compose screen is the first component that both holds capture bytes and
   opens a page.** That combination is why §8's override matters and why T-R3
   runs after the handoff, not just before it.
5. **`role="application"` on the canvas** is a strong claim on the keyboard. It
   is correct here — the canvas genuinely implements its own key handling — but
   it must not leak to the rest of the dialog, and Escape must still close.

---

## 12. Open questions for review

- §5.1 — keeping `RecordingPreview` *only* for the empty-bytes case. Decided, and
  the reasoning is above, but it leaves a component with one job and five tests.
  A reviewer who thinks that is not worth a component should say so; the
  alternative is folding the sentence into the compose screen.
- §7.2's two positioning rules (absolute in the wide bar, fixed in the narrow
  one). They follow from the layout rather than from taste, but a reviewer
  looking at a phone should confirm the panel does not cover the field it is
  about to fill in.
- Nothing. §3.2's downscaling was removed: it contradicted the requirements'
  Out-of-scope list, and an oversize still is now reported rather than edited.
