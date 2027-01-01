import { defineConfig } from 'oxlint'

/**
 * Lint rules for the new app (src/app, src/core, src/ui) and the browser
 * tests in e2e/.
 *
 * Every rule here is proven to fire by `scripts/lint-selftest.mjs`, which
 * lints the deliberately broken files under lint-fixtures/ (same folder
 * names, so the globs below match them too) and fails when an expected
 * error is missing or an unexpected one appears.
 *
 * Later overrides replace a rule's options rather than adding to them, so
 * each area's lists are built here from shared parts.
 */

type Restricted = { name: string; message: string }
type Property = { object?: string; property: string; message: string }

const viaPorts = 'The core reaches the browser only through Ports (core/ports.ts).'
const oneClient = 'Requests go through core/api (ports.http); only ui/platform creates the real ports.'
const noPolling = 'No polling: the app reacts to the stream and to events, never to a repeating timer.'
const noHtml = 'Never write HTML strings into the page; render elements.'

const named = (message: string, ...names: string[]): Restricted[] => names.map((name) => ({ name, message }))
const onGlobals = (message: string, ...props: string[]): Property[] =>
  ['window', 'globalThis', 'self'].flatMap((object) => props.map((property) => ({ object, property, message })))

// Everywhere in the new app.
const appGlobals: Restricted[] = [
  ...named(noPolling, 'setInterval'),
  ...named(oneClient, 'fetch', 'WebSocket', 'XMLHttpRequest', 'EventSource'),
]
const appProperties: Property[] = [
  ...onGlobals(noPolling, 'setInterval'),
  ...onGlobals(oneClient, 'fetch', 'WebSocket', 'XMLHttpRequest', 'EventSource'),
  { property: 'innerHTML', message: noHtml },
  { property: 'outerHTML', message: noHtml },
  { property: 'insertAdjacentHTML', message: noHtml },
]
// Only core/api calls ports.http, only core/connection opens the stream socket.
const httpCall: Property = { property: 'http', message: oneClient }
const socketCall: Property = { property: 'openSocket', message: 'Only core/connection opens the stream socket.' }
const requestImport = { group: ['**/api/client'], importNames: ['request'], message: oneClient }

// The core: plain TypeScript over Ports.
const browserOnly = [
  'window', 'document', 'navigator', 'location', 'history',
  'setTimeout', 'clearTimeout', 'clearInterval',
  'requestAnimationFrame', 'cancelAnimationFrame',
  'localStorage', 'sessionStorage',
]
const coreGlobals: Restricted[] = [...appGlobals, ...named(viaPorts, ...browserOnly)]
const coreProperties: Property[] = [
  ...appProperties,
  ...onGlobals(viaPorts, ...browserOnly),
  { object: 'Date', property: 'now', message: `${viaPorts} Use ports.clock.now().` },
  { object: 'performance', property: 'now', message: `${viaPorts} Use ports.clock.now().` },
]
const coreImports = {
  group: [
    'react', 'react/**', 'react-dom', 'react-dom/**', '@testing-library/**',
    '**/ui', '**/ui/**', '**/app', '**/app/**',
    '**/components/**', '**/hooks/**', '**/lib/**', '**/proto/**', '**/styles/**', '**/test/**',
    '**/types', '**/App', '**/boot', '**/chooseUi', '**/main', '*.css',
  ],
  message: 'The core imports no React, no UI and no app.',
}

// Tests build fixture DOM freely; the no-fixed-wait rule (scripts/lint/plugin.mjs) covers their waits.
const testProperties = (props: Property[]) => props.filter((p) => p.message !== noHtml)

const clickHandlers = ['onClick', 'onMouseDown', 'onMouseUp', 'onDoubleClick']

const rules = (globals: Restricted[], properties: Property[], imports: object[] = []) => ({
  'no-restricted-globals': ['error', ...globals],
  'no-restricted-properties': ['error', ...properties],
  'no-restricted-imports': imports.length ? ['error', { patterns: imports }] : 'off',
})

const tests = (dir: string) => [`**/${dir}/**/*.test.ts`, `**/${dir}/**/*.test.tsx`, `**/${dir}/**/testing.ts`]

export default defineConfig({
  plugins: ['typescript', 'react', 'jsx-a11y', 'oxc', 'unicorn'],
  jsPlugins: ['./scripts/lint/plugin.mjs'],
  categories: { correctness: 'error' },
  rules: {
    'react/no-danger': 'error',
    // Click handlers only on elements a keyboard and a screen reader can use.
    // Keyboard handlers on a container (a dialog's Escape, a list's arrow keys) are fine.
    'jsx-a11y/no-static-element-interactions': ['error', { handlers: clickHandlers }],
    'jsx-a11y/no-noninteractive-element-interactions': ['error', { handlers: clickHandlers }],
    'jsx-a11y/click-events-have-key-events': 'error',
    // Correctness rules with findings in today's code, not adopted yet.
    'jsx-a11y/prefer-tag-over-role': 'off',
    'jsx-a11y/no-noninteractive-tabindex': 'off',
    'jsx-a11y/control-has-associated-label': 'off',
    'react/refs': 'off',
    'react/globals': 'off',
    'react/immutability': 'off',
    'react-hooks/exhaustive-deps': 'off',
  },
  overrides: [
    { files: ['**/src/app/**', '**/src/ui/**'], rules: rules(appGlobals, [...appProperties, httpCall, socketCall], [requestImport]) },
    // The one place that creates the real ports: it may use the browser's request and timer APIs.
    { files: ['**/src/ui/platform/**'], rules: rules(named(noPolling, 'setInterval'), [...onGlobals(noPolling, 'setInterval'), ...appProperties.filter((p) => !/fetch|WebSocket|XMLHttpRequest|EventSource/.test(p.property))]) },
    { files: ['**/src/core/**'], rules: rules(coreGlobals, [...coreProperties, httpCall, socketCall], [coreImports, requestImport]) },

    // The recorder: nothing it captures may leave the browser, so the paths and
    // rules that carry bytes out or keep them are removed here rather than left
    // to the person writing the code. Each override restates the set it narrows
    // (a later override replaces a rule's options, it does not add to them), then
    // extends it. Placed before the test overrides so a test keeps `setTimeout`.
    {
      files: ['**/src/core/recording/**'],
      rules: rules(
        [...coreGlobals, ...named('Nothing a recording captures may be sent or stored.', 'console')],
        [...coreProperties, httpCall, socketCall, { property: 'upload', message: 'A recording is never uploaded.' }],
        [coreImports, requestImport, { group: ['**/api/**'], message: 'A recording is never sent anywhere.' }],
      ),
    },
    {
      files: ['**/src/ui/recording/**'],
      rules: rules(
        [...appGlobals, ...named('Nothing a recording captures may be sent or stored.', 'console', 'localStorage', 'sessionStorage')],
        [...appProperties, httpCall, socketCall, { property: 'upload', message: 'A recording is never uploaded.' }],
        [requestImport, { group: ['**/api/**'], message: 'A recording is never sent anywhere.' }],
      ),
    },
    // The one file in the permissive ui/platform tree that must not fetch: it owns
    // the captured stream. Note it must RE-ADD fetch, XHR, WebSocket and
    // EventSource, which the platform override above filters out.
    {
      files: ['**/src/ui/platform/recordingDevice.ts'],
      rules: rules(
        // The globals the platform set keeps, plus the fetch family it filters
        // out and this one file must not have, and the stores.
        named(noPolling, 'setInterval', 'fetch', 'XMLHttpRequest', 'WebSocket', 'EventSource', 'localStorage', 'sessionStorage'),
        [...onGlobals(noPolling, 'setInterval'), ...appProperties.filter((p) => !/fetch|WebSocket|XMLHttpRequest|EventSource/.test(p.property)),
          ...onGlobals('The captured stream is never uploaded.', 'fetch', 'XMLHttpRequest', 'WebSocket', 'EventSource'),
          { property: 'sendBeacon', message: 'The captured stream is never uploaded.' },
          { property: 'upload', message: 'A recording is never uploaded.' },
          ...onGlobals(viaPorts, 'localStorage', 'sessionStorage')],
      ),
    },
    // The screenshot side of the bug report: nothing a capture holds may leave the
    // browser either. Built from the same shared parts as the recording overrides
    // above, then extended — the api ban is the bare `**/api/**` group (a different
    // rule from `requestImport`, which bans only the NAME `request`).
    {
      files: ['**/src/core/capture/**'],
      rules: rules(
        [...coreGlobals, ...named('Nothing a screenshot captures may be sent or stored.', 'console')],
        [...coreProperties, httpCall, socketCall, { property: 'upload', message: 'A screenshot is never uploaded.' }],
        [coreImports, requestImport, { group: ['**/api/**'], message: 'A screenshot is never sent anywhere.' }],
      ),
    },
    {
      files: ['**/src/ui/bugreport/**'],
      rules: rules(
        [...appGlobals, ...named('Nothing a screenshot captures may be sent or stored.', 'console', 'localStorage', 'sessionStorage')],
        [...appProperties, httpCall, socketCall, { property: 'upload', message: 'A screenshot is never uploaded.' }],
        [requestImport, { group: ['**/api/**'], message: 'A screenshot is never sent anywhere.' }],
      ),
    },
    // The three platform files that hold a capture or read the page for a report.
    // One override, the recordingDevice set plus what it lacks: the `**/api/**`
    // module ban, sendBeacon, console and the stores.
    {
      files: [
        '**/src/ui/platform/screenshotDevice.ts',
        '**/src/ui/platform/displayCapture.ts',
        '**/src/ui/platform/pageFacts.ts',
      ],
      rules: rules(
        [...named(noPolling, 'setInterval', 'fetch', 'XMLHttpRequest', 'WebSocket', 'EventSource', 'localStorage', 'sessionStorage'), ...named('Nothing a capture holds may be logged.', 'console')],
        [...onGlobals(noPolling, 'setInterval'), ...appProperties.filter((p) => !/fetch|WebSocket|XMLHttpRequest|EventSource/.test(p.property)),
          ...onGlobals('The captured stream is never uploaded.', 'fetch', 'XMLHttpRequest', 'WebSocket', 'EventSource'),
          { property: 'sendBeacon', message: 'The captured stream is never uploaded.' },
          { property: 'upload', message: 'A screenshot is never uploaded.' },
          ...onGlobals(viaPorts, 'localStorage', 'sessionStorage')],
        [{ group: ['**/api/**'], message: 'These files hold a capture and never call the api.' }],
      ),
    },
    { files: ['**/src/core/api/**'], rules: rules(coreGlobals, [...coreProperties, socketCall], [coreImports]) },
    { files: ['**/src/core/connection/**'], rules: rules(coreGlobals, [...coreProperties, httpCall], [coreImports, requestImport]) },
    // Tests may drive fakes directly (ports.http), but never wait out real time.
    { files: [...tests('src/app'), ...tests('src/ui')], rules: { ...rules(appGlobals, testProperties(appProperties)), 'seal/no-fixed-wait': 'error' } },
    { files: tests('src/core'), rules: { ...rules(coreGlobals.filter((g) => g.name !== 'setTimeout'), testProperties(coreProperties), [coreImports]), 'seal/no-fixed-wait': 'error' } },
    // Playwright fixtures take `({}, testInfo)`.
    { files: ['**/e2e/**/*.spec.ts', '**/e2e/**/*.visual.ts'], rules: { 'seal/no-fixed-wait': 'error', 'no-empty-pattern': 'off' } },

    // Known findings in today's code, each to be fixed by moving it, not by
    // widening a rule. Listed by exact file so nothing new joins them.
    // Requests made outside core/api:
    { files: ['src/core/sessions/status.ts', 'src/core/transcript/load.ts'], rules: rules(coreGlobals, [...coreProperties, httpCall, socketCall], [coreImports]) },
    // A click caught on a container for the real controls inside it (backdrop, list delegation):
    { files: ['src/ui/shell/SessionRail.tsx', 'src/ui/settings/steps.tsx'], rules: { 'jsx-a11y/no-static-element-interactions': 'off', 'jsx-a11y/no-noninteractive-element-interactions': 'off', 'jsx-a11y/click-events-have-key-events': 'off' } },
    // Strips control characters from a link on purpose.
    { files: ['src/core/markdown/parse.ts'], rules: { 'no-control-regex': 'off' } },
  ],
})
