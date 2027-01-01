# Report a bug with a capture — Design

**Status**: Rev 6 — one correction after the plan gate (§9: `address` stays the
origin, not the pathname). Rev 5 folded in round 4. Round 4 returned
**2 APPROVE (Security, Designer) and 3 NEEDS_REVISION (PM, CTO, Architect)**,
and every remaining blocker was a one-line wording or rule fix — the
proportionality signal the gate's own skill calls "stop reviewing and
implement". No further gate round is planned; the operator decisions in §0.1
are the last open items.
**Date**: 2027-01-01
**Requirements baseline**: `docs/superpowers/requirements/2027-01-01-bug-report-requirements.md`
(frozen 2027-01-01, Amendments 1–5 — read it first; this document does not
restate it)
**Branch**: `web/recording-button`
**Supersedes**: `2026-12-07-session-recording-design.md` §4 (the button) and §6
(the preview dialog) only.

## 0.1 What the operator still has to confirm

Two decisions, each with a default, and one note:

1. **Close is conditional** (§8). The frozen action list names Close
   unconditionally (`requirements:174`) and Constraint 3 lists it among the
   controls to reach. Rev 5 instead shows **Discard** until a Copy or a Save has
   happened and **Close** after — so there is never a second destructive button
   beside the first. **This is the one place the design narrows the frozen action
   list**; if you reject it, the fallback is that Close is present from the first
   frame *and* acts exactly like Discard (two buttons with the same effect).
   **Default: take the conditional Close.**
2. **Save keeps the dialog open** (§8). This is *not* really a choice: the
   requirements say only that Save downloads the artifact, and the first Copy
   freezes the rows, so a Save that unmounted the dialog would destroy the
   report text before it could be copied. Recorded here so it is not discovered
   later as a surprise. **Default: Save leaves `ready`.**
3. *Editorial (already done):* Done-when 6 of the requirements read "path and
   query, with no host and no query" — a leftover clause from before Amendment 4.
   Corrected to "path, with no host, no query and no `#fragment`", matching
   Amendment 4's body and the metadata table. No behaviour change.

## 0. What this is, in one paragraph

The top bar's `Record` button becomes a **bug icon** with a hover dropdown —
**Record a video** (the recorder already on this branch) and **Screenshot a
region** (new: picker, one frozen frame, crosshair drag, crop). Either capture
opens one **Bug report** dialog showing the artifact, the metadata the app
filled in by itself, and a "what went wrong" box, then offers **Copy report**,
**Save**, and a link to GitHub's bug form. Nothing is sent anywhere but the one
`GET /api/version` the report already makes for its version row.

## 1. Revision log

### Round 4 — triage

All five returned. 2 APPROVE (Security, Designer), 3 NEEDS_REVISION (PM 3,
CTO 2, Architect 3). **8 blockers**, all verified against the source, **7 IN
SCOPE**, 1 partly a CONSTRAINT CORRECTION.

| # | Finding | From | Bucket | Resolution |
|---|---|---|---|---|
| 48 | The Save/Close/Escape semantics were never applied to the **recording** half: `recorder.save()` still sets `idle`, so finding 36 survives on the video path | PM (also CTO, Arch) | **IN SCOPE** | §4 item 4 — `recorder.save()` leaves `ready`; test 12 asserts it for both artifacts |
| 49 | §8's Save row said "stays open, Copy usable" **unconditionally**, but an empty capture has no Save | CTO | **IN SCOPE** | §8 — "absent when `artifact === null`" |
| 50 | "four rows" for an empty capture; the count is 4 **or** 5 and depends on when the version read settles | PM, Designer, CTO | **IN SCOPE** | §3/§8 — no count at all; say only "no `Capture` row" |
| 51 | Default 2 (conditional Close) narrows the frozen action list but was filed as a mere default | PM, Designer | **IN SCOPE** | §0.1 item 1 — named as the one narrowing, with a stated fallback |
| 52 | The `gen` guard's mismatch branch says "stay idle" — which would **clobber a newer start's `pick`** | Architect | **IN SCOPE** | §5 — on mismatch, release/drop and **return without touching the store**; "idle" only when no newer start owns it |
| 53 | The overlay `<img>`'s box is not necessarily the frame: the fixed layer has no definite height, and the clamp ran on viewport coordinates | Architect | **IN SCOPE** | §7 — the layer is a flex container with a definite height; `left`/`top` are subtracted **before** clamping; a press outside the image is ignored |
| 54 | `screenshotDevice.ts` (which owns the captured stream) can still import `**/api/**`, and `pageFacts`/`displayCapture` sit in the permissive platform tree | Arch, Sec | **IN SCOPE** | §10 — one override for all three platform files, adding the `**/api/**` ban, `sendBeacon`, `console`, stores |
| 55 | "`recordingDevice.ts`'s set carries the `**/api/**` ban, mirror it verbatim" | Architect | **CONSTRAINT CORRECTION** | Its override passes no imports array (`oxlint.config.ts:133-145`) — there is no ban to mirror. The ban is **added** to the new files rather than copied |
| 56 | `artifactText` "has no empty branch" vs a 0×0 `ready` needing a width/height | Architect | **IN SCOPE** | §5 — a 0×0 capture carries `width: 0, height: 0`; empty is decided in `bugReport`, not `artifactText` |

Accepted suggestions: `.bug-report .dialog-actions` (never a bare
`.dialog-actions`, which the setup report dialog shares — Designer); focus to
the bug icon when a menu item is chosen (Designer); the band's `<address>` is
the **pathname**, never the fragment (Security); a `location.*`
restricted-property entry in core so only `pathname` can reach the Page row
(Security); `discard()` relies on the state half of the guard — stated
(Security); the row snapshot lives in `ReportDialog` state (Architect); dead
`.rec-preview`/`.rec-play` renamed into `.bug-artifact` (Designer); citations
re-pointed (`RecordingPreview.tsx:45`, `:25-26`, `:30-34`).

**Not a design change:** the Page row on `/sessions/<id>` carries the session
id. The requirements' own example says `/sessions/20261207-140233-123`, so this
is a pre-existing operator-chosen inconsistency; recorded in the PR checklist,
not changed unilaterally (Security).

## 2. The layers

| Layer | File | Rule it obeys |
|---|---|---|
| Facts | `core/bugreport/facts.ts` | `CaptureFacts`, `windowText`, `artifactText`. No DOM |
| Report | `core/bugreport/report.ts` | `bugReport(...) -> BugReport`; re-exports `type BuildInfo` |
| Region maths | `core/capture/region.ts` | `dragRect`, `toFramePixels` — pure |
| File name | `core/recording/format.ts` | **Generalised** `fileName(at, kind, type)` |
| Screenshot machine | `core/capture/screenshot.ts` | Policy; the browser only through `ScreenshotDevice` |
| Action record | `core/bugreport/action.ts` | The last action — owner of the one band and one dialog |
| Video machine | `core/recording/recorder.ts` | `start(facts)`, `ready.facts`, `save()` leaves `ready` (§4) |
| The browser | `ui/platform/displayCapture.ts`, `ui/platform/screenshotDevice.ts`, `ui/platform/pageFacts.ts` | The only `getDisplayMedia`, canvas and page reads **for a capture**; one shared lint override |
| Views | `ui/bug/BugMenu.tsx`, `ui/bugreport/{ReportDialog,RegionSelect}.tsx` | Thin |

Nothing new in the Haskell gateway. No new dependency (`pngjs` already a dev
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
export function artifactText(a: Artifact): string   // no empty branch

// core/bugreport/report.ts
export type { BuildInfo } from '../api/version'   // so ui/bugreport/** imports no api module
export type BugReport = Report & { attached: string | null; dialogNote: string | null }
export function bugReport(
  facts: CaptureFacts, artifact: Artifact | null, build: BuildInfo | null, whatWentWrong: string,
): BugReport
```

- `page` is `location.pathname` (Amendment 4) — enforced by lint (§10).
- `window` reads `window.innerWidth`/`innerHeight`, `devicePixelRatio`,
  `screen.width`/`height`; jsdom stubs them in the test.
- **Empty** = `bytes.size === 0 || width === 0 || height === 0` →
  `artifact: null` (decided in `bugReport`, **not** in `artifactText`). The
  machine builds `new Blob([])` and carries `width: 0, height: 0`.
- **Empty rows**: every row except `Capture` — `Seal version` (from
  `versionText`, present only when the read settled), `Page`, `Captured`
  (`utc`), `Browser`, `Window`; no `attached`. The count is **not** stated
  anywhere: it is four or five depending on the version read.
- **Two voices** (finding 31): `dialogNote` shows beside Save ("Save downloads
  this as a file; attach it to the issue.") and is **not** in `text`; `attached`
  goes into `text` for a maintainer ("A screenshot is attached; the file is in
  Downloads.").
- `text` = the rows, then `whatWentWrong` when non-blank, then `attached`.
- `leftOut` = `Left out: the host, cookies, the transcript, the console log.`
- "Nothing was captured." appears in three distinct places and none overwrites
  another: the dialog's meta line, the band sentence for a refused capture
  (§9), and a unit-test name.

## 4. The video machine — four small changes

1. `start(facts: CaptureFacts)` snapshots the page **at capture time**; a `start`
   that early-returns (`core/recording/recorder.ts:165`) drops the facts.
2. `ready` gains `facts` (closure from `start`).
3. `RecordingPreview` gives way to `ReportDialog`; `note` moves to
   `core/capture/note.ts` as `note(action, state, address)` (§9).
4. **`save()` no longer sets `idle`** (finding 48): it returns the name and
   leaves `ready`, as the screenshot machine does. Closing is `discard()` /
   `onClose`, driven by TopBar. The Save name (`seal-recording-….webm`) and the
   60-second cap are unchanged.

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
- **The `gen` token** (findings 42, 52): incremented on every `start`, `cancel`
  and `select`; each await captures it and, after resolving, requires
  `gen === mine`. **On a mismatch the branch releases the frame (or drops the
  Blob) and returns without writing the store** — the state belongs to whatever
  bumped `gen`, so writing `idle` would clobber a newer start's `pick`. This is
  the recorder's own shape (`core/recording/recorder.ts:181-182`: stop, return,
  never `set`). `discard()` does not bump `gen`; its mismatch is caught by the
  `state.s` half of the guard, because it installs a fresh `{ s: 'idle' }`.
- **The frame is released the moment `select()` resolves**, and on `cancel()`.
- **A 0×0 frame never enters `frozen`/the overlay**: `frame.release()`, then
  `ready` with `image: new Blob([])`, `width: 0`, `height: 0`.
- **`discard()` sets a fresh `{ s: 'idle' }`** — never a spread. **`save()` leaves
  the state `ready`** and returns the name (§8).
- `save()` names the file with `fileName(facts.at, 'image', type)` and catches a
  throwing writer, returning `null` and leaving `ready`.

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
  (`image/png` → `png`, `video/webm` → `webm`, else a literal).
- No pixels → a 0×0 frame and `new Blob([])`, not a throw.

`core/capture/region.ts` — the only arithmetic:

```ts
export function dragRect(a: Point, b: Point, bounds: Size, min?: number): Rect | null
export function toFramePixels(rect: Rect, shown: Box, frame: Size): Rect
```

**The overlay's `<img>` is intrinsically sized** (finding 43) — no explicit
width/height, only `max-width: 100%; max-height: 100%` — and **the layer is a
flex container with a definite height** (`display: flex; align-items: center;
justify-content: center`; finding 53), so the element's border box *is* the
painted frame and `shown = getBoundingClientRect()` needs no letterbox
correction. Drag points arrive in viewport coordinates and **the image's
`left`/`top` are subtracted before any clamping** — `dragRect` is only ever
handed image-local coordinates — and then the box's size maps into the frame's
pixels. A zero shown size returns the rect untouched; both clamps are on the
frame's size.

## 6. The button and the dropdown

`ui/bug/BugMenu.tsx` — behaviour copied from `ui/shell/SessionMarkMenu.tsx`:

- pointer enter/leave gated on `pointerType === 'mouse'` (`:102-103`);
- **a tap/click opens the panel** (`:126-130`);
- **choosing an item closes the panel and returns focus to the bug icon** (the
  same as Escape) before the picker opens — so on the `insecure`/`unsupported`
  path, where no dialog ever mounts, focus does not drop to `body`;
- keyboard focus opens; Tab walks the two items;
- Escape closes and returns focus to the icon (`afterEscape`, `:60,104,113`);
- an outside `pointerdown` closes (`:64-69`);
- `role="group"` with two plain buttons (`:138`), not `role="menu"`.

The button is `className="icon-btn"` (`seal.css:88`) with `aria-haspopup`,
`aria-expanded`, `aria-label="Report a bug"`, and a new **`Bug`** glyph in
`ui/kit/icons.tsx` at **12 px, `strokeWidth 2`, viewBox 16**.

The panel **reuses the `srow-mark-panel` / `srow-mark-item` rules**
(`app.css:190-196`). Its flip-up, re-derived for the top bar: a
`position: relative` wrapper; a `useLayoutEffect` measuring
**`document.documentElement`** (there is no `.rail-scroll` here); `right: 0`
under the icon; `data-open-up` when below is smaller than above; `maxHeight`
clamped when neither fits. **z-index, once**: panel **6**, overlay **9**, dialog
**10** (`.scrim` inline, `RecordingPreview.tsx:45`). The panel's wrapper sits
inside `.topbar`, which creates no stacking context of its own, so 6 stays above
the page content (`.tostart` is 1, `model-box-list` 50 but not in the bar).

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
through `core/bugreport/report.ts`'s re-export).

## 7. The region overlay

`ui/bugreport/RegionSelect.tsx` renders only while `shotState.s === 'frozen'`. A
full-window flex layer (`position: fixed; inset: 0`, **z-index 9**,
`display: flex; align-items: center; justify-content: center`) painting
`background: var(--scrim)`.

- the layer carries `role="dialog"`, `aria-modal="true"`, and
  **`aria-labelledby` pointing at the instruction line** (finding 38);
- the frame is an `<img src={objectUrl}>`, **intrinsically sized** (§5), with
  `alt="Frozen screen — drag to choose a region"`, its URL in a `useMemo`
  revoked in an effect keyed on it (`RecordingPreview.tsx:25-26`);
- `cursor: crosshair` on the layer;
- **the instruction and the way out** sit together in one `card card-pad`
  (`--surface`) at the top centre of the overlay, in `--text`, **outside the
  drag target**: the sentence **"Drag a rectangle. Escape cancels."** and a
  **`btn btn-sm` Cancel** — the only "Cancel" in the feature;
- **focus moves to Cancel on mount** (`autoFocus`);
- Escape is caught **on the window** while frozen, the listener **removed on
  unmount**; Escape and Cancel both call `shot.cancel()` and **return focus to
  the bug icon**;
- `pointerdown` starts a drag (guarded pointer capture) — **a press outside the
  image's box is ignored** (it is not in the image's coordinate space) — then
  `pointermove` updates the preview and `pointerup` finishes: subtract
  `left`/`top`, `dragRect(a, b, shown)`, `toFramePixels(rect, shown, frame)` →
  `shot.select(pixelRect)`;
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
  `--sunken` background carried over from the removed `.rec-play`);
- the meta line: `artifactText(artifact)` + `formatSize(bytes.size)` ("1240 × 480
  pixels · 84.0 kB" / "6 seconds · 1.4 MB") or **"Nothing was captured."**;
- the rows in the `kv mono` grid (`ReportDialog.tsx:47`, `120px 1fr`, long values
  wrapping), fed from the one `bugReport()` result the copy uses;
- a `<div className="field"><label htmlFor>` + **`className="textarea"`** box
  labelled **What went wrong** (`seal.css:109-112`);
- `dialogNote` (§3) beside Save, and `leftOut` below;
- a static link to
  `https://github.com/seal-harness/seal-harness/issues/new?template=bug_report.yml`,
  `target="_blank" rel="noreferrer"`;
- footer (wraps; Discard first via `margin-right: auto`): **Discard**
  (`btn btn-danger`), **Save** (`btn btn-primary`), **Copy report**.

**CSS, scoped so the setup report dialog is untouched** (Designer):
`.seal .bug-report { width: min(560px, 100% - 32px) }` (the width `.rec-preview`
had) and `.seal .bug-report .dialog-actions { flex-wrap: wrap }` — **never** a
bare `.seal .dialog-actions`, which the setup report dialog also uses
(`ReportDialog.tsx:59-65`). `.rec-preview` and `.rec-play` are renamed into
`.bug-report` / `.bug-artifact` (no dead rules).

**What each action does** (findings 36, 37, 48):

| Action | State after | What the person sees |
|---|---|---|
| **Copy report** | unchanged (`ready`) | the rows shown = the text copied; `role="status"` "Copied"; the button relabels **Copy again** |
| **Save** — **absent when `artifact === null`** | unchanged (`ready`) — **the dialog stays open** | the file downloads; `role="status"` "Saved to Downloads"; Copy and the text box stay usable |
| **Discard** | `{ s: 'idle' }` | the capture is dropped; the dialog closes; focus returns to the bug icon |
| **Close** | `{ s: 'idle' }` | the same, and **shown only once a Copy or a Save has happened** (§0.1 item 1) |
| **Escape** | `{ s: 'idle' }` | drops the only copy and closes (frozen requirement) |

So there is never a second destructive button, "Cancel" means only the overlay's
button, and Save behaves identically for a recording and a screenshot.

States, all enumerated:

| State | What shows | Focus |
|---|---|---|
| normal | artifact, rows, text box, Discard / Save / Copy report | **Copy report** |
| empty (`artifact === null`) | "Nothing was captured." as the meta line, every row except `Capture`, text box, GitHub link, Discard | **Discard** (`RecordingPreview.tsx:30-34`) |
| copied | "Copied" + Check; Copy again | Copy |
| saved | "Saved to Downloads"; the left button is now **Close** | Save |
| clipboard refused | `t-meta bad` sentence + the text selected in a read-only box (`ReportDialog.tsx:55-60`) | the text box |
| save failed | `role="status"` line in the footer, dialog stays open (`save()` returned `null`) | Save |

- **The one request**: `getVersion(ports)` is called by **`TopBar`** when the
  dialog opens; `build` is passed down; `ui/bugreport/**` imports no
  `core/api/**` module.
- **The frozen snapshot lives in `ReportDialog` state**: the rows and the copied
  text are one snapshot taken at the first Copy; a `Seal version` row that
  settles later appears only on "Copy again". The **"what went wrong" box is
  re-read on every Copy**.
- **On every close — Discard, Close, Escape — focus returns to the bug icon.**
- **Save** writes `seal-screenshot-<date>-<time>.png` / `seal-recording-….webm`
  through the injected `saveBytes`, and leaves the dialog open — for both
  artifacts.

## 9. One band, one dialog, one last action

`core/bugreport/action.ts` holds `{ last: 'record' | 'screenshot' | null }`.

- **One band** — `RecorderNote` becomes a band taking both machines' states plus
  `last` and `address` (today it takes `{ recorder, address }`).
  `note(action, state, address)` in `core/capture/note.ts` (parameter type
  `RecorderState | ShotState`) returns at most one `{ text, tone }`. The old
  `note` export in `core/recording/recorder.ts:55-67` is **removed**;
  `RecordingPreview.test.tsx` moves to `note.test.ts`.
- **`address` is the origin** (`window.location.origin`, `context.tsx:36`) —
  scheme, host and port only: no path, no query, no fragment. It is what the
  sentence needs ("This page is at http://192.168.1.20:8080.") and, being an
  origin, can carry neither an enrolment token (`ui/platform/enrolLink.ts:10-12`)
  nor a host path. Unchanged from today.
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
   `upload`, the `**/api/**` module ban.
2. `**/src/ui/bugreport/**` — the `ui/recording/**` set unchanged, **including
   the full `**/api/**` module ban**; the dialog reaches `BuildInfo` only through
   `core/bugreport/report.ts`'s re-export (§3). Fixture: `**/api/version`
   rejected from `ui/bugreport/**`; accepted from `core/bugreport/report.ts`.
3. **One override for the three platform capture files** (finding 54) —
   `**/src/ui/platform/{screenshotDevice,displayCapture,pageFacts}.ts` — with
   `recordingDevice.ts`'s set **plus** what that override lacks
   (finding 55: it passes no imports array): the **`**/api/**` module ban**,
   `sendBeacon`, `console`, and the stores.
4. **`core/bugreport/**` stays under the plain core override** (as
   `core/setup/report.ts:1`): it needs `import type { BuildInfo }`.
5. **A core restricted-property entry** so `location.href` / `location.host` /
   `location.search` / `location.hash` cannot be read in `core/**` — the Page row
   can only come from `pathname` (Security).
6. One `lint-fixtures` file per addition.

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
| `core/recording/recorder.ts` | `start(facts)`, `ready.facts`, **`save()` leaves `ready`**, `note` removed | existing tests updated |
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
| `styles/app.css` | `.bug-report`, `.bug-artifact`, `.bug-report .dialog-actions`, overlay card, panel reuse | — (stated unverified) |
| `oxlint.config.ts` | three overrides + fixtures | `selftest.mjs` |
| `e2e/43-recording.spec.ts` | heading → "Bug report"; focus → Copy report; URL diff `['GET /api/version']`; **Save keeps the dialog open** | — |
| `e2e/44-bug-report.spec.ts` | new | — |

### Core

1. `windowText`, `artifactText`, `utc`: every row exactly; `artifactText` has no
   empty branch (emptiness is `bugReport`'s).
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
   `start` while busy no-op; zero-size frame skips the overlay and carries
   `0 × 0`; **`cancel` while `grab()` in flight → released**; **cancel-then-start
   while a grab is in flight → the stale frame is released and the state is the
   new start's, not `idle`**; **cancel-then-new-capture while a crop encodes →
   the stale Blob is dropped**; **discard while a crop encodes → dropped**;
   `insecure`/`unsupported` never ask the device.
6. **No network, no storage** in the machine (both machines).
7. `note(action, state, address)`: every sentence, both actions; one band;
   last-wins; an `address` carrying a fragment is never rendered.
8. `fileName`: `seal-screenshot-<stamp>.png` and `seal-recording-<stamp>.webm`,
   from `facts.at`; no `type` value can put `/` or `..` in the name.

### UI (jsdom)

9. `BugMenu`: icon named "Report a bug"; hover opens; **a tap opens**; touch
   `pointerenter` alone does not; focus opens; Escape closes and returns focus;
   **choosing an item returns focus to the icon**; outside `pointerdown` closes;
   the panel flips up.
10. `TopBar`: the icon is immediately before Sign out, both layouts, protection
    off; while recording the icon is absent and Stop shows.
11. `RegionSelect`: stubs the image's `getBoundingClientRect` and asserts the
    translated rect; a press **outside** the image is ignored; a click without a
    drag cancels; Escape cancels; Cancel is focused on mount and is not inside
    the drag target; the layer's accessible name is "Drag a rectangle. Escape
    cancels."; Escape/Cancel return focus to the icon.
12. `ReportDialog`: shows the artifact, rows, text box; **Copy copies exactly the
    rows shown and is enabled before the version read settles**; a row settling
    after a copy appears only on "Copy again"; **the text box is re-read on every
    Copy**; **Save leaves the dialog open and Copy still works — for a
    screenshot and for a recording**; **Save is absent when `artifact === null`**;
    **Close appears only after a Copy or Save**; the copied and refused-clipboard
    states show; a throwing writer shows the footer status; the empty capture
    says "Nothing was captured." with focus on Discard and no Save/Copy; Discard/
    Escape/Close return focus to the icon; the URL is revoked; one
    `(GET, /api/version)`.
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
    **Screenshot a region**, drag, see the dialog + rows, **Save**, receive
    `seal-screenshot-*.png`, read its dimensions with **`pngjs`**; the "what went
    wrong" text reaches the copied report.
18. **The request set**: a screenshot flow's URL set adds at most
    `GET /api/version`; stores unchanged.
19. **Video path** (from `43-recording.spec.ts`): icon → **Record a video** → pick
    → Stop → the **Bug report** dialog; Save keeps it open.
20. **Fit** at 390, 1100, 1440 px: the bar with the bug icon, the band, the dialog
    footer, and a wide screenshot contained, not scrolled sideways.

## 12. What this does not do

Out of scope in the requirements: no send, no upload, no token, no server route;
no annotation; no keyboard rectangle; no choice of another window; no
console/transcript/session id; no settings. Follow-ups: a "Steps to reproduce"
prompt; a `needsRecorder` flag on `displaySupport()`.

## 13. Risks

| Risk | Where it shows | Covers it |
|---|---|---|
| A stale grab/crop installs after cancel | the wrong frame, or a reopened dialog | §5 `gen` token (return without writing) + test 5 |
| The mapping is wrong for a scaled or 2× frame | a crop shifted or a quarter-sized | §5 intrinsic `<img>` + definite-height layer + `Box` + test 4 |
| The sharing indicator outlives the grab | still sharing after the dialog | §5 `finally` + deadline, test 15 |
| A lint override loses the rules it replaces | a capture could be fetched | §10 + fixtures |
| Rows drift from the copied text | the copy differs | one snapshot at Copy, test 12 |
| The panel or footer clips | an item unreachable | flip-up §6, scoped wrap §8, e2e 20 |

**Verification honesty.** The screenshot gate does not block (`approved.json` is
`{}`, `UNAPPROVED_REPORT_ONLY = true`, `e2e/visual/approval.ts:39`) but the run
**rewrites `e2e/visual/differences.md`** and `gate.yml:341-347` fails if it is
stale — regenerating and committing it is part of this change. Commands proving
Done-when 11: `make check`, `npm --prefix frontend run test:browser`,
`npm --prefix frontend run test:visual`, `make coverage`. Done-when 12 (a human
captures, copies, saves, opens both) goes in the PR checklist, along with the
session-id-in-the-Page-row note (Security).

**Pre-existing narrowing, stated plainly** (finding 47): sharing
`displaySupport()` means a browser with `getDisplayMedia` and **no
`MediaRecorder`** reports "unsupported" for screenshots too. A follow-up may give
`displaySupport()` a `needsRecorder` flag.
