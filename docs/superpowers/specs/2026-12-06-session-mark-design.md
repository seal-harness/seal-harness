# Session mark (Active / On hold / Done / Abandoned) — Design

**Status**: Rev 7. Rev 4 was APPROVED by the Design Review Gate. The Plan Review
Gate has since PASSed **Scope & Alignment** (round 3) and found concrete defects in
feasibility and completeness that are now fixed: the storage became a marker file
(§1a), the control is genuinely adjacent to the age (§6.1), the chevron is the
one the requirements name (§6.2), the mark outranks the harness (§4.2), and the
test plan covers what it claimed to. See the revision log for every finding.

**Operator decision already taken**: the harness-row mark pill I had proposed is
**dropped** — the baseline puts a mark label only on Recent rows, and the operator
chose to stay exactly with it (§6.4).

**Amended by the operator (2026-12-17)**: **On hold rows carry the control too**,
with the same chevron and the same drop-down minus the **On hold** item (a row
already there offers Done and Abandoned). The requirements baseline was amended
in the same words. Everything else in this document stands.
**Date**: 2026-12-06
**Requirements baseline**: `docs/superpowers/requirements/2026-12-06-session-status-requirements.md`
(frozen 2026-12-06 — read it first; this document does not restate it)
**Branch**: `feat/session-mark-408`, cut from `main`.
**Issue**: #408

## Revision log

### Round 1 findings (PM, Designer, Security, CTO — Architect timed out; re-run in round 2)

All verified against the source before acceptance. Every finding below was
IN SCOPE; there were no PRE-EXISTING blockers and no accepted NEW REQUIREMENTS.

| # | Finding (consolidated) | From | Resolution |
|---|---|---|---|
| 1 | Reactivating at **turn start** misses the message paths that start no turn: answering a pending `ASK_HUMAN` (`Send.hs:816-833`) and the web answer routes deliver a message without `runSessionTurn`. A marked session answered from Telegram stays parked — requirement 5 / Done-when 5 fail. | PM, CTO, Sec | §5.1 — reactivate at **message ingress**, not turn start |
| 2 | The same hook fires on **synthetic turns** (`wakeIdleSession`, `Send.hs:565`), so a sub-agent completion resurrects a closed session with no message | PM, Sec | §5.1 — same fix; synthetic turns bypass ingress by construction |
| 3 | `reactivateIfMarked` in `Seal.Session.Store` taking a `StreamBroker` risks a **module cycle** (`Store → Broadcast → ListsSnapshot → Store`) | CTO | §5.1 — it returns `Maybe SessionMeta`; the gateway owns the tab and the broadcast. (Round 2 verified the cycle does not actually exist, but keeping `Store` a leaf is the better boundary — see §11.) |
| 4 | §5.1's `ensureTabForSession` **bypasses the archive guard** every other auto-tab site respects | Sec | §5.2 — one guarded helper, used everywhere |
| 5 | **Two unserialized** read-modify-write writers of `session.json` (turn thread + HTTP thread) | Sec | §3.1 — one `MVar` in the store, read inside it |
| 6 | The failed-mark explanation has **no place to render**: `Group` returns `null` when empty, and the row fell back to Active tabs | PM, Des | §6.5 — rail-level notice, independent of sections |
| 7 | Hover scoped to the **row wrapper**, so passing the pointer opens every row's menu; and touch fires `mouseenter` then `click` (open-then-close) | Des | §6.2 — `onPointerEnter/Leave` on the control, `pointerType === 'mouse'`; tap is click only |
| 8 | The row stops being one link **across its own area** (padding + gaps dead), and `.srow` has no `position:relative` so the menu would anchor to `.rail-scroll` | Des, PM | §6.1 — padding on the anchors, no dead zone, `position:relative` on the wrapper |
| 9 | `aria-hidden` on the end of the row **deletes the unread count and tab badge** from the accessibility tree and breaks two existing assertions | Des, CTO | §6.1 — the end is a real link, `tabIndex={-1}`, **not** hidden |
| 10 | The Recent mark pill is `aria-hidden`, so AT users hear "Idle" for a Done session — the confusion requirement 3 exists to prevent | Des, PM | §6.4 — the mark joins the row's accessible name |
| 11 | `none`'s empty-state guard omits `onHold`, so an On-hold-only rail says "No sessions yet" and the session is unreachable | Des | §6.3 |
| 12 | Choosing an item unmounts the focused item and the button goes `disabled` → focus falls to `document.body` | Des | §6.2 — `aria-disabled` + guarded click, focus moved explicitly |
| 13 | `role="menu"` with Tab-walking contradicts the ARIA menu pattern and the repo's own `RowFieldsChooser` precedent | Des | §6.2 — `role="group"` + plain buttons |
| 14 | A marked session a harness runs shows **no label anywhere**, contradicting §4.2's own claim | Des, CTO | §4.2 — the mark now outranks the harness (finding 77), so it appears in On hold/Recent with its label; the harness row needs no pill (finding 94) |
| 15 | `createMark` was said to "mirror `createArchive`", whose `shown` ignores `pending` — copied faithfully, the row would **not** leave Active tabs immediately | Des, CTO | §4.3 — `shown` is `pending \| done → to`, pinned by a test |
| 16 | The test plan named `App.test.tsx:175` (**the old app**, out of scope) and omitted the tests that will actually break: `SessionRail.browser.test.tsx:117`, `e2e/sameFacts.ts:82`, `e2e/03-new-app.spec.ts:429` | Des, CTO | §9.5, §9.6 |
| 17 | File map omitted `Gateway/Send.hs` (three rename sites + finding 1) and a home for the test fixture | CTO | §2 |
| 18 | §9.3 deferred the `SessionMeta`-literal strategy on a **false premise** (no per-field defaults; `-Wmissing-fields` under `-Werror` breaks all ~60 literals) | CTO | §9.3 — one fixture module, decided here, built first |
| 19 | "cabal + `test/Main.hs` land last" is **backwards** — nothing compiles between units | CTO | §2 — land *with* their first consumer |
| 20 | §9 promised per-unit RED tests and defined no units | CTO | §9.0 |
| 21 | A marked session left in `needsYouSessionIds` makes Alt+Shift+↓ jump to a session with no visible row | CTO | §4.2 |
| 22 | A corrupt `session.json` yields **404**, not "500-class" — archiving never decodes meta, so the analogy was wrong | CTO | §5.3 |
| 23 | On hold was called "collapsible" but no collapsible `Group` exists (only `HarnessGroup` is) | CTO | §6.3 |
| 24 | §10's "visual baseline may move" is a no-op (`e2e/visual/approved.json` is `{}`) | CTO | §10 |
| 25 | §8 claims `collectBody` bounds the body — it has **no cap**; and the `~/.seal` sentence is imprecise (`spState` **is** under `~/.seal`) | Sec | §8 — corrected; the body cap is PRE-EXISTING, filed separately |
| 26 | The 400 body echoes the caller-supplied id | Sec | §5.3 — fixed messages |
| 27 | §0 said "nothing user-facing says mark", but `aria-label="Mark this session"` does | PM | §0 — accessible name is **"Session status"** |
| 28 | `ChevronDown` already means "expand this group" two rows away in the same rail | Des | §6.2 — a flag glyph   **Superseded by Plan Gate round 2**: the chevron is required by the frozen doc, so it stays; the pill treatment distinguishes it instead. |
| 29 | Flip-up needs a **neither-side-fits** rule; only the bottom row was tested | Des | §6.2 — clamp with `max-height`, test first *and* last row |
| 30 | `.srow-end` is shared with `HarnessRow` — the new rules must not narrow its column layout | Des | §6.1 |
| 31 | The On hold pill is redundant (every row identical, heading says it); Recent is where it earns its place | Des | §6.4 |

### Round 2 findings (all five reviewers)

Round 2 was much narrower: the architecture, lock strategy, tab-helper
consolidation, row restructure and frontend store design were all verified sound.
Confirmed against source before acceptance.

| # | Finding (consolidated) | From | Resolution |
|---|---|---|---|
| 32 | **The web answer route is a separate path.** `POST /api/sessions/:id/questions/:qid/answer` (`API.hs:677`) calls `handleAnswerDelivery`/`handleAnswerTextDelivery` (`Send.hs:1367,1384`) straight into the AskReply store, never `handleSendTurnWithAttachments`. §5.1's "every message path is covered" was false for the web leg — requirement 5 / Done-when 5. | PM, Arch, Sec, CTO | §5.1 — reactivate in **both** answer handlers, gated on `accepted`; plus a RED test |
| 33 | **The attachments arm bypasses the hook** as pseudo-coded: `handleSendTurnWithAttachments` has two `Just meta` arms (`Send.hs:804`, `:815`) and the snippet hooked only the second | Arch | §5.1 — hoist above the attachment guard |
| 34 | **`MarkLock` protects mark↔mark only.** A whole-meta snapshot writer outside the lock reverts a mark: `saveSessionMeta paths meta` at `TurnEngine.hs:665` (stale by the time it runs) and the unlocked RMW in `updateSessionDescription`/`/model`/branch all rewrite `smMark` from a stale snapshot. Silent and permanent — worse than a refusal. | Arch, Sec | §3.1 — `saveSessionMetaKeepingMark` merges `smMark` from disk for every non-mark writer, and the turn's no-op save becomes create-or-repair. Each has a RED test (§9.2). Refined in round 3 (findings 53-55)  **Superseded by #67** (the mark is a marker file; this machinery no longer exists). |
| 35 | `MarkLock` **threading** is uncosted churn: ~40 `ApiDeps` + ~9 `SendDeps` literals break under `-Wmissing-fields`, with no unit owning it | Arch, CTO | §3.1 — a **process-global** `MarkLock` in `Seal.Session.Store`, following the `Seal.Logging.Global` precedent. No threading, no churn  **Superseded by #67** (the mark is a marker file; this machinery no longer exists). |
| 36 | §5.1's sketch called `noteInboundMessage` **before** `route rawText`, so a slash command would reactivate — the opposite of the stated decision | Sec, PM | §5.1 — inside the `Right (Plain t)` branch only |
| 37 | `reactivateForMessage` was shown with no notifier while the prose said it takes one | Arch | §5.1 — it returns `Maybe SessionMeta`; the **caller** owns tab + broadcast. No notifier parameter |
| 38 | §6.4 contradicted itself: "On hold rows carry no pill" vs "harness rows show the pill" for an on_hold session under a harness | Des | §6.4 — moot: harness rows carry no pill at all (finding 94); a marked session shows in On hold/Recent with its label |
| 39 | §6.5 stated the notice's location two ways, one of which scrolls out of view | Des, PM | §6.5 — one slot **outside** `.rail-scroll`, beside `.rail-asof` |
| 40 | The post-choice focus move is not implementable: the control unmounts with the row, and the "section heading" fallback has no tab stop for Recent (`.rail-group` is a plain div) | Des | §6.2 — `RailList` owns a pending-focus intent applied in a layout effect; every group heading gets `tabIndex={-1}` |
| 41 | §9.5 understated existing-test churn: `row()` becoming the wrapper **breaks the href/click assertions**, which are the only coverage of constraint 6 | Des | §9.5 — those assertions re-point to `srow-main`, explicitly |
| 42 | `U2` (~60 literals) is too large to review, and buries the semantic change under mechanical edits | Arch, CTO | §9.0 — split into **U2a** (fixture only, no-op commit, `cabal build all` clean) and **U2b**  **Superseded by #67** (the mark is a marker file; this machinery no longer exists). |
| 43 | `Cli.hs` had a §2 row and a U6 mention but **no named RED test**, and no `SendDeps` to reuse | CTO, PM | Dropped from this change and from §2 — see **Declined**. The requirements scope the web rail, and a CLI test needs a seam the CLI does not have |
| 44 | "A slash command is not a message" **narrows** constraint 5, so it is not a design decision | PM | Moved to Declined/NEW REQUIREMENT with the operator's default (decline = keep it narrow) |
| 45 | `setMark` (new function in a coverage-included dir) had no named test | CTO | §9.4 |
| 46 | §5.3 did not say `closeTabForSession` matches `BoundSession` only, so a harness tab is deliberately not closed | Des | §5.3 |
| 47 | U5's gate named `MachineDisplaySpec` in one place and "`MachineDisplaySpec`-adjacent" in another | CTO | §9.0/§9.2 aligned |
| 48 | The broadcast-recording fixture does not exist: `mkDepsFor` sets `adBroker = Nothing` | CTO | §9.2 — new helper named |
| 49 | §8's `~/.seal` wording should say *Seal home*, overridable by `SEAL_HOME` | Sec | §8 |
| 50 | The process-global lock is taken on **every** inbound message, and disk I/O happens under it | Sec | §3.1 — stated with the lock-order rule |
| 51 | §9.6 should record that `28-shell`/`10-same-facts`/`22-composer-restart` were checked and need no change | CTO | §9.6 |

**Declined (NEW REQUIREMENT — the default under the workflow):**
- Auto-opening the On hold section when a session arrives (beyond "expanded on
  first load"): would change user-facing behaviour; needs human sign-off.
- An outcome metric for "the list stops growing": useful, not this document.
- **"A slash command is not a message"** (round 2). Constraint 5 says "no status
  may keep a session out of Active tabs once a message has been sent to it"; a
  command is not a message, and `/tab` already owns the tab lifecycle (the
  `isTabCommand` guard at `Send.hs:847` exists for exactly this collision).
  Keeping it narrow is the **default**; sending a command to a parked session
  leaves it parked. Sign-off would be needed to change it.
- **Reactivation from the CLI/TUI** (round 2, finding 43). The requirements scope
  the web rail; `Seal.Channel.Cli` has no `SendDeps`, so covering it means a
  different seam and a test seam it does not have. A web app message already
  returns a CLI-created session to Active tabs (same session, same store), so the
  only gap is a message typed *in the CLI*. Follow-up, not this change.

**Decisions taken during revision (previously open questions):**

- **Answering a pending question counts as a message on every surface** — the
  send endpoint, and the web app's own answer buttons (round 2, finding 32). It
  is the person's reply, and §5.1 reacts at each ingress point.
- **The mark does not carry across a fork**: a fork is a new session, Active.
- **Marking the session currently open leaves the page open** — the route does
  not navigate and the page keeps loading it (it is still in Recent/On hold).
- **No agent path can reactivate a session**, verified in round 2 (§8): cron,
  handoff, delegation and every opcode are outside ingress.

### Plan Review Gate round 1 — the storage change (Rev 5)

All three plan reviewers returned FAIL. Two sets of findings; the second changed
the design.

| # | Finding | From | Resolution |
|---|---|---|---|
| 61 | **The base `.srow` rules are in `seal.css`, not `app.css`** — the file map sent the row restructure to the wrong file, so the no-dead-zone change and the row-height test were both unreachable | Feas | §2 + §11 now name `seal.css` (`:199`, `:204`); U8 owns it |
| 62 | U3's "unexport `saveSessionMeta`" breaks 19 importers, 11 of them test modules in no unit's scope, and contradicts U3's own TurnEngine call | Feas, CTO | **Moot**: the storage change deletes U3 entirely |
| 63 | `-Wmissing-fields` breaks three **production** `SessionMeta` sites (`Store.hs:103`, `Worker.hs:518`, `Worker.hs:658`) that U2a/U2b did not own | Feas, Compl | **Moot**: no `SessionMeta` change |
| 64 | Six frontend fixtures break `tsc` because `mark` is required | Compl | §9.4, U6 names all six |
| 65 | The On hold section's contract (count, collapsible, **expanded on first load**) had no RED test | Compl, CTO | §9.5 |
| 66 | No RED case for marking an already-archived session; none for the genuinely empty rail | Compl | §9.2, §9.5 |
| 67 | **U2a+U2b+U3 are disproportionate**: they fix a *pre-existing* whole-meta write race and a storage choice, at the cost of a 28-module no-op commit and a 12-site rewrite that changes turn-engine behaviour. A marker file — the mechanism `archived` already uses — satisfies constraints 2, 4 and 5 and deletes all of it. | Scope, CTO | **Adopted.** §1a: the mark is a marker file. This deletes `smMark`, U2a, U2b, `MarkLock`, `saveSessionMetaKeepingMark`, the 12-site rewrite and the TurnEngine change; six server units become three |
| 68 | U5 claimed no `lists`-recording fixture exists; `withChangeCapture` (`ApiSpec.hs:672`) exists but captures `ChangedArea` | Feas | §9.2 states the distinction and still schedules the helper |
| 69 | U10 said "two `a.srow[href]` selectors"; `03-new-app.spec.ts:429` is `locator('a.srow')` | Compl | §9.6 corrected |
| 70 | The hover control→panel pointer move had no test | Compl | §9.4 |
| 71 | No rollback/ordering statement | Compl | §4.1 (either side rolls first) and §1a (absent = `active`) are the story; recorded here |

### Plan Review Gate round 2 — back to the baseline (Rev 6)

All three reviewers FAILed again, on three issues: two were **drift from the frozen
requirements** that Rev 4/5 had introduced, and the rest were mechanical.

| # | Finding | From | Resolution |
|---|---|---|---|
| 72 | **The control's placement was wrong**: the requirements say "immediately to the left of the age", but §6.1 put it before the whole `srow-end` column, and nothing asserted it | Compl | §6.1 — the control is a flex item before `srow-end`, so it sits directly left of the age (which is `srow-end`'s top-left cell); §9.5 asserts the x-order and that the age/count/badge keep their places |
| 73 | **The `.srow` restyle silently degrades two other consumers**: `RowFieldsChooser.tsx:61` and the `Archived (n)` button (`SessionRail.tsx:226`) are `<button class="srow">` relying on the very padding/gap being moved | Feas | §6.1 — the rule change targets `div.srow[data-session-id]` and `a.srow-main`, leaving `button.srow` alone; §9.5 measures both buttons |
| 74 | **U6's DoD was unreachable**: `mark` is required, so `list.test.ts` and `navigation.test.ts` (owned by U7) break `tsc` at U6's commit | Feas, Compl | §9.0/§9.4 — an **all nine** fixtures belong to U6. Six was the wrong count |
| 75 | **Constraint 3 (nothing destructive) had no test** | Compl | §9.2 — mark a session, assert `session.json` byte-identical and the transcript unchanged |
| 76 | **The chevron was silently replaced by a flag**, a user-visible change to a frozen requirement, with no sign-off and no test | Scope | §6.2 — **the chevron is back**, as the requirements say. The `ChevronDown`-vs-group-heading confusion is handled by treatment, not by substituting the glyph. *(The pill added here was later dropped at the operator's request; the two are now told apart by position — see §6.2.)* |
| 77 | **Harness placement was invented against the frozen table**: Done/Abandoned "Where its row lives: Recent" has no harness carve-out, yet §4.2 let the harness win | Scope | §4.2 — **the mark now outranks the harness**; `harnessSessionIds` is filtered by the mark. The consequence ("Working / Done" on the harness row) is stated plainly. This also corrects the §6.4 pill's *reason*, which had claimed a marked session was only reachable under its harness |
| 78 | **Done-when 1's "the menu closes" had no test** — every close path tested used leave/Escape/outside, never choose | Scope | §6.2, §9.4 — choosing closes, asserted |
| 79 | The success notice ("Moved to Recent") is unrequested rail UI | Scope | §6.5 — removed; messaging is failure-only, as the baseline says. Focus following the row is how success is conveyed |
| 80 | `tabIndex={-1}` on every group heading is a rail-wide change with no baseline anchor | Scope | Kept, and named as the mechanism the failure-notice focus fallback needs (§6.2); it is the smallest change that gives a heading a focus target |
| 81 | No rollback/backward-compat section; Done-when 4's **restart** half was manual-only; marking the open session was untested | Compl | §10a added; §10 makes restart explicit; §9.5 covers marking the open session |
| 82 | Not every unit's RED was required to fail first | Compl | §9.0 — every unit's RED is run against the pre-unit tree and the failure recorded in the commit |

### Plan Review Gate round 3 — Scope PASS; three concrete defects (Rev 7)

Scope & Alignment **PASSed**. Feasibility and Completeness found real defects, all
fixed.

| # | Finding | From | Resolution |
|---|---|---|---|
| 83 | **"Left of the age" was not actually delivered.** A flex sibling *before* `srow-end` sits left of the whole right-aligned **column**, so with a reply count or a tab badge it is one badge-width from the age and varies per row — exactly the layout round 2 rejected. Worse, the planned assertion ("control.right <= age.left") passes for **both** layouts, so it gated nothing. | Feas | §6.1 — `srow-end` gains a nested **top row** (`srow-end-top`) holding control then age, so they are adjacent on one baseline; §9.5 asserts `age.left - control.right <= 8px` **and** vertical alignment, which the rejected layout fails on a row with both marks |
| 84 | **The row split drops `color` and `text-decoration`.** `seal.css:199` supplies both for `.srow`; `.seal a` (`:37`) would make every rail title accent-coloured and underlined. No unit or test covered it. | Compl | §6.1 — the anchors re-declare `color:inherit; text-decoration:none`; §9.5 asserts the computed colour and `text-decoration-line` |
| 85 | **`sameFacts.ts`'s group walk breaks.** After the split the anchor is the wrapper's first child, so `previousElementSibling` is `null` and the `.rail-group` walk fails; nine e2e assertions depend on it. The plan had claimed those specs needed no change. | Compl | §9.6 — the walk starts from `div.srow[data-session-id]`; the wrong claim is replaced |
| 86 | **Three `within(row(...))` assertions break** (`SessionRail.test.tsx:66,80,129`): `row()` resolves to `srow-main`, but the count and tab badge are in `srow-end`, a sibling. Rev 6 claimed they kept working. | Feas | §9.5 — re-scope them to `[data-session-id]` |
| 87 | **Done-when 3's "each marked with its own label" had no test** — `MARK_LABELS` had no assertion, and Done/Abandoned differ only there. | Compl | §9.4 — an explicit label assertion |
| 88 | **Focus-follows-the-row was GREEN-only**, yet it is the only success feedback and the whole accessibility path. | Compl | §9.4 — asserted in `SessionRail.test.tsx` (it cannot be in the menu test: the control unmounts) |
| 89 | **Done-when 4's restart and second-client legs were manual-only**, though the harness supports both (`gw.kill(); gw.start()`, second tab). | Compl | §9.6 — the new spec covers reload **and** restart **and** a second client |
| 90 | The keyboard order could disagree with the rail mid-flight: `useSessionKeys` gets the unmarked lists | Compl | §9.5 — `applyMarks` runs before `groupSessions` and before the lists handed to `useSessionKeys`, asserted |
| 91 | The U2 concurrency case was flaky if one racer was `MarkActive` (remove vs rename) | Feas | §9.2 — both racers pinned to non-active words |
| 92 | Stale `Send.hs` line numbers (`:804`/`:815` → `:805`/`:813`; `:824` → `:828`) | Feas | §5.1 corrected |
| 93 | The `tabIndex={-1}` fallback rationale became false once §4.2 let the mark outrank the harness | Scope | §6.2 — re-justified on the collapsed section, the only remaining case |
| 94 | **The harness-row mark pill has no requirement behind it** | Scope | **DROPPED** — the operator was asked and chose "stick to the requirements". No pill, no dimming, `HarnessGroup.tsx` unchanged |

**Operator decision taken (finding 94): the harness-row mark pill is DROPPED.**
I had added it so a Done session whose harness is still running would not look
identical to an active one in the Harnesses group. It had no requirement behind it,
and the operator chose to stick to the frozen baseline. `HarnessGroup.tsx` is now
untouched; a marked session under a harness shows no pill.

### Round 3 findings (final)

PM, Designer and CTO **approved**. Architect and Security found small, concrete,
converging defects; all are fixed here. No new requirements.

| # | Finding | From | Resolution |
|---|---|---|---|
| 52 | §5.1's pseudocode still put the hook **above `route`**, so a slash command would reactivate — the same finding 36, reintroduced by the fix for 33 | Arch | §5.1 — hook inside each `Right (Plain t)` arm, two call sites |
| 53 | §3.1's rule was stated by **example**, leaving the same stale-revert alive on six more whole-meta writers (`bindSessionAgent`, `updateSessionRepo`, `:463`, `:498`, `autoBindRepoAgent`, `Command/Tab.hs:151`) | Arch | §3.1 — rule stated by class, with the `grep` checklist as U3's gate and "make the preserving variant the only exported writer" as the preferred enforcement  **Superseded by #67** (the mark is a marker file; this machinery no longer exists). |
| 54 | The create-if-absent pre-turn save also **skipped the repair role**, so a corrupt `session.json` would be permanently unmarkable and §5.2's repair sentence false | Arch | §3.1 — create-**or-repair**, keyed on `readSessionMeta` returning `Nothing` for both missing and undecodable  **Superseded by #67** (the mark is a marker file; this machinery no longer exists). |
| 55 | `saveSessionMetaKeepingMark`'s read-then-write had its **own window**, and the text claimed the mark is "never" reverted | Sec | §3.1 — the merge takes `MarkLock` around the read *and* the write; the absolutes softened to "a stale snapshot cannot revert it"  **Superseded by #67** (the mark is a marker file; this machinery no longer exists). |
| 56 | The global `MarkLock` snippet was missing `{-# NOINLINE #-}` | Sec | §3.1 — added, with the same reason `API.hs:1927` comments (CSE would duplicate the `MVar`)  **Superseded by #67** (the mark is a marker file; this machinery no longer exists). |
| 57 | The registry's prune branch would sit in `RailList` (a `.tsx` file outside the gated coverage) | CTO | §9.4 — the registry moves to `core/sessions/mark.ts` |
| 58 | The 24 px tap target and the no-dead-zone test pull against each other | Des | §6.2 — `min-width: 24px` + `align-self: stretch` satisfies both with one rule |
| 59 | The glyph substitution (chevron → flag) is invisible to the operator in the frozen requirements | Des | §6.2 — recorded explicitly as glyph-only |
| 60 | §9.5's link assertion implicitly depends on DOM order | Des | §9.5 — stated by name |

Non-blocking, accepted as written: a mark write that fails while the row moved
optimistically reverts and is announced (already §4.3/§6.5); `handleAskCancel`
delivering a gate rejection does **not** reactivate, the same class as "a slash
command is not a message" (recorded here).

## 0. Naming: why "mark" and not "status"

The codebase already uses **status** for two unrelated things that ride the same
payloads:

| Term today | Type | Where |
|---|---|---|
| A turn's live state | `SessionStatus` / `SessionState` (`frontend/src/core/sessions/status.ts`) | session page head, rail spinner |
| A tab's liveness | `OpenTab.status` (`running\|idle\|exited\|orphaned`) | harness rows, `tabToJson` |

Two `status` keys in one session object would be genuinely ambiguous, and the
repo's naming rule says a user must know what a thing is from its name alone. So
this feature is the session's **mark** in code and on the wire:

- Haskell: `Seal.Session.Mark` — `SessionMark = MarkActive | MarkOnHold | MarkDone | MarkAbandoned`, stored as a marker file (§1a).
- Wire: `"mark": "active" | "on_hold" | "done" | "abandoned"`.
- TypeScript: `SessionMark` in `core/wire/session.ts`; rail logic in `core/sessions/mark.ts`.

**User-facing vocabulary is the requirements', not the code's**: the control's
accessible name is **"Session status"**, the menu's is **"Set session status"**,
and the items are **On hold**, **Done**, **Abandoned**. "Mark" appears nowhere a
person reads.

## 1. What already exists (and is reused unchanged)

- **`archived` is a *marker file*** — `<sessionDir>/archived`, an empty file whose
  presence means archived (`Paths.hs:271`, `Store.hs:160-198`,
  `updateSessionArchived` :240). It is deliberately **not** a `session.json`
  field: it is a UI hint that must never risk the transcript, and it changes on
  operator action.
- **`PUT /api/sessions/:id/archived`** (`API.hs:610`, `handleSessionArchived`
  :2343) is the route pattern the new route copies exactly.
- **`closeTabForSession`** (`Tabs.hs:181`) + `adTabCloseNotifier` close a tab and
  tell attached channels.
- **`Seal.Tabs.Partition` is not changed.** The mark decides placement in the
  frontend's `groupSessions`, where the Active/Idle split already lived. A marked
  session has no tab, so it arrives in `recentSessions` and `PartitionSpec` stays
  green.
- **`ListsSnapshotWire` is not changed** — the mark rides on each session object.
- **`sessionInfoJsonWithSnippet`** (`SessionJson.hs:145`) is the one place a
  session's JSON is built, and already does per-session file reads (the first
  message snippet, the entry facts). A fourth small read belongs here.

## 1a. Storage: a marker file, like `archived` — and why this changed

**Rev 4 put the mark in `session.json`. Rev 5 puts it in a marker file.** The Plan
Review Gate's scope reviewer made the case, and it is decisive:

`session.json` is written as a **whole-record snapshot** by twelve call sites
across six threads (`grep -n 'saveSessionMeta paths' src/`). Adding a field to it
means every one of those writers can revert the mark with a stale snapshot — which
is why Rev 4 grew a process-global `MarkLock`, a mark-preserving save variant, a
create-or-repair change to the turn engine's pre-turn save, and a rewrite of all
twelve sites. That is a large, invasive fix to a **pre-existing** whole-record
write race that also affects `smDescription` and `smAgent` — real, but not this
feature's problem.

A marker file cannot have that race, by construction:

| Requirement / constraint | Marker file | `session.json` field |
|---|---|---|
| Survives a restart (constraint 4) | on disk | on disk |
| Every client agrees (constraint 4) | same `lists` broadcast | same |
| A message always wins (constraint 5) | ingress removes the file | ingress writes the field |
| Never lost (constraint 2) | only the mark's own writer touches it | **12 writers can revert it** |
| Forward/backward compatible | absent = `active` | absent/unknown = `active` |
| Cost per session per snapshot | one `doesFileExist` | zero (already read) |
| New code needed | ~70 lines | ~70 lines **+ ~400 lines of race machinery** |

The one cost is an extra `doesFileExist` per session per `lists` snapshot — on a
path that already reads `conversation.jsonl` and `entries.jsonl` per session
(`SessionJson.hs:146-148`), so it is noise beside the reads already happening.
`listSessions` already does one `doesFileExist` per session for the archive
marker (`Store.hs:176`); this is the same shape.

**What this deletes from the plan**: `smMark` on `SessionMeta`, the ~28 test
modules of literal churn (`U2a`/`U2b`), `MarkLock`, `saveSessionMetaKeepingMark`,
the twelve-site rewrite, and the change to the turn engine's pre-turn save. Six
units become three. The `-Wmissing-fields` churn and the `saveSessionMeta`
un-exporting that the feasibility reviewer found blocking both disappear with it.

**What stays exactly as approved**: every user-facing behaviour, the route shape,
the wire field name, the frontend store, the row and the control, and the
reactivation ingress points.

## 2. Scope of change (file map)

| Area | File | Change |
|---|---|---|
| Server type | `src/Seal/Session/Mark.hs` **(new)** | `SessionMark`, `markWire`, `parseMark`, `markAllowsTab`, `readSessionMark`, `writeSessionMark` |
| Server paths | `src/Seal/Config/Paths.hs` | `sessionMarkPath` — `<sessionDir>/mark`, beside `sessionArchivedMarkerPath` |
| Server store | `src/Seal/Session/Store.hs` | `updateSessionMark` (writes/removes the file); `reactivateForMessage`; `listSessions`/`listArchivedSessions` unchanged |
| Server tabs | `src/Seal/Tabs.hs` | `ensureTabUnlessArchived` -> `ensureTabUnlessClosed` (mark-aware) |
| Server route | `src/Seal/Gateway/API.hs` | `PUT /api/sessions/:id/mark`; `parseMarkField`; `handleSessionMark` |
| Server send | `src/Seal/Gateway/Send.hs` | reactivation at the three ingress points; three call-site renames (:853, :862, :916) |
| Server turn | `src/Seal/Core/TurnEngine.hs` | call-site rename only (:766) — **no change to the pre-turn save** |
| Server JSON | `src/Seal/Gateway/SessionJson.hs` | `"mark"` on `sessionInfoJson`, read from the marker |
| Wire types | `src-gateway-types/.../ListsSnapshot.hs` | **no change** |
| FE wire | `frontend/src/core/wire/session.ts` | `SessionMark` + tolerant decoder |
| FE core | `frontend/src/core/sessions/mark.ts` **(new)** | `createMark`, `applyMarks`, `MARK_LABELS`, the registry |
| FE core | `frontend/src/core/sessions/list.ts` | `onHold` group; mark routing; `needsYou` exclusion |
| FE core | `frontend/src/core/sessions/navigation.ts` | keyboard order includes On hold |
| FE api | `frontend/src/core/api/sessions.ts` | `setMark` |
| FE ui | `frontend/src/ui/shell/SessionMarkMenu.tsx` **(new)** | the control |
| FE ui | `frontend/src/ui/shell/SessionRail.tsx` | row split; On hold group; rail notice; "Idle" -> "Recent" |
| FE ui | `frontend/src/ui/harness/HarnessGroup.tsx` | **no change** (the harness row is untouched) |
| **FE styles** | **`frontend/src/styles/seal.css`** | **the base `.srow` rules: `padding`/`gap` -> 0 on the wrapper (:199), `min-height` (:204)** |
| FE styles | `frontend/src/styles/app.css` | the control, the menu, the pill, `a.srow-end` |
| Tests | `test/Seal/Session/MarkSpec.hs` **(new)** | the vocabulary + the marker file |
| Tests | `test/Seal/TestHelpers/ApiTestHarness.hs` | a `lists`-frame recording `ApiDeps` helper |
| Tests | see §9 | Haskell + frontend |

**`seal-harness.cabal` / `test/Main.hs` land *with their first consumer*, one or
two lines each** — not last. `Seal.Session.Mark` must be in `exposed-modules`
before anything imports it; `MarkSpec` in `other-modules` + `test/Main.hs` in the
same commit. They stay merge hotspots, so the diff is minimal and rebases before
the PR.

## 3. Data model

```haskell
-- src/Seal/Session/Mark.hs
data SessionMark = MarkActive | MarkOnHold | MarkDone | MarkAbandoned
  deriving stock (Eq, Ord, Show, Enum, Bounded)

markWire       :: SessionMark -> Text             -- "active"|"on_hold"|"done"|"abandoned"
parseMark      :: Text -> Either Text SessionMark -- closed set; anything else -> Left
markAllowsTab  :: SessionMark -> Bool             -- only MarkActive

readSessionMark  :: SealPaths -> SessionId -> IO SessionMark   -- absent/unreadable = MarkActive
writeSessionMark :: SealPaths -> SessionId -> SessionMark -> IO ()
```

**The file.** `<sessionDir>/mark`, beside `archived`.

- `MarkActive` means **no file** — a session that was never marked has no extra
  file, and clearing a mark removes it. This keeps the overwhelmingly common case
  free of both a write and a file, exactly as `archived` does.
- The other three write the word itself (`on_hold`, `done`, `abandoned`) so a
  human looking at the directory can read it, and so a future fifth mark needs no
  new filename.
- `readSessionMark` treats an **absent file, an unreadable file, or a word outside
  the closed set** as `MarkActive`. A directory must never fail to list because
  one file is odd; "unmarked" is the safe reading, and the operator can re-mark
  it. (Contrast `parseMark` on the *route*, which rejects anything outside the
  closed set — a typo in a request must not silently become `active`.)
- Written with the same care as the archive marker but atomically: temp file +
  `rename` in the session dir (the session dir already exists — the session was
  listed to be marked), mode 0600, dir 0700. A half-written mark file must not
  exist, because a truncated word would read as `active` and silently unmark.

**No `SessionMeta` change.** Nothing in this feature touches `session.json`.

### 3.1 No lock, no merge — and why that is correct

Rev 4 needed a lock because it shared a file with twelve whole-record writers.
This design does not share a file with anyone:

- The **only** writer of `<sessionDir>/mark` is `updateSessionMark`, called from
  the route and from message ingress. Both call the same function; a concurrent
  pair writes two different words and one wins, which is exactly what "the last
  action wins" means for a two-state UI control. There is no snapshot to carry a
  stale value, so there is nothing to lose.
- The pre-turn `saveSessionMeta` and every other `session.json` writer are now
  **irrelevant to the mark**: they can no longer see it, let alone revert it.
- `closeTabForSession` and the broadcast are unchanged and idempotent.

This is the whole reason for the storage change: **a decision that belongs to
exactly one writer should live in a file only that writer touches.**

## 4. Wire and client

### 4.1 Per-session field, no new list

`sessionInfoJsonWithSnippet` reads the marker once (`readSessionMark paths sid` —
one `doesFileExist` plus a tiny read, on a path that already reads
`conversation.jsonl` and `entries.jsonl`) and passes it to `sessionInfoJson`,
which emits `, "mark" .= markWire mark`. That reaches `lists`, `GET /api/lists`
and `GET /api/sessions` with no new snapshot key. An older frontend ignores the
field; an older server omits it and the decoder reads `active`, so either side can
roll first.

`sessionInfoJson` takes the mark as a **parameter** rather than reading the file,
so the pure JSON builder stays pure and directly testable (`MachineDisplaySpec`
constructs it by hand).

### 4.2 `groupSessions` places rows

`core/sessions/list.ts` gains `onHold: SessionInfo[]` and one routing rule
applied **before** every existing rule:

| Mark | Section | Beats |
|---|---|---|
| archived (file) | Archived | everything — unchanged |
| `on_hold` | **On hold** | a tab, working, needs-you, failed, unread, **being a harness's session** |
| `done` / `abandoned` | **Recent** | the same |
| `active` | today's rules | — |

Three consequences:

- A marked session is **never** Active tabs merely because something still points
  a tab at it (requirement 2, including for a stale tab).
- **`needsYou` excludes marked sessions.** `nextNeedingYou` reads that list
  (`navigation.ts:22`); leaving a marked session in it would make Alt+Shift+↓
  jump to a session with no visible row. It is the same set the rail draws from,
  so the exclusion belongs here, next to the routing rule.
- **The mark outranks the harness.** The requirements' placement table says
  Done/Abandoned go to **Recent** and On hold to **On hold**, with no exception
  for a session a harness works in, and constraint 1 says a session appears in
  exactly one section. Rev 4 quietly made the harness win instead, and the Plan
  Review Gate was right that this is a user-visible placement rule the frozen
  baseline never authorised. So the mark wins: `harnessSessionIds`' set is
  **filtered by the mark** before it suppresses a row. A marked session therefore
  appears in On hold/Recent, and its harness row remains in Harnesses (the
  harness is a tab, and Harnesses lists tabs) — the session is listed once as a
  session, and the harness that runs it is still reachable as a harness.
  **Consequence, stated plainly**: a Done session that a harness is still running
  shows in Recent while its harness row shows it working. That is what the
  requirements ask for (marking does not stop a turn). The harness row is left
  unchanged (§6.4, operator decision): it reports the harness, the mark reports the
  session's filing, and they are different facts.

### 4.3 `createMark` — the write, with the rail's own optimism

`core/sessions/mark.ts`, shaped like `createArchive` but **deliberately different
in one place**: `shown` returns `to` while `pending`, which is what makes
"immediately" true. `createArchive` waits for `done`; copying that would be a
silent failure of the requirement, so it is pinned by a test (§9.4).

```ts
type MarkState =
  | { phase: 'idle' }
  | { phase: 'pending' | 'done'; to: SessionMark }
  | { phase: 'refused' | 'failed' | 'unknown'; to: SessionMark; error: ApiError }

createMark(put: (m: SessionMark) => Promise<Result<unknown>>): Store<MarkState> & {
  set(to: SessionMark): Promise<MarkState>
  listed(mark: SessionMark): void           // the list caught up
  shown(listed: SessionMark): SessionMark   // pending | done -> to, else listed
}
```

- `pending` → placed by `to` at once. `done` → still `to` until `listed` agrees.
- `refused` / `failed` / `unknown` → `shown` returns the **listed** mark, so the
  row returns; the rail says why (§6.5).
- A second `set` while `pending` is refused locally, so a double-click cannot
  queue two statuses.

**The registry.** `RailList` owns `marks: Map<sessionId, MarkStore>`: created on
first `set`, subscribed once, and **pruned when a store reaches `idle`** — the
obvious accidental implementation is an unbounded map, so the pruning is
specified rather than left to whoever writes it. `applyMarks(lists, marks)`
returns `lists` **by identity** when every store is `idle` (the common path
allocates nothing), else a shallow copy with only the affected sessions' `mark`
replaced by `shown`.

### 4.4 Decoder

```ts
export type SessionMark = 'active' | 'on_hold' | 'done' | 'abandoned'
const mark: Decoder<SessionMark> = (v) =>
  v === 'on_hold' || v === 'done' || v === 'abandoned' ? v : 'active'
```

Absent or unrecognised → `'active'`.

## 5. Server behaviour

### 5.1 A message always wins — three ingress points, one function

Round 1 ruled out `runSessionTurn` as the seam (the ask-answer path never reaches
it; the synthetic wake-up reaches it with no message). Round 2 found the
replacement was still incomplete: **three** ways a person's message arrives, and
only the send handler was covered. The requirement says "from the web app and
from a chat channel", so all three matter:

| # | Path | Entry |
|---|---|---|
| A | Plain message (web or channel) | `handleSendTurnWithAttachments` (`Send.hs:801`) |
| B | Message that answers a pending question (channel + web send) | the `SendAnswersQuestion` branch inside A (`Send.hs:824`) |
| C | **The web app's answer buttons** | `POST …/questions/:qid/answer` -> `handleAnswerDelivery` / `handleAnswerTextDelivery` (`Send.hs:1367`, `:1384`) — never touches A |

One function serves all three:

    noteInboundMessage :: SendDeps -> SessionMeta -> IO ()
    noteInboundMessage deps meta = do
      changed <- reactivateForMessage (sdPaths deps) (smId meta)
      when changed $ do
        when (shouldAutoTab meta) $
          ensureTabUnlessClosed (sdPaths deps) (sdTabsHandle deps) KindProvider (smId meta)
        triggerBroadcast deps

`reactivateForMessage` returns whether it changed anything (`True` when a marker
file was removed) and does nothing else; the gateway owns the tab and the
broadcast. It takes no notifier parameter (round 2, finding 37), and since Rev 5
it cannot rewrite the meta — there is no field to rewrite.

**Paths A and B — placement inside the handler.** `handleSendTurnWithAttachments`
has **two** `Just meta` arms (attachments at `Send.hs:804`, everything else at
`:815`); the hook goes above both, so an attachment message reactivates too:

    Just meta | not (null attachmentIds) -> case route rawText of
      Right (Plain t) -> do
        noteInboundMessage deps meta              -- A (attachments)
        ...takeAttachments... startPlainTurnWith...
      _ -> pure (SendAttachmentError ...)
    Just meta -> case route rawText of
      Right (Plain t) -> do
        noteInboundMessage deps meta              -- A, and B via the ask branch
        ...ask-answer branch... / startPlainTurn...
      Right (SlashCommand _) -> ...               -- no reactivation
      ...

The hook sits **after `Right (Plain t)`, never before `route`** (round 2 finding
36, corrected again in round 3): a slash command is not a message, and `/tab`
owns its own tab lifecycle — the `isTabCommand` guard at `Send.hs:847` exists for
exactly that collision. Two call sites, one behaviour.

**Path C — the answer handlers.** Both call the same function, gated on the
answer actually being accepted:

    accepted <- deliverAnswer (sdAskReply deps) qid reply
    when accepted $ do
      broadcastAskResolved (sdBroker deps) sid qid "answered"
      mMeta <- loadSessionMeta (sdPaths deps) sid
      forM_ mMeta $ \m -> void (noteInboundMessage deps m)

`handleAnswerDelivery` (the confirmation-gate scope words) gets the same. An
answer for an already-resolved question does **not** reactivate (`accepted` is
`False`) — nothing was sent.

What this buys, checked against each finding:

- **Synthetic turns stay out.** `wakeIdleSession` (`Send.hs:565`) calls
  `runSessionTurn` directly, so a background sub-agent completion no longer
  resurrects a closed session.
- **Provider-resolution failure is covered**: reactivation happens before the
  turn is attempted, so a message that then fails still returned the row.
- **Archiving is unaffected**: `ensureTabUnlessClosed` still refuses an archived
  session a tab; the mark becomes `active` underneath a session that stays
  Archived, matching `handleSessionArchived`, which never clears a mark either.
- **The CLI is out of scope** (round 2, finding 43): it has no `SendDeps`, the
  requirements scope the web rail, and a CLI test would need a seam the CLI does
  not have. Recorded as a follow-up, not silently dropped.

### 5.2 One guarded tab helper

`ensureTabUnlessArchived` (`Tabs.hs:174`) becomes **`ensureTabUnlessClosed`** —
named for what it checks — and gains a second marker probe beside the first (the
archive marker is already read there, so this is one more `doesFileExist` of the
same shape, not a `session.json` decode):

```haskell
-- No tab for an archived session (as before), nor for one whose mark is not
-- active: the operator's filing outranks a finishing turn.
ensureTabUnlessClosed :: SealPaths -> TabsHandle -> TabKind -> SessionId -> IO ()
```

- **All four call sites use it** (`TurnEngine.hs:766`, `Send.hs:853,862,916`), so
  no path can grant a parked session a tab. `ensureTabForSession` keeps its own
  callers (`/tab resume`) and is not used by anything in this feature.
- **An absent or unreadable mark file: allow the tab.** `readSessionMark` reports
  `MarkActive` for both, so no file means no mark to respect and an odd file never
  silently stops every auto-tab.
- **Cost**: one extra `doesFileExist` per auto-tab — **four** sites (the three
  turn-end/send sites plus the attachments arm §5.1 covers). It is the same call
  the archive probe beside it already makes.

### 5.3 The route

```
PUT /api/sessions/:id/mark
Body: {"mark": "on_hold" | "done" | "abandoned" | "active"}
200 {"ok": true}
400 invalid session id                        (fixed message, no id echoed)
400 missing / non-string / outside the closed set
404 no session.json, or one that cannot be read
```

Registered beside the `archived` arm (same depth, no shadowing — verified: no
4-segment `/api/sessions/:id/:literal` capture precedes it). Handler
`handleSessionMark`, mirroring `handleSessionArchived`:

1. `updateSessionMark paths sid mark` → `False` ⇒ 404. It returns `False` only
   when the session directory has no `session.json` (the session does not exist).
   It writes or removes `<sessionDir>/mark` atomically; **nothing here decodes
   `session.json`**, so a corrupt meta cannot block a mark change — the same
   property the archive route has.
2. New mark ≠ `MarkActive` → `closeTabForSession`; on `True`,
   `adTabCloseNotifier deps (BoundSession sid)` — identical to archiving, so
   attached channels learn the chat address is gone. **A running turn is not
   stopped** (requirements, decision 2). **`closeTabForSession` matches
   `BoundSession` refs only** (`Tabs.hs:181`), so a harness-bound tab is
   deliberately not closed: nothing is freed there, and the harness row keeps the
   session (§6.4: harness rows are unchanged). "The tab slot is freed" is true of a
   session's own tab, not of a harness.
3. `triggerBroadcast deps`, then `{ok: true}`.

**`active` is accepted, and its meaning is stated precisely**: it clears the
mark and **does not open a tab**. An idle, tabless session therefore lands in
Recent, exactly as `{"archived": false}` leaves a session in Recent without
reopening its tab. It is not a second way "back to Active tabs" — the message is
(§5.1). Keeping the value makes the route total and gives §5.1's write a
documented counterpart; no UI calls it.

## 6. UI

### 6.1 The row, restructured

Today a row is one `<a class="srow">`. A `<button>` inside an `<a>` is invalid and
a click on it would navigate, so the row becomes a wrapper with **two real links
to the same place, the same URL, and one navigation behaviour**:

```html
<div class="srow" data-session-id="...">      <!-- flex, position:relative, padding:0, gap:0 -->
  <a class="srow-main" href="/sessions/a">    <!-- flex:1, display:flex, gap:8, padding:5px 8px -->
    <span class="srow-icon">...</span>
    <span class="grow"> title / details line </span>
  </a>
  <a class="srow-end" href="/sessions/a" tabindex="-1">   <!-- column: a top ROW, then the marks -->
    <span class="srow-end-top">                            <!-- NEW: display:flex, align-items:baseline -->
      <SessionMarkMenu />                                  <!-- the control -->
      <span class="srow-age">3m</span>
    </span>
    <span class="srow-marks"> unread count / tab badge </span>
  </a>
</div>
```

> **SUPERSEDED AFTER IMPLEMENTATION (2026-12-06).** The requirement was amended by
> the operator: the control now sits to the **right** of the age, not the left.
> The structural argument below is kept because it is still why the control lives
> in `srow-end`'s **top row** rather than as a sibling of the column — but read
> every "left" as "right", and note the consequence: the control is now the
> rightmost thing on that line, so the age sits one control width further from the
> row's right edge than it used to. The assertion is now `control.left - age.right
> <= 8px`, and a second assertion pins that the control really is rightmost.

- **The control is adjacent to the age — in the age's own line.** This is
  the point Plan Gate round 2 and 3 both caught. Putting the control as a sibling
  *outside* `srow-end` is not enough: `srow-end` is a right-aligned flex **column**
  whose width is `max(age, marks)`, so an outside sibling sits a whole badge-width
  from the age whenever a row carries a count and a tab badge, varying per row. The
  fix is structural: the column's **first row** becomes a nested flex row holding
  both, so the control is adjacent to the age on the same baseline, whatever width
  the marks column takes.
- **The assertion has to be able to fail.** A check like "the control is on the
  same row as the age" passes for *both* layouts, so it gates nothing. §9.5 asserts
  the real adjacency — `control.left - age.right <= 8px` (the column gap) **and**
  the control's vertical centre is within the age's line box — plus that the
  control is rightmost on the line. The rejected layout fails the first by one
  badge width as soon as a row has a reply count or a tab badge, and the test uses
  a row that has both. Verified by ablation: reversing the two fails exactly those
  assertions in both browsers.
- **`srow-end`'s column rule stays a column.** Only the *top row* is new; the
  `display:flex; flex-direction:column; align-items:flex-end` rule
  (`app.css:158`) keeps applying to `srow-end` itself, so `HarnessRow`'s
  `<span class="srow-end">` is unchanged. The new rule targets
  `.srow-end-top`, which harness rows do not have.
- **The anchors must inherit the row's text style.** Today `seal.css:199` gives
  `.srow` `color:var(--text)` and `text-decoration:none`; `.seal a`
  (`seal.css:37`) would otherwise make every rail title accent-coloured and
  underlined. `a.srow-main` and `a.srow-end` explicitly re-declare
  `color:inherit; text-decoration:none`, and a browser test asserts the title's
  computed colour and decoration are unchanged from today's row.
- **No dead zone.** `padding` moves onto the **anchors**, not the wrapper; wrapper
  `padding:0`, `gap:0`. Every point inside the row's background belongs to
  `srow-main`, the control, or `srow-end`. A browser test hit-tests the row's top,
  bottom and left edges to an anchor ancestor (§9.5).
- **`position:relative` on the wrapper** — `.rail-scroll` is already
  `position:relative`, so without it the menu's `top:100%` would anchor to the
  scroller and appear under the whole list.
- **`srow-end` is `tabIndex={-1}` but NOT `aria-hidden`.** Hiding it would delete
  `srow-count` (`aria-label="3 new replies"`) and `TabBadge` (`role="img"`,
  `aria-label="Tab a"`) from the accessibility tree. Out of the tab order and out
  of the *link name* it stays, so `getByRole('link', { name: /session a / })`
  returns exactly one link — its accessible name does not contain the title.
- **Three existing assertions move into the wrapper.** `SessionRail.test.tsx:66`,
  `:80` and `:129` call `within(row('a')).getByLabelText(...)` /
  `getByRole('img', ...)`. `row()` is `getByRole('link', {name})`, so it resolves
  to `srow-main`, and the count and tab badge are in `srow-end` — a **sibling**,
  not a descendant. Those three must scope to the row **wrapper**
  (`[data-session-id]`) instead. §9.5 names them.
- **Ctrl/Cmd-click, the middle button and "Open in new tab" work on both ends**,
  because both are `AppLink`s to the same route (constraint 6).
- **The base `.srow` rules live in `seal.css`, not `app.css`**: `:199` carries
  `gap:8px; padding:5px 8px` and `:204` carries `min-height:46px`. Moving the
  padding onto the anchors is a `seal.css` edit, scoped to
  `div.srow[data-session-id]` / `a.srow-main` so the **two other `.srow`
  consumers** are untouched — `RowFieldsChooser.tsx:61` and the `Archived (n)`
  button (`SessionRail.tsx:226`) are `<button class="srow">` relying on exactly
  that padding and gap. §9.5 measures both.
- **Harness rows are not restructured** — no control, so their single anchor stays.

### 6.2 The control (`SessionMarkMenu.tsx`)

- A `<button type="button" class="srow-mark-btn" aria-haspopup="true"
  aria-expanded={open} aria-label={"Session status: " + title}>` with a **small
  chevron** (`ChevronDown`), exactly as the frozen requirements say. The name
  carries the title so a rail of buttons is unambiguous for tests and for someone
  moving by button.
- **No pill around the glyph.** *(Amended after implementation: the operator asked
  for the pill to go, because it sat directly above the tab badge and read as a
  second badge.)* Rev 4 had avoided the `ChevronDown`-vs-group-heading confusion by
  substituting a flag glyph, and the Plan Review Gate was right that replacing a
  glyph the frozen requirements name is a scope change — so Rev 6 put a border
  round the chevron instead. With the pill gone, the two are told apart by
  **position**: the control sits inside a row's end column, beside the age; a group
  heading spans the whole rail above its rows. A test pins the control's bare
  treatment (no border, transparent) and its >=24 px tap target, which the pill's
  removal must not take with it.
- The button has a **>=24 px tap target**: `min-width: 24px` plus
  `align-self: stretch` (full row height, glyph centred), **not** a taller box and
  **not** padding that would push the row past its `min-height: 46px`. Stretching
  matters for a second reason: a 24 px button centred in a 46 px row would leave
  the row's top and bottom edges in that column hitting the wrapper `div`, which
  is exactly what the no-dead-zone browser test (§9.5) checks. One rule satisfies
  both. The 48 px budget the browser test asserts keeps its 2 px slack.
- Quiet by default (`color: var(--faint)`); it takes the row's muted colour when
  the row is hovered, so the rail does not gain a column of bright icons.
- The panel is `<div role="group" aria-label="Set session status">` with three
  plain `<button>`s — **On hold**, **Done**, **Abandoned**. `role="menu"` is
  rejected: it owes the user arrow-key roving focus, and this rail's neighbour
  (`RowFieldsChooser`) already uses `role="group"` with Tab. No icons; the words
  are the design.
- **Opening** is React state from three signals, so hover, keyboard and touch all
  work with no timer:
  - Hover: `onPointerEnter` / `onPointerLeave` **on the control and the panel**,
    acting only when `e.pointerType === 'mouse'`. Scoping to the wrapper (round 1)
    opened a menu on every row the pointer crossed; scoping to the control is what
    the requirement says ("hovering **it**"), and the panel is a child of the same
    handler so the pointer never crosses non-descendant space.
  - Keyboard: `onFocus` within the control/panel opens, `onBlur` leaving them
    closes; Tab walks the items; Escape closes and returns focus to the button.
  - Touch: **`onClick` only** — no `mouseenter`-driven state to fight, so a tap
    opens once instead of opening then closing.
- **Click semantics, stated** (round 2): a click **opens when closed and never
  closes an already-open panel**. Without that, a mouse user whose hover already
  opened the panel would shut it by clicking. Closing is hover-out, Escape, an
  outside `pointerdown`, choosing an item, or blur.
- **An open panel always has a way out on touch**, where `pointerleave` is gated
  off: an outside `pointerdown` (anywhere in the document) and tapping the row
  both close it. Otherwise a touch user could be left with a panel and no
  dismissal.
- **Choosing** calls `onChoose(mark)` and **closes the menu** — Done-when 1 names
  that explicitly, and it is asserted: a choose keeps the pointer inside the panel,
  so no other close path covers it. The item unmounts with the
  panel, so focus must be placed, and **`RailList` owns that** rather than the
  control (round 2, finding 40): the control unmounts with the row the moment the
  optimistic move lands, so it cannot place focus itself. `onChoose` reports
  `{ sessionId, to }` up; `RailList` stores a pending-focus intent and applies it
  **in a layout effect after the re-render**, when the destination row exists:

  - mark `on_hold` -> focus the moved row's `srow-main`
  - mark `done` / `abandoned` -> focus the moved row's `srow-main` in Recent
  - the target section is **collapsed** (the person closed On hold), so the moved
    row has no layout box to focus -> focus its section heading. (Rev 5 justified
    this fallback with "the row is not rendered at all — a harness-run session";
    §4.2 now places a marked harness session in On hold/Recent, so that case is
    gone and a collapsed section is the only remaining fallback.)

  **Every group heading gets `tabIndex={-1}`** so a heading is a real focus
  target. Without it the "focus the heading" fallback would silently drop focus to
  `document.body` — the same failure round 1 found in the `disabled` button.
- **While pending** the button stays focusable — `aria-disabled="true"` with a
  guarded `onClick`, never `disabled` (a disabled focused element drops focus to
  `document.body`) — and its label changes to `"Moving to Done…"` so it announces
  something new. A 12 px spinner replaces the glyph (`.spin` already honours
  `prefers-reduced-motion`).
- **On failure the row returns and the notice says why** (§6.5); retrying means
  choosing the mark again from the control.
- **On success the menu closes and focus follows the row** to its new section
  (§6.2), which is how the person learns it moved. There is no success notice: the
  requirements ask for messaging only on failure (#§6.5).
- **Clipping**: the panel is `position:absolute; right:0; z-index:6`, opening
  downward by default; on open it measures the row against `.rail-scroll` and sets
  `data-open-up` when there is no room below. When **neither** side has room (a
  short scroller), it clamps with `max-height` and scrolls internally rather than
  being cut off. Right-alignment means it never overflows the `overflow-x:hidden`
  scroller. Covered by a browser test at the **first and last** row (§9.5).

### 6.3 Sections

`RailList` renders, in order:

1. `Active tabs` (unchanged rules; rows carry the control)
2. **`On hold`** — new, collapsible, expanded on first load, count in the heading;
   rows carry the same control, offering **Done** and **Abandoned** only (amended
   by the operator, 2026-12-17: On hold is where the row already is)
3. `Harnesses` (unchanged)
4. **`Recent`** — the existing `Idle` group, **heading renamed only**
5. `Archived` (unchanged, opened from the footer)

- **Collapsibility needs a new affordance**: today's `Group` is a plain `<div>`;
  only `HarnessGroup` has a button heading. On hold uses the same button-heading
  pattern (`<button class="rail-group" aria-expanded>` + chevron), so the rail has
  one collapsible-group idiom, not two.
- **`none` includes `onHold`**: today's guard is
  `active + idle + archived + harnessTabs`, so an On-hold-only rail would show
  "No sessions yet" and strand the parked session.
- Keyboard order (`navigation.ts` `listOrder`) becomes Active tabs → On hold →
  Recent, and its file doc-comment is updated with it.

### 6.4 The mark on a row

- **Recent** rows carry a small text pill in `srow-marks`: **Done** or
  **Abandoned**. This is the section the requirements say must not be confused
  with "merely idle" ("carrying a small mark that says which it is"), so it is
  the section that earns the pill.
- **On hold section** rows carry no pill: every row there is On hold and the
  heading says so; the narrow end column is better spent on the age.
- **The pill is part of the row's accessible name**, not `aria-hidden` — the row
  icon says `aria-label="Idle"` (`SessionRail.tsx:73`), so hiding the pill would
  have screen-reader users hear "Idle" for a finished session, which is exactly
  the confusion requirement 3 exists to prevent.
- **Harness rows are not marked at all** — no pill, no dimming. The operator
  decided this explicitly: the requirements put a mark label only on Recent rows,
  and adding one to Harnesses is scope the baseline never authorised. Consequence,
  accepted: a Done session whose harness is still running shows as "Working" in
  the Harnesses group and as "Done" in Recent — the two views disagree because the
  mark and the harness are genuinely two different facts, and the requirements
  treat the mark as deciding placement, not as overriding a live tab.

### 6.5 When a mark change fails (constraint 2)

There is **one slot**, and it is **outside `.rail-scroll`**, directly beside the
existing `.rail-asof` line (which already shows "Shown as of ..." when live
updates are down). It renders **only on failure** — the requirements ask for
messaging when a change fails, and nothing else:

- the mark that failed and the reason, as text — **no retry button**. The
  requirements ask that the person be "told what went wrong" and nothing more; a
  retry control is a third thing, and the Plan Review Gate was right that keeping
  it after removing the success notice is the same violation. Retrying is one click
  away in the menu the person already has open.

It is a `role="status"` element, so it announces without stealing focus. (Rev 4
also announced success, "Moved to Recent"; the Plan Review Gate was right that the
baseline asks for no such thing, so it is gone.)

**On success the person is told by the row moving**, which is the whole
interaction: the menu closes, the row leaves Active tabs for its new section, and
focus follows it (§6.2).

Round 1 found the bug — `Group` returns `null` when it has no rows, and the
failing row has gone back to Active tabs, so a notice under the On hold or Recent
heading would be silent for the first failure in a rail with no such section.
Round 2 found the second half: "under the Active tabs heading" would sit *inside*
`.rail-scroll` and scroll out of view exactly when the returning row is far down a
long list — the case it exists for. **Outside the scroller is the only placement
that is always present and always visible.** The both-sections-empty case is
tested.

## 7. Failure and edge behaviour

| Situation | What happens |
|---|---|
| Route refuses (400/404) | `refused`; row returns to its listed place; rail notice states the reason (text only) |
| Network lost mid-request | `unknown`; the row **returns to its listed place and the notice says the answer was lost** (Done-when 6 names a failed change, and constraint 2 says the row goes back). Round 1 proposed keeping the optimistic position — the trade `createArchive` makes — but that contradicts Done-when 6, so the stricter reading wins: revert, and say the answer was lost. The only cost is a row that briefly returns and then moves again when the request actually did land, which the next `lists` frame settles. |
| Mark set while a turn runs | Tab closed, row leaves Active tabs; the turn finishes and its reply is recorded; §5.2 stops the tab returning; the row keeps its mark, with an unread count |
| Message sent while marked | §5.1 at ingress: mark → active, tab opened (unless archived), row back in Active tabs before the turn runs |
| Message **answers a pending question** while marked | Same, on **all three** ingress points (§5.1): the send-endpoint answer branch, and the web app's answer buttons via `handleAnswerDelivery`/`handleAnswerTextDelivery`. Not reactivated when the answer was not accepted (already resolved). |
| **Background sub-agent completion** while marked | Nothing — `wakeIdleSession` bypasses ingress, so the row stays parked (requirements: a message is the only way back) |
| Slash command to a marked session | Not a message: no reactivation; `/tab` keeps owning its own lifecycle |
| Archived **and** marked | Archived wins; the mark may become `active` underneath without leaving Archived |
| Mark changed by a second client | The `lists` frame carries it; `listed` clears any local `done` state |
| Two marks in quick succession | Second `set` refused locally while `pending`; accepted after `done` |
| Session marked by an older Seal (no mark file) | Reads as `MarkActive` — no migration, nothing written on read |
| Corrupt `session.json` | Nothing to do with the mark: the route neither reads nor writes it, so a corrupt meta cannot block a mark change. The list already skips an undecodable session (`listSessions`), as today. |
| A mark file with an unknown word | Reads as `MarkActive` (a future mark from a newer Seal must not hide the session); the operator can re-mark |
| Marking the session currently open | The page stays open; nothing navigates. Its own tab is closed like any other, so the session page keeps working while its rail row moves. |
| A `session.json` writer runs while the mark changes | Nothing to race: the mark is a separate file no `session.json` writer touches. This is the storage change's whole point (§1a, §3.1) |
| Mark set between a message and its turn starting | The mark file is untouched by the turn, so it survives to the reply |
| On hold section collapsed, a row is marked On hold | Focus goes to the On hold heading (which is now a focus target); the section stays collapsed — auto-expanding is a declined new requirement |

## 8. Security review notes

- **Auth is unchanged and verified**: `apiApp` is wrapped by
  `accessControlMiddleware` (`Server.hs:77-79`), and `PUT` is covered by the
  same-origin mutation guard (`API.hs:302-318`) — exactly the `archived` route's
  two layers. Route ordering is safe (no 4-segment capture precedes it).
- **No opcode reaches it.** There is no HTTP-with-body opcode; `WEB_FETCH` is
  GET-only and blocks loopback/private addresses (`Web/UrlSafety.hs`); `FILE_WRITE`
  is SafePath-confined to the workdir. The mark gives an agent no new way to move
  sessions around. **No new opcode, no shell, no argv** — the ISA rules are not
  engaged.
- **The Seal home (rule 3), stated accurately**: the mark file (like `session.json`) lives under
  `spState = <seal home>/state` (`Paths.hs:65`, `:91`; `sessionMetaPath` :264).
  The home **defaults to `~/.seal` and is overridable by `SEAL_HOME`**
  (`Paths.hs:70-81`), so "inside `~/.seal`" is only true by default. What matters
  is which part of it: `state/` is *ordinary mutable session state*, not the
  enumerated security-critical set (`security.toml` :128, `keys/` :66,
  `exec-known-hosts`, `config/vault/`, `ssh-mux/`), which only human-driven admin
  commands touch. Trusted opcodes already read and write `session.json`; this
  change adds no access to that set, and the mark is not agent-reachable. Rounds
  1 and 2 both corrected this sentence so it cannot later be cited to justify
  writing near `security.toml`.
- **Reactivation is human-only, verified** (round 2): cron fires `handleSend` on a
  freshly minted session per fire (`Serve.hs:525,540`); `AGENT_MANAGE handoff`
  writes a new meta and runs its turn in the worker, never through ingress;
  delegated children likewise; `SESSION_MANAGE` has no send action; and no ISA
  opcode sends a message. So no agent path can reactivate a session.
- **No lock is introduced** (§3.1). Rev 4's global `MarkLock` is gone with the
  storage change, so there is no new contention point on the message path and no
  lock-order rule to reason about. The only new I/O is one atomic write of a
  four-word file, on a session the operator just acted on.
- **Input validation**: `mkSessionId` for the path segment; `parseMark` closed-set
  for the body; **fixed 400 texts**, never the caller-supplied id.
- **No secrets**: one of four fixed words, stored and broadcast; nothing
  user-authored is logged or echoed.
- **No new body-size limit** — `collectBody` (`API.hs:1319`) accumulates chunks
  with no cap, and this route inherits that exactly like every other PUT arm.
  **PRE-EXISTING**, filed as a separate issue; the design does not claim
  otherwise. Fan-out per request (one snapshot to all clients) is the same class
  as `/archived`, also PRE-EXISTING.

## 9. Tests (RED first, per unit)

### 9.0 Work units and order

The storage change (§1a) collapsed six server units into three. Rev 4's
U2a/U2b (the ~28-module `SessionMeta` literal churn) and U3's lock machinery no
longer exist.

| # | Unit | RED test that gates it |
|---|---|---|
| U1 | `Seal.Session.Mark` (vocabulary + marker file) + `sessionMarkPath` + cabal `exposed-modules` | `test/Seal/Session/MarkSpec.hs` |
| U2 | `updateSessionMark`, `reactivateForMessage` (`Store.hs`) | `test/Seal/Session/StoreSpec.hs` |
| U3 | `ensureTabUnlessClosed` + the four call sites (`Tabs.hs`, `TurnEngine.hs`, `Send.hs`) | the tabs spec |
| U4 | `PUT /api/sessions/:id/mark` + `"mark"` on `sessionInfoJson` (`API.hs`, `SessionJson.hs`) | `ApiSpec` (route) + `MachineDisplaySpec` (JSON field) |
| U5 | Reactivation at the three ingress points (`Send.hs`) | `SendSpec` — three legs + two negatives |
| U6 | FE wire + `setMark` + `mark.ts` + **all nine** `SessionInfo` fixture builders (including the two in `list.test.ts`/`navigation.test.ts`) | `wire/session.test.ts`, `api/sessions.test.ts`, `mark.test.ts` |
| U7 | FE `groupSessions` / `navigation` | `list.test.ts`, `navigation.test.ts` |
| U8 | FE control + row split + sections + harness pill + **`seal.css`** | `SessionMarkMenu.test.tsx`, `SessionRail.test.tsx`, `SessionRail.browser.test.tsx` |
| U9 | e2e | `frontend/e2e/` new spec |

Each unit is committed only when its own gate is green; the `.cabal` and
`test/Main.hs` edits land inside U1, not at the end.

**Every unit's RED test is run against the pre-unit tree and seen to fail**
(Done-when 9). For U1 and U5 the failure is a missing module / a real behavioural
gap; for U2-U4 and U6-U9 it is a failing assertion or a compile error, and the
commit message records the failure output. A unit whose RED passes untouched has
no test worth keeping.

### 9.1 Haskell — new

`test/Seal/Session/MarkSpec.hs`
- `markWire` renders the four words; `parseMark` accepts exactly them and rejects
  `"resume"`, `""`, `"Done"`, `"active "`, `"done\t"`, `"on hold"`.
- Property (QuickCheck, bounded to the four values): `parseMark (markWire m) === Right m`.
- `markAllowsTab` is `True` only for `MarkActive`.
- **The file**: `readSessionMark` is `MarkActive` when the file is absent; reads
  `MarkOnHold`/`MarkDone`/`MarkAbandoned` back; returns `MarkActive` for a file
  holding `"nonsense"`, an empty file, and a file holding `"Done"` (case-strict).
- **The write**: `writeSessionMark` creates the file for a non-active mark;
  `MarkActive` **removes** it; writing over an existing mark replaces it; the
  file's mode is 0600 and the containing dir 0700; a write leaves **no** temp file
  behind.

### 9.2 Haskell — extended

`StoreSpec`
- `updateSessionMark` writes and reads back each value; `MarkActive` removes the
  file; returns `False` for a session with no `session.json`; returns `True` for a
  session whose `session.json` exists but is **corrupt** (the mark does not depend
  on the meta).
- `reactivateForMessage` is `False` (and writes nothing — assert by
  `doesFileExist`) when already active, and `True` (file gone) when it was
  `done`/`on_hold`/`abandoned`.
- **Nothing in `session.json` can disturb the mark**: with the file marked `done`,
  `saveSessionMeta` with any `SessionMeta` leaves it `done`. This is the assertion
  that would catch a future change putting the mark back into the meta.
- **Nothing is destructive (constraint 3)**: mark a session, then assert
  `session.json` is byte-identical and the transcript files are unchanged. The
  mark adds or removes exactly one file in the session directory and nothing
  else.
- Two concurrent `updateSessionMark`s of **two non-active** words leave exactly
  one decodable word (no temp file, no truncated word). Both racers are pinned to
  non-active values on purpose: racing `MarkActive`'s `removeFile` against a
  temp-write-and-rename leaves the file present *or* absent, so the assertion
  would be flaky and would be testing the filesystem, not the mark.

Tab spec
- `ensureTabUnlessClosed` inserts for `MarkActive` and for an **absent** mark file,
  and does not for the three non-active marks or an archived session.

`ApiSpec`
- 200 `{ok:true}`; `GET /api/sessions` then reports the mark.
- Each non-active mark closes that session's own tab (template: the archived tab
  test at `ApiSpec.hs:2722`).
- `mark: "active"` is accepted, removes the file, and creates no tab.
- 404 for an unknown session; 400 for a missing field, a non-string, a word
  outside the closed set, and a malformed id — and the 400 body does **not**
  contain the id.
- A **corrupt `session.json`** is not a 404: the mark change succeeds (contrast
  `PUT …/description`), and `GET /api/sessions` still skips that session as it does
  today.
- Marking an **already-archived** session succeeds and leaves it in
  `/api/sessions/archived`.
- The `lists` broadcast fires. **A new helper**: `mkDepsFor` sets
  `adBroker = Nothing`, and the existing `withChangeCapture` (`ApiSpec.hs:672`)
  captures `ChangedArea`, not `lists` frames — so `ApiTestHarness` gains a helper
  that records broadcast envelopes. Named because no such fixture exists today.
- `ApiRouteSpec`/`OpenApiSpec` need **no** change: the mark arm is a raw WAI arm
  like `archived`, not a `SealRoute`.

`MachineDisplaySpec` — `sessionInfoJson` carries `"mark"`. The signature gains the
mark as a parameter (§4.1), so these cases pass it directly: one per value, plus
`MarkActive`.

`SendSpec` — **three legs, one per ingress point (§5.1)**, plus two negatives:
- **A** plain message to a Done session: reactivated (file gone), tab opened,
  broadcast fired.
- **A'** the same message with an attachment: reactivated.
- **B** send-endpoint text answering a pending question for a Done session:
  reactivated.
- **C** `POST …/questions/:qid/answer` on a Done session: reactivated — **and not**
  when the answer is not accepted (`accepted == False`).
- `wakeIdleSession` on a Done session: mark unchanged (the synthetic turn).
- a slash command to a Done session: mark unchanged.

### 9.4 Frontend — new

`core/sessions/mark.test.ts`
- **`shown` is `to` while `pending`** (the assertion that distinguishes it from
  `createArchive`), and still `to` at `done`; `listed` clears it.
- Refusal/failure/unknown ⇒ `shown` returns the listed value.
- A second `set` while pending issues **one** request.
- `applyMarks` is **identity** when all idle, and replaces only the affected ids.
- Registry pruning: a store reaching `idle` is dropped. **The registry lives in
  `core/sessions/mark.ts`, not in `RailList`** (round 3): a prune branch kept in
  component code would sit outside the gated `src/core` coverage, and it is
  logic, not rendering. `RailList` holds only the `useState` map and calls into
  it.

`core/wire/session.test.ts` — the four words decode; absent/unknown ⇒ `active`.

`core/api/sessions.test.ts` — `setMark` issues one `PUT` to
`/api/sessions/<id>/mark` with `{"mark": …}`, and URL-encodes the id. (New
function in a coverage-included directory; the `functions` threshold is gated.)

`core/sessions/mark.test.ts` also asserts **`MARK_LABELS` gives Done and Abandoned
different words** ("Done" / "Abandoned") and On hold "On hold" — decision 6 says
those two differ only in their label, so the label *is* the behaviour and gets its
own assertion (Done-when 3: "each marked with its own label").

`ui/shell/SessionRail.test.tsx` asserts **focus follows the row** after a choose:
the moved row's `srow-main` has focus in its new section, and when On hold is
collapsed the On hold heading has focus. That is the only success feedback (§6.5
removed the success notice), so it is asserted rather than assumed — and it lives
in the rail test because the control unmounts on choose and `RailList` owns the
placement.

`ui/shell/SessionMarkMenu.test.tsx` — pointer-enter on the control opens (3
items); pointer-leave closes; **moving the pointer from the control down into the
panel keeps it open** (the hover gap, Plan Gate round 1); a **touch** pointer
enter does not open and a tap does; a click never closes an open panel; focus
opens and Tab walks the items; Escape closes and restores focus; an outside
`pointerdown` closes; choosing calls `onChoose` with the right word, closes, and
moves focus to the row; while pending the button is `aria-disabled`, not
`disabled`, and labelled "Moving to Done…"; opens upward at the bottom row and
clamps when neither side fits.

**All nine `SessionInfo` fixture builders that break `tsc`** (Plan Gate rounds 1
and 2: `mark` is required on the type, and `make check` runs `tsc` with `strict`,
`include: ["src"]`). All nine belong to **U6**, so its own commit is green:

- `core/sessions/rowFields.test.ts`
- `core/sessions/unread.test.ts`
- `core/sessions/agentName.test.ts`
- `core/harness/tabs.test.ts`
- `ui/harness/HarnessPage.test.tsx`
- `ui/shell/SessionRail.browser.test.tsx`
- `ui/shell/SessionRail.test.tsx`
- **`core/sessions/list.test.ts`** (round 2: owned by U7 in Rev 1, which made U6's
  DoD unreachable)
- **`core/sessions/navigation.test.ts`** (same)

Each gains `mark: 'active'` in its literal builder — a one-line edit to a helper,
not a behavioural change. **No new type is made optional**: `mark` is required in
the model and defaulted only at the *decoder*, so a fixture that forgets it fails
to compile — which is the point.

`SessionMarkMenu.test.tsx` also asserts **choosing an item closes the menu**
(Done-when 1: "the menu closes"; a choose keeps the pointer inside the panel, so
no other close path covers it).

### 9.5 Frontend — extended

`core/sessions/list.test.ts`
- Each of `on_hold` / `done` / `abandoned` leaves Active tabs for `onHold` /
  Recent, **including** when the session has a tab, is working, needs you, or
  failed (four cases).
- `needsYou` excludes marked sessions.
- Archived still wins over a mark.
- A harness-run **marked** session leaves the harness for On hold / Recent (§4.2);
  a harness-run **active** session stays under its harness, as today.
- `listOrder` is active → onHold → recent.
- **The keyboard order uses the marked lists**: `applyMarks(lists, marks)` runs
  **before** `groupSessions` and before the lists handed to `useSessionKeys`, so a
  pending mark cannot make the rail and Alt+↓ disagree (constraint 1). Asserted by
  stepping the keyboard order while a mark is pending.

`ui/shell/SessionRail.test.tsx`
- Headings are `Active tabs`, `On hold`, `Harnesses`, `Recent` in that order.
- Active tabs and On hold rows have the control; Recent rows do not. The
  On hold row's menu offers Done and Abandoned only.
- Choosing Done on an On hold row moves it to Recent, focus included; a refused
  mark returns it to On hold with the notice.
- Choosing **Done** calls the route once with `done`, and the row is in Recent
  **before any server answer**.
- A refused change returns the row to Active tabs **and shows the reason with Try
  again when neither On hold nor Recent has any other row**.
- **The On hold section's own contract** (Plan Gate round 1; requirements
  "On hold"): it renders a heading **with its count**; it starts **expanded on
  first load**; clicking the heading collapses it and clicking again re-opens it
  (`aria-expanded` follows); collapsing it does not lose the rows.
- An On-hold-only rail is not "No sessions yet".
- The genuinely empty rail (no sessions at all, archived included) still shows
  "No sessions yet".
- **Recent replaces Idle** here (`SessionRail.test.tsx:122`) — *not* in
  `App.test.tsx:175`, which asserts the **old app's** bottom bar and is out of
  scope.
- One link per row by title (`getByRole('link', {name})` returns exactly one), so
  the assertion says so by name rather than by index where it can.
- **Three existing assertions re-scope to the row wrapper** (§6.1): `:66`
  (`getByLabelText('3 new replies')`), `:80` (`getByRole('img', {name: 'Tab a'})`)
  and `:129` (`getByRole('img', {name: 'Tab 0'})`). They call `within(row(id))`,
  and `row()` resolves to `srow-main` while the count and badge live in
  `srow-end` — a **sibling** after the split, not a descendant. Scope them to
  `[data-session-id]`. (Rev 5 wrongly claimed these would keep working.)
- **The href/click assertions move to `srow-main`** (round 2, finding 41). In
  "a row is a link to its session" (`SessionRail.test.tsx`),
  `expect(row('a')).toHaveAttribute('href', '/sessions/a')` and
  `fireEvent.click(row('a'))` now target `within(row('a')).getAllByRole('link')[0]`
  — the wrapper is a `div` with no `href` and does not navigate. **That test is
  the only coverage of constraint 6**, so it is re-pointed, never dropped, and the
  Ctrl/Cmd-click cases stay with it.
- **The control is immediately to the RIGHT of the age** (amended by the operator
  after implementation; originally "left"), asserted so the *rejected* layout
  fails: on a row carrying **both** a reply count and a tab badge,
  `control.left - age.right <= 8px` (the column gap), the control's vertical centre
  lies within the age's line box, and the control is rightmost on that line. A
  control placed outside the whole `srow-end` column is one badge width further
  away and fails. Proved by ablation: reversing the two fails exactly these
  assertions in both browsers.
- **The title keeps today's colour and decoration**: `a.srow-main`'s computed
  `color` is the row's `--text` and `text-decoration-line` is `none`, not the
  `.seal a` accent/underline (`seal.css:37`). Without this the row split silently
  underlines every rail title.
- **The two other `.srow` consumers are untouched**: `RowFieldsChooser`'s button
  and the `Archived (n)` button keep their `padding` and `gap` after the row rules
  move onto `a.srow-main` (measured with `getComputedStyle`).
- **Marking the session whose page is open** leaves the page open and navigates
  nowhere (design §7).
- The mark is in the row's accessible name in Recent. **Harness rows carry no
  pill** (the operator dropped it), which the test asserts by absence.

`ui/shell/SessionRail.browser.test.tsx`
- Row height ≤ 48 px with the control present; all rows the same height.
- **Edge hit-test**: the row's top, bottom and left edges each hit an anchor
  ancestor (no dead zone).
- The menu is **inside the scroller's box** at the **first and the last** row.
- `SessionRail.browser.test.tsx:117`'s `/Idle/` heading match updated to `Recent`.

### 9.6 e2e

- `e2e/sameFacts.ts:82` queries `a.srow[href=…]`; `e2e/03-new-app.spec.ts:429`
  queries `rail.locator('a.srow')`. After §6.1 the row is `div.srow` with
  `a.srow-main`, so `sameFacts.ts` becomes `a.srow-main[href=…]` and
  `03-new-app.spec.ts`'s selector becomes `a.srow-main` (it wants the first row's
  **title**, which lives in the anchor). Assertions unchanged.
- One new spec: mark a session Done against a real gateway, see it in Recent, and
  still see it there after a **reload**, after a **gateway restart**
  (`gw.kill(); gw.start()`, the pattern `22-composer-restart.spec.ts:50-51` already
  uses — this is what proves the mark is on disk, which Done-when 4 names), and in
  a **second client** (`sameFacts`'s second-tab plumbing), which Done-when 4 also
  names.
- **`sameFacts.ts`'s group walk breaks with the anchor change.** `:82` becomes
  `a.srow-main[href=...]`, but `:84-87` then walks `row.previousElementSibling` up
  to `.rail-group`. After §6.1 the anchor is the **first child** of `div.srow`, so
  `previousElementSibling` is `null` and the group is lost. The walk must **start
  from the wrapper**: query `div.srow[data-session-id]`, read `href` from its
  `a.srow-main`, and walk from the wrapper. Nine assertions depend on it
  (`10-same-facts.spec.ts:63,85,108,174,199,247,279`, `09-lifecycle.spec.ts:180`);
  they stay green only if the walk is fixed. This replaces the earlier, wrong claim
  that those specs needed no change.
- **Checked and needing no change**: `28-shell.spec.ts:47`
  (`getByRole('link', {name})` scoped by `.srow-title`) and `10-same-facts.spec.ts`
  (group-walk by heading) both survive the wrapper split; `22-composer-restart.spec.ts:62`
  uses `.srow.is-active`, which stays on the wrapper. Recorded so the next reviewer
  need not re-derive it.

## 10. How this will be verified before the PR is marked ready

- `make check`; **`make coverage`** (frontend core is gated at 90/76/86/86 and all
  new frontend logic lands in `src/core`, so §9.4's per-branch tests keep it
  reachable).
- **Restart, not just reload** (Done-when 4 names both): the e2e spec asserts a
  reload; the manual run asserts a **gateway restart**, which is what proves the
  mark is on disk rather than in memory.
- **Run it**: one gateway, two browser windows.
  1. Mark a session On hold -> the row moves in both windows, the tab disappears,
     the chat address is gone.
  2. Reload -> still On hold. Restart the gateway -> still On hold.
  3. Send it a message from the web app -> back in Active tabs with a tab, before
     the reply.
  4. Mark a session Done **while it waits on a question**, then answer it from a
     chat channel -> the row returns. **Answer it from the web app's own answer
     button** -> the row returns.
  5. Mark a *working* session Done -> it leaves Active tabs and its reply still
     lands.
  6. Mark a session Done, then let a sub-agent completion arrive -> the row stays
     in Recent.
  7. Send a message, then mark the session Done before the reply arrives -> the
     row stays Done (nothing in the turn touches the mark file).
  8. **Mark the session whose page is open** -> nothing navigates, the page keeps
     working.
  9. Mark an **archived** session -> it stays in Archived.
  10. Kill the gateway mid-request -> the row returns and the notice says the
      answer was lost.
  11. Confirm `session.json` and the transcript are byte-identical after a mark.
- `make e2e` and `npm run test:visual`. The approved baseline
  (`e2e/visual/approved.json`) is `{}`, so there is nothing to "move" — the run is
  a smoke check, and the first real baseline change is a separate concern.

## 10a. Rollback and compatibility

- **Rolling either side first is safe**, in both directions: an older frontend
  ignores `"mark"`; an older server omits it and the decoder reads `active` (§4.1).
- **Reverting the change** leaves `<sessionDir>/mark` files on disk. They are
  inert — an older server never reads them — so a revert costs a few bytes per
  marked session and nothing else. The sessions reappear in Active tabs/Recent by
  the old rules, which is the correct "as if the feature never existed" state.
  Deleting them is a one-line `find -name mark -delete` if anyone wants it, and is
  not part of this change.
- **No migration, no data rewrite**: nothing in `session.json`, the transcript or
  the workdir is touched, so there is no irreversible step to roll back.

## 11. Risks

| Risk | Mitigation |
|---|---|
| Row restructure breaks e2e selectors | §9.6 names the two files and the corrected selectors, and records the three specs verified as unaffected; `srow` stays the wrapper class |
| Two anchors read as two links | The end is `tabIndex={-1}` and out of the link-name query; the browser test asserts the edge hit-test, and the unit test asserts one link per title |
| The base `.srow` rules live in `seal.css`, not `app.css` | §2's file map names **`seal.css`** (the `:199` padding/gap and `:204` min-height) and U8 owns it — Plan Gate round 1 found this was missing |
| The row-height budget and the tap target pull against each other | §6.2: `min-width: 24px` + `align-self: stretch`, no taller box; the browser test asserts both ≤48 px and the no-dead-zone hit-test |
| Import direction from reactivation | `Seal.Session.Store` never imports the gateway: `reactivateForMessage` returns a `Bool` and the gateway acts (§5.1) |
| A mark is lost | Nothing else writes the mark file, so this reduces to "did the one write succeed": a refusal or a lost answer reverts the row and says so (§6.5), and the mark file is written atomically so no truncated word can read as `active` |
| A future change moves the mark back into `session.json` | §9.2 pins the invariant: with the file marked `done`, any `SessionMeta` save leaves it `done` |
| A required `mark` on `SessionInfo` breaks `tsc` in test fixtures | §9.4 names all six fixtures; the field stays required so the compiler finds them |
| Menu clipped in a scrolled rail | Flip-up + clamp with `max-height`, tested at the first **and** last row |
| Extra `doesFileExist` per session per snapshot, and per auto-tab | §1a: the snapshot path already reads two files per session; §5.2: the archive probe beside it is the same call |
| Mark applied to a session a harness runs | The mark outranks the harness (§4.2), so the session shows in On hold/Recent while its harness row stays unchanged — the two views differ because the facts differ, and the requirements place the mark, not the harness |
| A message to a session whose mark write fails | The message still runs (reactivation is best-effort at ingress); the mark is what is lost, and the `lists` frame shows the row where the file says |
| A `.srow` restyle silently changes Harness rows | `.srow-end` is shared; §6.1 scopes the new anchor rules to `a.srow-end` so harness rows keep their column layout, and §9.6 records the e2e specs verified unchanged |
