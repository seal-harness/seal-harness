# Contributing to Seal Harness

Thanks for your interest in Seal Harness — a security-first Haskell runtime for
AI agents, built around the SealOp ISA. This guide is what you need to make a
change that lands cleanly. It is deliberately concrete; please read it before
your first PR.

> **The README is the spec.** When behavior is in question, the README and the
> design docs under `docs/superpowers/` are the source of truth.

---

---

## The Human-Authorship Rule (read this first)

**Things that have to be read by humans must be written by humans.** A human
needs to have read the whole thing and is explicitly vouching for the contents.

This is the most important rule in this project. It governs which artifacts AI
agents may produce autonomously and which require explicit human authorship and
vouching.

### Code does not have to be read by humans

Code, for the most part, does not have to be read by humans anymore. That
doesn't mean we don't have humans who read the code — it just means it's not
*mandatory*. AI agents may write, modify, and refactor code autonomously
subject to the gates defined elsewhere in this document (tests pass, lint clean,
CI green).

### GitHub issues, design docs, and human-facing prose MUST be human-authored

GitHub issues, on the other hand, **do** have to be read by humans. The harness
gives LLMs access to the physical world. *"Pure functions can't cause the AI
apocalypse."* Harness design and features are absolutely, 100% security- and
mission-critical for humans to approve.

Humans don't have to review the code necessarily. But it is crucial that we
make **design choices** that give us very high confidence that untrusted code
cannot compromise the trusted harness machine and violate invariants (deleting
audit code for instance). The design decisions — what the harness can do,
what it refuses to do, where the trust boundary sits — those are human
decisions, human-authored, human-vouched.

**In short:** AI writes code. Humans write the rules the code must follow.

## Ground rules

### 1. Clean-room implementation (non-negotiable)

Seal Harness is a **clean-room** project. Do **not** copy source from, or
reference, any other proprietary or related codebase — not in code, identifiers,
comments, commit messages, PR descriptions, or docs. Implement from the design
docs and public specifications (e.g. the [`age`](https://age-encryption.org)
format) in this repository's own style and `Seal.*` namespace. If you're porting
an idea, port the *idea* and write it fresh.

PRs that reference or paste external proprietary code will be asked to redo the
work clean.

### 2. Security-first

This is security infrastructure. That raises the bar:

- **Never** commit or log secrets, keys, tokens, or vault contents. Secret types
  are opaque by construction (redacted `Show`, no serialization, CPS-only
  access) — keep them that way.
- A proof type's constructor stays **unexported** so it can only be produced
  through its validating smart constructor (`SafePath`, `AuthorizedCommand`, …).
- Found a vulnerability? **Do not open a public issue.** A public issue is
  visible the moment it is filed, and this project's whole job is the trust
  boundary. Use GitHub's private reporting once it is enabled
  (*Settings → Code security → Private vulnerability reporting*); until then,
  contact a maintainer directly through the address on their GitHub profile
  rather than describing the flaw in a public thread.
- **No opcode may ever read or write files under `~/.seal/`.** The
  `~/.seal/` directory tree holds security-critical, agent-immutable state:
  `security.toml` (the boot-only config — SSH coordinates, vault settings),
  `exec-known-hosts` (the pinned SSH host-key file), `keys/` (vault identity
  files), `config/vault/` (the encrypted vault), and `ssh-mux/` (the SSH
  connection-multiplexing sockets). An agent that could modify any of these
  could weaken or bypass the trust boundary (e.g. swapping a host key to
  MITM the remote execution plane, or editing `security.toml` to disable
  remote-only enforcement). The `FILE_WRITE` / `FILE_PATCH` opcodes confine
  writes to the session workdir via `SafePath`; `SafePath` rejects any path
  outside the workspace root. The `CONFIG_UPDATE` opcode operates on
  `RuntimeConfig` (in `config.toml`), not `SecurityConfig` — the type split
  makes modifying `security.toml` a compile error. **Never add an opcode,
  capability, or code path that writes to `~/.seal/` outside the harness's
  own boot-time admin commands** (`/vault setup`, the `security.toml`
  migration). If a feature needs to modify a file under `~/.seal/`, it must
  be a human-driven admin command, never an agent-driven opcode.

### 3. Style: follow the `haskell-coder` conventions

The settled house style (enforced by `-Wall -Werror` + a strict warning set and
`hlint`):

- **GHC2021**; situational extensions (`OverloadedStrings`,
  `GeneralizedNewtypeDeriving`, …) go in **per-file** `{-# LANGUAGE #-}` pragmas,
  not `default-extensions`.
- **Whole-module imports** (`import Data.Foo`), with a **qualified alias** for
  collections/text (`import qualified Data.Text as T`) and the bare type name
  where idiomatic (`import Data.Text (Text)`).
- `deriving stock` / `deriving newtype` explicitly; capability-handle records of
  `IO` functions over type classes; **no effect systems**.
- **Errors:** default to `Either Text`. Introduce a bespoke error ADT **only**
  when the program pattern-matches the error to drive control flow — and even
  then, fold report-only failures into one `Text`-carrying catch-all constructor.
- Match the surrounding code's idiom, comment density, and naming.

---

## Claiming and working an issue (the workflow)

This is the canonical process for working any issue — **you can point a human or
an AI agent at this section and it has everything needed to start.** The model is
*claim-by-assignment + draft-PR-first + work-in-the-open*: progress is visible and
reviewable from the first commit, so anyone can comment on your implementation as
it develops.

1. **Claim it — assign the issue to yourself.**
   ```bash
   gh issue edit <NN> --add-assignee @me
   ```
   If someone is already assigned and active, pick a different issue or coordinate
   in a comment first. Leaving a quick "starting on this" comment is courteous.

2. **Branch from an up-to-date `main`.**
   ```bash
   git switch main && git pull
   git switch -c <area>/<short-desc>-<NN>      # e.g. config/seal-paths-12
   ```

3. **Open a *draft* PR immediately — before writing the implementation.**
   Make a scaffold commit (e.g. the failing first test, or an empty stub +
   `WIP`), push the branch, and open the PR **as a draft**:
   ```bash
   git commit --allow-empty -m "WIP: <summary> (#<NN>)"
   git push -u origin HEAD
   gh pr create --draft --body-file .github/pull_request_template.md \
     --title "<type>(<area>): <summary>"
   ```
   **Do not use `--fill`.** It builds the body from your commit messages and
   the template never reaches the PR — you get a description with none of the
   sections below, which is exactly the review you do not want. (`--template`
   does not help: `gh` refuses to combine it with `--body`, and non-interactive
   runs require `--body` or `--fill`, so `--body-file` is the way in.)

   The template ends its first section with `Closes #` — put your issue number
   there. If you already opened the PR with `--fill`, edit the body by hand;
   the template also renders on the "new pull request" page in the browser.

   The draft PR is your workspace in the open. `Closes #<NN>` links it to the
   issue (and closes the issue on merge). Fill in *Steps to reproduce* /
   *Expected result* / *Actual result* as soon as you know them — on a draft
   those are what let someone tell you you're fixing the wrong thing.

4. **Push as you go.** Commit and push frequently; the draft PR updates live.
   This is the point — reviewers watch and comment on the evolving implementation
   instead of waiting for a big final drop. Respond to comments in subsequent
   pushes.

5. **Follow TDD and keep the gates green** (see *Testing* and *Pull requests*
   below): `cabal build all` (`-Werror`), `cabal test`, `hlint src/ test/`.

6. **Mark the PR "Ready for review"** once the gates pass and the issue's
   Definition of Done is met. Rebase on `main` first so CI runs against current
   `main`.
   ```bash
   gh pr ready
   ```

7. **Iterate to merge.** Address review feedback with more pushes; keep the PR and
   issue conversation as the single coordination point.

If you stop working an issue, **unassign yourself** (`gh issue edit <NN>
--remove-assignee @me`) and say so in a comment, so it's free for someone else.

---

## Development environment

There are two ways to get the toolchain.

**With Nix** (the reproducible path): `nix develop --command make check` runs
the whole gate inside the flake's dev shell in one non-interactive command —
the form CI uses. `make shell` enters the same shell interactively when you
want a prompt.

**Without Nix**: `./scripts/setup-dev.sh` installs GHC 9.12, cabal, hlint, Node
and the runtime tools on macOS (Homebrew) and Ubuntu 24.04 (apt + GHCup + the
Node tarball). It prints the `export PATH=…` lines to add — apply those, or
open a new shell — and then any target works. What it installs is the tool
table below; `ollama` and `agent-browser` are opt-in `--with` extras (on Ubuntu
`ollama` is a note, not an install), and `codegraph`, `engram` and
`age-plugin-yubikey` are **not** installed by it.

The `Makefile` wraps the common tasks; run `make` to list targets:

```bash
make            # list available targets
make build      # build the library + executable (-Werror clean)
make test       # run the test suite
make lint       # hlint src/ test/ (must report: No hints)
make check      # build + test + lint + frontend unit tests and lint (the local gate)
make e2e        # browser tests against real gateways (Playwright)
make coverage   # coverage: the frontend's is gated, Haskell's is reported
make dev-backend    # gateway from GHCi with a fresh home, restarts on save
make dev-frontend   # web UI with hot reload (SEAL_ORIGIN=<gateway address>)
make tui        # launch the interactive TUI (seal tui)
make run ARGS="--help"   # run the seal executable with arbitrary flags
make shell      # drop into an interactive dev shell
```

Each target is just a thin wrapper; the equivalent raw commands are:

```bash
nix develop --command make check              # the whole gate, non-interactively
nix develop                                   # or enter the dev shell (a prompt)
cabal build all                               # build (-Werror clean)
cabal test                                    # run the test suite
hlint src/ test/ src-test-harness/            # lint (must report: No hints)
```

(With Nix, prefix each bare command with `nix develop --command`; inside the
shell the bare command is the same thing. **CI uses Nix directly** — `nix
build` and `nix develop --command …` in `.github/workflows/gate.yml` — not the
Makefile.)

Some features shell out to the [`age`](https://age-encryption.org) binary;
`age` and `age-keygen` are provided by the dev shell. Tests that need a real
binary or hardware token are guarded (`pendingWith`) so the suite stays green
without them.

The dev shell provides every external binary Seal invokes — `age` /
`age-keygen` / `age-plugin-yubikey`, `rg`, `git`, `gh`, `ssh`, `rsync`, `tmux`,
`ollama`, `curl`, `jq`, `sqlite`, `openssl`, `qrencode`, `node`/`npm`, and the
agent-facing `agent-browser`, `codegraph` and `engram`. The setup script
installs the same table on macOS and Ubuntu 24.04 (see above for how it
differs: `--with` extras, the Ubuntu `ollama` note, and the three it does not
install). Two of those are not stock nixpkgs packages and are built by `nix/`:

* `codegraph` — the Haskell-capable fork. This matters: upstream cannot parse
  `.hs` at all, so `make codegraph-sigs` would silently return nothing.
* `engram` — pinned prebuilt binaries, since upstream is not packaged.

Anything not in that list (`signal-cli`, `docker`) is a host-level install;
see the comment on `shell.buildInputs` in `flake.nix` for why.

---

## Testing

We practice **test-driven development**. Write the failing test first, watch it
fail, then make it pass.

- `hspec` + `QuickCheck`. Tests must assert **real behavior** — a property that
  is vacuously true (always passes regardless of the implementation) will be
  sent back. Prefer exact assertions and meaningful generators.
- Keep the suite **fast** (sub-second). Bound QuickCheck generators; never let a
  test create unbounded/deep filesystem trees or block on I/O.
- A new module gets a matching `*Spec` and is wired in three places:
  1. `seal-harness.cabal` → library `exposed-modules:`
  2. `seal-harness.cabal` → test-suite `other-modules:`
  3. `test/Main.hs` → import + run the spec in the aggregate.

  (The cabal file and `test/Main.hs` are the common merge points across parallel
  work — keep edits there minimal and rebase before opening your PR.)

---

## Pull requests

The PR description is what a reviewer reads **instead of** reading your diff
first. It is not a summary of the commits; it is the case for the change.
`.github/pull_request_template.md` pre-fills the structure — fill it in rather
than replacing it.

### Lead with the user impact

A reviewer's first question is not "is this correct", it is **"do we want
this?"** — and they ask it before reading a single line of the diff, because
the answer decides whether reading further is worth their time. Anything else
you write is downstream of that answer.

So the first section of the template is *User impact*, and it has one job: let
a reviewer decide, in about ten seconds, whether this is a change the project
wants. Written as behaviour a person experiences, not as mechanism:

> **Bad:** "Threads an `AskKind` through the pending-ask store and gates on it."
> **Good:** "Typing in the composer no longer silently answers a pending
> approval prompt. Only the prompt's own buttons can approve or reject it."

The second one tells a reviewer whether they want it. The first makes them
read the diff to find out — which is exactly the work the description exists
to save.

The order that follows from this is the order the template uses:

| # | The reviewer is asking | Answered by |
|---|---|---|
| 1 | Do we want this change at all? | *User impact* |
| 2 | Does it do what it claims? | *Steps to reproduce* / *Expected* / *Actual*, then *How this was verified* |
| 3 | Is it done well? | The diff, the tests, *Notes for reviewers* |
| 4 | Is it safe? | *Security* |

Safety is last not because it matters least — it matters most — but because it
is the only question that is cheap to answer once the others are settled, and
wasteful to answer before them. A maintainer who has decided against a change
does not need to audit it.

If the change is genuinely invisible to users (a refactor, CI, a dependency
bump), say so in one line. "No user-visible change, internal only" is a
complete answer and saves the reviewer looking for one.

### The description

For a bug fix the template's middle sections are the same three a bug report
uses, so the issue and the PR line up:

> **Steps to reproduce** — numbered steps that show the problem, from a clean
> state, in the smallest reproducer that still fails. Not your whole session.
> **Expected result** — what should have happened, quoting the exact text a
> user would see.
> **Actual result** — what happened instead, pasted verbatim: the real output,
> error, or log lines, so a reviewer can grep for them.

A feature PR uses the same three sections to show the *new* behaviour, so a
reviewer can see it working without checking out the branch.

What this is for: a reviewer should never have to reconstruct your bug from
the diff. "Fixes the gate" is not reproducible; "type `sure` at the gate and
the transcript records a rejection" is. Paste the actual text, not a
description of it — **redact secrets and tokens, keep everything else
verbatim.**

### Evidence it works

This is where the *"a human ran it"* rule (below) shows its work: state what
you ran and what came back, and be explicit about what that does **not** cover.
For a bug fix the strong form is a pair: the reproduction fails without the
change and passes with it. A test that passes both ways proves nothing, and
saying "I could not test this part" is far better than leaving it implied.

Do not list "build passes / lint clean / tests green" — CI already reports
those, on Linux and macOS, and a hand-typed copy of them is noise. Write what
CI cannot see. Green CI is not evidence that the change is correct; it is
evidence that it compiles and that nothing already covered has regressed.

### If a person can see it, show it

A change to the web UI or the TUI gets screenshots — or a short recording for
anything involving motion, timing, or a transient state. The template has a
section for them.

This is for review, not just proof. A sentence describing a layout invites
everyone to imagine a different one, and the discussion then happens about
imagined screens. A picture lets a reviewer judge the thing itself, and gives
the thread something to point at. It also lets someone follow a change they
would otherwise have to check out and run.

- **Before and after** for a UI bug fix, same state and viewport so the pair
  actually compares.
- **The states you touched** for a new surface — empty, error, loading,
  disabled — where those are part of the change.
- **A line on what to look at.** An uncaptioned screenshot gets reviewed for
  aesthetics instead of correctness.

Capture it from a real run — `make serve` boots the gateway with the web UI,
`make tui` the terminal UI — not from a design file. Agents have the
`visual-review` skill for the web UI: it drives Playwright and can capture
several viewports. Redact what is private: real session ids, repo URLs,
provider keys, chat handles, `~/.seal/` paths.

### Everything else

1. **Branch from `main`.** One logical change per PR; keep it reviewable.
2. **Green before review.** `make check` covers the build (`-Werror`), the
   Haskell suite, `hlint` → `No hints`, and the frontend suite (version-pin
   check, oxlint, unit tests). CI runs the same gate through Nix on Linux and
   macOS (`nix build` plus a Nix check derivation, not `make`), and on Linux
   also the in-browser component tests, the browser tests (`make e2e`) and the
   screenshot check (`npm run test:visual`, which must leave
   `frontend/e2e/visual/differences.md` unchanged); a PR cannot merge red.
3. **Include tests** for new behavior, and reference the issue you're closing
   (`Closes #NN`).
4. **Never** use `git commit --no-verify` or skip CI gates.
5. Write a clear commit message describing the *why*.

### A human has to have run it

This is the one expectation that is not negotiable, and it replaces the usual
"did you write this yourself" question rather than sitting alongside it.

**Assume the code was written by an AI.** So does everyone reviewing it — this
repository's own code is AI-written. We do not ask you to disclose it, we do
not expect you to have read all of it, and "an agent wrote this" is not a mark
against a PR.

What we do expect is that **a person ran it and watched it work**. Not read it,
not reasoned about it, not trusted the tests: ran the change and saw it do what
the description claims. Say what you ran and that you saw it, in *How this was
verified*.

The distinction that matters: a model can produce a diff that compiles, passes
tests, and does not do the thing it claims. Only running it catches that, and
reviewers cannot run every contribution — so the person submitting is the one
who has to have done it.

If you could not run some part of it, say which part. That is a fine answer.
Presenting a verification you did not perform is not.

---

## Releasing

Releases are **explicit**: you push a tag, and `release.yml` builds, verifies
and publishes it. Nothing is published automatically from `main`, and there is
no rolling/nightly channel.

```bash
git switch main && git pull
git tag beta-0          # or v0.1.0 for a stable release, rc-0.1.0, alpha-1
git push origin beta-0
```

Tag naming decides how the release is presented:

| Tag | Kind | Tarball name |
|---|---|---|
| `v0.1.0` | stable | `seal-0.1.0-<platform>.tar.gz` |
| `beta-0`, `alpha-1`, `rc-0.1.0` | pre-release | `seal-<tag-without-keyword>-<platform>.tar.gz` |

A stable `v*` tag **must** match the `version:` in `seal-harness.cabal`; the
workflow fails otherwise. Pre-release tags with no version in them (`beta-0`)
skip that check with a warning.

The release gate is the same `gate.yml` that guards `main`, plus the
`release-checks` input that turns on the portable-artifact build and the
hardened (`-f remote-only-untrusted`) build and suite. That is the one place
those run — see `docs/ci-test-time-audit-2026-12-06.md` for why they are not
in the per-PR gate.

`scripts/install.sh` installs the newest published release by default (it asks
the GitHub API), or a specific one with `--version`.

---

## Planning & design

Larger work starts as a design doc and an implementation plan under
`docs/superpowers/`:

- `docs/superpowers/specs/` — approved designs (the "what" and "why").
- `docs/superpowers/plans/` — detailed, task-by-task TDD implementation plans.

If you're picking up a code issue, read the referenced design-doc section first —
it defines the module's interface contract so parallel work composes without
conflict.

---

## Where to start

- Issues labeled **`good first issue`** are scoped and self-contained.
- The **`area:*`** labels (`area:commands`, `area:config`, `area:security`,
  `area:ci`) group work by subsystem; **`phase-2`** marks the current milestone.
- The current milestone design lives at
  `docs/superpowers/specs/2026-06-28-phase-2-vault-cli-mvp-design.md`.

Questions are welcome — open a `question` issue or comment on the one you're
working on. Thanks for helping build Seal.
