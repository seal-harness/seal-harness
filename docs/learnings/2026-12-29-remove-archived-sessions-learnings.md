# Learnings — remove the Archived session state (#497, PR #498)

## What the gates caught that a careful read did not

- **A removed filter must be refused, not dropped.** Removing `archived` from
  `SESSION_MANAGE list`/`search` would have returned *every* session to a
  caller who asked for archived only — a silent inversion. The fix is a
  presence check on the raw object (`lookupKey v "archived"`), **not**
  `boolField … == Just True`: `boolField` returns `Nothing` for a non-boolean
  value, so `{"archived":"both"}` or `null` (exactly what a model echoing the
  old enum sends) would slip through. Test the string, boolean, number AND a
  null/non-boolean case.
- **Grep DoDs on comment-drift must be scoped and honest.** `rg -n -i archiv
  frontend/src` can never be empty: file-archive copy (`unusable for archives,
  installers or media`) and `seal.css` comments (frozen file) always match.
  The usable form: `--glob '!**/styles/seal.css'` plus an expected-remainder
  list. The same on the Haskell side: one glob per excluded file
  (`!**/Core/TurnEngine.hs` for the memory-archive lines, `!**/Memory/**`, …).
- **Definition deletion goes last.** Removing `listArchivedSessions` /
  `updateSessionArchived` / `sessionArchivedMarkerPath` before their callers
  would break the build. Reorder: behaviour first (store stops filtering →
  gateway stops calling → opcodes stop calling), definitions last. An unused
  *export* is not a `-Werror` error; an unused *import* is, so every WU must
  prune its own imports.
- **`tsconfig.json` includes all of `src`.** Deleting `core/sessions/archive.ts`
  and dropping `Lists.archivedSessions` breaks `tsc` for `ui/` files, so
  frontend core + UI must be one work unit, not two. And `npm run test --
  --project core` still runs lint and the `ui` project (the script appends
  args) — verify with `npx vitest run --project core` or the whole `npm run
  test`.
- **A test that would go red moves with the change that breaks it.** The
  `ApiSessionsSpec` archived-route tests and `ApiListsSpec`'s two archived
  partition tests asserted the *old* filtering; they belong in the WU that
  changes `listSessions`, not the one that deletes the routes.
- **Unused locals after a pill removal**: deleting the `Archived` pill left
  `Ring` unused (`noUnusedLocals` → `tsc` fail) and `Group`'s `headRef` prop
  with no caller. Delete them with their last user.

## Verifying e2e against a real gateway on darwin

- `SEAL_BIN=$(cabal list-bin exe:seal) npx playwright test <spec>` works inside
  `nix develop`; the shared browser check is `npm run check:browsers`.
- The e2e suite is **disabled in CI** (`gate.yml` `if: false`, "failing
  broadly"), so some specs fail on `main` too. Prove pre-existing by checking
  out the base commit in a **git worktree** (`git worktree add ../main-check
  <base>`) — `git stash -u` + rebuild is slower and leaves `._*` files around.

## Environment gotchas (macOS USB-drive workdir)

- **`._*` AppleDouble files break cabal**: `Multiple cabal files found:
  seal-harness.cabal, ._seal-harness.cabal`, and `._package.cache.lock` makes
  cabal fail mid-build. Delete them before every cabal invocation:
  `find dist-newstyle -name '._*' -delete; find . -maxdepth 3 -name '._*' -delete`.
- The git pack also has `._pack-*.idx` files → `error: non-monotonic index`
  warnings on every git command (noisy, harmless).
- The visual check cannot run on darwin (`e2e/visual/scene.ts` reads
  `reference/${process.platform}`, only `reference/linux` exists; the run also
  aborts on any other Chromium). The `Visual check` job regenerates
  `e2e/visual/differences.md`; the artifact only carried
  `test-results/visual-report`, so this PR added the file to the artifact's
  `path:` for it to be fetchable.

## Pre-existing, not fixed

- `Seal.Command.Model list shows a configured section default` fails on the
  base commit (identical failure; unrelated to this change).
- `10-same-facts` "stopped"/"failed" and most of `03-new-app` count 2 transcript
  rows where main's `TurnWorkRow` now renders 3 (a "Work of the turn" article)
  — failing on main, not caused by this change.
- The rail's 100-row `recentSessions` cap now also covers the formerly-archived
  population (documented in the design as a pre-existing behaviour).
