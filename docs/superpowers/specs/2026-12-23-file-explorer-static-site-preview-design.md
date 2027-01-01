# Static site preview in the file explorer — Design (post-amendment, minimal)

**Branch**: `web/static-site-preview`
**Requirements**: `docs/superpowers/requirements/2026-12-22-file-explorer-static-site-preview-requirements.md`
**Amendments**: `2026-12-22-file-explorer-static-site-preview-requirements-amendments.md` **A1–A5** (A1–A4 approved 2026-12-23; A5 approved 2026-12-25 — the previewed document is same-origin and scriptless)
**Supersedes**: `2026-12-22-file-explorer-static-site-preview-design.md` (the pre-amendment design, approved at gate round 4)
**Status**: **APPROVED** — design review gate, round 4. Architect, Security,
Product and CTO approved at round 3; the Designer's one round-3 blocker (the
frame's opening URL) was fixed and the Designer approved on confirm.

## Round 3 triage — fixed

| # | Finding | Reviewer | Where fixed |
| --- | --- | --- | --- |
| 1 | The frame would open at the **bare root** URL (`/api/files/site/<root>`), whose base strips the root segment → `style.css` resolves to `/api/files/site/style.css` (measured), so the opening page loads with no styles and no working relative links. Round 2's zero-or-more `Rest` made this the form that *works* (200) while the broken base ships | Designer | §2.2 rule 3: the bare root **301s to `<root>/`**; §3: the pane opens at `siteUrl(root, 'index.html')`; both pinned (an `ApiFilesSiteSpec` 301 case + an e2e case that the opening page's stylesheet loaded) |

## Round 2 triage — fixed

| # | Finding | Reviewer | Where fixed |
| --- | --- | --- | --- |
| 1 | `Rest` matching "one or more" made the bare root URL (`/api/files/site/<root>`, 4 segments) miss the arm → `/` 404s → Done-when 1's opening path is unserved and a pinned WU-2 test cannot pass | Architect, Security, Product, CTO | §2.3: `Rest` matches **zero or more**; `shadows` becomes `length cand >= length pat - 1`; a 4-segment `DispatchRoutesSpec` case added |
| 2 | `SiteState.no-index` had no outgoing transition, though Done is on screen there | Architect, Product, Designer | §3: `previewing` **or `no-index`** → `idle` on Done / folder change / unmount |
| 3 | Truncation evidence cited the wrong clamp | Architect | `FileExplorer.hs:161` `listingEntryLimit` (10000), not `Stream.hs`'s 200 |
| 4 | The CSP was stated "on every HTML response" — an `.svg` served without it runs its script on direct navigation (`MediaType.hs:27-37`) | Security | §1: on **every** response this handler serves, svg included |
| 5 | `<a ping>` may fire a credentialed POST that the CSP does not stop | Security | **measured 2026-12-25**: under `sitePreviewCsp` a pinged link fires no POST (the control does, `text/ping`). Recorded at §5.6 |
| 6 | The confinement diverged from every other file route: a raw `blockedSegment` refuses the workdirs exemption, so a site under `~/.seal/cache/workdirs` is refused | Security | §2.2 step 3: reuse `checkBlockedPath` (`API.hs:4933-4934`), its response mapped to the message page — the minimal *and* conforming choice |
| 7 | No `Referrer-Policy`, so the pane's approved external navigation leaks the gateway origin | Security | §2.4: `Referrer-Policy: no-referrer` added |

## Round 1 triage — fixed

| # | Finding | Reviewer | Where fixed |
| --- | --- | --- | --- |
| 1 | A response CSP binds only the delivered document; the pane can navigate to another gateway page, so the scriptless guarantee did not hold after the first link | Architect | measured: the `<iframe sandbox>` attribute **persists across navigations**; the design now carries it *and* the CSP |
| 2 | `allow-same-origin` reverses A1's stated opaque-origin property | Architect | recorded as amendment **A5** |
| 3 | `sitePreviewCsp` dropped `style-src 'unsafe-inline'`, against A1's literal | Architect, Product, Designer, CTO | the literal restored |
| 4 | The rule that actually serves `index.html` was never stated (the 301 alone loops) | Product, Designer | §2.2: the directory rule in order — trailing `""` → `index.html`; else 301; root → `index.html` |
| 5 | `shadows`' length-exact premise is meaningless once a pattern ends in `Rest`, and no test was named | Architect, CTO | §2.3: the `shadows` rule spelled out + three `DispatchRoutesSpec` cases |
| 6 | No-index detection trusted a listing that can be truncated | Product | §3: the rule, and `truncated` → let the server answer |
| 7 | The safety table attributed symlink refusal to the prefix test; an in-root symlink passes a prefix test | Product, CTO | §2.2 step 3: the **equality** check is what refuses it; §4 corrected |
| 8 | `size == 0` special case is dead code (`streamPreview` already returns on `total = 0`) | Architect | §2.2 step 4 |
| 9 | `SiteState` named `failed`, unreachable; transitions unstated | Designer | §3: `idle`/`previewing`/`no-index` with transitions |
| 10 | Focus/AT and the slim step unspecified; `FileView.tsx` `tabIndex` unexplained | Designer, CTO | §3: focus on `SitePreview`'s own `h2`, Done → the button via `returnTo`; `FileView.tsx` untouched; the step computation + the fill rule |
| 11 | "the scoped `aria-disabled` CSS unchanged" cited CSS that does not exist, and no disabled state is defined | Designer, CTO | §3: rendered or omitted, never disabled; no `data-preview`, no `aria-disabled` rule |
| 12 | The warning strip duplicates the column's live region | Designer | §3: `aria-hidden` in wide, the announced copy in slim |
| 13 | Seal's own message page specified unstyled | Designer | §2.4: tokens + `prefers-color-scheme`; the no-index message reuses `EditorEmpty` |
| 14 | "Every `methodGet` arm is a read" asserted, not evidenced | Product, CTO | §5: the enumeration cited, the one suspicious name checked (`API.hs:6502-6516`) |
| 15 | Refresh and in-page anchors had no named test | CTO | WU-4 e2e cases added; no-script and the navigating link too |
| 16 | `frontend/e2e/gateway.ts` called a phantom file | CTO | it exists (6.9 KB) — the design says so (the reviewer's `ls` missed it) |

**PRE-EXISTING** (CTO): the explorer-disabled 403 message reads "gateway is not
loopback" though that gate was never built — an existing message, not this
design's.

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
`sandbox allow-same-origin; default-src 'none'; style-src 'self' 'unsafe-inline'; img-src 'self'; form-action 'none'; base-uri 'none'`
**and** the `<iframe>` carries the matching attribute `sandbox="allow-same-origin"`.
It is same-origin so its own assets load, and scriptless so nothing can run.

**Both are needed, and the attribute is the load-bearing half.** A CSP `sandbox`
binds only the document it is delivered with; the `<iframe sandbox>` attribute
binds the *browsing context* and survives navigation. Measured (2026-12-25): an
iframe with `sandbox="allow-same-origin"` that navigates to a page carrying a
`<script>` does **not** run it (the control without the attribute does), while
its stylesheet still loads (cookie sent). Without the attribute, a link from a
previewed page to another gateway page — or a `<meta http-equiv=refresh>` — would
land a scriptless-CSP-free document in the pane. `allow-same-origin` without
`allow-scripts` cannot "remove its own sandbox": removing a flag needs script.

## 1. Shape of the solution

- **One GET route, mounted at a path.** `GET /api/files/site/<root>/<rel…>`,
  where `<root>` is the previewed folder (percent-encoded) and `<rel…>` is the
  path inside it. A path (not a query parameter) is what makes relative URLs
  resolve: `style.css` in `/api/files/site/%2Fsrv%2Fwww/about/index.html`
  resolves to `/api/files/site/%2Fsrv%2Fwww/about/style.css`.
- **Session-authenticated like every other file route.** No capability URL, no
  token, no access-control arm: the preview's requests are ordinary
  session-carrying `/api/files/*` requests (A1 §4).
- **The served document is scriptless.** One CSP literal, on **every**
  response this handler serves — HTML *and* the image types, svg included
  (an `<svg>` is a document: a response without the CSP would run its script on
  direct navigation, `MediaType.hs:27-37`):
  `sandbox allow-same-origin; default-src 'none'; style-src 'self'
  'unsafe-inline'; img-src 'self'; form-action 'none'; base-uri 'none'` —
  **and** the `<iframe>` element carries `sandbox="allow-same-origin"` (the
  attribute is the half that survives navigation; see the measured premise).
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

-- The served-HTML CSP literal above, WITH style-src 'self' 'unsafe-inline' (A1's
-- literal): a site's own <style> block and style= attributes must apply.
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
3. `feCanonicalize` the candidate; **require it to EQUAL `root </> rel`** —
   that equality, not a prefix test, is what refuses a symlink (an in-root
   symlink canonicalises elsewhere and fails it, as does one pointing out of
   the root) — **and** require it to lie under `root` → any failure is the
   same message page. Symlinks are not followed, as the requirements say.
   Then the **existing** blocked-path check, `checkBlockedPath deps path`
   (`API.hs:4933-4934`) — **not** `unlessBlocked`, whose 403 JSON `blocked_path`
   would be a raw error body; the handler maps its `Just _` to
   `siteMessagePage` (404). Same check, same exemption (`isUnderWorkdirsRoot`,
   `API.hs:4960-4965`), so the preview refuses what the explorer refuses,
   including the workdirs exemption an agent's own site will sit under. That is
   the minimal choice *and* the conforming one (A3: "the same path validation,
   the same refusals"); a raw `blockedSegment` here would refuse every site
   under `~/.seal/cache/workdirs`.
4. `feStatFile` for the size (`Content-Length`). `size == 0` needs no special
   case: the `streamPreview` loop returns before its first read when `total`
   is 0 (`API.hs:4731-4733`), so an empty file is an empty 200.
5. `feReadRange` in `adDownloadChunkBytes` chunks and stream (the
   `streamPreview` shape, `API.hs:4730-4746`). **No size ceiling** and no
   buffering: nothing is injected into the HTML any more.

**The directory rule, in order.** Take the decoded segments after the root:

1. a **trailing `""`** (a `dir/` URL — wai hands `about/` as `[..., "about", ""]`)
   is dropped, and `index.html` is appended → read `…/about/index.html`;
2. otherwise `siteRelPath` runs, then the read: a directory → `FeIsDirectory` →
   **301 to the same URL plus `/`** (so `about` becomes `about/`, which rule 1
   then serves as `about/index.html`);
3. **the bare root (no segments) → 301 to `<root>/`**, never a 200.

**Why rule 3 is a 301 and not a 200.** A document served at the bare root URL
`/api/files/site/<root>` has that as its base, and relative resolution strips
the last segment — so `style.css` would resolve to `/api/files/site/style.css`
and `about/` to `/api/files/site/about/`, outside the site (measured). A
document at `<root>/` or `<root>/index.html` has the site root as its base.
So the pane **opens at `<root>/index.html`** (`siteUrl(root, 'index.html')` on
the first press — not the bare root), and the bare root 301s to `<root>/` so a
typed or linked bare-root URL still lands with the right base. Pinned by an
`ApiFilesSiteSpec` case (the bare root answers 301, `Location: <root>/`) and an
e2e case (the opening page's stylesheet loaded).

`siteRelPath` drops `""` anywhere else; the trailing one is the caller's to
consume first.

### 2.3 The route

`GET /api/files/site/<root>/<rel…>`. The arm is variable-length, which
`RouteSeg` (`Lit | Cap`, length-exact `shadows` — `DispatchRoutes.hs:50-53`,
`:237-246`) cannot express: add one `Rest` constructor matching **ZERO or more**
remaining segments (so `/api/files/site/<root>` — four segments, no rel — still
matches, which is what rule 3 of §2.2 serves; **must be last**, asserted by a
test), and **change `shadows`** (today `length pat == length cand && and (zipWith
accepts pat cand)`, a premise that is meaningless once a pattern ends in `Rest`):
a `Rest`-ended pattern shadows a later same-method arm when
`length cand >= length pat - 1 && and (zipWith accepts (init pat) cand)`; a
`Rest`-ended *candidate* is shadowed by an exact earlier arm only when
`length cand <= length pat` and pointwise `accepts` holds. Add the arm to
**both** renderers (`renderDispatchRoute` `:199-204`, `renderMethodAndPath`
`:208-212`). Pinned by `DispatchRoutesSpec` cases: (a) `Rest` is last, (b) a
`Rest`-ended arm shadows a later longer literal arm, (c) a later 3-segment arm
is NOT reported shadowed, (d) the 4-segment `["api","files","site",Cap]` path
matches the arm. The arm
goes into `dispatchRoutes` after the literal `["api","files",…]` arms and into
the test-side `knownUndeclared` (`test/Seal/Gateway/DispatchRoutesSpec.hs:134`).
No `SealRoute` constructor, no OpenAPI entry, no route-count change: the
arm is one `knownUndeclared` row.

### 2.4 Response headers (this handler only)

`Content-Type` (table, else `application/octet-stream`), `X-Content-Type-Options:
nosniff`, `Cache-Control: no-store`, `Content-Security-Policy: <sitePreviewCsp>`,
`Referrer-Policy: no-referrer` (a navigated-to external site must not learn the
gateway origin), `Content-Length`. No `Content-Disposition`.

The **message page** is a small self-contained document:
`siteMessagePage :: Text -> Text -> ByteString` (root, path — both
HTML-escaped, element text only), `Content-Type: text/html; charset=utf-8`,
`siteMessageCsp`, `nosniff`, `no-store`. Copy:
`This page isn't part of <root>: <path>`. Its inline `<style>` reads the
app's tokens (`--text`, `--surface`, `--muted` from `seal.css`) with a
`prefers-color-scheme` fallback, so Seal's own message matches the pane it
sits in (design §5.11 of the pre-amendment design). The **no-index** message is
React text in the pane, not a served page — reuse the existing pane-text
pattern (`ui/settings/states.tsx`'s `EditorEmpty`), not a new component.

## 3. Frontend

- `core/files/site.ts`: `siteUrl(root, rel)` — the one place a site URL is
  built (per-segment `encodeURIComponent`); **on the first press the frame
  opens at `siteUrl(root, 'index.html')`**, not at the bare root (§2.2 rule 3);
  a `SiteState` of `idle` /
  `previewing` / `no-index` (nothing else — no mint round trip, no
  `site_no_index` code, no `failed`: nothing in this design can fail after the
  listing).
- **Transitions.** `idle` →(press Preview site)→ `previewing` (the listing
  says `index.html` is there) or `no-index` (it does not, and the listing is
  not truncated). **`previewing` or `no-index` → `idle`** on Done, a folder
  change, or unmount — Done is on screen in both states (it is the pane's
  header), so both must close. A press while in `no-index` recomputes from the
  listing. Nothing else — the frame loads its own page, so there is no loading
  state to own and nothing that can fail after the listing.
- **The no-index rule.** The page already has the folder's listing. A folder
  has a site iff an entry named `index.html` (exact, case-sensitive) is among
  `listing.entries`. **If `listing.truncated` is true and no such entry was
  seen, do not claim there is none** — press Preview site and let the server
  answer: it opens `<root>/index.html` (rule 3's URL) and the read answers the
  page or the message page. **The wording can differ there**: a complete
  listing that lacks `index.html` shows the no-index literal; a *truncated*
  listing cannot tell, so a missing page shows the "isn't part of `<root>`"
  message instead. That needs a >10000-entry folder, and it is stated, not
  hidden. Listings truncate at 10000
  (`FileExplorer.hs:161` `listingEntryLimit`; `flTruncated`), and `truncated` is on the client type
  (`core/files/browser.ts:26`).
- `ui/files/SitePreview.tsx`: the header (`<div class="page-head
  site-preview-head">`: root path `h2.t-head.wrap`, **Done**), the
  `.files-warning` strip when the folder carries one — the **same markup as
  the folder column's** (`FolderColumn.tsx:123`: `.files-warning` +
  `role="status"`). In slim the folder column is hidden, so this copy is the
  only one; in wide layout both are on screen, so **this copy is
  `aria-hidden="true"`** there and the column's stays the announced one (no
  double announcement). And
  `<iframe class="site-frame" title="Preview of <root>"
  sandbox="allow-same-origin" src={siteUrl(...)} />`.
  No Back, no overlay, no listener, no `navSeq`, no `outOfSite`.
- `ui/files/FolderColumn.tsx`: the **Preview site** `btn btn-sm` left of
  Refresh when the page passes `onPreview` — rendered or omitted, never
  disabled (there is no second-press state to guard: pressing again re-navigates
  the same URL). No new class, no `data-preview`, no `aria-disabled` rule:
  nothing from the pre-amendment design's disabled-control styling survives.
- `ui/files/FilesPage.tsx`: `onPreview` only when `useFeature('site-preview')`
  and the folder is **not `failed`** (the listing failed — the gateway's
  `file explorer disabled` 403 lands there, `problem.ts:16-17`) and the first
  listing has loaded; `<SitePreview>` above `file` while the preview is open;
  **Done** restores the file; a folder change or unmount closes the preview.
- **Focus.** On open, `SitePreview`'s own `h2` (`tabIndex={-1}`); on Done, the
  **Preview site** button, by capturing the activating element before the pane
  swaps — the existing `returnTo` pattern (`FilesPage.tsx:53-59`).
  `FileView.tsx` is **not touched**: the pre-amendment design's `tabIndex` on
  its `h2` is dropped with the focus-restore chain it belonged to.
- **Slim (under 800 px).** The preview is a step like the file view:
  `step = slim && treeOpen ? 'tree' : (file || site.phase !== 'idle') ? 'editor'
  : 'list'` (`FilesPage.tsx:60`) — so in slim the preview replaces the list
  rather than leaking beside it, and `app.css` gives `.site-preview` the same
  fill rule the file pane has (`.site-frame { flex: 1 1 auto; min-height: 0 }`),
  since a frame with no height collapses.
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
| A previewed page runs script | No script can run: the `<iframe sandbox="allow-same-origin">` attribute forbids it **in the browsing context, across navigations** (measured), and the response CSP `sandbox allow-same-origin; default-src 'none'; …` refuses it for the delivered document (`allow-scripts` absent). No JS is even served as a type (`siteMediaTypeFor` has no `js`/`mjs`). |
| A previewed page submits a form, opens a popup, or navigates the top window | The same `sandbox` (no `allow-forms`, no `allow-popups`, no `allow-top-navigation`). |
| A previewed page reads Seal's session, cookies or storage | It cannot run script, so it cannot read anything. (It is same-origin so that its own stylesheet and image load — measured, §"Verified premise" — and `allow-same-origin` without `allow-scripts` cannot remove its own sandbox.) |
| A page links to `../…`, a blocked name, a symlink, a missing file | `siteRelPath` refuses `..`, `/`-in-segment and blocked names; the `feCanonicalize` **equality** check (§2.2 step 3) refuses a symlink, and the under-root check refuses anything outside the root; every refusal is the escaped message page. |
| A site rooted in a blocked location | the candidate is `feCanonicalize`d and run through the same `checkBlockedPath` check as every other file route, on every request; its refusal is the message page. |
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
   in the frame, carrying the session. Everything it can reach is a **read** — the `methodGet` arms in
   `API.hs:399-1223` were enumerated at review (the one named like a
   provisioner, `GET /api/repos/:id/deploy-key`, is a plain read, `API.hs:6502-6516`)
   — and the operator could type the same URL; nothing is exfiltrated because
   nothing can run. Stated, not defended.
6. **A page can make the browser issue same-origin GETs, blindly.** With
   `img-src 'self'` and `style-src 'self'`, a site's markup or CSS can point an
   `<img>` or a `url()` at any gateway URL (`/api/lists`, …); the request
   carries the session. Every `methodGet` arm is a read, no response is
   readable without script, and the operator could type the same URL. Stated,
   not defended.
   **`<a ping>` does not widen this**: measured 2026-12-25 — a pinged link in a
   document with `sitePreviewCsp` fires **no** POST, where the control without
   the CSP fires one (`POST /got`, `Content-Type: text/ping`). `default-src
   'none'` governs ping (it is a fetch); that is what stops the credentialed-POST
   path, together with the iframe attribute.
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
2. **WU-2 route** — `handleSiteFile` in `API.hs`; the `Rest` `RouteSeg`, the
   `shadows` change + both renderers + the three `dispatchRoutes` rows + the
   `knownUndeclared` row; `gatewayFeatures` + the new `StreamSpec` case;
   `ApiFilesSiteSpec`: the message page, an in-root **and** an escaping
   symlink, a blocked name, a missing file, a directory → 301, `about/` → the
   trailing-marker rule, the bare root → 301 (`Location: <root>/`), a 0-byte file, an unknown
   extension, no `Content-Disposition`, `no-store`, the CSP literal
   (full-token list). `DispatchRoutesSpec`: `Rest` is last, a `Rest`-ended arm
   shadows a later longer literal arm, a 3-segment arm is not.
3. **WU-3 frontend** — `core/files/site.ts` + test, `SitePreview.tsx` + test,
   `FolderColumn.tsx`, `FilesPage.tsx` (+ `LiveProvider` in its test),
   `app.css`; `SitePreview.test.tsx` pins **the `sandbox` attribute on the
   iframe** (read the file with `readFileSync`, the `styles/tokens.test.ts`
   precedent) and the no-frame case for `no-index`.
4. **WU-4 e2e** — `frontend/e2e/44-site-preview.spec.ts` plus a
   `file_explorer_enabled` option on `frontend/e2e/gateway.ts` (the file
   exists, 6.9 KB) for the control-absent case (A3: Done-when 7). Cases not
   already named elsewhere: **in-page anchors** (`#section` — Done-when 2), a
   **Refresh** after the file changed on disk showing the new content (the
   requirement's Refresh clause, A2 §4), **no script ran** (`document.title`
   unchanged / a `<script>` sets nothing), and a **link to another gateway URL
   navigating the pane** (the stated limitation, asserted as the behaviour it
   is).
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
