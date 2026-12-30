---
kind: agents
---

# Orchestration Workflow

This project uses a multi-agent orchestration framework. It provides
specialized agents, a 4-phase orchestrated execution loop, and quality
gates that enforce TDD, coverage thresholds, and spec-driven development.

## Starting Work

The default entry point is the **`start-task`** skill. Load it via
`SKILL_MANAGE` (`action: load`, `id: start-task`) before starting
any new task. It primes context, guides complexity assessment, and routes
to the right level of process.

For complex features (multi-file, spec-driven), the full pipeline is:

Research → Plan → Design Review Gate → Work Unit Decomposition →
Orchestrated Execution (4-phase loop per unit) → Final Review → PR

Load the **`orchestrated-execution`** skill (`orchestrated-execution`)
for the full 4-phase loop: IMPLEMENT → VALIDATE → ADVERSARIAL REVIEW → COMMIT.

## Available Skills

| Skill | Purpose |
|---|---|
| `start-task` | Begin tracked work — complexity assessment, routing |
| `prime` | Load relevant knowledge before starting |
| `orchestrated-execution` | 4-phase execution loop per work unit |
| `review-design` / `design-review-gate` | Parallel 5-agent design review |
| `plan-review-gate` | Adversarial plan review (3 reviewers must PASS) |
| `pr-shepherd` | Monitor a PR through to merge |
| `self-reflect` | Extract learnings after a PR merge |
| `handling-pr-comments` | Handle PR review comments |
| `create-issue` | Create a well-structured GitHub Issue |
| `setup` | Interactive guided setup — detects project, configures orchestration |

## Quality Gates

- **Design Review Gate**: Parallel 5-agent review after design is drafted.
  Load `design-review-gate`.
- **Plan Review Gate**: Adversarial review after any implementation plan is
  drafted. Spawns 3 independent reviewers (Feasibility, Completeness, Scope
  & Alignment) — ALL must PASS before the plan is presented to the user.
  Load `plan-review-gate`.
- **Requirements Baseline**: Written before design, reviewed by the human
  (~2 min), then frozen. User-facing behaviour only. It is the baseline both
  review gates measure scope against. Load `requirements-capture`.
- **Coverage Gate**: Reads `.coverage-thresholds.json` and runs the
  enforcement command — BLOCKING gate before PR creation.

## Workflow Enforcement (MANDATORY)

These rules override any conflicting instructions. They ensure the full
orchestration pipeline is followed regardless of which skill initiated the work.

**The pipeline, in order:**
```
[complex tasks only] requirements capture -> HUMAN APPROVES (the only doc
  they read) -> freeze -> brainstorm? -> design -> Design Review Gate
  -> plan -> Plan Review Gate -> execution -> self-reflect -> PR
```

- **Complex tasks only — before design**: WRITE the requirements document
  (`docs/superpowers/requirements/<date>-<slug>-requirements.md`) —
  user-facing behaviour only, no implementation detail. Present flagged issues
  CONCISELY (one line each, every one with a default) and get human approval,
  or record an explicit auto-approval and list the defaults taken in the PR.
  Then FREEZE it. Load `requirements-capture`.

  Skip it for Simple tasks (bug fixes, single-file changes, copy edits, config
  tweaks). A requirements doc for a one-line fix is the same over-process this
  phase exists to prevent, pointed the other way. Use the `start-task`
  complexity assessment as the gate; if the assessment is genuinely ambiguous,
  ask the operator rather than defaulting to Complex.
- **Scope is frozen after approval**: A reviewer finding may NEVER add scope on
  its own authority. Triage every finding into exactly one bucket — IN SCOPE
  (fix the design), CONSTRAINT CORRECTION (fix the prompt), PRE-EXISTING (file
  an issue; one line in the design), or NEW REQUIREMENT (needs human sign-off;
  default is decline).
- **After brainstorming**: STOP — do NOT proceed to planning or
  implementation. RUN the Design Review Gate. WAIT for all 5 reviewers to
  approve. ONLY THEN proceed.
- **After any plan is created**: STOP — do NOT present the plan to the user
  or begin implementation. RUN the Plan Review Gate. WAIT for all 3
  reviewers to PASS. ONLY THEN present the plan for approval.
- **Execution method choice**: When a plan is ready, always ask the user
  which execution approach they want (orchestrated execution vs.
  subagent-driven vs. parallel session). Do NOT auto-select.
- **Before finishing a branch**: RUN `self-reflect` to capture
  learnings, commit knowledge base updates, THEN proceed to PR creation.
- **Subagent discipline**: NEVER use `--no-verify` on commits. NEVER
  force-push. ALWAYS follow TDD. NEVER self-certify — the orchestrator
  validates independently. STAY within declared file scope.
- **Context recovery**: Approved plans, project context, and execution
  state persist to disk. If context is lost mid-execution, reload from
  the persisted plan and execution-state files.
- **Diagnose before implementing**: For complex tasks (multi-file, non-obvious
  behavior, performance issues, anything where the root cause is unclear), add
  debug/logging statements or diagnostic tests first to confirm your
  understanding of the actual problem before writing the implementation. Do not
  implement based on assumptions — instrument, observe, then fix.

# Seal Harness — Agent Guide

> Security-first Haskell runtime for AI agents, built on the **SealOp ISA**:
> every agent action is a typed opcode with a schema, trust classification,
> and authorization gate. The transcript (append-only, hash-chained) is the
> audit log; all derived state is rebuilt from transcript replay. Mission:
> guarantees where guarantees are needed — the insecure path is harder to
> write than the secure path.

## The Rules (Non-Negotiable)

1. **Clean-room.** Never copy or reference another proprietary codebase — in
   code, identifiers, comments, commits, PRs, or docs. Port the idea, write
   it fresh, in this repo's own style and `Seal.*` namespace.
2. **Human authorship.** Issues, design docs, and human-facing prose are
   written by humans. AI writes code; humans write the rules the code must
   follow.
3. **Security-first.** Never commit or log secrets, keys, tokens, or vault
   contents. Secret and proof types stay opaque with unexported constructors
   (`SafePath`, `AuthorizedCommand`). Found a vulnerability? Disclose
   privately — never a public issue. **No opcode may ever read or write
   files under `~/.seal/`** — that directory holds security-critical,
   agent-immutable state (`security.toml`, `exec-known-hosts`, `keys/`,
   `config/vault/`, `ssh-mux/`). An agent that could modify these could
   bypass the trust boundary. Only human-driven admin commands may touch
   `~/.seal/`; never wire an opcode or agent-driven code path to do so.
4. **TDD.** Failing test first, then minimal implementation, then commit.
   Security-critical pure functions get QuickCheck properties.
5. **No git force pushes. Ever.**
6. **New feature ⇒ new branch** off `main` (e.g. `git checkout -b <name>`).

## Development

Two ways to get the toolchain: **with Nix**, `nix develop --command make check`
runs any target inside the flake's dev shell in one non-interactive command
(the form CI and agents use); **without Nix**, `./scripts/setup-dev.sh`
installs GHC 9.12, cabal, hlint, Node and the runtime tools on macOS and
Ubuntu 24.04 and prints the `export PATH=…` lines to add. Then run any Makefile
target:

```bash
make build    # cabal build all (-Werror clean)
make test     # cabal test
make lint     # hlint src/ test/ — must report: No hints
make check    # build + test + lint + frontend unit tests and lint — the local gate
make serve    # rebuild frontend + launch gateway
make tui      # interactive TUI
make e2e      # browser tests against real gateways (Playwright)
make coverage # coverage: the frontend's is gated, Haskell's is reported
make dev-backend   # gateway from GHCi with a fresh home, restarts on save
                   # (needs ghcid — optional; Homebrew on macOS, cabal on Ubuntu)
make dev-frontend  # web UI with hot reload (SEAL_ORIGIN=<gateway address>)
```

**CI uses Nix directly** (`nix build`, `nix develop --command …` in
`.github/workflows/gate.yml`), not the Makefile. CI runs more than `make check`;
on Linux also the in-browser component tests (`npm run test:browser`), the
browser tests (`make e2e`) and the screenshot check (`npm run test:visual`,
approve changes with `npm run visual:approve`); see
`.github/workflows/gate.yml`.

**SIGPIPE pitfall:** never pipe Haskell binaries (`cabal`, `hlint`, `ghcid`)
through `head`/`tail`. The RTS sets `SIGPIPE` to `SIG_IGN`, so the writer
hangs in its exception handler instead of dying and the command appears to
hang forever. Redirect to a file, then page through the file:

```bash
cabal test >test.log 2>&1; head -80 test.log
```

(With Nix: `nix develop --command` prefix.)

(`make`, `rg`, `git` are unaffected — they use the default SIGPIPE handler.)

**Frontend:** React 19 + TS + Vite, embedded into the binary via
`file-embed`, so `frontend/dist` must exist when `cabal build` runs (the
Makefile gates this). The app is `frontend/src/core` (logic),
`frontend/src/ui` (views) and `frontend/src/app` (boot).

## Architecture

`ReaderT AppEnv IO` + Handle pattern throughout. Explicit decisions: no
effect systems, no `StateT`/`ExceptT` in the stack; static typeclass
dispatch with existentials only at the CLI wiring boundary.

- **Capability-based security.** Each function declares the capabilities it
  needs. `UntrustedIO` (the unified handle for all untrusted side effects)
  is only in scope for `UntrustedOpcode`, so a Trusted opcode that shells
  out **fails to compile**. Opcode modules never import `System.Process`,
  `System.Directory`, or `System.Posix` — they call capability methods.
- **Transcript as source of truth.** All derived stores (memory, skills,
  agent defs) are materialized views rebuilt from transcript replay. The
  transcript is `conversation.jsonl` + `entries.jsonl`.
- **Provenance rides on the message.** A user message that arrived over an
  authenticated chat channel carries its `MessageOrigin` (channel + sender
  id) as a field on the `Message`, so it is persisted in the
  `conversation.jsonl` line itself — `entries.jsonl`'s `erMeta` only ever
  describes one turn's arrival. The stored text stays exactly as typed; the
  loop renders a `[channel:userId]` tag into the provider request
  (`Seal.Transcript.Origin.annotateOrigins`), which is how the model tells
  senders apart in a group chat. `requests.jsonl` records that rendering;
  the reconstructed transcript payloads show the clean text plus the
  structured `origin`.
- **Two-plane split.** In `mode=remote`, untrusted execution (shell, files,
  web, browser) runs on a separate machine over SSH with mandatory host-key
  pinning; the control plane runs only Trusted/Audited opcodes. A Cabal flag
  (`-f remote-only-untrusted`) omits the local executor at compile time.

### The ISA

Every opcode is one of:

- **Untrusted** — interacts with the outside world (shell, files, web,
  browser); runs in an isolated env. ACK-before-execute: the dispatcher
  durably records the invocation (synchronous fsync) *before* executing, so
  the action never runs until its audit entry is on disk.
- **Trusted** — harness-internal (sessions, scheduling, human interaction);
  in-process, logged in the session transcript.
- **Audited** — Trusted + writes to the global cross-session append-only log
  (memory, skills, agent defs, config).

Opcodes are a GADT in `src/Seal/ISA/Opcode.hs`: pure
`Value -> Either Text ()` authorization, JSON in/out schemas, and a run
function typed by trust level (`UntrustedIO` for Untrusted,
`BackendExec` for Trusted/Audited). The name-indexed registry lives in
`src/Seal/ISA/Registry.hs`.

### Two Global Invariants

1. **No shell-wrapping in Trusted/Audited opcodes.** No `sh -c`, no
   constructed command strings, never an arbitrary or agent-supplied
   command. Direct mechanisms only (native libs, direct handles, SQLite,
   STM). Permitted exception: fixed-argv invocation of a specific trusted
   binary (`age` for vault crypto, `age-keygen` for local vault keys,
   `age-plugin-yubikey` for hardware-token keys, `ssh` for transport, `tmux`
   for harness control).
2. **Type-guaranteed argument sanitization.** Every value from user/LLM
   input that reaches a subprocess argv must be a validated
   smart-constructed newtype — never raw `Text`/`String`. Smart constructors
   defend against option injection (reject leading-dash values and/or always
   pass `--` before user-derived arguments).

## Coding Conventions

- GHC2021 on GHC 9.12. Warnings are errors: `-Wall -Werror` plus the strict
  flag set in `seal-harness.cabal` (see existing files for the exact list).
- Always-on `default-extensions` live in the .cabal (`DeriveGeneric`,
  `DerivingStrategies`, `LambdaCase`, `ScopedTypeVariables`); per-file
  pragmas for everything else (`OverloadedStrings`, `RankNTypes`,
  `BangPatterns`, ...).
- Whole-module imports (no explicit symbol lists); `import qualified
  Data.Text as T`; bare `Text` for the pervasive type; external packages
  before internal modules. Fixed-width import padding is fine.
- `Text` not `String`; `ByteString` for binary; `Vector` for indexed access;
  `foldl'` not `foldl`; `modify'` not `modify`; strict fields (`!`) by
  default; explicit `deriving stock` / `deriving newtype`.
- No partial functions (`head`, `tail`, `fromJust`, `read`, `!!`), no orphan
  instances (wrap in a newtype), `Show` is for debugging not serialization,
  no `error`/`undefined` in production code.
- Records: named-field construction; field names `_<type>_<field>` (e.g.
  `_user_email`); `Default` instances for widely-constructed records. No
  content-dependent vertical alignment — never pad `=`, `::`, or comments to
  a variable-length identifier's width.
- Errors: default to `Either Text`. Introduce a bespoke error ADT only when
  the program pattern-matches on it to drive control flow.
- Naming: user-facing terms are descriptive words, not metaphors — a user
  should know what an opcode does from its name alone.

## Web app

The web app lives in `frontend/src/core` (logic), `frontend/src/ui` (views)
and `frontend/src/app` (boot).

- **Logic in the core, views thin.** `core/` is plain TypeScript: no React,
  nothing from `ui/` or `app/`, and no browser globals — it
  reaches the browser, the clock and the network only through the Ports in
  `core/ports.ts`. `ui/` renders what the core decides.
- **One way to the server.** Requests go through `core/api`; only
  `core/connection` opens the WebSocket.
- **No polling.** Live data arrives over the WebSocket. When the page needs
  to know something changed, the server announces it; never re-read on a
  timer (`setInterval` is a lint error).
- **Styles.** `src/styles/seal.css` holds the design tokens and is not
  edited; additions go in `src/styles/app.css`.
- **No HTML strings.** Render elements; never `innerHTML` or
  `dangerouslySetInnerHTML`.
- **Exact versions.** Dependencies in `package.json` are pinned to an exact
  version, so the lock file and the Nix hash only change on purpose.
- **Tests are not weakened.** Never delete, skip or loosen a test to make a
  change pass; fix the cause. Browser tests wait for what the page shows,
  never for a fixed time.

Most of these are enforced by `frontend/oxlint.config.ts` (run by
`npm test`); the `seal.css` and test rules are not.

## Recipes

### Adding a new opcode

1. Failing test first: `test/Seal/ISA/Ops/YourOpSpec.hs`. Wire in three
   places: library `exposed-modules:` and test-suite `other-modules:` in
   `seal-harness.cabal`, plus `test/Main.hs`.
2. Implement `src/Seal/ISA/Ops/YourOp.hs`: pick trust level, write pure
   `authorize`, `run` (capability methods only for Untrusted), and JSON
   schemas. `OpResult.orRecorded` is what the transcript stores — must be
   secret-free; secret values go in `orParts` only, and the name goes in
   `secretOpcodes` in `Registry.hs`.
3. Register in the opcode list passed to `mkRegistry` — order controls the
   tool order the model sees.
4. Untrusted: never import `System.Process`/`System.Directory`/
   `System.Posix`; call `UntrustedIO` methods.
5. `make check`.

### Adding a new module

`src/Seal/Area/Module.hs` → library `exposed-modules:`; matching
`test/Seal/Area/ModuleSpec.hs` → test-suite `other-modules:`; wire into
`test/Main.hs`; `make check`.

The .cabal file and `test/Main.hs` are merge hotspots across parallel work —
keep edits there minimal and rebase before opening a PR.

## Testing

hspec + QuickCheck. Tests assert real behavior — vacuously-true properties
are sent back. Bound all generators; keep the suite sub-second; no unbounded
filesystem trees or blocking I/O. Tests needing a real binary or hardware
token are guarded with `pendingWith`.

## PR Workflow

1. Claim the issue: `gh issue edit <NN> --add-assignee @me`.
2. Branch from `main`: `git switch main && git pull && git switch -c
   <area>/<desc>-<NN>`.
3. Open a **draft PR immediately**, push as you go:
   `gh pr create --draft --body-file .github/pull_request_template.md
   --title "<type>(<area>): <summary>"`. **Never `--fill`**: it builds the body
   from commit messages and the template never reaches the PR.
4. Keep `make check` green; rebase on `main`, then `gh pr ready`.

Write the **User impact** section first and write it for a reviewer who has
not read your diff: what does a person experience differently, in behaviour
rather than mechanism? That section decides whether the change is wanted at
all, and every other section is wasted if the answer is no. If the change is
invisible to users, say so in one line rather than leaving the section vague.

**A human must have run the change before the PR is marked ready for review.**
Not read it — run it, and seen it do what *User impact* claims. You can run it
yourself, but "the tests pass" is not the same claim and does not satisfy this;
the whole codebase is AI-written, so a diff that compiles and a suite that
goes green are exactly what a plausible-looking wrong change also produces.
If you cannot run a part of it, say which part in *How this was verified*
rather than implying you did.

PR requirements: one logical change, `Closes #NN` in the body, tests for new
behavior, `hlint` clean, never skip CI gates or use `--no-verify`. CI runs
the same gate on Linux + macOS (`.github/workflows/ci.yml`) — a PR cannot
merge red.

## Pointers

- `README.md` — the spec; the source of truth when behavior is in question.
- `CONTRIBUTING.md` — full workflow, rules, testing, PR process.
- `docs/superpowers/specs/` (approved designs) and `plans/` (TDD plans).
  Read the referenced design-doc section before picking up an issue. The
  roadmap lives at `docs/superpowers/plans/2026-06-28-seal-harness-roadmap.md`.
- Core source: `src/Seal/ISA/Opcode.hs` (the GADT), `src/Seal/ISA/Dispatch.hs`
  (ACK-before-execute), `src/Seal/ISA/Registry.hs`, `src/Seal/Security/Path.hs`
  (SafePath — opaque, unexported constructor, use `mkSafePath`/`mkSafePathForWrite`),
  `src/Seal/Security/Policy.hs` (pure command authorization),
  `src/Seal/Tools/Exec/UntrustedIO.hs`, `src/Seal/Agent/Loop.hs`,
  `src/Seal/Core/Types.hs`.
- Full Haskell conventions: `.agents/skills/haskell-coder/SKILL.md`;
  review checklist: `.agents/skills/haskell-reviewer/SKILL.md`.
