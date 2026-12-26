# Static site preview in the file explorer — Implementation Plan

> **SUPERSEDED (2026-12-23)**: this plan was written for the pre-amendment
> design and is ~4× the work the amended requirements ask for. The minimal
> design is `docs/superpowers/specs/2026-12-23-file-explorer-static-site-preview-design.md`;
> the plan for it will replace this file once the design gate passes.

**Design**: `docs/superpowers/specs/2026-12-22-file-explorer-static-site-preview-design.md` (APPROVED, design review gate round 4)
**Requirements**: `docs/superpowers/requirements/2026-12-22-file-explorer-static-site-preview-requirements.md` (FROZEN)
**Branch**: `web/static-site-preview`
**Date**: 2026-12-23
**Plan Review Gate**: 3 iterations run — 2 scope questions escalated to the operator (see "Gate status" at the end)

Method: strict TDD per unit. Each unit's RED test is written and **run against
the pre-unit tree, with the recorded failure in the commit message**, before its
implementation. A unit's commit is green: any unit that widens a signature also
updates every call site in the same commit (the repo builds with `-Werror`, the
frontend with `tsc`).

## Starting facts, verified against the tree (not assumptions)

| Fact | Evidence |
|---|---|
| `FileExplorerHandle` has three constructors, all record literals | `FileExplorer.hs:225` (`mkFailClosed`), `:245` (`mkLocal`), `:526` (`mkRemote`) |
| `FileExplorerErr` is a closed sum, matched exhaustively | `FileExplorer.hs:65-75`; the one match is `API.hs:4968-4978` (`\case`, no wildcard) |
| `runRemoteStream` has no 50 KB cap; `runRemoteBytes` does | `Remote.hs:237-240` |
| `remoteReadRange` already solves `dd bs=` and `BS.hGet` (two of U3's three traps) | `FileExplorer.hs:681-700`, with the explanatory comment at `:665-680` — **no header/framing**: it runs `dd` alone (`:812-820`) and drains with `BS.hGet h blockSize` (`:694-695`). The `___SEAL_OK___ <sz>` header line is **new** in U3 (`grep -rn _SEAL_OK src/ test/` is empty) |
| Route table is length-exact; `RouteSeg = Lit \| Cap` derives `Eq` | `DispatchRoutes.hs:50-53`, `:237-246` |
| `SealRoute` file arms + `routeMeta` arms | `Route.hs:165-170`, `:278-283` |
| `expectedRouteCount = 97` | `test/Seal/Gateway/ApiRouteSpec.hs:17` |
| `accessControlAuthorize`'s `AccessPasskey` case is the only session gate | `AccessControl.hs:339-364` |
| `errJson` derives the code from the status; `errJsonCode` takes one | `API.hs:6430-6432`, `:6458-6459` |
| New `ApiErrorCode` needs the golden file too | `test/golden/gateway/error-codes.json`, pinned by `ApiErrorSpec.hs:36-38` |
| `gatewayFeatures` is a literal list; the 6 specs referencing it do **not** fail on an entry being added | `Stream.hs:659-660`; `rg -l gatewayFeatures test/` = 6 files, but they compare against `gatewayFeatures` itself (`StreamSpec.hs:121`, `ApiIntegrationSpec.hs:377`) or use `shouldContain` (`ApiSessionsNewSpec.hs:246`, `ApiRepoAuthSpec.hs:375`, `ApiPreambleSpec.hs:159,249`, `ToolResultPreviewSpec.hs:84`) — so the entry lands with no red test; the pin is **new** |
| `ApiDeps` is constructed in 26 test files (107 lines) | `rg -c ApiDeps test/` |
| `problemOf` maps every 404 to `missing` | `problem.ts:21` (the `off` branch is `:16-17`, reading a message that starts `file explorer disabled`) |
| `ApiError` already carries `code?` | `client.ts:18`, `:55` |
| `useFeature(name)` reads the live feature list | `ui/bind/live.tsx:19-21` |
| `FilesPage` step computation and file/site precedence | `FilesPage.tsx:60`, `:61-72` |
| `FileView`'s `h2` has no `tabIndex` today | `FileView.tsx:87` |
| `seal.css` hover/active key on `:not([disabled])` only | `seal.css:95-96` |
| `.editor-body` is already `position: relative` | `seal.css:236` |
| `adFileExplorerEnabled` is checked first on file routes | `API.hs:4560`, `:4609`, `:4648`, `:4754`, `:4780`, `:4820` (`if not (adFileExplorerEnabled deps) then 403`) |
| **The explorer's gate today is `file_explorer_enabled` alone** | `Serve.hs:868` (`fromMaybe True (gcFileExplorerEnabled gwCfg)`) → `Serve.hs:962` `adFileExplorerEnabled`. The 2026-11-08 design's `allow_remote_file_explorer` non-loopback opt-in (`docs/superpowers/specs/2026-11-08-file-explorer.md:124-135`) was **never implemented** — `rg allow_remote_file_explorer src test config` is empty, and `mkFailClosedFileExplorer` has no **production** caller — only test files use it (17 of them; `Serve.hs:866` is a comment). So the preview inherits the flag that exists and adds **no** new gate — see the note below |
| The explorer is built before `ApiDeps` at boot | `Serve.hs:887-891` (`fileExplorer <- case mExplorerSsh of` → `mkLocalFileExplorer` / `mkRemoteFileExplorer`), `ApiDeps` at `:895`. There is no `mkFileExplorer` |

## File-scope discipline

| Unit | Files (only these) |
|---|---|
| U1 | `src/Seal/Gateway/SitePreview.hs` (new), `test/Seal/Gateway/SitePreviewSpec.hs` (new), `seal-harness.cabal`, `test/Main.hs` |
| U2 | `src/Seal/Gateway/SitePreview.hs`, `src/Seal/Gateway/API.hs`, `src/Seal/Gateway/AccessControl.hs`, `src/Seal/Gateway/Server.hs`, `src/Seal/Gateway/DispatchRoutes.hs`, `src-gateway-types/Seal/Gateway/Types/Route.hs` (`src/Seal/Gateway/Route.hs` is a thin re-export — no edit), `src/Seal/Gateway/OpenApi.hs`, `src/Seal/Gateway/ApiError.hs`, `test/golden/gateway/error-codes.json`, `src/Seal/Command/Serve.hs`, `src/Seal/Gateway/Stream.hs` (the `site-preview` entry — **U2 owns it**), `test/Seal/TestHelpers/ApiTestHarness.hs`, `test/Seal/Gateway/ApiFixtures.hs`, the 24 other `test/` files holding an `ApiDeps` literal (the compiler names them — see U2 step 0), `test/Seal/Gateway/ApiErrorSpec.hs`, `test/Seal/Gateway/ApiRouteSpec.hs`, `test/Seal/Gateway/DispatchRoutesSpec.hs`, `test/Seal/Gateway/MutationGuardSpec.hs`, `test/Seal/Gateway/AccessControlSpec.hs`, `test/Seal/Gateway/ServerSpec.hs` (`redactLoggedPath`), `test/Seal/Gateway/StreamSpec.hs` (the one new `gatewayFeatures` case), `test/Seal/Gateway/SitePreviewSpec.hs` (the store's `spsCreate` cases), `test/Seal/Gateway/ApiFilesSiteSpec.hs` (new), `seal-harness.cabal`, `test/Main.hs` |
| U3 | `src/Seal/Tools/Exec/FileExplorer.hs`, `src/Seal/Gateway/API.hs`, `src/Seal/Gateway/SitePreview.hs`, `test/Seal/Tools/Exec/FileExplorerSpec.hs`, `test/Seal/Gateway/ApiFilesSiteSpec.hs`, `test/Seal/Gateway/ApiFilesSpec.hs` |
| U4 | `frontend/src/core/api/files.ts`, `frontend/src/core/api/files.test.ts`, `frontend/src/core/files/site.ts` (new), `frontend/src/core/files/site.test.ts` (new), `frontend/src/ui/files/SitePreview.tsx` (new), `frontend/src/ui/files/SitePreview.test.tsx` (new), `frontend/src/ui/files/FolderColumn.tsx`, `frontend/src/ui/files/FolderColumn.test.tsx`, `frontend/src/ui/files/FileView.tsx` (the `tabIndex` on the `h2`), `frontend/src/ui/files/FilesPage.tsx`, `frontend/src/ui/files/FilesPage.test.tsx`, `frontend/src/styles/app.css` |
| U5 | `frontend/e2e/44-site-preview.spec.ts` (new), `frontend/e2e/gateway.ts` (`file_explorer_enabled` option) |
| U6 | none (a human run; no code) |

`seal-harness.cabal` and `test/Main.hs` are merge hotspots: keep edits minimal
and rebase before opening the PR (AGENTS.md).

## U1 — the pure rules (`Seal.Gateway.SitePreview`)

Depends on: none. File scope: the new module + its spec + the cabal wiring.

**RED (write first, run, record the failure)**
- `SitePreviewSpec`:
  - `siteRelPath [ "a", "b" ]` → `Right ["a","b"]`;
  - rejects any segment containing `/` (`"sub/.env"`) or `\`, any control char, any
    `"."`-or-`".."`? `"."` is **dropped**, `".."` is `Left`; rejects every
    `blockedNames` entry (`Path.hs:53-54`);
  - `""` is dropped by `siteRelPath` (an interior `""` too), and a **trailing**
    `""` is the caller's to consume before it (`§2.2`);
  - `siteMediaTypeFor`: `"a.CSS"` → `Just "text/css"` (case-insensitive),
    `"x.unknown"` → `Nothing`, and every name in the closed table maps;
  - `isSiteContentPath`: `GET` + ≥5 segments + 32-hex 4th → True; `POST`/`DELETE`
    → False; a 4-segment path → False; a non-hex 4th → False;
  - `sitePreviewCsp` and `siteMessageCsp`: **full token lists** asserted
    (no `allow-same-origin`, no `allow-popups-to-escape-sandbox`, no `allow-forms`);
  - `injectSiteBridge`: inserts before the **last** `</body>` ASCII
    case-insensitively, else appends; the prefix carries the `SiteId`;
  - `escapeHtml`: `&` replaced **first**, then `< > " '`;
  - `redactLoggedPath`: both shapes — 4 segments (DELETE) and 5+ (GET) → `/api/files/site/<redacted>`;
  - `mkSiteId` on `generateToken 16` text is accepted by `isSiteIdText`; a
    non-hex or wrong-length string is rejected;
  - `siteHtmlCeiling == 33554432` (the `adMediaPreviewBytes` number);
  - **the iframe `sandbox` literal** `"allow-scripts allow-popups"` is pinned
    **on the TS side**, not here: `SitePreview.test.tsx` reads
    `ui/files/SitePreview.tsx` with `readFileSync` and asserts the literal (the
    precedent is `frontend/src/styles/tokens.test.ts:1,29`). A Haskell constant
    cannot be imported by TypeScript, so do not export one.
- Run `make test`, record the failures, commit the RED test with that message.

**Change**
- New module `Seal.Gateway.SitePreview` with those pure functions only (no IO).
- Add it to `seal-harness.cabal` (library `exposed-modules:` beside
  `Seal.Gateway.MediaType` at `:315`) and the spec to the test suite
  `other-modules:` (beside `Seal.Gateway.MediaTypeSpec` at `:599`), plus
  `test/Main.hs` (import + `Seal.Gateway.SitePreviewSpec.spec`).

**DoD**
- [ ] RED tests existed and failed before the change
- [ ] `make build` clean; `make test` green; `make lint` no hints

## U2 — the store, the routes, the access-control arm

Depends on: U1. File scope: see the table — the compiler names the `ApiDeps` files.

**Change**
0. **Every `ApiDeps` literal site — the compiler is the authority.** Add
   `adSiteStore :: SitePreviewStore` to `ApiDeps`; run `make build` and fix
   **every** error it names in this same commit. The 26 files from
   `rg -c ApiDeps test/` (107 lines) are the expected superset; `ApiFixtures.hs`
   (17) and `ApiTestHarness.hs` (8) are the bulk. In the harness pass
   `noSitePreviewStore`; in `Command/Serve.hs` choose
   `newSitePreviewStore fileExplorer` when `fileExplorerEnabled` else
   `noSitePreviewStore` (at `Serve.hs:887-891`, before `ApiDeps` at `:895`).
   Record the actual fixed list in the commit message.
1. `SitePreview` store in the same module (now with IO):
   `newtype SiteId = SiteId Text` (`mkSiteId`, `isSiteIdText`), `SiteMintErr`
   (the 5 constructors from §2.1), `SitePreviewStore { spsCreate, spsLookup,
   spsDrop }`, `newSitePreviewStore :: FileExplorerHandle -> IO SitePreviewStore`,
   `noSitePreviewStore` (`spsLookup → Nothing`, `spsCreate → Left SiteDisabled`,
   `spsDrop → pure ()`). `spsCreate`: `feCanonicalize` the root →
   `blockedSegment` on the canonical root (never `unlessBlocked` /
   `adDownloadAllowBlocked` / `isUnderWorkdirsRoot`) → `feListDirectory` (not a
   dir → `SiteNotADirectory`; no `index.html` → `SiteNoIndex`) → store.
   Cap 16, LRU-evict; no idle field (§2.1).
2. Routes in `API.hs` (`:1192-1210`, after the literal `["api","files",…]` arms):
   - `POST /api/files/site` — mint; `guardApplies` + `sameOriginVerdict` already
     guard mutations; 200 `{"siteId","root","warning"}`; the refusal mapping
     from `SiteMintErr`; **403 JSON with the `file explorer disabled` prefix**
     when `adFileExplorerEnabled` is False (the frontend `problemOf` reads that).
   - `DELETE /api/files/site/<siteId>` — 204, idempotent.
   - `GET /api/files/site/<siteId>/<rel…>` — **501 Not Implemented in this
     unit** (the handler is U3); this keeps the unit committable.
3. `accessControlAuthorize` (`AccessControl.hs:339-364`): one arm in the
   `AccessPasskey` case **only** — `isSiteContentPath (requestMethod req) path =
   AuthAllow`. `AccessUnconfigured` keeps `AuthSetupRequired`.
4. **Write** `redactLoggedPath :: [Text] -> Text` (it does not exist yet —
   `grep -rn redactLoggedPath src/ test/` is empty) and call it from the one
   request-path log builder, `requestTimingMiddlewareWith` (`Server.hs:130-140`,
   the path built at `:137`). In U1 it is a pure function with its own spec;
   here it is wired in.
5. Route bookkeeping: `SealRoute` gains `RouteFilesSiteCreate`,
   `RouteFilesSiteDrop` (`Types/Route.hs:165-170`), `routeMeta` arms (`:278-283`),
   `OpenApi.hs:151-156` arms, `allRoutes` (`:381+`); `expectedRouteCount` 97 → 99;
   **and the three arms go into `dispatchRoutes` (`DispatchRoutes.hs:73-196`)**:
   `rt "POST" [Lit "api", Lit "files", Lit "site"]`,
   `rt "DELETE" [Lit "api", Lit "files", Lit "site", Cap]`, and
   `rt "GET" [Lit "api", Lit "files", Lit "site", Cap, Rest]` — without them
   `DispatchRoutesSpec.hs:51-54` ("declared but not dispatched") goes red on both
   `SealRoute` constructors;
   `DispatchRoutes.hs` — add the `Rest` constructor to `RouteSeg`, the pointwise
   `accepts`/`shadows` rule from §2.3, **both** renderers
   (`renderDispatchRoute` `:199-204`, `renderMethodAndPath` `:208-212`). The
   `knownUndeclared` entry
   `rt "GET" [Lit "api", Lit "files", Lit "site", Cap, Rest]` goes in
   **`test/Seal/Gateway/DispatchRoutesSpec.hs:134`**, where that list lives (it
   is a test-side allow-list, not a source symbol).
6. `gatewayFeatures` (`Stream.hs:659-660`) gains `"site-preview"` (this is the
   version gate). **Nothing goes red from the addition** — the 6 specs compare
   against `gatewayFeatures` itself or use `shouldContain` — so the RED test is
   a **new** one in `StreamSpec.hs`: `gatewayFeatures \`shouldContain\`
   ["site-preview"]` (write it first, run it, record the failure). Add no edit
   to the other five.
7. `ApiError.hs`: a new `ApiErrorCode` constructor `ErrSiteNoIndex`
   (`apiErrorCodeText → "site_no_index"`), and `test/golden/gateway/error-codes.json`
   regenerated so `ApiErrorSpec.hs:36-38` passes; the mint's 404 uses
   `errJsonCode status404 ErrSiteNoIndex`.

**Note — the explorer's gate is `file_explorer_enabled`, and that is the gate
the preview inherits. Do not add a loopback check.** The requirements' "or the
gateway behind a non-loopback address without opt-in"
(`requirements:91-93`) describes the 2026-11-08 explorer design's
`allow_remote_file_explorer` opt-in
(`docs/superpowers/specs/2026-11-08-file-explorer.md:124-135`), which was
**never implemented** — `rg allow_remote_file_explorer src test config` is
empty, and `mkFailClosedFileExplorer` has **no production caller** — only
test files use it (17 of them, e.g. `ApiFilesSpec.hs:106`, `MutationGuardSpec.hs:254`,
`ApiTestHarness.hs:702`), and `Serve.hs:866` is a comment, not a call. The preview adds no gate and
widens nothing: a non-loopback gateway with the flag at its default already
serves the whole explorer today. Closing that pre-existing gap is a separate
issue; this plan records it rather than fixing it.

**RED**
- `ApiFilesSiteSpec`: mint 200 (and its body carries `siteId`, `root` **and
  `warning`**) / `site_no_index` 404 (code in body) / `blocked_path` 403 /
  disabled 403 JSON with the `file explorer disabled` prefix / DELETE 204
  idempotent / unknown token 404; **the mint's input edges** — a missing, empty
  or non-string `root` → 400; **every `SiteMintErr` mapped** — `SiteDisabled` →
  the 403 JSON, `SiteNotADirectory` → 400, `SiteBlocked` → 403 `blocked_path`,
  `SiteNoIndex` → the 404 code, `SiteReadFailed` → 502 (a fail-closed explorer
  answers `FeDisabled` on every call, so a gateway with the explorer switched
  off by a **non-loopback** bind reaches this path too — the flag, not a
  separate loopback check, is what carries it: see the note below);
- `AccessControlSpec`: a GET of the site path is `AuthAllow` in `AccessPasskey`;
  a POST or DELETE of it is not; setup mode refuses it;
- `DispatchRoutesSpec`: the Rest shadowing case (a hypothetical literal arm under
  the prefix **is** reported; a 3-segment arm is **not**);
- `MutationGuardSpec`: no ACAO on any other `/api/files/*` route;
  `sameOriginVerdict` rejects `Origin: null` for the mint;
- `SitePreviewSpec`: the store's `spsCreate` refusals (a blocked root → `SiteBlocked`,
  a non-directory → `SiteNotADirectory`, no index → `SiteNoIndex`), and the cap-16
  LRU eviction;
- `ServerSpec`: `redactLoggedPath` on both shapes.

**DoD**
- [ ] every RED test failed before the change
- [ ] `make check` green; the content arm answers 501 (until U3)

## U3 — `feReadConfined`, serving, the bridge

Depends on: U2. File scope: `FileExplorer.hs`, `API.hs`, `SitePreview.hs`, the 3 specs.

**Change**
1. `FileExplorerHandle` gains
   `feReadConfined :: FilePath -> FilePath -> Integer -> Int -> IO (Either FileExplorerErr (ByteString, Integer))`
   plus a new `FileExplorerErr` constructor `FeNotConfined`; all three
   constructors (`:225`, `:245`, `:526`) gain the field; `fileExplorerErrResponse`
   (`API.hs:4968-4978`) gains the `FeNotConfined` arm.
   - **Local arm**: `canonicalizePath` → equal `root </> rel` **and** under
     `root` → `getSymbolicLinkStatus` not a link → **`isDirectory → Left
     FeIsDirectory`** → `openFd` with `nofollow` → `getFileSize` → `hGetSome`.
   - **Remote arm**: one script, one round trip over `runRemoteStream`. Two of
     the three traps are copied from `remoteReadRange` (`FileExplorer.hs:671-687`):
     constant `dd bs=<chunkCap>` (never the caller's `len` — `skip=` is in
     blocks), and `BS.hGet` not `hGetSome` (`:694-695`). The third is **new
     here**: `remoteReadRange` has no header line at all, so framing the
     `___SEAL_OK___ <sz>` sentinel off the binary body (read to its newline,
     then exactly `len` bytes) is new code and needs its own test. Root
     normalised (`/` → empty prefix).
2. `handleSiteContent` in `API.hs`: the §2.4 flow — enabled check → `spsLookup`
   → **trailing-`""` test before `siteRelPath`** → read → `FeIsDirectory` 301
   (`rawPathInfo <> "/"`, same header list) / each refusal → the message page.
   Non-HTML streams in `adDownloadChunkBytes` chunks, **no ceiling**; HTML is
   buffered, `total > siteHtmlCeiling` → 413 message page, else
   `injectSiteBridge`. The header list is §2.4's, complete.
3. `siteMessagePage` in `SitePreview.hs`: escaped root + path as element text
   only, `siteMessageCsp`, `prefers-color-scheme`, no bridge.

**RED**
- `FileExplorerSpec`: local arm — a symlink → `FeNotConfined`; a path resolving
  outside the root → `FeNotConfined`; a directory → `FeIsDirectory`; a plain
  read → the bytes **and** the total; **a 0-byte file → `Right
  (BS.empty, 0)`, not an error** (the copy-from idiom `localReadRange` at
  `FileExplorer.hs:458-471` returns `Left (FeIo "read past EOF")` when
  `offset >= total`, which would make an empty `.css`/`.js`/`index.html` a 502
  message page — so `feReadConfined` must treat `total == 0` as an empty
  success in **both** arms); remote arm (recording runner) — the script
  shape, the `___SEAL_OK___ <size>` header, each sentinel, `dd bs=` constant;
- `ApiFilesSiteSpec`: the 301 for a directory (`about` → `about/`), the
  `about/` literal URL → `about/index.html`, `FeNotFound` → 404 message page,
  unknown token → the message page (not raw `text/plain`), a blocked name → the
  404 message page, **a symlink → `FeNotConfined` → the 404 message page**
  (Done-when 4), **`FePermissionDenied` → 403 message page**, **`FeExec` → 502
  message page**, an unknown extension → `application/octet-stream` +
  `nosniff`, a non-HTML file **larger than one chunk** streams whole,
  `total > siteHtmlCeiling` → 413, no `Content-Disposition`, **`Cache-Control: no-store`
  present on a served file and on a message page**, the escaped
  message page, a site rooted at `/` serves a file.

**DoD**
- [ ] RED tests failed before the change
- [ ] `make check` green; the content arm no longer answers 501
- [ ] `rg 'FileExplorerHandle \{' test/` still empty (no test-literal churn —
      the suite builds via the constructors, `ApiFilesSpec.hs:41-45`)

## U4 — the frontend core, the view, the wiring

Depends on: U1-U3 (the routes answer). File scope: see the table.

**Change**
1. `core/api/files.ts`: `createSite(ports, root)`, `dropSite(ports, siteId)` — via
   `core/api/client.ts` only (no new port, no `fetch`).
2. `core/files/site.ts`: `Nav`, `OutOfSite`, `SiteState` (with `srcUrl`,
   `navSeq`, `nav`, `stack`, `loaded`, `outOfSite`), `SitePreview` store
   (`open`, `navigated`, `back`, `dismissRefusal`, `close`), `siteNavReport`
   (the one guard), `siteUrl` (the single encoder), `rootNav = { segs: [''],
   search: '', hash: '' }`; `open`/`back` set `srcUrl`, bump `navSeq`, reset
   `loaded`; **a report never touches `srcUrl`/`navSeq`**; the `site_no_index`
   branch is **code-based**, not status-based.
3. `ui/files/SitePreview.tsx`: the §3.2 view — the header
   `<div class="page-head site-preview-head">` with Back/Done, the warning strip
   in every state (`role="status"`), the always-mounted iframe
   (`key={navSeq}`, `sandbox="allow-scripts allow-popups"` as a literal — a
   TS module constant the spec asserts by reading this file), the `loaded === false`
   overlay indicator, the `outOfSite` overlay with Dismiss, the `minting`
   indicator with Cancel, the `no-index` and `failed` panels; focus on open /
   after Back / after Done (slim-safe, effect in `FilesPage`).
4. `ui/files/FolderColumn.tsx`: the **Preview site** button when `onPreview` is
   given, `data-preview="true"` on `.list-head`, `aria-disabled` + a visible
   `aria-describedby` reason when `previewing`.
5. `ui/files/FilesPage.tsx`: pass `onPreview` only when
   `useFeature('site-preview')` and the folder is not `off` and the first
   listing is not loading; `<SitePreview>` above `file` while
   `site.phase !== 'idle'`; step computation; Done restores the file; closing
   a preview on a folder change / unmount; `FileView`'s `h2` gains `tabIndex={-1}`.
6. `styles/app.css`: the §3.2 block (scoped selectors only, `data-preview`
   gate, the two overlays).

**RED**
- `core/files/site.test.ts`: `siteNavReport` validation (non-ASCII, `?`, `''`
  allowed, neither shape → null); the stack cap 50; no-push-on-same-nav;
  `siteUrl` single encoding; `srcUrl`/`navSeq` unchanged by a report; `back()`
  bumps `navSeq`.
- `ui/files/SitePreview.test.tsx`: the round-2 #26 list — **the iframe
  `sandbox` literal `"allow-scripts allow-popups"` asserted by reading
  `SitePreview.tsx` with `readFileSync`** (the precedent is
  `styles/tokens.test.ts:1,29`; a plain render assertion cannot see a
  source-level literal, and no Haskell constant can cross into TS); strip +
  `role="status"` in every state; the indicator until the first report with the frame mounted
  and cleared by `load`; Back `aria-disabled` + its reason at the root, enabled
  after a link; the scoped CSS reaching the header Back; focus after
  open/Back/Done in slim; minting's Cancel; `no-index` + Back to folders;
  the `failed` branches; the code-based detection; the `outOfSite` overlay
  naming the href as written, not navigating the frame, a control char refused;
  **an absolute external link calls `window.open` with `_blank` and `noopener`**
  (the requirement's "absolute URLs to other sites open in a new browser tab")
  — asserted against a stubbed `window.open`.
- `ui/files/FilesPage.test.tsx`: **wrap every render in `LiveProvider`** — the
  page will call `useFeature('site-preview')`, and `useFeature` → `useLive()`
  throws outside the provider (`ui/bind/live.tsx:12-15,19-21`); all 5 renders in
  that spec today wrap only `PortsProvider` (`:42,51,59,67,76`) and TypeScript
  will not catch it. Then: button hidden when `off`; hidden while the first
  listing loads; preview above file; Done restores the file; **a folder change
  closes the preview**; **unmount closes the preview**.

**DoD**
- [ ] every RED test failed before the change
- [ ] `npm test` green (oxlint + vitest); `make check` green
- [ ] `seal.css` untouched

## U5 — the end-to-end test

Depends on: U4. File scope: the new e2e spec + `gateway.ts`.

**Change**
- `frontend/e2e/44-site-preview.spec.ts`: real gateway, a temp site with
  `index.html`, `app.css`, a module script, a `sub/` page, an `about/` page
  with a relative image, a page whose name has a space, a no-index folder, a
  blocked link, a symlink, a file with an unknown extension; assert render +
  computed style + the module ran + link nav + **a page variable survives an
  in-site link** + `about` → `about/` 301 + anchors + Back + Done + the no-index
  message + the 404 literal + **the `../x.html` out-of-site message in the pane,
  no new tab, the frame unchanged** + isolation (`document.cookie` empty,
  `localStorage` throws, `fetch('/api/lists')` fails) + slim/narrow + focus
  after open/Back/Done + **Refresh: change the file on disk, press Refresh,
  then follow a link — the new content is shown** (the requirement's Refresh
  clause; `no-store` is what makes it work, so this is the case that proves it)
  + **choosing another folder in the folder column closes the preview**.
- `gateway.ts`: a `file_explorer_enabled` option for the control-absent check.

**DoD**
- [ ] `make e2e` green for this spec

## U6 — the human remote run (Done-when 9)

Depends on: U5. No code.

Before the PR is ready: a person runs the preview against a real static site on
a remote SSH machine through `make serve` / `make dev-frontend`, and records in
the PR body **a line per done-when item 1–8** with what was seen, plus **the
remote machine's OS** (the remote arm branches GNU vs BSD `stat`). Not
automatable in CI.

**Verification (the checkable artefact — the PR body is the record)**
The PR's *How this was verified* section carries this table filled in, one row
per done-when item, a reviewer reads it:

```
Remote machine: <host, OS>   Site: <path or URL>   Command: make serve
1 render index.html + css/js/modules/images/fonts — seen: …
2 relative link; about and about/ → index.html; anchors — seen: …
3 Back / Done — seen: …
4 ../, blocked, symlink, missing → Seal's message — seen: …
5 no cookies/storage, cannot act as the operator — seen: …
6 no index.html → message — seen: …
7 explorer disabled → control absent — seen: …
8 remote over SSH, nothing listening — seen: …
```

**DoD**
- [ ] the table above is in the PR body, every row filled, none saying "looks fine"
- [ ] the remote machine's OS is recorded (the remote arm branches GNU vs BSD `stat`)
- [ ] the site used is a real static site, not a test fixture
- [ ] any row the person could not run says "not run", not implied
- [ ] `make check` is green on the pushed commit (the one that was run)

## Done-when → plan item

| Requirement (Done when) | Covered by |
|---|---|
| 1 render `index.html`, css/js/modules/images/fonts | U3 (`siteMediaTypeFor`, serving) → U4 (the view) → U5 (computed style, module ran) |
| 2 relative link; `about`/`about/` → `index.html`; anchors | U3 (301, trailing-`""` order) → U4 (`siteUrl`, `siteNavReport`, the bridge) → U5 |
| 3 Back / Done | U4 (`stack`, `back`, `navSeq`) → U5 |
| 4 `../`, blocked, symlink, missing → Seal's message | U1 (`siteRelPath`) → U3 (`FeNotConfined`, message page) → U4 (`outOfSite`) → U5 |
| 5 no cookies/storage, cannot act as the operator | U1 (CSP literals) → U3 (headers) → U4 (iframe `sandbox`) → U5 (isolation) |
| 6 no `index.html` → message | U2 store `SiteNoIndex` → U4 `no-index` → U5 |
| 7 explorer disabled → control absent | U2 (the flag gates the store + mint 403) → U4 (`off` + `useFeature`) → U5 (`gateway.ts` option) |
| 8 remote over SSH, nothing listening | U3 (one-script arm) → U6 |
| 9 `make check` green + a person ran it on a remote machine | U1–U5 + U6 + the PR body |

## Verification

- `make check` (build + test + lint + frontend unit + lint) after every unit
- `make e2e` in U5
- **manual (Done-when 9)**: U6, recorded in the PR body

## Rollback

Single revert of the unit commits (U1→U5 in reverse). No persisted-format
change: the store is in-memory only, the new `ApiDeps` field is compile-time
only, the new route is additive, and `gatewayFeatures` is a capability list an
older frontend ignores. So a revert needs no data migration.

## Gate status

Plan Review Gate: **ESCALATION — iteration 3 of 3 exhausted.**

| Iteration | Feasibility | Completeness | Scope & Alignment |
| --- | --- | --- | --- |
| 1 | FAIL | FAIL | PASS |
| 2 | timeout | FAIL | FAIL |
| 3 | FAIL | FAIL | FAIL |

Each round's findings were fixed and the plan re-reviewed by three **fresh**
reviewers. The residue below is escalated to the operator, per the gate's
3-iteration rule.

### Fixed across the three rounds

| # | Finding | Where |
| --- | --- | --- |
| 1 | `siteFrameSandbox` was a Haskell constant a TS view cannot import | U4: literal in the view, pinned by `readFileSync` (`tokens.test.ts:1,29` precedent) |
| 2 | `remoteReadRange` has no header line — only 2 of the 3 traps are precedent | U3: the `___SEAL_OK___ <sz>` framing is **new code**, needs its own test |
| 3 | "the 6 `gatewayFeatures` specs go red" was false — they compare to self or use `shouldContain` | U2 step 6: the RED pin is a **new** `StreamSpec` case |
| 4 | File-scope tables double-claimed `Stream.hs` and the 6 specs | table: U2 owns `Stream.hs` + `StreamSpec`; U4 no longer claims them |
| 5 | U2's RED needed files its scope omitted (`SitePreviewSpec`, `ServerSpec`) | table: added to U2 |
| 6 | U6 had no DoD and no checkable verification | U6: a filled-in table in the PR body + 5 checkboxes |
| 7 | `knownUndeclared` is a test-side symbol | U2: `DispatchRoutesSpec.hs:134`, not the source module |
| 8 | `redactLoggedPath` does not exist yet | U2 step 4: "**Write** it", not "wire it" |
| 9 | `problemOf`'s 404 branch is `:21`; the `off` branch `:16-17` | facts table |
| 10 | `mkFileExplorer` is a fabricated symbol | facts table: the real boot code at `Serve.hs:887-891` |
| 11 | "`mkFailClosedFileExplorer` has no caller outside its module" — 17 test files call it | facts table + the note: "no **production** caller" |
| 12 | `FileExplorerErr` is `:65-75`; `remoteReadRange` is `:681-700` | facts table |
| 13 | Mint's input edges untested: missing/empty/non-string `root`, and every `SiteMintErr` mapping | U2 RED |
| 14 | The symlink / denied / unreadable message pages were mapped but not pinned | U3 RED |
| 15 | An external link's new tab had no test | U4 RED (`window.open` stub) |
| 16 | **A 0-byte file** would 502 via the `localReadRange` idiom (`offset >= total → FeIo`) | U3 RED: a 0-byte file is `Right (BS.empty, 0)` on both arms |
| 17 | `FilesPage.test.tsx`'s renders have no `LiveProvider`, but the page will call `useFeature` | U4 RED: wrap all 5 renders |
| 18 | The three new arms were never added to `dispatchRoutes` → `DispatchRoutesSpec:51-54` red | U2 step 5: the three `rt` rows named |

### Escalated (iteration 3/3) — the operator decides

| # | Finding | Reviewer | The tension | Recommendation |
| --- | --- | --- | --- | --- |
| E1 | `DELETE /api/files/site/<id>` + the 16-slot LRU store + `dropSite` are "chosen extras" (the design's own words, §7) and the requirements put "multiple previews at once" out of scope | Scope | **The design gate approved these at round 4** (CTO: "recorded as chosen extras, not smuggled"). The UI only ever opens one preview, so a cap-1-replace store with no `DELETE` route meets every Done-when and is one route constructor smaller (`expectedRouteCount` 97→98). **Changing it means editing the approved design**, which is why this is an operator call, not a plan fix | `DROP` the `DELETE` route, `spsDrop`, the 16-slot LRU and `dropSite`; cap-1 replace on mint. Smaller, and no requirement is lost. **Default: keep as designed** |
| E2 | `redactLoggedPath` + its spec + the `Server.hs` wiring are "requirement-less work" and allegedly contradict operator direction 1 | Scope | **I rebut this one.** Direction 1 is about *name blocking* ("no further hardening **around it**"), not logging; and what `redactLoggedPath` protects is the **128-bit capability token** written into `seal.log` (opened `AppendMode` in the CWD, `AppMain.hs:43`). That is a security control the **Security reviewer approved** at design gate round 1. Removing it to satisfy a scope gate would ship the token into a plaintext log file | **Keep.** Do not cut |
| E3 | The frozen requirements' "or the gateway behind a non-loopback address without opt-in" (`requirements:91-93`) is not implemented, and the plan records that rather than fixing it | Scope | The clause describes the 2026-11-08 explorer design's `allow_remote_file_explorer` opt-in, which was **never implemented** (`rg` over `src test config` is empty). The preview inherits the flag that exists — per the constraint "the explorer's gate is the preview's gate" — and adds no gate and widens nothing. But the frozen baseline says changing a requirement needs an **explicit scope-change request**, not a plan note | **Record the scope change**: either (a) accept the plan's note (the preview inherits `file_explorer_enabled`, as every other `/api/files/*` route does today), or (b) ask for the pre-existing non-loopback gate to be built as part of this work — which would also change the explorer's existing behaviour. **Default: (a)**, and a separate issue for the pre-existing gap |

**The plan is executable and, apart from E1/E3, complete.** E1 and E3 are
scope questions for a human — the requirements document is frozen and the
design was approved, so neither is a call a reviewer or the planner should
make alone.
