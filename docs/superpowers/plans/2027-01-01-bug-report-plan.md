# Implementation plan — report a bug with a capture

<!-- requirements: docs/superpowers/requirements/2027-01-01-bug-report-requirements.md (frozen, Amendments 1-5) -->
<!-- design: docs/superpowers/specs/2027-01-01-bug-report-design.md (rev 5, design gate rounds 1-4) -->
<!-- branch: web/recording-button -->
<!-- drafted: 2027-01-01 (rev 3 — plan gate rounds 1-2 triaged) -->

## Gate status

**Design review gate**: rounds 1–4. Round 4: **2 APPROVE (Security, Designer),
3 NEEDS_REVISION (PM, CTO, Architect)** with 8 blockers, all one-line rule or
wording fixes, folded into rev 5 (design §1). The operator accepted rev 5's two
flagged decisions: the conditional Close, and Save leaving the dialog open.

**Plan review gate**: round 1 **all FAIL** (Feasibility 2, Completeness 5,
Scope 2) → rev 2. Round 2 **all FAIL** (Feasibility 3, Completeness 5, Scope 1)
→ rev 3. Round 3: **Scope PASS**, Feasibility FAIL (2), Completeness FAIL (3)
→ rev 4 (the gate's third and last round; the operator is asked to accept rev 4).

### Plan-gate triage (rev 3 → rev 4)

| # | Finding | Reviewer | Rev 4 change |
|---|---|---|---|
| 1 | **`address` is `window.location.origin`** (`context.tsx:36`) — already origin-only, no fragment/path, and what the sentence needs; design §9 wrongly said "pathname alone", a cross-file change no WU owned | Completeness | **Design §9 corrected** (address stays the origin, unchanged); no WU change |
| 2 | `InjectedRecorderProvider`'s screenshot prop had no default, so both existing callers broke | Completeness | WU-5 DoD 7: the screenshot prop is **optional with a stub default**, as `facts` is |
| 3 | `RecordingPreview.tsx:2,70` still imports and calls `note` after WU-5 removes it from `recorder.ts` | Completeness | WU-5 DoD 6: the file drops the `note` import and the `RecorderNote` body calls the new `note` |
| 4 | `RecordingPreview.test.tsx` breaks under **WU-4's** own changes (`:22` `rec.start()` no-arg, `:50` asserts `idle` after Save) — so WU-4's verification went red | Feasibility | **`RecordingPreview.test.tsx` moves into WU-4's scope** for its `start(facts)` and `save()`-leaves-`ready` updates; WU-5 deletes the deleted-component cases in the same file |
| 5 | WU-7's `['GET /api/version']` claim is only true if the read happens **on dialog open**, not at `TopBar` mount (the e2e baseline snapshots `beforeUrls` after the bar is visible, `43-recording.spec.ts:86`) | Feasibility | WU-5 DoD 2 pins it: `getVersion` runs **when the dialog opens** (not at mount); WU-7's assertion is written against that |

### Plan-gate triage (rev 2 → rev 3)

| # | Finding | Reviewer | Rev 3 change |
|---|---|---|---|
| 1 | `ui/platform/screenshotDevice.ts` has **no owning WU** (it was lost when rev 2 split the browser work) — yet WU-6 lints it and the Done-when 11 proof assumes it | Scope, Completeness, Feasibility | **WU-3 now owns it**: `core/capture/{screenshot,testing}.ts` + `ui/platform/screenshotDevice.ts` + `screenshotDevice.browser.test.tsx` (design §11 tests 14–16) |
| 2 | WU-4 changed `RecorderNote`'s props, whose only caller is `TopBar.tsx:125` (WU-5's scope); `screenshot`/`last` do not exist until WU-5 | Feasibility | **WU-4 no longer touches `RecorderNote`/`TopBar`**; `note` stays in `recorder.ts` and the band moves in WU-5 |
| 3 | WU-4's `RecorderButton.tsx` would call `usePorts()`, breaking `RecorderButton.test.tsx:15` (no `PortsProvider`) and the `InjectedRecorderProvider` invariant ("works with no `Ports`", `context.tsx:40-44`) | Feasibility, Completeness | **`RecorderEnv` gains `facts(): CaptureFacts`** (RecorderProvider: `pageFacts(ports.clock.now())`; injected: a stub) — `RecorderButton` calls `facts()` at the click, so the injected provider stays Ports-free |
| 4 | `InjectedRecorderProvider` gains a caller it does not cover (`RecorderButton.test.tsx:15` beside `TopBar.test.tsx:25`) | Completeness | The new `facts` prop is **optional with a stub default** — both existing callers compile unchanged |
| 5 | `RecordingPreview.test.tsx` tests the **deleted** `RecordingPreview` (`:15,31`, heading "Recorded video") as well as `RecorderNote`, and the citation said `:100-124` | Completeness (factual) | WU-5 DoD 6 states the fate: the preview's cases are **deleted with the component** and each is replaced by a named `ReportDialog` case; the note cases move to `RecorderNote.test.tsx`; citation `:98-126` |
| 6 | No DoD for a **video whose recording produced no bytes** (`ready { bytes: null }`) reaching the report dialog | Completeness | WU-5 DoD 4 + a `ReportDialog` test: a null artifact for either kind takes the empty row |
| 7 | WU-2's verification named only `test:browser`, but `pageFacts.test.ts` is jsdom | Completeness | WU-2 verification: `npm --prefix frontend test` **and** `npm --prefix frontend run test:browser` |
| 8 | WU-5's `TopBar.test.tsx` wrap must be re-stated now that `facts()` lives in the provider | Feasibility | WU-5 DoD 8: `TopBar.test.tsx` wraps in `PortsProvider` (it needs `usePorts` for `getVersion` only) — `RecorderButton.test.tsx` no longer needs it |
| 9 | The plan's own boundary rule must hold for WU-4: every `start(facts)` call site owned there | Feasibility | WU-4 scope names `RecorderButton.tsx`, `RecorderButton.test.tsx`, `TopBar.test.tsx:90`, `recorder.test.ts`, `context.tsx` |

### Plan-gate triage (rev 1 → rev 2)

| # | Finding | Reviewer | Rev 2 change |
|---|---|---|---|
| 1 | Removing `note` in WU-2 orphaned `RecordingPreview.tsx:2,70` | Feasibility | `note` stays in `recorder.ts` until WU-5, which owns every consumer |
| 2 | `start(facts)` broke `RecorderButton.tsx:48`, owned by no WU | Feasibility, Completeness | WU-4 names `RecorderButton.tsx` and `TopBar.test.tsx:90` |
| 3 | `TopBar.test.tsx:21-27` supplies no `PortsProvider` | Completeness | WU-5 DoD 8 |
| 4 | `RecordingPreview.test.tsx`'s `RecorderNote` cases had no home | Completeness | WU-5 DoD 6 names `RecorderNote.test.tsx` |
| 5 | **Crosshair cursor, live outline, size readout** missing | Scope, Completeness | WU-5 DoD 5/7 + three `RegionSelect` assertions |
| 6 | **Overlay layer's `position: fixed; inset: 0; display: flex`** missing | Scope | WU-5 DoD 5 names the rule; a test asserts it |
| 7 | Rollback row claimed "one line" | Completeness | Rewritten (§Risks) |
| 8 | `Size` declared nowhere | Feasibility | WU-1 DoD 7 declares `Size`/`Point`/`Rect`/`Box` |
| 9 | `note` has 7 call sites in `recorder.test.ts` | (own check) | WU-5 scope lists `recorder.test.ts` |

## What this builds

The top bar's `Record` button becomes a **bug icon** with a hover dropdown —
**Record a video** (the recorder already on this branch) and **Screenshot a
region** (picker → one frozen frame → crosshair drag → crop). Either capture
opens one **Bug report** dialog showing the artifact, six auto-captured metadata
rows and a "what went wrong" box, offering **Copy report**, **Save** and a link
to GitHub's bug form. Nothing leaves the browser except the one same-origin
`GET /api/version` for the version row.

**No Haskell change. No new dependency.** One recorder behaviour change:
`save()` no longer closes the preview (design §4 item 4).

## Order

`WU-1 → WU-2 → WU-3 → WU-4 → WU-5 → WU-6 → WU-7` — **each WU leaves the tree
compiling and its own tests green.** Two boundary rules, both learned from
rounds 1–2:

- **A WU that changes a signature owns every call site of it in the same WU.**
- **A WU never reaches into another WU's file:** the recorder's facts change
  (WU-4) stays inside the recorder, its button, its provider and its tests; the
  band/`note` change is WU-5's, with the views it belongs to.

Why this order:

- **WU-1 pure core**: plain TypeScript, no DOM; `fileName`'s one other call site
  (`recorder.ts:201`) moves with it.
- **WU-2 the browser layer** — the shared `displayCapture` gate the recorder
  uses at once, and `pageFacts`, which WU-4's `facts()` needs.
- **WU-3 the screenshot machine *and its device*** — the policy in
  `core/capture/` and the one implementation in `ui/platform/screenshotDevice.ts`,
  with the browser tests that only it can prove.
- **WU-4 the recorder's facts change** and its call sites, including the
  `facts()` helper on `RecorderEnv`. `note` and the band are **not** touched.
- **WU-5 the views** — `BugMenu`, `RegionSelect`, `ReportDialog`, `TopBar`, the
  provider's screenshot machine, `note.ts` and the band. The first point a person
  sees anything.
- **WU-6 lint, WU-7 e2e/visual** — fixtures must match the final paths;
  `differences.md` regenerates from the final UI.

---

## WU-1 — pure core: facts, report, action, region, fileName

**Depends on**: none
**File scope**: new `frontend/src/core/bugreport/{facts.ts,report.ts,action.ts}`,
new `frontend/src/core/capture/region.ts`, `frontend/src/core/recording/format.ts`,
`frontend/src/core/recording/recorder.ts` (the `fileName` call site at `:201` only),
`frontend/src/core/recording/format.test.ts`,
new `facts.test.ts`, `report.test.ts`, `action.test.ts`, `region.test.ts`.

**DoD**

1. `facts.ts` exports `CaptureFacts` (`page`, `at`, `browser`, `window`),
   `Artifact` (image | video), `windowText(w)`, `artifactText(a)` — design §3
   shapes. `artifactText` has **no empty branch**.
2. `windowText` → `1440 × 900 at 2× (screen 1728 × 1117)`; `artifactText` →
   `1240 × 480 pixels` (image) / `6 seconds` (video).
3. `report.ts` exports `bugReport(facts, artifact | null, build | null,
   whatWentWrong) -> BugReport`, reusing `Report`, `utc`, `versionText` from
   `core/setup/report.ts`, and **re-exports `type BuildInfo`**.
4. Row order `Seal version` (omitted when null), `Page`, `Captured`, `Browser`,
   `Window`, `Capture`. With `artifact === null` → no `Capture` row, no
   `attached`. **No row count is asserted** (4 or 5).
5. `text` = rows, then `whatWentWrong` when non-blank, then `attached`;
   `dialogNote` is **not** in `text`; `leftOut` = `Left out: the host, cookies,
   the transcript, the console log.`
6. `action.ts` exports a store `{ last: 'record' | 'screenshot' | null }`.
7. `region.ts` exports **`Size`**, **`Point`**, **`Rect`**, **`Box`**, `dragRect`
   and `toFramePixels` — pure, no DOM, no `ui/` import.
8. `fileName(at, kind, type)` generalised to `seal-screenshot-<stamp>.png` /
   `seal-recording-<stamp>.webm`, per-kind whitelist; `recorder.ts:201` updated
   in the same edit.
9. **Tests**: exact row text; `Page` has no host/query/fragment **even when
   handed a full URL** (the core slices to `pathname` itself); null `build` drops
   `Seal version`; null `artifact` omits `Capture`/`attached`; blank
   `whatWentWrong` adds nothing; `text` = rows + text + `attached`; `dragRect`
   all directions, clamped, degenerate null, a **bounded-loop** property test
   (≤ 500, no library) under 1000 ms; `toFramePixels` 2×, identity, **offset box
   maps to the pixel under it**, zero size returns the rect; `fileName` png/webm
   and **no `type` can put `/`, `\` or `..` in the name**.
   **Verification**: `npm --prefix frontend test` (core group).

---

## WU-2 — the browser layer: shared gate and page facts

**Depends on**: WU-1 (`CaptureFacts`)
**File scope**: new `frontend/src/ui/platform/displayCapture.ts`,
new `frontend/src/ui/platform/pageFacts.ts`,
`frontend/src/ui/platform/recordingDevice.ts` (use the gate; update its
"the only place" comment), new `displayCapture.browser.test.tsx`,
`pageFacts.test.ts`.

**DoD**

1. `displayCapture.ts` exports `displaySupport()` and `refusalOf(e)`;
   `recordingDevice.ts` calls them instead of keeping its own copy, and its
   comment names both files that hold a capture.
2. `pageFacts.ts` exports `pageFacts(now: number): CaptureFacts` reading
   `location.pathname` (**never** `href`/`search`/`hash`), `navigator.userAgent`,
   `window.innerWidth`/`innerHeight`, `devicePixelRatio`, `screen.width`/`height`.
   `now` is passed in, never `Date.now()`.
3. **Tests**: `displayCapture.browser.test.tsx` (insecure, unsupported, the
   `NotAllowedError`/`AbortError` → `dismissed` mapping); `pageFacts.test.ts`
   (jsdom: a stubbed origin/hash gives a page with no host/query/fragment);
   `recordingDevice.browser.test.tsx` passes unchanged.
4. **Verification**: `npm --prefix frontend test` **and** `npm --prefix frontend
   run test:browser`.

---

## WU-3 — the screenshot machine and its browser device

**Depends on**: WU-1, WU-2 (`displayCapture`)
**File scope**: new `frontend/src/core/capture/{screenshot.ts,testing.ts}`,
new `frontend/src/ui/platform/screenshotDevice.ts`,
new `frontend/src/core/capture/screenshot.test.ts`,
new `frontend/src/ui/platform/screenshotDevice.browser.test.tsx`.

**DoD**

1. `core/capture/screenshot.ts` exports `ScreenshotDevice`, `GrabbedFrame`
   (`image`, `width`, `height`, `crop`, `release`), `ShotState`, and
   `createScreenshot(device, deps): Screenshot` (`start`, `select`, `cancel`,
   `save`, `discard`). It imports only `core/capture/region`, `core/store`,
   `core/ports` types and `fileName`.
2. A `gen` counter is incremented on every `start`, `cancel` and `select`; each
   await captures it and, after resolving, requires `gen === mine`. **On a
   mismatch the branch releases the frame (or drops the Blob) and returns
   without writing the store** — never `set({s:'idle'})`, which would clobber a
   newer start's `pick`.
3. `cancel()` is idempotent and legal in every state including `pick`.
   `discard()` sets a fresh `{ s: 'idle' }` (never a spread). `save()` returns
   the name and **leaves `ready`**; a throwing writer returns `null` and leaves
   `ready`.
4. A 0×0 frame never enters `frozen`: `frame.release()` then `ready` with
   `image: new Blob([])`, `width: 0`, `height: 0`.
5. `start` early-returns while busy; `support()` other than `ok` reaches
   `unavailable` without asking the device; a refusal becomes `failed`.
6. `ui/platform/screenshotDevice.ts` exports `browserScreenshot: ScreenshotDevice`
   — the **only** place a still capture is made: `support()` is
   `displaySupport()`, `grab()` calls `getDisplayMedia({video:true,audio:false})`
   and maps a rejection through `refusalOf(e)`, reads one `<video>` frame against
   **`FRAME_DEADLINE_MS = 2000`**, draws into a `videoWidth × videoHeight`
   canvas, **`stopTracks(stream)` in a `finally` on every exit**; `crop(rect)`
   draws the sub-rectangle and resolves a PNG Blob; `release()` is idempotent.
   It never reads `MediaStreamTrack.label` and never keeps the browser's error
   text. `setPointerCapture` is not used here.
7. `core/capture/testing.ts` is a `fakeScreenshotDevice` (start/refuse/yield a
   size/count `crop` and `release`).
8. **Tests**:
   - `screenshot.test.ts`: happy path; `cancel` from `pick` and `frozen`;
     `select` when not `frozen` no-op; `discard` from `frozen` calls `release`;
     `save` leaves `ready`; a throwing writer returns `null` and leaves `ready`;
     `start` while busy no-op; **cancel while `grab()` in flight → frame
     released**; **cancel-then-start while a grab is in flight → the stale frame
     released and the state is the NEW start's, not `idle`**; **cancel-then-new
     capture while a crop encodes → the stale Blob dropped**; **discard while a
     crop encodes → dropped**; zero-size frame skips the overlay;
     `insecure`/`unsupported` never call `grab()`; **no network, no storage**
     (`requests`, `uploads`, `sockets` empty; stores unchanged).
   - `screenshotDevice.browser.test.tsx` (design §11 tests 14–16, the browser
     project — jsdom has neither API): a non-empty PNG of the frame's
     `width × height` and a crop returning that rectangle's pixels; **no track
     survives** on each of the happy path, a never-painting stream (deadline), a
     track ending mid-grab, a `video` error, a `toBlob` failure.
   - **Verification**: `npm --prefix frontend test` **and** `npm --prefix
     frontend run test:browser`.

---

## WU-4 — the recorder's facts change and its call sites

**Depends on**: WU-1, WU-2 (`pageFacts`)
**File scope**: `frontend/src/core/recording/recorder.ts`,
`frontend/src/core/recording/recorder.test.ts`,
`frontend/src/ui/recording/context.tsx` (`facts()` only),
`frontend/src/ui/recording/RecorderButton.tsx`,
`frontend/src/ui/recording/RecorderButton.test.tsx`,
**`frontend/src/ui/recording/RecordingPreview.test.tsx`** (only the `start(facts)`
calls at `:22,103,112` and the post-Save `idle` assertion at `:50`),
`frontend/src/ui/shell/TopBar.test.tsx` (`:90` only).

**DoD**

1. `start(facts: CaptureFacts)` snapshots the page at capture time; an
   early-returning `start` drops the facts. `ready` carries `facts`.
2. **`save()` no longer sets `idle`**: returns the name and leaves `ready`;
   `discard()` still sets a fresh `{ s: 'idle' }`. `fileName` is called with
   `(startedAt, 'video', type)`.
3. **`RecorderEnv` gains `facts(): CaptureFacts`** (`context.tsx`):
   `RecorderProvider` supplies `() => pageFacts(ports.clock.now())`;
   `InjectedRecorderProvider` takes an **optional** `facts` prop defaulting to a
   stub — so its documented "works with no `Ports` at all" invariant holds and
   both existing callers (`TopBar.test.tsx:25`, `RecorderButton.test.tsx:15`)
   compile unchanged.
4. `RecorderButton.tsx:48` calls `recorder.start(facts())` at the click;
   `TopBar.test.tsx:90`'s direct `recorder.start()` passes a test
   `CaptureFacts`. `RecorderButton.test.tsx` asserts `start` received the
   provider's facts.
5. **`note` and `RecorderNote` are not touched** (they are WU-5's): the band
   keeps compiling with its current signature and `recorder.ts`'s `note` export
   stays.
6. **`RecordingPreview.test.tsx` is updated in this same WU** (finding 4): the
   `start(facts)` calls at `:22,103,112` pass a test `CaptureFacts`, and the
   `expect(rec.get().s).toBe('idle')` after Save at `:50` becomes `ready` (the
   preview's `onClose` only calls `discard()` — the dialog keeps the take now).
   Those are the only edits to that file here; WU-5 deletes the
   deleted-component cases.
7. **Tests**: the existing 15 recorder cases pass with `start(facts)`;
   `save()` asserts `ready`; `discard()` reaches `idle`; the no-network case
   passes; the injected provider needs no `PortsProvider`.
8. **Verification**: `npm --prefix frontend test` (core + ui groups) — green
   with no test red anywhere in the tree.

---

## WU-5 — the views: menu, overlay, dialog, band, TopBar, provider

**Depends on**: WU-1..WU-4
**File scope**: new `frontend/src/ui/bug/BugMenu.tsx`,
new `frontend/src/ui/bugreport/{ReportDialog.tsx,RegionSelect.tsx}`,
new `frontend/src/core/capture/note.ts`,
new `frontend/src/ui/recording/RecorderNote.test.tsx`,
`frontend/src/ui/recording/RecordingPreview.tsx` (keep only `RecorderNote`, with
its new props and **no `note` import/call** — `:2,:70`),
`frontend/src/ui/recording/RecordingPreview.test.tsx` (delete the
deleted-component cases; the note cases move to `RecorderNote.test.tsx`),
`frontend/src/ui/recording/context.tsx` (screenshot machine + `screenshotFor`),
`frontend/src/core/recording/recorder.ts` (remove `note`), 
`frontend/src/core/recording/recorder.test.ts` (move the 7 `note` cases),
new `frontend/src/core/capture/note.test.ts`,
`frontend/src/ui/kit/icons.tsx` (`Bug` glyph),
`frontend/src/ui/shell/TopBar.tsx`, `frontend/src/styles/app.css`,
new `BugMenu.test.tsx`, `ReportDialog.test.tsx`, `RegionSelect.test.tsx`,
`TopBar.test.tsx` (updated).

**DoD**

1. `BugMenu`: an `icon-btn` button (12 px `Bug` glyph) with
   `aria-haspopup`/`aria-expanded`/`aria-label="Report a bug"`; mouse hover,
   tap and focus open a `role="group"` panel reusing the `srow-mark-panel` /
   `srow-mark-item` rules; Escape closes and returns focus (with the
   `afterEscape` suppression); an outside `pointerdown` closes; choosing an item
   closes and returns focus to the icon; the panel flips up when below is
   smaller than above, measured against `document.documentElement`.
2. `TopBar`'s trailing group renders `RecorderButton` while recording and
   `BugMenu` otherwise, **both layouts** (the single `trailing` const); the items
   call `recorder.start(facts())` / `screenshot.start(facts())` and set the last
   action; `TopBar` owns the one `getVersion(ports)` read and passes `build`
   down, and renders `RecorderNote` with the new props. **The read runs when the
   dialog opens, not at `TopBar` mount** — so the e2e baseline (which snapshots
   `beforeUrls` after the bar is visible, `43-recording.spec.ts:86`) does not
   already contain it, and WU-7's `['GET /api/version']` assertion holds.
3. `note` moves to `core/capture/note.ts` as `note(action, state, address)`
   (`state: RecorderState | ShotState`, type-only imports); it returns at most
   one `{ text, tone }`; `RecorderNote` takes `{ recorder, screenshot, last,
   address }`. **`address` stays `window.location.origin`** (`context.tsx:36`) —
   scheme, host, port only: no path, no query, no fragment; it is what the
   sentence needs and can carry neither an enrolment token (`enrolLink.ts:10-12`)
   nor a host path. Unchanged.
4. `RegionSelect`: `role="dialog"` `aria-modal="true"` `aria-labelledby` → the
   instruction line; the instruction + `btn btn-sm` Cancel in a `card card-pad`
   **outside the drag target**; focus to Cancel on mount; Escape on `window`
   (removed on unmount); a press outside the image is ignored; `left`/`top`
   subtracted before clamping; Escape or a no-movement press cancels and returns
   focus to the icon; the frame `<img>` is intrinsically sized.
5. `ReportDialog`: heading `Bug report`, artifact, meta line (or "Nothing was
   captured."), the `kv mono` rows fed from **one** `bugReport()` result, the
   `textarea` "What went wrong", `dialogNote`, `leftOut`, the static GitHub
   link, and the design §8 action table exactly — Copy keeps the dialog, **Save
   keeps it**, Discard/Escape drop and close, **Close only after a Copy or a
   Save**, Save absent when the artifact is null; focus Copy (or Discard when
   empty); focus returns to the bug icon on every close; rows + copied text are
   one snapshot at first Copy; the text box is re-read on every Copy.
   **A video whose recording produced no bytes (`ready { bytes: null }`) takes
   the same empty row** as a 0×0 screenshot (no artifact, no Save, no Copy,
   focus Discard).
6. `app.css` (the complete list — nothing else is new): `.bug-report { width:
   min(560px, 100% - 32px) }`; `.bug-artifact { max-width: 100%; max-height:
   60vh; border-radius: 8px; background: var(--sunken) }`; **`.bug-report
   .dialog-actions { flex-wrap: wrap }`** (never a bare `.dialog-actions`); the
   panel wrapper's `position: relative`; **`.bug-overlay { position: fixed;
   inset: 0; z-index: 9; display: flex; align-items: center;
   justify-content: center; background: var(--scrim); cursor: crosshair }`**
   (the definite height is what makes the `<img>` border box the painted frame);
   **`.bug-select { position: absolute; border: 1px solid var(--acc); background:
   var(--acc-soft) }`**; the size readout `.bug-size`. `.rec-preview` /
   `.rec-play` removed.
7. `context.tsx`: `screenshotFor(ports)` (one per app, the recorder's WeakMap
   shape); `InjectedRecorderProvider` gains the screenshot machine as an
   **optional prop with a stub default** (as `facts` is, WU-4), so both existing
   callers (`TopBar.test.tsx:25`, `RecorderButton.test.tsx:15`) compile unchanged.
8. **`RecordingPreview.test.tsx`'s fate** (finding 5): the cases for the deleted
   `RecordingPreview` component (`:15,31` — heading "Recorded video", focus
   Save, Save calls the writer and closes, Discard/Escape, URL revoked) are
   **deleted with the component** and each is replaced by a named
   `ReportDialog` case in the same list below; the `RecorderNote` cases
   (`:98-126`) move to **`RecorderNote.test.tsx`**; the 7 `note` cases in
   `recorder.test.ts` (`:55-180`) move to `note.test.ts`.
9. **Tests** (jsdom), design §11 items 9–13 plus:
   - `BugMenu`: name, hover, **tap**, touch-enter does not open, focus, Escape +
     focus return, choose + focus return, outside close, flip-up;
   - `TopBar`: icon immediately before Sign out in both layouts and with
     protection off; the recorder's Stop group replaces it while recording;
   - `RegionSelect`: translated rect reaches `select`; press outside ignored;
     click-without-drag cancels; Escape cancels; Cancel focused and outside the
     drag target; the accessible name is the instruction; focus returns; **the
     layer has `cursor: crosshair` and the fixed/inset/flex rule**; **a drag
     shows the outline and the size readout in frame pixels**;
   - `ReportDialog`: rows == copied text; Copy enabled before the version read
     settles; a late row appears only on Copy again; the text box is re-read;
     Save leaves the dialog open (screenshot **and** recording); **Save absent
     for an empty screenshot and an empty recording**; Close only after a Copy
     or a Save; copied + refused-clipboard states; a throwing writer shows the
     footer status; empty says "Nothing was captured." with focus on Discard;
     focus returns to the icon on Discard/Escape/Close; the URL is revoked;
     **exactly one `(GET, /api/version)`**;
   - `TopBar.test.tsx` **wraps in `PortsProvider`** (for `getVersion`'s
     `usePorts` — `RecorderButton.test.tsx` no longer needs it, finding 8);
   - provider: `saveBytes` handed; facts carry no host/query/fragment; one band
     keyed on the last action; two presses in a row show only the second
     sentence.
10. **Verification**: `npm --prefix frontend test` (core + ui groups).

---

## WU-6 — lint: three overrides, a core rule, and the fixtures

**Depends on**: WU-2, WU-3, WU-5
**File scope**: `frontend/oxlint.config.ts`, `frontend/vitest.config.ts` (only if
a coverage exclusion is needed), new `frontend/lint-fixtures/src/core/capture/*`,
`frontend/lint-fixtures/src/ui/bugreport/*`,
`frontend/lint-fixtures/src/ui/platform/{screenshotDevice,pageFacts,displayCapture}.ts`.

**DoD**

1. `**/src/core/capture/**`: `coreGlobals` + `coreProperties` + `console`,
   `upload`, the `**/api/**` module ban.
2. `**/src/ui/bugreport/**`: the `ui/recording/**` set **including the full
   `**/api/**` module ban** (`BuildInfo` arrives via `core/bugreport/report.ts`).
3. **One override for the three platform capture files**
   (`screenshotDevice.ts`, `displayCapture.ts`, `pageFacts.ts`): the
   `recordingDevice.ts` set **plus** the `**/api/**` ban, `sendBeacon`,
   `console`, `localStorage`/`sessionStorage`.
4. `core/bugreport/**` stays under the plain core override.
5. A core restricted-property entry so `location.href`/`host`/`search`/`hash`
   cannot be read in `core/**`.
6. New overrides are inserted **after `recordingDevice.ts` and before the test
   overrides** (`oxlint.config.ts:148-149`).
7. A `lint-fixtures` file per addition with `// expect: <rule>`, so
   `selftest.mjs` proves each fires; plus a positive-control fixture.
8. **Verification**: `npm --prefix frontend run lint` 0 errors, `selftest.mjs`
   passes.

---

## WU-7 — e2e, the visual report, and the coverage gate

**Depends on**: WU-5, WU-6
**File scope**: `frontend/e2e/43-recording.spec.ts`, new
`frontend/e2e/44-bug-report.spec.ts`, `frontend/e2e/visual/differences.md`
(regenerated), the PR body.

**DoD**

1. `43-recording.spec.ts`: heading → **Bug report**, focus → **Copy report**,
   **Save keeps the dialog open**, its URL-diff assertion becomes
   `['GET /api/version']`.
2. `44-bug-report.spec.ts` (design §11 items 17–20): the screenshot path (stub
   `getDisplayMedia` to a canvas, menu → **Screenshot a region**, drag, dialog +
   rows, **Save**, `seal-screenshot-*.png`, dimensions read with **`pngjs`**
   (`e2e/visual/compare.ts:10`) equal to the dragged rectangle's frame pixels,
   the "what went wrong" text reaching the copied report); the request set adds
   at most `GET /api/version` with stores unchanged; the video path; the fit at
   390/1100/1440 px including the footer and a wide screenshot contained.
3. `e2e/visual/differences.md` regenerated and committed (`gate.yml:341-347`
   fails if stale).
4. `make coverage` passes; `make check` passes; `npm --prefix frontend run
   test:browser` passes.
5. **PR body**: the operator's defaults (conditional Close; Save leaves the
   dialog open), Done-when 12 (a human captures, copies, saves, opens both),
   and the note that the Page row on `/sessions/<id>` carries the session id.

---

## Done-when → proof

| Requirements Done-when | Proof |
|---|---|
| 1 bug icon, left of Sign out, both layouts | WU-5 `TopBar` test + WU-7 fit |
| 2 hover/tap/focus menu, Escape | WU-5 `BugMenu` test |
| 3 Record a video unchanged; report dialog after | WU-4 tests, WU-7 video path, `43-recording.spec.ts` |
| 4 screenshot: picker, frozen frame, **crosshair, outline, rectangle**, cancel | WU-1 `region`, WU-3 `screenshot` + device browser tests, WU-5 `RegionSelect` (crosshair/outline/readout), WU-7 screenshot path |
| 5 dialog contents, Copy/Save/Discard/Escape | WU-1 `report`, WU-5 `ReportDialog`, WU-7 |
| 6 metadata rows, path only | WU-1 `facts`/`report`, WU-2 `pageFacts` |
| 7 no request carrying the capture | WU-3 machine test, WU-5 dialog test, WU-7 request set |
| 8 empty capture says so, no Save/Copy | WU-5 `ReportDialog` empty row (screenshot **and** video) |
| 9 `http://` explains itself | WU-5 `note`, WU-2 `displayCapture`, WU-5 band |
| 10 390 px fit, 1100/1440 | WU-7 fit |
| 11 `make check`, browser tests, screenshot check | WU-3, WU-6, WU-7 items 3–4 |
| 12 a human captures/copies/saves/opens | PR checklist (WU-7 item 5) |

## Risks

| Risk | Mitigation |
|---|---|
| A stale grab/crop installs after cancel | WU-3's `gen` token returns **without writing the store**; four dedicated cases |
| The sharing indicator outlives the grab | WU-3 `finally` + `FRAME_DEADLINE_MS`; five browser exits |
| A lint override loses the rules it replaces | WU-6 built from the shared parts, each proven by a fixture |
| `differences.md` goes stale (CI fails) | WU-7 item 3 regenerates and commits it |
| The dialog's rows drift from the copied text | one `bugReport()` result feeds both; snapshot at first Copy |
| The footer clips at 390 px | scoped `.bug-report .dialog-actions` wrap + WU-7 fit |
| A signature change lands without its call sites | the two boundary rules (§Order); WU-4 owns every `start(facts)`/`facts()` caller |
| Rollback | frontend-only; `fileName`'s signature, `start(facts)`, `RecorderEnv`'s `facts`, `RecorderNote`'s and `InjectedRecorderProvider`'s props all change, so rollback is `git revert` of the squash — no stored key, no server state, nothing on disk to migrate |
