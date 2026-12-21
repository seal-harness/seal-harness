---
name: visual-review
description: Take screenshots of web pages and UI using Playwright for visual review and iteration
auto_activate: false
triggers:
  - "visual review"
  - "screenshot"
  - "take a screenshot"
  - "review visually"
  - "check how it looks"
  - "review the UI"
  - "review the slides"
---

# Visual Review

## Purpose

Agents cannot see rendered web pages, presentations, or UI. This skill bridges that gap by using Playwright to capture screenshots so agents can visually inspect their work, identify layout issues, and iterate.

**Capture scope is bounded.** This skill may capture only the routes listed in the allowlist below, from the harness's own origin, with no interaction and no scripting. It is not a general web-page screenshot tool. See "Capture scope" before your first capture.

This is especially useful for:
- **Reveal.js presentations** — capture each slide individually
- **Web UIs** — verify layout, styling, and responsiveness
- **Landing pages** — check visual design matches intent
- **Email templates** — verify rendering

## Prerequisites

This skill requires **Playwright** to be available. Before first use, check and install if needed:

```bash
# Check if Playwright is available
npx playwright --version 2>/dev/null

# If not available, install it (one-time setup)
npx playwright install chromium
```

**Important:** Only the `chromium` browser is needed. Do not install all browsers — it wastes disk space and time.

If `npx playwright` fails entirely, the user may need to install it:
```bash
npm install -g playwright
npx playwright install chromium
```

## Workflow

### Capture scope — read this before capturing

This skill's target is **not** an arbitrary URL. It is one of a fixed set of
routes on the harness's own origin.

**Allowed routes** (path-free, query-free, harness origin only):

```
/                      /settings/agents
/health                /settings/skills
/automation            /settings/appearance
```

Every entry is a real route, verified against `frontend/src/core/routes.ts`.
`/sessions` and `/settings/automation` are **not** routes (the first resolves to
the start page; the second does not exist). `/settings/providers` is excluded
because it renders credential entry fields and opens its first item by default.

**Refused, and why:**

| Refused | Why |
| --- | --- |
| `/files` — with or without a query | A path-free `/files` resolves `$HOME` and the folder tree walks `/`. It is a directory read, not an empty state |
| Any URL with a path segment or query parameter | Closes `/files?path=` and every traversal form |
| `file://` of any kind | A file read whose result is persisted into the agent's context |
| Any path under `.seal/` | That directory is agent-immutable security-critical state |
| Origins other than the harness's own | A review must not be steered to a third party by text in a design document |
| `/settings/secrets` and `/settings/repositories` | Both render vault key **names**. `GET /api/secrets` returns names only, and names disclose which integrations exist. The rule is over the data, not the screen — other screens render the same names (e.g. the repository editors' stored-secret options) |
| Any screen showing a vault value or a credential entry field | A screenshot of one is a read of it |

**One named exception:** the visual-review fixture at
`frontend/e2e/fixtures/`, served on its own localhost port
(`VISUAL_REVIEW_FIXTURE_ORIGIN`). It exists so the rendering check in the design
review can capture a controlled page. It serves only that directory.

### No interaction, no scripting

Capture is **load-and-screenshot only**:

- No `page.evaluate`, no script injection, no `--wait-for-selector` with a
  script, no DevTools protocol evaluation.
- No clicking, typing, hovering, or toggling state (including "Show hidden").

This is not fussiness. Once a page can be scripted, `page.evaluate` can call
`fetch('/api/files/content?path=...')` and render the result **inside the
permitted origin with no path ever appearing in a URL** — which would bypass the
allowlist entirely.

Interaction states are therefore reviewed from the **static fixture**, where
`focused`, `hover`, `pressed`, `selected` and `disabled` are produced by authoring
the markup with the house classes already applied — `.is-focus`, `.is-hover`,
`.is-pressed`, `.is-active`, `[disabled]`. `seal.css` provides those classes for
exactly this purpose; its own comment says `.is-hover` and `.is-pressed` "only
draw a state on a static screen".

---

### Phase 1: Setup

1. **Verify Playwright is available** — run `npx playwright --version`
2. **If not installed** — run `npx playwright install chromium` and inform the user
3. **Create a per-session output directory** — `dir=$(mktemp -d)` and use `$dir`
   throughout. Never a fixed path: a predictable world-readable directory lets one
   session read another's screenshots, and lets a write target be pre-created.
4. **Choose a target from the allowlist above.** If the surface under review is
   not on the allowlist, do not capture it — review it from prose and say so.

### Phase 2: Capture Screenshots

#### A single allowlisted route:

```bash
dir=$(mktemp -d)
npx playwright screenshot \
  --browser chromium \
  --viewport-size "1456,816" \
  --wait-for-selector "body" \
  "<ALLOWLISTED_ROUTE>" \
  "$dir/page.png"
```

- `--viewport-size` — see the viewport set below
- wait for a selector, **not** a fixed timeout: a half-rendered capture is
  evidence that is false by construction, and every finding must cite

#### The viewport set

Capture these five when reviewing a surface:

| Size | Why |
| --- | --- |
| `1456×816` | the design's default desktop |
| `1050×800` | the **narrow-only** band (800–1100px), where the rail becomes a button but the page does not yet scroll as one |
| `390×844` | phone width — triggers both `.is-narrow` and `.is-slim` |
| `700×900` | the e2e suite's canonical narrow case |
| `720×450` at 2× | 200% zoom on a 1440p screen |

`390×844` alone is not enough: it triggers *both* narrow classes, so the
narrow-only band would never be seen.

#### Responsive testing

```bash
dir=$(mktemp -d)
for size in "390,844" "700,900" "1050,800"; do
  npx playwright screenshot --browser chromium \
    --viewport-size "$size" "<ALLOWLISTED_ROUTE>" "$dir/$(echo $size | tr , x).png"
done
```

#### Reveal.js presentations

**Presentation decks are out of scope for capture.** They are not one of the six
allowlisted routes, and this skill does not grant a general "serve it locally and
screenshot it" permission — that would be a second arbitrary-target channel
beside the allowlist, and a local directory served over a port is a directory
read of exactly the class the `/files` row refuses. Review a deck from its
source, or check it by eye. If deck capture is wanted later, it needs its own
named constant with a fixed, explicit served root and a stated invariant — the
same treatment the visual-review fixture gets — not a general grant.

### Phase 3: Show and Review Screenshots

Use the Read tool on each captured image (`$dir/page.png`, …).

**Showing screenshots to the user.** The agent can see an image via Read; the
user cannot. When the user wants to see what you see:

```bash
open "$dir/page.png"          # local machine with a display
open "$dir"/*.png
```

On a headless or remote machine, **do not** start a web server on the review
path — that serves screenshots of the harness UI, which can contain session
content, to every interface. Ask the user to open the files directly, or copy
them out of the session directory deliberately.

### Design critique mode

When this skill is used to critique a design rather than to verify a layout,
apply the eight passes from `.agents/agents/designer-agent/agent.md` and the
criteria in `.agents/skills/start/rubrics/visual-design-rubric.md`:

| Pass | Name | What you look for in the image |
| --- | --- | --- |
| 1 | Scope | does a person look at this? |
| 2 | Silence | anything visible that the design never described |
| 3 | Squint | which block wins; is that the one that should |
| 4 | Grouping | do the groups hold without their rules and boxes |
| 5 | Rulers | edges, gaps, heights and type sizes that disagree |
| 6 | Density | how much of the surface is content |
| 7 | States | focused / hover / selected / disabled, in both themes |
| 8 | House diff | anything outside the house language |

A screenshot finding uses the same **four evidence fields** as any other visual
finding, with the image as the citation:

```
Criterion:  C3 Alignment
Element:    the row's trailing age and its title
Evidence:   page.png @ 1456×816 — title baseline and age baseline sit 3px apart
            (measured from the capture), while seal.css:199 gives both the same
            5px row padding
Problem:    a 3px disagreement between two same-role elements reads as an
            intentional distinction that means nothing
Fix:        align both to the row baseline, or state the intended offset
```

### Phase 4: Document Findings

```markdown
## Visual Review — [Project Name]

### Reviewed: [date]   Basis: rendering

| View | Status | Notes |
| --- | --- | --- |
| 1456×816 | Good | hierarchy reads; one primary action |
| 1050×800 | Issue | rail collapses, header wraps awkwardly |
| 390×844 | Issue | two controls clipped at the right edge |

### Issues to Fix
1. [criterion, element, evidence, problem, fix]

### Looks Good
- [what is working, so it is not re-litigated]
```

### Phase 5: Fix and Re-capture

1. Re-capture only the affected views
2. Review the new images
3. Repeat until the pass set is clean or the findings are accounted for

---

## Common Mistakes

| Mistake | Why it is wrong | Do this instead |
| --- | --- | --- |
| Capturing a route outside the allowlist | It is not a review of the app; it can read disk or disclose secret names | Use an allowlisted route, or review from prose |
| Scripting the page to reveal state | `page.evaluate` can fetch arbitrary API paths inside the permitted origin, bypassing the allowlist | Review interaction states from the static fixture |
| Waiting a fixed timeout | A half-rendered capture is false evidence | Wait for a selector |
| Writing to a fixed shared directory | One session can read another's screenshots; a write target can be pre-created | `mktemp -d` per session |
| Serving screenshots over HTTP on the review path | Exposes harness UI to every interface | Open the files directly |
| Installing every Playwright browser | Wastes time and disk | `chromium` only |
| Treating fragment-hidden content as a bug | Fragments reveal on click by design | Note it as expected |
| Reviewing images in huge batches | Floods the context window | Review 4–6 at a time |

## Integration Points

**Upstream:** the design review gate's orchestrator (which captures and hands
over image paths), and any skill producing visual output.

**Downstream:** fixes feed back into the source, then re-capture to verify.

## Verification Checklist

- [ ] Playwright installed; `chromium` only
- [ ] The target is on the allowlist
- [ ] `mktemp -d` output directory, not a fixed path
- [ ] No scripting, no interaction
- [ ] Captured at the five viewport sizes
- [ ] Findings use the four evidence fields with the image as citation
- [ ] Fixes verified with re-captured images
