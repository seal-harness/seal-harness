# Static site preview — Design Review Gate, round 2

**Design**: `docs/superpowers/specs/2026-12-22-file-explorer-static-site-preview-design.md` (revised)
**Requirements**: `docs/superpowers/requirements/2026-12-22-file-explorer-static-site-preview-requirements.md` (FROZEN)
**Round 1**: `2026-12-22-file-explorer-static-site-preview-gate-round1.md`

**Verdict: NOT PASSED — all five reviewers returned CHANGES REQUIRED.**

| Reviewer | Verdict | Findings |
|---|---|---|
| Architect | CHANGES REQUIRED | 8 |
| Security Design | CHANGES REQUIRED | 11 |
| Product Manager | CHANGES REQUIRED | 7 |
| Designer | CHANGES REQUIRED | 6 (Basis: prose) |
| CTO | CHANGES REQUIRED | 8 |

**Merged: IN SCOPE 27, PRE-EXISTING 1, CONSTRAINT CORRECTION 0, NEW REQUIREMENT 0.**

## The shape of round 2

Two operator directions were given after round 1 and recorded at the top of the
design (§"Operator directions"): name blocking is not treated as a security
boundary, and served files have no size policy (stream, constant memory). Both
were given to the reviewers as fixed premises; neither was reported as a
blocker, and no reviewer reopened the frozen requirements.

The architecture held. The CTO answered the "is there a smaller change?"
question plainly — **no**: the path must be in the URL path (a query-param
shape kills relative resolution, so a prefix arm is the minimum honest
expression), the second explorer method is the only way to get one-round-trip
size plus confinement, and the CSP/iframe literal pair is the isolation
requirement itself.

What round 2 found was mostly **defects in the round-1 revision itself** —
things the revision introduced, or fixed by half. Three were reproduced by
execution rather than accepted on the reviewers' word:

- the bridge's in-site test (`u.origin === location.origin`) is **permanently
  false** — `new URL(href, location.href).origin` is the gateway's origin, and
  `location.origin` is the string `"null"` — so every in-site link would have
  opened a new tab, falsifying Done-when 2 and 3;
- the root page reports `segs: ['']` (`"".split('/')`), so a `rootNav` of `[]`
  would never match the first report, push a spurious Back entry, and reload
  the root for ever;
- the local `feReadConfined` arm specified no directory test, so `about`
  would surface as `FeIo` → the 502 page instead of the 301.

## Triage

| # | Finding (merged) | Reviewers | Bucket | Where fixed |
|---|---|---|---|---|
| 1 | Bridge in-site test permanently false → every in-site link opens a new tab | Security, Product | IN SCOPE | §2.6 `ORIGIN = new URL(location.href).origin` |
| 2 | `rootNav` undefined; `[]` never matches the root report → Back reloads for ever | Architect, Product, Security, Designer | IN SCOPE | §3.1 `rootNav = { segs: [''], ... }`; `''` allowed in `siteNav` |
| 3 | Local arm has no directory test → `about` is a 502, not a 301 | Architect, CTO | IN SCOPE | §2.4 local arm `isDirectory → Left FeIsDirectory` |
| 4 | `renderMethodAndPath` is a second partial `RouteSeg` match → `-Werror` build break | Architect, CTO | IN SCOPE | §2.3 names both renderers |
| 5 | `shadows`' `Rest` rule underspecified (min length; `Rest`-ended candidate) and the claimed benefit untested | Architect, CTO | IN SCOPE | §2.3 rule spelled out; WU-2 case |
| 6 | 301 `Location` raw-vs-rebuilt unspecified; 301's headers unstated (ACAO on a redirect hop) | Architect | IN SCOPE | §2.4 `rawPathInfo <> "/"`; same header list |
| 7 | `siteMessagePage`'s `Maybe Theme` has no producer | Architect, Security, Product, CTO | IN SCOPE | §2.4 parameter dropped |
| 8 | Sentinel spelled `___SEAL_OK___` in the script, `___SEAL_OK__` in WU-3 | Architect, Product, CTO | IN SCOPE | WU-3 three underscores |
| 9 | Anchor drifts (`fileExplorerErrResponse`, `svgHardeningCsp`) | Architect | IN SCOPE | `API.hs:4968-4978`, `MediaType.hs:136-146` |
| 10 | Test-side `FileExplorerHandle` record literals break on the new field | Architect | IN SCOPE | WU-3 grep folded in |
| 11 | §5.8 contradicts §2.2/§4/the requirement ("gets that file back") | Security, Product | IN SCOPE | §5.8 rewritten |
| 12 | The headline round-1 fix (no non-HTML ceiling) has no RED test | CTO | IN SCOPE | WU-3 multi-chunk case |
| 13 | §2.5's no-cookie mechanism wrong for no-cors subresources; the real barriers unstated | CTO | IN SCOPE | §2.5/§4: `include` for stylesheets/images, barriers are no-ACAO + tainting |
| 14 | The iframe `sandbox` literal had no named pin | Security | IN SCOPE | WU-1/WU-4 |
| 15 | Disabled-explorer branch answers raw JSON into the pane | Security, CTO | IN SCOPE | §2.4 message page (403); mint keeps the JSON |
| 16 | `siteRelPath`'s empty-segment rule lived only in a §2.4 aside | Security | IN SCOPE | §2.2 contract + WU-1 case |
| 17 | Bridge `decodeURIComponent` throws on a malformed escape; listener can throw on a bad payload | Security | IN SCOPE | §2.6 try/catch; §3.2 null-safe listener |
| 18 | Local arm's "atomic" claim overstated (`nofollow` is leaf-only) | Security | IN SCOPE | §2.4/§5.2 residual stated for both arms |
| 19 | Remote arm omitted the `dd bs=` constant rule, `BS.hGet`, header framing | Security | IN SCOPE | §2.4 three traps named |
| 20 | `loaded` has no fallback for a page that never reports | Product, Designer | IN SCOPE | §3.2 frame always mounted, indicator overlays, cleared by `onLoad` |
| 21 | Scoped `aria-disabled` CSS misses the pane header's Back button | Designer | IN SCOPE | §3.2 `.site-preview-head` selectors |
| 22 | Indicator geometry unspecified → flex sibling flash | Designer | IN SCOPE | §3.2 absolute overlay |
| 23 | Indicator lacks `role="status"`; Back reason line lacks an `id` | Designer | IN SCOPE | §3.2 both added |
| 24 | `.list-head` wrap rule restyles the header unconditionally | Designer | IN SCOPE | §3.2/§3.3 `[data-preview="true"]` |
| 25 | Done's slim focus fallback targets the unmounted preview heading | Designer | IN SCOPE | §3.2 `FileView`'s `h2` gains `tabIndex={-1}`; effect in `FilesPage` |
| 26 | `SitePreview.test.tsx` named with no cases | CTO | IN SCOPE | WU-4 cases enumerated |
| 27 | "which is what a real Back does anyway" misstates browser behaviour | Product | IN SCOPE | §3.1 chosen cost, not parity |
| 28 | Blocked-root check is lexical + case-sensitive; §4 overstated | Security | PRE-EXISTING | §4 note (the existing rule, not this feature's) |

## Counts

| Bucket | Count |
|---|---|
| IN SCOPE — design defect | 27 |
| PRE-EXISTING | 1 (#28) |
| CONSTRAINT CORRECTION | 0 |
| NEW REQUIREMENT | 0 |

No reviewer reopened a frozen requirement or either operator direction.

## Gate status

| Requirement | State |
|---|---|
| Five independent reviewers | ✅ |
| Baseline / operator directions not reopened | ✅ |
| No scope added | ✅ (0 NEW REQUIREMENT) |
| Every IN SCOPE finding fixed in the design | ✅ |
| All five APPROVED | ❌ — round 3 required |

**Next step:** round 3.
