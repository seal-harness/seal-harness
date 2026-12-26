# Context-window warning — learnings

Feature: warn the person, once per session, when a session's context is near
its model's window; on the web transcript, Signal and Telegram; threshold in
`config.toml` and the settings tab.

## The gates earned their cost, but not by finding bugs

Twenty-plus findings across the design gate, plan gate, and five per-unit
adversarial reviews. Only **two** were genuine defects in the code:

1. The malformed-`[context]` probe scanned **every** top-level table, so a
   `warn_at_percent` in `[attachments]` refused the whole config.
2. A mistyped `[context]` value refused the whole file, discarding every
   other setting.

Everything else was **tests that could not fail**. Eight of them. That ratio
is the finding: on a change this size, the review's value is almost entirely in
refusing to accept a green suite as evidence.

### The eight vacuous tests, and what made each one hollow

| Trapped as | Why it proved nothing |
|---|---|
| "a broker that throws" propagates | `fanOut` catches `SomeException` (`StreamBroker.hs:460-478`). Unreachable. |
| unknown key in `[context]` is ignored | `Toml.table` ignores unknown keys by default — passed with zero implementation. |
| an ordering test | Wrote `statuses shouldSatisfy ("idle" elem)`: membership, not order. |
| a context-warning test | `sdBroker` is `Nothing` in that harness, so no activity was ever delivered. |
| "file unchanged on refusal" | Only 1 of 5 refusal inputs exercised; the other 4 could have written. |
| "PUT returns full settings" | Asserted one field of four. Deleting `defaults`/`bounds` stayed green. |
| a malformed-section test | Used `max_file_mb`, a key the probe never reads. |
| "none on the next turn" (e2e) | `toHaveCount(1)` already held, so it never waited for that turn to end; and the client de-duplicates notices by id, so a second warning showed as the same row. |

**The rule that catches the first seven:** delete the implementation and confirm the
test fails. If it still passes, it is not a test. Every fix in this feature was
verified that way — including inverting the bracket's expected order, removing
the probe's table-name check, and raising the e2e threshold to 100.

The eighth needed a different fix, because deleting the implementation would not
fail it: the duplicate was invisible *in the UI by construction*. The once-only
mark could be removed entirely and the rendered row count stayed at 1, since
`core/stream/reduce.ts:154` drops a notice whose id it already holds and the
gateway reuses `context-warning-<sid>` for every warning of a session. Counting
the frames on the wire is what made it falsifiable — with `when claimed`
relaxed to `when (claimed || True)`, two frames arrive and one row shows.

**The general rule:** when the assertion is about something *not* happening
again, assert on the layer where the repetition would still be visible. A UI
that de-duplicates, coalesces, or keys by a stable id will hide exactly the
repetition you are trying to rule out.

## The `dioptional` trap, and why probing the library beat reading it

`Toml.dioptional` **demotes a type mismatch to "absent"**. Documented at
`Config/Migrate.hs:25` and `:261-262`, but the consequence only becomes obvious
when you try to write a test for a mistyped value.

Three findings, each from running a throwaway `runghc` probe against the real
library rather than reasoning from type signatures:

1. `Toml.tomlTables` is a `PrefixMap Toml.TOML` keyed by `Toml.Key`, not the
   `HashMap Piece` the type name suggests.
2. Its values are bare `PrefixTree`, not `Maybe (PrefixTree …)`.
3. **A dotted key never becomes a table.** `context.warn_at_percent = 60.5`
   lands as a two-piece entry in `tomlPairs`. A probe reading only `tomlTables`
   would have missed that spelling entirely — reopening the exact hole it
   existed to close, through a different door.

`Seal.Config.Security` (`expandDottedKeys`, `hasAKey || hasANode`) had already
solved this problem for its own sections. The precedent was there; it had to be
read, not assumed.

## Ordering in the turn-end bracket is load-bearing, and invisible

Three constraints on where the warning goes, none obvious from the code:

- **Inside** the release action — the only place that runs on the failure path.
- **After** the idle broadcast: a session-scoped `broadcast` calls
  `touchThinking`, which is only safe once `setThinking … False` has cleared
  the session. Move the warning earlier and the sidebar silently resurrects
  "thinking".
- **Before** `tdOnTurnEnd`: that hook is `wakeOnPendingCompletions`, which
  starts a synthetic turn that records an entry immediately. The web notice
  anchors to *the newest entry the client holds when the frame arrives*, so a
  later broadcast renders after the **wrong turn's rows**.

The last one is the kind of bug that survives review: it is correct in
isolation, wrong only in the context of another component's side effect.
`b3fc4bb` pins the pre-existing order first, so a later reorder fails a test
rather than surprising a user.

## A percentage must be computed the way the screen computes it

The design chose `input + output` as the numerator *specifically* so the
warning could never contradict the status bar — then computed the percentage by
flooring while the bar used `Math.round`. At `161000/200000` the bar said 81%
and the notice said 80%; at a threshold of 81 the bar showed 81% with no
warning.

`(2 * used * 100 + window) div (2 * window)` is exact half-up for **any**
window. The simpler `window div 2` variant is off by one on an exact tie with
an odd window — and a custom provider can name any model id.

**When two surfaces show the same number, they must be derived the same way,
and the boundary cases are the test.** `161000`, `169000` and `2000/3000` are
now pinned.

## A malformed value in one section must not take the rest of the file

The feature's own requirement said "matching how an out-of-range `[attachments]`
limit already behaves". `[attachments]` keeps loading and drops the bad value.
The first implementation refused the whole file — so one typo in `[context]`
silently discarded the operator's providers, channels and attachment limits.

The test asserting the `[attachments]` precedent (`FileSpec.hs:569-573`) was
written *in the same feature* and contradicted the `[context]` path ten lines
away. **Two adjacent sections, two different blast radii, both authored here.**

Fix: record malformedness in the config (`cfcMalformed`), let the file load,
and have the resolver warn naming the key. Neither silent (what `dioptional`
alone gives) nor fatal.

## Session mechanics worth keeping

- **`npm --prefix frontend` makes `process.cwd()` the workdir root**, one level
  above the repo. The e2e harness's `WORKSPACE` guess was therefore wrong and
  the gateway served 404 on every page. Set `SEAL_E2E_WORKSPACE=$(pwd)` and
  `SEAL_BIN=…`.
- **`test.setTimeout` does not reach a `beforeAll` hook**; call it inside the
  hook. And it must precede `test.describe.configure`.
- **Nix builds only git-tracked files.** A new `ContextPage.tsx` that is
  untracked makes `frontend` build fail with "Cannot find module", which reads
  like a code error.
- **`Seal.Gateway.Stream`'s WebSocket specs are flaky under full-suite
  parallelism** in this sandbox (handshake 404). Green in isolation, green on a
  clean re-run. Confirm before believing a failure is yours.
- **Large `str.replace` splices are what broke every edit that broke.** Two of
  them silently corrupted a neighbouring function, one of them an unrelated
  existing test. Use `FILE_PATCH` against a precise anchor.

## What was deliberately not fixed

- `compactCount` uses banker's rounding (`round (x*10)`) where the JS
  `Math.round` is half-up: `1050` → `1k` vs `1.1k`. Display-only.
- The `min 100` clamp has no counterpart in `contextText`, so `used > window`
  reads 100% in the warning and 110% in the bar. Only reachable when a response
  pushes usage past the window.
- `[attachments]` has the same `dioptional` hole (`max_file_mb = 1.5` is
  silently dropped). Same class as the bug fixed here, but a different section.
- Under `mode = "none"`, a local same-UID process can `PUT` settings.

All four are recorded in the PR rather than silently left.
