# Record a video of the app — Design

**Status**: Rev 3 — round 2 findings folded in. Round 3 closed by the reviewers
as copy-and-measure work; see the round 2 log.
**Date**: 2026-12-07
**Requirements baseline**: `docs/superpowers/requirements/2026-12-07-session-recording-requirements.md`
(frozen 2026-12-07 — read it first; this document does not restate it)
**Branch**: `web/recording-button`, cut from `main`.

## Revision log

### Round 1 — triage

Five reviewers (PM, Architect, Designer, Security, CTO). Every blocker below was
verified against the source before acceptance. **No finding was accepted as a
NEW REQUIREMENT**; one operator decision was taken (finding 1).

| # | Finding | From | Bucket | Resolution |
|---|---|---|---|---|
| 1 | `getDisplayMedia` reports a dismissed picker and a denied permission with the **same** `NotAllowedError`; there is no "a pick happened" signal. "Cancel silent" (Done-when 2) and "refusal explained" (Done-when 7) cannot both hold. The repo already collapses them: `core/auth/passkey.ts:46-53` | PM, Arch, Sec | **IN SCOPE → operator decision** | **Operator chose: one quiet sentence for both.** "Nothing was recorded." Design §4, §5. Done-when 2 is read as "no error banner, nothing to clear"; Done-when 7's promise (the person is always told) is kept |
| 2 | Other rejections (`NotReadableError`, `AbortError`, `InvalidStateError`, `TypeError`) have no kind, no wording, no transition — the button stays `disabled`/`aria-busy` forever | PM | IN SCOPE | §5 — one `failed` state with a fixed sentence; every rejection ends in a state |
| 3 | The explanation sentence has no home at 390 px: `.topbar-line > .push` shrinks and clips (`app.css:6-11`), and `e2e/06-layout.spec.ts:313-330` only asserts right edges, so clipped words pass | PM, Arch, Des | IN SCOPE | §4 — the sentence is a **full-width row inside the header** (`flex: 1 0 100%`, the `.topbar-line` treatment), never in the trailing group |
| 4 | `pick`'s visible label "Waiting for your choice…" is 24 nowrap chars on an unshrinkable `.btn` at 390 px | Des | IN SCOPE | §4 — the visible label never changes; `pick` is the same button, `disabled` + `aria-busy` only |
| 5 | Recording ending with no bytes went to `idle` silently; requirement 5 says such an end is a normal stop | PM, Arch | IN SCOPE | §3 — always reaches `ready` (possibly empty); an empty capture says so with the same quiet sentence |
| 6 | Preview dialog has no heading, no `aria-labelledby`, and no stated scrim positioning (base `.scrim` is `position:absolute`, `seal.css:308`) | Des | IN SCOPE | §6 — heading `Recorded video`, `aria-labelledby`, `.t-meta` facts line, scrim `fixed` like `StopArchiveDialog.tsx:15` |
| 7 | `autoFocus` on **Discard** puts the irreversible choice under Enter; the house focuses the non-destructive action (`StopArchiveDialog.tsx:40` focuses Cancel, which is non-destructive there) | PM, Des | IN SCOPE | §6 — focus **Save**; Escape still discards (frozen) |
| 8 | A `role="status"` ticking 60 times is unbroken speech | Des | IN SCOPE | §4 — the elapsed `<time data-clock>` is outside any live region and `aria-hidden`; start and stop are announced once |
| 9 | A pulsing dot adds a third animation with no `prefers-reduced-motion` clause; its colour is unspecified | Des | IN SCOPE | §4 — **no pulse**. A steady dot in `--bad`, the token `.recbar` already uses for its recording surface (`seal.css:343`) |
| 10 | The 60 s cap reasoned backwards: `setTimer` is `setTimeout` (`ui/platform/browserPorts.ts:92`), the API a hidden tab clamps — and capturing while Seal is covered is the normal case | Arch | IN SCOPE | §3 — the cap is enforced by **comparing the clock on each 1 Hz tick**; the one-shot timer is only a wake-up |
| 11 | `ports.upload` is unrestricted by lint (`oxlint.config.ts:41-43`), `src/ui/platform/**` is the most permissive override (`:105`), and `requestImport` blocks only `importNames: ['request']` | Sec, Arch | IN SCOPE | §7 — the recorder gets a **typed clock**, not `Ports`; plus new lint overrides for `core/recording/**`, `ui/recording/**` and `ui/platform/recordingDevice.ts`, with `lint-fixtures` entries |
| 12 | Core test 9 checks `requests` only; `FakePorts.upload` pushes to a separate `uploads` array (`fakePorts.ts:52,102-105`) | Sec, Arch | IN SCOPE | §9 — assert `requests`, `uploads` **and** `sockets` are empty |
| 13 | `fakePorts` exposes no pending-timer count and no store accessors (`timers` is private, `:44`) | Arch, CTO | IN SCOPE | §9 — add `pendingTimers()`, `tabEntries()`, `sharedEntries()` |
| 14 | No `MediaRecorder` `error` path and no bound on `stop()`: a hang leaves the tracks live past the cap, the exact "still sharing after the indicator stopped" failure | Sec | IN SCOPE | §2 — an `error` handler and a `stop()` deadline, both stopping tracks |
| 15 | `onEnded` registered after `start()` resolves misses an immediate end | Arch | IN SCOPE | §2 — registered inside `start()` before it resolves; the device latches a pending end |
| 16 | Pressing Record removes the focused element from the DOM, dropping focus to `body` | Arch | IN SCOPE | §4 — focus moves to Stop when recording starts |
| 17 | `explain()` is dead surface; `start()` already reaches `unavailable` | PM, Arch | IN SCOPE | §3 — removed |
| 18 | `refused.why: string` and `message` carry browser text (which can name the picked window) to the screen | Arch, Sec | IN SCOPE | §2, §3 — codes only; sentences live in the core, as `uploadOutcome` does (`core/attachments/tray.ts:73-79`) |
| 19 | `sizeText` is a third size formatter; `formatSize` exists (`core/files/format.ts`) | Arch, PM | IN SCOPE | §8 — reuse `formatSize` |
| 20 | `elapsedText` is claimed in two places (new `format.ts` vs `core/sessions/model.ts:41`) | Arch, CTO | IN SCOPE | §8 — reuse `model.ts`'s; pinned by a test |
| 21 | `save()` returns a name and the view calls `saveBytes`, so a throwing writer leaves the state `idle` with the bytes gone | Arch | IN SCOPE | §3 — the writer is injected (`save: (name, bytes) => void`), the `FilesPage.tsx:29` precedent |
| 22 | `TopBar.test.tsx`'s five tests render `TopBar` directly; "the tests already know how to provide it" is false | CTO | IN SCOPE | §9 — one line in the shared `show()` helper; stated as work |
| 23 | "`TopBar` already re-renders per second via `HealthButton`" is false (`Connection.tsx:15-16` changes on transitions only) | Arch | IN SCOPE | §4 — the tick is subscribed **inside `RecorderButton`** |
| 24 | "No scene draws the top bar's trailing group" is false — `scene.ts:79` screenshots the whole viewport; the check is green only because `approved.json` is `{}` and `UNAPPROVED_REPORT_ONLY` is `true` (`approval.ts:37`) | PM, Arch | IN SCOPE | §10 — corrected; the new markup is stated as **unverified by the screenshot gate**, and Done-when 12 is the check that covers it |
| 25 | Design §3 says `App()` creates the recorder, §7 says `main.tsx` | Arch | IN SCOPE | §3 — `App()`, one place |
| 26 | The wide snippet wraps the recorder inside the `signOut` conditional, so with protection off it drifts from the other status items | Arch, Des | IN SCOPE | §4 — the trailing group always renders; Sign out is one member |
| 27 | `ui/platform/recordingDevice.ts` has no test and §8 never says which of it is e2e-only | CTO | IN SCOPE | §9 — `recordingDevice.browser.test.tsx` in the browser project (`vitest.config.ts:35` includes `src/**/*.browser.test.tsx`) |
| 28 | e2e 21 is dead weight: `06-layout.spec.ts:311` sweeps `.topbar *` | PM, Arch, CTO | IN SCOPE | §9 — dropped |
| 29 | `.data` as the extension fallback deviates from Done-when 5, and produces a file that will not open | PM, Arch | IN SCOPE | §8 — extension from an allowlist keyed on the reported MIME type; anything unknown is `.webm` and the dialog says it may not play |
| 30 | §4's "starting a new recording discards the preview" describes an unreachable state behind a modal scrim | PM, Des | IN SCOPE | §4 — removed; the preview is modal and must be answered first |
| 31 | Object URLs need revocation on every exit, and `MediaStreamTrack.label` (the window title in Chromium) must never reach state or the DOM | Sec | IN SCOPE | §6, §9 — both asserted |
| 32 | New `.rec-btn`/`.rec-preview` classes have no stated delta over `btn btn-sm` and the house dialog | Des | IN SCOPE | §5, §6 — `.rec-btn` is dropped; the button is `btn btn-sm`. `.rec-dot` and `.rec-note` are the only new classes, each with its delta stated |
| 33 | The requirements' parenthetical treats a narrow window as a case where Sign out is absent; it is present (`TopBar.tsx:100`). Done-when 1 says "left of Sign out … in both layouts" | PM, Arch, Des | **CONSTRAINT CORRECTION** | The parenthetical was my misreading; the normative clause is Done-when 1. §4 places the recorder immediately left of Sign out in **both** layouts, which needs no requirement change |
| 34 | No `Permissions-Policy`/`frame-ancestors` in `src/` | Sec | **PRE-EXISTING** | Not this change's. Noted §11; a follow-up issue, not a design change |

Nothing was declined as a NEW REQUIREMENT: no finding asked for behaviour the
frozen requirements exclude.

### Round 2 — triage (PM, Architect, Designer, Security; all four: "round 3 not
needed")

Every finding verified against the source before acceptance. Two were found
independently by two reviewers, which is why they are taken as blockers and not
suggestions.

| # | Finding | From | Bucket | Resolution |
|---|---|---|---|---|
| 35 | **The note row breaks the wide top bar.** `.seal .topbar` is `height:52px`, `display:flex`, with **no `flex-wrap`** (`seal.css:180`); `flex-wrap:wrap` arrives only under `.is-narrow` (`seal.css:352`). So `flex: 1 0 100%` on a child of the wide bar becomes an unshrinkable 100 %-basis item on a nowrap line: it clips itself and pushes Health, the access warning and Sign out past the edge, hidden by `.seal{overflow:hidden}` (`seal.css:30`). And `seal.css` may not be edited | Arch, Des | IN SCOPE | §4 — the note is **not a child of `header.topbar`**. `TopBar` returns a fragment: `<header className="topbar">…</header>` plus, when there is something to say, a sibling `<div className="rec-note" role="status">` band. A block sibling needs no flex rule and works identically at 390, 1100 and 1440 px |
| 36 | **`stop()`'s deadline truncates the recording to zero.** With no `timeslice`, `MediaRecorder` emits one `dataavailable` at the end; if `STOP_DEADLINE_MS` fires first there are no chunks yet, and stopping the tracks suppresses the rest | Arch | IN SCOPE | §2 — `start(TIMESLICE_MS)` with `TIMESLICE_MS = 1000`, so a deadline hit loses at most one second; and the deadline resolves with the chunks received |
| 37 | **A new oxlint override silently drops the rules it replaces.** Overrides *replace* a rule's options (`oxlint.config.ts:12-13`), so an override for `src/core/recording/**` without restating `coreGlobals`, `coreProperties`, `httpCall`, `socketCall`, `coreImports` and `requestImport` makes those **legal** in the recorder — `setTimeout`, `window`, `fetch`, `ports.http` | Sec | IN SCOPE | §7 — each new override is **built from the same shared parts, then extended**, following the config's own header; with `**/`-prefixed globs so `lint-fixtures` matches |
| 38 | Focus returns to the detached Stop button when the preview closes, so it lands on `body` — after every use | PM | IN SCOPE | §6 — on close, focus is moved explicitly to **Record** (or, with no Save, to **Discard**) |
| 39 | `failed { empty }` is unreachable (an empty capture goes to `ready { bytes: null }`) and its sentence is placed in two surfaces | PM, Arch | IN SCOPE | §3, §6 — the state is **deleted**; an empty capture is only `ready { bytes: null }`, worded in the dialog |
| 40 | The persistent full-width tinted row for a **cancel** is a banner, which Amendment 1 rules out ("no error banner") | PM | IN SCOPE | §4 — two treatments in the same band: `unavailable` is a standing condition, tinted like `.files-warning`; `failed` is **plain muted text, no background, no border** |
| 41 | e2e 17 asserts "no body", which a GET with bytes in the query, a bodyless `sendBeacon` or a WS frame all pass | Sec | IN SCOPE | §9 — the assertion is a **diff of the request-URL set** against the same page with no recording, plus stores unchanged |
| 42 | Nothing pins `save` to `saveBytes`; a wrong binding is caught only by name lint | Sec | IN SCOPE | §9 — one jsdom test asserting the provider hands `saveBytes` |
| 43 | `.rec-preview`'s `max-width: 100%` overrides the house gutter (`seal.css:309`, `max-width:calc(100% - 32px)`) | Des | IN SCOPE | §6 — `width: min(560px, 100% - 32px)`; the gutter stands |
| 44 | A 6 px steady dot reads as a bullet; the house glyph floor is 9 px (`icons.tsx:9-10`) | Des | IN SCOPE | §4 — the existing `IdleDot` glyph at 10 px in `--bad`, and **visible** text "Recording." (not only a marker) |
| 45 | While `stop()` is in flight the counter passes 60 s and Stop is a visible no-op | PM | IN SCOPE | §4 — the elapsed figure freezes at 60 s and Stop is disabled once stopping |
| 46 | `<address>` in the `insecure` sentence could be `location.href`, leaking an `#enroll=<token>` fragment into a `role="status"` region | Sec | IN SCOPE | §4 — the **gateway-reported** address, as `ui/setup/PasskeyStep.tsx:105` renders it |
| 47 | §9 names `main.tsx` while §3 says `App()` | Arch | IN SCOPE | §9 — `frontend/src/app/main.tsx`, in `App()`; one place |
| 48 | `fileName`'s `ms` is ambiguous (start or save) | Arch | IN SCOPE | §8 — the **start** of the recording |
| 49 | No fit assertion at 1100/1440 px; `06-layout.spec.ts:195` measures only the narrow bar | Des, Arch | IN SCOPE | §9 — e2e 16 gains a fit check at 1440 and 1100 px with the band shown |
| 50 | A blocked download is undetectable: `saveBytes` clicks an anchor with no error path (`browserPorts.ts:75-85`), so a suppressed save leaves `idle` | Arch | IN SCOPE | §3, §10 — stated plainly; Done-when 12 is its only cover |
| 51 | Object URL created in a `useState` initializer leaks under StrictMode's double-invoke (`app/main.tsx:105`) | Sec | IN SCOPE | §6 — created in an effect with cleanup |
| 52 | `SecurityError` (feature-policy or iframe block) reads as "Nothing was recorded." | Sec | IN SCOPE | Correct under Amendment 1; recorded in §2's mapping |

## 0. What this is, in one paragraph

A top-bar button that hands the browser's own screen-capture picker to the
person, records the chosen window with `MediaRecorder`, shows a live elapsed
counter with a Stop button, and — when recording ends — opens a preview dialog
offering Save (a normal browser download) or Discard. Nothing is uploaded,
nothing is stored, and the recording enters no session.

## 1. Three layers, following the seams that already exist

| Layer | File | Rule it obeys |
|---|---|---|
| Policy | `frontend/src/core/recording/recorder.ts` | The core never touches the browser; enforced by `frontend/oxlint.config.ts` `coreGlobals` |
| Pure helpers | `frontend/src/core/recording/format.ts` | `fileName` only — sizes and durations reuse `core/files/format.ts` and `core/sessions/model.ts` |
| The browser | `frontend/src/ui/platform/recordingDevice.ts` | The one place `navigator.mediaDevices` / `MediaRecorder` appear, as `passkeyDevice.ts` is for `navigator.credentials` |
| Views | `frontend/src/ui/recording/{context.tsx,RecorderButton.tsx,RecordingPreview.tsx}` | Thin |

## 2. The device seam

```ts
export type RecordingSupport = 'ok' | 'insecure' | 'unsupported'

/** Why a start ended without a recording. Codes only: a browser's own message can
 *  name the picked window, so it never leaves this module. */
export type StartRefusal = 'dismissed' | 'failed'

export type RecordingHandle = {
  /** Stop now; resolves with what was captured, and never rejects. Bounded by the device. */
  stop(): Promise<RecordingBytes>
  /** The browser's own end (Stop sharing, the window closing, an encoder error). */
  onEnded(fn: () => void): () => void
}

export type RecordingBytes = { bytes: Blob; type: string }

export interface RecordingDevice {
  support(): RecordingSupport
  /** Opens the picker and starts. Rejects with a `StartRefusal`; nothing keeps running. */
  start(): Promise<RecordingHandle>
}
```

`support()` mirrors `browserPasskeys.support()` (`ui/platform/passkeyDevice.ts:11-14`):
`'insecure'` when `window.isSecureContext !== true`, `'unsupported'` when
`navigator.mediaDevices?.getDisplayMedia` or `MediaRecorder` is missing, else `'ok'`.

`ui/platform/recordingDevice.ts` implements it:

- `getDisplayMedia({ video: true, audio: false })` — no audio by API, not by
  stripping (decision 3).
- `new MediaRecorder(stream, { mimeType })`, where `mimeType` is the first of
  `video/webm;codecs=vp9`, `video/webm;codecs=vp8`, `video/webm` that
  `MediaRecorder.isTypeSupported` accepts; otherwise `new MediaRecorder(stream)`.
- **`recorder.start(TIMESLICE_MS)` with `TIMESLICE_MS = 1000`** (finding 36).
  Without a timeslice `MediaRecorder` emits one `dataavailable` at the very end,
  so a `stop()` deadline that fired first would return *zero* bytes and report a
  60-second recording as "Nothing was captured". With a 1 s timeslice a deadline
  hit loses at most the last second.
- **Every** rejection and every end stops all tracks: the picker's rejection, a
  successful stop, the track's own `ended`, a `MediaRecorder` `error`, and a
  `stop()` that has not settled within `STOP_DEADLINE_MS` (2 s) — which resolves
  with whatever chunks exist rather than hanging. This is finding 14: the failure
  where the browser keeps sharing after the indicator stops.
- `start()` registers `onEnded` **before** it resolves and latches an end that
  arrives first (finding 15).
- All rejections map to `'dismissed'` for `NotAllowedError` (the operator's
  decision collapses cancel and refusal) and `'failed'` for everything else
  (`NotReadableError`, `AbortError`, `InvalidStateError`, `TypeError`).
  `SecurityError` — a feature-policy or cross-origin-frame block — is `'failed'`
  and so reads as the same quiet sentence; recorded here as a deliberate
  consequence of Amendment 1 (finding 52).

`stop()` resolves with the chunks received so far, so a deadline hit is a
shorter recording rather than a hang or a lost one.

`MediaStreamTrack.label` is never read.

## 3. The state machine

```ts
export type RecorderState =
  | { s: 'idle' }
  | { s: 'pick' }
  | { s: 'recording'; startedAt: number; elapsedMs: number }
  | { s: 'ready'; bytes: Blob | null; type: string; ms: number }
  /** Recording cannot work at this address or in this browser. */
  | { s: 'unavailable'; why: 'insecure' | 'unsupported' }
  /** A press ended without a recording; the sentence says so. */
  | { s: 'failed'; why: 'dismissed' | 'failed' | 'empty' }
```

`createRecorder(device, clock, save)` returns `Store<RecorderState>` plus
`start()`, `stop()`, `save()`, `discard()`.

**The capability is typed, not the whole `Ports`** (finding 11):

```ts
export function createRecorder(
  device: RecordingDevice,
  clock: Pick<Ports['clock'], 'now' | 'setTimer'>,
  save: (name: string, bytes: Blob) => void,
): Recorder
```

It cannot reach `http`, `upload`, `httpFile` or a store — not by discipline, by
type. `saveBytes` is injected in `ui/recording/context.tsx`, the
`FilesPage.tsx:29` precedent; a throwing writer is caught and reported as a
failed save, with the preview left open (finding 21).

| From | Event | To | Notes |
|---|---|---|---|
| `idle` / `failed` | `start()` | `pick` | `support()` other than `ok` → `unavailable` without opening the picker |
| `pick` | accepted | `recording` | `startedAt = clock.now()`; 1 Hz tick armed |
| `pick` | `'dismissed'` / `'failed'` | `failed` | one quiet sentence either way (finding 1) |
| `pick` | `start()` again | `pick`, unchanged | The state machine is what guarantees one picker; the button being `disabled` is a UI fact on top of it (plan-gate round 3) |
| `recording` | `stop()`, the browser's end, or the cap | `ready` | one stop in flight; a second is a no-op |
| `recording` | ended with no bytes | `ready { bytes: null }` | the dialog says nothing was captured — the quiet sentence (finding 5) |
| `ready` | `save()` | `idle` | the name it saved under, or `null` when the writer threw (`ready` stays) |
| `ready` | `discard()` | `idle` | bytes dropped; safe twice |

### Timing

Two timers, both `clock.setTimer`, both cancelled on every exit from `recording`:

- **Display**: `setTimer(1000 - now % 1000, …)` re-armed each tick, exactly as
  `SessionAge` counts seconds (`ui/session/StatusBar.tsx:9-13`).
- **Cap**: `setTimer(MAX_RECORDING_MS, …)` once, as a *wake-up only*. On every
  tick — and on the wake-up — the recorder checks
  `clock.now() - startedAt >= MAX_RECORDING_MS` and stops. Because the check is
  on the clock, a clamped or coalesced timer cannot keep the recording alive past
  the cap; because a tick re-arms at 1 Hz, a starved one-shot timer cannot either
  (finding 10).

`MAX_RECORDING_MS = 60_000`, a policy constant like `DEFAULT_LIMITS`
(`core/attachments/tray.ts:14`), not a setting.

**One instance per app**, created in `App()` and provided through
`ui/recording/context.tsx`. The top bar swaps between its wide and narrow markup
(`ui/shell/TopBar.tsx:71-107`), which would remount a button-owned recorder on a
resize and lose a recording.

## 4. The button, the indicator, and the sentence

`RecorderButton` is rendered by `TopBar` in a trailing group that also holds
Sign out, **in both layouts** (finding 33 — the frozen Done-when 1 is the
normative clause):

```tsx
<span className="push"><span className="row">
  <RecorderButton />
  {signOut}
</span></span>
```

so the recorder sits immediately left of Sign out everywhere, and is present when
protection is off. The narrow bar's existing line-1 group (`AccessOff`,
`HealthButton`) is unchanged.

States:

- `idle` / `unavailable` / `failed` — `<button className="btn btn-sm" aria-label="Record a video">`
  with a record glyph and the text **Record**. No new class: it is the same
  treatment as Sign out beside it (finding 32).
- `pick` — the same button, `disabled` + `aria-busy`, **same visible text**. The
  browser's picker is its own UI; nothing in the bar changes size (finding 4).
- `recording` — the record button leaves the DOM and a group replaces it: the
  kit's `IdleDot` glyph at 10 px in `--bad`, **no animation** (findings 9, 44 —
  6 px reads as a bullet, and the house glyph floor is 9 px); the **visible word
  "Recording."**, so the state is never carried by a dot alone; the elapsed time
  in `<time data-clock aria-hidden="true">`, silent to a screen reader (finding
  8); and a **Stop** button
  (`<button className="btn btn-sm" aria-label="Stop recording">Stop`).
  While `stopping` the elapsed figure freezes at the cap and Stop is `disabled`
  (finding 45). Starting a recording moves focus to Stop via `autoFocus`, which
  is set during the commit that mounts it — the mechanism the house dialogs use
  (`StopArchiveDialog.tsx:40`). `role="status"` carries only the word
  "Recording.", announced once.
- `ready` — the record button is back to **Record**; the preview is modal, so it
  cannot be pressed until the dialog is answered (finding 30).

### The sentence

`unavailable` and `failed` explain themselves in a `.rec-note` **band that is a
block sibling of `<header className="topbar">`**, not a child of it (finding 35).

**The band belongs to `TopBar`, not `RecorderButton`** (plan-gate round 3). The
button lives inside the header's trailing group; the band is outside the header
entirely. So `RecorderButton` renders only the button, and `TopBar` renders both
the header and the band, reading the recorder's state through `useRecorder()`.
Putting the sentence in `RecorderButton` would re-create finding 35's clipping,
inside the very row it was moved out of.

The sentence is a **pure function in the core**, `note(state, address)` in
`core/recording/recorder.ts`, so all four sentences are unit-tested with no DOM.
`TopBar` calls it and renders the result.

**The address** for the `insecure` sentence is a property of `RecorderProvider`
(`ui/recording/context.tsx`), passed once by `App()` — the same value
`ui/setup/PasskeyStep.tsx:105` renders (`p.address`, supplied from the auth
status by `AccessGate.tsx`). It is a string prop, not a `Ports` member and not
part of `RecorderState`: the state carries codes only, so no recording data can
flow through it.
`TopBar` therefore returns a fragment:

```tsx
<>
  <header className="topbar">…</header>
  {note ? <div className="rec-note" role="status">{note}</div> : null}
</>
```

That is the whole reason for the sibling: `.seal .topbar` is `height:52px` with
no `flex-wrap` (`seal.css:180`), and `flex-wrap` arrives only under `.is-narrow`
(`:352`) — so a `flex: 1 0 100%` child of the wide bar would clip itself *and*
push Health, the access warning and Sign out past the edge, hidden by
`.seal{overflow:hidden}` (`:30`). A block sibling needs no flex rule at all and
behaves the same at 390, 1100 and 1440 px. `seal.css` is not edited.

Two treatments, one band (finding 40):

| State | Look | Sentence |
|---|---|---|
| `unavailable { insecure }` | standing condition: `background: var(--warn-soft); color: var(--warn); border-top: 1px solid var(--line)` — the `.files-warning` treatment (`app.css:84`) | "Recording needs https:// or localhost. This page is at <address>." |
| `unavailable { unsupported }` | same | "This browser can't record video." |
| `failed { dismissed }` / `failed { failed }` | **plain `t-meta muted` text, no background, no border** — Amendment 1 says no banner | "Nothing was recorded." |

`<address>` is the **gateway-reported** address — the same value
`ui/setup/PasskeyStep.tsx:105` renders — never `location.href`, which would put
an `#enroll=<token>` fragment into a status region (finding 46).

`.rec-note` also carries `flex-shrink: 0`. That is load-bearing: `.seal.app` is
`display:flex; flex-direction:column` (`seal.css:179`), so the band is a flex
item between the header and `.body` and would otherwise be squeezed rather than
standing at its natural height. No `flex-wrap` is needed anywhere, which is the
point of siblinging it to the header instead of nesting it.

The band stays until the next press; the button stays enabled throughout, so a
person can retry after granting permission.

## 5. What is recorded, and what is not

Not recorded: audio (never requested). Not done: any upload, any storage write
(finding 11's typed clock makes the first a type error; §7's lint rules and §9's
test make it a caught mistake).

## 6. The preview dialog

House markup (`scrim` + `dialog`, `fixed` over the window like
`StopArchiveDialog.tsx:15`), with what the house requires and Rev 1 lacked
(finding 6):

- `<h2 className="t-head">Recorded video</h2>`, referenced by `aria-labelledby`.
- `<video controls src={objectUrl} aria-label="The recording">` — the browser's
  own player. The URL is created in an **effect with a cleanup**, not in a
  `useState` initializer: StrictMode double-invokes initializers
  (`app/main.tsx:105`) and would leak the discarded URL (finding 51).
- A `.t-meta` facts line: **"12 seconds · 1.4 MB"** (`elapsedText`,
  `formatSize`). With `bytes: null` the facts line says **"Nothing was
  captured."** and Save is absent (finding 39: this is the only place an empty
  capture is worded — there is no `failed { empty }`).
- Actions: **Discard** (left, `btn btn-danger` — it drops the only copy, like
  `StopArchiveDialog.tsx:41`) and **Save** (`btn-primary`), with **focus on
  Save** — the only non-destructive outcome (finding 7). With no Save, focus
  goes to Discard. Escape discards, as the requirements freeze.
- **On close, focus is moved explicitly to the Record button** (finding 38).
  A `<dialog>` restores focus to whatever was focused before it opened, which
  was the Stop button — already detached — so without this, focus lands on
  `body` after every use.
- The object URL is created on open and revoked on every exit — save, discard,
  Escape, unmount (finding 31). `saveBytes` makes and revokes its own URL after
  10 s (`ui/platform/browserPorts.ts:75-85`); that one is not this dialog's.

`.rec-preview` is the only new dialog class, and its delta is two lines:
`width: min(560px, 100% - 32px)` — **not** `max-width: 100%`, which would
override the house gutter `.dialog{max-width:calc(100% - 32px)}`
(`seal.css:309`) and leave the dialog flush to the edges at 390 px (finding 43)
— and `max-height: 80vh` on the stage so a tall recording does not push the
actions off screen.

## 7. Lint: the upload path, closed by construction

`oxlint.config.ts` today restricts only `http` and `openSocket`
(`:41-43`), `src/ui/platform/**` is the most permissive override (`:105`), and
`requestImport` blocks only `importNames: ['request']` — so a Blob could reach
`ports.upload`, or a raw `fetch`, from the recorder without a hint (finding 11).
Three additions, and one rule that governs all three (finding 37):

**Each new override is built from the same shared parts as the override it
narrows, then extended** — never written from scratch. An override *replaces* a
rule's options (`oxlint.config.ts:12-13`), so a bare `{ rules: {...} }` for
`src/core/recording/**` would silently make `setTimeout`, `window`, `navigator`,
`fetch` and `ports.http` **legal** in the recorder — the exact opposite of the
intent, and `lint-fixtures` could not notice, because selftest only checks rules
a fixture exercises. The config's own header states this discipline; §7 is
where it is applied.

1. `**/src/core/recording/**` — `rules(coreGlobals, [...coreProperties, httpCall,
   socketCall], [coreImports, requestImport])`, then add `upload` (a property),
   `console` (a global), and the `no-restricted-imports` group `**/api/**`.
2. `**/src/ui/recording/**` — the `**/src/ui/**` rule set (`appGlobals`,
   `appProperties`, `httpCall`, `socketCall`, `requestImport`), then the same
   additions.
3. `**/src/ui/platform/recordingDevice.ts` — the `**/src/ui/platform/**` rule
   set, then the same additions. This one file inside the permissive platform
   tree must not fetch; every other file there still may, because
   `browserPorts.ts` implements it.

Globs keep the `**/` prefix so `lint-fixtures/` copies match them (finding 37).
A `lint-fixtures` file per addition, so `scripts/lint/selftest.mjs` proves each
fires — the config's header promises every rule is proven.

**The additions must re-add what the platform set removes.**
`oxlint.config.ts:105` does not merely relax the fetch rules — it filters them
out of `appProperties` before applying them, so the narrowed override must name
`fetch`, `XMLHttpRequest`, `WebSocket` and `EventSource` again explicitly, plus
`sendBeacon`, `localStorage` and `sessionStorage`. "Inherits the platform set"
is not enough, and would leave raw `fetch` legal in the one file that owns the
stream (plan-gate finding).

**Test files keep their relaxed globals.** `oxlint.config.ts:114` deliberately
drops `setTimeout` from the core test override so tests may use it. Because
overrides replace options, a `**/src/core/recording/**` override placed after it
would re-impose the ban on `recorder.test.ts`. The override is therefore limited
to `**/src/core/recording/**` excluding `*.test.ts`, or placed before the test
override; either way `recorder.test.ts` keeps `setTimeout` and the
`seal/no-fixed-wait` rule that governs it.

## 8. Pure helpers

- `fileName(ms, type)` → `seal-recording-YYYY-MM-DD-HHMMSS.webm`, local time,
  padded, extension from an allowlist keyed on the reported MIME type
  (`video/webm*` → `webm`; anything else → `webm`, and the dialog says it may not
  play). No user input, no separator, no `..` (finding 29).
- `sizeText` → **not written**; `formatSize` (`core/files/format.ts`) is reused
  (finding 19).
- `elapsedText` → **not written**; `core/sessions/model.ts:41` is reused, and a
  test pins that this is the function in use (finding 20).

So `core/recording/format.ts` holds one function, `fileName`.

## 9. File map and tests

| File | Change | Test |
|---|---|---|
| `frontend/src/core/recording/recorder.ts` | new | `recorder.test.ts` |
| `frontend/src/core/recording/format.ts` | new (`fileName`) | `format.test.ts` |
| `frontend/src/core/recording/testing.ts` | new — a fake `RecordingDevice` | excluded from coverage, as `core/connection/fakePorts.ts` is |
| `frontend/src/ui/platform/recordingDevice.ts` | new | `recordingDevice.browser.test.tsx` (browser project — jsdom and Node have neither API) |
| `frontend/src/ui/recording/{context.tsx,RecorderButton.tsx,RecordingPreview.tsx}` | new | `RecorderButton.test.tsx`, `RecordingPreview.test.tsx` |
| `frontend/src/ui/shell/TopBar.tsx` | trailing group in both layouts; the fragment + `.rec-note` sibling band | `TopBar.test.tsx` — **the shared `show()` helper gains the provider**; two new assertions (finding 22) |
| `frontend/src/app/main.tsx` | create the recorder **in `App()`** and provide it (finding 47 — one place, not two) | — (wiring) |
| `frontend/src/styles/app.css` | `.rec-note` (two treatments), `.rec-preview` | — (stated unverified, §10) |
| `frontend/oxlint.config.ts` | three overrides | `scripts/lint/selftest.mjs` via `lint-fixtures` |
| `frontend/src/core/connection/fakePorts.ts` | `pendingTimers()`, `tabEntries()`, `sharedEntries()` (finding 13) | used by `recorder.test.ts` |
| `frontend/e2e/43-recording.spec.ts` | new | — |

### Core (`createFakePorts` + the fake device)

1. `start()` with support `ok` goes `idle → pick → recording`, asking the device
   once.
2. A `'dismissed'` start reaches `failed { dismissed }` with no timer pending
   (`pendingTimers()`), and `start()` from there works again.
3. The cap: `advance(59_999)` is still `recording`; `advance(1)` more is `ready`
   (awaiting `stop()`'s promise).
4. The cap survives a starved timer: with the display tick's timers cancelled and
   only the one-shot wake-up fired after the clock has moved past the cap, the
   recorder still ends — the cap is a clock comparison, not a timer event.
5. `stop()` twice → one stop, one `ready`.
6. The browser's own end reaches `ready`; an end with no chunks reaches
   `ready { bytes: null }`.
7. `save()` returns the name and reaches `idle`; a throwing writer leaves
   `ready` and returns `null`; `discard()` twice is safe; `save()` afterwards
   returns `null`.
8. Support `'insecure'` / `'unsupported'` → `unavailable`, the device never asked.
9. A `'failed'` start → `failed { failed }`, retryable.
10. **No network, no storage**: across a full record→save cycle, `requests`,
    `uploads` and `sockets` are empty and `tabEntries()`/`sharedEntries()` are
    unchanged (finding 12).
11. While `stopping`, the elapsed figure stays at the cap and a second `stop()`
    is a no-op (finding 45).

### Pure

12. `fileName` — padding, local time, the `webm` extension, the **start** instant
    of the recording (finding 48), and a property test
    that no output contains `/`, `\`, or `..`.

### UI (jsdom)

13. `TopBar`: a button named exactly **"Record a video"** is present and is the
    element immediately before Sign out, by DOM order; it is present with
    protection off (no Sign out) and at narrow width.
14. `RecorderButton`: `insecure` → the https/localhost sentence appears in the
    note row, and the device is never started.
15. `RecorderButton`: while `recording` the record button is gone, Stop exists,
    focus is on Stop, and the elapsed text advances when the fake clock ticks.
16. `RecordingPreview`: heading `Recorded video`, a `<video>` with a blob URL,
    length and size; Save is focused; Save calls the injected writer with the
    expected name; Discard and Escape close it and write nothing; the URL is
    revoked.
17. The provider (`ui/recording/context.tsx`) hands **`saveBytes`** as the
    writer — a wrong binding is otherwise caught only by name lint (finding 42).

### e2e (`43-recording.spec.ts`)

18. Happy path with `getDisplayMedia` stubbed to `canvas.captureStream()` so
    `MediaRecorder` and the Blob are real: press, see the indicator and a ticking
    elapsed, Stop, see the preview, Save, receive a `download` named
    `seal-recording-*.webm` with a non-empty body.
19. **Nothing is uploaded**: the set of request URLs seen during a record→save
    cycle is **diffed against the same page's traffic with no recording**, and
    must be equal; `localStorage` and `sessionStorage` are captured before and
    after and must be unchanged (finding 41). A URL-set diff is method-agnostic,
    so it catches a GET carrying bytes in its query, a bodyless `sendBeacon` and
    a WebSocket frame — none of which an "absence of bodies" assertion sees.
    `page.route('**/*')` captures the URLs; `routeWebSocket` covers frames.
20. **The app keeps working while recording**: send a message, and assert the
    reply text appears while the visible indicator is present (asserted on the
    indicator, not on internal state).
21. **Layout fit**: with the note band shown (a press that ends without a
    recording), nothing in the header or the band ends past the right edge at
    1440, 1100 and 390 px — `06-layout.spec.ts:195` measures only the narrow bar,
    so the wide cases are new (finding 49).
22. **The `unavailable { unsupported }` sentence** is asserted in jsdom, not only
    `insecure` (plan-gate finding).
23. **The empty-capture preview** — `bytes: null` shows "Nothing was captured."
    and Save is absent (plan-gate finding; this is the only surface for it).
24. **Focus returns to Record** after the preview closes (plan-gate finding;
    design finding 38, otherwise focus lands on `body`).

`recordingDevice.browser.test.tsx` (browser project, real Chromium + WebKit):

25. `support()` is `'ok'` in a secure context with the APIs.
26. A stubbed `getDisplayMedia` that rejects `NotAllowedError` → `'dismissed'`;
    `NotReadableError` → `'failed'`; a successful start whose track ends on its
    own fires `onEnded`; and `stop()` stops every track.

## 10. Verification honesty

- The screenshot gate does **not** verify this change: `approved.json` is `{}`
  and `UNAPPROVED_REPORT_ONLY` is `true` (`e2e/visual/approval.ts:37`), so a
  scene that moved would be reported, not failed. No visual scene is added. The
  new markup is covered by e2e 13/18/21 and by Done-when 12 (a human records, saves
  and opens a real recording) — and by nothing else. Stated so it is not implied.
- **However, the check still fails if `differences.md` is stale** (Rev 4
  correction). Every scene screenshots the whole viewport
  (`e2e/visual/scene.ts:79`), so the new top-bar button changes every scene's
  pixel counts; the run rewrites `frontend/e2e/visual/differences.md`, and
  `gate.yml:299-302` fails on
  `git diff --exit-code -- frontend/e2e/visual/differences.md`. **Regenerating
  and committing `differences.md` is part of this change.** It is a generated
  report of *reported, not failed* differences, so committing it records no
  human approval and does not conflict with `e2e/visual/approve.ts:5-9`.
- `ui/platform/recordingDevice.ts` is covered only by the browser project (25,
  26) and by e2e 18. Its error mapping has no unit test in core or ui, because
  neither environment has the API.
- **A blocked download is undetectable** (finding 50): `saveBytes` clicks an
  anchor with no error path (`browserPorts.ts:75-85`), so a save the browser
  suppresses still leaves `idle` and reports a name. Done-when 12 is the only
  cover for that; the code cannot tell.
- **Memory is bounded by time only**: a 60 s recording of a 4K window may be
  large. The cap is the only bound; there is no size check.

## 11. Risks

| Risk | Mitigation |
|---|---|
| Capture outliving the indicator | Tracks stopped on every exit (picker rejection, stop, track `ended`, `MediaRecorder` error, the 2 s deadline); browser test 26 |
| A clamped timer keeps recording past the cap | The cap is a clock comparison, not a timer event (§3); core test 4 |
| A permission flow that changes what the top bar looks like | `pick` keeps the same label and size; `unavailable`/`failed` use a sibling band, not the bar |
| A 1 Hz tick re-rendering the top bar | Subscribed inside `RecorderButton` only; the record button is not in the DOM while recording, so the tick's subscribers are one small group |
| Overflow at any width | The band is a block sibling of `<header>`, so it needs no flex rule; e2e 21 asserts fit at 1440, 1100 and 390 px |
| A recording surviving the dialog | `discard()` drops the last reference; the URL is revoked on every exit; focus returns to Record (finding 38) |

**PRE-EXISTING, not this change's** (finding 34): the gateway sends no
`Permissions-Policy: display-capture` and no `frame-ancestors`. Impact today is
low (Chromium blocks `getDisplayMedia` in a cross-origin frame without
`allow="display-capture"`). A follow-up issue, referenced here once.

## 12. Out of scope (restated, so review does not re-open it)

Attaching the recording to a message; extracting still frames; audio; trimming
or quality settings; a settings page; recording the CLI/TUI; server-side storage;
a fallback for a missing `MediaRecorder`; any change to `seal.css`.
