# Non-Nix developer path — Implementation Plan (rev 13)

**Design**: `docs/superpowers/specs/2026-12-27-non-nix-developer-path-design.md` (rev 32, Design Review Gate PASSED 5/5)
**Requirements** (frozen, operator-approved 2026-12-27):
`docs/superpowers/requirements/2026-12-27-non-nix-developer-path-requirements.md`
**Branch**: `feat/non-nix-developer-path`
**Gate status**: rev 13 — rounds 1–6 of the Plan Review Gate; round 6 completeness findings (WU closes, guards, case details) addressed.

## Round 4 findings → rev 7

| # | Finding | Lens | Change in rev 7 |
|---|---|---|---|
| R4-1 | WU-6 DoD grep `'nix develop --command cabal test'` → nothing contradicts design §9 (CONTRIBUTING's raw-command block *gains* the direct equivalents, so the Nix line stays; `CONTRIBUTING.md:211` matches the grep) | Feasibility | the DoD grep is scoped to the paragraphs the WU rewrites: `grep -in 'nix develop --command cabal test' README.md .agents/agents.md` → nothing (those two are replaced); CONTRIBUTING keeps its Nix block **plus** the direct equivalents, so it is not grepped for that string |
| R4-2 | the `check:browsers` ordering check via a logging `npm` shim proves nothing | Feasibility | replaced by: run `npm --prefix frontend run test:e2e` with `PLAYWRIGHT_BROWSERS_PATH` unset and an empty `HOME` — its output must show `build` then the preflight's missing-browsers message and **no `> playwright test` run banner** (rev 10); and `node -e "console.log(require('./frontend/package.json').scripts['test:e2e'])"` shows `check:browsers` before `playwright test` |
| R4-3 | WU-4 verify (b) was skippable ("needs a Nix shell; if absent skip") | Feasibility | (b) is **mandatory** when a Nix shell is present (the developer verifying runs in one); if not, state `gate.yml:318` is the only other coverage. No "skip with a note" in the DoD: the DoD is runs (a), (c), (d), (e) always, (b) inside the shell |
| R4-4 | WU-1 verify uses `timeout` (GNU only; absent on stock macOS) and writes `/tmp/seal-walk` | Feasibility | use `perl -e 'alarm 5; exec @ARGV'` or background `&` + `sleep 5; kill`; and the step says the script writes `/tmp/seal-walk` and `/tmp/walk-server.log` (pre-existing; the verify removes `/tmp/seal-walk` first) |
| R4-5 | WU-1 has no lasting pin | Feasibility | WU-1 gets a textual pin in `MakefileSpec` — `scripts/setup-walkthrough.sh` contains `command -v cabal` and `nix develop --command cabal` and no bare `nix develop --command cabal run` line without the `$CABAL` variable |
| R4-6 | `SEAL_E2E_WORKSPACE` unset assumption for the runtime probe | Feasibility | Final verification says `cd frontend && env -u SEAL_E2E_WORKSPACE SEAL_BIN= node -e …` (rev 10: `SEAL_E2E_WORKSPACE=` is `""`, and `??` does not fall through on `""`) |
| R4-7 | shim log paths must be interpolated into the generated shims (the script runs some under `env -i`) | Feasibility | WU-5b: the shim generator writes the log path **into** each shim's text (not `"$SHIM_LOG"`) |
| R4-8 | the coreutils shims must exec the real binaries, not just log | Feasibility | WU-5b: those are **pass-through wrappers** — `log; exec <real path> "$@"`, the path resolved with `command -v -p` at generation time (rev 10: never hard-code `/usr/bin`) |
| R4-9 | `cabal test … --match MakefileSpec` is not a cabal flag | CONSTRAINT CORRECTION | `cabal test --test-option=--match=MakefileSpec` |
| R4-10 | WU-4 (d) does not state `browsers.json`'s shape or the assertion; the fake shadows the real package | Feasibility | fake `browsers.json` is `{"browsers":[{"name":"chromium","revision":"1"},{"name":"chromium-headless-shell","revision":"1"},{"name":"webkit","revision":"1"}]}`; (d) asserts the `missing … in <…/.local-browsers>` line names `.local-browsers`; the fake dir is removed with `trap` even on interruption |
| R4-11 | "`make check` inside `make shell`" is interactive | CONSTRAINT CORRECTION | marked a **manual** check (the developer's own shell), not a scripted one |
| H1 | Operator decision 6: **drop the hlint 3.10 pin** | NEW REQUIREMENT → dropped | WU-5b/5c: `brew install hlint` / `apt-get install -y hlint`, probe `command -v hlint`, any version accepted, skew `[note]`; deleted: `cabal update`, `cabal install hlint-3.10`, the install-dir-first probe, the export-order comment, the hlint-failure `[fail]` text and case, the stateful hlint case |

## Round 2 findings → rev 3

| # | Finding | Lens | Change in rev 3 |
|---|---|---|---|
| B1 | Design §7 still mandated the `/tmp` hardening the plan declined | Scope | design rev 28 M8 deletes that paragraph; the plan and design now agree |
| B2 | The rev-2 reorder put pins after the code they pin ("by eye" REDs) | Scope, Feasibility | **RED-first restored**: each pin is written in the WU that makes its edit. WU-2 = `global-setup.ts` pin + edit (one WU); WU-3 = Makefile pin + edit (one WU). No separate spec-only WU, no reordering |
| B3 | `PLAYWRIGHT_BROWSERS_PATH=0` "delegated" — would print `missing … in 0` | Scope, Feasibility, Completeness | design rev 27 M6 re-states the rule: `join(dirname(require.resolve('playwright-core/package.json')), '.local-browsers')`; WU-5 implements it and the verify has a fourth run (`=0`) |
| N1 | `playwright test --list` may not run `globalSetup` | Scope, Feasibility, Completeness | **not used**. The runtime check for the probe is a direct `node` load of the module: `node -e "import('./frontend/e2e/global-setup.ts').then(m => m.default())"` — Node 26 runs `.ts` natively (verified: `node --version` v26.13.1, `import` of a `.ts` module prints `ran function`), and this executes the `spawnSync('cabal', …)` probe; with `cabal` on PATH the run proceeds to `cabal build exe:seal` (slow) — so the probe is checked with a shim `cabal` that prints a bin path and exits 0 |
| N2 | assertion 5's "no other child_process function" clause is unimplementable / beyond decision 3 | Scope, Feasibility | **dropped** in design rev 26 M3 — assertion 5 is two plain pins (no `IN_NIX_SHELL`; the import line names `spawnSync`) |
| N3 | `make tui` in the CliSpec message no longer names a binary | Scope | WU-8: message `make tui (builds the seal binary)` |
| N4 | the setup-script WU is disproportionate as one unit | Scope | **split** into WU-5a (skeleton, CLI, platform detection, output protocol + pins), WU-5b (macOS branch), WU-5c (Ubuntu branch), WU-5d (`--with` extras, closing notes, export block); the docs WU is WU-6 |
| F1 | shim set has no stubs for the probed tools | Feasibility, Completeness | design rev 26 M4: **two categories** — policy shims (log argv) and **stub tools** (present, exit 0, print a version) for `git ghc hlint node age openssl rg tmux jq sqlite3 qrencode gh rsync ssh curl`; negative cases swap a stub for a bad-version one |
| F2 | Ubuntu e2e can't reach `failed 0.` — `curl` fixture emits nothing for `SHASUMS256.txt` | Feasibility | design rev 26 M5: the `curl` fixture is URL-aware (`SHASUMS256.txt` → one line `<hash>  <tarball name>`; tarball → body), `sha256sum`/`shasum` → `<hash>` |
| F3 | hlint-failure `[fail]` text missing; the docs WU's grep couldn't match CONTRIBUTING | Completeness | WU-5b/5c carry the `[fail]` text (fallbacks, "make lint runs that version", "no need to re-run", exit 1) and a failing-`cabal install` case; the docs DoD grep is `grep -in 'install GHC'` and `grep -in 'Everything runs through'` |
| F4 | WU-1's `bash -n` doesn't verify its DoD | Completeness | WU-1 verify: run the script's first 5 lines with a shim `cabal` that logs argv (or `head -5` + a source-the-decision check) — concretely `bash -c '...'` with `command -v` shimmed; stated below |
| F5 | hostile-env case drops the `sh`-log assertion and the curl pin | Completeness | WU-5c case list restores both |
| F6 | Done-when 2's `serve`/`run`/`clean` not exercised; assertion-1 list drops nine targets | Completeness | WU-3 pin's target list gains `run serve tui ghci clean coverage dev-backend dev-frontend e2e`; Final verification runs `make -n serve`, `make -n run`, `make -n clean` with a nix-less PATH |
| F7 | `make -n e2e` can't show `check:browsers` ordering | Completeness | dropped; the shim `npm` log assertion is the one used |
| F8 | WU-5 verify depends on an empty default cache | Feasibility | WU-5's unset-variable run uses `HOME=$(mktemp -d)` (so the cache is empty by construction) |

## Work-unit order

`WU-1 (walkthrough) → WU-2 (global-setup pin + edit) → WU-3 (Makefile pin + edit) → WU-4 (check-browsers + test:e2e) → WU-5a → 5b → 5c → 5d (setup-dev.sh) → WU-6 (docs)`

Numbered: **WU-1** walkthrough · **WU-2** `global-setup.ts` + its pin · **WU-3** Makefile + `MakefileSpec` · **WU-4** `check-browsers.mjs` + `test:e2e` · **WU-5a** setup-dev skeleton/protocol · **WU-5b** macOS branch · **WU-5c** Ubuntu branch · **WU-5d** `--with` + notes + exports · **WU-6** docs.

Each WU: RED test first (where a test applies), GREEN, `make check`, commit. `hlint` must print `No hints`.

## Rollback

Revert the branch as a whole (one PR). WU-2 and WU-3 each carry their own pin, so each is revertible on its own; WU-5a–d revert together (the script and its spec); WU-6 is docs only.

---

## WU-1 — `scripts/setup-walkthrough.sh`

**Files**: `scripts/setup-walkthrough.sh`.

1. `if command -v cabal >/dev/null 2>&1; then CABAL=cabal; else CABAL="nix develop --command cabal"; fi`
   and use `$CABAL run -v0 seal -- serve` (unquoted, constant value).
2. Verify (one deterministic command): `bash -n scripts/setup-walkthrough.sh`,
   then with a shim `cabal` on PATH (logs argv, exits 0) run the script with a
   short timeout and assert the shim `cabal` log contains `run -v0 seal -- serve`:
   ```
   tmp=$(mktemp -d); printf '#!/bin/sh\nprintf "%%s\n" "$*" >> %s/cabal.log\nexit 0\n' "$tmp" > "$tmp/cabal"
   chmod +x "$tmp/cabal"; rm -rf /tmp/seal-walk
   PATH="$tmp:$PATH" bash scripts/setup-walkthrough.sh & pid=$!; sleep 5; kill $pid 2>/dev/null || true
   grep -q 'run -v0 seal -- serve' "$tmp/cabal.log"
   ```
   (no `timeout` — GNU-only, absent on stock macOS; the script writes
   `/tmp/seal-walk` and `/tmp/walk-server.log`, pre-existing, removed first).
   and the fallback branch: with **no** `cabal` on PATH and a shim `nix` that
   logs argv and exits 1, the same run logs `develop --command cabal run -v0
   seal -- serve` (the two-word split is intentional).
3. The lasting pin for this file lives in **WU-2** (where `MakefileSpec` is
   created), not here: it asserts `scripts/setup-walkthrough.sh` contains
   `command -v cabal`, the `nix develop --command cabal` literal, and no bare
   `nix develop --command cabal run` invocation outside the `$CABAL`
   assignment (R4-5).

**DoD**: `bash -n` clean; with `cabal` on PATH the script selects it; the
WU-1 verification log shows `run -v0 seal -- serve`. Close: `make check`,
commit (no RED — the pin lives in WU-2).

---

## WU-2 — `frontend/e2e/global-setup.ts` + its pin

**Files**: `frontend/e2e/global-setup.ts`, `test/Seal/Scripts/MakefileSpec.hs`
(new, this file holds both pins — name kept), `seal-harness.cabal` (test-suite
`other-modules` next to `Seal.Scripts.InstallScriptSpec` ~:868), `test/Main.hs`
(import ~:251, run ~:590).

1. RED: create `test/Seal/Scripts/MakefileSpec.hs` (and its cabal/Main
   wiring); its top-level `describe` text is **`"Seal.Scripts.MakefileSpec"`**
   (so `--test-option=--match=MakefileSpec` selects it — hspec matches the
   describe text, not the module name; rev 10 F5-5), with assertion 5 (the `global-setup.ts` pins: no `IN_NIX_SHELL`; the
   `node:child_process` import line names `spawnSync`) **and the
   `setup-walkthrough.sh` pin from WU-1 step 3** — the walkthrough pin is green
   already (WU-1 landed) and is the lasting guard for it (R4-5). **Read the file via `SourceTree.sourceRootFor
   "Seal.Scripts.MakefileSpec"`** (failing loudly when the tree is absent — NOT
   the fail-soft `readSrc`, which would return `""` and let the "no
   `IN_NIX_SHELL`" pin pass vacuously); the spec asserts the content is
   non-empty AND the import line names `spawnSync`. Run `cabal test --test-option=--match=MakefileSpec`
   → fails (the file has `IN_NIX_SHELL` at lines 28-29 and
   imports only `execFileSync`).
2. GREEN: edit `global-setup.ts`:
   - line 1: `import { execFileSync, spawnSync } from 'node:child_process'`
   - replace lines 27-31 with the `useNix = spawnSync('cabal', ['--version'], …)`
     probe + the `cabal` helper (design §5 snippet);
   - rewrite the comment at 25-26.
3. `make check`, commit.

**DoD**: the pin is green; `grep -n IN_NIX_SHELL frontend/e2e/global-setup.ts` → nothing.

---

## WU-3 — Makefile + `MakefileSpec` assertions 1–4

**Files**: `Makefile`, `test/Seal/Scripts/MakefileSpec.hs` (+ `parseMakefile`
and `MakeTarget`, + the parser unit cases).

1. RED: add assertions 1–4 and the parser to the spec; run → fails
   (`$(NIX)` present in 18 recipes; `NIX :=` at line 9).
2. GREEN: edit `Makefile`:
   - rewrite lines 1-9 (header comment + delete `NIX := …`; lines 7-8 go too);
   - remove `$(NIX) ` from lines 23, 26, 29, 32, 66, 69, 82, 83, 86, 87, 92,
     95, 103, 107, 110, 113, 116, 119 (keep tabs);
   - `shell`'s help text: "Enter an interactive Nix dev shell (then run any other target inside it)";
   - leave `shell`, `dist`, `package`, `static` alone.
3. Spec assertions (as design rev 32 §4): 1 target list includes build, test, lint,
   check, hardened, shell, dist, package, static, frontend-test,
   frontend-install, frontend-build, check-agents, **run, serve, tui, ghci,
   clean, coverage, dev-backend, dev-frontend, e2e**; 2 no `nix`/`$(NIX)`/
   `${NIX}`/`$NIX`/whole-identifier `NIX` in a non-exempt recipe; 3 no
   non-recipe line assigns `NIX` (indented too); 4 substring checks.
4. Verify: `grep -c '\$(NIX)' Makefile` → 0; `grep -in nix Makefile` → only
   the header comment and the four Nix-only targets; `make -n build` → `cabal build all`.
5. `make check`, commit.

**DoD**: spec green; RED demonstrated in step 1.

---

## WU-4 — `frontend/scripts/check-browsers.mjs` + `test:e2e`

**Files**: `frontend/scripts/check-browsers.mjs`, `frontend/package.json`.

Precondition: `make frontend-install`.

1. Resolution (design §6): `PLAYWRIGHT_BROWSERS_PATH === '0'` →
   `join(dirname(require.resolve('playwright-core/package.json')), '.local-browsers')`;
   set otherwise → that path; else `join(cacheDir, 'ms-playwright')` with
   `XDG_CACHE_HOME`/`~/.cache` (linux) or `~/Library/Caches` (darwin); other
   platform → error.
2. Branched hint on failure (unset: `npx playwright install chromium webkit`,
   linux `--with-deps` + sudo note; set: name the dir, unset or install there).
3. `frontend/package.json` `test:e2e`: `npm run build && npm run check:browsers && playwright test`.
4. Verify: `node frontend/scripts/check-browsers.mjs` with
   (a) `HOME=$(mktemp -d)` and the variable unset → missing message + hint;
   (b) the variable set to the Nix shell's browsers → passes — **run inside
       `make shell`** (mandatory when the shell is available; it is the only
       run that exercises the set-and-correct branch locally, `gate.yml:318`
       being the other);
   (c) set to an empty temp dir → set-branch hint;
   (d) set to `0` → resolves to `.local-browsers`: place a fake package at
       **`frontend/scripts/node_modules/playwright-core/`** (the script uses
       `createRequire(import.meta.url)`, anchored at `frontend/scripts/`) with
       `package.json` and a `browsers.json` of shape
       `{"browsers":[{"name":"chromium","revision":"1"},{"name":"chromium-headless-shell","revision":"1"},{"name":"webkit","revision":"1"}]}`;
       assert the `missing … in <…/.local-browsers>` line names
       `.local-browsers`; remove the fake dir with a `trap` even on
       interruption (it shadows the hoisted package for every later run);
   (e) **unset with browsers present in the default cache → exit 0** (rev 6:
       the passing run for the path Done-when 6 / decision 2 name): create a
       temp `HOME` whose `Library/Caches/ms-playwright` (macOS) or
       `.cache/ms-playwright` (linux) contains folders named from the real
       `browsers.json` (`chromium-<rev>`, `chromium_headless_shell-<rev>`,
       `webkit-<rev>`), run with the variable unset → must exit 0. This is
       the run that catches a wrong `cacheDir` or an inverted condition.

**DoD**: the five runs behave as stated — (a), (c), (d), (e) on the host, (b) inside `make shell`. Close: `make check`, commit.

---

## WU-5a — `scripts/setup-dev.sh` skeleton, CLI, platform detection, output

**Files**: `scripts/setup-dev.sh` (new, executable), `test/Seal/Scripts/SetupDevSpec.hs`
(new), `seal-harness.cabal` (`other-modules`), `test/Main.hs` (import + run).

1. RED: `SetupDevSpec.hs` textual pins + the CLI cases. `readSrc` is fail-soft
   (`""` when the file is absent — `InstallScriptSpec.hs:61-67` pattern), so
   **the first pin is anti-vacuity**: the file exists and is non-empty and
   contains a marker line (the `#!/usr/bin/env bash` shebang and the
   `SEAL_SETUP_OS_RELEASE` seam). Without that marker pin the negated pins
   ("no `already on PATH`", "no rc write") pass over `""` and the RED is not
   real. Sandboxed cases `pendingWith` until the script exists; the spec also guards on
a real `bash` with `findExecutable "bash"` + `pendingWith` (design §10).
2. GREEN: skeleton — `set -euo pipefail`, `PATH0="$PATH"`, `--help`, `--print`/`-n`,
   `--with` validation **before** platform detection (unknown → exit 1, names
   the allowed set in stderr, nothing run); `uname -s` + os-release
   (`${SEAL_SETUP_OS_RELEASE:-/etc/os-release}`, parsed with grep/sed, never
   `source`; the header says SEAL_SETUP_OS_RELEASE is a test-only seam); the
   pinned unsupported message (detected value, nothing changed, two URLs),
   exit 1; output to stderr, tags `[skip] [brew] [apt] [ghcup] [node]
   [npm] [with] [note] [fail] [would]`, the counting rule, `found <what> at
   <path>`, summary lines (`Installed N, skipped M, failed K.`; `--print`
   `Dry run — nothing was installed. skipped N.`), the `Failed:` block.
3. Cases: `--help` exits 0 and **logs no command**; **unknown uname → exit 1 and the shim log is empty**
   (Done-when 5's "without changing anything"); **non-24.04 os-release → exit
   1 and the log is empty**; `--with nope` (log empty — also on Ubuntu);
   `--with` parsing: `--with ollama,agent-browser` (comma list), `--with ""`
   (usage error), duplicates trimmed, **leading/trailing whitespace trimmed**;
   stderr-only; **`[skip]` lines never contain "already on PATH" and do contain
   `found <what> at <path>` — with the version**;
   **`--print` summary reads `Dry run — nothing was installed. skipped N.`**.
   Every Ubuntu case runs with `SEAL_SETUP_OS_RELEASE` pointing at a temp file
   with `ID=ubuntu`, `VERSION_ID="24.04"`.
4. `make check`, commit.

**DoD**: pins + CLI cases green.

## WU-5b — macOS branch

**Files**: `scripts/setup-dev.sh`, `SetupDevSpec.hs`.
Steps: **check `brew` exists first** — missing → `[fail] brew  not found —
https://brew.sh`, exit 1 (before any `$(brew --prefix …)` under `set -e`, rev
32 M19); with brew present, `brew --prefix ghc@9.12` prints
`/opt/homebrew/opt/ghc@9.12`; then prepend `$(brew --prefix ghc@9.12)/bin` to
its own PATH (macOS `$HOME/.local/bin` dropped — rev 31 M13); the **brew
install rows of design §8.3** —
`brew install git`, `ghc@9.12`, `cabal-install`, `hlint`, `node`, `age`,
`openssl@3`, `ripgrep`, `tmux`, `jq`, `sqlite`, `qrencode`, `gh` (each emitted
only when its probe misses); probes (keg-only GHC probe, version 9.12.x;
**hlint: `command -v hlint` → `[skip]`, any version accepted**, with a `[note]`
when it is not 3.10); `curl rsync ssh` present; missing `brew` → `[fail] brew
not found — https://brew.sh`, exit 1. **No hlint pin** (operator decision 6):
no `cabal update`/`cabal install hlint-3.10`, no hlint-failure text.
Shim set: **the design §10 table is authoritative** (rev 32 M16–M18) — policy
shims `brew apt-get sudo ghcup npm agent-browser`; fixtures `uname` (per case:
`-s` → `Darwin`/`Linux`, `-m` → its machine) `id` `curl` `shasum` `sha256sum`;
pass-through wrappers `env mktemp grep sed basename dirname head chmod mkdir mv
rm cat ln sh` (`exec <path from command -v -p>`, never `/usr/bin`); stubs `git
ghc hlint cabal node age openssl rg tmux jq sqlite3 qrencode gh rsync ssh tar`
(`tar` is a stub — the fixture tarball body is arbitrary bytes). Log path
interpolated into each shim (some run under `env -i`); `cabal` a stub from the
start. Each case states its `uname` fixture. **Stub versions are fixed**: `node
-v` → `v26.15.1` (inside the lockfile range), `ghc --numeric-version` → `9.12.5`,
`hlint --version` → `HLint v3.11` (or `v3.10` for the no-note case), `cabal
--version` → `cabal-install version 3.16.1.0`. Stubs **do** log their argv (the
"log is empty" assertions rely on it).
Cases: `--print` darwin asserting at least `brew install ghc@9.12` and
`brew install node` appear in the `[would]` lines and **no installer call is
logged**; idempotent second run;
stateful second run; keg-only GHC probe; old GHC (`[note]` +
`[brew] ghc@9.12` step on macOS, not counted skipped); hlint present (3.11 stub → `[skip]` + skew `[note]`; 3.10 stub → `[skip]`, no `[note]`); failing
brew; missing brew; **`--with
agent-browser` darwin: `brew install agent-browser` then `agent-browser
install` logged**; `--with ollama` darwin.
Close: the new cases RED, then `make check`, commit.

## WU-5c — Ubuntu branch

**Files**: `scripts/setup-dev.sh`, `SetupDevSpec.hs`.
Steps: `sudo apt-get update` first; apt step `git curl rsync openssh-client` +
`build-essential libffi-dev libgmp-dev libncurses-dev pkg-config zlib1g-dev`;
GHCup bootstrap only if `~/.ghcup/bin/ghcup` missing — `env -i PATH="$PATH"
HOME="$HOME" curl -q --proto '=https' --tlsv1.2 -sSf https://get-ghcup.haskell.org
| env -i PATH="$PATH" HOME="$HOME" BOOTSTRAP_HASKELL_NONINTERACTIVE=1
BOOTSTRAP_HASKELL_MINIMAL=1 sh`; `ghcup install ghc 9.12.5 --set`; `ghcup
install cabal recommended --set`; `apt-get install -y hlint` (design §8.3 row;
no pin — operator decision 6);
Node via one `env -i PATH="$PATH" HOME="$HOME" curl -q -fsSL --proto '=https'
--tlsv1.2` helper (tarball + `SHASUMS256.txt`), exact two-field match via
`grep`/`sed` (no awk/cut/tr), unpack in `mktemp -d`, move to
`~/.local/lib/node`, symlink into `~/.local/bin`; apt packages age, openssl,
ripgrep, tmux, jq, sqlite3, qrencode, gh; missing `apt-get` → `[fail]`.
`curl` fixture is URL-aware (design rev 26 M5): `SHASUMS256.txt` → one line
`<hash>  <tarball name>`, tarball → body; `sha256sum`/`shasum` → `<hash>`.
Cases (each case states which stubs are absent/present: the **fresh-install**
`--print` case has *no* ghc/cabal — an empty temp HOME for probes, no stubs on
PATH for those two — so the `[ghcup] ghc` / `[ghcup] cabal` lines print; the
idempotent cases have the stubs present so those lines are `[skip]`): `--print` Ubuntu content (apt-get line, GHCup line, the `apt-get install -y hlint` line,
and the `Dry run — nothing was installed. skipped N.` summary); Ubuntu e2e run
(shim `id` → 0, `apt-get` log non-empty, exit 0, summary `Installed N,
skipped M, failed 0.`); hostile env (Ubuntu e2e): `https_proxy` +
`SSL_CERT_FILE` exported, every curl logged with them unset, the `sh` wrapper
log shows the bootstrap arrived; the curl textual pin — every line *of the
script* invoking `curl` carries `env -i` and `-q`, with the two **named**
exempt lines (the apt package list `curl rsync openssh-client`, and the
printed ollama hint `curl -fsSL https://ollama.com/install.sh | sh`);
**`--with agent-browser` Ubuntu: `npm install -g agent-browser` and
`agent-browser install` logged**; **`--with ollama` Ubuntu: `[note]`, no
`[with]` line, summary `skipped` includes it**; **missing `apt-get` → `[fail]
apt-get  not found` and exit 1** (no shim `apt-get` on the sandbox PATH).
Close: cases RED, then `make check`, commit.

## WU-5d — `--with` extras, closing notes, export block

**Files**: `scripts/setup-dev.sh`, `SetupDevSpec.hs`.
`ollama` (macOS `brew install ollama`; Ubuntu `[note]`, counted as skipped);
`agent-browser` (macOS brew + `agent-browser install`; Ubuntu `npm install -g`
+ install); `engram`, `codegraph` (`[note]`); closing notes (ghcid,
age-plugin-yubikey, engram, codegraph, agr, ollama on Ubuntu); export block
from `PATH0` (order-independent since the hlint pin was dropped — no `# keep …
first` comment): macOS `$(brew --prefix ghc@9.12)/bin` only (no `~/.local/bin`
line), Ubuntu `$HOME/.ghcup/bin` then `$HOME/.local/bin`; npm-prefix line only
when it exists, is not on `PATH0`, and is not already listed; printed in
`--print` too.
Cases: `--with ollama` (both platforms), `--with engram` (**`[note]` counts as
one `skipped`**, no `[with]` line — same rule as codegraph/ollama-on-Ubuntu),
`--with nope` empty
log, **the rc-file textual pin** (no line contains `>` or `>>` or `sed -i` or
`tee -a` together with `bashrc`/`zshrc`/`profile`/`bash_profile`) plus the
behavioural one (no rc file in the temp `$HOME` after any run), **nothing
created outside the temp `$HOME`** (design §10 C6 — catches a missed shim),
empty sudo log after any run, `PATH0` snapshot (Ubuntu), `--print` prints the
export block.
Close: cases RED, then `make check`, commit.

---

## WU-6 — Documentation

**Files**: `README.md`, `CONTRIBUTING.md`, `.agents/agents.md` (→ `AGENTS.md`),
`test/Seal/Channel/CliSpec.hs:208`.

Design §9: the four README sites (Prerequisites 214-220, 281-282,
Build-from-source 311-326, Development); the pending-specs paragraph; the
`dev-backend`/`ghcid` annotation; the optional-tools line; CONTRIBUTING accurate
split; agents.md split; the SIGPIPE example (`README.md:390`,
`.agents/agents.md:168` → `cabal test >test.log 2>&1; head -80 test.log`); the
CliSpec message → `make tui (builds the seal binary)`.

**DoD**: `make check` green; `grep -in 'install GHC' README.md CONTRIBUTING.md
.agents/agents.md` → nothing; `grep -in 'Everything runs through' …` → nothing;
`grep -in 'nix develop --command cabal test' README.md .agents/agents.md` →
nothing (**CONTRIBUTING keeps its `nix develop --command …` block and gains
the direct `cabal test` lines beside it**, so it is not grepped for that
string — design §9).

---

## Final verification (after WU-6)

- `make check` with `nix` removed from PATH — Done-when 1/2.
- `make -n serve`, `make -n run`, `make -n clean` with that PATH (Done-when 2).
- `make check` inside `make shell` — Done-when 3 — **manual** (interactive
  `nix develop`); recorded in the PR, not scripted.
- `node frontend/scripts/check-browsers.mjs` (five runs, WU-4) after
  `make frontend-install`.
- **the `global-setup` probe at runtime** — must run with **cwd = `frontend/`**
  (`global-setup.ts:17` computes `workspace = join(process.cwd(), '..')`), with
  `frontend/dist/index.html` existing (run `npm run build` first) and
  `SEAL_BIN` **unset** (`:22-25` returns before the probe if it is set). A
  shim `cabal` on PATH logs argv, exits 0, and for `list-bin` prints an
  existing file path:
  ```
  cd frontend && env -u SEAL_E2E_WORKSPACE SEAL_BIN= node -e "import('./e2e/global-setup.ts').then(m => m.default())"
  ```
  (Node 26 runs `.ts` natively; `node --version` here is v26.13.1; also
  `env -u SEAL_E2E_WORKSPACE` — an empty `SEAL_E2E_WORKSPACE=` would NOT fall
  through `??` at `:17`, it needs to be unset; `SEAL_BIN=` is fine, `:22` uses
  truthiness.) The shim
  log must show `build exe:seal` and `list-bin exe:seal` and must NOT be the
  `nix develop --command cabal` form — that is the probe choosing `cabal`. (If
  the shim's `list-bin` path does not exist the run exits 1 at `:34` after the
  log lines, which is acceptable: assert on the log.)
- `check:browsers` ordering (R4-2): `node -e "console.log(require('./frontend/package.json').scripts['test:e2e'])"`
  prints `npm run build && npm run check:browsers && playwright test`; and a
  real `npm --prefix frontend run test:e2e` with `PLAYWRIGHT_BROWSERS_PATH`
  unset and an empty `HOME` shows the build output, then the preflight's
  missing-browsers message, and **no `> playwright test` run banner** (npm
  echoes the script text itself, so a bare "no `playwright test`" is false by
  construction — rev 10 F5-3; assert on the absence of the run banner or on
  the preflight's non-zero exit).
- `./scripts/setup-dev.sh --print`; `bash -n` both scripts.
- `git add` the new files (`scripts/setup-dev.sh`, the two specs) before the
  Nix check runs (projectSrc copies the git tree).
- NOT run here (named in the PR): real `brew install`, real `npx playwright
  install`, real Ubuntu 24.04 run.
- **The PR body also names** (design C5, C7): the three tool-table rows that
  exceed decision 1's frozen list — `git` and the GHC build deps as
  consequences of the mechanism, `openssl` per **operator decision 7** (kept so
  `TlsCertSpec` runs rather than pends);
  the Ubuntu `sshd`-pending residual (`test/Seal/TestHelpers/ApiTestHarness.hs:483`);
  the x86_64-darwin `PLAYWRIGHT_BROWSERS_PATH` gate; the Ubuntu Node tarball
  channel; the `test:e2e` preflight inside `make shell`.

## Risks / notes

- `frontend/tsconfig.json` includes only `src` → `e2e/` not type-checked
  (PRE-EXISTING issue).
- New files must be `git add`ed before the Nix check sees them.
- Test-time: ~25 short `bash` invocations, sub-second.
