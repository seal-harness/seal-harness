# Report a bug with a capture — Design

**Status**: Rev 4 — all three gate rounds' findings folded in. **Gate round 3
was the last permitted round**; the remaining operator decisions are listed in
§0.1 and in the PR checklist.
**Date**: 2027-01-01
**Requirements baseline**: `docs/superpowers/requirements/2027-01-01-bug-report-requirements.md`
(frozen 2027-01-01, Amendments 1–5 — read it first; this document does not
restate it)
**Branch**: `web/recording-button`
**Supersedes**: `2026-12-07-session-recording-design.md` §4 (the button) and §6
(the preview dialog) only.

## 0.1 What the operator still has to confirm (three, all with a default)

Taken from the rounds' open questions, each answered by the design and flagged
for a yes or a correction:

1. **Save does not close the dialog** (§8). The requirements say Save downloads
   the artifact and never say it closes; closing would destroy the report text
   before it is copied. Default: Save downloads, says "Saved to Downloads", and
   the dialog stays open.
2. **Close appears only once the work is kept** (§8). Before a Copy or a Save, the
   footer offers Discard (left), Save and Copy report; after either, Discard
   becomes **Close**. Default: one destructive button, never two side by side.
   Escape still discards, as the frozen requirements say.
3. **A capture that produced nothing keeps four rows and no `Capture` row** (§3).
   Default: the metadata block omits `Capture`; the sentence "Nothing was
   captured." appears only as the dialog's meta line, which is where the
   requirements put it.

## 0. What this is, in one paragraph

The top bar's `Record` button becomes a **bug icon** with a hover dropdown —
**Record a video** (the recorder already on this branch) and **Screenshot a
region** (new: picker, one frozen frame, crosshair drag, crop). Either capture
opens one **Bug report** dialog showing the artifact, the metadata the app
filled in by itself, and a "what went wrong" box, then offers **Copy report**,
**Save**, and a link to GitHub's bug form. Nothing is sent anywhere but the one
`GET /api/version` the report already makes for its version row.

## 1. Revision log

### Round 3 — triage

PM, Designer, Security and Architect returned; CTO timed out. All 12 blockers
verified against the source; **all IN SCOPE**.

| # | Finding | From | Bucket | Resolution |
|---|---|---|---|---|
| 36 | Save sets `idle`, unmounting the dialog and destroying the report text, so "Save then Copy" is impossible | PM | **IN SCOPE** | §8 — Save stays in `ready`, shows "Saved to Downloads", dialog stays open |
| 37 | Close's meaning was never given; if it destroys the capture it is Discard under another name | PM | **IN SCOPE** | §8 — Close replaces Discard only after a Copy or Save; Escape still discards |
| 38 | The overlay's `role="dialog"` had a description but **no name** (`aria-describedby` is not a name) | Designer | **IN SCOPE** | §7 — `aria-labelledby` to the instruction line; test asserts the name |
| 39 | "Cancel" meant two things (overlay cancel vs dialog cancel→Close), and the overlay's button had no class or container | Designer | **IN SCOPE** | §7 — a `card card-pad` with `btn btn-sm`; §8 — the footer uses **Close** only, never Cancel |
| 40 | The reused `srow-mark-panel` flip looks for `.rail-scroll` (none in the top bar) and no z-index numbers are given | Designer | **IN SCOPE** | §6 — measure against `document.documentElement`; numbers: panel 6, overlay 9, dialog 10 |
| 41 | `ui/bugreport/**` keeps the `**/api/**` ban but the dialog types a `build` prop | Security, Architect | **IN SCOPE** | §8 — `core/bugreport/report.ts` re-exports `type BuildInfo`; the dialog imports it from there |
| 42 | Post-await guards test only the state name; cancel-then-restart lets a stale grab/crop install | Security, Architect | **IN SCOPE** | §5 — a `gen` token incremented on every start/cancel/select, compared after each await; two more cases in test 5 |
| 43 | `getBoundingClientRect()` is the border box; under `object-fit: contain` in a larger box the frame is inset, so the crop is still off | Architect | **IN SCOPE** | §5/§7 — the overlay `<img>` is **intrinsically sized** (`max-width/max-height: 100%`, no width/height); the box *is* the frame |
| 44 | §3 said the empty report carries a `Capture: Nothing was captured.` row; test 2 said it is omitted | Architect | **IN SCOPE** | §3 — the row is **omitted**; the sentence is the meta line only |
| 45 | `43-recording.spec.ts`'s assertions change beyond "the menu": heading, focus, and the URL diff becomes one read | Architect | **IN SCOPE** | §11 — all three stated |
| 46 | The overlay's Escape listener removal on unmount was not stated | Security | **IN SCOPE** | §7 |
| 47 | A shared gate makes a MediaRecorder-less browser refuse screenshots too | Architect | **PRE-EXISTING (narrowing)** | §13 — stated plainly as a deliberate consequence of sharing the gate |

Accepted suggestions: `new Blob([])` for a 0×0 capture and emptiness =
`size === 0 || width === 0 || height === 0`; the extension whitelist per kind;
`frame.release()` on the 0×0 path; the `text` order = rows + whatWentWrong +
attached; the band component's new props named; `.bug-artifact` inherits
`.rec-play`'s radius and background; Discard-first when the footer wraps; the
"what went wrong" box is re-read on every Copy while the rows stay frozen;
citation drift fixed (`recorder.ts:165`, `:176-177`, `:196-207`).

## 2. The layers

| Layer | File | Rule it obeys |
|---|---|---|
| Facts | `core/bugreport/facts.ts` | `CaptureFacts`, `windowText`, `artifactText`. No DOM |
| Report | `core/bugreport/report.ts` | `bugReport(...) -> BugReport`; re-exports `type BuildInfo` |
| Region maths | `core/capture/region.ts` | `dragRect`, `toFramePixels` — pure |
| File name | `core/recording/format.ts` | **Generalised** `fileName(at, kind, type)` |
| Screenshot machine | `core/capture/screenshot.ts` | Policy; the browser only through `ScreenshotDevice` |
| Action record | `core/bugreport/action.ts` | The last action — owner of the one band and one dialog |
| Video machine | `core/recording/recorder.ts` | `start(facts)`, `ready.facts` (§4) |
| The browser | `ui/platform/displayCapture.ts`, `ui/platform/screenshotDevice.ts`, `ui/platform/pageFacts.ts` | The only `getDisplayMedia`, canvas and page reads **for a capture** |
| Views | `ui/bug/BugMenu.tsx`, `ui/bugreport/{ReportDialog,RegionSelect}.tsx` | Thin |

Nothing new in the Haskell gateway. No new dependency (`pngjs` is already a dev
dependency, `e2e/visual/compare.ts:10`).

## 3. What a report is made of

```ts
// core/bugreport/facts.ts
export type CaptureFacts = {
  page: string          // location.pathname — no host, no query, no fragment
  at: number            // ports.clock.now()
  browser: string       // navigator.userAgent
  window: { width: number; height: number; dpr: number; screenWidth: number; screenHeight: number }
}
export type Artifact =
  | { kind: 'image'; bytes: Blob; type: string; width: number; height: number }
  | { kind: 'video'; bytes: Blob; type: string; ms: number }
export function windowText(w: CaptureFacts['window']): string
export function artifactText(a: Artifact): string

// core/bugreport/report.ts
export type { BuildInfo } from '../api/version'   // so ui/bugreport/** imports no api module
export type BugReport = Report & { attached: string | null; dialogNote: string | null }
export function bugReport(
  facts: CaptureFacts, artifact: Artifact | null, build: BuildInfo | null, whatWentWrong: string,
): BugReport
```

- `page` is `location.pathname` (Amendment 4).
- `window` reads `window.innerWidth`/`innerHeight`, `devicePixelRatio`,
  `screen.width`/`height`; jsdom stubs them in the test.
- **Empty** = `bytes.size === 0 || width === 0 || height === 0` → `artifact: null`
  (the machine builds `new Blob([])` for a 0×0 frame rather than letting
  `toBlob` decide).
- **Empty rows**: `Seal version` (from `versionText`, absent when `null`),
  `Page`, `Captured` (`utc`), `Browser`, `Window`. **No `Capture` row** and no
  `attached`; the sentence "Nothing was captured." is the dialog's meta line only.
- **Two voices** (finding 31): `dialogNote` shows beside Save ("Save downloads
  this as a file; attach it to the issue.") and is **not** in `text`; `attached`
  goes into `text` for a maintainer ("A screenshot is attached; the file is in
  Downloads.").
- `text` = the rows, then `whatWentWrong` when non-blank, then `attached`.
- `leftOut` = `Left out: the host, cookies, the transcript, the console log.`

## 4. The video machine — three small changes

1. `start(facts: CaptureFacts)` snapshots the page **at capture time**; a `start`
   that early-returns (`core/recording/recorder.ts:165`) drops the facts.
2. `ready` gains `facts` (closure from `start`).
3. `RecordingPreview` gives way to `ReportDialog`; `note` moves to
   `core/capture/note.ts` as `note(action, state, address)` (§9). The Save name
   and the 60-second cap are unchanged.

## 5. The screenshot machine and its device seam

```ts
// core/capture/screenshot.ts
export type Rect = { x: number; y: number; width: number; height: number }
export type Box = { left: number; top: number; width: number; height: number }

export type GrabbedFrame = {
  image: Blob; width: number; height: number
  crop(rect: Rect): Promise<Blob>   // releases the frame when the Blob resolves
  release(): void                    // drops the frame canvas now (idempotent)
}
export interface ScreenshotDevice {
  support(): RecordingSupport
  grab(): Promise<GrabbedFrame>
}
export type ShotState =
  | { s: 'idle' } | { s: 'pick' }
  | { s: 'frozen'; frame: GrabbedFrame }
  | { s: 'ready'; facts: CaptureFacts; image: Blob; width: number; height: number }
  | { s: 'unavailable'; why: 'insecure' | 'unsupported' }
  | { s: 'failed'; why: 'dismissed' | 'failed' }

export type Screenshot = Store<ShotState> & {
  start(facts: CaptureFacts): Promise<void>
  select(rect: Rect): Promise<void>
  cancel(): void
  save(): string | null
  discard(): void
}
```

Rules the machine owns:

- **`start` early-returns** while `pick`/`frozen`/`ready`.
- **`cancel()` is idempotent and legal in every state** (including `pick`).
- **A `gen` counter** (finding 42) is incremented on every `start`, `cancel` and
  `select`; each await captures it and, after resolving, requires
  `gen === mine && state.s === <expected>`. On a mismatch: `frame.release()` and
  stay `idle` (for a grab) or drop the Blob (for a crop). Without the token,
  cancel-then-restart lets the *first* pick install itself while the state is
  `pick` again.
- **The frame is released the moment `select()` resolves**, and on `cancel()`.
- **A 0×0 frame never enters `frozen`/the overlay**: `frame.release()`, then
  `ready` with `new Blob([])`.
- **`discard()` sets a fresh `{ s: 'idle' }`** — never a spread. **`save()` leaves
  the state `ready`** and returns the name (§8).
- `save()` names the file with `fileName(facts.at, 'image', type)` and catches a
  throwing writer, returning `null` and leaving `ready` (the recorder's contract
  minus the state change, `core/recording/recorder.ts:196-207`).

`browserScreenshot` (`ui/platform/screenshotDevice.ts`) shares
`ui/platform/displayCapture.ts` (`displaySupport()`, `refusalOf(e)`) with the
recorder instead of copying it; `recordingDevice.ts`'s "the only place" comment
is updated to name both files.

- `getDisplayMedia({ video: true, audio: false })`, same refusal mapping
  (`recordingDevice.ts:45-51`).
- One `<video>` off the stream, awaited against **`FRAME_DEADLINE_MS = 2000`**
  (the recorder's `STOP_DEADLINE_MS`, `recordingDevice.ts:7`), then `drawImage`
  into a `videoWidth × videoHeight` canvas; `stopTracks(stream)` in a **`finally`**
  on every exit.
- `crop(rect)` = `drawImage(frameCanvas, x, y, w, h, 0, 0, w, h)` + `toBlob`;
  the frame canvas is released when `crop` resolves.
- `setPointerCapture` guarded; the extension is a **per-kind whitelist**
  (`image/png` → `png`, `video/webm` → `webm`, else a literal), never derived
  from the MIME string.
- No pixels → a 0×0 frame and `new Blob([])`, not a throw.

`core/capture/region.ts` — the only arithmetic:

```ts
export function dragRect(a: Point, b: Point, bounds: Size, min?: number): Rect | null
export function toFramePixels(rect: Rect, shown: Box, frame: Size): Rect
```

**The overlay's `<img>` is intrinsically sized** (finding 43) — no explicit
width/height, only `max-width: 100%; max-height: 100%` — so the element's border
box *is* the painted frame and `shown = getBoundingClientRect()` needs no
letterbox correction. (Under `object-fit: contain` in a larger box the painted
frame is inset by the margins and the mapping would be wrong; that is why it is
not used here.) Drag points are viewport coordinates; the image's `left`/`top`
are subtracted **before `dragRect`**, then the box's size maps into the frame's
pixels. A zero shown size returns the rect untouched; both clamps are on the
frame's size.

## 6. The button and the dropdown

`ui/bug/BugMenu.tsx` — behaviour copied from `ui/shell/SessionMarkMenu.tsx`:

- pointer enter/leave gated on `pointerType === 'mouse'` (`:102-103`);
- **a tap/click opens the panel** (`:126-130`); choosing an item closes the panel
  before the picker opens;
- keyboard focus opens; Tab walks the two items;
- Escape closes and returns focus to the icon (`afterEscape`, `:60,104,113`);
- an outside `pointerdown` closes (`:64-69`);
- `role="group"` with two plain buttons (`:138`), not `role="menu"`.

The button is `className="icon-btn"` (`seal.css:88`) with `aria-haspopup`,
`aria-expanded`, `aria-label="Report a bug"`, and a new **`Bug`** glyph in
`ui/kit/icons.tsx` drawn at **12 px, `strokeWidth 2`, viewBox 16**.

The panel **reuses the `srow-mark-panel` / `srow-mark-item` rules**
(`app.css:190-196`). Its flip-up, re-derived for the top bar (finding 40): a
`position: relative` wrapper; a `useLayoutEffect` measuring
**`document.documentElement`** (there is no `.rail-scroll` here — the precedent's
`closest('.rail-scroll')` finds nothing and falls back to the same element);
`right: 0` under the icon; `data-open-up` when below is smaller than above;
`maxHeight` clamped when neither fits.
**z-index, once**: panel **6** (inherited from `srow-mark-panel`), overlay **9**,
dialog **10** (as `RecordingPreview.tsx:40` today).

While a recording runs the **existing** `RecorderButton` renders the Stop group
in the menu's place (CTO-S1); its focus move is at `RecorderButton.tsx:29-30`.

`TopBar`'s trailing group (`:82-88`, one const rendered in **both** layouts at
`:114` and `:118`) becomes:

```tsx
<span className="push"><span className="row">
  {recState.s === 'recording' ? <RecorderButton /> : <BugMenu … />}
  {access.signOut ? <SignOut … /> : null}
</span></span>
```

Both items call `recorder.start(facts)` / `screenshot.start(facts)` with the
facts snapshot taken **at that click** and record the last action (§9). `TopBar`
owns the one `getVersion` read and passes `build: BuildInfo | null` (typed
through `core/bugreport/report.ts`'s re-export) to the dialog.

## 7. The region overlay

`ui/bugreport/RegionSelect.tsx` renders only while `shotState.s === 'frozen'`. A
full-window layer (`position: fixed; inset: 0`, **z-index 9**) painting
`background: var(--scrim)`.

- the layer carries `role="dialog"`, `aria-modal="true"`, and
  **`aria-labelledby` pointing at the instruction line** (finding 38) — a name,
  not only a description;
- the frame is an `<img src={objectUrl}>`, **intrinsically sized** (§5), with
  `alt="Frozen screen — drag to choose a region"`, its URL in a `useMemo`
  revoked in an effect keyed on it (`RecordingPreview.tsx:26-27`);
- `cursor: crosshair` on the layer;
- **the instruction and the way out** sit together in one `card card-pad`
  (`--surface`) at the top centre of the overlay, in `--text`, **outside the
  drag target** so a live drag cannot swallow the button (finding 39): the
  sentence **"Drag a rectangle. Escape cancels."** and a **`btn btn-sm` Cancel**
  (the only "Cancel" in the feature);
- **focus moves to Cancel on mount** (`autoFocus`);
- Escape is caught **on the window** while frozen and the listener is **removed
  on unmount** (finding 46); Escape and Cancel both call `shot.cancel()` and
  **return focus to the bug icon**;
- `pointerdown` starts a drag (guarded pointer capture), `pointermove` updates
  the preview, `pointerup` finishes: subtract `left`/`top`, `dragRect(a, b,
  shown)`, `toFramePixels(rect, shown, frame)` → `shot.select(pixelRect)`;
- Escape, or a press that never moved, cancels;
- the outline and the size in frame pixels are drawn live;
- the overlay covers the bar and **blocks its clicks** — a stated test; nothing
  in the app pauses.

## 8. The report dialog

`ui/bugreport/ReportDialog.tsx`, rendered by `TopBar` from the last action's
`ready` state — **one dialog**. House markup (`scrim` + `dialog`, `fixed`,
`aria-modal`, `aria-labelledby`):

- `<h2 className="t-head">Bug report</h2>`
- the artifact — `<img>` or `<video controls>` (caption note), capped by
  **`.bug-artifact`** (`max-width: 100%`, `max-height: 60vh`, radius and
  `--sunken` background carried over from the removed `.rec-play`); URL via
  `useMemo` + revoke effect; on discard the dialog **unmounts in the same commit
  that revokes**;
- the meta line: `artifactText(artifact)` + `formatSize(bytes.size)` ("1240 × 480
  pixels · 84.0 kB" / "6 seconds · 1.4 MB") or **"Nothing was captured."**;
- the rows in the `kv mono` grid (`ReportDialog.tsx:47`, `120px 1fr`, long values
  wrapping), fed from the one `bugReport()` result the copy uses;
- a `<div className="field"><label htmlFor>` + **`className="textarea"`** box
  labelled **What went wrong** (`seal.css:109-112`);
- `dialogNote` (§3) beside Save, and `leftOut` below;
- a static link to
  `https://github.com/seal-harness/seal-harness/issues/new?template=bug_report.yml`,
  `target="_blank" rel="noreferrer"` (the dialog survives the tab switch);
- footer (wraps; Discard first via `margin-right: auto`): **Discard**
  (`btn btn-danger`), **Save** (`btn btn-primary`), **Copy report**.

**What each action does** (findings 36, 37):

| Action | State after | What the person sees |
|---|---|---|
| **Copy report** | unchanged (`ready`) | the rows shown = the text copied; `role="status"` "Copied"; the button relabels **Copy again** (`ReportDialog.tsx:63-66`) |
| **Save** | unchanged (`ready`) — **the dialog stays open** | the file downloads; `role="status"` "Saved to Downloads"; Copy and the text box stay usable |
| **Discard** | `{ s: 'idle' }` | the capture is dropped; the dialog closes; focus returns to the bug icon |
| **Close** | `{ s: 'idle' }` | the same, and **shown only once a Copy or a Save has happened** — before that the left button is Discard |
| **Escape** | `{ s: 'idle' }` | drops the only copy and closes (frozen requirement) |

So there is never a second destructive button, and "Cancel" means only the
overlay's button.

States, all enumerated:

| State | What shows | Focus |
|---|---|---|
| normal | artifact, rows, text box, Discard / Save / Copy report | **Copy report** |
| empty (`artifact === null`) | "Nothing was captured." as the meta line, four rows, text box, GitHub link | **Discard** (`RecordingPreview.tsx:34`) |
| copied | "Copied" + Check; Copy again | Copy |
| saved | "Saved to Downloads"; the left button is now **Close** | Save |
| clipboard refused | `t-meta bad` sentence + the text selected in a read-only box (`ReportDialog.tsx:55-60`) | the text box |
| save failed | `role="status"` line in the footer, dialog stays open (`save()` returned `null`) | Save |

- **The one request**: `getVersion(ports)` is called by **`TopBar`** when the
  dialog opens; `build` is passed down; `ui/bugreport/**` imports no
  `core/api/**` module (the type comes from `core/bugreport/report.ts`).
- **The frozen snapshot**: the rows and the copied text are one snapshot taken at
  the first Copy; a `Seal version` row that settles later appears only on "Copy
  again". The **"what went wrong" box is re-read on every Copy** (it is the
  person's own text, not a metadata row).
- **On every close — Discard, Close, Escape — focus returns to the bug icon.**
- **Save** writes `seal-screenshot-<date>-<time>.png` / `seal-recording-….webm`
  through the injected `saveBytes`, and leaves the dialog open.

## 9. One band, one dialog, one last action

`core/bugreport/action.ts` holds `{ last: 'record' | 'screenshot' | null }`.

- **One band** — `RecorderNote` becomes a band taking both machines' states plus
  `last` and `address` (props named here; today it takes `{ recorder, address }`).
  `note(action, state, address)` in `core/capture/note.ts` (parameter type
  `RecorderState | ShotState`) returns at most one `{ text, tone }`; the old
  `note` export in `core/recording/recorder.ts:55-67` is **removed**, and
  `RecordingPreview.test.tsx` moves to `note.test.ts`.
- The action names the sentence (Amendment 5): `Screenshot needs https:// or
  localhost. This page is at <address>.` / `This browser can't take a
  screenshot.` / `Nothing was captured.`; recording's sentences unchanged.
- A second press replaces the first note.
- **One dialog**: the last action's `ready` wins; the loser is discarded on close.

## 10. Lint and coverage

Two rule builders, kept apart (finding 24): `requestImport` is
`{ group: ['**/api/client'], importNames: ['request'] }` (`oxlint.config.ts:43`)
— it bans the *name*; the module ban is the bare `{ group: ['**/api/**'] }`
entry (`:126`). Insertion point: after `recordingDevice.ts` (`:133-145`), before
the test overrides (`:148-149`).

1. `**/src/core/capture/**` — `coreGlobals`/`coreProperties` + `console`,
   `upload`, `**/api/**`.
2. `**/src/ui/bugreport/**` — the `ui/recording/**` set unchanged, **including
   the full `**/api/**` module ban**; the dialog reaches `BuildInfo` only through
   `core/bugreport/report.ts`'s re-export (§3). Fixture: `**/api/version` rejected.
3. `**/src/ui/platform/screenshotDevice.ts` — `recordingDevice.ts`'s set, plus the
   hand-written **`sendBeacon`** ban (`:139-140`, a one-off not in the shared
   parts) and **`console`** (a refusal error can name the picked window,
   `recordingDevice.ts:38-40`).
4. **`core/bugreport/**` stays under the plain core override** (as
   `core/setup/report.ts:1`): it needs `import type { BuildInfo }`.
5. One `lint-fixtures` file per addition.

**Coverage**: `vitest.config.ts:75` excludes by literal path, so
`src/core/capture/testing.ts` is covered by `screenshot.test.ts`. New core
modules clear the gated thresholds (`.coverage-thresholds.json`, repo root);
`make coverage` is a required pre-PR command.

## 11. File map and tests

| File | Change | Test |
|---|---|---|
| `core/bugreport/facts.ts` | new | `facts.test.ts` |
| `core/bugreport/report.ts` | new; re-exports `BuildInfo` | `report.test.ts` |
| `core/bugreport/action.ts` | new | `action.test.ts` |
| `core/capture/region.ts` | new | `region.test.ts` |
| `core/capture/note.ts` | new `note(action, state, address)` | `note.test.ts` |
| `core/capture/screenshot.ts` | new | `screenshot.test.ts` |
| `core/capture/testing.ts` | new fake device | covered by `screenshot.test.ts` |
| `core/recording/format.ts` | **generalised** `fileName(at, kind, type)` | `format.test.ts` updated |
| `core/recording/recorder.ts` | `start(facts)`, `ready.facts`; `note` removed | existing tests updated |
| `ui/platform/displayCapture.ts` | new shared gate | `displayCapture.browser.test.tsx` |
| `ui/platform/screenshotDevice.ts` | new | `screenshotDevice.browser.test.tsx` |
| `ui/platform/pageFacts.ts` | new | `pageFacts.test.ts` |
| `ui/bug/BugMenu.tsx` | new | `BugMenu.test.tsx` |
| `ui/bugreport/ReportDialog.tsx` | new (replaces `RecordingPreview`) | `ReportDialog.test.tsx` |
| `ui/bugreport/RegionSelect.tsx` | new | `RegionSelect.test.tsx` |
| `ui/recording/RecordingPreview.tsx` | keeps `RecorderNote` (new props) | `RecorderNote.test.tsx` |
| `ui/recording/context.tsx` | provides the screenshot machine | provider test |
| `ui/kit/icons.tsx` | `Bug` glyph (12 px) | — |
| `ui/shell/TopBar.tsx` | the pair, the dialog, the overlay, the `getVersion` read | `TopBar.test.tsx` |
| `styles/app.css` | `.bug-report`, `.bug-artifact`, wrapping footer, overlay card, panel reuse | — (stated unverified) |
| `oxlint.config.ts` | three overrides + fixtures | `selftest.mjs` |
| `e2e/43-recording.spec.ts` | **heading → "Bug report"; focus → Copy report; the URL diff becomes `['GET /api/version']`** | — |
| `e2e/44-bug-report.spec.ts` | new | — |

### Core

1. `windowText`, `artifactText`, `utc`: every row exactly; `artifactText` has no
   empty branch.
2. `bugReport`: rows in order; `Page` has no host, query or fragment; a null
   `build` drops `Seal version`; a null `artifact` **omits `Capture` and
   `attached`**; a blank `whatWentWrong` adds nothing; `text` = rows +
   `whatWentWrong` + `attached`; `dialogNote` is not in `text`.
3. `dragRect`: any direction positive; clamped; degenerate null; a bounded-loop
   property test under the 1000 ms core limit.
4. `toFramePixels`: 2× halves; identity is identity; **an offset frame maps the
   pointer to the pixels under it**; zero shown size returns the rect.
5. `screenshot`: the happy path; `cancel` from `pick` and `frozen`; `select` when
   not `frozen` no-op; `discard` from `frozen` releases; `save` returns the name
   and **leaves `ready`**; a throwing writer returns `null` and leaves `ready`;
   `start` while busy no-op; zero-size frame skips the overlay and builds
   `new Blob([])`; **`cancel` while `grab()` in flight → released**; **`cancel`
   while the crop encodes → stays `idle`**; **cancel-then-start while a grab is
   in flight → the stale frame is released, not frozen**; **cancel-then-new-capture
   while a crop encodes → the stale Blob is dropped**; `insecure`/`unsupported`
   never ask the device.
6. **No network, no storage** in the machine (both machines).
7. `note(action, state, address)`: every sentence, both actions; one band;
   last-wins.
8. `fileName`: `seal-screenshot-<stamp>.png` and `seal-recording-<stamp>.webm`,
   from `facts.at`; no `type` value can put `/` or `..` in the name.

### UI (jsdom)

9. `BugMenu`: icon named "Report a bug"; hover opens; **a tap opens**; touch
   `pointerenter` alone does not; focus opens; Escape closes and returns focus;
   outside `pointerdown` closes; the panel flips up.
10. `TopBar`: the icon is immediately before Sign out, both layouts, protection
    off; while recording the icon is absent and Stop shows.
11. `RegionSelect`: stubs the image's `getBoundingClientRect` (intrinsic box) and
    asserts the translated rect; a click without a drag cancels; Escape cancels;
    Cancel is focused on mount, is a real button, and is **not** inside the drag
    target; **the layer's accessible name is "Drag a rectangle. Escape cancels."**;
    Escape/Cancel return focus to the icon.
12. `ReportDialog`: shows the artifact, rows, text box; **Copy copies exactly the
    rows shown and is enabled before the version read settles**; a row settling
    after a copy appears only on "Copy again"; **the text box is re-read on every
    Copy**; **Save leaves the dialog open and Copy still works**; **Close appears
    only after a Copy or Save**; the copied state and refused-clipboard state
    show; a throwing writer shows the footer status; the empty capture says
    "Nothing was captured." with focus on Discard and no Save/Copy; Discard/Escape/
    Close return focus to the icon; the URL is revoked; one `(GET, /api/version)`.
13. The provider hands `saveBytes`; facts carry no host/query/fragment; one band,
    keyed on the last action; two presses in a row show only the second sentence.

### Browser (`screenshotDevice.browser.test.tsx`, `displayCapture.browser.test.tsx`)

14. A real still capture over a painted canvas: a non-empty PNG, the frame's
    `width × height`, and a crop returning that rectangle's pixels.
15. **No track survives**: the happy path, a never-painting stream (deadline), a
    track ending mid-grab, a `video` error, a `toBlob` failure.
16. The shared gate: `support()` and the refusal mapping match the recorder's.

### e2e (`44-bug-report.spec.ts`)

17. **Screenshot path**: stub `getDisplayMedia` to a canvas, open the menu, pick
    **Screenshot a region**, drag, see the dialog + rows, Save, receive
    `seal-screenshot-*.png`, read its dimensions with **`pngjs`**; **the "what
    went wrong" text reaches the copied report**.
18. **The request set**: a screenshot flow's URL set adds at most
    `GET /api/version`; stores unchanged.
19. **Video path** (from `43-recording.spec.ts`): icon → **Record a video** → pick
    → Stop → the **Bug report** dialog.
20. **Fit** at 390, 1100, 1440 px: the bar with the bug icon, the band, the dialog
    footer, and a wide screenshot contained, not scrolled sideways.

## 12. What this does not do

Out of scope in the requirements: no send, no upload, no token, no server route;
no annotation; no keyboard rectangle; no choice of another window; no
console/transcript/session id; no settings. Follow-ups: a "Steps to reproduce"
prompt.

## 13. Risks

| Risk | Where it shows | Covers it |
|---|---|---|
| A stale grab/crop installs after cancel | the wrong frame, or a reopened dialog | §5 `gen` token + test 5 |
| The mapping is wrong for a scaled or 2× frame | a crop shifted or a quarter-sized | §5 intrinsic `<img>` + `Box` + test 4 |
| The sharing indicator outlives the grab | still sharing after the dialog | §5 `finally` + deadline, test 15 |
| A lint override loses the rules it replaces | a capture could be fetched | §10 + fixtures |
| Rows drift from the copied text | the copy differs | one snapshot at Copy, test 12 |
| The panel or footer clips | an item unreachable | flip-up §6, wrapping footer §8, e2e 20 |

**Verification honesty.** The screenshot gate does not block (`approved.json` is
`{}`, `UNAPPROVED_REPORT_ONLY = true`, `e2e/visual/approval.ts:39`) but the run
**rewrites `e2e/visual/differences.md`** and `gate.yml:341-347` fails if it is
stale — regenerating and committing it is part of this change. Commands proving
Done-when 11: `make check`, `npm --prefix frontend run test:browser`,
`npm --prefix frontend run test:visual`, `make coverage`. Done-when 12 (a human
captures, copies, saves, opens both) goes in the PR checklist.

**Pre-existing narrowing, stated plainly** (finding 47): sharing
`displaySupport()` means a browser with `getDisplayMedia` and **no
`MediaRecorder`** reports "unsupported" for screenshots too. Left as is: the
screenshot path does not need an encoder, but the shared gate keeps one rule for
both, and such a browser is rare. A follow-up may give `displaySupport()` a
`needsRecorder` flag.
