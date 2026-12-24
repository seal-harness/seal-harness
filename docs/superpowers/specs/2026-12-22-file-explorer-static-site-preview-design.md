# Static site preview in the file explorer — Design

**Branch**: `web/static-site-preview`
**Requirements**: `docs/superpowers/requirements/2026-12-22-file-explorer-static-site-preview-requirements.md` (FROZEN — all five defaults accepted 2026-12-22)
**Status**: REVISED for the round-1 findings — a second gate round is pending.
Triage: `2026-12-22-file-explorer-static-site-preview-gate-round1.md`
(27 IN SCOPE, 1 CONSTRAINT CORRECTION, 3 NEW REQUIREMENT declined), plus two
operator directions recorded below.

> Superseded: the earlier "APPROVED — round 4" header. That approval did not
> survive a fresh gate run (2026-12-23); three of the four notes folded in
> after it were wrong or untested as written.

## Operator directions (2026-12-23)

Recorded as given. The requirements document is unchanged; where a direction
sits against its text that is called out in §5.

1. **Name blocking and the bypass are not treated as a security boundary.**
   The preview runs against the execution machine, and entering it already
   needs the passkey session. *Consequence:* the design keeps the structural
   fix below (it is two lines in `siteRelPath`, and `..` refusal is done-when
   4) but adds **no** further hardening around it: no re-check inside the
   handlers, no extra confinement machinery, and blocked names inside the site
   root are a stated limitation, not a defended bound (§5.8).
2. **No size policy for served files.** The server streams; memory stays
   constant per request; a person who wants to look at something large may.
   *Consequence:* no ceiling on non-HTML files at all. HTML keeps one bound,
   because bridge injection buffers the document — that bound is a
   **gateway-memory** bound and is stated as such (§2.4, §5.9).

## Requirements → design map

| Done when (requirements) | Where in this design |
| --- | --- |
| 1 render `index.html`, css/js/modules/images/fonts | §1.1, §2.2 (`siteMediaTypeFor`), §2.4, §3.3, WU-5. **Caveat (§5.1):** a site whose assets are `/`-rooted will not load them — relative paths work. **Bound (§5.9):** HTML is buffered up to the 32 MiB gateway-memory ceiling. |
| 2 relative link; `about` and `about/` → `about/index.html`; anchors | §2.4 (the trailing-`""` test runs before `siteRelPath`; 301 + `index.html`), §3.1/§3.2 (`hash` in the nav) |
| 3 Back / Done | §3.1 (`stack`, `back`, cap 50; `srcUrl` vs `nav`), §3.2, §3.3 (Done restores the file) |
| 4 `../`, blocked, symlink, missing → Seal's message | §2.2 (`siteRelPath` rejects `..`, `/`-in-segment, blocked names), §2.4 (`feReadConfined`, `FeNotConfined`, escaped message page), §4. *Blocked-name refusal is not claimed as a boundary — §5.8.* |
| 5 no cookies/storage, cannot act as the operator | §1.2 (CSP/iframe literals), §4 |
| 6 no `index.html` → message | §2.1 step 2, §3.2 `no-index` |
| 7 explorer disabled → control absent | §3.3 (`problem.kind === 'off'`, hidden while the first listing loads), WU-4 `FilesPage.test.tsx`, WU-5 `gateway.ts` option |
| 8 remote over SSH, nothing listening | §2.4 remote one-script arm, §5.2, WU-3 `FileExplorerSpec`, WU-6 |
| 9 `make check` green + a person ran it on a remote machine | §6 WU-6 (1–8 checklist + remote OS) + the PR body |

## Round 1 triage — fixed in this revision

| # | Finding | Reviewer | Where fixed |
| --- | --- | --- | --- |
| 1 | `feReadConfined`'s ceiling collided with the 4 MiB chunk size — every non-HTML file over one chunk 413'd | Architect, CTO | Operator direction 2: no ceiling, stream constant-memory. §2.4 |
| 2 | A percent-encoded slash defeated the blocked-name rule and the local arm's containment test | Architect, Security | §2.2: `siteRelPath` rejects any segment holding `/` or `\`; §2.4 local arm gains the prefix test. Operator direction 1 |
| 3 | No size source for `Content-Length` / the chunk loop | Architect, Product | §2.4: `feReadConfined` returns the total size from its own stat — one round trip |
| 4 | Bridge dropped `location.search`; a query-bearing link reloaded the frame | Architect | §2.6 / §3.1: `search` carried through report → state → `siteUrl` |
| 5 | Report → `siteUrl` double-encoded (`a%20b.html` → `a%2520b.html`) | Architect, Security, Product | §2.6: bridge reports **decoded** segments; §3.1: `siteUrl` is the single encoder; WU-5 fixture |
| 6 | A site root of `/` made the remote arm refuse every file | Architect | §2.4: root normalised to an empty prefix |
| 7 | The prefix arm could not be expressed in the `DispatchRoute` vocabulary | Architect | §2.3: a `Rest` segment added to the vocabulary and to `accepts` |
| 8 | `Site.siteIdle` had no producer or consumer | Architect, Security | §2.1: field removed; lifetime stated plainly |
| 9 | "React leaves the attribute untouched" — wrong mechanism for the first anchor jump | Architect | §3.2: the real mechanism stated (fragment navigation does not reload) |
| 10 | The `dir/ → index.html` branch was unreachable: `""` was dropped before the test | Security | §2.2/§2.4: trailing-segment test runs **first**; `pathInfo` shape stated and verified |
| 11 | "Only unauthenticated GET path besides `/api/health`" was false | Security | §7: scoped to `/api/*` |
| 13 | A controlled `src` cannot express "state changes, attribute does not" — every in-site link loaded twice | Product, Designer | §3.1/§3.2: `src` changes only on parent-initiated navigation (`srcUrl`) |
| 14 | The confinement refusal had no error constructor → wrong copy and status | Product | §2.4: `FeNotConfined`, pinned to the 404 message page |
| 15 | A stale or evicted `siteId` rendered raw `text/plain "not found"` | Product | §2.4: the escaped message page |
| 16 | Root-absolute paths — §5.1 says so, the Done-when 1 map row did not | Product | Map row carries the §5.1 caveat |
| 18 | Extension table's case rule unstated | Product | §2.2: matched case-insensitively |
| 19 | The HTML ceiling was in no map row | Product | Map row; §2.4; §5.9 |
| 20 | Done's focus-restore target could be `display:none` | Designer | §3.2: slim-safe rule |
| 21 | Warning strip existed only in `ready`; `role="status"` unstated | Designer | §3.2: strip in every state, `role="status"` |
| 22 | Message page's light/dark followed the OS, not the stored theme | Designer | §5.11: stated limitation (the Designer's second option — a query parameter would collide with the site's own query string and cannot be carried safely through the bridge) |
| 23 | `.seal .btn[aria-disabled]` was app-global | Designer, CTO | §3.2: scoped selectors only |
| 24 | `ready` had no frame-loading state | Designer | §3.2: working indicator persists until the first report |
| 25 | §7's test-churn baseline was wrong (round 3 "fixed" it and did not re-measure) | CTO | §7: 107 lines across 26 files |
| 26 | `isSiteContentPath` had no owning module and no enumerated tests | CTO | §2.2 / WU-1 |
| 27 | Unknown-extension rule had no RED test | CTO | WU-1 / WU-3 |
| 28 | Two post-approval notes had no pinned test | CTO | WU-4 / WU-5 |
| 29 | `gatewayFeatures` churn missing from the risk list | CTO | §7 |
| 30 | WU-6's record could not satisfy Done-when 9 | CTO | §6 WU-6 |
| 31 | DELETE route + 16-slot LRU are chosen extras | CTO | §6/§7: recorded as extras |

**NEW REQUIREMENT, declined by default (operator may override):** #12 minting
accepts `/` or `$HOME` — recorded at §5.10. #16 root-absolute paths — the
behaviour change is declined, the map-row caveat is in. #17 form-submit
feedback — §5.6.

### Earlier rounds (for the record — fixed, do not re-report)

These were closed by the previous review cycle. Terminology is from that
cycle: where it says "ceiling" for a served file, this revision has no such
ceiling (operator direction 2); where it says the `btn[aria-disabled]` rule
is global, this revision scopes it.

**Round 3 triage** — fixed in this revision:

| Finding | Reviewer | Bucket | Where fixed |
| --- | --- | --- | --- |
| `newSitePreviewStore` could not run `feCanonicalize`/`feListDirectory` (took no handle) | Architect | IN SCOPE | §2.1: store takes the `FileExplorerHandle` |
| `noSitePreviewStore.spsCreate` undefined | Architect | IN SCOPE | §2.1: returns `Left SiteDisabled` |
| `SiteMintErr` referenced, never enumerated | Architect | IN SCOPE | §2.1 enumerated |
| Remote `dd bs=<len> skip=<index>` assumes chunk-aligned offsets | Architect | IN SCOPE | §2.4: offsets are 0 or chunk-aligned; stated |
| "~37 `ApiDeps` literals" understated (~53 mentions) | Architect | IN SCOPE | §7 |
| `aria-disabled` buttons still hover-highlight (seal.css:95-96) | Designer | IN SCOPE | §3.2 rule neutralises hover/active; app.css:189 opacity idiom |
| Warning strip `padding: 8px 0` loses the 16px inset | Designer | IN SCOPE | §3.2: `padding: 8px 16px` |
| `aria-disabled` "Preview site" unexplained | Designer | IN SCOPE | §3.3: visible `t-meta` reason via `aria-describedby` |
| app.css vs seal.css:373 specificity | Designer | IN SCOPE | §3.2: `.seal.is-slim .steps .site-preview`; app.css loads after seal.css (`app/main.tsx:4-5`) |
| Local arm ceiling step unnamed | CTO | IN SCOPE | §2.4: local `getFileSize` step named |
| DW7/DW9 tokens undefined | CTO | IN SCOPE | the map above |
| WU-5 disabled-explorer test: e2e or unit? | CTO | IN SCOPE | §6 WU-5: unit test is the gate; gateway.ts option only for the e2e isolation case |
| `injectSiteBridge` can splice into a `<script>` string containing `</body>` | Security (minor) | IN SCOPE | §5.3 |
| `escapeHtml` replacement order | Security (minor) | IN SCOPE | §2.2: `&` first |
| Remote script root-`/` comparison | Security (minor) | IN SCOPE | §2.4: root normalised (`"${r%/}"`) |
| Root/path placed only as element text in the message page | Security (caveat) | IN SCOPE | §2.4 |
| "no other log site emits the request path" | Security (minor) | IN SCOPE | §2.5: `Server.hs:137` is the only builder (`API.hs:95`); one grep in WU-2 |

**Round 2 triage (for the record)** — all IN SCOPE findings fixed in round 3:
301 for `about`; control hidden when explorer off; `hash` in the frame src;
WU-6 human remote run; disabled visuals; Done restores the file; focus after
step switch; warning from the live listing; Preview site inert while open;
message page escaped under `siteMessageCsp`; `redactLoggedPath` any length ≥ 4;
`frame-ancestors 'self'` rationale corrected; remote TOCTOU stated residual;
`runRemoteStream` + `FeTooLarge`; module/test names; WU-2 with 501 handler;
`allow-forms` dropped, media table trimmed.

**Round 1 triage (for the record)** — one PRE-EXISTING (unescaped
`Content-Disposition` filename, `API.hs:4706-4708`); one NEW REQUIREMENT
declined (scrub the token from browser history — §5.5).


## The problem in one paragraph

The Files page shows one file at a time as source and renders images from the
image allowlist. A folder of HTML cannot be *seen*: relative stylesheets,
scripts, images and module imports do not resolve from a single-file view, and
the gateway's media-type policy exists to stop execution-machine content from
rendering in the gateway's origin — the passkey session's origin
(`Seal/Gateway/MediaType.hs:1-38`). A site preview needs a deliberate second
rendering path, isolated from that origin, mounted at a path where relative
URLs resolve, read through the same `FileExplorerHandle`
(`Seal/Tools/Exec/FileExplorer.hs:126-152`) as every other file so it works
identically locally and over SSH.

## 1. Shape of the solution

1. **A capability URL.** `POST /api/files/site` (same-origin, session-authenticated)
   mints a 128-bit `siteId` bound server-side to one canonical folder root.
   The site is served at `GET /api/files/site/<siteId>/<relative…>`. Relative
   URLs in a served page therefore resolve inside the site without rewriting a
   byte of the HTML.
2. **Isolation by opaque origin.** Every preview response carries the CSP
   sandbox below with **no `allow-same-origin`** and **no
   `allow-popups-to-escape-sandbox`**, and the iframe carries the same token
   list. Together they give the document an opaque origin both in the frame
   and on direct navigation (the `svgHardeningCsp` precedent,
   `MediaType.hs:137-147`). An opaque-origin document has no access to
   `seal_session` (`AccessControl.hs:484-551`), no access to the gateway
   origin's storage, and its subrequests are cross-origin with `Origin: null`
   — which the mutation guard rejects for state changes (`OriginGuard.hs:81-82`).

   The **one** file CSP string, a literal, pinned by a test that asserts the
   full token list:

   ```
   Content-Security-Policy: sandbox allow-scripts allow-popups; base-uri 'none'; frame-ancestors 'self'
   ```

   The **one** iframe attribute:

   ```html
   sandbox="allow-scripts allow-popups"
   ```

   - `allow-popups` without `allow-popups-to-escape-sandbox`: a new tab opened
     by `window.open` or `<a target=_blank>` inherits the sandbox and is
     opaque-origin too, so an external link cannot become a gateway-origin window.
   - `allow-forms` is **not** granted: forms do not submit (a static site has
     no handler; nothing in the requirements asks for it).
   - `allow-same-origin` appears in neither list.
   - `frame-ancestors 'self'` compares the **embedder's** origin against the
     response URL's origin (the gateway), exactly like X-Frame-Options; the
     framed document's own opaque origin is irrelevant to it.
3. **A bridge script injected into served HTML** (server-side, one copy) that
   reports the current path to the parent frame and turns out-of-site links
   into new tabs. It is what makes Back/Done and external-link handling
   possible from an opaque-origin frame the parent cannot inspect.

### Why not the alternatives

| Option | Why not |
| --- | --- |
| Serve at the gateway root on another port | A second listener is a port (forbidden by the requirements), and cookies ignore ports: `sameOriginVerdict` also accepts any loopback port as same-origin (`OriginGuard.hs:86-90`). |
| Serve at `<siteId>.localhost:8080` | A distinct origin where root-absolute paths work — but `*.localhost` resolves to loopback on the *browser's* machine, so it breaks behind a LAN name, VPN or TLS proxy. |
| `blob:`/`data:` URLs in the frame | No HTTP origin for relative resolution: stylesheets, module imports and `fetch` cannot resolve against the site tree. |
| `srcdoc` + `<base href>` | Still on the gateway origin for root-absolute paths, and `srcdoc` inherits the parent origin unless sandboxed — same sandbox needed, nothing gained. |

## 2. Server

### 2.1 The site store (`Seal.Gateway.SitePreview`)

```haskell
newtype SiteId = SiteId Text      -- opaque; mkSiteId :: Text -> Maybe SiteId; isSiteIdText :: Text -> Bool
data SiteMintErr
  = SiteDisabled        -- ^ the explorer is off (never built from noSitePreviewStore's store)
  | SiteNotADirectory   -- ^ root is not a directory (400)
  | SiteBlocked         -- ^ root resolves into a blocked location (403 blocked_path)
  | SiteNoIndex         -- ^ no index.html in the root (404 site_no_index)
  | SiteReadFailed Text -- ^ anything else (502)
data SitePreviewStore = SitePreviewStore
  { spsCreate :: FilePath -> IO (Either SiteMintErr SiteId)
  , spsLookup :: SiteId -> IO (Maybe FilePath)
  , spsDrop   :: SiteId -> IO ()
  }
newSitePreviewStore :: FileExplorerHandle -> IO SitePreviewStore
  -- ^ holds the handle so spsCreate can canonicalise and list. Cap 16 sites:
  --   at the cap the least-recently-used site is dropped. A resource bound on
  --   the table, not a security control (no idle expiry — see below).
noSitePreviewStore :: SitePreviewStore
  -- ^ the test-literal store: spsLookup → Nothing, spsCreate → Left SiteDisabled,
  --   spsDrop → pure ()
```

- The record has **no idle timestamp**: a site lives until its `DELETE`, until
  it is evicted at the cap, or until the process restarts (which empties the
  in-memory store). There is no expiry rule to invent or test. (§5.5 leans on
  exactly this lifetime.)
- `SiteId` is smart-constructed (32 lower-case hex chars — `generateToken 16`,
  `Crypto.hs:56-59`), so the capture cannot carry a path, a quote or a control
  character into a lookup — and the bridge is built from a `SiteId`, never a
  raw `Text`.
- `spsCreate` (in this order):
  1. `feCanonicalize` the root; `blockedSegment` on the **canonical root
     itself** — its own check, **never** `checkBlockedPath`/`unlessBlocked`,
     never `adDownloadAllowBlocked`, never the `isUnderWorkdirsRoot` exemption
     (`API.hs:4933-4966`). A root under `~/.seal/…` or inside the workdirs
     cache → `SiteBlocked` (403 `blocked_path`).
  2. `feListDirectory` the root: not a directory → `SiteNotADirectory` (400);
     `index.html` not among the entries → `SiteNoIndex` (404
     `{"code":"site_no_index"}`).
  3. store `root` (canonical), return `SiteId`.
- `newSitePreviewStore` takes the `FileExplorerHandle` (built at
  `Command/Serve.hs:865-891`, before `ApiDeps` at `:895`), so the store reaches
  the same local/remote explorer every other file route uses. Minting is a
  mutation: `guardApplies` (`API.hs:359-363`) plus `sameOriginVerdict` guard it.
- **The enabled flag gates the store.** `file_explorer_enabled = false` is
  parsed at `Serve.hs:868`, but `Serve.hs:887-891` still builds a live
  explorer; so `Serve.hs` chooses `newSitePreviewStore fileExplorer` when the
  flag is on and `noSitePreviewStore` when it is off, and the mint handler
  checks `adFileExplorerEnabled` first (403, as the other file routes).

### 2.2 Pure rules (same module, QuickCheck-able)

```haskell
-- Segments of a URL path under the site root — DECODED segments, as wai hands
-- them over. Rejects (Left) on:
--   * any segment containing '/' or '\'   -- wai decodes %2F into a segment, so
--                                          -- "sub%2F.env" arrives as "sub/.env";
--                                          -- a plain segment never contains one.
--   * any control character
--   * any segment that is ".."            -- never collapsed: a climbing link is
--                                          -- refused, not followed
--   * any blockedNames segment (Seal/Security/Path.hs:53-54)
-- "." is dropped. The caller passes the segments with a trailing "" intact —
-- that trailing "" is the dir/ marker and is consumed BEFORE this function
-- (see §2.4), because dropping it here made the index branch unreachable.
siteRelPath :: [Text] -> Either SitePathErr [Text]

-- Extension → Content-Type, a CLOSED table, matched CASE-INSENSITIVELY on the
-- extension (a Windows-sourced "STYLE.CSS" must still be text/css). The table
-- is what the requirements name plus what pages commonly need to render:
--   html htm css js mjs json txt svg  png jpg jpeg gif webp avif bmp ico
--   woff woff2 ttf otf
-- Nothing for everything else → application/octet-stream + nosniff.
-- (svg is a document type but the document is opaque-origin, as in the
-- inline-image path; xml/wasm/video/audio are not in the table.)
siteMediaTypeFor :: FilePath -> Maybe Text

-- The access-control shape rule (§2.5): GET, and a path of at least five
-- segments beginning ["api","files","site"] with isSiteIdText on the fourth.
-- Pure, and tested here (WU-1) — this is the one route that answers without a
-- session.
isSiteContentPath :: Text -> [Text] -> Bool

-- The literal file CSP above. A test asserts the FULL list.
sitePreviewCsp :: Text

-- The message page's CSP: default-src 'none'; style-src 'unsafe-inline';
-- sandbox; frame-ancestors 'self' — no scripts, no network.
siteMessageCsp :: Text

-- Insert the bridge <script>…</script> before the last </body> (ASCII
-- case-insensitive), else at the end. The prefix is built from a SiteId.
injectSiteBridge :: SiteId -> ByteString -> ByteString

-- HTML-escape text for element content. '&' is replaced FIRST, then < > " ' .
escapeHtml :: Text -> Text

-- The gateway-memory bound on a buffered HTML document (bridge injection needs
-- the whole document in memory): 32 MiB, the same number as the inline-image
-- preview ceiling (adMediaPreviewBytes). Not a policy limit on served bytes —
-- non-HTML files have none.
siteHtmlCeiling :: Int
```

### 2.3 Routes (`Seal.Gateway.API`, beside the file routes at `API.hs:1192-1210`)

| Route | Guard | Answer |
| --- | --- | --- |
| `POST /api/files/site` body `{"root":"/srv/www"}` | explorer enabled, same-origin (existing), `spsCreate` rules | 200 `{"siteId","root","warning"}`; 404 `site_no_index`; 403 `blocked_path`/disabled; 400 |
| `GET /api/files/site/<siteId>/<rel…>` | explorer enabled; the 128-bit token is the credential (§2.5) | the file, a 301 for a slash-less directory, or an HTML message page (§2.4) |
| `DELETE /api/files/site/<siteId>` | explorer enabled, same-origin | 204, idempotent |

Route-table bookkeeping (both directions test-enforced —
`test/Seal/Gateway/DispatchRoutesSpec.hs:50-90`):

- `SealRoute` gains `RouteFilesSiteCreate`, `RouteFilesSiteDrop`
  (`src-gateway-types/Seal/Gateway/Types/Route.hs` files block, `:165-170`) +
  `routeMeta` arms (`:278-283`) + `OpenApi.hs:151-156` arms.
  `expectedRouteCount` (`ApiRouteSpec.hs:17`) 97 → 99.
- **The content arm needs a vocabulary addition.** `RouteSeg` is `Lit | Cap`
  and every check there is length-exact (`shadowingPairs` requires
  `length pat == length cand`, `DispatchRoutes.hs:241`), so a `Cap`-terminated
  shape cannot describe an arm that matches *any* number of trailing segments.
  Add one constructor:

  ```haskell
  | Rest   -- matches ONE OR MORE remaining segments; must be last; only this arm uses it
  ```

  `accepts` gains `accepts Rest _ = True` and `shadows` compares
  `length pat == length cand` only when neither side ends in `Rest` (a `Rest`
  prefix arm shadows any later arm of the same method that starts with the same
  literals). `renderDispatchRoute` renders it `:rest`. With that, the arm is
  listed truthfully as
  `rt "GET" [Lit "api", Lit "files", Lit "site", Cap, Rest]` — and a future
  literal 5-segment route under `/api/files/site/` is **caught** as shadowed
  instead of being silently swallowed.
- The `knownUndeclared` entry stays (the OpenAPI document still cannot
  describe a prefix arm), now with the truthful shape above.
- Arm order: prefix arm after all literal `["api","files",…]` arms, before the
  `OPTIONS` 204 and the 404 catch-all; `Rest` requires ≥ 1 more segment, so
  `["api","files","site"]` alone still 404s.

### 2.4 Serving one file (`handleSiteContent`)

```
adFileExplorerEnabled == False ────────► 403 JSON "file explorer disabled …" (as API.hs:4560)
spsLookup siteId ── Nothing ────────────► message page (404), "This page isn't part of…"  (never a raw body)
trailing segment "" (a "dir/" URL) ────► drop it, append "index.html" → read  (see below)
siteRelPath rest ── Left _ ─────────────► message page (404), "This page isn't part of <root>: <path>"
read (one explorer call) ── FeIsDirectory
      │                                   ──► 301 Location: <same URL>/  (so the page's relative
      │                                       URLs resolve under dir/, and "about" and "about/"
      │                                       both show about/index.html)
      ├─ FeNotFound / FeIo (missing) ────► message page (404), same wording
      ├─ FePermissionDenied ─────────────► message page (403), "Seal isn't allowed to read this location."
      ├─ FeNotConfined ──────────────────► message page (404), same wording as out-of-site
      ├─ FeExec / FeTruncated / other ───► message page (502), "Seal couldn't read this file."
      └─ Right (chunk, total) ───────────► headers + body (stream, or buffered HTML)
```

**The trailing-`""` test runs BEFORE `siteRelPath`.** wai hands a `dir/` URL a
final empty segment — verified: `decodePathSegments` on
`/api/files/site/ab12/about/` yields `["api","files","site","ab12","about",""]`
(the path without the slash yields no `""`). `siteRelPath` drops `""`, so
testing for it afterwards could never fire — that ordering was the redirect
loop in round 1. Order: take the trailing `""` → append `index.html` → then
run `siteRelPath` on the rest.

**One explorer read, no check-then-read gap, and no second round trip for the
size.** A new `FileExplorerHandle` method:

```haskell
feReadConfined :: FilePath -> FilePath -> Integer -> Int
               -> IO (Either FileExplorerErr (ByteString, Integer))
-- ^ Read at most @len@ bytes at @offset@ of @rel@ under @root@ (both whole;
--   the handle resolves relative to the canonical @root@) without following
--   any symlink and refusing anything outside @root@. Returns the bytes read
--   AND the file's total size (from the same call's stat) — so the handler can
--   set Content-Length without a second trip. Offsets are 0 or a multiple of
--   @adDownloadChunkBytes@ (the remote @dd bs= skip=@ cannot serve an
--   unaligned offset). No size ceiling: the handler decides what, if anything,
--   to bound.
```

The existing `feReadRange` stays for the chunked download path. The three
constructors (`mkLocalFileExplorer` `:245`, `mkRemoteFileExplorer` `:526`,
`mkFailClosedFileExplorer` `:225`) each add the field; the fail-closed one
returns `FeDisabled`. A new `FileExplorerErr` constructor carries the refusal:

```haskell
| FeNotConfined        -- ^ the path resolves outside the site root, or through a link
```

`fileExplorerErrResponse` (`API.hs:4972-4979`) gets its arm (500 — the site
handler maps it to the 404 message page itself), and the exhaustive match makes
the compiler name any other site.

- **Local arm** (atomic): `canonicalizePath` the candidate and require it to
  equal `root </> rel` **and** to lie under `root` (the prefix test the remote
  arm already has — round 1 #2: `"sub/.env"` and `"/etc/passwd"` both reached
  the equality check); `getSymbolicLinkStatus` on the resolved path must not
  be a link; `openFd … (defaultFileFlags){ nofollow = True }`; `getFileSize`
  is the returned total; read `len` bytes from `offset` with `hGetSome`. One
  call: no check-then-read window inside the harness process.
- **Remote arm**: **one** shell script, one SSH round trip, over
  `runRemoteStream` (not `runRemoteBytes`, whose 50 KB transport cap is the
  wrong bound here — `Remote.hs:233-240`, `FileExplorer.hs:667`):

  ```sh
  p=<shellQuote candidate>; r=<shellQuote (normaliseRoot root)>
  # normaliseRoot: drop the trailing "/"; a root of "/" becomes "" so that
  # "$r"/ is "/" and the prefix test below works for every root.
  if [ ! -e "$p" ]; then echo ___SEAL_NOTFOUND___; exit 0; fi
  if [ -d "$p" ]; then echo ___SEAL_ISDIR___; exit 0; fi
  c=$(readlink -f -- "$p") || { echo ___SEAL_IO___; exit 0; }
  if [ "$c" != "$p" ] || [ "${c#"$r"/}" = "$c" ]; then echo ___SEAL_NOTCONFINED___; exit 0; fi
  sz=$(stat -c %s -- "$p" 2>/dev/null || stat -f%z -- "$p" 2>/dev/null || echo 0)
  echo "___SEAL_OK___ $sz"; dd bs=<len> skip=<index> count=1 if="$p" 2>/dev/null
  ```

  The header line carries the outcome and, on success, the total size; the
  body is the streamed bytes. `FeNotConfined` is signalled explicitly. The
  root is normalised before the prefix test, so a root of `/` cannot fail
  closed (round 1 #6).
- **Residual (stated §5.2)**: the remote host is untrusted by construction — a
  process there can swap a component between the `readlink` check and `dd`.
  The refusal holds on the local arm; on the remote arm it is best-effort
  against a concurrent actor that already has filesystem access.
- **Serving**: `total` comes from that same call, so `Content-Length` is
  `total` for a non-HTML file and `length (injectSiteBridge …)` for HTML.
  - **Non-HTML**: stream in `adDownloadChunkBytes` chunks via `feReadConfined`
    (the `streamPreview` shape, `API.hs:4730-4746`), memory O(chunk). **No
    ceiling** (operator direction 2) — a 500 MB asset streams.
  - **HTML** (`text/html` by extension only): buffered, because bridge
    injection needs the whole document. `total > siteHtmlCeiling` → the 413
    message page, before reading past the first chunk. Otherwise read the
    remaining chunks, `injectSiteBridge`, send (§5.9).
- **The message page** is a minimal self-contained document generated by
  `siteMessagePage :: MessageKind -> Text -> Text -> Maybe Theme -> ByteString`
  (kind, root, path — **both HTML-escaped** with `escapeHtml`, and placed
  **only as element text** — never inside the `<style>` block or a URL-valued
  attribute), served with `siteMessageCsp` (no scripts), `Content-Type:
  text/html; charset=utf-8`, `nosniff`, `no-store`, `no-referrer`,
  `frame-ancestors 'self'`, no bridge. Inline style with
  `prefers-color-scheme` for light/dark — the frame is opaque-origin and cannot
  read the operator's stored theme choice, and a query parameter would collide
  with the site's own query string; stated at §5.11. Copy:
  - out of site / not confined / missing (404):
    `This page isn't part of <root>: <path>`
  - denied (403): `Seal isn't allowed to read this location.`
  - HTML over the memory bound (413): `This page is too large to preview.`
  - unreadable (502): `Seal couldn't read this file.`
- Response headers for a **file** (the complete list, in this handler only):
  `Content-Type` (table, else `application/octet-stream`),
  `X-Content-Type-Options: nosniff`, `Cache-Control: no-store`,
  `Referrer-Policy: no-referrer`, `Content-Security-Policy: <sitePreviewCsp>`,
  `Cross-Origin-Resource-Policy: cross-origin`,
  `Cross-Origin-Opener-Policy: same-origin`,
  `X-Frame-Options: SAMEORIGIN`, `Vary: Origin`,
  `Access-Control-Allow-Origin: null` (this handler's literal list only; never
  a shared builder; no `Access-Control-Allow-Credentials`), `Content-Length`.
  **No `Content-Disposition`** (the pre-existing unescaped filename at
  `API.hs:4706-4708` is avoided entirely; a filename would force a download or
  interpolate a raw name).

### 2.5 Access control: the token is the credential

The frame's **first** navigation carries the session cookie, but every
subresource an opaque-origin document requests — stylesheet, image, **module
script** (CORS mode), `fetch` — is sent with credentials mode `same-origin`,
which matches nothing, so **no cookie**. Those requests must still be served:

- `accessControlAuthorize` (`AccessControl.hs:339-352`) gains one arm, in the
  `AccessPasskey` case **only** (`AccessUnconfigured` keeps
  `AuthSetupRequired` — a test asserts it): `isSiteContentPath (requestMethod
  req) path = AuthAllow`, where `isSiteContentPath` (§2.2, pure, tested in
  WU-1) requires method `GET` **and** a path of at least five segments
  beginning `["api","files","site"]` with `isSiteIdText` on the fourth.
  Shape only — the handler checks `adFileExplorerEnabled` (403) and the token
  via `spsLookup` (404 message page, identical for an unknown token and a
  known one).
- The preview URL is a **capability**: anyone holding the 128-bit token reads
  that one folder's files until the site is dropped or evicted (a restart
  clears the in-memory store). `Referrer-Policy: no-referrer` keeps it out of
  third-party requests.
- **Log redaction.** `requestTimingMiddlewareWith` (`Server.hs:130-140`)
  builds the logged path through a pure function `redactLoggedPath :: [Text]
  -> Text`: whenever the segments begin `["api","files","site", _]` — **any
  length ≥ 4**, so both GET and DELETE shapes — it logs
  `/api/files/site/<redacted>`. Tested as a pure function with the 4-segment
  DELETE shape and the long GET shape. `Server.hs:137` is the only builder of
  a logged request path (`API.hs:95` notes handler-level logging was removed);
  WU-2 runs one grep for other sinks before merging. (`seal.log` is opened
  `AppendMode` in the CWD — `AppMain.hs:43`, `Logger.hs:64-81` — so the path
  must never carry the id.)

### 2.6 The bridge (`injectSiteBridge`, text constant in `SitePreview`)

Injected before `</body>` in every served HTML **site** document. Runs in the
opaque origin, so it talks to the parent with `targetOrigin = '*'` and the
parent verifies `event.source`.

```js
(function () {
  var PREFIX = "/api/files/site/<siteId>/";            // built from SiteId
  function segs() {
    var p = location.pathname;
    if (p.indexOf(PREFIX) !== 0) return null;
    // DECODED segments: siteUrl re-encodes each one, so reporting the
    // encoded pathname would double-encode ("a%20b.html" -> "a%2520b.html").
    return p.slice(PREFIX.length).split("/").map(decodeURIComponent);
  }
  function report() {
    var s = segs();
    parent.postMessage({ sealSiteNav: { segs: s, search: location.search, hash: location.hash } }, "*");
  }
  window.addEventListener("load", report);
  window.addEventListener("hashchange", report);
  document.addEventListener("click", function (e) {
    var a = e.target && e.target.closest ? e.target.closest("a[href]") : null;
    if (!a) return;
    var u; try { u = new URL(a.getAttribute("href"), location.href); } catch (_) { return; }
    if (u.origin === location.origin && u.pathname.indexOf(PREFIX) === 0) return;   // in-site: default
    if (u.hash && u.pathname === location.pathname && u.search === location.search) return; // #anchor
    e.preventDefault(); window.open(u.href, "_blank", "noopener");
  }, true);
})();
```

- `location.origin` is `"null"` in a sandboxed document; the prefix test is the
  in-site test (an absolute URL never has the string origin `"null"`).
- `segs`, `search` and `hash` are reported as **separate fields**, and `segs`
  is a list — the parent never joins attacker-controlled text into a URL path,
  and never re-splits on a separator the page could have smuggled in.
- `search` is carried (round 1 #4) so a query-bearing link does not reload
  the frame with the query stripped.
- A link outside the site opens a **sandboxed** new tab (the popup inherits
  the sandbox), never a gateway-origin window.
- A page whose own `<meta http-equiv="Content-Security-Policy">` forbids
  inline script loses the bridge: reporting and external-link handling stop,
  and an outside link navigates the frame to the third-party page in the pane.
  Done still closes the frame. Stated limitation (§5.3). Likewise a page with
  the literal `</body>` inside a script string gets the bridge spliced into
  script context — a breakage of that page's own script, never a privilege gain
  (opaque origin).

## 3. Frontend

### 3.1 Core (`frontend/src/core/files/site.ts`)

```ts
export type Nav = {
  segs: string[]          // DECODED segments, as reported by the bridge
  search: string          // "" or "?a=b"
  hash: string            // "" or "#x"
}

export type SiteState =
  | { phase: 'idle' }
  | { phase: 'minting'; root: string }
  | { phase: 'ready'
    ; root: string; siteId: string; warning: string | null
    ; srcUrl: string      // the ONLY thing the iframe's src is set from
    ; navSeq: number      // iframe key; increments on every parent navigation
    ; nav: Nav            // where the frame is, as reported by the bridge
    ; stack: Nav[]        // Back history, cap 50
    ; loaded: boolean }   // first bridge report has arrived
  | { phase: 'no-index'; root: string }
  | { phase: 'failed'; root: string; problem: Problem }

export type SitePreview = Store<SiteState> & {
  open(root: string): void
  navigated(p: unknown): void    // validated report from the bridge
  back(): void
  close(): void                  // DELETE (best effort); state → idle
}
```

- **`srcUrl` vs `nav` — the split that fixes round 1 #13.** The iframe's `src`
  is set from `srcUrl` **only**, and `srcUrl` changes **only** when the parent
  navigates: `open`, `back`, `Try again`. A bridge report updates `nav`,
  `stack`, `loaded` — never `srcUrl` — so following a link inside the frame
  leaves the attribute alone and the frame is **not** reloaded; the page's
  script state survives, which is what WU-5 pins. (A fragment-only navigation
  also does not reload the document, which is why an anchor jump keeps its
  state even though the URL gained a fragment — round 1 #9.)
- **`navSeq` — why `back()` needs it.** After a link followed inside the
  frame, `srcUrl` is still the page the parent last set, so `back()` to that
  entry would re-set the same string and React would leave the attribute alone
  (the frame stays on the linked page while `nav` says otherwise). So the
  iframe also carries `key={navSeq}`, and **every parent-initiated navigation**
  (`open`, `back`, `Try again`) increments `navSeq` and sets `srcUrl`: a
  matching string still remounts the frame at the right page. A bridge report
  never touches `navSeq` (that is the whole point of the split) — the cost is
  that Back is a fresh load, which is what a real Back does anyway.
- **`siteNav(v: unknown): Nav | null`** — the pure guard the parent applies to
  every `postMessage` payload. `segs`: array of ≤ 64 strings, each ≤ 255
  bytes, no `/`, no `\`, no control character, not `.` or `..`; `search`:
  `""` or a string starting `?`, ≤ 512, no control chars; `hash`: `""` or a
  string starting `#`, ≤ 256, same rule. Anything else is ignored. Segments
  are **not** restricted to an ASCII allow-list — a hand-made site has
  `About Me.html` and `café.html` and those must work (round 1 #5).
  Unit-tested.
- `navigated` **does not push when the nav equals the current one** (so the
  first `load` report leaves the stack empty — Back starts `aria-disabled`,
  not a no-op button); pushes otherwise; **caps the stack at 50**; sets
  `loaded = true`.
- `siteUrl(siteId, nav)` returns
  `/api/files/site/${siteId}/${nav.segs.map(encodeURIComponent).join('/')}${nav.search}${nav.hash}`
  — **the single encoder** (per-segment, never a raw join), and the only place
  a URL is built.
- All HTTP via `core/api/files.ts` (`createSite`, `dropSite`) — no new port,
  no `fetch`, no browser globals.
- `open(root)` → `minting` → POST; a sequence number drops a late answer;
  `site_no_index` → `no-index`; other refusal → `failed` with `problemOf`.
- `open(root)` on success sets `srcUrl = siteUrl(siteId, rootNav)`,
  `nav = rootNav`, `stack = []`, `loaded = false`, `navSeq = 1`.
- `back()` pops the stack; sets `srcUrl` to that entry's URL, `nav` to it,
  increments `navSeq`, and sets `loaded = false` (the remounted frame has not
  reported yet, so the working indicator shows until it does — the same rule
  as `ready` with `loaded === false`, §3.2).
- `changed()` (folder changed) = `close()`.

### 3.2 View (`frontend/src/ui/files/SitePreview.tsx`)

One pane component with the house primitives (`.editor` / `.page-head` /
`.editor-body`, `FileView.tsx:80-100`), a `section` with
`aria-label={`Site preview ${root}`}`:

- **Header**: root path as `h2.t-head.wrap` (wraps; a cut-only tooltip per
  `FolderColumn.tsx:17-21`), then a right-hand row: **Back** and **Done**
  (`btn btn-sm`). Back while the stack is empty is `aria-disabled="true"` with
  a guarded click (never `disabled` — `SessionMarkMenu.tsx:123`,
  `SessionMarkMenu.test.tsx:104-105`), `aria-describedby` a **visible** `t-meta`
  line `At the first page.`.
- **Focus**: on open, the pane heading (`tabIndex={-1}`); after **Back** the
  frame; after **Done**, restored in an effect **after** the pane is idle
  (`phase === 'idle'` → the step re-render has happened) to the **Preview
  site** button that started it or to the shown file row — **unless slim has
  hidden the folder column** (`is-slim` + step `editor`, `app.css:27`), in
  which case both targets are `display:none` and `.focus()` is a no-op, so the
  rule is: focus the first *visible* one of (Preview site button, file row,
  the pane's own heading). Round 1 #20.
- **Body**: `<div class="editor-body site-preview">` holding the
  `.files-warning` strip — **in every state**, not just `ready` (round 1 #21),
  with `role="status"` as both house instances have it
  (`FolderColumn.tsx:123`, `FilesPanel.tsx:58`), **derived from the current
  listing** when its path equals `root`, else from `site.warning` (so Refresh
  updates it and slim is not blind) — and
  `<iframe key={navSeq} class="site-frame" title="Preview of <root>"
   sandbox="allow-scripts allow-popups" referrerPolicy="no-referrer"
   src={srcUrl} />`.
  CSS in `app.css` (seal.css is frozen; app.css loads after seal.css —
  `app/main.tsx:4-5` — which is why the `padding`/`gap`/`flex`/`overflow`
  overrides below win over `.editor-body` and its `.is-slim` rule):
  ```css
  .seal .site-preview { padding: 0; gap: 0; overflow: hidden; }
  .seal .site-preview > .files-warning { padding: 8px 16px; margin: 0; }
  .seal .site-preview > .site-frame { flex: 1 1 auto; width: 100%; min-height: 0; border: 0; display: block; }
  .seal.is-slim .steps .site-preview { flex: 1 1 auto; min-height: 60vh; overflow: hidden; }
  .seal .files .list-head { flex-wrap: wrap; row-gap: 4px; }
  /* A control that is aria-disabled must not light up as pressable: the hover and
     active rules of seal.css key on :not([disabled]) only. Scoped to this feature's
     two surfaces — an unscoped .btn rule would restyle every future aria-disabled
     button in the app (round 1 #23). Opacity .6 matches the app.css:189 idiom;
     `transparent` because the button's own background is transparent (seal.css:80). */
  .seal .site-preview .btn[aria-disabled="true"],
  .seal .site-preview .btn[aria-disabled="true"]:hover,
  .seal .site-preview .btn[aria-disabled="true"]:active,
  .seal .files .list-head .btn[aria-disabled="true"],
  .seal .files .list-head .btn[aria-disabled="true"]:hover,
  .seal .files .list-head .btn[aria-disabled="true"]:active {
    opacity: .6; cursor: default; box-shadow: none; background: transparent; border-style: dashed;
  }
  ```
- **`minting`**: the same header with the house working indicator
  (`result is-working` + `.spin`, `states.tsx:43-48`) reading
  `Reading <root>…`; Done becomes **Cancel** (closes; a late answer dropped
  by the sequence number).
- **`ready`, before the first report** (`loaded === false`): the same
  indicator stays, so the pane is never a blank frame while a remote machine
  answers the first file (round 1 #24).
- **`no-index`**: a status panel (`role="status"`, `t-label`, not muted) with
  the requirement's literal on two lines — first sentence `t-label`, second
  `t-meta`: `No index.html in <root>.` / `Choose the folder that holds the
  site and press Preview site.` plus a **Back to folders** button (`close()`).
- **`failed`**: an alert panel (`role="alert"`) branching like `FolderProblem`
  (`FolderColumn.tsx:59-64`): `off` → the gateway-setting wording; `missing` /
  `blocked` / `denied` → no retry, **Back to folders**; `unreachable` /
  `other` → **Try again** (re-`open(root)`) and **Back to folders**.
- **Message listener**: `window.addEventListener('message', …)`; accepts only
  `event.source === frameRef.current?.contentWindow` (never data-only), then
  `siteNav(data.sealSiteNav)`; anything else is dropped. A report updates
  `nav`/`stack`/`loaded` and **never** `srcUrl` (§3.1).

### 3.3 Wiring (`FilesPage.tsx`, `FolderColumn.tsx`)

- `FolderColumn` gains `onPreview?: () => void`, `previewing?: boolean`; when
  `onPreview` is given, a **Preview site** `btn btn-sm` sits left of **Refresh**
  in `.list-head` (`FolderColumn.tsx:91-97`). While `previewing` (a preview is
  open on **this** folder) the button is `aria-disabled="true"` with a guarded
  click and `aria-describedby` a visible `t-meta` line
  `This folder is already being previewed.` — a second press does not re-mint
  or reset the Back stack.
- **Hidden when the explorer is off**: `FilesPage` passes `onPreview` only
  when `useFeature('site-preview')` **and** the folder is not failed with
  `problem.kind === 'off'` (the gateway's "file explorer disabled" 403,
  `problem.ts:14-16`) — and **not while the first listing is still loading**
  (`folder.phase === 'loading' && folder.previous === null`), so the control is
  never offered, even briefly, on a gateway with the explorer off. The
  `aria-describedby` reason line gets an `id`; it sits in the head row beside
  the buttons when there is room and wraps beneath them otherwise (the
  `.list-head { flex-wrap: wrap }` rule). `gatewayFeatures` is a static list (`Stream.hs:659-660`)
  and cannot know the setting, so `site-preview` is the version gate and the
  `off` problem is the enabled gate. (Done-when 7.)
- **Precedence (`file` vs `site`)**: while `site.phase !== 'idle'` the pane
  renders `<SitePreview>` **above** `file`; `open()` does **not** clear `file`,
  and `close()` leaves it untouched — so **Done restores the file that was
  shown**. Choosing a file row while the preview is open **closes the preview
  first**, then shows the file (`showFile`), so a selected row always matches
  the pane. Row highlight: `FolderColumn`'s `shown` is suppressed while a
  preview is open.
- **Step computation (slim)**: `hasPane = file !== null || site.phase !== 'idle'`;
  `step = slim && treeOpen ? 'tree' : hasPane ? 'editor' : 'list'`.
- **Refresh** re-reads the folder (and so the warning strip) and leaves an
  open preview alone: a page re-reads on the next Back or link follow
  (`Cache-Control: no-store`).
- Unmount closes the preview (`DELETE`, best effort); a folder-path change
  closes it.

## 4. Security argument, collected

| Threat | What stops it |
| --- | --- |
| Previewed page reads `seal_session`, or gateway-origin storage | CSP `sandbox` without `allow-same-origin` on every preview response (direct navigation too) and the matching iframe `sandbox`. Opaque origin: no cookies, no storage, no same-origin DOM. |
| Previewed page opens a gateway-origin window | `allow-popups-to-escape-sandbox` is in neither the CSP nor the iframe list; a popup inherits the sandbox. |
| Previewed page calls the Seal API as the operator | Requests are cross-origin with `Origin: null`; `sameOriginVerdict` rejects `Origin: null` for every mutation (`OriginGuard.hs:81-82`). Reads: no ACAO on any route except the site content handler; no `Allow-Credentials`; no credentials sent from an opaque origin. |
| Page links to `../` or to a missing file | `siteRelPath` rejects `..` and any segment holding `/` or `\` (so a percent-encoded slash cannot smuggle a path through); `feReadConfined` refuses links and anything outside the root; every refusal is the escaped message page. |
| Site rooted in a blocked location / workdirs exemption | `spsCreate` runs its own `blockedSegment` on the canonical root; never `unlessBlocked`/`adDownloadAllowBlocked`/`isUnderWorkdirsRoot`. |
| Preview URL used by someone else | 128-bit `siteId`, minted only from an authenticated same-origin POST; `no-referrer`; id redacted from the request log for GET and DELETE shapes (`redactLoggedPath`). |
| Direct navigation to a preview URL | Same CSP sandbox (opaque origin); `Cross-Origin-Opener-Policy: same-origin`; `frame-ancestors 'self'` + `X-Frame-Options: SAMEORIGIN` (only the gateway's own page may frame it). |
| Reflected script in the message page | `escapeHtml` on root and path, placed only as element text; `siteMessageCsp` (`default-src 'none'`, no scripts); no bridge injected. |
| Untrusted `sealSiteNav` message from the frame | `event.source === iframe.contentWindow` first, then `siteNav` strict validation; stack capped at 50; per-segment URL encoding. |
| Unknown file types rendered as HTML | Closed extension table (case-insensitive); unknown → `application/octet-stream` + `nosniff`. |
| Explorer disabled | Checked first in `handleSiteContent` (403); the access-control arm lifts only the session requirement, not the flag; the control is not offered when the folder listing failed `off`. |

## 5. Known limitations (stated, not hidden)

1. **Root-absolute paths do not resolve to site files.** Mounted under
   `/api/files/site/<siteId>/`, so `<a href="/about/">` or
   `<img src="/logo.png">` resolves to the gateway root, not the site root.
   Relative paths work. A distinct origin would fix it, and every
   distinct-origin option was rejected above. A site built with a non-`/`
   base works; one with `/`-rooted links will not load those assets.
   *(NEW REQUIREMENT, declined by default — the Done-when 1 map row carries
   this caveat so the two do not read as contradicting each other.)*
2. **Remote symlink refusal is best-effort.** The remote host is untrusted;
   the one-script check (`readlink -f` compare, then `dd`) is not atomic, so a
   process on that host can swap a component in between. The local arm is
   atomic. Each file is one SSH round trip; assets do not batch.
3. **A page whose own CSP forbids inline scripts loses the bridge**: outside
   links then navigate the frame to the third-party page in the pane; Done
   still closes; Back returns to the last reported in-site page. A page with
   `</body>` inside a script string gets the bridge spliced into that script.
4. **Loopback-any-port mint.** `sameOriginVerdict` accepts any loopback
   host/port (`OriginGuard.hs:86-90`) — pre-existing, shared by every
   mutation: any page served on a local port could mint a preview for a
   non-blocked folder.
5. **Token in browser history** on a direct navigation to a preview URL — not
   scrubbed (`history.replaceState` declined as a NEW REQUIREMENT; the token
   dies with the server process).
6. **A link to an unknown file type** is served `application/octet-stream`;
   the frame stays on its current page (a sandboxed frame cannot download).
   Forms do not submit (no `allow-forms`), with no on-screen feedback — new UI
   for that would be a NEW REQUIREMENT, declined by default.
7. **`about` without a trailing slash** answers a 301 to `about/` — one extra
   request per slash-less directory link.
8. **Blocked names inside the site root are not a defended bound.**
   `siteRelPath` refuses them, but per the operator direction (2026-12-23) this
   is not treated as a security boundary — no re-check runs in the handlers and
   no extra confinement machinery sits behind it. A page that links to a file
   of its own folder whose name is on the blocked list gets that file back.
   (The frozen requirement asks for the refusal; the mechanism it needs is two
   lines in `siteRelPath` and stays. What is *not* claimed is that this is a
   boundary.)
9. **A buffered HTML document is bounded at 32 MiB** (`siteHtmlCeiling`) —
   bridge injection needs the whole document in memory, so a larger HTML page
   gets "This page is too large to preview." Non-HTML files have **no** ceiling
   and stream in `adDownloadChunkBytes` chunks, O(chunk) memory
   (operator direction 2).
10. **A site can be minted at `/` or `$HOME`.** `spsCreate` refuses a blocked
    root and a non-directory, and requires `index.html`, but not a maximal
    root; the capability URL then reads any non-blocked file the gateway can
    read, without a session. Restricting it changes user-facing behaviour —
    NEW REQUIREMENT, declined by default, recorded for the operator.
11. **The message page follows the OS colour scheme, not the stored theme
    choice.** `prefers-color-scheme` in the message page's inline style; the
    opaque-origin frame cannot read `seal.theme` (`core/appearance/theme.ts`),
    and passing it as a query parameter would collide with the site's own
    query string and be reported back by the bridge. A session pinned to Dark
    on a light-OS machine therefore sees Seal's message page in the OS
    palette.

## 6. Work-unit sketch (for the plan)

Every unit updates `seal-harness.cabal` (library `exposed-modules:` / test
suite `other-modules:`) and `test/Main.hs` for any module it adds — per
`AGENTS.md` "Adding a new module"; those two files are merge hotspots, kept
minimal.

1. **WU-1 Pure rules** — `src/Seal/Gateway/SitePreview.hs` (no IO): `mkSiteId`,
   `isSiteIdText`, `siteRelPath`, `siteMediaTypeFor`, `isSiteContentPath`,
   `sitePreviewCsp`, `siteMessageCsp`, `injectSiteBridge`, `escapeHtml`,
   `redactLoggedPath`, `siteHtmlCeiling`;
   `test/Seal/Gateway/SitePreviewSpec.hs` — QuickCheck: escape/blocked
   rejection; a segment containing `/` or `\` is rejected (round 1 #2); `..`
   rejected; CSP full-token list, both literals; injection before `</body>`
   case-insensitively; escaping order; redaction of 4- and 5+-segment shapes;
   **`siteMediaTypeFor` case-insensitivity and `Nothing` for an unknown
   extension** (round 1 #27); **`isSiteContentPath`: GET only, ≥ 5 segments,
   32-hex fourth segment, POST/DELETE refused** (round 1 #26).
2. **WU-2 Store + routes (backend)** — `SitePreview` store (same module),
   `seal-harness.cabal` + `test/Main.hs`; three routes in `API.hs` with the
   handler returning **501** until WU-3 (keeps the unit committable);
   `ApiDeps.adSiteStore` wired in `Command/Serve.hs` beside
   `adFileExplorerEnabled:962`, `= noSitePreviewStore` in every test literal
   (107 lines across 26 files in `test/`, of which `ApiFixtures.hs` 17 and
   `ApiTestHarness.hs` 8); access-control arm (`AccessPasskey` only, GET-only,
   `isSiteContentPath`); `Route.hs`/`OpenApi.hs`; `DispatchRoutes.hs` — the
   `Rest` segment in the vocabulary and `accepts` (§2.3) plus the
   `knownUndeclared` entry; `ApiRouteSpec.hs` 97 → 99;
   `MutationGuardSpec` additions (no ACAO except the site content route; setup
   mode refuses the preview URL); `test/Seal/Gateway/ApiFilesSiteSpec.hs`
   (mint/drop/403/404/setup); one grep for other request-path log sinks.
3. **WU-3 Confined read + serving + bridge** — `feReadConfined` (returns
   `(bytes, total)`) on the three constructors (`FileExplorer.hs`) +
   `FeNotConfined` and its `fileExplorerErrResponse` arm, the one-script remote
   arm; `test/Seal/Tools/Exec/FileExplorerSpec.hs` gains a
   `mkRemoteFileExplorer` block for `feReadConfined` (recording runner asserts
   the script's shape, the `___SEAL_OK__ <size>` header, and the refusal
   sentinels), plus local-arm cases for a link and for a path that resolves
   outside the root; `handleSiteContent` (the trailing-`""` order, headers,
   streaming, the buffered HTML path, 301, message page),
   bridge injection; `test/Seal/Gateway/ApiFilesSiteSpec.hs` additions
   (symlink, missing, unknown token → message page, not-confined, directory→
   index, `about/` literal URL, 301, escaped message page, no CD header,
   **unknown extension → `application/octet-stream` + `nosniff`** — round 1
   #27).
4. **WU-4 Frontend core + view** — `core/api/files.ts` (`createSite`,
   `dropSite`), `core/files/site.ts` + `frontend/src/core/files/site.test.ts`
   (`siteNav` validation incl. non-ASCII and `?`, stack cap,
   no-push-on-same-nav, `siteUrl` single encoding, **`srcUrl` and `navSeq`
   unchanged by a report**, **`back()` increments `navSeq` so a popped URL
   equal to the current `srcUrl` still navigates**), `ui/files/SitePreview.tsx` + `SitePreview.test.tsx`,
   `FolderColumn.tsx` button, `FilesPage.tsx` wiring (step, precedence,
   focus), `gatewayFeatures` entry, `FilesPage.test.tsx` additions (button
   hidden when `off`, **button hidden while the first listing loads**
   — round 1 #28, preview above file, Done restores the file).
5. **WU-5 E2E** — `frontend/e2e/44-site-preview.spec.ts`: real gateway, temp
   site (index.html, app.css, module script, sub/ page, `about/` page with a
   relative image, **a page whose name has a space**, no-index folder, blocked
   link, symlink, **a file with an unknown extension**); asserts render +
   computed style + module ran + link nav + **a page variable survives an
   in-site link** (round 1 #13/#28) + `about` → `about/` 301 + anchors + Back
   + Done + no-index message + 404 literal + isolation (`document.cookie`
   empty, `localStorage` throws, `fetch('/api/lists')` fails) + **slim/narrow**
   preview visible + focus after open/Back/Done. The disabled-explorer case is
   gated by the unit test in `FilesPage.test.tsx`; the e2e additionally builds
   a gateway with `file_explorer_enabled = false` (a new option in
   `frontend/e2e/gateway.ts`) for the control-absent check.
6. **WU-6 Human remote run (Done-when 9)** — before the PR is ready: a person
   runs the preview against a real static site on a remote SSH machine through
   `make serve`/`make dev-frontend`, and records in the PR body **a line per
   done-when item 1–8** with what was seen, plus **the remote machine's OS**
   (the remote arm branches GNU vs BSD `stat`, and WU-3 tests the script only
   as a string — a Linux-only run never exercises the BSD branch). Not
   automatable in CI.

## 7. Risks

- **The isolation clause rests on two literals**: `sitePreviewCsp` and the
  iframe `sandbox`. Both pinned by a full-token-list test, plus the e2e
  isolation check.
- **`Access-Control-Allow-Origin: null` is broad by construction** and lives
  in one handler's header list; a test asserts no other `/api/files/*` route
  sends it.
- **Within `/api/*`, the access-control arm is the only unauthenticated GET
  path besides `/api/health`** (the static bundle is served with no access
  control — `Server.hs:70-75` — and `OPTIONS` is `AuthAllow` on every path,
  `AccessControl.hs:347`, so the claim is scoped to the API surface). Its
  shape rule is `isSiteContentPath`, a pure function tested in WU-1.
- **Test churn**: one `ApiDeps` field — **107 lines across 26 files** in
  `test/` (`rg -c ApiDeps test/`; `ApiFixtures.hs` 17, `ApiTestHarness.hs` 8);
  route count 97→99; one `knownUndeclared` entry plus the new `Rest` segment
  in `DispatchRoutes`; three `FileExplorerHandle` constructors; one
  `FileExplorerErr` constructor; **one `gatewayFeatures` entry — a literal
  list pinned by 6 spec files** (`rg -l gatewayFeatures test/`:
  `ApiPreambleSpec`, `StreamSpec`, `ApiIntegrationSpec`, `ApiRepoAuthSpec`,
  `ApiSessionsNewSpec`, `ToolResultPreviewSpec`), all of which go red when it
  lands. *(Round 1 #25/#29 — the earlier "~53 mentions" figure was wrong and
  had been recorded as fixed.)*
- **Remote transport**: `feReadConfined` must use `runRemoteStream` (the
  `runRemoteBytes` 50 KB cap would truncate every page); the script header
  line carries the outcome and the size (not a `(bytes, bool)` flag).
- **Visual snapshots**: no `frontend/e2e/visual` scene renders `/files`
  (`scene-list.ts`), so the new button and pane churn no snapshot.
- **No new dependency**, `seal.css` untouched, `oxlint` core rules respected
  (logic in `core/files/site.ts`, listener/iframe in the UI view).
- **Chosen extras, not consequences** (round 1 #31): the `DELETE` route +
  `spsDrop` + the 16-slot LRU exist because "multiple previews at once" is out
  of scope and a capability should be releasable when the pane closes — a
  cap-1-replace store with no drop route would be a route constructor smaller.
  `warning` in the mint response is nearly dead (the strip is derived from the
  live listing; the `site.warning` branch is reached only when a Refresh has
  just failed with the preview still open). Both are kept deliberately.
