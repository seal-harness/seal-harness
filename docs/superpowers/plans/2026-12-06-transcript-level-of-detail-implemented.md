# Handoff — transcript level of detail (post-implementation)

**Written**: 2026-12-06
**Branch**: `feat/transcript-level-of-detail` (pushed as far as WU8)
**State**: **all 8 work units implemented and committed.** Not ready to merge.

This supersedes `2026-12-06-transcript-level-of-detail-handoff.md`, which covered
the pre-implementation state. Read that one for *why* the feature exists and the
operator's five decisions; read this one for what was actually built and what is
still outstanding.

---

## 1. What is committed

| WU | Commit | What it built |
|---|---|---|
| WU1 | `de6b0a8` | `core/transcript/detail.ts` — `LEVELS`, `MOST`, `HINTS`, `readLevel`, `LEVEL_KEY`, `createDetail`, `detailFor` |
| WU2 | `3438711` | `core/transcript/overrides.ts` — `liveOverrides`, `resolveOpen`, `turnOpen`, `turnFloor`, `FoldBundle` |
| WU3 | `9effe99` | `core/transcript/turns.ts` + `labels.ts` — `groupTurns`, `hasWork`, `turnWorkParts`, `whatRan` |
| WU4 | `83e38df` | `core/transcript/render.ts`, the `turnwork` union member, both exhaustive dispatch sites, `newBelow` kind-skip, `ui/session/TurnWorkRow.tsx` |
| WU5 | `cb91c4d` | `ui/session/DetailControl.tsx` |
| WU6 | `9a8e135` | two-way `Disclosure`, controlled `MessageRow`/`StepsRow`/`PreambleRow`, metadata gating, day break |
| WU7 | `d717271` | `beforeFold` ceremony, re-anchor, `SessionPage` level + tagged overrides, `PageHead` threading, fixture level channel, `.turn-work` rule, 22 browser tests |
| WU8 | `28f2124` | `chooseDetail`/`detailPosition` helpers, 10 affected specs, new `42-transcript-detail.spec.ts` |

## 2. Verification actually run

- `tsc --noEmit` clean. `hlint src/ test/` → **No hints**. `cabal build all` OK.
- **2427** unit tests pass (`vitest --project core --project ui --project old`).
- **210/212** browser tests pass (chromium + webkit).
- `42-transcript-detail.spec.ts` **4/4** against a real gateway, serially.

## 3. Outstanding — do these before marking the PR ready

1. **`npm run test:visual` then `npm run visual:approve`.** Never run. The screenshot
   references still show the pre-feature transcript, and the plan makes the
   **narrow-width control scene an explicit approval item**.
2. **The human run (Done-when 13).** A person must open a real session at positions
   **1, 2 and 3** and confirm it reads as the requirements describe, including a
   question turn, a failed turn, and a turn spanning midnight. `AGENTS.md` is
   explicit that a passing test suite does not satisfy this.
3. **The full e2e matrix in one run.** Only ever run serially here, because this
   sandbox's parallel Playwright gateways fail to start (`Create vault` timeout).
   The suite should be run once with the default worker count on a normal machine.

## 4. Two pre-existing failures — recorded, not fixed

Both were confirmed against the **untouched** spec at `9a8e135` in a separate
worktree with its own build. Both fail there identically, so neither is caused by
this feature. Neither was "fixed" by loosening its tolerance.

| Failure | Detail |
|---|---|
| `Transcript.browser.test.tsx > in a slim window > remembers the reading place` | 64px against a 1px tolerance, both browsers |
| `21-transcript.spec.ts > Go to start ... long session` | 33s, `toBeInViewport` finds nothing |

## 5. Plan gaps the implementation exposed

The plan's rev-4 blast-radius table (finding A15) listed nine e2e spec files. The
real count is **ten**, and three other wiring facts were missing:

| Gap | Consequence |
|---|---|
| `13-large-results.spec.ts` is a tenth file | It needed `chooseDetail`, and at position **2** not 3: at 3 each result auto-opens, which is the fetch-volume item the plan records as a follow-up rather than something that spec should assert |
| The turn-work row's accessible name contains the step count | A loose `getByRole('article', { name: '1 step' })` matches **two** elements; one selector is now `exact` |
| A focus test cannot choose a position | Choosing clicks a button, which moves focus. `arriving at a session puts the cursor in its message box` now leaves the page exactly as it arrives |
| `chooseDetail` before the rows load folds nothing | 79 call sites now wait for the region to leave `aria-busy` first |

## 6. Where the implementation deviates from the design, and why

Both are recorded in the commit bodies; repeated here because they are the two
places a reviewer should look hardest.

1. **`ResolveInput` carries `floor`, not `level` + `running`.** The design's §2.3
   sketch lists `{minLevel, level, overrides, running, pinned, id}`, but
   `resolveOpen` cannot compute a *turn's* floor from those: whether this turn's
   work is shown depends on that turn's own override. Passing the floor in keeps
   `resolveOpen` a one-line rule and loses no information.
2. **Plan A10 is not implementable as written.** It asks `turnFloor`'s
   closed-override case to be level-aware ("the level wins below it"), but
   `turnFloor` has no such path and design §2.6 retires the whole tagged map on any
   level change — so the state is unreachable. The design was implemented; the
   conflict is documented in the WU2 commit.

## 7. Defects the implementation found in its own first attempts

Listed because each was caught by a test rather than by review, and each is the
kind of thing the next person should expect to re-introduce if they refactor.

| Where | Defect |
|---|---|
| WU4 memo | Keyed only on bundle fields, so a **growing turn served stale rows**. Now compares rows element-wise by reference, as the design specifies |
| WU4 resolver | Read `bundle.anchor` when deciding what is open — exactly the rev-2 **"welded open forever"** defect the design gate fixed. Removed; the reveal is overrides-only |
| WU4 steps | A step's input/result took a hardcoded floor of 3, so **every step input was open at every position** |
| WU4 test | My own monotonicity test counted only *rows*, so it could not see that position 3 adds **blocks**. Done-when 2's second half was untested until fixed |
| WU6 | The time gate missed the ordinary message row (only the note row was gated) |
| WU7 ceremony | Committed without `flushSync` **after** `prepare()`, so the correction landed a frame late — 182px of visible drift |
| WU7 fixture | Called `beforeFold` *and* `detail.choose`, double-folding. The ceremony is now keyed on the level **value** from the transcript's own subscription |
| WU7 test | The drift test tracked a key that was **absent before** the change, measuring a layout jump rather than drift. The ceremony is genuinely correct: a probe showed **0.47px** |
| WU8 re-anchor | Reused range **indices** from the old key list against the new one, so a fold **dropped the first rows** — `0-sys` vanished once a session had two turns |
| WU8 reveal | `anchorTarget` searches rendered rows only, so a deep link into folded content **never revealed anything** (Done-when 9) |

## 8. Do not redo

- Do not re-open the frozen requirements, or re-run the design gate.
- Do not "fix" a failing content-height test by loosening its tolerance.
- Do not replace the fixture's `level = MOST` signature default with per-call edits:
  it exists so the 34 legacy mounts stay untouched (verified: 34 mounts, 0 pass a
  level).
- Do not consult `bundle.anchor` inside the resolver. That is the weld.
