# Report a bug with a capture — Requirements

**Status**: approved 2027-01-01 — operator accepted all five flagged defaults
(replied "defaults") and took decision (b): **prepare the report, the person
files it.** One default's *premise* was factually wrong and is corrected in
*Amendment 1* below; the operator chose the intent, which is kept.
**Amended** 2027-01-01 by operator decision: see *Amendment 3* — the version row
is worth one same-origin read, and Done-when 7 is narrowed to match.
**Amended** 2027-01-01 by operator decision: see *Amendment 4* — the Page row is
the pathname only, and *Amendment 5* — the band sentence names the action.
**Amended** 2027-01-01 by operator decision: see *Amendment 2* — drawing the
rectangle is mouse-only, and this is for reporting a bug in **this** window.
**Frozen.**
**Branch**: `web/recording-button`
**Scope**: the web app's top bar. The CLI, the TUI and the chat channels are out of scope.

> **What this document is.** The operator's review surface: complete
> user-facing behaviour, nothing else. ~2 minutes to review.
> Everything about *how* it works belongs in the design.

This document amends the frozen
`2026-12-07-session-recording-requirements.md`: its **Done-when 1** (a button
labelled "Record a video" sits left of Sign out) is replaced by the bug control
described here. The recording *behaviour* (60-second cap, no audio, preview,
Save to Downloads, nothing uploaded) is unchanged.

## Decisions taken at approval

1. **(b) The report is prepared, not sent.** Nothing leaves the browser. The
   dialog shows what the report says; **Copy report** puts the text on the
   clipboard and **Save** downloads the artifact. The person files it themselves.
   Consequence accepted: no token, no outbound request, no server route, and no
   claim that GitHub received anything.
2. **The address is the path alone** — no host, no `#fragment` (a fragment can
   carry an enrolment token).
3. **A video is short in practice.** Video reports are a few seconds, not a
   minute. The 60-second cap stands as the outer limit.
4. **The dropdown behaves like the session-mark menu** already in the app.
5. **The bug icon replaces the Record button.** The visible word "Record" leaves
   the top bar; recording is one entry in the bug menu.

---

### Amendment 1 — a screenshot goes through the browser's picker first (factual correction, 2027-01-01)

Default 4 as put to the operator said a screenshot would capture the app's own
page with no picker. **That is not possible** in a browser: a page has no API to
photograph itself, the app adds no image library, and `getDisplayMedia` (the
recording's own picker) is the only capture primitive the platform offers.

The operator's intent — a crosshair, drag a rectangle, keep that rectangle — is
kept exactly. What changes is that the picker comes first:

> **Choose what to capture → one frame is frozen → crosshair over it → drag
> the rectangle → the cropped image.**

### Amendment 2 — mouse only, and this window (operator decision, 2027-01-01)

- **Drawing the rectangle is mouse-only.** Keyboard selection of a region is not
  built. Every other control stays keyboard-reachable; only the drag does not.
- **This is for reporting a bug in Seal's own window.** The app offers no option
  to capture another window, and no wording inviting it.
  *Constraint correction:* the browser's own picker is the platform's UI and
  cannot be restricted to one window — whatever the person picks there is what
  is captured. The app neither presents nor adds a choice of its own.

Nothing else changes. No behaviour is added.

### Amendment 3 — the version row costs one same-origin read (operator decision, 2027-01-01)

The `Seal version` row cannot be filled from the page: the build's commit and
system live only in the gateway (`GET /api/version`, which the setup report
already reads, `core/api/version.ts`). So the report is not built with zero
requests — it is built with **one**, and Done-when 7 is narrowed to say so.

- **The only request is `GET /api/version`**, same origin, the existing call.
  It carries no part of the capture, the metadata or the report.
- **Nothing that carries a capture, a metadata row or the report text is ever
  requested.** Save, Copy report and the GitHub link make no request at all.
- Done-when 7 reads: **no request carrying any part of the capture, the metadata
  or the report is made** — tested by diffing the request-URL set against the
  same page idle *plus* `/api/version`, and by confirming stored keys are
  unchanged.

---

### Amendment 4 — the Page row is the pathname only (operator decision, 2027-01-01)

"The path minus the fragment" still carried the query, and one page puts a host
path there: `/files?path=/Users/<name>/…` (`core/routes.ts:60-69`). That row is
copied into a public GitHub issue.

- **`Page` is `location.pathname` alone** — no host, no query, no fragment.
- No other page carries anything in the query worth reporting.
- Done-when 6 and the metadata table read "path, with no host, no query and no
  `#fragment`".

### Amendment 5 — the band sentence names the action (operator decision, 2027-01-01)

"When capture cannot work: the same band sentence appears as for recording" was
written for a recording button; the sentence says "**Recording** needs https://
or localhost", which is the wrong word for a screenshot.

- The sentence names the action: `Screenshot needs https:// or localhost. This
  page is at <address>.` and `This browser can't take a screenshot.` /
  `Nothing was captured.`
- The recording's own sentences are unchanged.
- One pure `note(action, state, address)` in the core produces both.

---

## Behaviour

### The control

- A **bug icon** button sits in the top bar **immediately left of Sign out**
  (and in the same place among the status items when Sign out is not shown), on
  every page, in both the wide and the narrow top bar.
- It is a normal button: reachable by keyboard, with a fixed accessible name
  ("Report a bug").
- Pointing at it opens a **dropdown with two items**: **Record a video** and
  **Screenshot a region**. Mouse hover opens it; on a touch screen a tap opens
  it; keyboard focus opens it; Escape closes it and returns focus to the icon;
  a click elsewhere or choosing an item closes it. It is not a hover-only
  affordance — every item is reachable by keyboard and touch.
- While a recording is running the menu is not usable (the indicator is in the
  bar instead — see *While recording*).

### Record a video (unchanged behaviour, new way in)

- Choosing it opens the browser's picker for **one screen, window or tab**, as
  it does today. Cancel or refusal still says one quiet sentence, "Nothing was
  recorded." on the band under the header.
- While recording the indicator keeps its place in the top bar: the steady dot,
  the word "Recording.", the elapsed seconds and **Stop**.
- Stop, the browser's own stop-sharing control, or 60 seconds ends it.
- **When it ends the report dialog opens** (previously a preview dialog with
  Save and Discard). The dialog carries the recording, its length and size, the
  metadata, and the report — see *The report dialog*.

### Screenshot a region

- Choosing it asks the browser for a window (the same picker as recording; Seal's
  own window is the one this is meant for).
- **One frame** is taken and the browser's sharing indicator ends at once —
  nothing keeps capturing.
- That frame fills the window, dimmed, with a **crosshair cursor**; the person
  **drags a rectangle** over the part they want. A live outline shows the
  selection and its size.
- Releasing the mouse keeps that rectangle. **Escape**, or a click outside the
  rectangle, cancels: the frame is dropped, no dialog opens.
- The result is a still image (PNG) of exactly the selected pixels.
- The report dialog opens with it.
- On an address or in a browser where capture cannot work, the same band
  sentence appears as for recording, and nothing is captured.

### The report dialog

One dialog, opened when either capture finishes. It contains, top to bottom:

- A heading: **"Bug report"**.
- **The artifact**: for a screenshot, the image; for a video, the recording
  playing back. Beneath it, one meta line — for an image "1240 × 480 pixels ·
  84 KB"; for a video "6 seconds · 1.4 MB". A capture that produced nothing says
  **"Nothing was captured."** and has no image, no Save and no Copy.
- **The metadata**, shown as exactly the rows that the copied text contains, so
  what is copied is never a surprise.
- **A "What went wrong" text box**, optional, free text, written by the person.
  Its text is included in the copied report.
- **What is left out**, one line, in the wording the app already uses on its
  setup report: no host, no cookies, no transcript, no console log.

Actions: **Discard** (left; drops the capture and closes), **Save** (downloads
the artifact as a file), **Copy report** (copies the report text), **Close**.
Focus lands on **Copy report** — the action that keeps the work, while Discard
and Escape throw the only copy away.

### The metadata added automatically

Exactly these rows, and nothing else:

| Row | Example |
|---|---|
| Seal version | `0.9.2 (a1b2c3d), linux-x86_64` |
| Page | `/sessions/20261207-140233-123` |
| Captured | `2026-12-07 14:02:33 UTC` |
| Browser | the browser's own user-agent string |
| Window | `1440 × 900 at 2× (screen 1728 × 1117)` |
| Capture | `1240 × 480 pixels` (image) or `6 seconds` (video) |

- **Page** is the **pathname only**: no host, no query, no `#fragment`
  (Amendment 4 — a fragment can hold an enrolment token, and `/files?path=…` can
  hold a host path).
- **Seal version** comes from the running build (the same values the setup
  report shows). When it is not available the row is left out rather than
  guessed.
- A screenshot's pixel size is included; a video's length and size are.

### The report text

**Copy report** copies a plain-text report: the metadata rows above, then the
"what went wrong" text if it was filled in, then a line saying an artifact
(image or video) is attached or saved alongside. It is exactly what the dialog
shows. It is not sent anywhere.

### File on GitHub

The dialog offers a link that opens GitHub's bug-report form for this project in
a new tab — the existing `.github/ISSUE_TEMPLATE/bug_report.yml` form. It
prefills nothing: the person pastes the copied report in.

### When capture cannot work

Same as the recording's existing gate: on `http://` (not localhost), or a
browser without the capture API, the item explains itself in the existing band
under the header and captures nothing. The bug button itself is on every page
regardless.

### What is never done

- **Nothing is sent.** Opening the bug menu, capturing, the report dialog, Save,
  Copy report and the GitHub link make **no** request to anything: not the
  gateway, not provider, and not GitHub. The one read the report triggers is the
  same-origin `GET /api/version` for the version row (Amendment 3); it carries no
  part of the capture. The recording requirements' "nothing is uploaded" holds
  for both artifacts.
- **Nothing is stored.** A discarded capture is gone; a saved one exists only as
  a downloaded file. No stored key, no transcript entry, no session file.
- **No fragment and no host** in any metadata row.
- **No console log, no transcript content, no session id** in the report.
- **The picker's own details are never kept**: the browser's error text and the
  picked window's title are not shown, stored or reported.

## Constraints

1. **The top bar still fits at 390 px** — nothing past the right edge, with the
   bug icon in place of the Record button, and with the band shown.
2. **Nothing about the app pauses while recording or while the frame is frozen.**
3. **Keyboard and touch reach everything except the rectangle**: open the menu,
   both items, Stop, Discard, Save, Copy report, Close. Drawing the rectangle is
   mouse-only (Amendment 2).
4. **The capture never silently does nothing.** Every press ends in the picker
   opening, an explanation, a capture, or a cancelled-by-the-person selection.
5. **No prompt or modal over what is being recorded** besides the person's own
   dialog, after the capture has ended.
6. **The recording change is only its entry point**: the 60-second cap, the
   no-audio rule, the preview, the file name and Save to Downloads are unchanged.

## Out of scope

Each is a real gap; none is *this* problem.

- **Sending the report to GitHub by API** — requires a token, a server route and
  outbound requests; explicitly declined (decision 1).
- **Attaching the video or image to a GitHub issue automatically.** The person
  attaches the saved file in the issue form.
- **Console logs, transcript text, session id, or a network/activity log** in the
  report.
- **Screenshots without the picker** — not possible in a browser (Amendment 1).
- **Choosing a region with the keyboard** — mouse-only (Amendment 2).
- **An option to capture another window or tab** — this is for Seal's window;
  the browser's picker is not ours to narrow (Amendment 2).
- **Annotating the screenshot** (arrows, boxes, blur) or editing the video.
- **A screenshot of just an element or just the page**, with no picker.
- **Reading the picked window's title or URL** — a browser exposes neither
  reliably.
- **Any settings** (metadata toggles, default capture kind, folder).
- **A prompt for "Steps to reproduce" / "Expected result" in the dialog** — the
  GitHub form asks for them itself; a follow-up issue.
- **Changing the design's top bar.** `src/styles/seal.css` is not edited.

## Done when

1. A bug-icon button with a fixed accessible name is in the top bar on every
   page, left of Sign out, in both layouts.
2. Pointing at it (or keyboard focus, or a tap) opens a menu with **Record a
   video** and **Screenshot a region**; Escape closes it and returns focus.
3. **Record a video** opens the picker and records exactly as before; when it
   ends the report dialog opens instead of the old preview.
4. **Screenshot a region** opens the picker, freezes one frame, shows a crosshair
   cursor, and keeps exactly the rectangle the person drags; Escape or a click
   outside cancels and opens nothing.
5. The report dialog shows the artifact, its size, the metadata rows and the
   "what went wrong" box; **Copy report** copies exactly the rows shown;
   **Save** downloads the artifact; **Discard** and Escape drop it.
6. The metadata contains the page **path and query, with no host and no
   query and no `#fragment`** (Amendment 4); the build version; the time; the browser; the window; and the
   capture's own dimensions or length.
7. **No request carrying any part of the capture, the metadata or the report
   is made** (amended: see Amendment 3 — the one exception is the same-origin
   `GET /api/version` for the version row): a test diffs the request-URL set
   against the same page idle plus that one read, and confirms stored keys are
   unchanged.
8. A capture with no bytes says "Nothing was captured." and offers no Save and
   no Copy report.
9. `http://` (not localhost) explains itself in the band and captures nothing.
10. The narrow-layout test (390 px) still passes with the bug icon present, and a
    fit check at 1100 and 1440 px passes with the band shown.
11. `make check` passes; the browser component tests and the screenshot check are
    green.
12. A human has taken a screenshot of a part of a window and recorded a few
    seconds, copied each report, saved each file, and opened both.

## Notes for the design phase

**Facts, not requirements.**

- **The recording half already exists** on this branch: `core/recording/recorder.ts`,
  `ui/platform/recordingDevice.ts`, `ui/recording/{context,RecorderButton,RecordingPreview}.tsx`.
  `RecordingPreview` is the component this dialog replaces.
- **A still frame is a `MediaStream` of one image**: take the track, draw one
  frame to a canvas at `videoWidth × videoHeight`, stop every track — the
  sharing indicator must not outlive the capture, which is the whole point of
  the recording's `stopTracks` discipline (`recordingDevice.ts:25`).
- **The rectangle is in the frame's own pixel space**, not CSS pixels: the frame
  may be drawn scaled into the window, so the drag must be mapped back through
  the display size before cropping, or a 2× display yields the wrong pixels.
- **No new runtime dependency**: `package.json` is pinned and the repo adds
  none, so no image library — the crop is `canvas.drawImage` + `toBlob('image/png')`.
- **The picker is `getDisplayMedia`**, the same call and the same `'insecure'` /
  `'unsupported'` gate as recording (`recordingDevice.ts:33-36`). Its note band
  (`RecorderNote`) already exists.
- **Lint**: `core/recording/**`, `ui/recording/**` and `recordingDevice.ts` are
  under "nothing captured may leave the browser" overrides
  (`oxlint.config.ts`); the new capture module must live under the same rules,
  or the guarantee is lost.
- **The hover-dropdown precedent is `ui/shell/SessionMarkMenu.tsx`** — pointer-
  type-gated hover, focus to open, Escape to close restoring focus, an outside
  `pointerdown` to dismiss, and no `role="menu"` (a group of buttons with Tab).
- **The report-row presentation is `ui/setup/ReportDialog.tsx`** (`kv mono`
  grid); the pure builder is `core/setup/report.ts` (`Report = { rows, text, leftOut }`).
  Reuse `versionText` rather than writing a second version formatter.
- **`/api/version`** (`core/api/version.ts`) is the source of version/commit/
  system; it is behind sign-in, so a failure must degrade to "row left out".
- **The drag is mouse-only** (Amendment 2): a `pointerdown`/`pointermove`/
  `pointerup` over the frozen frame, no keyboard path, and Escape must still
  cancel. `jsx-a11y/no-static-element-interactions` only gates click handlers, so
  a pointer-drag container is allowed by the config; a lint-fixture is still
  wanted if a new rule is added for it.
