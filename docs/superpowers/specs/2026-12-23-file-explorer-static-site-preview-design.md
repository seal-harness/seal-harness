# Static site preview in the file explorer — Design (post-amendment, minimal)

**Branch**: `web/static-site-preview`
**Requirements**: `docs/superpowers/requirements/2026-12-22-file-explorer-static-site-preview-requirements.md`
**Amendments**: `2026-12-22-file-explorer-static-site-preview-requirements-amendments.md` **A1–A4** (approved 2026-12-23)
**Supersedes**: `2026-12-22-file-explorer-static-site-preview-design.md` (the pre-amendment design, approved at gate round 4)
**Status**: rewritten for A1–A4 — gate rounds outstanding.

A1 removed script, web fonts and the internet; A2 removed Back, the new-tab rule
and the bridge; A3 made `file_explorer_enabled` the gate; A4 stated the
root-absolute limitation. Most of the earlier design existed to make script
safe — an opaque-origin sandbox, a session-less capability URL, a token store,
a mint/delete route pair, log redaction, a bridge script, an HTML buffering
ceiling. All of that goes with the script.

## Verified premise (measured in a real browser, 2026-12-23 — not assumed)

A `sandbox`ed document (opaque origin) that requests its own stylesheet and
image sends those subresource requests **cross-site and with no cookie**
(`Sec-Fetch-Site: cross-site`, no `Cookie` header) — so the gateway answers 401
and the page has no styles and no images. The control (un-sandboxed) and
`sandbox allow-same-origin` both arrive `same-origin` **with the session
cookie**, and `sandbox allow-same-origin` (no `allow-scripts` token) still
blocks script, form submission, popups and top-level navigation.

Consequence: the preview response carries
`sandbox allow-same-origin; default-src 'none'; style-src 'self'; img-src 'self'; form-action 'none'; base-uri 'none'`.
It is same-origin so its own assets load, and scriptless so nothing can run.
`allow-same-origin` without `allow-scripts` cannot "remove its own sandbox":
removing a sandbox flag needs script.

## 1. Shape of the solution

- **One GET route, mounted at a path.** `GET /api/files/site/<root>/<rel…>`,
  where `<root>` is the previewed folder (percent-encoded) and `<rel…>` is the
  path inside it. A path (not a query parameter) is what makes relative URLs
  resolve: `style.css` in `/api/files/site/%2Fsrv%2Fwww/about/index.html`
  resolves to `/api/files/site/%2Fsrv%2Fwww/about/style.css`.
- **Session-authenticated like every other file route.** No capability URL, no
  token, no access-control arm: the preview's requests are ordinary
  session-carrying `/api/files/*` requests (A1 §4).
- **The served document is scriptless.** One CSP literal, on every HTML
  response: `sandbox allow-same-origin; default-src 'none'; style-src 'self';
  img-src 'self'; form-action 'none'; base-uri 'none'`.
- **The pane is a plain iframe**, nothing else: no bridge, no message
  plumbing, no history.

## 2. Server

### 2.1 Pure rules (`Seal.Gateway.SitePreview`, no IO)

```haskell
-- Segments of a URL path under the site root. Rejects (Left) on:
--   any control character; any segment containing '/' or '\' (wai decodes
--   %2F into a segment, so "sub%2F.env" arrives as one segment "sub/.env");
--   any segment that is ".." (never collapsed — a climbing link is refused);
--   any blockedNames segment (Seal/Security/Path.hs:53-54).
-- "." is dropped. "" is dropped, EXCEPT a trailing "" — the caller consumes
-- that first as the directory marker (§2.3).
siteRelPath :: [Text] -> Either SitePathErr [Text]

-- Extension → Content-Type, CLOSED table, case-insensitive:
--   html htm              -> text/html
--   css                   -> text/css
--   txt                    -> text/plain
--   png jpg jpeg gif webp avif bmp ico  -> the existing inline image types
-- Nothing for everything else -> application/octet-stream + nosniff.
-- No js/mjs (nothing runs), no font types (A1). svg is in the image table:
-- the preview CSP (sandbox, no allow-scripts) is what makes it safe as a
-- document, so no separate svgHardeningCsp is needed here.
siteMediaTypeFor :: FilePath -> Maybe Text

-- The served-HTML CSP literal above. A test asserts the full token list.
sitePreviewCsp :: Text

-- The message page's CSP: default-src 'none'; style-src 'unsafe-inline'; sandbox
siteMessageCsp :: Text

-- HTML-escape for element content: '&' first, then < > " '.
escapeHtml :: Text -> Text
```

### 2.2 Confinement — reuse what exists

No new explorer method. `handleSiteFile` does what the other file routes do:

1. `adFileExplorerEnabled` is False → the same 403 JSON they return.
2. `siteRelPath` on the decoded segments → on `Left`, the message page
   (`This page isn't part of <root>: <path>`).
3. `feCanonicalize` the candidate; require it to **equal** `root </> rel` and
   to **lie under** `root` (the prefix test), then `blockedSegment` on it →
   any failure is the same message page. (This is how the existing routes
   confine a read — `validateFilePath` + `unlessBlocked` — with the extra
   requirement that the site root itself is not escaped.)
4. `feStatFile` for the size (`Content-Length`); `size == 0` → an empty 200
   (not the `FeIo "read past EOF"` the `feReadRange` idiom would return —
   `FileExplorer.hs:458-471`).
5. `feReadRange` in `adDownloadChunkBytes` chunks and stream (the
   `streamPreview` shape, `API.hs:4730-4746`). **No size ceiling** and no
   buffering: nothing is injected into the HTML any more.

A directory → `FeIsDirectory` → 301 to the same URL plus `/`, so `about` and
`about/` both show `about/index.html`.

### 2.3 The route

`GET /api/files/site/<root>/<rel…>`. The arm is variable-length, which
`RouteSeg` (`Lit | Cap`, length-exact `shadows` — `DispatchRoutes.hs:50-53`,
`:237-246`) cannot express: add one `Rest` constructor (matches one or more
remaining segments, must be last), teach `accepts`/`shadows` the pointwise
`accepts` rule, and add the arm to **both** renderers
(`renderDispatchRoute` `:199-204`, `renderMethodAndPath` `:208-212`). The arm
goes into `dispatchRoutes` after the literal `["api","files",…]` arms and into
the test-side `knownUndeclared` (`test/Seal/Gateway/DispatchRoutesSpec.hs:134`).
No `SealRoute` constructor, no OpenAPI entry, no route-count change: the
arm is one `knownUndeclared` row.

### 2.4 Response headers (this handler only)

`Content-Type` (table, else `application/octet-stream`), `X-Content-Type-Options:
nosniff`, `Cache-Control: no-store`, `Content-Security-Policy: <sitePreviewCsp>`,
`Content-Length`. No `Content-Disposition`.

The **message page** is a small self-contained document:
`siteMessagePage :: Text -> Text -> ByteString` (root, path — both
HTML-escaped, element text only), `Content-Type: text/html; charset=utf-8`,
`siteMessageCsp`, `nosniff`, `no-store`. Copy:
`This page isn't part of <root>: <path>`.

## 3. Frontend

- `core/files/site.ts`: `siteUrl(root, rel)` — the one place a site URL is
  built (per-segment `encodeURIComponent`); a `SiteState` of `idle` /
  `ready` / `failed` (a `no-index` folder is detected from the listing the
  page already has — no mint round trip, no `site_no_index` code).
- `ui/files/SitePreview.tsx`: the header (`<div class="page-head
  site-preview-head">`: root path `h2.t-head.wrap`, **Done**), the
  `.files-warning` strip when the folder carries one, and
  `<iframe class="site-frame" title="Preview of <root>" src={siteUrl(...)} />`.
  No Back, no overlay, no listener, no `navSeq`, no `outOfSite`.
- `ui/files/FolderColumn.tsx`: the **Preview site** `btn btn-sm` left of
  Refresh when the page passes `onPreview` (`data-preview="true"` on
  `.list-head`, the scoped `aria-disabled` CSS unchanged).
- `ui/files/FilesPage.tsx`: `onPreview` only when `useFeature('site-preview')`
  and the folder is not `off` and the first listing has loaded;
  `<SitePreview>` above `file` while the preview is open; **Done** restores
  the file; a folder change or unmount closes the preview.
- The no-`index.html` message is the requirement's literal, in the pane:
  `No index.html in <root>.` / `Choose the folder that holds the site and
  press Preview site.`
- `src/Seal/Gateway/Stream.hs:659-660`: `gatewayFeatures` gains
  `"site-preview"` (the version gate). Nothing goes red — the 6 specs compare
  against the list itself or use `shouldContain` — so the RED pin is a new
  `StreamSpec` case.

## 4. Security argument

| Threat | What stops it |
| --- | --- |
| A previewed page runs script | No script can run: the response CSP is `sandbox allow-same-origin; default-src 'none'; …` — `allow-scripts` is absent, and `default-src 'none'` refuses script loads. No JS is even served as a type (`siteMediaTypeFor` has no `js`/`mjs`). |
| A previewed page submits a form, opens a popup, or navigates the top window | The same `sandbox` (no `allow-forms`, no `allow-popups`, no `allow-top-navigation`). |
| A previewed page reads Seal's session, cookies or storage | It cannot run script, so it cannot read anything. (It is same-origin so that its own stylesheet and image load — measured, §"Verified premise" — and `allow-same-origin` without `allow-scripts` cannot remove its own sandbox.) |
| A page links to `../…`, a blocked name, a symlink, a missing file | `siteRelPath` refuses `..`, `/`-in-segment and blocked names; `feCanonicalize` + the prefix test refuse links and anything outside the root; every refusal is the escaped message page. |
| A site rooted in a blocked location | the root is `feCanonicalize`d and `blockedSegment`-checked at the start of every request. |
| Unknown file types rendered as HTML | Closed extension table; unknown → `application/octet-stream` + `nosniff`. |
| Explorer disabled | Checked first (403), as on every file route. |

## 5. Known limitations (stated)

1. **No script.** A JS-driven site shows its `<noscript>` content or nothing
   (A1).
2. **No web fonts, nothing from the internet** (A1).
3. **Root-absolute asset URLs (`/style.css`) do not resolve to the site** —
   the site is mounted under a path, so they hit the gateway root (A4).
   Relative paths work.
4. **No Back, no new-tab rule.** A link to another site shows that site in the
   pane (A2).
5. **A link to another gateway URL navigates the pane.** With no script there
   is no click interception: a link to, say, `/api/lists` loads that response
   in the frame, carrying the session. Everything it can reach is a **read**
   (every `methodGet` arm is a read) and the operator could type the same URL;
   nothing is exfiltrated because nothing can run. Stated, not defended.
6. **A page can make the browser issue same-origin GETs, blindly.** With
   `img-src 'self'` and `style-src 'self'`, a site's markup or CSS can point an
   `<img>` or a `url()` at any gateway URL (`/api/lists`, …); the request
   carries the session. Every `methodGet` arm is a read, no response is
   readable without script, and the operator could type the same URL. Stated,
   not defended.
7. **The check-then-read window.** `feCanonicalize` then `feReadRange` is two
   calls, so a process that already has filesystem access could swap a
   component between them — the same residual the file routes have today.
8. **`about` without a trailing slash** answers a 301.
9. **A folder with no `index.html`** shows the message; there is no listing
   and no "start at this file" (Decided 4).

## 6. Work units (sketch)

1. **WU-1 pure rules** — `Seal.Gateway.SitePreview` (`siteRelPath`,
   `siteMediaTypeFor`, `sitePreviewCsp`, `siteMessageCsp`, `escapeHtml`,
   `siteMessagePage`) + spec; cabal + `test/Main.hs`.
2. **WU-2 route** — `handleSiteFile` in `API.hs`; the `Rest` `RouteSeg` +
   pointwise `accepts`/`shadows` + both renderers + `dispatchRoutes` +
   `knownUndeclared`; `gatewayFeatures` + the new `StreamSpec` case;
   `ApiFilesSiteSpec` (message page, symlink, blocked, missing, 301, 0-byte,
   unknown extension, no `Content-Disposition`, `no-store`, the CSP literal).
3. **WU-3 frontend** — `core/files/site.ts` + test, `SitePreview.tsx` + test,
   `FolderColumn.tsx`, `FilesPage.tsx` (+ `LiveProvider` in its test),
   `app.css`, `FileView.tsx` (`tabIndex` on the `h2`).
4. **WU-4 e2e** — `frontend/e2e/44-site-preview.spec.ts` + a `gateway.ts`
   option for `file_explorer_enabled = false`.
5. **WU-5 human remote run** — the PR body's per-done-when table (A2's list:
   render, `about`/`about/`, Done, refusals, no-script, no-index, explorer
   off, remote over SSH), plus the remote machine's OS.

## 7. Risks

- **The scriptless guarantee rests on one CSP literal** — pinned by a
  full-token-list test and an e2e check that no script runs.
- **Same-origin without script** is the whole isolation argument: it rests on
  `allow-scripts` being absent. A test asserts the literal; the design says
  why (§"Verified premise").
- **The `Rest` vocabulary change** touches `DispatchRoutes`' `shadows` and
  both renderers; `-Werror` names any site missed.
- **Churn is small now**: one `Rest` `RouteSeg` constructor, one
  `gatewayFeatures` entry, one new module + spec, no `ApiDeps` field, no
  `SealRoute` constructor, no route-count change, no `FileExplorerHandle` or
  `FileExplorerErr` change.
