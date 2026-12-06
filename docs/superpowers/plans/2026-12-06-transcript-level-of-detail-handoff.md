# Handoff — transcript level of detail

**Written**: 2026-12-06
**Branch**: `feat/transcript-level-of-detail` (pushed)
**State**: requirements frozen, design gate-approved, plan revised and ready.
**Implementation has not started.**

This document exists so the work can be picked up cold, by a person or an agent,
without re-running the gates or re-deriving the reasoning.

---

## 1. Read these, in this order

| Document | What it is | Status |
|---|---|---|
| `docs/superpowers/requirements/2026-12-06-transcript-level-of-detail-requirements.md` | The operator's review surface: user-facing behaviour only. The **authority on scope**. | **FROZEN** 2026-12-06. Changing it is a scope-change request needing human sign-off |
| `docs/superpowers/specs/2026-12-06-transcript-level-of-detail-design.md` | How it will be built. Rev 4. | **Gate-approved** (round 3: 3 × APPROVED, 2 × NEEDS_REVISION on 3 blockers, all fixed) |
| `docs/superpowers/plans/2026-12-06-transcript-level-of-detail-plan.md` | The TDD plan: 8 work units, ~100 RED tests, file scopes, traceability, risks. Rev 4. | Revised after 3 gate rounds. **Not** re-reviewed a 4th time, by operator decision |

Read the frozen requirements first. It is ~2 minutes and it is what every later
argument is measured against.

---

## 2. What is being built, in one paragraph

The session transcript currently lists **model calls**, not a conversation: one
"fix the failing test" produces five assistant rows and several tool-step rows,
each printing sender, time, model and token count. The change adds **one linear
Level-of-Detail control** to the session page: three numbered positions from
"Less detail" to "More detail", where position 1 shows your message, one
informative line summarising the turn's work, and the turn's final reply — so a
session reads like a text conversation. Every row keeps its own expand/collapse
control at every position, overriding the level for that item alone. Nothing is
ever hidden; folded content is one click or one position away.

## 3. The five decisions the operator took

Recorded so they are not re-litigated:

1. **One position for the reader**, across all sessions, remembered across reloads,
   tabs and restarts (`sharedStore`, not `tabStore`).
2. **A position change clears individual overrides**, so each position is exactly
   what it says.
3. **The control is numbered position buttons** (1 2 3) with the ends labelled
   "Less detail" / "More detail" — not a slider, so every position is exactly
   reachable by keyboard and touch.
4. **No position carries a name.** Each has a one-line hint, on hover and to
   assistive technology, never permanently on screen.
5. **Sessions open at position 1.**

Plus, taken at design and plan review: a turn that ran no tools shows no work
line; the end labels keep their words at every width; e2e sets position 3 and
keeps its assertions; the control is usable in an archived session; "what ran" is
humanised (`read 2 files, ran make check`); the work line's treatment is **one**
rule in `src/styles/app.css`.

---

## 4. The two invariants that make the whole thing work

Both were established during the design gate after six independent reviewers found
the same class of defect. **Read these before touching any code.**

> **FOLD INVARIANT.** Everything that decides what is open is either
> **(a) derived** from inputs a level change cannot reach — the level, the turn's
> `running` state, `pinned`, `anchor` — or **(b) tagged** with the level it was
> made at, so a stale map is **inert by construction**. Nothing that decides what
> is open lives as a plain entry in a map that gets cleared.

> **CEREMONY INVARIANT.** Every change that adds or removes rows goes through
> **one** pre-commit ceremony, `beforeFold`, keyed on **the change** — the level
> value (whoever changed it, including another tab), a turn toggle, a reveal, or a
> turn starting/finishing — never on the control that caused it.

The ceremony order is fixed and must not be reordered:

```
beforeFold  [ remember() → prepare() → renderRows → re-anchor range → clear heights+guess ]
   → commit the bundle
   → layout effect  [ remember(), goToGoal(), goToPlace(), apply() ]
   → redraw
```

Never `flushSync` before `prepare()`.

## 5. The five facts that cost the most to establish

1. **`MessageRow` has no `convLen`.** The field is `forkAt`. `convLen` lives on
   `WireEntry`. Grouping uses **row order and `from: 'you'`**, never either name.
2. **`entry: null` is not unique to the new row kind.** The live row
   (`session.ts:75`) and notice rows (`notices.ts:11`) both have it. `newBelow`
   must skip by **kind**, or a growing reply starts counting as a new message.
3. **The `HIDDEN` secret gate is applied inside `stepOf`** (`steps.ts:99-104`).
   A new module that humanises labels must consume `Step` — never `Call.input` —
   or it re-opens the hole.
4. **jsdom does not resolve stylesheets** (no `css: true` in any vitest project).
   Style assertions must read **inline** `element.style`, as
   `Transcript.tsx:41`'s `UNSEEN` object does. jsdom also has no `matchMedia`.
5. **`Transcript.browser.test.tsx` has 34 `mountTranscript` call sites.** The
   level default lives in the **fixture signature** (`level = MOST`), so those 34
   stay untouched while production ships position 1.

---

## 6. Where the work stands

| Step | State |
|---|---|
| Requirements captured, approved, frozen | ✅ |
| Design drafted | ✅ rev 4 |
| Design Review Gate (5 reviewers) | ✅ passed round 3 |
| Plan drafted | ✅ rev 4 |
| Plan Review Gate (3 adversarial reviewers) | ❌ **failed all 3 rounds** (20, 23, 18 findings) |
| Round-3 findings fixed | ✅ 15 Category A applied in rev 4 |
| Implementation | ⬜ **not started** |

### About the plan gate result — read this before judging the plan

The plan gate failed three times, and that is recorded honestly rather than
rounded off. What the three rounds actually showed:

- **The design was never the problem.** Every reviewer across all three rounds
  agreed the design and the plan's structure were sound.
- **Every finding was mechanical**: a file path that did not exist, a test placed
  in the vitest project that has no DOM, a test that could not fail, an arithmetic
  constant omitted, a consumer list under-counted.
- **The findings converged**: 20 → 23 → 18 across a plan that grew from 8 to 24
  files, i.e. a falling defect density.
- The gate's own proportionality rule says stop when a round produces only
  non-substantive fixes. The operator decided to apply round 3's findings and
  proceed without a fourth round.

**The two findings in round 3 that mattered most**, and that a reader should
confirm are actually fixed before trusting the plan:

1. **Done-when 11's browser suites ran at position 3** where nothing folds, so
   three rounds of coverage were guarding a configuration no user sees. Rev 4
   parameterises them over `[1, MOST]`.
2. **A remembered reading place was silently discarded** if its row folded away
   (`Transcript.tsx:330-338`), violating "keeps working exactly as it does today".
   Rev 4 re-anchors a dead place to the nearest surviving row in the same turn.

---

## 7. Next steps

1. **Re-read §4 and §5 above**, then the plan's ground-truth table. Do not start
   from the plan's prose alone.
2. **Ask the operator which execution approach they want** (orchestrated 4-phase
   per work unit / subagent-driven / parallel session). This choice was
   deliberately not auto-selected.
3. Execute WU1 → WU8 in order. The order is load-bearing: WU2 defines
   `FoldBundle` before WU4 uses it; **WU4 precedes WU6** because WU6 asserts
   `dayChange`; WU4 owns both dispatch branches and two test literals so it can
   pass `make check` alone.
4. Per the repo's own rules: TDD (failing test first), never weaken or skip a
   test, never `--no-verify`, never force-push, `make check` green at every unit.
5. Before the PR is marked ready, a **human must have run it** at all three
   positions — "the tests pass" does not satisfy that, per `AGENTS.md`.

### Verification commands

```bash
make check                      # build + test + lint + frontend unit tests
npm run test:browser            # chromium + webkit (NOT part of make check)
npm run test:visual             # screenshot check
npm run visual:approve          # after reviewing the diff
make serve                      # then open a session at each position
```

`frontend/node_modules` is absent in a fresh clone; `make frontend-install` (or
`make check`) creates it.

---

## 8. Known open items, deliberately not fixed here

Each is recorded so it is not rediscovered as a surprise:

1. **Live reasoning text is not shown while a turn runs.** The gateway collects
   thinking chunks and delivers them only with the finished entry, so there is
   nothing on the wire. Needs a gateway change. Out of scope (requirements).
2. **Position 3 opening a shortened tool result issues a fetch per mounting row.**
   Same fetch a click makes today; the *volume* is new. A `IntersectionObserver`
   deferral was designed, then **cut as scope creep** during plan review. Filed as
   a follow-up, not fixed.
3. **Folded content is invisible to browser find-in-page**, because `Disclosure`
   unmounts closed children. Pre-existing; mitigated at position 1 by keeping each
   turn's final reply in full.
4. **The `callLabel` `HIDDEN` guard was cut as creep** — it hardens code this
   feature cannot reach. Worth its own PR.
5. **A remembered position per session** was considered and declined (decision 1).

## 9. Things a future agent should not redo

- **Do not re-open the frozen requirements.** A finding that contradicts them is a
  constraint correction; one that would change user-facing behaviour is a new
  requirement needing human sign-off.
- **Do not re-run the design gate.** It passed. Its 3 rounds are recorded in the
  design's §0.
- **Do not re-litigate the three items held with a written rebuttal** in the plan's
  §0 (the `app.css` rule, the per-session memo, `useImperativeHandle` unless
  execution shows it is actually wrong).
- **Do not "fix" a failing browser test by loosening its tolerance.** The
  content-height test in particular was written with a specific arithmetic
  (`Σ heights + GAP × (rows − 1) + stand-ins`); if it fails, the heights cache is
  wrong, not the tolerance.

## 10. Commit trail on this branch

| Commit | What |
|---|---|
| `70f480d` | requirements, frozen |
| `562d6b6` | design rev 2 |
| `830bb85` | design rev 3 |
| `2016084` | design rev 4 (gate-approved) |
| `fd03640` | plan rev 2 |
| `79be4a7` | plan rev 3 |
| *(this commit)* | plan rev 4 + this handoff |
