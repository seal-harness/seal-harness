# Session mark — Implementation Plan

**Design**: `docs/superpowers/specs/2026-12-06-session-mark-design.md` (Rev 7)
**Requirements**: `docs/superpowers/requirements/2026-12-06-session-status-requirements.md` (frozen)
**Issue**: #408
**Date**: 2026-12-06
**Plan Review Gate**: **APPROVED** — Feasibility, Completeness and Scope &
Alignment all PASS, after rounds 1-3 found concrete defects (all fixed; see below)

Method: strict TDD per unit. Each unit's RED test is written and **run against the
pre-unit tree, and the failure recorded in the commit message**, before its
implementation. Units are ordered so the build is green at every commit.

## What changed after Plan Review Gate rounds 1 and 2

**Round 2** found two places where the design had drifted from the frozen
requirements, and both are corrected by returning to the baseline (no sign-off
needed):

1. **The chevron is back** (`ChevronDown`, in a bordered pill). Rev 4 had
   substituted a flag glyph; the requirements say "a small chevron control", and
   changing that is a scope change, not a design fix. The pill treatment, not a
   different glyph, keeps it distinct from the group headings' chevrons.
2. **The control is immediately left of the age**, as the requirement says. Rev 4
   placed it left of the whole end column; the plan now has `srow-end`'s first cell
   be the age, with the control a flex item before it, and asserts the x-order.
3. **The mark outranks the harness.** The placement table puts Done/Abandoned in
   Recent with no harness carve-out; Rev 4 let the harness win. `harnessSessionIds`
   is now filtered by the mark (design §4.2).
4. **The success notice is gone**; messaging is failure-only, as the baseline says.
5. **The menu closing on choose is asserted** (Done-when 1).
6. **All nine `SessionInfo` fixtures belong to U6** (six was wrong): the two in
   `list.test.ts`/`navigation.test.ts` would otherwise break `tsc` at U6's commit,
   making its DoD unreachable.
7. **`.srow`'s padding/gap change must not touch `button.srow`** — `RowFieldsChooser`
   and the `Archived (n)` button rely on it.
8. **Constraint 3 gets a test** (nothing destructive); §10a adds rollback.

**Round 1** findings, also resolved:

1. **Storage is a marker file, not a `session.json` field** (Scope reviewer). The
   reviewer's case was decisive: `session.json` has twelve whole-record writers, so
   putting the mark there forced a `MarkLock`, a mark-preserving save, a create-or-repair
   change to the turn engine, and a twelve-site rewrite — to fix a *pre-existing* race.
   A marker file, the mechanism `archived` already uses, cannot have that race. **This
   deleted four units**, the 28-module `SessionMeta` literal churn, and the
   `saveSessionMeta` un-exporting that the feasibility reviewer found would break 19
   importers. Design §1a.
2. **`seal.css` added to the file map** (Feasibility). The base `.srow` rules
   (`seal.css:199` padding/gap, `:204` min-height) are not in `app.css`; the row
   restructure and its browser test were unreachable without them.
3. **The On hold section contract, the six `tsc`-breaking fixtures, and the two missing
   edge cases are now named** (Completeness + Scope). See U8, U6 and U4.

## File-scope discipline

Each unit declares the files it may touch. Anything outside is a scope violation.
Merge hotspots (`seal-harness.cabal`, `test/Main.hs`) are edited **only** in U1 and U4,
one or two lines each, and rebased before the PR.

## Units

### U1 — `Seal.Session.Mark` (the closed vocabulary and the marker file)

**Files**: `src/Seal/Session/Mark.hs` (new), `src/Seal/Config/Paths.hs`,
`test/Seal/Session/MarkSpec.hs` (new), `seal-harness.cabal` (`exposed-modules`,
`other-modules`), `test/Main.hs`

**RED**: `MarkSpec`
- `markWire` renders `active`/`on_hold`/`done`/`abandoned`; `parseMark` accepts exactly
  those and rejects `"resume"`, `""`, `"Done"`, `"active "`, `"done\t"`, `"on hold"`.
- QuickCheck (bounded to the four values): `parseMark (markWire m) === Right m`.
- `markAllowsTab` is `True` only for `MarkActive`.
- `readSessionMark`: absent file ⇒ `MarkActive`; each of the three reads back;
  `"nonsense"`, an empty file and `"Done"` all ⇒ `MarkActive`.
- `writeSessionMark`: creates the file for a non-active mark; **`MarkActive` removes
  it**; writing over a mark replaces it; file mode 0600, dir 0700; **no temp file left
  behind**.

**GREEN**: the module (pure vocabulary + the two file functions), and
`sessionMarkPath paths sid = sessionDir paths sid </> "mark"` beside
`sessionArchivedMarkerPath`. The write is temp-file + `rename` in the session dir, the
same atomic discipline as `writeMetaFileAtomic` (`Store.hs:147`).

**DoD**: `make check` green; `MarkSpec` fails on the pre-change tree (module absent).

---

### U2 — the store API

**Files**: `src/Seal/Session/Store.hs`, `test/Seal/Session/StoreSpec.hs`

**RED** (`StoreSpec`)
- `updateSessionMark` writes and reads back each value; `MarkActive` removes the file;
  `False` for a session with no `session.json`; **`True`** for a session whose
  `session.json` exists but is corrupt (the mark does not depend on the meta).
- `reactivateForMessage` is `False` and writes nothing (assert `doesFileExist`) when
  already active; `True` (file gone) when it was `done`/`on_hold`/`abandoned`.
- **The storage invariant**: with the file marked `done`, `saveSessionMeta` with any
  `SessionMeta` leaves it `done`. This is the test that catches a future change putting
  the mark back into the meta.
- Two concurrent `updateSessionMark`s **of two non-active words** leave exactly one
  decodable word, no temp file, no truncated word. Both racers are pinned to
  non-active values on purpose: `MarkActive`'s `removeFile` racing a
  temp-write-and-rename leaves the file present *or* absent, so the assertion would
  be flaky and would test the filesystem rather than the mark.
- **Nothing is destructive (constraint 3)**: mark a session, then assert `session.json`
  is byte-identical and the transcript files are unchanged — the mark adds or removes
  exactly one file and nothing else.

**GREEN**: `updateSessionMark`, `reactivateForMessage` — thin wrappers over U1's
read/write, plus the `session.json` existence check for the route's 404.

**DoD**: `make check` green; no change to any existing `saveSessionMeta` caller.

---

### U3 — `ensureTabUnlessClosed`

**Files**: `src/Seal/Tabs.hs`, `src/Seal/Core/TurnEngine.hs` (call site :766),
`src/Seal/Gateway/Send.hs` (3 call sites :853, :862, :916),
`test/Seal/TabsSpec.hs`

**RED**: inserts for `MarkActive` and for an **absent** mark file; does **not** insert
for `MarkOnHold`, `MarkDone`, `MarkAbandoned`, or an archived session.

**GREEN**: rename `ensureTabUnlessArchived` → `ensureTabUnlessClosed`, add the mark probe
beside the archive probe, update all four call sites.

**Why this unit exists**: not placement (U7's routing already lands a marked
session in On hold/Recent even if a tab were re-granted), but the requirement's
"the tab slot is freed": without it, a background turn ending would re-open a tab
the mark just closed.

**DoD**: `make check` green; no reference to the old name remains; `TurnEngine`'s
pre-turn save is **untouched**.

---

### U4 — the route and the wire field

**Files**: `src/Seal/Gateway/API.hs`, `src/Seal/Gateway/SessionJson.hs`,
`test/Seal/Gateway/ApiSpec.hs`, `test/Seal/Gateway/MachineDisplaySpec.hs`,
`test/Seal/TestHelpers/ApiTestHarness.hs`

**RED** (`ApiSpec`)
- 200 `{ok:true}`; `GET /api/sessions` then reports the mark.
- Each non-active mark closes that session's own tab (template: `ApiSpec.hs:2722`).
- `mark:"active"` is accepted, removes the file, and creates no tab. **Deliberate
  API totality, with no requirement and no caller** — named so it is not mistaken
  for symmetry with `/archived`.
- 404 for an unknown session; 400 for a missing field, a non-string, a word outside the
  closed set, and a malformed id — and the 400 body does **not** contain the id.
- A **corrupt `session.json`** is not a 404: the mark change succeeds; `GET /api/sessions`
  still skips that session, as today.
- Marking an **already-archived** session succeeds and leaves it in
  `/api/sessions/archived`.
- The `lists` broadcast fires.

`MachineDisplaySpec`: `sessionInfoJson` carries `"mark"` — four cases (one per value) plus
`MarkActive`, passing the mark as the new parameter (§4.1).

**GREEN**: `parseMarkField`, `handleSessionMark` (persist → close tab + notify →
broadcast), the route arm beside `archived`; `sessionInfoJsonWithSnippet` reads the
marker once and `sessionInfoJson` takes it as a parameter; `ApiTestHarness` gains a
`lists`-frame recording helper (the existing `withChangeCapture`, `ApiSpec.hs:672`,
captures `ChangedArea`, not `lists` frames).

**DoD**: `make check` green; `ApiRouteSpec`/`OpenApiSpec` unchanged and still green (raw
WAI arm, not a `SealRoute`).

---

### U5 — reactivation at the three message ingress points

**Files**: `src/Seal/Gateway/Send.hs`, `test/Seal/Gateway/SendSpec.hs`

**RED** (`SendSpec`)
- **A** plain message to a Done session: file gone, tab opened, broadcast fired.
- **A2** a message arriving from a **chat channel** for a Done session: reactivated.
  Channels post to `/api/sessions/:id/send` (the same ingress as A), so this proves
  the requirement's "and from a chat channel" rather than assuming it from the
  shared code path.
- **A'** the same with an attachment.
- **B** send-endpoint text answering a pending question for a Done session.
- **C** `POST …/questions/:qid/answer` on a Done session — and **not** when the answer is
  not accepted.
- `wakeIdleSession` on a Done session: unchanged.
- a slash command to a Done session: unchanged.

**GREEN**: `noteInboundMessage` (returns `()`), hooked inside each `Right (Plain t)` arm
in `handleSendTurnWithAttachments` (never before `route`), and in both answer handlers
after `accepted`.

**DoD**: `make check` green; leg **C** fails before the change.

---

### U6 — frontend wire, `setMark`, `mark.ts`, and the fixtures

**Files**: `frontend/src/core/wire/session.ts`, `frontend/src/core/api/sessions.ts`,
`frontend/src/core/sessions/mark.ts` (new), `frontend/src/core/sessions/mark.test.ts`
(new — the unit's primary RED file), `frontend/src/core/api/sessions.test.ts` (new),
`frontend/src/core/wire/session.test.ts`, **and all nine `SessionInfo` fixture builders that break
`tsc`**: `core/sessions/rowFields.test.ts`, `core/sessions/unread.test.ts`,
`core/sessions/agentName.test.ts`, `core/harness/tabs.test.ts`,
`ui/harness/HarnessPage.test.tsx`, `ui/shell/SessionRail.test.tsx`,
`ui/shell/SessionRail.browser.test.tsx`, **`core/sessions/list.test.ts`**,
**`core/sessions/navigation.test.ts`**

The last two are the round-2 correction: they live in U7's area but build full
`SessionInfo` literals, so they must gain `mark: 'active'` here or U6's `tsc` gate
cannot pass. U7 then changes behaviour in those files, not their fixtures.

**RED**
- `wire/session.test.ts`: the four words decode; absent and unknown ⇒ `active`.
- `api/sessions.test.ts`: `setMark` issues one `PUT` to
  `/api/sessions/<encoded id>/mark` with `{"mark": …}`.
- `mark.test.ts`: `shown` returns `to` at **`pending`** (the assertion that distinguishes
  it from `createArchive`) and at `done`; `listed` clears it; `refused`/`failed`/`unknown`
  revert to the listed value; a second `set` while pending issues **one** request;
  `applyMarks` is identity when all idle and replaces only the affected ids; the registry
  creates on first `set` and **prunes on `idle`**; and **`MARK_LABELS` gives Done and
  Abandoned different words** (decision 6: the label is the whole difference).

**GREEN**: `SessionMark`, the tolerant decoder, `setMark`, and `mark.ts` holding
`createMark`, `applyMarks`, `MARK_LABELS` and the registry (logic in `core`, so the prune
branch is inside the gated coverage). Each fixture literal gains `mark: 'active'`.

**DoD**: `make check` green (`tsc` passes); `npm run coverage` keeps `frontend-core` at
or above 90/76/86/86.

---

### U7 — placement and keyboard order

**Files**: `frontend/src/core/sessions/list.ts`,
`frontend/src/core/sessions/navigation.ts`, their test files

**RED** (`list.test.ts`)
- Each of `on_hold`/`done`/`abandoned` leaves Active tabs for `onHold`/Recent
  **including** when the session has a tab, is working, needs you, or failed (four
  cases each).
- `needsYou` excludes marked sessions.
- Archived still wins over a mark.
- A harness-run **marked** session leaves the harness and appears in On hold /
  Recent, because the requirements' placement table has no harness carve-out
  (round 2). A harness-run **active** session still stays under its harness, as
  today. **Reachability**: a harness-run session has no Active-tabs row, so the
  only ways into this state are a raw `PUT …/mark` or a harness adopting an
  already-marked session. The rule is defensive correctness (constraint 1), not a
  flow a person drives from the rail — the test says so.
- `listOrder` is active → onHold → recent.

**GREEN**: the `onHold` group, the routing rule applied before every existing rule
(including **the mark outranking the harness**: `harnessSessionIds` is filtered by
the mark), the `needsYou` exclusion, `navigation.ts` order + doc comment.

The fixture literals in `list.test.ts`/`navigation.test.ts` already gained
`mark: 'active'` in U6; this unit changes their *expectations* only.

**DoD**: `make check` green; existing `list.test.ts` cases still pass untouched.

---

### U8 — the control, the row, the sections, `seal.css`

**Files**: `frontend/src/ui/shell/SessionMarkMenu.tsx` (new),
`frontend/src/ui/shell/SessionRail.tsx`, `frontend/src/ui/harness/HarnessGroup.tsx` (**must not change**),
**`frontend/src/styles/seal.css`** (`.srow` `:199`, `min-height` `:204`),
`frontend/src/styles/app.css`, `SessionMarkMenu.test.tsx` (new),
`SessionRail.test.tsx`, `SessionRail.browser.test.tsx`

**RED**
- `SessionMarkMenu.test.tsx`: mouse pointer-enter on the control opens (3 items);
  pointer-leave closes; **moving the pointer from the control into the panel keeps it
  open**; a **touch** pointer-enter does not open and a tap does; a click never closes an
  open panel; focus opens and Tab walks the items; Escape closes and restores focus; an
  outside `pointerdown` closes; **choosing closes the menu** and calls `onChoose` with
  the right word (Done-when 1); the glyph is a **chevron**; while pending the button is
  `aria-disabled` (not `disabled`) and labelled "Moving to Done…"; opens upward at the
  bottom row and clamps when neither side fits.
- `SessionRail.test.tsx`: headings `Active tabs`, `On hold`, `Harnesses`, `Recent` in
  order; the control only on Active tabs rows; **three existing assertions re-scope from
  `within(row(id))` to `[data-session-id]`** (`:66` `getByLabelText('3 new replies')`,
  `:80` `getByRole('img', {name:'Tab a'})`, `:129` `getByRole('img', {name:'Tab 0'})`) —
  after the split `row()` is `srow-main` and those live in the sibling `srow-end`;
  **focus follows the moved row** (`srow-main` focused in its new section; the On hold
  heading when the section is collapsed) — the only success feedback, since §6.5 removed
  the success notice; **the keyboard order uses the marked lists** (step Alt+↓ while a mark
  is pending and the rail and order agree); choosing Done calls the route once and the
  row is in Recent **before any answer**; a refused change returns the row **and shows the
  reason when neither On hold nor Recent has another row** (text only, no retry
  button) — and there is
  **no notice on success** (round 2); **the On hold section shows its count, starts
  expanded, collapses and re-opens on the heading (`aria-expanded` follows), and keeps its
  rows**; an On-hold-only rail is not "No sessions yet"; the genuinely empty rail still
  is; one link per title; the href/click assertions re-pointed to `srow-main`;
  **Ctrl/Cmd-click and the middle button open the session in a new tab on BOTH ends**
  (`srow-main` and `srow-end`) — Done-when 8 spells this out and only the
  "does not navigate" half was asserted; **marking the session whose page is open
  navigates nowhere**; the mark is in the accessible name
  in Recent; **harness rows carry no pill** (asserted by absence — the operator
  dropped the mark I had proposed for them); `SessionRail.test.tsx:122`'s heading list updated for
  `Recent`.
- `SessionRail.browser.test.tsx`: rows ≤48 px and all equal with the control present;
  edge hit-test (top/bottom/left of the row hit an anchor); on a row carrying **both** a
  reply count and a tab badge, **`age.left - control.right <= 8px` and the control is
  vertically within the age's line box** — the real adjacency bound, which the
  "before the whole column" layout fails; the age / count / badge keep their positions
  relative to the row's right edge; **the title's computed `color` and
  `text-decoration-line` are unchanged** from today's row (`.seal a` would otherwise
  underline and accent-colour it); **`RowFieldsChooser`'s `button.srow` and the `Archived (n)` button keep
  their `padding` and `gap`** after the row rules move to `a.srow-main`; the menu is
  inside the scroller at the **first and last** row; `:117`'s `/Idle/` match updated
  to `Recent`.

**GREEN**: `SessionMarkMenu` (§6.2) with the **chevron** glyph in a bordered pill, the
two-anchor row (§6.1) with the wrapper's padding/gap moved to the anchors **in
`seal.css` scoped to `div.srow[data-session-id]` and `a.srow-main` so `button.srow` is
untouched**, **the wrapper gains `data-session-id`** (nothing in `frontend/src` has it
today; U9's group walk and U8's own re-scoped assertions both depend on it),
`position: relative` on the wrapper,
the On hold group with a button heading, `none` including `onHold`, the rail notice
outside `.rail-scroll` (§6.5), the pill in Recent rows (**not** in
`HarnessGroup` — the operator dropped it), focus
placement owned by `RailList` (pending-focus intent + `tabIndex={-1}` on every group
heading), and the "Idle" → "Recent" rename **in the rail only**.

**DoD**: `make check` green; `App.test.tsx` untouched (old app, out of scope);
`.srow-end`'s column rule scoped to `a.srow-end` so harness rows are unchanged.

---

### U9 — e2e

**Files**: `frontend/e2e/sameFacts.ts`, `frontend/e2e/03-new-app.spec.ts`,
`frontend/e2e/29-session-mark.spec.ts` (new)

**RED**: the new spec fails — mark a session Done against a real gateway, see it in
Recent, and still see it there after **a reload**, after **a gateway restart**
(`gw.kill(); gw.start()`, as `22-composer-restart.spec.ts:51-52` does — this is what
proves the mark is on disk, which Done-when 4 names), and in a **second client**
(`sameFacts`'s second-tab plumbing), which Done-when 4 also names.

**GREEN**: `sameFacts.ts` — query `div.srow[data-session-id]`, read `href` from its
`a.srow-main`, and **walk the group from the wrapper** (the current
`previousElementSibling` walk starts at the anchor, which is the wrapper's first
child after the split, so it would return null); `03-new-app.spec.ts:429`'s
`rail.locator('a.srow')` becomes `a.srow-main`; add the spec.

**DoD**: `make e2e` green. `22-composer-restart` and `28-shell` are unchanged;
**`10-same-facts.spec.ts` and `09-lifecycle.spec.ts` go green again only because the
group walk is fixed** — they were *not* unaffected (round 3 corrected an earlier,
wrong claim), and their nine group assertions are the real gate on this unit.

## Coverage gate

`make coverage` before the PR. New frontend logic is all in `src/core` (gated); every
branch named in U6's RED list has a test, including the `identity` fast path and the
prune.

## Verification before the PR is ready

Per design §10 and §10a: `make check`, `make coverage`, `make e2e`, and the manual run
— two browser windows, mark On hold / Done / Abandoned, **reload and restart** (Done-when
4 names both), message from the web app **and the web answer button**, mark a working
session, mark mid-turn, mark the session whose page is open, mark an archived session,
kill the gateway mid-request, and confirm `session.json` + transcript are byte-identical
afterwards. Design §10a states the rollback story.
