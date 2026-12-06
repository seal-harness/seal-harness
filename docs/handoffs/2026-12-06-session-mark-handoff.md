# Handoff: Session status (mark) — ready to implement, Orchestrated Execution

**Date**: 2026-12-06
**Branch to cut**: `feat/session-mark-408` off `main`
**Issue**: [#408](https://github.com/seal-harness/seal-harness/issues/408)
**Requirements (frozen)**: `docs/superpowers/requirements/2026-12-06-session-status-requirements.md`
**Design (gate-approved)**: `docs/superpowers/specs/2026-12-06-session-mark-design.md` (Rev 7)
**Plan (gate-approved)**: `docs/superpowers/plans/2026-12-06-session-mark-plan.md`

## 0. TL;DR

**Nothing is implemented yet.** This session produced the requirements, the design
and the plan, all approved by their gates, and created the issue. Your job is the
nine work units in the plan, using **Orchestrated Execution** (the 4-phase loop:
IMPLEMENT -> VALIDATE -> ADVERSARIAL REVIEW -> COMMIT per unit).

| Fact | State |
|---|---|
| Code changed | **none** — only three docs |
| Design Review Gate | **APPROVED** (PM, Architect, Designer, Security, CTO) |
| Plan Review Gate | **APPROVED** (Feasibility, Completeness, Scope & Alignment) |
| Requirements | **FROZEN** — reopening any of it needs operator sign-off |
| Operator execution choice | **Orchestrated Execution** |

**Read in this order**: the requirements (2 min), then plan §"Units" (the work),
then design §1a, §4.2, §5.1, §6.1 (the four parts that were hardest to get right).
Do not re-derive the design; it survived three rounds of adversarial review and
every correction is recorded in its revision log.

## 1. What the feature is

A per-session **mark** with three new values, chosen from a small chevron control
immediately left of the age on each **Active tabs** row in the session rail:

| Mark | Means | Row lives in |
|---|---|---|
| `active` (default) | in play | Active tabs |
| `on_hold` | parked deliberately | a new **On hold** section |
| `done` | finished | **Recent** |
| `abandoned` | given up on | **Recent** |

Choosing any of the three **closes the session's tab** and removes the row from
Active tabs immediately — including a working, needs-you or failed session. There
is **no Resume control**: sending a message (web app **or** chat channel) sets the
mark back to `active`, opens the tab, and returns the row to Active tabs before the
turn runs.

Words the operator fixed, do not change: **Done** (not "Completed"), **Abandoned**
(not "Canceled"), **On hold**, tab closed on every change, no Resume.

## 2. The four decisions that took the most work — do not undo them

This is the expensive part of the context. Each was reached after a reviewer proved
the obvious alternative wrong.

### 2.1 The mark is a marker file, NOT a `session.json` field (design §1a)

`<sessionDir>/mark`, holding `on_hold` / `done` / `abandoned`; **`active` means the
file is absent**. Modelled on `archived` (`Config/Paths.hs:271`,
`Session/Store.hs:160-198`, `updateSessionArchived` :240).

Why not `session.json`: it has **twelve whole-record writers**
(`grep -n 'saveSessionMeta paths' src/`). Any of them can revert a field with a
stale snapshot, which forced a `MarkLock`, a mark-preserving save variant, a
create-or-repair change to the turn engine's pre-turn save, and a twelve-site
rewrite — a large fix to a **pre-existing** race that also affects `smDescription`
and `smAgent`. A file only the mark's own writer touches cannot have that race.
Adopting the marker file **deleted four work units**.

If you find yourself adding a field to `SessionMeta`, or a lock, stop: you have
reverted this decision. Design §9.2 has a test that fails if you do.

### 2.2 The control is immediately left of the **age**, in the age's own line (design §6.1)

Not "left of the end column". `srow-end` is a right-aligned **flex column** whose
width is `max(age, marks)`, so a sibling *before* it sits one badge-width from the
age on any row that has a reply count or a tab badge. The column's **first row**
becomes a nested flex row (`srow-end-top`) holding control-then-age, sharing a
baseline.

The test must be able to fail: `age.left - control.right <= 8px` **and** the
control's vertical centre inside the age's line box, asserted on a row carrying
**both** a reply count and a tab badge. A test of the form "control is left of the
age" passes for the *wrong* layout too and gates nothing.

### 2.3 The mark outranks the harness (design §4.2)

The placement table says Done/Abandoned -> Recent with **no harness carve-out**, and
constraint 1 says a session appears in exactly one section. So `harnessSessionIds`'
set is filtered by the mark. A marked session under a harness shows in On
hold/Recent; the harness row stays in Harnesses, unchanged.

Accepted consequence: the two views disagree ("Working" in Harnesses, "Done" in
Recent) because the mark and the harness are genuinely different facts. The operator
was offered a pill on harness rows to bridge that and **declined it** — see §2.4.

### 2.4 Things the operator explicitly rejected — do not re-add them

| Rejected | Why |
|---|---|
| A mark pill on **harness rows** | No requirement behind it; operator chose to stay exactly with the frozen baseline. `HarnessGroup.tsx` **must not change**. |
| A **"Try again"** retry button in the failure notice | Constraint 2 asks that the person be told what went wrong, nothing more. The notice is **text only**. Retrying = choosing the mark again. |
| A **success** notice ("Moved to Recent") | Same class; the row moving *is* the feedback, plus focus follows the row. |
| A **flag** glyph | The requirements say "a small chevron control". `ChevronDown` stays; it is distinguished from group-heading chevrons by being in a bordered pill. |

## 3. The nine units (from the plan — that file is authoritative)

| # | Unit | Gate |
|---|---|---|
| U1 | `Seal.Session.Mark` (vocabulary + marker file) + `sessionMarkPath` + cabal wiring | `test/Seal/Session/MarkSpec.hs` |
| U2 | `updateSessionMark`, `reactivateForMessage` (`Store.hs`) | `StoreSpec` |
| U3 | `ensureTabUnlessArchived` -> `ensureTabUnlessClosed` + 4 call sites | `TabsSpec` |
| U4 | `PUT /api/sessions/:id/mark` + `"mark"` on `sessionInfoJson` | `ApiSpec` + `MachineDisplaySpec` |
| U5 | Reactivation at the **three** message ingress points (`Send.hs`) | `SendSpec` (4 legs + 2 negatives) |
| U6 | FE wire + `setMark` + `mark.ts` + **all nine** `SessionInfo` fixtures | `wire/session.test.ts`, `api/sessions.test.ts`, `mark.test.ts` |
| U7 | `groupSessions` placement + `navigation.ts` order | `list.test.ts`, `navigation.test.ts` |
| U8 | Control, row split, On hold section, `seal.css`, notice | `SessionMarkMenu.test.tsx`, `SessionRail.test.tsx`, `SessionRail.browser.test.tsx` |
| U9 | e2e: reload **and** restart **and** second client | `frontend/e2e/29-session-mark.spec.ts` |

The plan's per-unit RED lists are the acceptance criteria — follow them literally;
they encode round-3 review findings that are easy to lose.

## 4. Traps that will bite you (all found by review, all cheap to honour)

1. **Three ingress points for reactivation, not one.** Plain message
   (`Send.hs:805`/`:813`), the send-endpoint answer branch (`:828`), and **the web
   app's answer buttons** (`handleAnswerDelivery`/`handleAnswerTextDelivery`,
   `Send.hs:1367`/`:1384`). Missing the third breaks the requirement's "from the web
   app". Hook goes **inside each `Right (Plain t)` arm, never before `route`** — a
   slash command must not reactivate.
2. **`wakeIdleSession` must NOT reactivate.** It calls `runSessionTurn` directly and
   bypasses ingress; a sub-agent completion must not resurrect a closed session.
   There is a negative test for this.
3. **The row split loses `color`/`text-decoration`** unless the anchors re-declare
   `color:inherit; text-decoration:none` — `.seal a` (`seal.css:37`) would otherwise
   underline and accent-colour every rail title. Asserted via computed style.
4. **Three existing assertions break** (`SessionRail.test.tsx:66,80,129`): `row()`
   resolves to `srow-main`, but the reply count and tab badge are in the sibling
   `srow-end`. Re-scope them to `[data-session-id]`. The wrapper needs
   `data-session-id` — **nothing in `frontend/src` has it today**.
5. **`e2e/sameFacts.ts`'s group walk breaks**: after the split the anchor is the
   wrapper's *first child*, so `previousElementSibling` is `null`. Query
   `div.srow[data-session-id]`, read `href` from `a.srow-main`, walk from the
   wrapper. Nine assertions depend on it.
6. **All nine `SessionInfo` fixture builders must gain `mark: 'active'`** or `tsc`
   fails — the plan names them, including `list.test.ts`/`navigation.test.ts`, which
   live in U7's area but are U6's edit.
7. **`.srow` is shared.** `RowFieldsChooser.tsx:61` and the `Archived (n)` button
   (`SessionRail.tsx:226`) are `<button class="srow">` relying on the very
   padding/gap you move. Scope the change to `div.srow[data-session-id]` and
   `a.srow-main`; measure both buttons in a browser test.
8. **Menu clipping**: opening downward in a scrolled rail needs flip-up, and a clamp
   when *neither* side fits. Test the first **and** last row.
9. **Touch**: `pointerenter` fires before `click`, so hover state must be gated on
   `e.pointerType === 'mouse'` and a tap must be click-only. A click never closes an
   already-open panel.
10. **Focus**: the control unmounts with the row on the optimistic move, so
    `RailList` owns the pending-focus intent, applied in a layout effect; every group
    heading needs `tabIndex={-1}` or the fallback drops focus to `document.body`.
11. **`applyMarks` must run before `groupSessions`** *and* before the lists handed to
    `useSessionKeys`, or the rail and Alt+↓ disagree mid-flight.
12. **U2's concurrency test** must pin both racers to non-active words — racing
    `removeFile` against a temp-write-and-rename is flaky by nature.

## 5. Gates you must clear

- `make check` green at **every** commit (build, test, lint, frontend unit + lint).
- `make coverage` — frontend core is **gated** at 90/76/86/86 and all new frontend
  logic lands in `src/core`.
- `make e2e` green, including the nine group-walk assertions that only pass if trap
  5 is fixed.
- **Every unit's RED test run against the pre-unit tree, failure recorded in the
  commit message** (Done-when 9). A RED that passes untouched is not a test.
- **A human must run the feature before the PR is marked ready.** Not read it — run
  it. The manual checklist is design §10 (eleven steps; note the ones that matter:
  restart, not just reload; the **web answer button**; marking the open session;
  marking an archived session; `session.json` + transcript byte-identical).

## 6. Process notes for the next session

- **Do not open a PR** unless the operator asks. This session's instruction was
  explicitly "commit and push to a new branch, do NOT open a PR".
- Branch: `feat/session-mark-408` off `main`, per the repo rule (new feature ⇒ new
  branch).
- Claim the issue: `gh issue edit 408 --add-assignee @me`.
- `git`/`gh` must go through `BIN_EXEC`, not `SHELL_EXEC`, or credential injection
  is skipped and auth fails opaquely.
- **The requirements are frozen.** If a reviewer finding would change user-facing
  behaviour, it is a NEW REQUIREMENT needing the operator, not a fix. Three items are
  already in that bucket and answered (§2.4).
- Related pre-existing finding filed separately: **#407** (unbounded request body on
  JSON routes). Do not fold it in.

## 7. Open questions the next session may need to ask

None are blocking; all have defaults recorded in the design.

1. Should `/tab resume` on a marked session also clear the mark? Design says no
   (`/tab` owns its own lifecycle; the mark is cleared by a message).
2. Should the CLI/TUI reactivate on a message typed *there*? Design says out of scope
   (no `SendDeps`, requirements scope the web rail) — a follow-up, not this change.
3. Worth a follow-up outcome metric ("does Active tabs stop growing?")? Declined for
   this change, reasonable for after ship.
