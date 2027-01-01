# Requirements amendments — static site preview in the file explorer

Appended to
`docs/superpowers/requirements/2026-12-22-file-explorer-static-site-preview-requirements.md`.
That document is frozen; a change to it is recorded here with its approval, and
the frozen body is edited only to point at the amendment.

---

## A1 — no JavaScript, no web fonts, nothing from the internet

**Approved**: 2026-12-23 by the operator, in response to the plan-review-gate
scope findings and under two operator principles: *keep this effort as minimal
as possible*, and *deal with security concerns by subtracting functionality
rather than adding controls*.

**Original text.**

- Scope: "its `index.html` and the pages, stylesheets, scripts, images and
  fonts it links to".
- What the preview does: "Stylesheets apply, scripts run (including ES
  modules), images and fonts draw, and a page's relative `fetch` of a JSON or
  text file returns that file."
- Decided 3: "**May the page reach the outside internet?** Default: **yes** —
  external stylesheets, fonts, CDN scripts and images load as they would on
  any web page."

**Why it changed.** JavaScript is the reason the preview needed its own
isolation machinery at all: a document that can run script must be given an
opaque origin, and an opaque-origin document sends no session cookie on the
requests that matter, which in turn forced a session-less capability URL, a
mint/delete route pair, a per-site store and log redaction of the token. Web
fonts were the one asset type requested in a mode that carries no cookie.
Refusing both removes the machinery instead of defending it.

**What changed.**

1. **No script runs.** The preview never executes JavaScript: served
   `text/html` carries a Content-Security-Policy that forbids script outright
   (`default-src 'none'; img-src 'self'; style-src 'self' 'unsafe-inline'`, in
   the served document's own opaque origin). A page that needs script shows
   what it shows without it.
2. **No web fonts.** `woff`, `woff2`, `ttf` and `otf` are not served as font
   types. A site that relies on a webfont falls back to the browser's own
   fonts.
3. **Nothing from the internet loads.** Decided 3 is now **no**: a previewed
   page loads only files in the previewed folder — no CDN, no remote font, no
   remote image, no analytics beacon. The page's own request has no way out.
4. **Every previewed file is served behind the same session as every other
   file view.** There is no capability URL, no token, and no session-less
   route: the preview's requests are ordinary `/api/files/*` requests carrying
   the session cookie, exactly as the single-file view's are.

**What did not change.**

- **The folder is the whole site.** `../`, blocked names, symlinks and missing
  files are still refused, and still show Seal's message naming the path.
- **Never acts as the operator.** ~~The previewed document still has an opaque
  origin~~ — **Amended A5**: the document is *same-origin* and *scriptless*
  (`sandbox allow-same-origin`, no `allow-scripts`). It cannot read Seal's
  session, cookies or stored data, and cannot call Seal's API — because it
  cannot run script, not because it is opaque.
- **Nothing runs on the execution machine**: no server, no port, no tunnel.
- The sensitive-files warning, the no-`index.html` message, and no generated
  listing.

**Consequences a reviewer should not re-open.**

- A site built on JavaScript (a framework bundle, a client-side router) shows
  its `<noscript>` content or a blank page. This is the approved behaviour.
- A `fetch()` of a JSON file from a page does not happen — there is no script
  to call it.
- A page linking to a CDN stylesheet gets no styles from it; its own
  stylesheets still apply.
- Because nothing is injected into served HTML, no HTML is buffered: every
  served file streams, with no size limit.
- ~~The served-file isolation that remains (the opaque origin) rests on one
  response header~~ — **Amended A5**: the isolation rests on the `<iframe
  sandbox>` attribute *and* one response header, with no bridge script.

---

## A2 — no Back, no new-tab rule, no bridge

**Approved**: 2026-12-23 by the operator, same date and principles as A1.

**Original text.**

- Decided 5: "…in the pane a file is shown in, with its own Back and Done…"
- What the preview does: "**Back** steps back through the pages visited in the
  preview; **Done** closes the preview and returns the pane to what it showed
  before."
- What the preview does: "Absolute URLs to other sites open in a new browser
  tab; the preview never navigates away from Seal."
- What the preview does: "**Refresh** in the folder column re-reads the site: a
  page whose source changed on the machine shows the new version on the next
  Back or link follow."
- Done when 2 and 3 name the anchors and Back.

**Why it changed.** Back needed a script running inside the previewed document
to report where the user had been, and the new-tab rule needed that same script
to intercept clicks. A1 forbids script, so both go.

**What changed.**

1. **No Back.** The preview keeps **Done** (which closes it and restores the
   pane). There is no history inside the preview.
2. **A link to another site simply shows that site.** The pane navigates to it,
   and the page it loads is not the previewed folder's — so it is served by
   whatever else can serve it, or shows Seal's own "isn't part of `<root>`"
   message when the gateway has nothing at that address. The preview does not
   open tabs and cannot promise the preview stays on Seal.
3. **No bridge script.** Nothing is injected into served HTML.
4. **Refresh re-reads the folder**, and (since a page is re-read whenever it is
   served) a changed page shows its new content on the next link follow or on a
   fresh **Preview site** press. The wording "on the next Back or link follow"
   becomes "on the next link follow".
5. **In-page anchors (`#section`) work** — the browser does that itself, with
   no script and no server involvement.

**What did not change.** Opening at `index.html`, `about` and `about/` both
showing `about/index.html`, relative resolution, Done restoring the pane.

---

## A3 — the gate is `file_explorer_enabled`

**Approved**: 2026-12-23 by the operator, same date and principles as A1.

**Original text.** Refusals stay refusals: "With the file explorer switched off
in the gateway (or the gateway behind a non-loopback address without opt-in),
the Preview site control is not offered and no preview can be opened."

**Why it changed.** The non-loopback opt-in that clause describes
(`[gateway] allow_remote_file_explorer`, from the 2026-11-08 file-explorer
design) was never implemented: `rg allow_remote_file_explorer src test config`
is empty, and `mkFailClosedFileExplorer` has no production caller. Honouring
the clause means building a new gate for the whole explorer — a different piece
of work.

**What changed.** The clause reads: "With the file explorer switched off in the
gateway, the Preview site control is not offered and no preview can be opened."

**What did not change.** The preview's gate is the explorer's gate exactly: the
same `file_explorer_enabled` flag, the same machine resolution, the same path
validation, the same refusals. This amendment removes a promise that described
a gate the explorer does not have; it does not widen anything, because a
non-loopback gateway with the flag at its default already serves the whole
explorer.

**Consequence a reviewer should not re-open.** On a non-loopback gateway with
`file_explorer_enabled` at its default, the preview is offered — as the file
explorer already is. Closing the pre-existing non-loopback gap is a separate
issue.

---

## A4 — root-absolute paths are stated as a limitation

**Approved**: 2026-12-23 by the operator, same date and principles as A1.

**Original text.** Done when 1: "…shows that folder's `index.html` rendered,
with its stylesheets, scripts (including ES modules), images and fonts
working."

**Why it changed.** The preview is served under a path, so a site whose asset
URLs are rooted at `/` (`<link href="/style.css">`) resolves them against the
gateway, not against the folder. Relative paths work. Fixing it needs a
distinct origin, which the design rejected (a second listener is a port; a
`*.localhost` origin breaks behind a LAN name or TLS proxy). Saying so is
honest; leaving it out reads as "everything just works".

**What changed.** Done when 1 now says the stylesheets and images **whose URLs
are relative to the page** work, and adds: *a site whose asset URLs are
root-absolute (`/style.css`) will not load them.*

---

## The requirements after A1–A4 (the text the design and plan are measured
against)

For the reader's convenience; the frozen body plus the four amendments above is
the authority.

- **Scope**: show a folder as a rendered page — its `index.html`, the pages and
  stylesheets and images it links to — with no script and with nothing loaded
  from outside the folder.
- **Opens** at the folder's `index.html`; relative paths resolve as on a static
  web server (`about` and `about/` → `about/index.html`); in-page anchors work.
- **Refusals**: `../`, blocked names, symlinks, missing files → Seal's message
  naming the path. The explorer's gate is the preview's gate
  (`file_explorer_enabled`). A file of unknown type is not guessed at.
- **No script runs**; **no webfonts**; **nothing from the internet loads**;
  **no Back**; **no new tab**.
- **Done** closes the preview and restores the pane.
- Works locally and over SSH with nothing listening on the machine.


---

## A5 — the previewed document is same-origin and scriptless

**Approved**: 2026-12-25 by the operator, on a measurement that showed A1's
stated mechanism does not work.

**Original text.** A1, "What did not change": "The previewed document still has
an opaque origin"; and "The served-file isolation that remains (the opaque
origin) rests on one response header".

**Why it changed.** Measured in a real browser (2026-12-25): a `sandbox`ed
document — which is what an opaque origin means — sends its **own** stylesheet
and image requests `Sec-Fetch-Site: cross-site` and **with no cookie**, so the
gateway answers 401 and the page has no styles and no images. The un-sandboxed
control, and `sandbox allow-same-origin`, both arrive `same-origin` with the
session cookie. With script refused (A1), the opaque origin protects nothing
that the absence of script does not already protect.

**What changed.**

1. The previewed document is **same-origin** (it loads its own assets with the
   session, like every other file view — A1 §4) and **scriptless**: the
   `<iframe sandbox="allow-same-origin">` attribute (no `allow-scripts`, no
   `allow-forms`, no `allow-popups`, no `allow-top-navigation`) plus the same
   `sandbox` token in the response CSP.
2. Measured: that attribute **survives navigation** — an iframe so sandboxed
   that navigates to a page carrying a `<script>` does not run it (the control
   without the attribute does). A response CSP binds only the document it is
   delivered with, so the attribute is the load-bearing half.
3. `style-src 'self' 'unsafe-inline'` stays in the literal: a site's own
   `<style>` block and `style=` attributes must apply.

**What did not change.** "Never acts as the operator" holds — by the absence of
script. The folder confinement, the refusals, no-listing, nothing on the
machine: unchanged. Nothing is added to the build; two attributes are added to
the CSP literal and the iframe element.

**Consequence a reviewer should not re-open.** The document can load same-origin
gateway URLs as images/stylesheets (blind — it cannot read them without
script), and a link navigates the pane. Both are stated limitations, not
defects.

---

## A6 — a page opens on the preview origin, in a tab of its own

**Approved**: 2026-12-28 by the operator, in these words: *"Yes, let's make
that amendment. And go ahead and add the missing control. It should appear for
any `.html` file and it should open that file in a new tab."*

**Original text.**

- Decided 5: "Where the preview lives. Default: **in the Files page**, in the
  pane a file is shown in … there is no standalone address for it and **no new
  tab**."
- **A2 §2**: "**A link to another site simply shows that site.** … The preview
  does not open tabs and cannot promise the preview stays on Seal."
- Out of scope: "Rendering HTML in the single-file view (clicking `index.html`
  keeps showing its source)."

**Why it changed.** A1 made the in-pane preview scriptless, which was right for
the gateway's own origin — but a real static site that ships a script renders
dead there. The branch already grew the answer: a **preview origin**, a second
listener on an ephemeral port, where script and internet resources are allowed
because the origin is not the gateway's (a port is part of an origin, the
mutation guard refuses another loopback port as the operator's, and no CORS
header is ever sent). That half was reachable only by `POST
/api/files/site-preview` — no control at all. A capability with no affordance
is not a feature, and the frozen "no new tab" line was written before the
second origin existed.

**What changed.**

1. **A page gets an *Open in new tab* control.** On the Files page, a shown
   file named `*.html` or `*.htm` (any case) gets it in the file pane's
   header, beside **Download** and **Copy path**. It is a real link
   (`target="_blank" rel="noopener noreferrer"`), so the browser opens the tab
   itself — no script, no popup blocker.
2. **The link is the file's own page on the preview origin.** It is a minted
   URL: `POST /api/files/site-preview` with the page's FOLDER as the root and
   the file's name, and the answer's `url`. The folder is pinned server-side
   and the URL carries only a token, so one URL can address exactly one page
   of one folder.
3. **The file's folder is the site root**, as for the in-pane preview. A
   folder whose page is `about/index.html` mints `root = <folder>/about`,
   `file = index.html`.
4. **Where the preview cannot be minted, the control is absent** — the
   preview listener did not bind (503), the file explorer is off, or an older
   gateway. Never a link that does not answer.
5. **The in-pane preview is unchanged.** A1's scriptless preview, **Preview
   site**, **Done** and the "no index.html" message all stand as A1–A5 left
   them. *Open in new tab* sits beside them; the two are not alternatives.

**What did not change.** The confinement and every refusal: `../`, a blocked
name, a symlink and a missing file are refused on the preview origin exactly as
on the gateway origin, because it is the same serving code with the same
`siteRelPath` and canonical-equality checks. A minted `file` is validated by
that same `siteRelPath`, and a path that fails it opens the folder's
`index.html` instead. Nothing runs on the execution machine, no port is
forwarded to it, and the token store is in memory only (a token dies with the
process).

**Security, restated for this half.** The previewed page CAN run script and
CAN reach the internet — that is the point of it, and it is what A1 forbids on
the gateway's origin. The isolation is the origin boundary, not the absence of
script: no CORS header is sent, so a scripted page cannot read a gateway
response; the mutation guard refuses the preview port's `Origin`, so it cannot
mutate the gateway; and its URL names only a token, so it can reach only the
folder that token pins.

**Consequences a reviewer should not re-open.**

- The new tab is a SEPARATE document in a separate origin: it gets no Seal
  chrome, no session, no API. Closing it loses nothing.
- A page opened this way is read once, when the tab loads — **Refresh** in the
  tab re-reads it; there is no live reload.
- A4's limitation stands here too: the preview origin serves the site under
  `/s/<token>/…` and nothing else, so a page whose asset URLs are
  root-absolute (`/style.css`) resolves them to the preview origin outside the
  token and they 404 — exactly as they fail on the gateway origin. Relative
  URLs work on both.
- The token is in the URL in the browser's address bar. It is a capability for
  one folder while the gateway lives; the operator can see it, and nobody
  else does.
