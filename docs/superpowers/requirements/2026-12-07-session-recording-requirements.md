# Record a video of what the app is doing — Requirements

**Status**: approved 2026-12-07 (operator accepted all five flagged defaults —
"Complex + my defaults"). **Frozen.**
**Amended** 2026-12-07 by operator decision during design review: see
*Amendment 1*. Done-when 2 and 7 are narrowed; nothing is added.
**Branch**: `web/recording-button`
**Scope**: the web app's top bar (the new app). The CLI, the TUI and the chat
channels are out of scope.

> **What this document is.** The operator's review surface: the complete
> user-facing behaviour, and nothing else. ~2 minutes to review.

> **Frozen**: 2026-12-07. Changes from here are scope-change requests requiring
> human sign-off, not review fixes.

### Decisions taken at approval (all five defaults, accepted by the operator)

1. **Where the file goes — Downloads only.** The recording is saved to the
   person's Downloads folder. It is not attached to a message, not uploaded and
   not put in the transcript.
   Consequence accepted: to show the recording to the agent you attach the file
   yourself, and the agent receives it as a file note, not as pictures of it.
2. **Length cap — 60 seconds**, and the recording stops by itself at the cap.
   Consequence accepted: a recording longer than a minute is two recordings.
3. **No audio.** The recording has no sound.
   Consequence accepted: a spoken comment is not captured; type it instead.
4. **Nothing extracts still frames.** The agent cannot see motion in this
   change.
   Consequence accepted: the recording is evidence for a person to watch, not
   something the agent reads.
5. **A preview before saving.** After recording stops, a dialog shows the
   recording playing back, with Save and Discard.
   Consequence accepted: one extra click between stopping and having the file.

---

### Amendment 1 — cancel and refusal are one case (operator decision, 2026-12-07)

The browser does not say whether the person dismissed the screen-capture picker
or was refused permission: both arrive as the same error, and the repo already
collapses them for that reason (`frontend/src/core/auth/passkey.ts`). The two
promises below therefore cannot both hold as first written.

**The operator chose: one quiet sentence for both.** A press that ends without a
recording says **"Nothing was recorded."** and nothing else — no error banner,
no dialog, no state to clear. This keeps the promise that the person is always
told (Done-when 7) and narrows the promise of silence (Done-when 2) to mean "no
error, no interruption, nothing to clear".

Done-when 2 and 7 are read as amended below. No behaviour is added.

## The problem this fixes

Some behaviour is easier to show than to describe — a panel that jitters while a
reply streams, a row that jumps as it arrives, a scroll that will not settle.
Describing that in a message costs several paragraphs and often fails. A short
recording of the window shows it in one look.

## Behaviour

### The button

- A small button sits in the top bar, **immediately left of Sign out** where
  Sign out is shown, and in the same place relative to the top bar's other
  status items when Sign out is not shown (protection off, or narrow window).
- It is a normal button: reachable by keyboard, announces itself as
  **"Record a video"**, and its accessible name does not change while it
  records (the state is said separately — see *While recording*).
- It is on every page, in both the wide and the narrow top bar.

### Starting a recording

- Clicking it asks the browser for **one screen, window or tab**. The choice of
  what to share is the browser's own picker; the app does not guess.
- **Cancelling the browser's picker leaves everything as it was** (amended):
  one quiet sentence, "Nothing was recorded." No error banner, no dialog, no
  state to clear; the button is ready again immediately.
- What gets recorded is exactly what the person picked in that picker.

### While recording

- A visible indicator says a recording is running, **with the elapsed time
  counting up in seconds**, and offers **Stop**.
- The indicator is reachable by keyboard; Stop is a button, not a hover-only
  affordance.
- Recording stops on: the person pressing Stop, the person ending the sharing
  from the browser's own bar, or **60 seconds**.

### Stopping, previewing, saving

- When a recording stops, a **preview dialog** opens: the recording plays back
  in place, the length and size are stated, and the dialog offers **Save** and
  **Discard**.
- **Save** hands the file to the browser to save as
  `seal-recording-<date>-<time>.webm` in Downloads. The dialog closes.
- **Discard** closes the dialog and drops the recording; nothing is written.
- **Escape discards**, like Cancel in the app's other dialogs.
- The preview never closes on its own and never auto-saves.

### When recording cannot work

- On an address where the browser does not offer screen capture (a plain
  `http://` LAN address), the button says so instead of failing: pressing it
  explains that **recording needs `https://` or `localhost`**, in the same way
  the sign-in screen explains a passkey that cannot be used at this address.
  Nothing is recorded and nothing looks broken.
- If the browser refuses after the picker (permission denied at the system
  level), the person is told **recording was refused**, in fixed words, and the
  button is ready again.
- **Amended (see Amendment 1)**: a dismissal and a refusal are one case on the
  browser's side, so both say one quiet sentence, **"Nothing was recorded."**
  There is no separate refusal wording.

### What is never done

- **Nothing is uploaded.** The recording never leaves the browser: not to the
  gateway, not to a provider, not into a session's files.
- **Nothing is logged.** No part of the recording — frames, audio, the shared
  window's title, its address — is written to the transcript, to the console, or
  to any stored key.
- **Nothing is kept.** A discarded recording is gone; a saved one exists only as
  the file the browser wrote. Reloading the page does not resurrect either.

## Constraints

These are invariants a person would notice being violated.

1. **The top bar still fits at 390 px wide.** The narrow top bar must not run
   past the right edge with the button added, and the health status must stay
   whole — the existing narrow-layout test already asserts this and must keep
   passing.
2. **Nothing about the app pauses while recording.** The point is to capture the
   app misbehaving; a recorder that changes what it records is useless.
3. **No prompt or modal appears over what is being recorded** except the
   person's own preview, which appears after the recording has stopped.
4. **The button never silently does nothing.** Every press ends in one of: the
   picker opening, an explanation of why it cannot, a recording starting, or a
   recording stopping.
5. **A recording that ends because the window was closed or the tab lost the
   share** is treated as a normal stop: preview opens, with whatever was
   captured.
6. **Keyboard and touch reach everything**: start, stop, save, discard.

## Out of scope

Stated explicitly so they are not re-litigated during design. Each is a real
gap; none is *this* problem.

- **Attaching the recording to a message from the preview.** Its own change; it
  needs the message tray to reach across pages, and decision 4 stands either
  way.
- **Extracting still frames, or any way for the agent to see the motion.**
- **Audio, from the tab or from a microphone.**
- **Editing, trimming, or choosing a quality or resolution.**
- **A settings page for the recorder** — length cap, format, folder.
- **Recording the CLI, the TUI, or a chat channel.**
- **Server-side storage, a recordings list, or attaching to a bug report.**
- **Changing the design's top bar.** `src/styles/seal.css` is not edited; the
  button uses the existing `btn btn-sm` treatment the top bar already uses.
- **Browsers without `MediaRecorder` or `getDisplayMedia`.** The button explains
  itself there rather than gaining a fallback.

## Done when

1. A button labelled "Record a video" is in the top bar on every page, left of
   Sign out, in both the wide and the narrow layout.
2. Pressing it opens the browser's screen/window/tab picker. A cancelled picker
   shows one quiet sentence, leaves no error state and no stuck state, and the
   button is ready at once (amended: see Amendment 1).
3. While recording, a visible indicator shows the elapsed seconds and a Stop
   button; the recording also stops at 60 seconds and when the browser's own
   stop-sharing control is used.
4. When a recording stops, a preview dialog plays it back, states its length and
   size, and offers Save and Discard.
5. Save writes `seal-recording-<date>-<time>.webm`; Discard and Escape write
   nothing.
6. On a plain `http://` address, pressing the button explains that recording
   needs `https://` or `localhost` and starts nothing.
7. A press that ends without a recording is reported in one fixed sentence, and
   the button is ready again (amended: see Amendment 1).
8. **No request carrying recording bytes is made**: a test asserts the recorder
   never reaches the network, and nothing about the recording is written to a
   stored key.
9. **The app does not pause or re-render materially while recording**: an e2e
   test records a live session streaming a reply and asserts the reply keeps
   arriving during the recording.
10. The existing narrow-layout test (390 px, nothing past the right edge) still
    passes with the button present.
11. `make check` passes, and the frontend's browser component tests and
    screenshot check are green.
12. A human has recorded a real session's window in a browser, seen the preview
    play, saved the file, opened it, and confirmed it shows what was on screen.

## Notes for the design phase

Facts the design should not have to rediscover. **Not requirements.**

- **`getDisplayMedia` needs a secure context**, exactly as passkeys do:
  `ui/platform/passkeyDevice.ts` already reports `'insecure'` from
  `window.isSecureContext !== true`, and `ui/setup/PasskeyStep.tsx` already
  words that case. The same gate, the same sentence, is the precedent.
- **The core reaches the browser only through `Ports`** (`core/ports.ts`), and
  `frontend/oxlint.config.ts` enforces it: `navigator`, `window`, `document` and
  `setTimeout` are restricted globals in `src/core/**`. So the recorder interface
  goes in `core/`, its browser implementation in `ui/platform/`, and the
  existing injection precedent is `PasskeyDevice` (`core/auth/gate.ts` takes it
  as an argument; `app/main.tsx` passes `browserPasskeys`).
- **The state machine belongs in the core** — `idle → picking → recording →
  preview → idle`, plus `unavailable` and `refused` — as a `Store` like every
  other core object (`core/store.ts`, read with `useStore`).
- **The top bar is `ui/shell/TopBar.tsx`.** Narrow windows render it in two
  lines, and `e2e/06-layout.spec.ts` asserts nothing overflows at 390 px, so the
  indicator should replace the button in place rather than add a second item.
- **Saving bytes already exists**: `saveBytes(name, bytes)` in
  `ui/platform/browserPorts.ts` is how the files page writes a download.
- **Dialogs**: `ui/kit/useModal.ts` (`showModal` on a `<dialog>`), or the
  `scrim` + `dialog` markup the other dialogs use; `seal.css` gives
  `.seal dialog` its colours and a transparent backdrop. Escape-to-close is the
  house pattern.
- **The 60-second cap is a policy constant**, like `DEFAULT_LIMITS` in
  `core/attachments/tray.ts`, not a setting.
- **`MediaRecorder`'s default is `video/webm`** in Chromium and Firefox. Do not
  add a transcode step; the browser's own container is the file.
- **Testing**: the core group runs in Node with `createFakePorts`
  (`core/connection/fakePorts.ts`); the ui group in jsdom. e2e can stub
  `getDisplayMedia` with `canvas.captureStream()` in the page, so `MediaRecorder`
  is the real thing while the picker is not.
