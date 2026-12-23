# Handoff: context compaction — plan approved, ready to execute

**Date**: 2026-12-22
**Branch**: `feat/harness-loop-hardening` (pushed to origin; 2 docs commits ahead
of the branch tip `871b65b`)
**Requirements (frozen)**: `docs/superpowers/requirements/2026-12-21-harness-loop-hardening-requirements.md`
— behaviour 6, DoD 16–20; plus amendment
`docs/superpowers/requirements/2026-12-22-context-compaction-requirements-amendments.md`
— A1, DoD 23–27
**Design (gate PASSED 5/5)**: `docs/superpowers/specs/2026-12-22-context-compaction-design.md` (rev 5)
**Plan (operator-approved 2026-12-22)**: `docs/superpowers/plans/2026-12-22-context-compaction-plan.md` (rev 4)
**Issue**: #481 (behaviour 6; amendment A1)

## 0. TL;DR

| Fact | State |
|---|---|
| Branch | `feat/harness-loop-hardening`, pushed, tree clean |
| Requirements | frozen: baseline behaviour 6 + amendment A1 (both operator-approved) |
| Design | rev 5, design review gate PASSED 5/5 (4 rounds) |
| Plan | **rev 4, operator-approved 2026-12-22 — ready to execute** |
| Plan review gate | iteration limit (3/3): Scope PASS; Feasibility/Completeness findings applied in rev 4 but **not re-reviewed** |
| Code changed | **none** — docs only |

**What the work is.** Context compaction for the agent loop: when a request
crosses 80% of the room it has for input, prune old tool results first (no LLM
call), and if that is not enough, replace the older history with a model-written
checkpoint (tail kept verbatim), record the checkpoint as an `EKCompaction`
entry, and make the next turn continue from it. Fallback is today's
drop-oldest truncation. Prune-before-summarize is amendment A1.

## 1. First thing in the new session

The operator has **approved plan rev 4** and asked for **execution to start in a
new session**. Do NOT re-run the requirements or design gates; do NOT reopen
the frozen requirements. Go straight to:

1. Read the plan (`…-plan.md`) and the design (`…-design.md`) in full.
2. Persist the active plan: copy the plan into `docs/context/active-plan.md`
   with the header (`status: in-progress`) and create
   `docs/context/execution-state.md` (WU table).
3. Execute WU-0 → WU-0b → WU-1 → WU-2 → WU-3 → WU-4 → WU-5 → WU-6 → WU-7 →
   WU-8 → WU-9 with the 4-phase loop (IMPLEMENT → VALIDATE → ADVERSARIAL REVIEW
   → COMMIT) per work unit.
4. WU-9: `make check`, `make e2e`, a **human run** of a session crossing the
   threshold, `self-reflect`, then the PR (`Closes #481`; the PR body lists the
   operator's two decisions: the `CauseNamed` too-large cause lands now, and
   WU-0 is a prerequisite that does not claim DoD 10's `max_tokens` config key).

Execution method: **orchestrated execution** (the plan is written for the
per-unit RED → GREEN → review → commit loop).

## 2. The 10 work units, one line each

| WU | What | Files |
|---|---|---|
| WU-0 | `contextBudget`: window default 128 000 + bare-id match; cap = min(configured, table); input budget; threshold (max 1); tail. Also fixes the **three** readers of the `0` sentinel (`TurnEngine.hs:1340`, `LoopSpec.hs:3411`, `SendSpec.hs:1249`) | `ContextWindow.hs`, new `ContextBudget.hs`, `TurnEngine.hs`, 3 specs, cabal, `test/Main.hs` |
| WU-0b | `CauseNamed Text` (the operator's generic text-carrying cause) + the too-large label `context-window-exceeded`, wire `named:…`, renderers, health, frontend `renderCauseLabel` | `TurnFailure.hs`, `Health.hs` (verify), `TurnEngine.hs` (re-export verify), specs, `rows.ts`, 2 frontend files (verify) |
| WU-1 | `parseReferenceLine` (`OutputLog.hs`) — fail-closed inverse of `referenceLine` | `Tools/OutputLog.hs`, `OutputLogSpec.hs` |
| WU-2 | `selectTail` (`ContextTruncation.hs`) — token-budget tail, whole turns, never splits a pair, returns the index | `ContextTruncation.hs`, `ContextTruncationSpec.hs` |
| WU-3 | `ContextPrune`: `pruneToolResults`, `prunedResultText`, `Prunable` — per-part match, non-body parts kept, largest first | new `ContextPrune.hs` + spec, cabal, `test/Main.hs` |
| WU-4 | `Injection` `InCompactionCheckpoint` (canonical marker = full message); `ContextCompaction`: `compactionSystemPrompt`, `checkpointMessage`, `renderFold`, `newestCheckpoint` | `Injection.hs`, new `ContextCompaction.hs`, 2 specs (incl. `allInjections`), cabal, `test/Main.hs` |
| WU-5 | the ladder in `Loop.hs`: turn-start `itwReadEntries` + checkpoint view; budget with `overhead`/`msgBudget`; rung 1 prune, rung 2 `goSummary` (own retry loop, fresh accumulator per attempt, abort poll + watchdog, blank summary = failure), rung 3 truncate; fail via `tooLargeCause`; writer gets full `conv`; **3 commits** | `Loop.hs`, `LoopSpec.hs` |
| WU-6 | reconstruct the compaction payload in **all three** `EKCompaction` arms (`:145`, `:370`, `:473`) | `Reconstruct.hs`, `ReconstructSpec.hs` |
| WU-7 | `passthrough "compaction"` in `rewritePayload`'s Request branch | `Gateway/Transcript.hs`, `TranscriptSpec.hs` |
| WU-8 | frontend row: widen `PreambleRow['what']`; build the row in **`messages.ts`** (`toRow`), not `rows.ts:processEntry`; title with the count; no `forkAt`; fail closed | `messages.ts`, `rows.ts`, `render.ts`, 3 specs |
| WU-9 | `make check`, `make e2e`, human run, `self-reflect`, handoff, PR | docs |

## 3. Design decisions the plan encodes (do not re-litigate)

- ladder order: rung 0 nothing → rung 1 prune → rung 2 summarize → rung 3
  drop-oldest; prune before summarize, always (A1).
- `folded = keptFrom - cpKeptFrom` (per-checkpoint), and on a **second** crossing
  the summarizer message carries the **prior summary first**, then the new slice.
- `keptFrom` / `folded` are **conversation-absolute** indices (`selectTail` is
  given the full `conv`, not the checkpoint view).
- summarizer input is `redactMessages (secretOpNames (aeRegistry env)) msgs msgs`
  and the fold renderer drops a secret opcode's `CbToolUse` input; the stored
  summary goes through `scrubDetail (Just [])`; prompt budgets 2 000 chars (under
  the 4 096 cap).
- summarizer: `streamComplete` (default wraps `complete`), its **own** retry loop
  (`isTransientError`, `backoffDelayMs`, `aeMaxModelRetries`, `logRetryAttempt`),
  raced with `abortPoll` + `runStreamWatchdog (aeStreamTimeout env)` + a fresh
  `progressRef`, **fresh accumulator per attempt** (reassemble `StreamTextChunk`).
- a blank/whitespace summary is a failure → rung 3, no entry.
- cannot-fit after rung 3 ⇒ the turn **fails** with `tooLargeCause`; **no**
  request is sent, and the request estimate includes `overhead` (system + tools).
- the writer always receives the **full** uncompacted `conv`.
- the checkpoint row is a `PreambleRow` built in `messages.ts`; `what` stays
  optional; no `forkAt`.

## 4. Facts / gotchas from this session

- **Never `cabal` / `hlint` bare** — use `make check` / `make test` / `make lint`
  (Nix dev shell). Never pipe Haskell binaries through `head`/`tail` (SIGPIPE).
- **Two builds must not run at once** in one workdir (they collide in
  `dist-newstyle`).
- Pushing: `BIN_EXEC git push` works for this repo (credential injection). The
  branch has no upstream ref — push by URL:
  `BIN_EXEC git push origin feat/harness-loop-hardening` worked for the docs
  commits; if it fails, `git push https://github.com/seal-harness/seal-harness.git feat/harness-loop-hardening`.
- The repo is a **shallow clone** (`git log` shows one commit); `merge-base` fails.
- **Reviewers time out at 1200 s** unless briefed narrowly (≤ 700 words, a
  numbered yes/no list with file anchors). Broad "read the design" briefs timed
  out 4/5 times.
- The `ASK_HUMAN` **option `label` must be ≤ 5 words** and `description` ≤ 200
  chars; `SHOW_HUMAN` + `ASK_HUMAN` together worked; a `SHOW_HUMAN` then an
  `ASK_HUMAN` in the same turn ended the turn once.
- Subagent defs for the reviewers: `drg-architect`, `drg-cto`, `drg-security`,
  `drg-product`, `drg-designer` (design gate); `plan-feasibility-reviewer`,
  `plan-completeness-reviewer`, `plan-scope-reviewer` (plan gate). In a
  **batch** `AGENT_MANAGE start` the task `id` field **overrides** the def id —
  set `id: "drg-architect"` etc. inside each task.
- `FILE_PATCH` on this repo failed on line-count mismatches; a `python3` heredoc
  via `SHELL_EXEC` with `assert s.count(old)==1` was reliable for doc edits.
- `test/Seal/Gateway/SendSpec.hs:1249` and `test/Seal/Agent/InjectionSpec.hs:31-41`
  are the two existing-test traps WU-0 and WU-4 must update (both are named in
  the plan).

## 5. Pointers

- Plan: `docs/superpowers/plans/2026-12-22-context-compaction-plan.md` (rev 4)
- Design: `docs/superpowers/specs/2026-12-22-context-compaction-design.md` (rev 5)
- Gate records: design `docs/superpowers/specs/2026-12-22-context-compaction-gate-round{1..4}.md`;
  plan `docs/superpowers/plans/2026-12-22-context-compaction-plan-gate-round{1..3}.md`
- Amendment: `docs/superpowers/requirements/2026-12-22-context-compaction-requirements-amendments.md`
- Baseline: `docs/superpowers/requirements/2026-12-21-harness-loop-hardening-requirements.md`
- Prior handoff: `docs/handoffs/handoff-2026-12-21-harness-loop-hardening.md`
