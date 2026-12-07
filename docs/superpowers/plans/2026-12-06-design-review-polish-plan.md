# Design review that reaches polish — Implementation Plan

**Status**: draft — awaiting the Plan Review Gate (3 adversarial reviewers).
**Design**: `docs/superpowers/specs/2026-12-06-design-review-polish-design.md`
**Requirements**: `docs/superpowers/requirements/2026-12-06-design-review-polish-requirements.md`
**Branch**: `agents/design-review-polish`

---

## Why this plan is shaped this way

This is a prose change with no unit tests, in a repo whose own rule is that "the
tests pass" is not the same claim as "it works". Four gate rounds established one
pattern worth encoding in the plan itself: **every false claim in this work was a
claim written but not executed.** So each work unit below ends in a command whose
output is pasted into the PR, not in a statement that the work is done.

The plan is five units. Units 1–2 are mechanical and fully verifiable. Unit 3 is
the substance. Units 4–5 are the wiring and the guard.

---

## Work unit 1 — The rubric (artefact A)

**Files**: `.agents/skills/start/rubrics/visual-design-rubric.md` (new)

**Do**:
1. Write the rubric: the house four-line header (`# Visual Design Rubric`,
   `**Used By**: Designer Agent`, `**Purpose**:`, `**Version**: 1.0`), then
   §3.1 when it applies, §3.2 provenance, C0–C10 with BLOCKING conditions and
   the one-canonical-home column, §3.4 severity, §3.4.1 proportionality, §3.5
   evidence rule with the `.srow-sub`/`.srow-age` exemplar, §3.6 silence rule,
   §3.7 non-findings.
2. Keep it under 400 lines (design risk 15).

**DoD**:
- C0–C10 all present, each with a question, a BLOCKING condition and a home.
- The provenance table names visualmess.com and Tufte, and **states that C8/C9
  are the exceptions**; text is restated, not quoted.
- Iconography is explicitly not constrained.
- The exemplar cites `seal.css:214`/`:215`.
- Header matches the other five rubrics line-for-line in shape.

**Verify**:
```bash
wc -l .agents/skills/start/rubrics/visual-design-rubric.md      # < 400
grep -c '^| C[0-9]' .agents/skills/start/rubrics/visual-design-rubric.md  # 11
diff <(head -4 .agents/skills/start/rubrics/code-review-rubric.md) \
     <(head -4 .agents/skills/start/rubrics/visual-design-rubric.md)  # same shape
grep -n 'seal.css:214' .agents/skills/start/rubrics/visual-design-rubric.md
```
Paste that output in the PR.

---

## Work unit 2 — The agent (artefact B)

**Files**: `.agents/agents/designer-agent/agent.md` (rewrite),
`.agents/skills/start/agents/designer-agent.md` (sync by hand)

**Do**:
1. Keep the existing API/DX rubric, anti-patterns and review steps.
2. Add: the "does a person look at this?" scope question; the eight passes with
   their required output lines and the three permitted outputs; the §5 house
   language table; the requirement to load the rubric; `Basis:` reporting.
3. Keep the whole file under 600 lines (risk 15).
4. Sync the body to `start/agents/` **without frontmatter**.

**DoD**:
- Eight passes present, each with an output line.
- Three permitted outputs stated: `PASS:`, `FINDING:`, `not-checkable (basis: prose)`.
- The §5 table present with all 14 rows.
- `visual: applies / does-not-apply` scope question present.
- The Designer's `edit: deny` / `bash: deny` mentioned as unchanged, and capture
  is the orchestrator's (§4.1).

**Verify**:
```bash
wc -l .agents/agents/designer-agent/agent.md                     # < 600
grep -c 'not-checkable' .agents/agents/designer-agent/agent.md   # >= 1
make check-agents                                                # designer-agent must NOT appear
```

---

## Work unit 3 — The gate prompt (artefact C)

**Files**: `.agents/skills/design-review-gate/SKILL.md` (canonical),
`.opencode/commands/design-review-gate.md` (shim)

**Do**:
1. Replace the Designer prompt in **both** copies with the six-point version
   from design §6.
2. Add the four triage example rows to the **canonical file only** (§6.1.1 — the
   shim has no triage table).

**DoD**:
- Both copies contain the new Designer prompt and reference the rubric.
- Both say a visual violation is BLOCKING on its own.
- Both say `C0–C10`, not `C1–C9`.
- The canonical file has four triage rows; the shim is unchanged beyond the prompt.

**Verify**:
```bash
grep -c 'visual-design-rubric' .agents/skills/design-review-gate/SKILL.md       # >= 1
grep -c 'visual-design-rubric' .opencode/commands/design-review-gate.md         # >= 1
grep -c 'C0–C10' .agents/skills/design-review-gate/SKILL.md                     # >= 1
grep -c 'IN SCOPE.*CONSTRAINT\|NEW REQUIREMENT' .agents/skills/design-review-gate/SKILL.md
```

---

## Work unit 4 — The screenshot skill (artefact D) — the security-critical unit

**Files**: `.agents/skills/visual-review/SKILL.md`

**Do**:
1. Add a **Design critique mode** section: the eight passes as a checklist, the
   rubric link, the five-viewport set.
2. Add §7.1's **enumerated allowlist** — the six literal routes.
3. Add §7.1.1: **load-and-screenshot only** — no `page.evaluate`, no script
   injection, no clicking, no typing, no hovering, no `showHidden`.
4. Apply the ten-row reconcile (§7.1.2): rewrite `:19`, `:54`, `:64`, `:65`,
   `:85`; **delete** `:72`, `:73`, `:91`, `:205`; replace the 13
   `/tmp/visual-review` literals with a per-session `mkdtemp`; **delete the
   `python3 -m http.server` recipe outright**.

**DoD**:
- The file contains **no** `file://` instruction, **no** "deployed URL"
  instruction, **no** script-injection advice, **no** `--wait-for-timeout`, and
  **no** `/tmp/visual-review`.
- The allowlist is present as a literal set and excludes `/files`,
  `/settings/secrets` and `/settings/repositories`.
- The no-interaction rule is stated as a rule, not a preference.

**Verify** — this unit's verification is the whole point:
```bash
f=.agents/skills/visual-review/SKILL.md
grep -c 'file:///' $f                    # must be 0  (instruction form; the
                                         # refusal row '`file://` of any kind'
                                         # is the sole permitted mention)
grep -c 'deployed' $f                    # must be 0
grep -ci 'javascript injection' $f       # must be 0
grep -c 'wait-for-timeout' $f            # must be 0
grep -c '/tmp/visual-review' $f          # must be 0
grep -c 'http.server' $f                 # must be 0
# and the gates that catch a FREE-FORM capture target, which the six above miss:
grep -c '<URL>' $f                       # must be 0  (bare <URL> placeholders)
grep -c 'BASE_URL' $f                    # must be 0
grep -c 'URL_OR_FILE_PATH' $f            # must be 0
# positive assertion: the ONLY target forms left are the allowlisted route and
# the named fixture constant
grep -o 'ALLOWLISTED_ROUTE\|VISUAL_REVIEW_FIXTURE_ORIGIN' $f | sort -u
```
Any non-zero on the first nine is a failure of this unit. Paste all counts in the
PR.

**Why the extra three exist.** A round-4 review found that the original six gates
were blind to a free-form target: three bare `<URL>` responsive-testing commands
and a `<BASE_URL>#/$i` slide loop would have survived a green run. The bound on
*which URLs* is the load-bearing half of the fix, so the gates have to see a
placeholder, not just a scheme.

---

## Work unit 5 — Role sites, rubric index, and the guard (artefacts E, F)

**Files**: 18 role sites (§8.1), `.agents/skills/start/SKILL.md` (rubric index),
`Makefile` (`check-agents`).

**Do**:
1. Edit all 18 sites so the Designer's role reads as UX, API design, developer
   experience **and visual design**. Include **both** `start/agents/` twins.
2. Add the sixth rubric to the index at `start/SKILL.md:797-802` with its
   `# Used by Designer Agent` comment.
3. Add the `check-agents` target from §8.2 and wire it into `check`.

**DoD**:
- `grep -rn 'UX/API design\|UX, API design' .agents .opencode` returns hits only
  where the new wording legitimately retains them (none, ideally).
- `make check-agents` passes for `designer-agent`, `product-manager-agent` and
  `security-design-agent`, and reports the pre-existing nine DRIFT + one NO COPY.
- `check:` includes `check-agents`.

**Verify**:
```bash
grep -rn 'UX/API design' .agents .opencode --include='*.md'   # expect 0
make check-agents 2>&1 | grep -E 'designer|product-manager|security-design'  # expect none
grep -A2 '^check:' Makefile | grep check-agents
```

---

## Final verification (the §9 checks from the design)

| Design check | How it is satisfied here |
|---|---|
| **9.1** House-table self-check | Unit 1 and 2 embed §5; run the six greps and paste output |
| **9.2** Rendering check | Build `frontend/e2e/fixtures/visual-review-fixture.html` with N=5 defects and K=4 clean elements; serve it from a static server rooted at `frontend/e2e/fixtures/`; run one Designer review on it; record found/flagged |
| **9.3** Blind review | Run the new prompt on the 2026-11-12 files-view design; grade against the 7-item checklist; commit the record |
| **9.4** Human sign-off | Operator runs one real review and reads the Designer section |

**`make check` must be green** before the PR is marked ready. This change adds a
Makefile target, so `make check` itself is the gate.

---

## Risks specific to execution

| Risk | Mitigation |
|---|---|
| Unit 4's deletions are the security fix; a partial edit leaves the hole | The six greps above are the DoD, and any non-zero fails the unit |
| Unit 5's twin edits are easy to miss | `make check-agents` fails if a pair drifts — the guard catches its own omission |
| Agent file exceeds 600 lines | Checked in the unit's DoD |
| The rubric drifts from the design during writing | §5's table is the single source; the design's line citations are already verified |

---

## What this plan does NOT do

No retrofit of shipped screens, no CI visual-quality check, no brand guidance, no
accessibility scanner, no change to `seal.css`/`app.css`, no Haskell. As the
frozen requirements state.
