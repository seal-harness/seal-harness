# Record a video of the app — Implementation Plan

**Design**: `docs/superpowers/specs/2026-12-07-session-recording-design.md` (Rev 4)
**Requirements**: `docs/superpowers/requirements/2026-12-07-session-recording-requirements.md` (frozen + Amendment 1)
**Branch**: `web/recording-button`
**Units**: 7. Revised after plan-gate rounds 1–3.

TDD throughout: each unit writes its failing test first, then the minimum
implementation, then commits. No `--no-verify`, no skipped gates.

**Two things this plan cannot do in this workspace, stated up front** so they
are not discovered at PR time:

1. **The visual check (U7) needs Linux.** `e2e/visual/scene.ts:54` loads
   references from `reference/${process.platform}`, and only `reference/linux`
   exists; `gate.yml:297` runs the check `if: runner.os == 'Linux'`. This
   workspace is macOS, so `npm run test:visual` cannot run here at all, and CI
   does not upload the file the run rewrites (`gate.yml:318-323`). U7 is
   therefore **escalated with three exits** — see U7. It is the one part of
   Done-when 11 that cannot be delivered here.
2. **Done-when 12 needs a human with a real origin.** A person must record a real
   `https://` or `localhost` session, watch the preview, save, and open the file.
   See *The human gate* below.

---

## U1 — the core: seam, state machine, pure helper, fakes

**Files**: `frontend/src/core/recording/recorder.ts` (new — **declares
`RecordingDevice`, `RecordingHandle`, `RecordingBytes`, `RecordingSupport`,
`StartRefusal`** and `createRecorder`),
`frontend/src/core/recording/format.ts` (new),
`frontend/src/core/recording/recorder.test.ts` (new),
`frontend/src/core/recording/format.test.ts` (new),
`frontend/src/core/recording/testing.ts` (new — fake device, imports the types),
`frontend/src/core/connection/fakePorts.ts` (three accessors),
`frontend/src/core/connection/fakePorts.test.ts` (new),
`frontend/vitest.config.ts` (one line: exclude `src/core/recording/testing.ts`)

The device **type** lives in `recorder.ts`, never in `testing.ts`: the fake
cannot return a type no earlier unit declares, and `recorder.ts → testing.ts` is
then one-directional (plan-gate round 1).

`tabEntries()`/`sharedEntries()` need a small refactor of `fakePorts.ts`, not
just a getter: the tab `Map` is created inline inside `memory()` (`:57`), so it
must be hoisted to a named binding the accessor can read (plan-gate round 2).

**RED**, in this order:
1. `format.test.ts` — padding, local time, `.webm`, the *start* instant, and a
   property that no output contains `/`, `\` or `..`.
2. `fakePorts.test.ts` — the three accessors.
3. `recorder.test.ts` — 14 behaviours: the happy path, a dismissed start,
   `failed` retryable, the cap at 59 999 and exactly 60 000 ms, the cap with a
   starved timer, `stop()` twice, the browser's own end, an empty capture, a
   throwing writer, `save` then `discard`, `discard` twice, `insecure`,
   `unsupported`, and the no-network/no-storage sweep (`requests`, `uploads`,
   `sockets`, `tabEntries`, `sharedEntries`).
   That is 15 behaviours; add **a second `start()` while `pick` is in flight
   changes nothing** — the rule belongs to the state machine, not to the
   button's `disabled` (plan-gate round 3). 16 in total.
4. `note(state, address)` — the four sentences as a **pure core function**
   (design §4): `insecure` with the address interpolated, `unsupported`,
   `dismissed`, `failed`, and `null` for every other state. 5 assertions.

**GREEN**: `createRecorder(device, clock: Pick<Ports['clock'], 'now' |
'setTimer'>, save)`; states and transitions as design §3;
`MAX_RECORDING_MS = 60_000`; the cap is a clock comparison on each 1 Hz tick
plus a one-shot wake-up. `fileName(ms, type)` as design §8. `Date` with an
explicit argument is legal in `core/` — `oxlint.config.ts:56` restricts the
*property* `Date.now` only.

**DoD**: every assertion in all four files passes under `testTimeout: 1000` (fake time only);
`tsc` clean.

---

## U2 — the device, in the browser project

**Files**: `frontend/src/ui/platform/recordingDevice.ts` (new),
`frontend/src/ui/platform/recordingDevice.browser.test.tsx` (new)

**RED** (browser project, real Chromium + WebKit): `support()` is `'ok'` with
the APIs present; a stubbed `getDisplayMedia` rejecting `NotAllowedError` →
`'dismissed'`; `NotReadableError` → `'failed'`; a start whose track ends fires
`onEnded`; `stop()` stops every track.

**GREEN**: `browserRecording: RecordingDevice`. `getDisplayMedia({video: true,
audio: false})`; `MediaRecorder` with the first supported mimeType;
`start(TIMESLICE_MS)`, `TIMESLICE_MS = 1000`; tracks stopped on every exit; a 2 s
`stop()` deadline resolving with the chunks received; `onEnded` registered
before `start()` resolves, latching for a listener registered later; `label`
never read.

**DoD**: 5 assertions pass in both browsers.

---

## U3 — the views

**Files**: `frontend/src/ui/recording/context.tsx`, `RecorderButton.tsx`,
`RecordingPreview.tsx` (new); `RecorderButton.test.tsx`,
`RecordingPreview.test.tsx` (new)

**How the views are testable in jsdom** (plan-gate round 2, blocker 1): jsdom has
no `mediaDevices`/`MediaRecorder`, and the device is deliberately *not* in
`Ports`. So the boundary is the **provider**, not the device:
`RecorderProvider` takes a `Recorder` value. `ui/recording/context.tsx` exports
`recorderFor(ports)` — a WeakMap memo keyed on `Ports`, the
`attachmentLimits(ports)` pattern (`core/attachments/limits.ts:78`) — which
builds it from `browserRecording` and `saveBytes`; and `useRecorder()` reads the
provided value. The UI tests therefore provide a **fake `Recorder` built on
`createRecorder` + the fake device from U1**, which is a real state machine with
a fake device — not a hand-written stub. `context.tsx` is the only file that
names `browserRecording` and `saveBytes`.

**RED**:
- `RecorderButton.test.tsx` — only the **button**: the recording state (record
  gone, Stop present, focus on Stop, elapsed advances on a fake tick, freezes
  while stopping), and that it renders no note of its own.
- **The sentences are `TopBar`'s**, because the band is a sibling of `<header>`
  and the button is inside it (design §4, plan-gate round 3). Their words are
  already unit-tested in `U1`'s `note()`; here `TopBar.test.tsx` (U4) asserts
  the band is rendered from that function with `t-meta muted` and **no
  background or border class** for a cancel (Amendment 1, finding 40).
- `RecordingPreview.test.tsx` — heading, blob URL, facts line, Save focused, the
  writer called with the expected name, Discard and Escape write nothing, the URL
  revoked, the empty capture ("Nothing was captured.", no Save), focus returned
  to Record on close, and the provider handing `saveBytes`.

**GREEN**: the three components.

**DoD**: every assertion in both files passes; `src/ui` lines ≥ 17.

---

## U4 — wire the top bar and the app

**Files**: `frontend/src/ui/shell/TopBar.tsx`,
`frontend/src/ui/shell/TopBar.test.tsx`, `frontend/src/app/main.tsx`

**RED**: `TopBar.test.tsx` — the shared `show()` helper gains **both**
`<PortsProvider>` **and** `<RecorderProvider>`. `PortsProvider` is needed by the
**new** code, not the old: nothing in today's `TopBar` tree calls `usePorts`
(plan-gate round 3 corrected round 2's claim), so the five existing tests pass
without it — but `RecorderProvider` reads `Ports` to build the recorder through
`recorderFor`, so it is required once the provider is present.

Three new assertions: the button is immediately before Sign out by DOM order;
it is present with protection off and at narrow width; and the `.rec-note` band
is a **sibling of `<header>`**, carrying `note()`'s words, in `t-meta muted`
with no background or border class for a cancel. The five existing tests must
pass unchanged in behaviour.

**GREEN**: `TopBar` returns a fragment — `<header>` plus the `.rec-note` sibling
band; the trailing group is `<span className="push"><span className="row">
<RecorderButton />{signOut}</span></span>` in **both** layouts. `App()` wraps the
shell in `RecorderProvider` (**provides**; `recorderFor` creates).

**DoD**: 7 tests pass; the existing five unchanged; `AppShell.tsx` untouched.

---

## U5 — styles and lint

**Files**: `frontend/src/styles/app.css`, `frontend/oxlint.config.ts`,
`frontend/lint-fixtures/**`

**RED**: a `lint-fixtures` file per new restriction; `npm run lint` before the
config change leaves them **clean**, which is the failing state (selftest expects
each fixture to produce a named error).

**GREEN**: `.rec-note` (two treatments, `flex-shrink: 0`) and `.rec-preview`
(`width: min(560px, 100% - 32px)`, stage `max-height: 80vh`) in `app.css`.

Three oxlint overrides, each **built from the shared parts it narrows, then
extended** — never a bare `{ rules }`:

1. `**/src/core/recording/**` — `rules(coreGlobals, [...coreProperties, httpCall,
   socketCall], [coreImports, requestImport])`, plus `upload`, `console`, the
   `**/api/**` import group. **Scoping is by order, not by negation**: the
   override goes **before** the core-test override (now `oxlint.config.ts:111`),
   which then re-applies the relaxed `setTimeout` set to
   `recorder.test.ts`. `*.test.ts` negation is not evidenced in this config
   format, so ordering is the mechanism the file already uses.
2. `**/src/ui/recording/**` — the `**/src/ui/**` set, then the same additions.
3. `**/src/ui/platform/recordingDevice.ts` — the `**/src/ui/platform/**` set,
   **which filters the fetch rules out** (`oxlint.config.ts:105`), so this
   override **re-adds `fetch`, `XMLHttpRequest`, `WebSocket`, `EventSource`**
   explicitly, plus `sendBeacon`, `localStorage`, `sessionStorage`.

**DoD**: `node scripts/lint/selftest.mjs` proves each new rule fires; existing
rules still fire; `npm run lint` clean. **Verified by hand, not just by
fixtures**: a `fetch(` added to `core/recording/recorder.ts` must be rejected,
then removed — this is the check that the override did not *lose* rules.

---

## U6 — the end-to-end proof

**Files**: `frontend/e2e/43-recording.spec.ts` (new)

**RED**: the spec against a build without the feature — the button is absent.

**GREEN**: four tests as design §9 (18–21): the happy path with a stubbed
`getDisplayMedia` → `canvas.captureStream()` and a real download; the same-page
URL-set diff proving nothing was uploaded; a reply arriving while the indicator
is visible; and the fit check at 1440/1100/390 px with the band shown. E2E 21
also asserts **the band's text** — "Nothing was recorded." — so the sentence is
proven in a real browser, not only jsdom.

**DoD**: all four pass; `06-layout.spec.ts` still passes (Done-when 10).

---

## U7 — the visual check: cannot be completed in this workspace (escalated)

The visual gate fails when `frontend/e2e/visual/differences.md` is stale
(`gate.yml:299-302`), and the new top-bar button changes every scene's pixel
counts (`scene.ts:79` screenshots the viewport). So the report must be
regenerated and committed with this change.

**I cannot run it here.** `scene.ts:54` reads `reference/${process.platform}` and
only `reference/linux` exists; `gate.yml:297` runs the check only on Linux. This
workspace is macOS.

**And CI cannot hand me the file either** (plan-gate round 3): the visual job
uploads only `frontend/test-results/visual-report` (`gate.yml:318-323`), while
`differences.md` is written into the repo tree at
`frontend/e2e/visual/differences.md` (`report.ts:16`, `:109`) — outside that
path. So "commit it from the CI artifact" is not available, and building it from
`report.md` by hand would be exactly the written-not-executed failure this repo
forbids. `report.ts:39` also stamps the runner's Chromium version into the file,
so a copy from another machine would not byte-match what `git diff --exit-code`
demands.

**Therefore U7 is a genuine blocker with three exits, and the operator picks:**

1. **Run it on Linux** (a Linux box, or `nix develop` on one), and commit the
   regenerated `differences.md` from that run. Clean and complete.
2. **Land the feature first, then regenerate** on a machine that runs the visual
   check, as its own commit. The PR stays a draft until that lands.
3. **Widen the CI artifact** to include
   `frontend/e2e/visual/differences.md`, so the file is retrievable — a one-line
   change to `.github/workflows/gate.yml`, arguably its own small PR outside
   this feature's scope.

Committing it records no approval: it is a generated report of *reported, not
failed* differences, and `approved.json` stays `{}` (`approval.ts:37`). No
`approved.json` entry is added.

---

## The human gate (Done-when 12)

Not automatable, and the only cover for a suppressed download
(`browserPorts.ts:75-85` has no error path — design finding 50). The acceptance
step, with an owner:

1. Open Seal at `https://` or `localhost` (a secure context — the button cannot
   record anywhere else).
2. Open a session, start a turn so the transcript is moving.
3. Press **Record**, pick the Seal window, let it run a few seconds, press
   **Stop**.
4. Watch the preview play back; confirm it shows the window and the motion.
5. Press **Save**; confirm `seal-recording-*.webm` lands in Downloads and plays
   in a video player.

The operator does this, or tells me to. It is not satisfied by "the tests pass"
(AGENTS.md), and the PR body will say plainly which parts I ran and which I did
not.

---

## Verification

Green locally before the PR: `make check`, `npm run test:browser`, `make e2e`.
Green in CI only: `npm run test:visual` with the regenerated `differences.md`
(U7). Green by a human: Done-when 12.

## Risks to watch during execution

- The 1 Hz tick must not re-render more than `RecorderButton` — e2e 20.
- `.rec-note` must not be a squeezed flex item — e2e 21.
- The `stop()` deadline must not return an empty Blob — core test plus the 1 s
  timeslice.
- The new lint overrides must not *lose* rules — U5's hand check.
