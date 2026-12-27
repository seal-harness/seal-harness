# Non-Nix developer path — Implementation Plan

**Design**: `docs/superpowers/specs/2026-12-27-non-nix-developer-path-design.md` (rev 25, Design Review Gate **PASSED 5/5**)
**Requirements** (frozen, operator-approved 2026-12-27):
`docs/superpowers/requirements/2026-12-27-non-nix-developer-path-requirements.md`
**Branch**: `feat/non-nix-developer-path`
**Gate status**: rev 2 — round 1 of the Plan Review Gate returned FAIL on all three lenses; every blocking finding is addressed below (see "Round 1 findings → rev 2").

## Round 1 findings → rev 2

| # | Finding | Lens | Change in rev 2 |
|---|---|---|---|
| 1 | WU-5's `mktemp -d` / `/tmp` hardening is not in the frozen baseline (default DECLINE) and its `trap … EXIT` replaces the server-kill trap at `setup-walkthrough.sh:27` | Scope, Feasibility, Completeness | **removed from WU-5**; filed as a separate issue. WU-5 is the cabal-on-PATH change only (plus `bash -n`) |
| 2 | WU-2's assertion 5 is red when written — `global-setup.ts` still has `IN_NIX_SHELL` and WU-3 comes later | Feasibility | **order changed**: WU-2 now moves `global-setup.ts` first (WU-2 = global-setup + its pin; WU-3 = Makefile + MakefileSpec). New order: `WU-1 (walkthrough) → WU-2 (global-setup) → WU-3 (Makefile) → WU-4 (MakefileSpec) → WU-5 (check-browsers) → WU-6 (setup-dev.sh + spec) → WU-7 (docs)` |
| 3 | The sandbox has no `env` shim, but the bootstrap runs `env -i … curl … \| env -i … sh` | Feasibility | design rev 25 M1 adds `env` (plus `dirname`, `head`, `chmod`) to the shim set; WU-6 lists them |
| 4 | WU-6's macOS branch omits `cabal update` before `cabal install hlint-3.10` | Completeness | WU-6 macOS: `cabal update` runs before the hlint step |
| 5 | WU-7 drops the SIGPIPE example rewrite | Completeness | WU-7: `README.md:390` and `.agents/agents.md:168` become `cabal test >test.log 2>&1; head -80 test.log` (Nix variant in the sentence) |
| 6 | `SetupDevSpec`'s case list omits design-pinned cases | Completeness | WU-6 case list now names: missing `brew` (darwin `[fail] brew … https://brew.sh`, exit 1), missing `apt-get` (Ubuntu), the Ubuntu `--print` content assertions (apt-get line, GHCup line, `cabal install hlint-3.10` line), and the Ubuntu e2e assertions (shim `apt-get` log non-empty, exit 0, summary `Installed N, skipped M, failed 0.`) |
| 7 | No rollback statement | Completeness | "Rollback" section added: revert the branch as a whole; WU-3 (Makefile) and WU-4 (MakefileSpec) revert together or the pin fails |
| 8 | Done-when 6/7 have no runtime verification | Completeness, Scope | the Final verification gains: `npm run test:e2e -- --list` (or `npx playwright test --list`) **outside Nix** with `cabal` on PATH, which exercises `global-setup.ts`'s probe; and `npm run test:e2e -- --list`-style check that `check:browsers` is invoked before `playwright test` (a shim `npx`/`npm` log or a `make -n e2e` reading). `bash -n` stays for WU-1 |
| 9 | `nodeImportCovers` is more mechanism than needed | Scope | design rev 25 M2: direct textual pin on the import line; WU-4 drops the analyzer and its unit cases |
| 10 | WU-1 leaves the stale comment at `Makefile:7-8`; its case-sensitive grep misses "Nix" | Feasibility | the Makefile WU (now WU-3) rewrites lines 1-9 (header comment + the `NIX` definition) and its verification is `grep -in nix Makefile` (case-insensitive) showing only the four Nix-only targets |
| 11 | WU-4's verify presumes `frontend/node_modules`; `PLAYWRIGHT_BROWSERS_PATH=0` branch untested | Feasibility, Completeness | `make frontend-install` is stated as a precondition of that verify; the `=0` branch is dropped from the script (Playwright owns `0`; comment it) or given a fourth verify run — chosen: **handle `0` by delegating to Playwright's rule and note it is untested here** |
| 12 | WU-6's RED step needs a fail-soft script read | Feasibility | `readSrc` returns `""` when `scripts/setup-dev.sh` is absent (the `InstallScriptSpec.hs:61-67` pattern); the sandboxed cases are `pendingWith` until slice 1 exists |
| minor | `--with nope` must name the allowed set in stderr; the export-block comment differs between the macOS and Ubuntu samples | Completeness | WU-6 step 1 says "names the allowed set in stderr"; the comment line is `# keep <dir> first — it holds hlint 3.10` on each platform (macOS `~/.local/bin`, Ubuntu `~/.ghcup/bin`) |
| minor | new files must be `git add`ed before the Nix check sees them | Completeness | noted in Final verification |
| PRE-EXISTING | `frontend/e2e/visual/{setup,report}.ts` and `differences.md` say "inside the Nix shell"; `e2e/` is not type-checked | Completeness | filed as issues, not fixed here |

## Work-unit order

`WU-1 (walkthrough) → WU-2 (global-setup) → WU-3 (Makefile) → WU-4 (MakefileSpec) → WU-5 (check-browsers) → WU-6 (setup-dev.sh + spec) → WU-7 (docs)`

Each WU: RED test first, GREEN, `make check` (build + Haskell tests + hlint +
frontend tests + check-agents), commit. `hlint` must print `No hints`.

| WU | What | Design § |
|---|---|---|
| 1 | `scripts/setup-walkthrough.sh`: cabal on PATH else nix | §7 |
| 2 | `frontend/e2e/global-setup.ts`: probe `cabal`, fall back to nix | §5 |
| 3 | Makefile: delete `NIX` and the 18 `$(NIX)` prefixes | §3 |
| 4 | `MakefileSpec.hs` — pins the Makefile and `global-setup.ts` | §4 |
| 5 | `check-browsers.mjs` + `test:e2e` runs it | §6 |
| 6 | `scripts/setup-dev.sh` (new) + `SetupDevSpec.hs` | §8, §10.2 |
| 7 | Docs: README, CONTRIBUTING, AGENTS.md, CliSpec message | §9 |

## Rollback

Revert the branch as a whole (it is one PR). Within it, WU-3 (Makefile) and
WU-4 (MakefileSpec) revert together: reverting WU-3 alone leaves `MakefileSpec`
red because assertion 2/3 would see `$(NIX)`. Every other WU is independently
revertible; WU-7 is docs only.

---

## WU-1 — `scripts/setup-walkthrough.sh`

**Files**: `scripts/setup-walkthrough.sh`.

1. `if command -v cabal >/dev/null 2>&1; then CABAL=cabal; else CABAL="nix develop --command cabal"; fi`
   and use `$CABAL run -v0 seal -- serve` (unquoted, constant value).
2. Verify: `bash -n scripts/setup-walkthrough.sh`.

**DoD**: `bash -n` clean; the cabal-on-PATH case is used when `cabal` exists.
(The `/tmp` path hardening is out of scope — separate issue.)

---

## WU-2 — `frontend/e2e/global-setup.ts`

**Files**: `frontend/e2e/global-setup.ts`.

1. RED: WU-4's textual pin (written there) fails on `IN_NIX_SHELL`; but this
   WU comes first, so the RED is "the file still contains `IN_NIX_SHELL` and
   does not import `spawnSync`" — checked by eye or by a one-off grep.
2. GREEN:
   - line 1: `import { execFileSync, spawnSync } from 'node:child_process'`
   - replace lines 27-31:
     ```ts
     const useNix = spawnSync('cabal', ['--version'], { cwd: workspace, stdio: 'ignore' }).status !== 0
     const cabal = (args: string[], output: 'pipe' | 'inherit') => execFileSync(
       useNix ? 'nix' : 'cabal',
       useNix ? ['develop', '--command', 'cabal', ...args] : args,
       { cwd: workspace, encoding: 'utf8', stdio: ['ignore', output, 'inherit'] },
     )
     ```
   - update the comment at line 25/26 to say the probe prefers `cabal` on PATH,
     falls back to `nix develop`.
3. Verify: `grep -n IN_NIX_SHELL frontend/e2e/global-setup.ts` → nothing.

**DoD**: the file has no `IN_NIX_SHELL`, imports `spawnSync`, calls no other
`node:child_process` function; WU-4's pin is green.

---

## WU-3 — Makefile: remove the Nix wrapper

**Files**: `Makefile`.

1. RED: `MakefileSpec` (WU-4) fails on today's file — or by inspection,
   `grep -n '\$(NIX)' Makefile` → 18 lines.
2. GREEN:
   - Delete lines 1-9 (the header comment and `NIX := …`) and write the new
     header: recipes run the tools on your `PATH`; install them
     (`./scripts/setup-dev.sh`) or run `make shell` for the Nix dev shell.
     **Lines 7-8 are removed too** (they describe the deleted variable).
   - Remove the `$(NIX) ` prefix from the 18 recipe lines (23, 26, 29, 32,
     66, 69, 82, 83, 86, 87, 92, 95, 103, 107, 110, 113, 116, 119). Keep tabs.
   - `shell`'s help: "Enter an interactive Nix dev shell (then run any other target inside it)".
   - Leave `shell`, `dist`, `package`, `static` recipes alone.
3. Verify: `grep -c '\$(NIX)' Makefile` → 0; `grep -in nix Makefile` shows only
   the comment header and lines with `shell`/`dist`/`package`/`static`.
   `make -n build` prints `cabal build all`, no `nix`. `HardenedBuildSpec` still
   passes.

**DoD**: `make build` / `make test` run `cabal` directly; `make check` green.

---

## WU-4 — `test/Seal/Scripts/MakefileSpec.hs`

**Files**: `test/Seal/Scripts/MakefileSpec.hs` (new), `seal-harness.cabal`
(test-suite `other-modules`, next to `Seal.Scripts.InstallScriptSpec` ~:868),
`test/Main.hs` (import ~:251, run ~:590).

Exports for unit cases: `parseMakefile`, `MakeTarget(..)`.

```haskell
data MakeTarget = MakeTarget
  { mtName    :: Text
  , mtPrereqs :: [Text]
  , mtRecipe  :: [Text] }
parseMakefile :: Text -> [MakeTarget]
```

Parser rules (§4): header (non-tab, first `:` present, pre-colon non-empty, no
whitespace, no `=`, not starting `.`); prereqs (after `:`, cut at `##`, split);
recipe (tab-indented lines, continuation while previous ends `\`; strip tab and
trailing space). No regex package — plain `Text` scans.

Assertions (real Makefile via `SourceTree.sourceRootFor "Seal.Scripts.MakefileSpec"`):
1. `map mtName` contains build, test, lint, check, hardened, shell, dist,
   package, static, frontend-test, frontend-install, frontend-build, check-agents.
2. For every non-exempt target (shell, dist, package, static), no recipe line
   contains `nix`, `$(NIX)`, `${NIX}`, `$NIX`, or `NIX` as a whole identifier.
3. No non-recipe line assigns `NIX` (indented `  NIX := …` caught).
4. build → contains `cabal build`; test → `cabal test`; lint → `hlint`;
   check prereqs ⊇ {build, test, lint, frontend-test, check-agents}.
5. `frontend/e2e/global-setup.ts`: no `IN_NIX_SHELL`; the `node:child_process`
   import line names `spawnSync`; the file calls no other child_process
   function (`execFileSync`, `spawnSync` only).

Unit cases (inline strings): parser shapes; indented `  NIX := x` → assertion 3
fails.

**DoD**: spec green; fails (RED) if a `$(NIX)` prefix or `nix` line is re-added.

---

## WU-5 — `frontend/scripts/check-browsers.mjs` + `test:e2e`

**Files**: `frontend/scripts/check-browsers.mjs`, `frontend/package.json`.

Precondition for the verify step: `make frontend-install` (there is no
`frontend/node_modules` in a fresh tree; the script does
`require.resolve('playwright-core/package.json')`).

1. Resolution (mirrors `playwright-core/lib/server/registry/index.js:325-345`):
   - `PLAYWRIGHT_BROWSERS_PATH` set (any value) → that path; the `0` special
     case (playwright-core's own `.local-browsers`) is **delegated to
     Playwright's own lookup** — a comment notes it is untested here;
   - else `join(cacheDir, 'ms-playwright')`, `cacheDir` =
     `process.env.XDG_CACHE_HOME || join(os.homedir(), '.cache')` (linux),
     `join(os.homedir(), 'Library', 'Caches')` (darwin); other platform → error.
2. On failure: `missing <folder> in <dir>` lines then a branched hint with the
   command alone on its own line (unset: `npx playwright install chromium
   webkit`; linux: `--with-deps` + a note it uses `sudo apt-get`; set: name the
   dir, unset or install there).
3. `frontend/package.json` `test:e2e`:
   `npm run build && npm run check:browsers && playwright test`.
4. Verify: `node frontend/scripts/check-browsers.mjs` with the variable unset
   (prints the missing message + hint), with it set to the Nix shell's browsers
   (passes), and set to an empty temp dir (set-branch hint).

**DoD**: the three runs behave as stated.

---

## WU-6 — `scripts/setup-dev.sh` + `test/Seal/Scripts/SetupDevSpec.hs`

**Files**: `scripts/setup-dev.sh` (new, executable), `test/Seal/Scripts/SetupDevSpec.hs`
(new), `seal-harness.cabal` (`other-modules`), `test/Main.hs` (import + run).

Order: write the spec's textual pins (fail-soft `readSrc`, returning `""` when
the script is absent — the `InstallScriptSpec.hs:61-67` pattern; sandboxed
cases `pendingWith` until slice 1 exists) RED first, then the script in slices:

1. **Skeleton**: `set -euo pipefail`, `PATH0="$PATH"`, `--help`, `--print`/`-n`,
   `--with`, argument validation **before** platform detection (unknown name →
   exit 1, **names the allowed set in stderr**, nothing run), `PATH0` snapshot.
2. **Platform detection**: `uname -s`; on Linux parse
   `${SEAL_SETUP_OS_RELEASE:-/etc/os-release}` with `grep`/`sed`, never
   `source`; require `ID=ubuntu` and `VERSION_ID` `24.04*`; else the pinned
   unsupported message, exit 1.
3. **Output**: report to **stderr**, colour on stderr tty; stdout unused. Tags
   `[skip] [brew] [apt] [ghcup] [cabal] [node] [npm] [with] [note] [fail] [would]`.
   One line per step; `[note]` is an annotation (printed before its step) and
   never counts — except a `--with` answered by a `[note]` counts as one
   `skipped`. `[with]` replaces the mechanism tag. Skip reason `found <what> at
   <path>`. Summary `Installed N, skipped M, failed K.`; `--print` summary
   `Dry run — nothing was installed. skipped N.`; on failure a `Failed:` block;
   step output streamed to stderr.
4. **Step runner**: stream output to stderr, count installed/skipped/failed,
   continue on failure; missing `brew` on darwin → `[fail] brew  not found —
   https://brew.sh`, exit 1; missing `apt-get` on Ubuntu → `[fail] apt-get …`.
5. **macOS branch**: prepend `$(brew --prefix ghc@9.12)/bin` and
   `$HOME/.local/bin` to its own PATH **before the hlint step**; **`cabal
   update` runs before `cabal install hlint-3.10`** (rev-2 finding B2); tool
   table probes as design §8.3 (keg-only GHC probe; hlint 3.10.x at
   `$HOME/.local/bin/hlint` first, else `command -v hlint`; anything else →
   `cabal install hlint-3.10 --installdir="$HOME/.local/bin"
   --install-method=copy --overwrite-policy=always`); curl/rsync/ssh present.
6. **Ubuntu branch**: `sudo apt-get update` **first**; apt step `git curl rsync
   openssh-client` + build deps; GHCup bootstrap only if `~/.ghcup/bin/ghcup`
   missing — `env -i PATH="$PATH" HOME="$HOME" curl -q --proto '=https'
   --tlsv1.2 -sSf https://get-ghcup.haskell.org | env -i PATH="$PATH"
   HOME="$HOME" BOOTSTRAP_HASKELL_NONINTERACTIVE=1 BOOTSTRAP_HASKELL_MINIMAL=1 sh`;
   `ghcup install ghc 9.12.5 --set`; `ghcup install cabal recommended --set`;
   `cabal update`; `cabal install hlint-3.10 --installdir="$HOME/.ghcup/bin"
   --install-method=copy --overwrite-policy=always`; Node via one `env -i
   PATH="$PATH" HOME="$HOME" curl -q -fsSL --proto '=https' --tlsv1.2` helper
   (tarball + `SHASUMS256.txt`), exact two-field match via `grep`/`sed`, unpack
   into `mktemp -d`, move to `~/.local/lib/node`, symlink into `~/.local/bin`;
   apt packages age, openssl, ripgrep, tmux, jq, sqlite3, qrencode, gh; then
   the same probes.
7. **`--with` extras**: `ollama` (macOS `brew install ollama`; Ubuntu `[note]`
   counting as skipped), `agent-browser` (macOS `brew install agent-browser` +
   `agent-browser install`; Ubuntu `npm install -g agent-browser` + install),
   `engram`, `codegraph` (`[note]`).
8. **Export block** (stderr), from `PATH0`, order-sensitive: macOS `~/.local/bin`
   then `$(brew --prefix ghc@9.12)/bin`; Ubuntu `~/.ghcup/bin` then
   `~/.local/bin`; comment line `# keep <dir> first — it holds hlint 3.10`
   (macOS `~/.local/bin`, Ubuntu `~/.ghcup/bin`); npm-prefix line only when its
   dir exists, is not on `PATH0`, and is not already listed. Printed in
   `--print` too.
9. **Closing notes**: optional tools not installed (ghcid, age-plugin-yubikey,
   engram, codegraph, agr, ollama on Ubuntu).

`SetupDevSpec.hs`: textual pins + sandboxed runs. **Shim set** (PATH = shim dir
alone): `uname brew apt-get id cabal curl node ghcup npm sudo tar shasum
sha256sum env mktemp grep sed basename dirname head chmod mkdir mv rm cat ln`
+ `sh` wrapper (log then `exec /bin/sh "$@"`); shim `sudo` logs + exits 1
unconditionally; shim `id` → 0 on the Ubuntu e2e sandbox. Cases: `--help`;
unknown uname; stderr-only; skip wording; `--print` darwin; second run
idempotent; stateful second run; keg-only GHC probe; old GHC; hlint wrong
version; `PATH0` snapshot (Ubuntu); failing brew; `--with ollama` darwin;
`--with ollama` Ubuntu (note + skipped count, no `[with]` line, summary
`skipped` includes it); `--with nope` (exit 1, allowed set in stderr, log
empty, also Ubuntu); `--with engram`; **missing `brew` (darwin) → `[fail]`,
exit 1**; **missing `apt-get` (Ubuntu) → `[fail]`, exit 1**; **Ubuntu `--print`
content**: apt-get line, GHCup line, `cabal install hlint-3.10` line; **Ubuntu
e2e run**: shim `apt-get` log non-empty, exit 0, summary `Installed N, skipped
M, failed 0.`; no rc file + empty sudo log after any run; hostile env (Ubuntu
e2e) unset for every curl; non-24.04 os-release. Specs needing `bash` guard with
`findExecutable "bash"` + `pendingWith`.

**DoD**: `make test` green, `bash -n scripts/setup-dev.sh`,
`./scripts/setup-dev.sh --print` shows the darwin plan, `make lint` clean.

---

## WU-7 — Documentation

**Files**: `README.md`, `CONTRIBUTING.md`, `.agents/agents.md` (→ `AGENTS.md`),
`test/Seal/Channel/CliSpec.hs:208`.

Per design §9: the four README sites (Prerequisites 214-220, 281-282,
Build-from-source 311-326, Development); the pending-specs paragraph; the
`dev-backend`/`ghcid` annotation; the optional-tools line; CONTRIBUTING's
accurate split; agents.md short split; CliSpec message → `make tui`.
**Also the SIGPIPE example**: `README.md:390` and `.agents/agents.md:168`
`nix develop --command cabal test >test.log 2>&1; head -80 test.log` →
`cabal test >test.log 2>&1; head -80 test.log` (Nix variant in the sentence).

**DoD**: `make check` green; `grep -n 'never install GHC' README.md
CONTRIBUTING.md .agents/agents.md` → nothing; `grep -n 'nix develop --command
cabal test' README.md .agents/agents.md` → nothing.

---

## Final verification (after WU-7)

- `make check` with `nix` removed from `PATH` (shim) — Done-when 1/2.
- `make check` inside `make shell` — Done-when 3.
- `node frontend/scripts/check-browsers.mjs` (unset / set / set-to-empty) after
  `make frontend-install`.
- **`npm --prefix frontend run test:e2e -- --list` outside Nix with `cabal` on
  PATH** — exercises `global-setup.ts`'s `spawnSync('cabal', …)` probe (Done-when
  7); and a shim `npm`/`npx` log (or `make -n e2e`) showing `check:browsers`
  runs before `playwright test` (Done-when 6).
- `./scripts/setup-dev.sh --print`; `bash -n` on both scripts.
- **`git add` the new files** (`scripts/setup-dev.sh`, the two specs) before
  the Nix check runs — `projectSrc` copies the git tree.
- NOT run here (named in the PR): real `brew install`, real
  `npx playwright install`, real `cabal install hlint-3.10`, real Ubuntu 24.04 run.

## Risks / notes

- `frontend/tsconfig.json` only includes `src`, so `e2e/` is not type-checked —
  WU-4's textual pin is the guard; PRE-EXISTING issue to file.
- Test-time: the new specs are ~20 short `bash` invocations, sub-second.
- `seal-harness.cabal` + `test/Main.hs` are merge hotspots — edits minimal.
