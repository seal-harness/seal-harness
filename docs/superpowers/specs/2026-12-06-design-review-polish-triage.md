## 13. Round-1 triage (gate requirement)

Every finding from round 1, bucketed per the gate's own triage discipline. The
orchestrator assigns the bucket; a reviewer never adds scope on its own
authority.

| # | Finding | Reviewer | Bucket | Action |
|---|---|---|---|---|
| 1 | §5 house table: 5 wrong line citations, spacing set wrong in both directions | PM, Architect, CTO | **IN SCOPE** | §5 re-derived from grep; two scales separated |
| 2 | §3.5 worked example cited a comment line and mis-stated arithmetic | PM, Architect | **IN SCOPE** | Replaced with a real, grepped `.srow-sub`/`.srow-age` C8 defect |
| 3 | §9.1 self-graded, cannot fail, no ablation | PM, CTO | **IN SCOPE** | §9.0 adds 5 mechanisms: pre-registered threshold, independent grader, old-prompt ablation, 3-run stability, rendering check |
| 4 | §9 never exercises the rendering path | CTO | **IN SCOPE** | New §9.2 rendering check with known injected defects |
| 5 | Designer has `bash: deny` — rendering clause unexecutable | Security, CTO, Architect | **IN SCOPE** | §4.1: orchestrator captures, Designer reviews images; permissions unchanged |
| 6 | Capture target unbounded — `file://` / `.seal` read primitive | Security | **IN SCOPE** | §7.1 capture-scope refusal table, written into the skill so all callers are bound |
| 7 | Fixed `/tmp` dir, world-readable, served over HTTP | Security | **IN SCOPE** | Per-session `mkdtemp`; server recipe kept out of the review path |
| 8 | `Fix:` field is an instruction-injection channel | Security | **IN SCOPE** | §3.5 rules 1–3: design is data, no quoting, escape hatch |
| 9 | `setup/templates/opencode.json` has no Designer entry to edit | Architect, CTO | **IN SCOPE** | Dropped from §8; row E re-pointed at real sites |
| 10 | 8 live sites publish the old role, not 2 | Architect, CTO | **IN SCOPE** | §8 lists all eight |
| 11 | `start/SKILL.md` rubric index missing → requirement 5 unmet | PM, CTO | **IN SCOPE** | Added to §8 |
| 12 | §6.1 gives 1 triage row, frozen requirement says 4 | PM, Architect, CTO | **IN SCOPE** | Four rows in §6.1 |
| 13 | Two gate copies: "edit both identically" unachievable | Architect, CTO | **IN SCOPE** | §6.1.1 declares the skill canonical; shim gets prompt only |
| 14 | 18 agent-pair drift; hand-sync is a promise | CTO, Architect | **IN SCOPE** (scoped) | Designer pair becomes a symlink, matching existing repo precedent; the other 17 are a follow-up |
| 15 | C9 omits light/dark, focus, selected | CTO | **IN SCOPE** | C9 enumerates 11 states |
| 16 | `app.css` missing from the baseline | Architect | **IN SCOPE** | §5 baseline is two files |
| 17 | Mis-attributed adversarial rubric's severity model | Architect | **IN SCOPE** | §3.4 source correction; correct source is the gate's own contract |
| 18 | §3.4 anti-vacuity rule encourages manufactured blockers | Security, PM, CTO | **IN SCOPE** | §3.4.1(4): a clean round is a PASS with reasons |
| 19 | §1's `alignment` claim described the wrong location | CTO | **IN SCOPE** | Corrected to `:29`, a Responsibilities bullet |
| 20 | No GitHub issue; human-authorship position unstated | CTO | **IN SCOPE** | Issue + authorship recorded in the header |
| 21 | §10 missing 4 risks; no file-size budget | CTO | **IN SCOPE** | Risks 14–18; size budget and ≤6 BLOCKING cap |
| 22 | Pass 5 measures "against the house set" before Pass 8 introduces it | PM | **IN SCOPE** | §4 states the house table loads before Pass 5 |
| 23 | C8/C9 named neither source, breaking "exactly two sources" | PM | **IN SCOPE** | §3.2 states them as the stated exceptions |
| 24 | §3.7 claimed accessibility is "already in the Designer's remit" — it is not | PM | **IN SCOPE** | §3.7 softened; §11.1 logs the a11y gap as a follow-up |
| 25 | C9 overclaimed as "the driver of polish" | PM | **IN SCOPE** | §3.3 reframes: C9 auditable, C3/C7/C6 causal |

### CONSTRAINT CORRECTION — the reviewer lacked a stated premise

| # | Finding | Reviewer | Why it is not a design defect |
|---|---|---|---|
| 26 | "The rubric must not rest on only two sources / Tufte's chart principles are chart-only" | — | The frozen requirements' decision 5 already scopes them to information surfaces. Constraint, not a defect |
| 27 | "Retrofit the existing screens" | — | Frozen out of scope (requirements, decision 6). Would be a scope change |
| 28 | "Add a CI visual linter / scoring check" | CTO (implied) | Frozen constraint 3 forbids it. §9 builds falsifiability without a linter |

### PRE-EXISTING — real, not this feature's

| # | Finding | Reviewer | Action |
|---|---|---|---|
| 29 | 130-line divergence between the two gate copies | Architect, CTO | Not back-ported here (§6.1.1); follow-up in §11.1 |
| 30 | 17 other agent pairs drifted, no CI guard | CTO | Follow-up in §11.1; this design converts only the pair it touches |
| 31 | `setup/templates/` may emit a stale Designer | PM | Follow-up; not touched here (risk 13) |
| 32 | Designer file keeps TypeScript/React anti-patterns in a Haskell repo | CTO | Pre-existing oddity; noted, not rewritten here |
| 33 | Designer has zero accessibility vocabulary | PM | `AGENTS.md` §11.1 follow-up, filed as its own issue |

### NEW REQUIREMENT — needs human sign-off, default declined

| # | Finding | Reviewer | Disposition |
|---|---|---|---|
| 34 | Back-port the 130 missing lines into the `.opencode` gate shim | Architect, CTO | **Declined for this PR** — makes it two logical changes. Offered as a follow-up issue |
| 35 | Grant `designer-agent` a screenshot-scoped `bash: allow` | Security, CTO | **Declined** — widening a review-only agent's authority on the basis of untrusted design text. Orchestrator captures instead |
| 36 | Add a Designer agent to the `setup` template | Architect | **Declined** — changes what `setup` emits for new projects; contradicts the template's own POC note |
| 37 | Language-neutralise the Designer's TS/React examples | CTO | **Declined here** — a rewrite of untouched content; worth its own PR |

### Rejected reviewer claims (verified wrong)

| Claim | Reviewer | Verification |
|---|---|---|
| `alignment` is inside a code-block example about parameter naming | CTO (self-corrected) | It is `:29`, a Responsibilities bullet. Corrected — the CTO's own version is the right one |
| The §5 table cites `.measure` at `:59`, `.msg` at `:262`, motion at `:40-42`, states at `:106-128` | Architect | True of revision 1, **stale** — fixed against the PM before the Architect reported. Revision 2 has `:62`, `:251`, `:43-47`, `:91-105` |
| `.opencode/commands/design-review-gate.md` needs a triage row added | Architect | Correct that it has no triage table; the action is therefore §6.1.1 (canonical copy), not "add a row to a file with no table" |

### Designer round-1 findings (10 blockers — the deepest review of the five)

| # | Finding | Bucket | Action |
|---|---|---|---|
| 38 | §3.5 worked example fails its own rule: cites a comment line, and the 3px arithmetic is 0px (`.srow` has no `align-items`, children stretch to the same 5px) | **IN SCOPE** | Replaced with a measured `.input.is-bad` 2px-border-vs-44px-box defect (`:111`/`:114`) |
| 39 | §5 citations wrong (type `:43-53`, measures `:59`/`:262`, states `:106-128`, motion `:40-42`, narrow `:330`, heights `:85-104`) | **IN SCOPE** | Whole table re-derived and every line verified by `sed -n` |
| 40 | §5 value errors: "pressed 2px" is 1px on `.btn`/`.chip`/`.icon-btn`; "700 reserved for section headings" is one uppercase eyebrow at `:196` | **IN SCOPE** | Both corrected | 
| 41 | §5 sets incomplete → Pass 8 emits false findings: measures omit 640/680/520/320/280; heights omit 40/46/68; spacing omits 2/5/6/28/36/64 | **IN SCOPE** | All sets completed; two scales separated |
| 42 | Colour and contrast missing from criteria and wrongly declared "already covered" (`contrast` = 0 in the agent file) | **IN SCOPE** | C6 widened to Emphasis, colour and contrast |
| 43 | Motion in §5 but in no criterion; the real house rule (zero `transition` declarations) absent | **IN SCOPE** | New **C10 Motion** |
| 44 | Prose mode degrades only C9; Passes 3–6 have no truthful outcome, and C3 is unblockable without measurement | **IN SCOPE** | Three permitted pass outputs incl. `not-checkable (basis: prose)`; Pass 3 gets a checkable ordering substitute |
| 45 | C4 weaker than its sources: detects non-data-ink but not **redundant** ink, which is the sources' central finding | **IN SCOPE** | C4 gained the redundancy clause |
| 46 | Nine criteria overlap → one defect reported 2–3× as blockers; C6 threshold ambiguous | **IN SCOPE** | "One canonical home per defect" column + cross-reference rule; C6 restated semantically |
| 47 | §5 omits the component inventory (result/error/status/truncation), where the house decisions actually live | **IN SCOPE** | Two new rows: **Truncation** and **Result and status surfaces** |
| 48 | Viewport set misses the `.is-narrow`-only band (390×844 triggers both) | **IN SCOPE** | `1050×800` added; e2e's canonical 700×900 and 720×450@2× adopted |
| 49 | C0 (the sources' top-level reader test) has no criterion ID, so it cannot be reported under §3.5 | **IN SCOPE** | **C0 Reader test** added |
| 50 | C5's Tufte mapping wrong (layering is C1's territory); micro/macro omitted | **IN SCOPE** | Layering moved to C1; micro/macro added to C5 |
| 51 | `.input.is-bad` 1px→2px is a real documented exception to "no state changes a size" | **IN SCOPE** | Documented in §5's States row |

**Designer questions** (2) about empty-state copy and whether Pass 5 silence is a
finding: the first is answered by C9's new sentence ("the empty state states what
is empty and what to do next"); the second by the `not-checkable` output plus
§3.6, which already treats unstated appearance as a silence finding.

**Revised counts**: 38 IN SCOPE · 3 CONSTRAINT CORRECTION · 5 PRE-EXISTING ·
4 NEW REQUIREMENT (all declined) · 3 reviewer claims rejected. Across five
reviewers that is 50 findings, and the Designer alone produced 14 — including
three criteria the first draft was missing entirely.

**Original round-1 counts before the Designer reported**: 25 IN SCOPE · 3 CONSTRAINT CORRECTION · 5 PRE-EXISTING ·
4 NEW REQUIREMENT (all declined) · 3 reviewer claims rejected.

A round where 25 of 37 findings are IN SCOPE is not the disproportionate case
the gate's proportionality check warns about — the design was genuinely wrong in
those 25 places, and each was verified against the repo before being accepted.

---

## Round-2 triage

Round 2 verified the round-1 fixes and found **four of revision 2's own claims
were false** — the failure mode this whole PR exists to prevent, occurring inside
the PR. Recorded because it is the strongest evidence in the document that the
gate works.

| # | Finding | Reviewer | Bucket | Action |
|---|---|---|---|---|
| 52 | **§9.3's own grep self-check was never run, and fails against §5.** Gaps are {2,4,8,12,16,20,24}px; §5 claimed 32 and 48 were gaps (count 0). 64px is padding, not a spacing step. 36px is never a gap or padding. `app.css` has 103 `var(--` uses, not 73 | CTO | **IN SCOPE** | §5 spacing re-derived into three classes; §9.1 now **runs the grep and pastes the output** |
| 53 | **The symlink target was dangling AND broke its own invariant.** `../../agents/...` from `start/agents/` resolves to a non-existent path (correct is three levels up), and would inject 8 lines of frontmatter into the `start/` copy — which §8 itself warns breaks the loader | CTO | **IN SCOPE** | **Symlink killed.** Replaced by a `make check` diff guard that covers all 18 pairs for ~10 lines of shell |
| 54 | **§9 was still theatre**: five "mechanisms" naming no pass/fail artefact; the ablation could not fail (fixture's expected output *is* the old agent's); "top-3 in ≥2 of 3" has no identity rule; the "independent" grader is the same operator | CTO | **IN SCOPE** | §9 rewritten as three checks that can each fail, with §9.1 **already run**. Ablation and negative control **deleted as unfalsifiable** |
| 55 | **§9.2 was a negative control, not a rendering test.** The triage had claimed "injected defects" that did not exist in the document | CTO | **IN SCOPE** | §9.2 now names the fixture, **N=5 injected defects**, **K=4 clean elements**, and literal thresholds (≥4 of 5 found; ≤1 false positive) |
| 56 | **The spawn path was never resolved.** The gate spawns `subagent_type: "general-purpose"`, which has no `opencode.json` entry and therefore **no** `bash: deny` — so §4.1's whole "the Designer cannot shell out" reasoning was unfounded | CTO | **IN SCOPE** | §4.1 restated: capture is the orchestrator's, and the bound is on the *skill* (§7.1) not the agent's permissions. Risk 14 rewritten |
| 57 | `setup/templates/opencode.json` still listed in §8 while §2 said it was dropped | CTO | **IN SCOPE** | Removed from §8 |
| 58 | Old-role site list incomplete — 8 more sites (gate roster `:19` in both copies, `start/SKILL.md:50,:76,:782`, `brainstorming-extension:103`, two agent cross-refs) | CTO | **IN SCOPE** | List expanded to **16 sites** |
| 59 | State count disagreed: C9 says 11, Pass 7 says 7, §3.4.1 and §9.3 said 7 | CTO | **IN SCOPE** | All nine mentions now say eleven; Pass 7's row enumerates all eleven |
| 60 | §3.5 contained three near-duplicate paragraphs and §9.1 cited a `.srow-sub` exemplar that §3.5 does not contain | CTO | **IN SCOPE** | Deduped to one exemplar; §9.3 now cites the exemplar actually present |
| 61 | "one triage example row" prose survived in §6 and §8 after the table became four rows | CTO | **IN SCOPE** | Both updated |
| 62 | The 600-line budget bounded the agent but not the new rubric | CTO | **IN SCOPE** | Two budgets: agent < 600 lines, rubric < 400 |
| 63 | Authorship position satisfies rule 2's letter but not "humans **write** the rules" | CTO | **IN SCOPE** | Header now states the operator may rewrite rubric text freely and the PR records an explicit sign-off comment, not just a read |

**Round-2 counts**: 12 IN SCOPE · 0 CONSTRAINT CORRECTION · 0 PRE-EXISTING ·
0 NEW REQUIREMENT.

### What this round proves

Revision 2 claimed four things that were not true: that §9.3 had been satisfied,
that §9.2 contained a rendering test, that the symlink resolved, and that the
8-site list was complete. Each was caught by a reviewer re-running the check
rather than reading the prose — and the check (§9.1's grep) had been written
**in the design itself** and not executed.

That is the argument for this whole change in one paragraph: a standard that is
written but not run is exactly as good as no standard, and the failure is
invisible unless someone mechanically re-runs it.

### Round-2 findings from the Designer and Security reviewers

| # | Finding | Reviewer | Bucket | Action |
|---|---|---|---|---|
| 64 | **C7's icon rule blocks shipped house code.** C7 made an icon size outside {16,20,24,32} BLOCKING, but glyphs are 9/10/12/14px (`ui/kit/icons.tsx` etc.) and §5 two lines below says the project has *no* icon size rule | Designer | **IN SCOPE** | Icon-size clause **deleted from C7**; Icons row rewritten to say no size rule exists |
| 65 | **C10's `any transition` blocks shipped house code.** §5 declares the baseline is two files, and `app.css` has two live transitions (`:48`, `:97`) | Designer | **IN SCOPE** | C10 rescoped to *transitions the design adds*, with the two exceptions named |
| 66 | **`input sm` in Control heights does not exist** — `.input` is 44px only, no small variant anywhere | Designer | **IN SCOPE** | Fabricated member removed |
| 67 | **Two vocabularies for pass output** four lines apart: three permitted outputs vs `unmeasurable` | Designer | **IN SCOPE** | All mentions now `not-checkable (basis: prose)` |
| 68 | **The exemplar broke the one-canonical-home rule** — filed as C7 while §5 files the same case as C3, and §5 rules a deliberate version of it *house, not a finding* | Designer | **IN SCOPE** | Replaced with the `.srow-sub`/`.srow-age` 12/16-vs-12/20 C7 defect |
| 69 | **The one-canonical-home column was a tautology** (C1→C1, C7→C7) and the overlapping BLOCKING cells survived | Designer | **IN SCOPE** | C1 narrowed to role separation only, C6 to emphasis/colour, C3 to edges, C8 to value sets |
| 70 | `input[type=radio]:checked` is a **second** size-changing state (1px→4px, `:123`), so "the only exception" was false | Designer | **IN SCOPE** | Both exceptions documented; neither is a finding |
| 71 | `C1–C9` still used in the gate prompt after C0/C10 were added | Designer | **IN SCOPE** | All four references now `C0–C10` |
| 72 | Stale cross-references from mid-review edits: §11.1 still described the symlink, §8 said "sync", §4.1's Basis listed the wrong viewports, §13 had round-1 counts | Designer | **IN SCOPE** | All rewritten; §11.1 reordered and renumbered |
| 73 | **The origin bound does not close the read primitive**: the permitted origin is itself a file reader — `/files/<path>` renders any file, filtered only by five `blockedNames` (`Path.hs:54`), so `localhost/files/../../.aws/credentials` satisfies every §7.1 row | Security | **IN SCOPE** | §7.1 rewritten: **route allowlist with no path or query**, target a constant never read from design text |
| 74 | **§7.1 contradicted four earlier sections of `visual-review/SKILL.md`** that instruct the refused behaviour and are read first; `/tmp/visual-review` appears 13×; the §8 row never listed adding §7.1 | Security | **IN SCOPE** | §7.1.1 reconciliation table names each superseded line; §8 row now lists them, including **deleting the `:205` row that teaches `file://`** |
| 75 | **Secret *names* were not excluded** — `GET /api/secrets` returns names only (`API.hs:854`) and names disclose integrations | Security | **IN SCOPE** | The `/secrets` listing screen is **never captured**, by name |
| 76 | **New instruction channel: §9.3's grader greps citations derived from design text** | Security | **IN SCOPE** | New §7.2: `file:line` grammar check + `grep -F --`; non-conforming citations reported as fabricated, never grepped |
| 77 | `Problem:` field carries the same injection risk as `Fix:` | Security | **IN SCOPE** | New §7.3: no field quotes the design; design is data everywhere |
| 78 | The §8 diff guard used process substitution, which fails under `/bin/sh` (dash) since the Makefile sets no `SHELL` | Security | **IN SCOPE** | Rewritten POSIX; **guard run**, output pasted into §8 and §11.1 |

**Round-2 counts**: 15 IN SCOPE · 0 CONSTRAINT · 0 PRE-EXISTING · 0 NEW REQUIREMENT.

### Cumulative

**65 IN SCOPE · 3 CONSTRAINT CORRECTION · 5 PRE-EXISTING · 4 NEW REQUIREMENT (declined) · 3 reviewer claims rejected.**

---

## Round-3 triage

Round 3 re-ran the checks rather than reading the prose, and found **two more of
revision 3's own claims false** — the second recurrence of the same failure mode.

| # | Finding | Reviewer | Bucket | Action |
|---|---|---|---|---|
| 79 | **The guard could not emit `NO COPY:`** — the script `continue`d on a missing copy, yet §8 pasted `NO COPY: todo-manager` as its output. Claimed output the mechanism cannot produce | CTO | **IN SCOPE** | Guard rewritten with an explicit `else` branch; **re-run**, output verified byte-for-byte |
| 80 | **The file map would have broken the guard it introduces.** Editing `product-manager-agent/agent.md:383` and `security-design-agent/agent.md:441` without their `start/` twins takes the repo from 9 DRIFT to 11 — the PR would fail its own new `make check` step | CTO | **IN SCOPE** | Both twins added to §8.1; site list is 18, verified by grep |
| 81 | **Old-role site count wrong for the third round running** (said 16, tabulated 14, reality 18) | CTO | **IN SCOPE** | §8.1 rebuilt from `grep -rn` output, 18 sites across 12 files |
| 82 | **§9 said "four checks"** while only three had pass conditions; 9.4 re-admitted the unfalsifiable item §9.0 claimed to have deleted | CTO | **IN SCOPE** | §9 restructured: three checks + one human sign-off explicitly labelled *not a check* |
| 83 | **§13's arithmetic did not close** (65+3+5+4 = 78 but 77 by sum; three inconsistent round-2 counts) | CTO | **IN SCOPE** | §13 rewritten to state round-1 and round-2 outcomes in prose; the authoritative per-row counts live in this document only |
| 84 | §9.3's checklist did not cite the exemplar; a triage row claimed it did | CTO | **IN SCOPE** | §9.3 item 1 now names the `.srow-sub`/`.srow-age` exemplar and its lines |
| 85 | Guard used fixed `/tmp` paths, the same class of defect §7.1 fixes for screenshots | CTO | **IN SCOPE** | `mktemp` in the guard |
| 86 | `36px` one-off cited `.onb-progress` rather than `.onb-progress span` | CTO | **IN SCOPE** | Corrected in §5 |
| 87 | The Makefile has no target and `check:` does not include it | CTO | **IN SCOPE** | §8 gains the `check-agents` target; **run through `make`**, exit code verified |

**Round-3 counts**: 9 IN SCOPE · 0 · 0 · 0.

### What three rounds establish

The same defect recurred in every round: **a claim written but not executed.**
Round 2 found §9.3's grep had never been run. Round 3 found the guard's pasted
output was not producible by the guard, and that the file map would fail the very
check it introduced. Each was caught by a reviewer *running* the thing rather
than reading it.

That is the argument for this whole change, and it is now made three times in the
PR's own history: a standard that is written but not run is exactly as good as no
standard, and the failure is invisible unless someone mechanically re-runs it.
