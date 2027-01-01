# Learnings — the web bug report button (capture, metadata, report dialog)

Session: 2027-01-01, branch `web/recording-button`. Seven work units under
orchestrated execution; the design went through 4 gate rounds and the plan
through 3. What was expensive, and what would have been cheap if known.

## Test-strength problems are the dominant review finding — and they are invisible without a probe

Five separate adversarial rounds came back FAIL, and **not one finding was a
production-code bug after WU-2**. Every one was a test that looked like coverage
but could not fail:

- `expect(frame.width === 0 || frame.image.size >= 0).toBe(true)` — the second
  disjunct is always true.
- `expect(png.size).toBeGreaterThan(0)` for a crop — a crop that drew the whole
  frame passes.
- A test that stopped the stream's tracks *itself* and then asserted
  `liveTracks === 0`.
- `expect(watched.frames).toBeLessThan(200)` where `frames` was a primitive
  returned **by value** — frozen at `0`.
- `scrolled <= 1` where a 50-px artifact could never scroll a 356-px body.
- "no network" asserted against a `createFakePorts()` that was never handed to
  the code under test.

**Rule: a test is not written until you have watched it fail.** The cheap,
reliable method in this repo is an *injection probe*: apply the bug the test
claims to catch, run the test, see it red, revert. Every strengthened test in
this session was proven that way (e.g. `toFramePixels` with the origin wrongly
subtracted → 64×48 instead of 20×10; `stopTracks` deleted → 4 browser tests red;
`max-width: 100%` removed → 3 fit tests red).

## `expect(a).toBe(true).toBe` on a boolean `||` chain is a tautology trap

`expect(cond1 || cond2).toBe(true)` reads like an assertion and is almost always
one-sided. Prefer a two-sided `toEqual`/`toBe` on the actual value.

## jsdom and Playwright cannot drive layout — probe, don't guess

- **WebKit never decodes a `MediaStream` into a `<video>`** (`readyState 0`,
  `play()` pending). The screenshot device must use
  `ImageCapture.grabFrame()` — it works in both Chromium and WebKit.
- **`routeWebSocket` must be installed BEFORE the page reload**, or the socket
  that connected at load is not routed at all.
- The app's stream is **server→client only**: `routeWebSocket`'s `onMessage`
  never fires, so a frame counter built on it is always 0. Count `framereceived`
  via `page.on('websocket')`.
- `Object.defineProperty(navigator.mediaDevices, 'getDisplayMedia', { value })`
  leaves the property **non-writable**; restoring by assignment throws in a
  strict-mode ESM test. Restore with `defineProperty(..., { writable: true })`
  (`ui/platform/clipboard.test.ts:8-20` is the house idiom).
- A `getBoundingClientRect()` in jsdom is all zeros — stub it per test.

## The `gen` token: what a cancel-legal state machine needs

`cancel()` being legal in every state (a nice property) makes a
post-await `state.s === 'pick'` guard insufficient: cancel → start again → the
*first* grab resolves while the state is `pick` again, and installs itself.
The fix is a monotonic `gen` captured before each await and compared after; on
mismatch **return without writing the store** (writing `idle` would clobber a
newer start's `pick`). Copy the recorder's shape: `recorder.ts:181-182` stops the
stale handle and returns without `set`.

## Lint overrides replace, they do not add

Every narrow override in `oxlint.config.ts` must **restate** the set it narrows
(`coreGlobals`/`coreProperties`, `appGlobals`/`appProperties`, the fetch family
the platform override filters out), then extend it. Two traps seen:

- `requestImport` is `{ group: ['**/api/client'], importNames: ['request'] }` —
  it bans the **name** `request`, not the module. The `**/api/**` module ban is
  a *separate* bare `{ group: ['**/api/**'] }` entry.
- A `**/api/**` ban also blocks `import type { BuildInfo }`, so the module that
  owns the type must re-export it (`core/bugreport/report.ts`) for the UI side.

And `console` in a `named(noPolling, …)` list inherits the *polling* message —
give it its own `named(...)` call.

## The `recorder.save()` contract change has three call-site consequences

Making `save()` leave `ready` (so the report dialog's text can still be copied)
is not one line: `RecordingPreview`'s own `save()` called `onClose()`,
`RecordingPreview.test.tsx` asserted `s === 'idle'`, and
`InjectedRecorderProvider` needed `RecorderEnv` to grow (`facts()`, and later
`screenshot`). A WU that changes a signature must own **every** call site in
the same unit.

## `window.location.origin` is the right band address; the pathname is not

The band sentence is "Recording needs https:// or localhost. This page is at
<address>." — `<address>` must be the **origin** (scheme, host, port only; no
path, no query, no fragment). The `Page` metadata row is the opposite: the
**pathname** only (`core/routes.ts:60-69` puts a host path in `/files?path=`;
`ui/platform/enrolLink.ts:10` puts a token in the fragment). Two different
fields, two different rules.

## Process

- **A design gate that keeps finding "the design names a decision but not what a
  person sees"** is at the proportionality limit — stop reviewing and implement.
- **Boundary rules that kept the tree compiling:** a WU that changes a signature
  owns every call site; a WU never reaches into another WU's file.
- **`gh pr create --body-file`** (never `--fill`): the template must reach the PR.
- **The visual gate is Linux-only.** `e2e/visual/scene.ts:54` reads
  `reference/${process.platform}`; on macOS with Docker down and no Linux
  Chromium in the store, `differences.md` cannot be regenerated — CI's Linux job
  does it and `gate.yml:341-347` fails if it is stale.
- **A live Ollama daemon makes one pre-existing Haskell test fail**
  (`Seal.Command.Model list shows a configured section default`): the live model
  list supplants the configured default. Not this change's — no Haskell source
  changed.
