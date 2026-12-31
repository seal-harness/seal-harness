# Non-Nix developer path — Requirements

**Status**: approved (2026-12-27, operator: "defaults" — the five flagged
decisions recorded below were accepted as stated).
**Branch**: `feat/non-nix-developer-path`

## Approval record — operator decisions (2026-12-27)

1. **Setup script scope**: the full build+test toolchain (GHC 9.12, cabal,
   hlint, Node) plus `age`, `ripgrep`, `tmux`, `jq`, `sqlite`, `qrencode`,
   `gh`, `openssh`, `curl`, `rsync`; `ollama`, `agent-browser`, `engram` and
   `codegraph` are opt-in.
2. **Playwright browsers outside Nix**: fall back to Playwright's own browser
   cache when `PLAYWRIGHT_BROWSERS_PATH` is unset, and when browsers are
   missing print `npx playwright install chromium webkit` rather than
   downloading them.
3. **Regression test**: a Haskell spec that reads the Makefile as text asserts
   no recipe outside `shell`, `dist`, `package`, `static` mentions `nix`.
4. **Makefile**: delete the `NIX` variable and the `$(NIX)` prefixes outright —
   no PATH-sniffing wrapper.
5. **Ubuntu scope**: Ubuntu 24.04 LTS only, GHC via GHCup; other distros get a
   "not supported, here is the list" message.
6. **hlint version (2026-12-27, plan-review round 4)**: **no exact pin** — the
   script installs hlint through the platform package manager (`brew install
   hlint` on macOS, `apt-get install -y hlint` on Ubuntu) and accepts whatever
   version it finds, printing a `[note]` when it is not 3.10. The requirements
   ask for the same *commands* on both paths, not the same hlint *version*; an
   exact pin also broke "skips what is already installed" once a fallback was
   taken. Consequence accepted: `make lint` runs 3.11 (macOS) / 3.5 (Ubuntu)
   vs 3.10 in the Nix shell, so a hint 3.10 would not report can appear
   locally.
7. **openssl (2026-12-27, plan-review round 6)**: **keep** — the setup script
   installs `openssl` (`brew install openssl@3` on macOS, `apt-get install -y
   openssl` on Ubuntu), a row beyond decision 1's enumerated list. `TlsCertSpec`
   pends without it; the operator chose the TLS specs to run rather than pend.
   The other rows beyond the list are consequences of the mechanism: `git`
   (`cabal.project`'s `source-repository-package` stanzas) and the GHC build
   deps.
**Scope**: a developer who has not installed Nix can build, test, lint and run
seal-harness from a checkout on macOS or Linux, and a setup script installs the
toolchain that makes that work on macOS and Ubuntu.

> **What this document is.** The operator's review surface: complete
> user-facing behaviour, nothing else. ~2 minutes to review.

## Behaviour

### Two supported ways to work

- **Without Nix.** With the toolchain installed on the machine (GHC 9.12+,
  cabal, hlint, Node 24+ or 26, and the runtime tools listed below), every
  `make` target that builds, tests, lints, runs or develops works directly —
  the build never invokes `nix`.
- **With Nix.** Unchanged. `make shell` enters the dev shell, and every `make`
  target works from inside it. The flake, its binary caches and the Nix-only
  targets (`nix build`, `make dist`, `make package`, `make static`) are as they
  are today.
- `make` does not wrap commands in `nix develop`. A Nix user enters the shell
  once (`make shell`) and runs targets inside it, which is how the `make`
  recipes already behave when they detect a shell.
- The Makefile's Nix-only targets (`dist`, `package`, `static`, `shell`) are
  still allowed to require `nix`; nothing else is.

### The setup script

A script in `scripts/` installs the toolchain a non-Nix developer needs.

- **macOS**: installs through Homebrew.
- **Ubuntu 24.04 LTS**: installs the prebuilt tools through `apt` and the
  Haskell toolchain (GHC 9.12, cabal, hlint) through GHCup.
- It is safe to run more than once, skips what is already installed, and
  reports what it installed, what it skipped, and anything it could not
  install.
- It prints the `PATH` lines the user needs to add (GHCup's bin directory,
  Homebrew's keg-only GHC 9.12, npm's global bin directory), rather than
  editing shell configuration itself.
- It has a `--print` (or `--dry-run`) mode that prints the commands without
  running them.
- On any other platform or distribution it says so and exits without changing
  anything.

### What a non-Nix developer sees

```bash
$ make check          # no nix installed; GHC 9.12, cabal, hlint, node on PATH
... builds, tests, lints, runs the frontend suite ...
```

```bash
$ make e2e            # browser tests; downloads Playwright's browsers if needed
```

```bash
$ ./scripts/setup-dev.sh --print
# prints the Homebrew / apt + GHCup commands it would run
```

### The documented developer workflow

The repository's documentation (README, CONTRIBUTING, AGENTS.md) describes both
paths side by side and no longer says that GHC, cabal and hlint must never be
installed on the host or that everything runs through Nix. The Nix path stays
documented as the reproducible one; the non-Nix path is documented as an
equally supported one, with the prerequisite list in it.

### Helper scripts that mention Nix

- `scripts/setup-walkthrough.sh` runs against a `seal` built by whatever is on
  the machine (cabal on `PATH`, or through `nix develop` if cabal is absent).
- The end-to-end test harness resolves the `cabal` executable from `PATH`
  first; only if it is missing does it fall back to `nix develop`.

## What the user sees

- On a machine with no `nix`: `make build`, `make test`, `make lint`,
  `make check`, `make serve`, `make run`, `make tui`, `make ghci`, `make
  dev-backend`, `make dev-frontend`, `make e2e`, `make coverage`, `make
  hardened`, `make clean` all run the tool on `PATH`.
- Inside `make shell`: the same targets behave the same way.
- A missing required tool fails with that tool's own error (`cabal: command not
  found`); the remedy is the setup script, named in the error-free docs rather
  than in a wrapper.
- The tests that need an external binary keep their existing behaviour when it
  is absent: they report pending with a message naming the binary, they do not
  fail.

## Constraints

- **Never require Nix to build the project.** No `make` build, test, lint or
  run target may invoke `nix`.
- **Nix stays first-class for the people who use it.** `make shell` and the
  Nix-only targets keep working unchanged; the flake is not edited to drop a
  cache, a tool, or a platform.
- **The setup script changes nothing outside the packages it installs.** No
  edits to shell rc files, no changes to `~/.seal`, no installation of a package
  manager.
- **The full gate still means the same thing.** `make check` runs the same
  commands in both paths: build, Haskell tests, hlint, frontend tests, the
  agent-copy and stylesheet checks.
- **No new wrapper program.** `make` stays a thin set of recipes; nothing
  inspects `PATH` to choose a command before running it.
- **No secret or credential in anything the script prints.**

## Out of scope

- **The Nix binary-cache prompt.** Nix asks whether to accept the flake's
  `nixConfig` and defaults to no; the project accepts that as the cost of
  choosing Nix and does not try to work around it (no `--accept-flake-config`
  added to invocations, no docs claiming otherwise beyond what exists).
- **Changing what the Nix dev shell provides**, or how it is built.
- **Docker, `signal-cli`, and any tool the dev shell deliberately omits.**
- **Windows.**
- **Packaging `seal` for users.** The install script and release artifacts are
  unchanged.
- **Rewriting the existing Nix references in historical design documents**
  (`docs/superpowers/...`, handoffs).
- **A container/devcontainer or devbox definition.**

## Done when

1. On a machine with no `nix` on `PATH` and with GHC 9.12, cabal, hlint and
   Node installed, `make check` passes.
2. `make build`, `make test`, `make lint`, `make serve`, `make run` and
   `make clean` invoke no `nix`.
3. Inside `make shell`, `make check` still passes and behaves as before.
4. A test in the Haskell suite asserts that the build/test/lint recipes do not
   depend on Nix, so the regression is caught.
5. `scripts/setup-dev.sh` exists, supports macOS and Ubuntu 24.04, is
   idempotent, prints what it would do under `--print`, and exits without
   changing anything on an unsupported platform.
6. `make e2e` works outside Nix: the browser preflight check no longer fails
   with "enter the Nix shell" when the browsers are absent from Nix.
7. `scripts/setup-walkthrough.sh` and the e2e harness run against a host cabal
   when one is on `PATH`.
8. README, CONTRIBUTING and AGENTS.md document both paths and contain no
   "never install GHC yourself" instruction.

## Notes for the design phase

Facts the design should not have to rediscover — **explicitly not requirements**:

- `Makefile:9` is `NIX := $(if $(IN_NIX_SHELL),,nix develop --command)` and
  every recipe below it is prefixed `$(NIX)`. Inside the shell `IN_NIX_SHELL` is
  set, so the wrapper is already a no-op there — the two modes collapse to the
  same command once the variable is empty.
- `test/Seal/Tools/Exec/HardenedBuildSpec.hs:130` reads the Makefile as text
  and requires the `remote-only-untrusted` lines to contain `cabal build` and
  `cabal test`; it must keep passing whatever the recipe prefix becomes.
- `frontend/e2e/global-setup.ts:28-29` chooses `cabal` when `IN_NIX_SHELL` is
  set and `nix develop --command cabal` otherwise.
  `frontend/e2e/lifecycleGateway.ts:30-33` already tries `cabal` first and
  falls back to nix — the pattern to match.
- `frontend/scripts/check-browsers.mjs:9` exits with "PLAYWRIGHT_BROWSERS_PATH
  is not set; enter the Nix shell". Outside Nix, Playwright's own browser cache
  (`npx playwright install`) is the normal path; the flake sets
  `PLAYWRIGHT_BROWSERS_PATH` and `PLAYWRIGHT_SKIP_BROWSER_DOWNLOAD=1`.
- `scripts/setup-walkthrough.sh:24` is
  `SEAL_HOME="$HOME_DIR" nix develop --command cabal run -v0 seal -- serve`.
- `test/Seal/Channel/CliSpec.hs:208` has a `pendingWith` message that tells the
  developer to run `nix develop --command cabal run seal -- tui`.
- `flake.nix:176` `shell.buildInputs` lists what the dev shell provides. As of
  2026-12-27 Homebrew formulae exist for `ghc@9.12` (keg-only, 9.12.5),
  `cabal-install`, `hlint`, `node` (26.x), `age`, `age-plugin-yubikey`,
  `ripgrep`, `gh`, `tmux`, `jq`, `sqlite`, `qrencode`, `ollama`, `ghcid`,
  `agent-browser`. `codegraph` (a fork, `nix/codegraph.nix`) and `engram`
  (`flake` input, `nix/engram.nix`) have no formula — `codegraph` at least is
  built from a specific GitHub fork; upstream npm has no Haskell grammar.
- Ubuntu 24.04 `apt` has `ripgrep`, `tmux`, `jq`, `sqlite3`, `qrencode`, `age`,
  `openssh-client`, `rsync`, `curl`, `gh` (via GitHub's apt repo, not the
  archive); its `ghc` is 9.4 — too old for GHC2021 + `base >= 4.18` — so the
  Haskell toolchain comes from GHCup (`curl https://get-ghcup.haskell.org`),
  and `hlint` from GHCup's `3rdparty` release channel or `cabal install`.
- Frontend deps require Node `^22.22.2 || ^24.15.0 || >=26.0.0` (jsdom and
  w3c-xmlserializer `engines` in `frontend/package-lock.json`).
- The Haskell build needs a C compiler and GMP/libffi (GHC's own deps); on
  macOS that is Xcode Command Line Tools, which Homebrew installs as needed.
- `git`, `gh` and other `BIN_EXEC` binaries get credentials injected by the
  harness; nothing in the build path needs a credential.
