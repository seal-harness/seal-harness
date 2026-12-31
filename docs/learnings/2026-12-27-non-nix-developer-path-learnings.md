# Non-Nix developer path — Learnings

**Branch** `feat/non-nix-developer-path` · **Date** 2026-12-27
· Requirements `docs/superpowers/requirements/2026-12-27-non-nix-developer-path-requirements.md`
· Plan `docs/superpowers/plans/2026-12-27-non-nix-developer-path-plan.md` (rev 13)

Make the build work without Nix and add `scripts/setup-dev.sh` to install the
toolchain on macOS and Ubuntu 24.04.

## 1. Adversarial review caught the things a green build could not

`make check` was green on WU-5d, and the reviewer still returned **FAIL** on
three concrete defects that no test had covered:

- **A URL that 404s.** `with_engram_url` printed
  `https://github.com/mightybyte/engram`, but the repo pins
  `github:equitek/engram` (`flake.nix:37`) and `nix/engram.nix:53` names it.
  The pattern: a URL that only ever appears *in prose or an echo path* gets
  no coverage. Cross-check URL literals against `flake.nix` / `nix/*.nix`.
- **A duplicated `[note]`.** The Ubuntu branch printed an ollama `[note]` from
  `with_ollama`, and `closing_notes` printed another for the same tool because
  it did not check `with_requested`.
- **Two bolded cases were missing.** The plan said a `--with` request
  answered by a `[note]` must count as `skipped`, and nothing outside the
  temp HOME may be created — neither was asserted. The counter assertion was
  only named in a test *title*.

Lesson: when the plan bolds a DoD clause, grep the spec for an assertion that
reads the *output* for it, not just one that reads a *string*.

## 2. The shim table is a contract, not a fixture detail

`SetupDevSpec` runs the script with `PATH = the shim dir alone`. Three traps
showed up only by running it:

- **A shim that prints to stdout breaks the run invariants.** The `tar` stub
  printed a version (`bsdtar 3.5.3`) and the "stdout is empty" invariant
  failed. A stub for an unpacking tool must be silent (`tarStub` logs argv,
  exits 0, prints nothing).
- **A curl fixture must be executable shell.** The GHCup bootstrap is
  `curl … | sh`; the fixture's body was `fixture body` and `sh` ran it as a
  command (`fixture: command not found`). Make the fixture body `# …`.
- **A policy shim that answers a probe is no longer "missing".** Adding
  `agent-browser` to the policy shims made the probe *hit* and the
  `--with agent-browser` case asserted nothing was logged. The fix was the
  stateful rule: the brew/npm shim writes the stub into the shim dir on a
  successful install, so run 1 installs and run 2 sees it.

## 3. The sandbox needs "nothing escaped" and a PATH0 check

- Asserting "nothing was created outside the temp HOME" means listing the
  sandbox root and comparing against `allowedRootEntries`
  (`shim`, `home`, `shim.log`, `os-release`). A missed shim otherwise writes
  into the developer's real home silently.
- The PATH snapshot test only distinguishes `PATH0` from the live PATH if the
  shim PATH **does not** already contain `$HOME/.ghcup/bin` and the case
  pre-creates it (`csHomeDirs`). The script prepends it to *its own* PATH; the
  export block compares against `PATH0`.

## 4. Making the script's text pins hold is part of the implementation

- The spec pins the phrase `already on PATH` as forbidden — a *comment* in the
  script tripped it. Textual pins read comments too, so a comment must not
  contain the forbidden string.
- `printf '...\n'` in double quotes writes a literal `\n`; bash 3.2 needs
  `$'\n'` to produce a newline. Check a generated export line's bytes.
- `grep -in 'install GHC'` matches `bc … install ghcid` — quote or reword so
  the DoD grep is clean.

## 5. Orchestration notes

- The coder subagent timed out (1200 s) three times on the large
  `setup-dev.sh` units; the fourth run wrote both files before timing out.
  For a unit this size, implement directly and keep the independent
  adversarial review as the verification step.
- Re-review after a FAIL must be a **fresh** reviewer (new instance, no
  findings passed in). The fresh review of WU-5d passed on the fixes.
- The suite took ~110 s per run; targeted
  `cabal test --test-option=--match=<describe-text>` is sub-second.
- A live ollama daemon on the dev host makes
  `Seal.Command.Model > list shows a configured section default` fail on a
  clean tree too — not caused by this branch.
