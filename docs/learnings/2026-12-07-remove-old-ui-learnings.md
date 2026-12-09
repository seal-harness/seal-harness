# Removing the old web UI — learnings

**Date:** 2026-12-07
**Issue:** #422 · **PR:** #423

## What went well

**Reachability analysis beat reading imports by hand.** Walking the import
graph from both entry points across all 590 source files turned "the two apps
feel separate" into a number: the new app reaches *zero* files in the old
trees, and none of the 127 `core/` modules it uses is reachable only from the
old app. That is what justified deleting 47,900 lines in one go.

**Deleting and letting the toolchain object finds leaks no grep finds.** Vite
fails loudly on a missing import, `tsc` on a missing module, and the oxlint
self-test on a rule that stopped firing. The `frontend/assets/` directory
(1.7 MB, six files) surfaced only by asking "what else did the old app
reference?" after every other scan had come back empty.

## What the review gate actually caught

All three findings were real; two would have broken `npm test`.

1. **`no-restricted-imports` matches specifiers, not files.** The draft plan
   said to "shrink the deny-list to modules that survive" after deleting
   `components/`, `hooks/`, `lib/`. That was unnecessary *and* harmful:
   dropping `react-dom` / `react-dom/**` silences
   `lint-fixtures/src/core/purity.ts:2`, because the config lists `'react'` and
   `'react-dom'` separately and `'react'` does not match `react-dom/client`.
   The self-test would then fail `npm test`.
   **Generalises to:** when a lint rule names paths, check whether it matches
   path *strings* or the filesystem before changing it after a deletion.

2. **`AGENTS.md` is a symlink.** `.agents/agents.md` is the real file;
   `AGENTS.md → .agents/agents.md`. Patching the symlink replaced it with a
   regular file and silently deleted the link (caught in `git diff`, restored
   with `git checkout`). **Always `ls -la` a doc before patching it.**

3. **`AGENTS.md` claimed the frontend used Tailwind.** `App.css` held the only
   `@tailwind` directives, so deleting it removed Tailwind from the project —
   while the guide still described the toolchain. A stale guide is worse than
   stale code: every agent loads it.

Also found: a Haskell comment pointing at `frontend/src/types/stream.ts` (now
deleted) and naming a `ServerEvent` type that no longer exists anywhere; and
`gate.yml` still describing "core, ui and old" unit groups.

## What I got wrong before review

- **`.json-tree` was not a leak.** I first called it a style dependency that
  had to be moved into `app.css`. It was defined only in `App.css`, which the
  new app never imports — so the class matched nothing *before* the deletion
  too, and porting it would have referenced three `design-tokens.css`
  variables that don't exist in the new app's stylesheets. Checking "is this
  class live today?" would have saved the detour.
- **A boot test that would never run.** Reflex TDD added
  `src/boot.test.ts`, which matches no vitest project's include globs. The same
  class of creep I had just withdrawn from another unit.

## Process notes

- The review gate stalled twice (three reviewers timed out, then three
  narrowed retries). Narrowing each reviewer to **one bounded question with
  grep evidence** is what made the second round land. The first round's prompts
  were multi-part audits.
- An e2e failure comparison must strip timing suffixes (` (1.2s)`) before
  diffing, or every line looks different.
- `nix develop --command` does not inherit exported env in the way expected:
  run `export SEAL_HOME=…` *inside* the same `bash -c`.
- `git stash` around a branch switch is the reliable way to compare a branch
  against `main` — and remember to `npm run build` again afterwards, because
  `frontend/dist` is gitignored and a baseline run leaves the *old* bundle in
  place. That one nearly produced a false "it works" claim.
- The 20 e2e failures on this branch are pre-existing on `main` (21 there).
  Before claiming a green suite, compare against `main` rather than asserting.
