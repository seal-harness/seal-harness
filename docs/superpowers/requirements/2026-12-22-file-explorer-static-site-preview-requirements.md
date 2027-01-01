# Static site preview in the file explorer — Requirements

**Status**: approved 2026-12-22 by the operator — all five flagged defaults
accepted as written. FROZEN — changing a requirement needs an explicit
scope-change request, not a review fix.
**Branch**: `web/static-site-preview`
**Amended 2026-12-23 — see
`2026-12-22-file-explorer-static-site-preview-requirements-amendments.md`
A1–A4** (no JavaScript, no web fonts, nothing from the internet; no Back and
no new-tab rule; the gate is `file_explorer_enabled`; root-absolute asset URLs
are a stated limitation). **A5 (2026-12-25)**: the previewed document is
same-origin and scriptless — `sandbox allow-same-origin`, no `allow-scripts` —
because an opaque-origin document's own stylesheet and image requests carry no
session cookie and fail. **A6 (2026-12-28)**: an `.html` file gets an **Open in
new tab** control that opens that file on the preview origin — the second
listener, a different origin, where script and internet resources are allowed.
**Scope**: the Files page can show a folder on the execution machine as a
rendered website — its `index.html` and the pages, stylesheets, scripts,
images and fonts it links to — without a web server or port forwarding.
**Amended A1**: no script runs, no web font is served, and nothing loads from
outside the folder.

> **What this document is.** The operator's review surface: the complete
> user-facing behaviour of the feature, and nothing else. The baseline every
> design and plan is measured against. ~3 minutes to read.

## Decided (5)

*Accepted by the operator on 2026-12-22 — "defaults — freeze it".*

1. **Can a previewed page act as the Seal operator?** Default: **no** — the
   previewed document is isolated from Seal's own origin: it cannot read the
   Seal session, cookies or stored data, and cannot call Seal's API as you.
   *Consequence:* a site that keeps its own state in cookies or
   `localStorage` starts fresh every visit, and a page that calls its own
   backend (`fetch('/api/…')`) gets nothing.
2. **Confined to the folder being previewed?** Default: **yes** — that
   folder is the site's root; anything above it (`../`), and anything in a
   blocked location (`.env`, `.ssh`, `.seal`, …), is "not part of this site".
   *Consequence:* a site that pulls a shared stylesheet from outside its
   folder won't load that file.
3. **May the page reach the outside internet?** ~~Default: yes~~ —
   **Amended A1: no.** A previewed page loads only files in the previewed
   folder: no CDN, no remote font or image, no analytics beacon.
4. **A folder with no `index.html`?** Default: **no generated listing** — the
   preview says the folder has no `index.html`; you browse to the right folder
   in the folder column and press Preview site there. *Consequence:* a site
   whose start page is named something else (`main.html`) needs its containing
   folder chosen — there is no "start at this file" path.
5. **Where the preview lives.** Default: **in the Files page**, in the pane a
   file is shown in, with its own Back and Done (**Amended A2**: Done only —
   no Back); ~~there is no standalone address for it and no new tab~~
   (**Amended A6**: a page also opens on the preview origin, in a tab of its
   own, from **Open in new tab**). Clicking an `.html` file in the folder list
   still shows its source as today — only Preview site renders a page.
   *Consequence:* you cannot bookmark the preview or give it the whole
   window; external links open in a new browser tab.

## Behaviour

### Opening

With a folder listed on the Files page, a **Preview site** control sits in
the folder column's header, beside **Refresh**. Pressing it shows that folder
as a website in the file pane (where a chosen file normally appears). The
folder you were looking at is the site's root.

The preview works for whichever machine the explorer is showing — the local
machine or a remote execution machine reached over SSH — with nothing started
on that machine, no listening port and no port forwarding.

### What the preview does

- It opens at the folder's `index.html`.
- Following a link on a page shows that page in the preview. Paths are
  relative to the site root, as on a static web server: `about/` and `about`
  both show `about/index.html`; `style.css`, `assets/app.js`,
  `images/logo.png` and `#section` anchors all work as the page intends.
- Stylesheets apply, images draw. **Amended A1**: no script runs (so no ES
  modules and no `fetch`), and no web font is served.
- ~~Absolute URLs to other sites open in a new browser tab; the preview never
  navigates away from Seal.~~ **Amended A2**: a link to another site shows
  that site in the pane; there is no new-tab rule and no promise the preview
  stays on Seal.
- A link to a page outside the site root, to a blocked location, to a symlink
  or to a file that isn't there shows Seal's own short message naming the
  path — a preview page, never a raw error body.
- ~~**Back** steps back through the pages visited in the preview~~
  (**Amended A2**: no Back); **Done** closes the preview and returns the pane
  to what it showed before.
- **Refresh** in the folder column re-reads the site: a page whose source
  changed on the machine shows the new version on the next link follow
  (**Amended A2**: "or Back" dropped).
- Choosing another folder in the folder column closes the preview (the site
  root has changed).

### Refusals stay refusals

The preview serves exactly what the file explorer serves, and refuses exactly
what it refuses:

- A folder carrying the sensitive-files warning still shows that warning, and
  the blocked names are never served — a page that links to `.env` gets the
  "not part of this site" page.
- Symlinks are still not followed.
- With the file explorer switched off in the gateway~~ (or the gateway behind
  a non-loopback address without opt-in)~~, the Preview site control is not
  offered and no preview can be opened (**Amended A3**: the gate is
  `file_explorer_enabled`, as it is for the explorer).
- A file of a type Seal does not know is not guessed at: it is not rendered as
  a page.

## What the user sees

The folder column header, with the new control:

```
Files 12                         [Preview site] [Refresh]
/srv/www
```

The preview in the file pane:

```
/srv/www                                     [Done]
┌──────────────────────────────────────────────────┐
│  My Portfolio                                    │
│  Hello — this is my static site.                 │
└──────────────────────────────────────────────────┘
```

A folder with no `index.html`:

```
No index.html in /srv/www.
Choose the folder that holds the site and press Preview site.
```

A page not in the site:

```
This page isn't part of /srv/www: about/missing.html
```

## Constraints

- **Never acts as the operator.** A previewed page cannot read Seal's session,
  cookies or stored data, and cannot call Seal's API as the operator. It is
  never rendered into Seal's own document — no `innerHTML`, no
  `dangerouslySetInnerHTML`.
- **The folder is the whole site.** Nothing outside the previewed folder is
  reachable through the preview, by path or by link; symlinks are not served;
  blocked names are not served.
- **Nothing runs on the execution machine.** No web server, no listening
  socket, no tunnel, no port forwarding; files are read through the same
  explorer path as every other file view.
- **No polling, no live reload.** The page is read when it is opened or
  re-read by Refresh; nothing re-reads on a timer.
- **The explorer's gate is the preview's gate**: the same enabled flag, the
  same machine resolution, the same path validation, and the same refusals.
- **Works on old servers.** A gateway that doesn't offer the preview simply
  doesn't show the control; the Files page behaves as it does today.

## Out of scope

- Editing, saving or uploading from the preview.
- Server-side behaviour: no scripting on the host, no routes, no API. A site
  that needs a backend does not get one.
- A generated directory listing for folders without `index.html`.
- Rendering HTML in the single-file view (clicking `index.html` keeps showing
  its source) or in the session's file panel.
- Live reload / file watching, multiple previews at once, and previewing a
  folder other than the one the Files page is showing.
- The TUI.

## Done when

1. On the Files page, a listed folder offers **Preview site**, and pressing it
   shows that folder's `index.html` rendered, with the stylesheets and images
   whose URLs are relative to the page working. **Amended A1**: no script runs
   and no web font is served. **Amended A4**: a site whose asset URLs are
   root-absolute (`/style.css`) will not load them.
2. A relative link inside the page shows the linked page in the preview;
   `about` and `about/` both show `about/index.html`; in-page anchors work
   (the browser does that itself — no script needed).
3. ~~Back steps through pages visited in the preview~~ (**Amended A2**: no
   Back); Done closes it and restores the pane.
4. A link to `../…`, to a blocked name, to a symlink, or to a missing file
   shows Seal's message naming the path, and no file outside the folder is
   served.
5. A previewed page cannot read Seal's cookies or stored data, and cannot act
   as the signed-in operator. (Amended A1: it carries no script at all, so
   this is a property of the served document's own origin and CSP.)
6. A folder without `index.html` shows the "no index.html" message, not a
   listing.
7. With the file explorer disabled, the control is absent; the Files page
   otherwise behaves as it does today.
8. It works with the execution machine remote over SSH, with nothing
   listening or started on that machine.
9. `make check` is green, and a person has run the preview against a real
   static site on a remote machine and seen 1–8.

> **Done when, after A1–A4, in the operator's words.** A folder can be shown as
> a rendered page — its `index.html`, the pages it links to, their stylesheets
> and images — with no script, nothing loaded from outside the folder, no
> Back, and the file explorer's own gate.

## Notes for the design phase

Facts established while capturing this — not requirements:

- **Frontend**: `ui/files/FilesPage.tsx` (tree · folder column · file pane),
  `FolderColumn.tsx` (header has Refresh), `FileView.tsx` (one file),
  `core/files/browser.ts` (folder + file state), `core/files/paths.ts`
  (`normalise`, `inside`, `childPath`, `parent`), `core/files/preview.ts`
  (`previewKind`, `IMAGE_PREVIEW_LIMIT` = 32 MiB, `TEXT_PREVIEW_LIMIT` =
  128 KiB). Routes: `core/routes.ts` (`{ page: 'files'; path? }`, kept in the
  query because the gateway logs request paths). There is no `<iframe>`
  anywhere in the frontend today, and no CSP on the SPA.
- **Gateway routes**: `GET /api/files`, `/api/files/content`,
  `/api/files/download` (attachment; `inline=1` only for the image allowlist
  in `Seal.Gateway.MediaType.inlineMediaTypeFor`, with `svgHardeningCsp`),
  `/api/files/stat`, `/api/files/download/manifest`, `/api/files/download/chunk`
  — `Seal.Gateway.API.hs` ~4550–4880, dispatched at ~1190.
- **The explorer handle** is `Seal.Tools.Exec.FileExplorer.FileExplorerHandle`:
  `feListDirectory`, `feListDirectories`, `feReadFile`, `feReadFileBytes`,
  `feStatFile`, `feReadRange`, `feCanonicalize`, `feResolveHome`. Built once
  at boot in `Command/Serve.hs` (~865): local → `mkLocalFileExplorer`, remote
  SSH → `mkRemoteFileExplorer`, otherwise `mkFailClosedFileExplorer`.
  `adFileExplorerEnabled`, `adMediaPreviewBytes`, `adDownloadChunkBytes`,
  `adFileDownloadAllowBlocked`. `checkBlockedPath` / `unlessBlocked`;
  `validateFilePath` + `lexicalCollapse`.
- **Remote read costs**: each SSH read is a round trip; `runRemoteBytes` caps
  at 50 KB, `feReadRange` streams one chunk at a time (`dd bs=chunk
  skip=index count=1`). A page with a dozen assets is a dozen round trips
  unless batched — the explorer's `feListDirectories` shows the batching
  idiom. Chunk size default 4 MiB, viewer ceiling 128 KiB.
- **Media type policy today**: `Seal.Gateway.MediaType` allows only image
  extensions inline, and its header comment states the rule that content from
  the execution machine must never render in the gateway's origin, because
  that origin holds the passkey session (`seal_session` cookie, `HttpOnly`,
  `SameSite=Strict`, `Path=/`). A preview needs a deliberate, narrow amendment
  to that rule — a frame that is *not* the gateway's origin.
- **Path blocklist**: `Seal.Security.Path.blockedNames` = `.env`, `.ssh`,
  `.gnupg`, `.netrc`, `.seal`. The explorer does not follow symlinks
  (`isSymlink` rows are listed, never opened).
- **Existing requirements this touches**: the file explorer design
  (`docs/superpowers/specs/2026-11-08-file-explorer.md`) and the files view
  redesign (`2026-11-12-files-view-redesign-design.md`).
