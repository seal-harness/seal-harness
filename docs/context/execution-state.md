# Execution State — Context compaction

<!-- updated: 2026-12-22 (approved for execution; no work unit started) -->

## Task

- Requirements (frozen): `docs/superpowers/requirements/2026-12-21-harness-loop-hardening-requirements.md` — behaviour 6, DoD 16–20
- Amendment (frozen): `docs/superpowers/requirements/2026-12-22-context-compaction-requirements-amendments.md` — A1, DoD 23–27
- Design (gate PASSED 5/5): `docs/superpowers/specs/2026-12-22-context-compaction-design.md` (rev 5)
- Plan (operator-approved 2026-12-22): `docs/superpowers/plans/2026-12-22-context-compaction-plan.md` (rev 4)
- Handoff: `docs/handoffs/handoff-2026-12-22-context-compaction.md`
- Branch: `feat/harness-loop-hardening`
- Method: orchestrated execution (4-phase loop per work unit)
- Issue: #481

## Work Unit Status

| WU | Status | Commit | Notes |
|----|--------|--------|-------|
| WU-0  | PENDING | — | contextBudget: window default 128 000 + bare-id; cap; budget; threshold max 1; tail. Also the three `0`-sentinel readers |
| WU-0b | PENDING | — | `CauseNamed Text` + too-large label; wire, renderers, health, frontend label |
| WU-1  | PENDING | — | `parseReferenceLine` (OutputLog) |
| WU-2  | PENDING | — | `selectTail` (ContextTruncation) |
| WU-3  | PENDING | — | `ContextPrune` (pruneToolResults, prunedResultText, Prunable) |
| WU-4  | PENDING | — | Injection marker + ContextCompaction (prompt, checkpointMessage, renderFold, newestCheckpoint) |
| WU-5  | PENDING | — | the ladder in Loop.hs (3 commits: checkpoint view; budget + prune + truncate; summarize + fail) |
| WU-6  | PENDING | — | reconstruct compaction payload in all three arms |
| WU-7  | PENDING | — | gateway passthrough "compaction" |
| WU-8  | PENDING | — | frontend compaction row (messages.ts toRow) |
| WU-9  | PENDING | — | make check, make e2e, human run, self-reflect, PR |

## Verified at HEAD (before execution)

Docs only — no code has been written. `make check` has not been run for this
work. The branch tip before these docs commits is `871b65b`.

## Notes carried from the design/plan gates

- WU-0 must update `test/Seal/Agent/LoopSpec.hs:3411` and
  `test/Seal/Gateway/SendSpec.hs:1249` (the two existing tests that assert a
  `0` window).
- WU-4 must add the new constructor to `allInjections` (`InjectionSpec.hs:98`)
  and keep `injectionMarker` a complete canonical message.
- WU-5's rung-3 budget keeps the `overhead` (system + tools) term.
