# Start page draft lifetime — learnings (2026-12-04)

Branch `web/new-session-draft-394` (PR #395), closes #394. One defect with a
simple surface: the start page's "Describe the task" box kept the previous
session's prompt when a start was left mid-way.

## Verify the artifact you built, not the one you meant to build

The single most costly mistake this session, and it nearly shipped.

I wrote a UI unit test for "the text is gone even when the person left the
page while the session was starting". It **passed** — because jsdom unmount
is not a page unload: the component's async continuation still ran and
cleared the draft. The real browser disagreed, and was right: a reload or a
full navigation destroys the JS context, so *nothing* is alive to clear a
draft after the answer arrives.

The first fix I wrote (`clear the draft when the start settles`) was
therefore **wrong at the level of the design**, and my passing unit test had
blessed it. Only driving a real browser against a real gateway caught it.

Two rules that follow, both cheap:

- **For anything that depends on page lifetime, jsdom is not evidence.**
  Unmount ≠ unload. Session storage, navigation, and "who is still running"
  all behave differently in a real browser. Write the e2e test.
- **A green suite of the wrong model is worse than no test**, because it
  turns "I haven't checked" into "I checked". The unit test wasn't useless
  after the fact — it pins the component contract — but it could never have
  found the bug.

## Two stale-artifact traps, both silent

1. `npm run build` **failed** (a test file referenced a method the fix
   hadn't added yet — `tsc` covers tests too), and the e2e run then tested
   the *previous* `dist`. It reported "3 passed" for a bundle that didn't
   contain my change. I only caught it by reading the build log for the
   exit code on a later run.

   **Check the build's exit status before believing any e2e result.** The
   build step is part of the test's setup, not a separate concern.

2. When negative-checking a fix by reverting it, `git stash push -- <paths>`
   does nothing if those paths are already **committed** — it exits 0
   quietly. I took two screenshots believing one was "before" and one
   "after"; both were the fixed build (identical MD5).

   **After stashing, assert the tree actually changed** (`git status`,
   `grep` for the new symbol) before drawing a conclusion. For a committed
   fix, check out the known pre-fix SHA instead (see the next point).
   **`HEAD~1` is not safe either** — I then used it and hit the same trap a
   second time. Once the fix commit is followed by any other commit (a docs
   or learnings commit), `HEAD~1` is *after* the fix, so `git checkout
   HEAD~1 -- <paths>` restores the fix and exits 0. The tests then "pass on
   unfixed code" and I nearly reported that as a finding about my own tests.

   Use the **known pre-fix SHA**, and verify the symbol is gone
   (`git grep restore -- <path>` should find nothing) before running
   anything. Two silent no-ops in one session on the same principle: a
   version-control command that exits 0 has told you nothing about whether
   the tree changed.

## Ordering in an async handler is behaviour, not style

The correct fix clears the draft *before* `await`:

```ts
drafts.set(NEW_SESSION_DRAFT, '')
const s = await start.start(sent, ...)
```

Moving that one line below the `await` reproduces the bug exactly. A comment
above `finish` says so, because nothing in the types or tests makes the
ordering self-evident to the next reader.

The general shape: **when a fix's correctness lives in the order of two
adjacent statements, say why.** The test will stay green under a refactor
that reorders them only if the test's timing actually exercises it — and
here the unit test's timing did *not*.

## Put back only into an empty box

The clearing is now eager, so a start that doesn't take the message must
restore it (refused / not-prepared / not-sent / send-unsure — their notices
all say "your message is still here"). `Drafts.restore` refuses to overwrite
a non-empty box, so text typed for the *next* session during a slow start
wins.

That is a real trade-off, not a free win: a refusal can then be quiet about
the old text if the person had already begun the next prompt. Worth stating
in the PR (it is, under Notes for reviewers) rather than discovering later.

## Same defect, same shape, second page

`ForkDraftPage` had the identical `leaveIfStarted` / `shown.current` guard,
keyed per fork point (`fork:<id>:<at>`) — so the same prompt came back when
revisiting the same fork URL. Grep the guard, not the symptom: a bug that
lives in a copy-pasted guard is a bug in every copy.

## Test-isolation bug found while running the gate (not this PR)

`make check` failed twice on `Seal.Command.New` with *three* recorded
machines instead of one. Cause: `NewSpec.hs` builds its "unique" temp dir as
`seal-new-spec-<n>` from a **per-process** counter, so every run in the same
`getTemporaryDirectory` reuses `seal-new-spec-0..N`, and `listSessions`
reads the sessions all earlier runs left behind. Clearing
`/private/tmp/nix-shell.*/seal-new-spec-*` made the gate green.

This is the class of bug open in #392 (an order/environment-dependent
spec), and deserves its own issue: the fix is a run-unique component
(pid, timestamp, or `mkdtemp`) in the suffix.

Also observed: `Seal.Gateway.Stream` flakes on a WebSocket handshake 404
under full-suite load, and passes in isolation.
