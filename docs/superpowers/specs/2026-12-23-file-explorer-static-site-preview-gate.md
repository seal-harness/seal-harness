# Static site preview — Design Review Gate on the MINIMAL design (APPROVED)

**Design**: `docs/superpowers/specs/2026-12-23-file-explorer-static-site-preview-design.md`
**Requirements**: `docs/superpowers/requirements/2026-12-22-file-explorer-static-site-preview-requirements.md` (frozen, as amended)
**Amendments**: `2026-12-22-file-explorer-static-site-preview-requirements-amendments.md` **A1–A5**
**Supersedes**: the pre-amendment design (which passed its own gate at round 4, `…-gate-round4.md`)

**Verdict: APPROVED — all five reviewers.**

| Round | Architect | Security | Product | Designer | CTO |
|---|---|---|---|---|---|
| 1 | CHANGES | timeout | CHANGES | CHANGES | CHANGES |
| 2 | CHANGES | CHANGES | CHANGES | CHANGES | CHANGES |
| 3 | **APPROVE** | **APPROVE** | **APPROVE** | CHANGES (1) | **APPROVE** |
| 4 (confirm) | — | — | — | **APPROVE** | — |

## What the amendments changed

The operator gave two principles — keep the effort minimal; deal with security
concerns by subtracting functionality — and accepted five amendments:

- **A1** — no JavaScript, no web fonts, nothing from the internet; every
  previewed file is served behind the session like every other file view
- **A2** — no Back, no new-tab rule, no bridge script
- **A3** — the gate is `file_explorer_enabled` (the non-loopback opt-in was
  never built, for the explorer either)
- **A4** — root-absolute asset URLs are a stated limitation
- **A5** — the previewed document is same-origin and scriptless (see below)

## The measurement that changed the design

Two browser probes, run on 2026-12-23 and 2026-12-25, and both load-bearing:

1. **An opaque-origin document cannot load its own assets.** A `sandbox`ed
   document sends its stylesheet and image requests `Sec-Fetch-Site:
   cross-site` with **no cookie**, so the gateway answers 401/403 and the page
   has no styles. The un-sandboxed control, and `sandbox allow-same-origin`,
   both arrive `same-origin` **with** the cookie. With script gone (A1), the
   opaque origin protects nothing script's absence does not, so A5 makes the
   document same-origin and scriptless.
2. **The iframe `sandbox` attribute survives navigation; a response CSP does
   not.** An iframe with `sandbox="allow-same-origin"` that navigates to a page
   carrying a `<script>` does **not** run it (the control without the attribute
   does), while its stylesheet still loads. So the design carries **both** the
   attribute and the CSP literal, and the attribute is the load-bearing half.
3. **`<a ping>` is blocked by the CSP.** Under the design's literal a pinged
   link fires no POST; the control without the CSP fires one (`text/ping`).
   That closes the one credentialed-POST path a scriptless page might still
   have had.

## Round 1 — 16 findings fixed

| # | Finding | Reviewer |
|---|---|---|
| 1 | A response CSP binds only the delivered document; the pane can navigate to another gateway page, so scriptless did not hold after the first link | Architect |
| 2 | `allow-same-origin` reverses A1's stated opaque-origin property | Architect → **A5** |
| 3 | The CSP dropped `style-src 'unsafe-inline'`, against A1's literal | Architect, Product, Designer, CTO |
| 4 | The rule that serves `index.html` was never stated (the 301 alone loops) | Product, Designer |
| 5 | `shadows`' length-exact premise is meaningless once a pattern ends in `Rest`; no test named | Architect, CTO |
| 6 | No-index detection trusted a listing that can be truncated | Product |
| 7 | The safety table attributed symlink refusal to the prefix test (an in-root symlink passes it) | Product, CTO |
| 8 | `size == 0` was dead code | Architect |
| 9 | `SiteState.failed` unreachable; transitions unstated | Designer |
| 10 | Focus/AT and the slim step unspecified; `FileView.tsx` change unexplained | Designer, CTO |
| 11 | "the scoped `aria-disabled` CSS unchanged" cited CSS that does not exist | Designer, CTO |
| 12 | The warning strip duplicates the column's live region | Designer |
| 13 | Seal's own message page specified unstyled | Designer |
| 14 | "Every `methodGet` arm is a read" asserted, not evidenced | Product, CTO |
| 15 | Refresh and in-page anchors had no named test | CTO |
| 16 | `frontend/e2e/gateway.ts` called a phantom file (it exists) | CTO |

## Round 2 — 7 findings fixed

| # | Finding | Reviewer |
|---|---|---|
| 1 | `Rest` matching "one or more" made the bare root URL miss the arm → Done-when 1's opening path unserved | Architect, Security, Product, CTO |
| 2 | `no-index` had no outgoing transition, though Done is on screen there | Architect, Product, Designer |
| 3 | Truncation evidence cited the wrong clamp (200 vs 10000) | Architect |
| 4 | The CSP was "on every HTML response" — an `.svg` served without it runs its script on direct navigation | Security |
| 5 | `<a ping>` may fire a credentialed POST the CSP does not stop | Security → measured, it is stopped |
| 6 | The confinement diverged from every other file route (a raw `blockedSegment` refuses the workdirs exemption) | Security |
| 7 | No `Referrer-Policy`, so the external navigation leaks the gateway origin | Security |

## Round 3 — 1 finding fixed

| # | Finding | Reviewer |
|---|---|---|
| 1 | The frame would open at the **bare root** URL, whose base strips the root segment — `style.css` resolves to `/api/files/site/style.css`, so the opening page loads with no styles and no working relative links | Designer (measured) |

**The fix**: the bare root 301s to `<root>/`, the pane opens at
`<root>/index.html`, and both are pinned (an `ApiFilesSpec` 301 case and an e2e
case that the opening page's stylesheet loaded).

## What the gate verified about the minimal design

- **No smaller change exists** (CTO, all three rounds): the `Rest`/`shadows`
  change is forced by the path mount, and the path mount is forced by relative
  URL resolution; everything else reuses existing machinery (`unlessBlocked`,
  `streamPreview`, `feStatFile`, `EditorEmpty`, the `opener` focus pattern).
- **No leftover pre-amendment machinery**: no capability URL, token, mint or
  delete route, access-control arm, log redaction, bridge, HTML ceiling, new
  `FileExplorerHandle` method, `ApiDeps` field, or `SealRoute` constructor.
- **No requirement reopened; no scope added** (0 NEW REQUIREMENT across the
  four rounds).

## Churn, after the amendments

One `Rest` `RouteSeg` constructor + the `shadows` change, one `gatewayFeatures`
entry, one `knownUndeclared` row, one new module + spec, one new e2e spec. No
`ApiDeps` field, no `SealRoute` constructor, no route-count change, no
`FileExplorerHandle` or `FileExplorerErr` change.
