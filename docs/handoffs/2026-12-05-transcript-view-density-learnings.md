# Learnings: transcript view density

**Date**: 2026-12-05
**Branch**: `web/transcript-view-density`
**PR**: the two-position Readable / Everything control.

What was hard, what the process caught, and what to do differently. Written for
whoever picks up the follow-ups.

---

## 1. The tests that passed were the ones that lied

Nine real bugs surfaced. The pattern is the finding: **every one of the last
five was caught only by a layer above jsdom**, and two were in the same
component.

| Bug | Caught by | Why the lower layer missed it |
|---|---|---|
| `ViewControl` never called `captureRef`; the whole capture-before-change seam was dead code | browser (`driftOf`) | jsdom mounted the transcript and called `onChange` directly, bypassing the control |
| `useId()` called after an early `return null` in `Thinking`; flipping `show` changed the hook count and blanked the page | e2e | no jsdom test flipped `show` on a mounted row |
| `goToCaptured` called `showRange`, which flushes synchronously — illegal in a layout effect | browser | no jsdom equivalent of "did the scroll actually move" |
| Being at the end was captured as a row, yanking the reader 384px up | browser | same |
| The capture snapshotted a stale `keys` array from an effect whose deps exclude the rows | browser | same |
| A prose reply still showed a `Thinking` control | `Transcript.test` | unit tests of `openness` alone did not |
| The Readable empty state was unreachable | `Transcript.test` (bad fixture) | — |
| `Disclosure` cannot open a mounted row from a changed prop | `StepsRow.test` | — |
| `readableRows` dropped a non-newest prose-less reply | `readable.test` | — |

**Do differently:** for any feature whose behaviour is *position in a scroll
box*, write the browser test in the same unit as the implementation, not three
units later. The scroll code was written, reviewed, and committed with the
claim "only type-level assurance so far"; the four bugs found in it were all
found within an hour of the test being written, and none of them would have
been found by reading the diff.

**Do differently:** when a component gains a prop that a parent flips at
runtime, the unit test must flip it on a *mounted* instance. Both the hook-order
bug and the `Disclosure` bug are invisible to any test that only mounts once
per value.

## 2. A design review produced a contradiction the design did not contain

Amendment A1 ("a prose-less turn shows its thinking") and A3 ("only the newest
thinking is expanded") were both approved, and together they made every
non-newest prose-less turn render a bare timestamp — the exact bug the feature
exists to fix. Neither amendment is wrong; the *conjunction* was never stated
until the plan review measured it against DoD 7.

The operator's own word was "collapse", not "remove". The design had
over-interpreted it.

**Do differently:** when two amendments interact, write the combination as a
table of cases and check it against the Done-when list before freezing. A1 and
A3 each read correctly on their own.

## 3. The requirements doc named a row type that cannot be linked

The frozen requirements said "a permalink to a step, a thinking block or any
other row". Thinking has no `RowTools` and therefore no anchor; a permalink to
one cannot exist. Catching it cost one `grep` — but only after a reviewer had
designed a whole mechanism to reveal thinking blocks.

**Do differently:** before freezing a requirement that names a UI affordance,
confirm the affordance exists. A one-line check would have saved a design
round.

## 4. Reviewers: useful, unreliable, and expensive at the wrong moments

Across the two gates: 6 design-review runs, 2 produced no verdict; 12
plan-review runs, 6 produced no verdict (3 crashes, 2 timeouts, 1 turn cap).
The surviving reviews found 18 real defects, several of which would have failed
CI or shipped a visible bug — so the *content* justified the cost repeatedly.

What did not work:

- The feasibility dimension **never once produced a verdict**. It was
  eventually done by hand against source, which is weaker but not nothing. A
  reviewer that cannot survive a 20-minute bounded task is not reviewing.
- Two reviewers made factual claims that were wrong and I had to read the
  source to reject them (`--by` "does not parse" — it does; `ViewMode` "is a
  forward reference" — it is a backward re-export).

**Do differently:** give review agents an explicit turn budget and a "stop
reading, answer now" instruction. Most of the failures were agents reading the
whole repo rather than the three files the question turned on.

## 5. What is NOT done, and must not be implied as done

- **Visual references are not re-approved.** Only `reference/linux/` exists, so
  the visual gate cannot run on macOS at all — pristine or changed. Every
  session reference now clicks Everything first, so the images still *mean*
  what they meant, but their approved hashes will mismatch until a person
  re-approves them on Linux:
  `npm run visual:approve -- <scene> --by "<name>" --why "<reason>"`.
- **`WorkReadable` is not added.** Wanted by the operator, impossible here:
  `scene.ts:78` throws for a scene absent from `manifest.json`, and that file
  and its PNGs are drawn from a design folder outside this repository.
- **The slim-layout reading place is broken on `main`.** Two tests in
  `Transcript.browser.test.tsx` fail identically before this change. This
  feature inherits it; it does not cause it. Worth an issue.
- **Three e2e specs fail on macOS** (`14-files`, `29-files-links`) because
  `/tmp` is a symlink to `/private/tmp` and the gateway canonicalizes paths.
  Pre-existing, passes on Linux.

## 6. One small thing worth keeping

`readableRows` is an exhaustive `switch` whose `default` narrows to `never`, so
adding a row kind is a compile error rather than something silently shown. For
a view that *suppresses*, failing closed is the right default and it cost
nothing.
