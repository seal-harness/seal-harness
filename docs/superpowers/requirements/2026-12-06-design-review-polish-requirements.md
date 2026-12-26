# Design review that reaches polish — Requirements

**Status**: approved 2026-12-06 (operator accepted all seven flagged defaults).
**Branch**: `agents/design-review-polish-<NN>` (cut from `main` once approved)
**Scope**: the design-review agents and skills that Seal Harness ships
(`.agents/agents/*-agent/agent.md`, `.agents/skills/design-review-gate/`,
`.agents/skills/visual-review/`), and the critique a person sees when a design
is reviewed.

**Frozen**: 2026-12-06. Changes from here are scope-change requests requiring
human sign-off, not review fixes.

> **What this document is.** The operator's review surface: the complete
> user-facing behaviour, and nothing else. It is the baseline every later design
> and plan is measured against. If a person cannot see it in a review's output
> or in a review's effect on a shipped UI, it does not belong here.
>
> **Review cost**: ~3 minutes. Seven flagged decisions at the end, each with a
> default already taken — confirm or change.

---

## The problem

The design agents review **how a thing is built**, not **how it looks**. The
Designer Agent's entire vocabulary is API naming, parameter types, error shapes,
testability and codebase consistency. It contains no words for visual
hierarchy, spacing, typography, density, alignment, contrast or rhythm — a
count of those terms in that file returns zero.

Two consequences, both observed:

1. **A design can pass the gate and still ship ugly.** The 2026-11-12 files-view
   gate is the evidence: all five reviewers returned NEEDS_REVISION, and the
   Designer's three blockers were about a menu primitive that didn't exist, an
   undefined rail error surface, and three missing edge cases. The design then
   shipped with a "style/token pass" as an afterthought, last in a five-unit
   sequence. Nothing in the gate asked whether the result would look good.

2. **"Design review" means two different things and the gate only does one.**
   Seal Harness ships a `visual-review` skill that can screenshot a page — and it
   is not connected to any agent or gate. The ability to *look* at a UI exists;
   the discipline to *judge* one does not.

The operator's assessment: the design skills and agents "haven't been performing
too well". This document defines what good looks like instead.

---

## What the user sees

### 1. A design review names visual weaknesses as blockers

When a design proposes something a person will look at — a screen, a panel, a
dialog, a table, a chart, a document — the review says whether the result will
be legible, scannable and calm, and it treats a failure there as blocking, in
the same way a security hole is blocking.

A review that only says "this looks fine" is a failed review. Every visual
finding names the specific element and the specific principle it violates.

### 2. Critique is measured, not taste

Findings cite a named principle and point at evidence, not preference. "The
spacing here is inconsistent" is not a finding; "these two rows that play the
same role are 8px and 12px apart, so the eye reads a difference that means
nothing" is.

The vocabulary available to a reviewer includes, at minimum:

- **Role and hierarchy** — whether the size and weight of things reveal what
  they are, whether a reader can tell a heading from a detail without reading.
- **Proximity** — whether related things sit together and unrelated things are
  visibly separated, so grouping is obvious without rules or boxes.
- **Alignment** — whether things that should line up do, and whether any
  small, unintentional difference is present.
- **Elimination** — whether decoration that carries no information has been
  removed, including lines, boxes, bullets, borders and backgrounds.
- **Density and data-ink** — whether information is presented at high density
  with the ink spent on data rather than on its container, and whether
  decoration or distortion misrepresents the content.
- **Typography** — whether the type sizes in use form a small intentional set,
  whether measure and leading are readable, and whether text is aligned
  deliberately.
- **Contrast and emphasis** — whether the smallest distinction that still reads
  has been used, and whether emphasis marks one thing rather than five.
- **Consistency** — whether things that are logically similar look similar, and
  things that are different look unambiguously different.

### 3. A review distinguishes "no design" from "bad design"

A design that never addresses visual presentation is blocked for silence, not
for wrong choices. The reviewer must be able to say "this section describes
behaviour and says nothing about what the person sees" and have that count.

### 4. Reviewers see the thing, not just the prose

When a design is about a surface that can be rendered, the review is done
against a real rendering, not only against a description of one. The existing
screenshot capability is used by the review rather than sitting unused beside
it.

### 5. Visual criteria are visible before the review, not after

A person writing a design can find the standard the review will apply, in the
same place as the other review standards, before the review happens. The
criteria are not discovered through a blocker.

### 6. The standard survives across reviews

The project's own visual decisions — its token set, its type scale, its
spacing steps — are part of the standard. A reviewer checks a new surface
against the project's existing visual language, and reuses the house rules
where they exist rather than inventing parallel ones. When a design needs to
diverge, the review asks for the reason.

### 7. A polish pass is not an afterthought

When work includes a visible surface, the review establishes that the surface
is finished — including its states, its narrow-width behaviour, its empty and
error appearance — before implementation is called done. "Style pass last" is a
sequencing the review may accept; "style pass never" is a blocker.

### 8. The other reviewers keep their own jobs

This change sharpens the design review; it does not turn every reviewer into a
visual critic. The PM still judges whether the feature should exist, the
Architect whether it is technically sound, Security whether it is safe, and the
CTO whether it is test-ready. Visual critique is the Designer's authority, and
the gate reports it as such.

---

## Constraints

1. **The requirements baseline the gate already enforces stays.** A visual
   finding may not add scope on its own authority; it is triaged into IN SCOPE,
   CONSTRAINT CORRECTION, PRE-EXISTING or NEW REQUIREMENT exactly as every other
   finding is. A reviewer that wants a redesign of an unrelated screen is
   proposing a NEW REQUIREMENT, not a blocker.
2. **`frontend/src/styles/seal.css` is not edited by this work.** It holds the
   design tokens and is the project's frozen visual language. This change
   teaches reviewers to read it, not to change it.
3. **Agent definitions stay human-authored prose.** This change rewrites the
   rules agents follow; it does not add an automated visual linter, and it does
   not make a test assert that a screen "looks good".
4. **No new runtime dependency.** The screenshot path already exists
   (Playwright, `visual-review`); this change wires it, it does not replace it.
5. **The gate keeps its cost.** Five reviewers in parallel, three iterations,
   then human escalation. This change adds criteria to a reviewer, not a
   reviewer.
6. **Simple tasks still skip the gate.** A one-line fix does not acquire a
   visual review, for the same reason it does not acquire a requirements
   document.

---

## Out of scope

- Redesigning any existing screen. The standard applies to new design work; the
  files view and other shipped surfaces are not revisited here.
- A CI check that measures visual quality, scores a screenshot, or fails a build
  on a design judgement.
- Brand, marketing or illustration guidance — this is UI and information
  display.
- Automated accessibility auditing. Accessibility is already a Designer concern
  and stays one; this change does not add a scanner.
- Changing `seal.css`, the type scale, the spacing steps or the palette.

---

## Done when

1. The Designer Agent, when given a design with a visible surface, produces
   visual findings that cite a named principle and a specific element, and can
   return NEEDS_REVISION on visual grounds alone.
2. A design section that describes behaviour and never says what the person
   sees is blocked, with the block explained as silence rather than as a wrong
   choice.
3. The design review gate's Designer prompt asks for the visual criteria, and
   the gate's triage table accommodates a visual finding in each of the four
   buckets.
4. A reviewer can reach the standard the review applies from within the files
   the gate points it at.
5. The `visual-review` capability is reachable from the design review path, and
   a review of a renderable surface states whether it was reviewed against a
   rendering or against prose.
6. The Designer Agent's own file contains the project's visual language — its
   token set, type scale and spacing steps — as the baseline it checks against.
7. The five agents' separation of concerns is intact: the Designer owns visual
   critique, and no other reviewer's remit grew a visual mandate.

---

## Flagged decisions (each taken with a default)

Confirm or change each. A default taken is not a decision avoided; it is a
decision recorded.

| # | Decision | Default taken | Why |
|---|---|---|---|
| 1 | **Where the standard lives** — one shared rubric file, or expanded inside the Designer Agent | **One shared rubric** (`.agents/skills/start/rubrics/visual-design-rubric.md`), matching the five rubrics that already exist there; the Designer Agent loads it and holds the workflow | The house already separates "how to review" (agent) from "what good is" (rubric). Duplicating criteria into two agent files (the canonical and the `start/agents/` copy) is the drift already visible in the gate files. |
| 2 | **Do visual findings block?** | **Yes — a visual finding can return NEEDS_REVISION** | Requirement 1. A standard that cannot block is advice. |
| 3 | **Is the Designer's visual mandate new, or a split of an existing one?** | **Split, not addition** — the Designer keeps API/DX and gains visual, because "design" in the gate's name already promised it | Adding a sixth reviewer would raise the gate's cost and violate constraint 5. |
| 4 | **Does the review require a rendering for every surface?** | **No — required only when the design is renderable and a render is available; otherwise the review states which it used** | A design reviewed before any code exists cannot always be rendered. Requirement 6's honesty clause covers the gap without blocking every early design. |
| 5 | **Tufte's chart-specific principles (lie factor, small multiples, sparklines)** | **Included, but scoped to information display** — they apply to tables, charts and dense data surfaces, not to a button | They are the strongest part of the source material and directly actionable for a UI that shows logs, transcripts and metrics. Applying them to a dialog would be cargo-culting. |
| 6 | **Does this touch shipped screens?** | **No** — standard only; no screen is redesigned under this work | Out of scope above. Retrofitting is a separate decision the operator makes with a design in hand. |
| 7 | **Which existing files are rewritten vs. left alone** | **Rewrite**: `designer-agent/agent.md`, the gate's Designer prompt, new rubric, `visual-review` wiring. **Leave alone**: the other four agents, the requirement-baseline section, `seal.css` | Minimal blast radius. The other four agents are not the problem. |

---

## Evidence this is worth doing

- The Designer Agent contains zero occurrences of hierarchy, spacing,
  whitespace, typography, density, contrast, rhythm, palette, grid, scale or
  proportion.
- The 2026-11-12 files-view gate's Designer section is a token audit plus three
  interaction blockers; the visual outcome was delegated to a final unit named
  "style/token pass".
- The 2026-11-12 files-view design's own §2 justification was "token/emoji/
  layout drift" — visual drift — and the gate did not have a reviewer whose job
  was to prevent more of it.
- `visual-review` exists, can screenshot, and is referenced by no agent and no
  gate.
