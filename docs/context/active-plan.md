# Active Plan — Machine SSH authentication

<!-- design: docs/superpowers/specs/2026-12-09-machine-ssh-auth-design.md (5-agent gate PASSED 2026-12-10) -->
<!-- requirements: docs/superpowers/requirements/2026-12-09-machine-ssh-auth-requirements.md (frozen) -->
<!-- branch: feat/machine-ssh-key · PR #436 (draft) -->
<!-- plan: docs/superpowers/plans/2026-12-09-machine-ssh-auth-plan.md (plan-review gate PASSED 2026-12-10, 3/3) -->
<!-- status: approved, execution not started -->

## Canonical documents

The canonical plan is **`docs/superpowers/plans/2026-12-09-machine-ssh-auth-plan.md`**.
It is the source of truth for work-unit scope, DoD and tests; this file only
records gate state and execution position so it survives context loss. Do not
let this file diverge from it.

## Gate status

**Design review gate: PASSED 2026-12-10** (five independent reviewers; rounds 1–2
returned NEEDS_REVISION and drove revisions, final text approved by PM, Architect,
Designer, Security Design, CTO).

**Plan review gate: PASSED 2026-12-10** (three independent adversarial reviewers;
Feasibility, Completeness and Scope & Alignment all PASS after two revision
rounds).

## Work units

WU-1 keygen → WU-2 parse → WU-3 pending/classify → WU-4 password → WU-5 frontend
→ WU-6 e2e → WU-7 docs/PR. WU-3 must precede WU-4. See the canonical plan.

## Execution method

Pending operator choice: orchestrated execution (4-phase per unit),
subagent-driven, or parallel session.
