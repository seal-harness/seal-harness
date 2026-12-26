# Execution State — Setup wizard machine step

<!-- updated: 2026-12-17 (WU-0 .. WU-6 committed; WU-7 in progress) -->

## Task
- Requirements (frozen): `docs/superpowers/requirements/2026-12-17-setup-wizard-machines-step-requirements.md`
- Design (gate PASSED 5/5): `docs/superpowers/specs/2026-12-17-setup-wizard-machines-step-design.md` (rev 5)
- Plan (gate PASSED 3/3): `docs/superpowers/plans/2026-12-17-setup-wizard-machines-step-plan.md` (rev 4)
- Branch: `feat/setup-machines-step`
- Method: Orchestrated execution (operator choice)

## Work Unit Status
| WU | Status | Commit | Notes |
|----|--------|--------|-------|
| WU-0 | COMPLETE | 4e688d3 | UntrustedExecFileConfig 2-field + local_execution_recorded codec |
| WU-1 | COMPLETE | f38adb9 | reachedMachines, 4th step `machines`, 6 JSON facts, Setup.Build.hardenBuild |
| WU-2a | COMPLETE | 1f7864f | updateAllowLocalhostSection; migration carries a recorded choice through |
| WU-2b | COMPLETE | df8b917 | adSecurityConfig IO ref fail-closed; sdRecordLocalExecution; 39 literals |
| WU-2c | COMPLETE | 6e8a671 | POST /api/setup/local-execution; personOnlyPaths; 6 route tables; 3 codes; promotion |
| WU-3 | COMPLETE | be340b9 | delete-race restore; promotion tests |
| WU-4 | COMPLETE | 3f8b3cf | frontend flow + API client (tolerant decode, machines page, setLocalAllowed) |
| WU-5 | COMPLETE | 01455b3 | the machine page, the local-execution card, 5-step rail/eyebrows/bar, DoneStep Machines row |
| WU-6 | COMPLETE | c1b91a1 | e2e 43 + walkers; Onb5Machines scene; visual refs are linux-only |
| WU-7 | COMPLETE | 30d3b56 + 64defa5 + docs | docs, issues (#470, #471, #472), hardened green, PR #474 (draft) |

## Verified at HEAD (before WU-7)
- Haskell: 6759 examples, 0 failures; hlint No hints; `make build` green.
- Frontend: 1517 tests, tsc clean, coverage thresholds pass; oxlint 3 pre-existing
  errors on main (src/ui/session/AgentsPanel.tsx), none new.
- e2e: 43-setup-machines (new), 01-setup, 42-setup-repository + 4 walkers (11 tests) pass.
- Visual: references are Linux-only; this machine is darwin → comparison skipped,
  re-approval is a Linux/CI step.

## PRE-EXISTING issues filed
- #470 repoRow failed read is `bad` on the completion page (deliberately unchanged).
- #471 machine delete and the setup local-execution write take different locks.
