# The machine a tool call ran on — Learnings

**Issue** #477 · **PR** #478 · **Branch** `web/tool-call-machine` · **Date** 2026-12-19

Show the machine each tool call ran on in the web transcript viewer, grouped
by machine so the name is stated once per block.

## 1. A test that cannot fail is not evidence

Three separate defects survived a green build, 6800 passing tests and a clean
hlint, and were caught only by an adversarial reviewer. Two of the three were
invisible because the *test* agreed with the bug:

- `resultIds` matched the anthropic payload shape (`type: tool_result`), but
  `tePayload` holds the on-disk tagged shape (`{"tag":"CbToolResult","forId":…}`).
  The filter was therefore always empty and the whole feature was a silent
  no-op on real transcripts — while the tests passed, because the test helper
  fabricated the post-rewrite shape. **Check a payload-shape claim against the
  real encoder or a fixture, never against another test's helper.**
- A browser test asserted "no row repeats the machine" on a block that was
  never opened — so no rows existed. It now opens the block first.
- A "stale cache" test passed because a machine arriving as a *new* entry also
  produces new `Call` objects, so the cache missed anyway. It only becomes
  falsifiable when the machine is added to the *same* entry object.

**Method that works: mutate the implementation and watch the new test fail.**
Five mutants were checked this way in this branch (Map.singleton-of-last, drop
the filter, drop the clear, repeat the machine per row, rename a key). Two
survived at first and the tests were rewritten until they did not.

## 2. Adversarial review earns its keep on the things a build cannot see

Defects it caught that `make check` did not:

- `ran: false` was read from the payload; the error class lives in `erMeta`
  (as `teMeta`) and `harnessPayload` never projects it — so every resolution
  failure would have read as success.
- A user-surfacing harness row (`SKILL_LOAD`, direction `Request`) could
  receive the pending machines map and clear it, starving the real request.
- A machines-map key of `__proto__` polluted the object prototype (verified
  with node).
- A sanitiser substituted a space for a bidi override, turning "alpha" into
  "al pha".
- `resultIds` matched the wrong JSON shape (above).

## 3. Haskell whole-module imports defeat grep-based call-site counting

A signature change to `dispatch`/`dispatchOn` breaks every caller. Grep could
not enumerate them (whole-module `import Seal.ISA.Dispatch` is
indistinguishable from a selective one, and applications wrap across lines) —
a plan that named "the 3 production sites" missed a fourth in a *library*
module. **Make the compiler the authority**: change the signature, build with
`-Werror`, fix what it names in the same commit. It ran four plan-review
rounds to land on that.

## 4. A frozen requirement that contradicts the code is a human decision

The requirements listed "reading a file" as a machine-less call; `FILE_READ` is
an `UntrustedOpcode` and resolves the session machine. The design cannot
quietly pick a side — it was escalated during the final review and recorded as
amendment A1 (`docs/superpowers/requirements/2026-12-19-tool-call-machine-requirements-amendments.md`),
with the frozen body edited to match.

## 5. The steps-row header, and the states it must name

A header that says a machine name reads as "ran there". So the failed-to-
dispatch case needs its own wording (`not on <name>`, in `bad`) and the
machine-less case must render exactly as before — no placeholder, no empty
heading. All three states enumerated in the design, not discovered in review.

## 6. `docs/context/` is tracked in this repo

The orchestrated-execution skill says to keep `docs/context/execution-state.md`
as a working file. In seal-harness `docs/context/` is **tracked** — overwriting
it destroyed 95 lines of committed history from a prior session. Keep execution
state outside the repo (`<workdir>/tmp/`).
