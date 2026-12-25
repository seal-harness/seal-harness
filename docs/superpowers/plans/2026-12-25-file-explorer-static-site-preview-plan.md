# Static site preview in the file explorer — Implementation Plan (minimal)

**Design**: `docs/superpowers/specs/2026-12-23-file-explorer-static-site-preview-design.md` (APPROVED, design gate round 4)
**Requirements**: `docs/superpowers/requirements/2026-12-22-file-explorer-static-site-preview-requirements.md`
**Amendments**: `2026-12-22-file-explorer-static-site-preview-requirements-amendments.md` **A1–A5**
**Branch**: `web/static-site-preview`
**Date**: 2026-12-25
**Plan Review Gate**: **APPROVED** at round 2 (Feasibility PASS, Completeness
PASS, Scope PASS). Round 1 was FAIL/FAIL/PASS; see "Gate status" at the end

Method: strict TDD per unit. Each unit's RED test is written and **run against
the pre-unit tree, with the recorded failure in the commit message**, before its
implementation. A unit's commit is green: any unit that widens a signature also
updates every call site in the same commit (the repo builds with `-Werror`, the
frontend with `tsc`).

## Starting facts, verified against the tree

| Fact | Evidence |
|---|---|
| `RouteSeg = Lit \| Cap` derives `Eq`; `shadows` is length-exact | `DispatchRoutes.hs:50-53`, `:237-246` |
| both `RouteSeg` renderers are partial matches | `renderDispatchRoute` `:199-204`, `renderMethodAndPath` `:208-212` |
| `knownUndeclared` is test-side | `test/Seal/Gateway/DispatchRoutesSpec.hs:134` |
| the file arms sit at `:1194-1210`, `["api","files","site"]` free | `API.hs:1194-1210` |
| `checkBlockedPath` answers `Maybe Response` and honours the workdirs exemption (`unlessBlocked` wraps it with a 403 JSON, so the handler calls `checkBlockedPath`) | `API.hs:4933-4934`, `:4952-4953`, `:4960-4965` |
| `streamPreview` returns before its first read at `total = 0` | `API.hs:4730-4746` |
| `feStatFile` / `feReadRange` / `feCanonicalize` exist on all the arms (fail-closed, local, remote) | `src/Seal/Tools/Exec/FileExplorer.hs:139-146`, `:231-233` (fail-closed), `:251-253` (local), `:534-536` (remote). No handle change is needed, so the remote arm is not touched |
| `listingEntryLimit = 10000`; `truncated` is on the client listing | `src/Seal/Tools/Exec/FileExplorer.hs:161`; `frontend/src/core/files/browser.ts:26` |
| `gatewayFeatures` is a literal list; the 6 specs compare to it or `shouldContain` | `Stream.hs:659-660` |
| `useFeature`, `problemOf`'s `off` (403 `file explorer disabled`), the `opener` focus pattern | `bind/live.tsx:19`; `problem.ts:16-17`; `FilesPage.tsx:53-60` |
| `.files-warning` + `role="status"` markup; `EditorEmpty`; the `--text/--surface/--muted` tokens | `FolderColumn.tsx:123`; `states.tsx:83`; `seal.css:8-21` |
| `.editor-body` is `position: relative`; the slim step hides `.list` | `seal.css:236`; `app.css:27` |
| `readFileSync` source-level assertion precedent | `styles/tokens.test.ts:1,29` |
| `frontend/e2e/gateway.ts` exists (6.9 KB); no `file_explorer_enabled` option yet | `ls`, `rg` |
| no `SitePreview`, `siteRelPath`, `handleSiteFile` exists yet | `rg` |

## File-scope discipline

| Unit | Files (only these) |
|---|---|
| U1 | `src/Seal/Gateway/SitePreview.hs` (new), `test/Seal/Gateway/SitePreviewSpec.hs` (new), `seal-harness.cabal`, `test/Main.hs` |
| U2 | `src/Seal/Gateway/SitePreview.hs`, `src/Seal/Gateway/API.hs`, `src/Seal/Gateway/DispatchRoutes.hs`, `src/Seal/Gateway/Stream.hs`, `test/Seal/Gateway/ApiFilesSiteSpec.hs` (new), `test/Seal/Gateway/DispatchRoutesSpec.hs`, `test/Seal/Gateway/StreamSpec.hs`, `seal-harness.cabal`, `test/Main.hs` |
| U3 | `frontend/src/core/files/site.ts` (new), `frontend/src/core/files/site.test.ts` (new), `frontend/src/ui/files/SitePreview.tsx` (new), `frontend/src/ui/files/SitePreview.test.tsx` (new), `frontend/src/ui/files/FolderColumn.tsx`, `frontend/src/ui/files/FilesPage.tsx`, `frontend/src/ui/files/FilesPage.test.tsx`, `frontend/src/styles/app.css` |
| U4 | `frontend/e2e/44-site-preview.spec.ts` (new), `frontend/e2e/gateway.ts` |
| U5 | none (a human run) |

`seal-harness.cabal` and `test/Main.hs` are merge hotspots: keep edits minimal
(AGENTS.md). No `ApiDeps` field, no `SealRoute` constructor, no route-count
change, no `FileExplorerHandle`/`FileExplorerErr` change.

## U1 — the pure rules (`Seal.Gateway.SitePreview`)

Depends on: none. File scope: the new module + its spec + the cabal wiring.

**RED (write first, run, record the failure)**
- `SitePreviewSpec`:
  - the root segment arrives **percent-decoded** (`%2Fsrv%2Fwww` → `/srv/www`):
    a case asserts the server's first segment is decoded before use;
  - `siteRelPath`: accepts `["a","b"]` → `Right`; rejects any segment containing
    `/` (`"sub/.env"`) or `\`; rejects a control char; rejects `".."`; drops
    `"."` and `""`; rejects every `blockedNames` entry (`Path.hs:53-54`);
  - `siteMediaTypeFor`: `"a.CSS"` → `Just "text/css"` (case-insensitive);
    `"x.js"`, `"x.mjs"`, `"x.woff2"` → `Nothing` (A1 — no script, no fonts);
    `"x.unknown"` → `Nothing`; every name in the closed table maps;
  - `sitePreviewCsp`: the **full token list** — `sandbox allow-same-origin`,
    NO `allow-scripts`, `default-src 'none'`, `style-src 'self'
    'unsafe-inline'`, `img-src 'self'`, `form-action 'none'`, `base-uri 'none'`;
  - `siteMessageCsp`: the full list, `default-src 'none'`, `style-src 'unsafe-inline'`;
  - `escapeHtml`: `&` replaced **first**, then `< > " '`;
  - `siteMessagePage`: contains the escaped root and path as **element text**,
    not in an attribute; a `%3Cscript%3E` path is escaped; `nosniff`;
- Run `make test`, record the failure, commit the RED test with that message.

**Change**
- New module: `siteRelPath`, `siteMediaTypeFor`, `sitePreviewCsp`,
  `siteMessageCsp`, `escapeHtml`, `siteMessagePage`, and a `SitePathErr` type.
  Pure, no IO.
- Add to `seal-harness.cabal` (library `exposed-modules:` beside
  `Seal.Gateway.MediaType` at `:315`; test suite `other-modules:` beside
  `Seal.Gateway.MediaTypeSpec` at `:599`) and `test/Main.hs` (import +
  `SitePreviewSpec.spec`).

**DoD**
- [ ] RED tests failed before the change
- [ ] `make build` clean; `make test` green; `make lint` no hints

## U2 — the route

Depends on: U1. File scope: see the table.

**RED**
- `DispatchRoutesSpec`: (a) `Rest` is the last segment of any arm that has it;
  (b) a `Rest`-ended arm **shadows** a later longer literal arm of the same
  method; (c) a later **3-segment** arm is **not** reported shadowed;
  (d) `["api","files","site",Cap]` (4 segments) matches the arm.
- `ApiFilesSiteSpec` (new, a temp site built like `ApiFilesSpec`'s helper):
  - a served `index.html` → 200, `Content-Type: text/html; charset=utf-8`,
    `nosniff`, `no-store`, `Referrer-Policy: no-referrer`, `Content-Length`,
    the CSP literal (full-token list), **no `Content-Disposition`**;
  - `about` → 301 with `Location:` ending `/about/`; `about/` → 200 serving
    `about/index.html`; the **bare root** → 301 to `<root>/`;
  - a **0-byte** `.css` → 200 with `Content-Length: 0` (not an error);
  - an **in-root symlink** and an **escaping symlink** → the 404 message page
    (Done-when 4);
  - a **blocked name** (`..env`) → the message page; a missing file → the
    message page; **an unknown extension** → `application/octet-stream` + `nosniff`;
  - a **site under the workdirs root** serves (the `checkBlockedPath` exemption);
  - explorer disabled → 403 JSON; an `.svg` carries the CSP too;
  - the message page: escaped, `siteMessageCsp`, no bridge.
- `StreamSpec`: `gatewayFeatures \`shouldContain\` ["site-preview"]`.

**Change**
1. **The dispatcher arm, in `API.hs` beside the other `["api","files",…]` arms
   (`:1194-1210`)** — the `case` over `(requestMethod, pathInfo)` gains
   `(m', "api" : "files" : "site" : root : rest) | m' == methodGet -> respond
   =<< handleSiteFile deps req root rest`, **after** the literal file arms and
   before the catch-all (a cons-pattern arm; `RouteSeg`/`dispatchRoutes` in
   `DispatchRoutes.hs` is only the declarative table, so without this arm the
   handler is dead code). It captures `≥ 2` segments after `"site"` — the root
   plus zero or more rel, matching `Rest`'s zero-or-more.
2. `handleSiteFile` in `API.hs` (the §2.2 flow, in this order):
   `adFileExplorerEnabled` → 403 JSON; the directory rule — trailing `""` →
   append `index.html`; else `siteRelPath` → the read → `FeIsDirectory` → 301 to
   the same URL plus `/`; the **bare root** (no segments) → **301 to `<root>/`**;
   then `feCanonicalize` the candidate, require **equality** with an
   **already-canonicalised `root`** (canonicalise the root once at the top —
   `/tmp` and `/var` are symlinks on macOS, so a raw `root </> rel` never
   equals the canonical candidate; the `isUnderWorkdirsRoot` idiom does the
   same, `API.hs:4960-4965`) and **under-root**; then `checkBlockedPath deps
   path` — **call `checkBlockedPath`, not `unlessBlocked`**: `unlessBlocked`
   answers a 403 JSON `blocked_path` (`API.hs:4952-4953`), while Done-when 4
   says "never a raw error body", so the handler maps that `Just _` response
   to **`siteMessagePage` (404)** itself. Same check, same exemption
   (`isUnderWorkdirsRoot`), the message page on top.
   Then `feStatFile` for the size; `feReadRange` in `adDownloadChunkBytes`
   chunks via the `streamPreview` shape (`API.hs:4730-4746`) — **no ceiling,
   no buffering**; the §2.4 header list (including `Referrer-Policy:
   no-referrer`) on **every** response; every refusal → `siteMessagePage`.
3. `DispatchRoutes.hs`: add `| Rest` to `RouteSeg`; the `shadows` rule
   (`Rest` zero-or-more: `length cand >= length pat - 1 && and (zipWith accepts
   (init pat) cand)`; the reverse case `length cand <= length pat` and
   pointwise `accepts`); `accepts Rest _ = True`; the arm in **both** renderers
   (`:199-204`, `:208-212`); the row `rt "GET" [Lit "api", Lit "files", Lit
   "site", Cap, Rest]` after the literal `["api","files",…]` arms; the
   `knownUndeclared` row in `test/Seal/Gateway/DispatchRoutesSpec.hs:134-135`.
4. `Stream.hs:659-660`: `gatewayFeatures` gains `"site-preview"` (the version
   gate). No other spec changes — they compare to the list or `shouldContain`.

**DoD**
- [ ] every RED test failed before the change
- [ ] `make check` green; no new `ApiDeps` field, no `SealRoute` constructor

## U3 — the frontend

Depends on: U2. File scope: see the table.

**RED**
- `core/files/site.test.ts`: `siteUrl(root, rel)` — **the root is ONE segment,
  percent-encoded whole** (`%2Fsrv%2Fwww`, never `%2Fsrv%2Fwww` split on `/`):
  a test asserts `siteUrl('/srv/www', 'style.css')` contains `%2Fsrv%2Fwww/`,
  because a split root breaks base-URL resolution for every asset; per-segment
  encoding of `rel` after it;
  `SiteState` transitions (`idle` → `previewing` | `no-index`;
  `previewing` | `no-index` → `idle` on Done / folder change / unmount); the
  no-index rule (an `index.html` entry present → `previewing`; absent and
  `truncated` → let the server answer: the frame opens at
  `siteUrl(root, 'index.html')` and the server answers the page or the 404
  message page — **not** the no-index literal, which needs a listing to
  know. So the truncated branch can show the "isn't part of" wording where a
  complete listing would say "No index.html in `<root>`."; a >10000-entry
  folder is the only way to reach it, and it is noted in the design §3.
- `ui/files/SitePreview.test.tsx`: **the iframe's `sandbox="allow-same-origin"`
  attribute**, asserted by `readFileSync` of `SitePreview.tsx` (the
  `styles/tokens.test.ts:1,29` precedent); the header (root, Done); the
  `.files-warning` strip `aria-hidden="true"` in wide and announced in slim;
  the `no-index` case renders the literal two lines and **no frame**.
- `FilesPage.test.tsx` (**wrap all 5 renders in `LiveProvider`** — the page will
  call `useFeature('site-preview')`, and `useLive()` throws outside the
  provider, `bind/live.tsx:12-15`): the control hidden when the listing failed
  `off`, hidden while the first listing loads, shown otherwise; the preview
  above the file while open; Done restores the file; a folder change closes it.

**Change**
1. `core/files/site.ts`: `siteUrl(root, rel)`; the state type and the
   transitions; **the frame opens at `siteUrl(root, 'index.html')`** on the
   first press, not the bare root.
2. `ui/files/SitePreview.tsx`: the header
   (`<div class="page-head site-preview-head">`, `h2.t-head.wrap`
   `tabIndex={-1}`, **Done**), the warning strip, the iframe
   `<iframe class="site-frame" title="Preview of <root>"
   sandbox="allow-same-origin" src={…} />`; no Back, no listener, no overlay.
3. `ui/files/FolderColumn.tsx`: the **Preview site** `btn btn-sm` left of
   Refresh when `onPreview` is passed — rendered or omitted, never disabled.
4. `ui/files/FilesPage.tsx`: `onPreview` only when
   `useFeature('site-preview')` and the folder is not `failed` and the first
   listing loaded; `<SitePreview>` above `file`; the slim step
   `… : (file || site.phase !== 'idle') ? 'editor' : 'list'`; focus: open →
   the pane `h2`, Done → the button via the `opener` capture (`:53-59`); a
   folder change / unmount closes the preview.
5. `styles/app.css`: the `.site-preview` block — `padding: 0; gap: 0;
   overflow: hidden`; the `.site-frame` fill rule (`flex: 1 1 auto; width: 100%;
   min-height: 0; border: 0`); `.is-slim` sizing.

**DoD**
- [ ] every RED test failed before the change
- [ ] `npm test` green (oxlint + vitest); `make check` green
- [ ] `seal.css` untouched; `FileView.tsx` untouched

## U4 — the end-to-end test

Depends on: U3. File scope: the new e2e spec + `gateway.ts`.

**Change**
- `frontend/e2e/44-site-preview.spec.ts`: a real gateway, a temp site
  (`index.html`, a stylesheet, an image, an `about/` page, a no-index folder, a
  symlink, a blocked-name link, an unknown-extension file, a page with a
  `<script>`); assert: the opening page renders and **its stylesheet loaded**
  (the computed colour); a relative link navigates the pane; `about` → 301 →
  `about/` → `about/index.html`; **in-page anchors**; **Done** restores the
  pane; a **`../x.html`** link and a **blocked-name** link show the message
  naming the path; a **folder with no `index.html`** shows the message;
  **no script ran** (`document.title` unchanged); a **link to another gateway
  URL navigates the pane** (the stated limitation); **Refresh** after the file
  changed on disk shows the new content; **`file_explorer_enabled = false`** →
  the control is absent.
- `frontend/e2e/gateway.ts`: a `file_explorer_enabled` option for the
  control-absent case.

**DoD**
- [ ] `make e2e` green for this spec

## U5 — the human remote run (Done-when 9)

Depends on: U4. No code.

**Verification (the checkable artefact — the PR body is the record)**

```
Remote machine: <host, OS>   Site: <path or URL>   Command: make serve
1 render index.html + css/images (relative URLs) — seen: …
2 relative link; about and about/ → index.html; anchors — seen: …
3 Done closes it and restores the pane — seen: …
4 ../, blocked, symlink, missing → Seal's message — seen: …
5 no script runs; nothing outside the folder loads — seen: …
6 no index.html → message — seen: …
7 explorer disabled → control absent — seen: …
8 remote over SSH, nothing listening — seen: …
```

**DoD**
- [ ] that table is in the PR body, every row filled, none saying "looks fine"
- [ ] the remote machine's OS is recorded (the remote arm branches GNU vs BSD `stat`)
- [ ] the site used is a real static site, not a fixture
- [ ] any row that could not be run says "not run", not implied
- [ ] `make check` is green on the pushed commit

## Done-when → plan item

| Requirement (Done when, as amended) | Covered by |
|---|---|
| 1 `index.html` renders, relative stylesheets/images work (no script, no fonts; root-absolute URLs not resolved) | U1 (`siteMediaTypeFor`, CSP), U2 (the directory rule, the bare-root 301), U3 (`siteUrl(root,'index.html')`), U4 (computed style) |
| 2 relative link; `about`/`about/` → `about/index.html`; anchors | U2 (301 + trailing-`""`), U3, U4 |
| 3 **Done** closes it and restores the pane | U3 (`previewing` / `no-index` → `idle`), U4 |
| 4 `../`, blocked, symlink, missing → Seal's message | U1 (`siteRelPath`), U2 (`feCanonicalize` equality, `checkBlockedPath` → message page), U4 |
| 5 no cookies/stored data, cannot act as the operator | U1 (CSP literal), U2 (CSP on every response), U3 (`sandbox` attribute), U4 (no script ran) |
| 6 no `index.html` → message | U3 (the no-index rule), U4 |
| 7 explorer disabled → control absent | U2 (`adFileExplorerEnabled` → 403), U3 (`useFeature` + `failed`), U4 (`gateway.ts` option) |
| 8 remote over SSH, nothing listening | U2 (reuses `feReadRange`/`feCanonicalize`), U5 |
| 9 `make check` green + a person ran it on a remote machine | U1–U4 + U5 + the PR body |

## Verification

- `make check` (build + test + lint + frontend unit + lint) after every unit
- `make e2e` in U4
- **manual (Done-when 9)**: U5, recorded in the PR body

## Rollback

Single revert of the unit commits (U1→U4 in reverse). No persisted format
changes: the new route is additive, `gatewayFeatures` is a capability list an
older frontend ignores, and the `Rest` `RouteSeg` constructor is internal. A
revert needs no data migration.

## Gate status

Plan Review Gate: **APPROVED — round 2** (Feasibility PASS, Completeness PASS,
Scope PASS). Round 1: Feasibility FAIL, Completeness FAIL, Scope PASS.

| # | Finding | Reviewer | Where fixed |
| --- | --- | --- | --- |
| 1 | The route was never wired: the plan named the `dispatchRoutes` table row but not the `dispatchApi` **case arm**, so `handleSiteFile` would be dead code and the e2e could not pass | Completeness | U2 change 1: the cons-pattern arm `(m', "api":"files":"site":root:rest)` in `API.hs`, after the literal file arms |
| 2 | `unlessBlocked` answers a 403 JSON `blocked_path`, against "every refusal → `siteMessagePage`" | Completeness | U2 change 2: call `checkBlockedPath` and map its `Just _` to the message page |
| 3 | The root's canonicalisation was unstated — a symlinked root (`/tmp` on macOS) makes the equality check fail on every request | Completeness | U2 change 2: canonicalise the root once at the top (`isUnderWorkdirsRoot` idiom) |
| 4 | `siteUrl`'s root encoding was unpinned — the root must be **one** percent-encoded segment, or base-URL resolution breaks | Completeness | U3 RED: a case asserting `%2Fsrv%2Fwww/`; U1 RED: the server decodes that first segment |
| 5 | `FileExplorer.hs` cited without its directory; "three arms" omits the remote one | Feasibility | facts table: `src/Seal/Tools/Exec/FileExplorer.hs`, and the four arm sites named (no handle change, so remote untouched) |
| 6 | The truncated-listing branch's wording differs from the no-index literal | Scope (non-blocking) | U3 note + design §3: stated |
| — | Five "wrong line number" claims (`API.hs:1194-1210`, `:4952-4953`, `:4960-4965`, `:4730-4746`, `DispatchRoutesSpec.hs:134`) | Feasibility | **rebutted, verified correct**: `1194`, `1197`…`1210` are the file arms; `unlessBlocked` is `4952-4953`; `isUnderWorkdirsRoot` `4960`; `streamPreview` `4730`; `knownUndeclared` `134` |

**Round 1 counts:** IN SCOPE 5 (blocking 4), non-blocking 1; rebutted 1
(Feasibility's line numbers).

### Round 2 — all three PASS

The three fresh reviewers confirmed the round-1 fixes against source and found
no blockers. One stale word was left in a table row after round 1: the design
still said `unlessBlocked` where the plan (correctly) said `checkBlockedPath`;
both now say `checkBlockedPath` and map its response to the message page.

One non-blocking observation, recorded: the `Rest` `RouteSeg` constructor plus
the `shadows` change plus two renderer edits is the one piece of shared-router
churn, and `knownUndeclared` alone would not cover it — but `dispatchRoutes`
*is* the checked table (a row there without the `Rest` constructor could not
describe a variable-length arm), so both rows are needed. Kept.
