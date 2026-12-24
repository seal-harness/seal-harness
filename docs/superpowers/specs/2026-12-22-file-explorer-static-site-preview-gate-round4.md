# Static site preview — Design Review Gate, round 4 (APPROVED)

**Design**: `docs/superpowers/specs/2026-12-22-file-explorer-static-site-preview-design.md`
**Requirements**: `docs/superpowers/requirements/2026-12-22-file-explorer-static-site-preview-requirements.md` (FROZEN)
**Rounds**: `…-gate-round1.md`, `…-gate-round2.md`, `…-gate-round3.md`

**Verdict: APPROVED — all five reviewers.**

| Reviewer | First pass | After the fix |
|---|---|---|
| Architect | APPROVE | — |
| Security Design | APPROVE | — |
| Designer | APPROVE (Basis: prose) | — |
| CTO | APPROVE | — |
| Product Manager | CHANGES REQUIRED (1 blocker) | **APPROVE** (confirm, ×2) |

**Merged: IN SCOPE 4, PRE-EXISTING 0, CONSTRAINT CORRECTION 0, NEW REQUIREMENT 0.**

## What round 4 found

Four of five approved on the first pass with no findings — the round-3 fixes
were verified against source and held (the pointwise-`accepts` `shadows` rule,
the `site-preview-head` producing element, §5.2's honest atomicity, the
`loaded`/`onLoad` polarity, the code-based `site_no_index` detection, the
unified CSS gate, the WU-2/WU-3/WU-4 test pins, the churn numbers).

The Product Manager — which had timed out in rounds 3 and 4, and returned on
a third attempt — found the one thing four code-focused lenses missed: a
**user-visible gap in Done-when 4**.

| # | Finding | Where fixed |
|---|---|---|
| 1 | A link that climbs past the site root (`../x.html` from the root page resolves to `/api/files/site/x.html` — outside `PREFIX`, so the site handler never sees it) opened a new browser tab on the gateway's catch-all: a raw error body, not Done-when 4's in-pane message | §2.6: the bridge reports `outOfSite` instead of `window.open`; §3.1 state; §3.2 overlay panel |
| 2 | …and then the parent's own listener dropped that report: `siteNav` validates only `segs`/`search`/`hash`, and "anything else is dropped" | §3.1: `siteNavReport`, switching `nav` / `outOfSite` / drop; §3.2 listener uses it |
| 3 | …and the message named the gateway route (`/api/files/site/x.html`), not the path the person clicked | §2.6/§3.2: `<path>` is `requested` — the `<a>`'s href as written, matching the requirement's own example |
| 4 | Dismiss called `clearOutOfSite()`, a name that exists in no API | §3.2: `dismissRefusal()`, the one name §3.1 defines |

Findings 2–4 came from the confirm pass on finding 1 — the first attempt at the
fix was incomplete in exactly the way the gate exists to catch.

## What the fix looks like

- The bridge `preventDefault`s for a same-gateway link outside `PREFIX` and
  posts `{ sealSiteNav: { outOfSite: { requested: <href as written> } } }`.
- `siteNavReport(v)` is the one guard the parent applies: a payload is a `nav`,
  an `outOfSite`, or dropped.
- The pane shows the requirement's literal `This page isn't part of <root>:
  <path>` as an overlay over the **still-mounted** frame — the link was
  prevented, so nothing navigated and the page's script state survives.
- `dismissRefusal()` clears it; a later in-site report or Done clears it too.
- Done-when 2/3 unchanged: the in-site and anchor tests return to default
  navigation before the `outOfSite` branch.
- Pinned by WU-4 (the report renders the message, names the href as written,
  does not navigate the frame, a malformed payload is dropped) and WU-5 (the
  `../x.html` e2e case: message in the pane, no new tab, frame unchanged).

## Gate status

| Requirement | State |
|---|---|
| Five independent reviewers | ✅ all five returned |
| Baseline / operator directions not reopened | ✅ |
| No scope added | ✅ (0 NEW REQUIREMENT across four rounds) |
| Every IN SCOPE finding fixed in the design | ✅ |
| All five APPROVED | ✅ |

**Next step:** the plan (`docs/superpowers/plans/…`) and the Plan Review Gate.

## Running total across four rounds

| Round | IN SCOPE | CONSTRAINT | PRE-EXISTING | NEW REQ | Verdict |
|---|---|---|---|---|---|
| 1 | 27 | 1 | 0 | 3 (declined) | CHANGES REQUIRED (5/5) |
| 2 | 27 | 0 | 1 | 0 | CHANGES REQUIRED (5/5) |
| 3 | 13 | 0 | 0 | 0 | CHANGES REQUIRED (4/5; Product timed out) |
| 4 | 4 | 0 | 0 | 0 | **APPROVED (5/5)** |

Two operator directions were given after round 1 and are recorded at the top of
the design: name blocking is not treated as a security boundary, and served
files have no size policy (stream, constant memory). Neither was reopened.

The reviewer model was `ollama-cloud/glm-5.3` (`drg-*-g53` defs) throughout —
the non-`g53` defs (`deepseek-v4.1-flash`) timed out at 1200 s on every attempt.
