# Remove the old web UI (`?ui=old`)

**Status:** draft — pending Plan Review Gate
**Scope owner:** frozen at operator approval (see "Frozen scope")

## Frozen scope

The web UI is one app. `?ui=new` and `?ui=old` stop being meaningful; `/` and
every deep link open the new app.

1. **No redirect, no migration.** A stored `seal.ui` value or a `?ui=old`
   bookmark is ignored; the gateway's SPA fallback serves the new app for any
   path it does not recognise. No compatibility shim.
2. **Source deletion only.** `tailwindcss`, `postcss`, `autoprefixer` and their
   two config files become unused but stay, removed in a follow-up that
   regenerates `npmDepsHash` and verifies it with a real Nix build.
3. `src/proto/scroll/` and `src/test/` are **kept**: they are new-app test
   infrastructure, not old-app code.

**What this buys:** 124 files and ~47,900 lines of application code, plus 47
test files / 21,127 lines (1,168 test cases) that leave the vitest `old`
project. `docs/ci-test-time-audit-2026-12-06.md` measured the same set at "45
test files / ~19.9k lines" and flagged it as recoverable CI time once the
retirement was real. It is now.

## Evidence the trees are separate

- Reachability from `src/app/main.tsx` over all 590 `.ts`/`.tsx` files under
  `src/` reaches **zero** files in `components/`, `hooks/`, `lib/`, `types/`,
  `App.tsx` or `main.tsx`.
- Of the 127 `core/` modules the new app reaches, **none** is reachable only
  from the old app: `core/` is shared ground, not old-app code.
- `chooseUi` is reachable only from `boot.ts`, so the new app never consults it.
- Grepping every source file *outside* the deletion set for imports of
  `components/`, `hooks/`, `lib/` or `types/` returns zero matches.

## Work units

### WU1 — Delete the old app tree

Delete 124 files (112 under the directories, 7 loose, 5 unused assets):

| Path | Files | Lines |
|---|---|---|
| `frontend/src/components/` | 63 | 28,856 |
| `frontend/src/hooks/` | 15 | 8,588 |
| `frontend/src/lib/` | 31 | 5,545 |
| `frontend/src/__tests__/` | 2 | 1,250 |
| `frontend/src/App.tsx` | 1 | 1,207 |
| `frontend/src/App.css` | 1 | 1,190 |
| `frontend/src/types.ts` | 1 | 753 |
| `frontend/src/types/` | 1 | 364 |
| `frontend/design-tokens.css` | 1 | 96 |
| `frontend/src/main.tsx` | 1 | 20 |
| `frontend/src/chooseUi.ts` | 1 | 11 |
| `frontend/src/chooseUi.test.ts` | 1 | 18 |
| `frontend/assets/` | 5 | 0 (binary/svg) |

`design-tokens.css` goes because its only importer is `App.css`.

`frontend/assets/` goes because every reference is from the old app:
`SealLogo.png` from `components/TopBar.tsx:2` and
`components/setup/SetupGate.tsx:2`; `ollama-icon.svg` and
`openrouter-icon.svg` from `components/ActiveTabs.tsx:10-11`.
`logo.svg` and `logo-bordered.svg` have **no code reference at all**, and the
`logo.svg` matches in
`ui/files/FileView.test.tsx` are a file *name* in fixture data, not this file.
The new app's logo lives in `src/ui/kit/logo-{light,dark}.svg` and is
unaffected. Verify by deleting and running the build: Vite fails loudly on a
missing import.

### WU2 — `json-tree`: nothing to do (investigated, withdrawn)

An earlier draft called `.json-tree` a leak that had to be moved into
`app.css`, then a second draft proposed deleting the class name from
`JsonTree.tsx`. **Both were wrong and this work unit is withdrawn as scope
creep** — a review correctly pointed out that it is cosmetic cleanup the
deletion does not require, and that it would drag a brand-new test file in.

Facts, recorded so nobody re-opens it: `.json-tree` is defined only in
`src/App.css`, which the new app never imports, so the class matches nothing
either before or after deletion — it is exactly as inert once `App.css` is
gone. Its declarations use `var(--font-mono)`, `var(--text-xs)` and
`var(--text-primary)`, all defined only in `design-tokens.css`, so porting the
rule across would reference three undefined variables and render *worse*. The
visible result comes from `.seal .mono` (`styles/seal.css:57`) plus the inline
styles already on `JsonTree`'s spans.

**No file changes. No test.** If the stale class name is worth tidying, it is a
separate change with its own justification.

### WU3 — Simplify the entry module

`frontend/src/boot.ts` becomes: theme from `localStorage` before first paint
(keep — it stops a light flash), then `import('./app/main')`. Drop `chooseUi`,
the `seal.ui` key, and the `?ui` parsing. `index.html` keeps pointing at
`/src/boot.ts`.

**No test.** An earlier draft asked for a `boot` test; a review correctly
flagged it as the same creep withdrawn from WU2, and pointed out it would never
run — no vitest project's include globs match `src/boot.test.ts`. `boot.ts` is
11 lines of straight-line code whose behaviour the e2e suite exercises on every
page load (and `npm run test:e2e` would fail loudly if it loaded the wrong
module). So: no test file. `chooseUi.test.ts` goes with WU1.

### WU4 — Drop the old vitest project and its wiring

- `vitest.config.ts`: delete the `old` project; `projects` becomes
  `wantsBrowser ? [core, ui, browser] : [core, ui]`. Remove
  `src/chooseUi.test.ts` from the `ui` include list.
- `package.json`: `test` drops `--project old`. `coverage` is already
  `--project core --project ui` — unchanged.
- `oxlint.config.ts`: the `coreImports` deny-list names `**/components/**`,
  `**/hooks/**`, `**/lib/**`, `**/types`, `**/App`, `**/boot`, `**/chooseUi`,
  `**/main`.

  **Leave `coreImports` alone.** A review checked this: `no-restricted-imports`
  matches import *specifiers*, not files on disk, so `**/components/**` and the
  rest keep firing on the fixture imports in
  `lint-fixtures/src/core/purity.ts:5-7` even after those directories are gone.
  The earlier draft's plan to "shrink the list to modules that survive" was
  wrong *and actively harmful*: dropping `react-dom` / `react-dom/**` would
  stop `purity.ts:2` (`import { createRoot } from 'react-dom/client'`) firing,
  because the original list names `'react'`, `'react/**'`, `'react-dom'` and
  `'react-dom/**'` separately and `'react'` never matches `react-dom/client`.
  `scripts/lint/selftest.mjs` would then exit 1 and fail `npm test`.

  So: do not edit `oxlint.config.ts`, and do not edit `purity.ts`. If the
  deleted-tree globs are later felt to be stale documentation, removing them is
  a separate change that must keep every `// expect:` mark in the fixture firing.

**Risk:** `scripts/lint/selftest.mjs` fails the whole `npm test` if an expected
error stops firing. Verify with `npm run lint`, not just tsc — and note the
safe action above is *no change at all*.

### WU5 — Sweep `?ui=new` out of the tests and docs

- 309 occurrences across 42 e2e specs, `e2e/visual/scene-list.ts`,
  `e2e/sameFacts.ts`, `e2e/fixtures.ts`, `src/core/routes.test.ts` and
  `src/core/transcript/audit.test.ts`.
- Mechanical shape: `?ui=new` → nothing; `?ui=new&` → `?`; a bare leading `?`
  left behind → removed.

**Hazard — do not delete query-preservation coverage.** In
`src/core/routes.test.ts` the `normalAddress` cases pass `?ui=new` to prove
that *unknown query words are preserved*. Those cases exercise surviving code
(`normalAddress`), so each assertion must be kept and re-pointed at a live
query word (e.g. `?x=1` → `/files?x=1&path=…`), not deleted along with the
parameter. Same for `parse('/files', '?ui=new&path=/srv')`: re-point, don't
drop. Deleting them would remove real coverage of code that stays.

- `e2e/27-harness.spec.ts`, `14-files.spec.ts`, `41-links.spec.ts` assert
  `toHaveURL(/…\?ui=new$/)`; their regexes simplify.
- `e2e/visual/scene-list.ts` scene paths lose the param; references unaffected.

**Visual-check trap.** `npm run test:visual` serves the same built app and
renders the same scenes, so screenshots should be pixel-identical after the
param goes — the query string is not part of the page. But the run rewrites
`e2e/visual/differences.md`, which is tracked, and CI fails on
`git diff --exit-code -- frontend/e2e/visual/differences.md`. So the sweep must
re-run `npm run test:visual` and commit the rewritten file if its bytes move at
all. If any *screenshot* changes, that is a real regression to investigate, not
something to re-approve.

### WU6 — Remove what only existed for the old app

- **`e2e/02-capstone.spec.ts` deleted.** It drives the old app only ("Active
  Tabs", "New tab", "Start a new tab"). Every behaviour it covers has a
  dedicated new-app spec (`03-new-app`, `22-composer`, `13-fork`,
  `23-new-session`); rewriting it would duplicate them.
- **`e2e/fixtures.ts` `setUp()`**: drop the trailing `page.goto('/?ui=old')` and
  its `getByText('Active Tabs')` wait. Keep the rest of the flow.
- **`src/core/routes.ts`**: delete `currentAppSession()` — it returns a
  `?ui=old` URL and has no production caller (only `routes.test.ts`).
- **`src/core/routes.ts` `OLD_SECTIONS`**: keep. It maps today's bare paths
  (`/agents`, `/skills`, `/cron`, …) to new routes, so old bookmarks still land
  somewhere; `04-settings.spec.ts` asserts `/agents` and `/cron` resolve.
- **README.md:394** and the `?ui=old` sentence in
  `docs/ci-test-time-audit-2026-12-06.md` — one line each.

**`AGENTS.md` — the most important doc edit.** Lines 176-177 ("The new web app
… is served at `?ui=new`; the previous app (`frontend/src/components`, `hooks`,
`lib`) stays at `?ui=old`") and 271-272 ("The previous app … is only kept
running at `?ui=old`; new work never goes there") must be rewritten to describe
one app. This file is the instruction set every agent in this repo loads, so
leaving it stale would tell future agents to keep working on a deleted app.

Also on line 174: "React 19 + TS + Vite + Tailwind". `App.css` is the only
consumer of Tailwind's `@tailwind` directives, so after this change the
frontend no longer uses Tailwind at all. Drop "+ Tailwind" from that line and
say the UI is plain CSS over `styles/seal.css` + `styles/app.css`. The npm
*dependencies* stay (out of scope, see below) — but the guide must not claim a
toolchain the code no longer uses.

- **`src/core/routes.ts` stale comments.** Lines 17 ("Today's app's address of
  an open tab"), 26, 58 ("as today's app does"), 106 and 131 ("Other query
  words (like `ui`) stay") all describe a deleted app. Refresh the wording and
  keep the behaviour; line 149's comment goes with `currentAppSession`.

- **Do NOT edit** `docs/superpowers/requirements/2026-12-06-session-status-requirements.md`.
  It mentions `?ui=old` at line 171, but it is a *frozen, operator-approved
  requirements baseline* — a historical record of what was agreed on
  2026-12-06, not current documentation. Rewriting it would break the freeze
  rule (see the repo's workflow rules: a frozen baseline changes only by a
  scope-change request from the human).

**Why the CI audit *is* edited, when the baseline is not.** The two look alike
but are not the same kind of file. A requirements baseline records *what was
agreed*, so rewriting it falsifies a decision. The CI audit is a live
recommendation ("retire the `old` project with the old app", "~19.9k lines of
test to remove"), and this change *carries that recommendation out* — leaving it
open would make the document wrong about the state of CI. Dated plans, specs and
handoffs under `docs/plans/` and `docs/superpowers/` are records and are left
alone.

### WU7 — Prune `test-setup.ts`

The new `ui` project keeps `test-setup.ts` (jest-dom matchers are used 379
times in `src/ui`/`src/app`). Remove the parts only the old app needed: the
`scrollIntoView`/`scrollTo` stubs (no new-app test uses them) and the
`WebSocket` stub (the new app reaches the socket through `Ports`, and no ui test
constructs one). Keep the jest-dom import.

## Not in scope

Tailwind/PostCSS dependency removal, lockfile, `npmDepsHash` (operator choice 2).

## Verification

- `npm run lint` — proves the oxlint self-test still fires.
- `npx tsc -p .` — proves nothing still imports a deleted module.
- `npm test` — core + ui projects only.
- `npm run coverage` — the gate must still pass; the old app was never measured,
  so deleting it cannot lower the figures. Confirm rather than assume.
- `npm run test:browser` — `proto/scroll` and `Transcript.browser.test.tsx`
  survive and must still pass.
- `npm run test:visual` — commit `differences.md` if it moved; confirm the
  scenes in `approved.json` still pass unchanged.
- `make build` in `nix develop` — the embedded bundle must still build.
- `npm run test:e2e` — the sweep's real proof.
- Human run: `make serve`, load `/`, confirm the new app is what appears.
