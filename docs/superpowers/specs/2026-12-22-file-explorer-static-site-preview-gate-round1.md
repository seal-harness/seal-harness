# Static site preview — Design Review Gate, round 1

**Design**: `docs/superpowers/specs/2026-12-22-file-explorer-static-site-preview-design.md`
**Requirements**: `docs/superpowers/requirements/2026-12-22-file-explorer-static-site-preview-requirements.md` (FROZEN — accepted 2026-12-22)

**Verdict: NOT PASSED — all five reviewers returned CHANGES REQUIRED.**

The design document's header states it was approved at round 4 of a previous
gate run. No round record for those rounds is on disk, and this gate was re-run
from scratch: five independent reviewers, each given the frozen requirements as
fixed premises, the doc's own round-1/2/3 triage tables (so already-fixed
findings were not re-reported), and the repo to check claims against.

| Reviewer | Verdict | Findings |
|---|---|---|
| Architect | CHANGES REQUIRED | 9 |
| Security Design | CHANGES REQUIRED | 6 |
| Product Manager | CHANGES REQUIRED | 9 |
| Designer | CHANGES REQUIRED | 6 (Basis: prose) |
| CTO | CHANGES REQUIRED | 9 |

Merged below (many findings are the same defect seen by two or three lenses):
**IN SCOPE 27, CONSTRAINT CORRECTION 1, PRE-EXISTING 0, NEW REQUIREMENT 3.**

Every IN SCOPE finding was re-verified against the source before acceptance.
Two were reproduced by executing a probe: `decodePathSegments` on
`/api/files/site/ab12/sub%2F.env` yields the single segment `"sub/.env"`, and
`"/srv/www" </> "/etc/passwd"` yields `"/etc/passwd"`.

## Triage

| # | Finding (merged) | Reviewers | Bucket | Action |
|---|---|---|---|---|
| 1 | `feReadConfined`'s ceiling collides with the chunk size: `FeTooLarge` fires when the file exceeds `len`, and the non-HTML path passes `len` = `adDownloadChunkBytes` (4 MiB, `Command/Serve.hs:870`) — every non-HTML file over one chunk 413s. The `(ByteString, Bool)` `Bool` is never defined, though §2.4 says the flag "cannot express" `FeTooLarge` | Architect 1, CTO 5 | IN SCOPE | §2.4 — separate file-ceiling param from per-call `len`; define or drop the `Bool` |
| 2 | A percent-encoded slash defeats the blocked-name rule and (local arm) containment: wai decodes `pathInfo` segments, so `sub%2F.env` is one segment `"sub/.env"` which is not `elem blockedNames`, and `%2Fetc%2Fpasswd` → segment `"/etc/passwd"` → `</>` discards the root → local arm serves it (its only rule is canonicalise-equality) | Architect 2, Security 1 | IN SCOPE | §2.2 — reject any segment containing `/` or `\`; re-split and re-check decoded parts; give the local arm the remote arm's prefix test |
| 3 | Non-HTML streaming has no size source: `Content-Length` is in the header list, `streamPreview` needs `total` from a stat (`API.hs:4733-4746`), and `feReadConfined` returns no size — a second SSH round trip per asset contradicts §2.4's one-round-trip claim. Also unstated: any non-HTML size ceiling; `Content-Length` for HTML after `injectSiteBridge` | Architect 3, Product 3 | IN SCOPE | §2.4 — name the stat step or drop `Content-Length`; state the non-HTML ceiling |
| 4 | The bridge reports `location.pathname` only; `siteNavPath` rejects `?`. A query-bearing link reloads the frame without the query, falsifying the same-URL invariant | Architect 4 | IN SCOPE | §2.6/§3.1 — carry `search` through the report, or state query links unsupported |
| 5 | Report→`siteUrl` double-encodes: `rel()` returns the encoded pathname, `siteUrl` applies `encodeURIComponent` per segment → `a%2520b.html` → 404 message page replaces the page the user just clicked | Architect 5, Security 2, Product 2 | IN SCOPE | §3.1 — decode per segment when storing; `siteUrl` the single encoder; e2e fixture with a space/non-ASCII name |
| 6 | A site root of `/` makes the remote arm refuse every file: `normaliseRoot` keeps `/`, so `"${c#"$r"/}"` is `${c#//}`, never strips, and the prefix test always fires — the opposite of the stated "cannot fail closed" | Architect 6 | IN SCOPE | §2.4 — normalise `/` to an empty prefix, or special-case it |
| 7 | The prefix arm cannot be expressed in the `DispatchRoute` vocabulary (`Lit`/`Cap`, all length-exact — `DispatchRoutes.hs:241`): listing it as `GET ["api","files","site",Cap]` misdescribes a ≥4-segment arm, so `knownUndeclared` passes while the dead-endpoint check silently stops covering it | Architect 7 | IN SCOPE | §2.3 — extend the vocabulary with a prefix/`Rest` marker and matching `accepts` |
| 8 | `Site { siteIdle :: UTCTime }` has no producer and no consumer; the capability lifetime is "until dropped or evicted" with no idle rule | Architect 8, Security 4 | IN SCOPE | §2.1 — delete the field, or specify the idle semantics (a chosen expiry is a behaviour change → NEW REQUIREMENT) |
| 9 | The "React leaves the attribute untouched" mechanism is wrong for the first anchor jump: `hash` starts `""` then becomes `#x`, so `src` does change. The observable behaviour holds because a fragment-only navigation does not reload — not because of React's diff | Architect 9 | IN SCOPE | §3.2 — state the real mechanism |
| 10 | The `dir/ → index.html` branch is unreachable as ordered: §2.2 says `""` segments are *dropped*, so by the time §2.4's "trailing segment `""`" test runs it is gone → `FeIsDirectory` → 301 → same URL → redirect loop. Also: whether `pathInfo` yields a trailing `""` is never pinned (it does — verified) | Security 3 | IN SCOPE | §2.2/§2.4 — test the trailing segment before dropping; state the `pathInfo` shape; WU-3 tests the literal `about/` URL |
| 11 | §7's "the access-control arm is the only unauthenticated GET path besides `/api/health`" is false: the static bundle is served with no access control (`Server.hs:70-75`) and `OPTIONS` is `AuthAllow` on every path (`AccessControl.hs:347`) | Security 5 | IN SCOPE | §7 — scope the claim to `/api/*` |
| 12 | Minting accepts `/` or `$HOME` — the capability URL then reads any non-blocked file the gateway can read, without a session. The threat table has a blocked-root row but no maximal-root row | Security 6 | **NEW REQUIREMENT** | Operator decision; default DECLINE. Bounding mintable roots changes user-facing behaviour |
| 13 | A controlled `src` cannot express "update state, do not touch the attribute": the report arrives *after* the frame navigated, so the derived `src` always differs and React re-assigns it — every in-site link loads twice and loses script state. WU-5's pinned "a page variable survives a link follow" is unimplementable | Product 1, Designer 1 | IN SCOPE | §3.2 — split parent-initiated navigation from frame reports (src only from open/Back/Refresh/retry) |
| 14 | The confinement refusal has no named `FileExplorerErr` constructor, so the local canonicalise-mismatch and the remote `___SEAL_REFUSED___` would fall into "other → 502, `Seal couldn't read this file.`" instead of Done-when 4's 404 "isn't part of `<root>`" page | Product 4 | IN SCOPE | §2.4 — name the constructor and pin its arm to the 404 message page |
| 15 | A stale or evicted `siteId` renders a raw `text/plain "not found"` body in the pane (reachable by a gateway restart with the tab open, or LRU eviction), against "a preview page, never a raw error body" | Product 5 | IN SCOPE | §2.4 — serve the escaped message page for an unknown token |
| 16 | Root-absolute paths (`<a href="/about/">`, `<img src="/logo.png">`) do not resolve to site files — stated at §5.1, but the map row for Done-when 1 claims full satisfaction with no caveat | Product 6 | **NEW REQUIREMENT** (behaviour) + free IN SCOPE doc fix | Decline the behaviour change; add the §5.1 caveat to the map row |
| 17 | Forms are a silent no-op (no `allow-forms`). Matches the frozen out-of-scope item, so not a defect — but any "this form can't submit" feedback is new UI | Product 7 | **NEW REQUIREMENT** | Default DECLINE |
| 18 | The extension table's case rule is unstated — a Windows-sourced `STYLE.CSS` silently fails if implemented case-sensitively, and no named test covers it | Product 8 | IN SCOPE | §2.2 — state case-insensitivity; WU-1 case |
| 19 | The 1 MiB HTML ceiling is an invented user-visible refusal the requirements never set; it belongs in the Done-when 1 map row as a stated bound | Product 9 | CONSTRAINT CORRECTION | Map row only; the bound itself is consistent with the app's existing ceilings |
| 20 | Done's focus-restore target can be `display:none`: with `file !== null` the step is `editor` (`FilesPage.tsx:60`) and slim hides the whole list column holding both "Preview site" and the file row (`app.css:27`) — `.focus()` no-ops and focus falls to body | Designer 2 | IN SCOPE | §3.2 — a slim-safe target |
| 21 | The sensitive-files warning strip exists only in the `ready` body — absent in `minting`, `no-index` and `failed`, and slim hides the folder column that carries it. `role="status"` on the preview copy is never stated | Designer 3 | IN SCOPE | §3.2 — strip in every state, `role="status"` stated |
| 22 | The message page's light/dark follows the OS (`prefers-color-scheme`), not the operator's stored theme choice (`core/appearance/theme.ts:33-35`) — a pinned-Dark session on a light OS gets a light Seal message page inside a dark pane | Designer 4 | IN SCOPE | §2.4/§3.1 — carry the theme into `siteUrl`, or list it under §5 |
| 23 | `.seal .btn[aria-disabled="true"]` is app-global, not feature-scoped; the house precedent is scoped (`app.css:189`). Nothing changes today (no `.btn` carries `aria-disabled` yet) | Designer 5, CTO 6 | IN SCOPE | §3.2 — scope the selector to the preview pane and the files list head, or declare it a house idiom |
| 24 | `ready` has no frame-loading state: the minting spinner ends at the POST, then the pane shows a blank frame until the first bridge `load` report — seconds on a remote machine | Designer 6 | IN SCOPE | §3.2 — keep the working indicator until the first report; pin in WU-5 |
| 25 | §7's test-churn baseline is wrong and round 3 recorded it as fixed: `ApiDeps` appears on ~107 lines across 26 files in `test/` (`rg -c ApiDeps test/`), not "~53 mentions (37 in fixtures/harness)" | CTO 1 | IN SCOPE | §7 — re-measure and restate |
| 26 | `isSiteContentPath` — the one unauthenticated-GET rule §7 calls security-critical — has no owning module and no enumerated tests (absent from WU-1's module list, WU-2 names the arm not the cases) | CTO 2 | IN SCOPE | §6 WU-1 — add the function and its cases (POST/DELETE still refused) |
| 27 | §4's "unknown file types rendered as HTML" row has no RED test in any unit (WU-1 skips `siteMediaTypeFor`, WU-3/WU-5 omit the case) | CTO 3 | IN SCOPE | §6 WU-1/WU-3 — an unknown-extension case |
| 28 | Two post-approval notes have no pinned test: the same-URL no-reload behaviour (WU-5's enumerated assertions omit it) and "control hidden while the first listing loads" (WU-4 omits the loading case) | CTO 4 | IN SCOPE | §6 WU-4/WU-5 — add both |
| 29 | `gatewayFeatures` churn is missing from the risk list: WU-4 adds a `site-preview` entry to a literal list pinned by 6 spec files (`rg -l gatewayFeatures test/`) — all go red | CTO 7 | IN SCOPE | §7 — add the row |
| 30 | WU-6 does not specify a record that satisfies Done-when 9: no 1–8 checklist, no remote OS recorded (the remote arm branches GNU vs BSD `stat`, and WU-3 tests the script only as a string) | CTO 8 | IN SCOPE | §6 WU-6 — require the 1–8 checklist and the remote OS |
| 31 | Smaller-change answer: the `DELETE` route + 16-slot LRU store are chosen extras ("multiple previews at once" is out of scope; tokens are 128-bit, `no-store`, die with the process); `warning` in the mint response is near-dead | CTO 9 | IN SCOPE (minor) | §6/§7 — record both as chosen extras, not consequences |

## Counts

| Bucket | Count |
|---|---|
| IN SCOPE — design defect | 27 |
| CONSTRAINT CORRECTION | 1 (#19) |
| PRE-EXISTING | 0 |
| NEW REQUIREMENT | 3 (#12, #16, #17 — all default DECLINE) |

No reviewer reopened a frozen requirement. The three NEW REQUIREMENT items are
recorded for the operator and default to decline.

## What the previous four rounds missed

Round 1–3 triage (in the doc) closed 41 items. The defects above are not
repeats of them — they sit in two places no earlier round traced end to end:

- **The post-round-4 folded-in notes.** Four notes were added *after* approval
  and therefore were never reviewed: three of them (#1, #13/#9, #28) are
  wrong or untested as written. The "src not reassigned on a same-URL report"
  note is the clearest: it names the exact case (`the frame navigated itself`)
  in which the attribute *must* change.
- **The decoded-`pathInfo` boundary.** No round checked what wai hands the
  handler. One percent-encoded slash turns the blocked-name rule and the local
  arm's containment test into no-ops (#2), and the trailing-`""` segment the
  `dir/ → index.html` branch depends on is dropped before that branch runs
  (#10).

## Gate status

| Requirement | State |
|---|---|
| Five independent reviewers | ✅ run in parallel, `ollama-cloud/glm-5.3` |
| Baseline not reopened | ✅ |
| No reviewer added scope unilaterally | ✅ (3 NEW REQUIREMENT declined) |
| Every IN SCOPE finding re-verified against source | ✅ (2 reproduced by probe) |
| Design revised for every IN SCOPE finding | ❌ not yet — this report is the input |
| All five APPROVED | ❌ — a round 2 is required |

**Next step:** revise the design for the 27 IN SCOPE findings (and the map-row
caveat in #16, #19), then re-run the gate.
