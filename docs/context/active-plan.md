# Active Plan — Context compaction (behaviour 6 + amendment A1)

<!-- requirements: docs/superpowers/requirements/2026-12-21-harness-loop-hardening-requirements.md (behaviour 6, DoD 16-20, frozen) -->
<!-- requirements-amendment: docs/superpowers/requirements/2026-12-22-context-compaction-requirements-amendments.md (A1, DoD 23-27, frozen) -->
<!-- design: docs/superpowers/specs/2026-12-22-context-compaction-design.md (rev 5, design gate PASSED 5/5) -->
<!-- plan: docs/superpowers/plans/2026-12-22-context-compaction-plan.md (rev 4, operator-approved 2026-12-22) -->
<!-- branch: feat/harness-loop-hardening -->
<!-- status: in-progress (approved, execution not started) -->
<!-- approved: 2026-12-22 (operator: "I approve plan rev 4"; execution handed to a new session) -->

## Canonical documents

- Requirements (frozen): `docs/superpowers/requirements/2026-12-21-harness-loop-hardening-requirements.md` (behaviour 6)
- Amendment (frozen): `docs/superpowers/requirements/2026-12-22-context-compaction-requirements-amendments.md` (A1)
- Design (rev 5): `docs/superpowers/specs/2026-12-22-context-compaction-design.md`
- Plan (rev 4): `docs/superpowers/plans/2026-12-22-context-compaction-plan.md`
- Handoff: `docs/handoffs/handoff-2026-12-22-context-compaction.md`
- Issue: #481

## Order

`WU-0 → WU-0b → WU-1 → WU-2 → WU-3 → WU-4 → WU-5 → WU-6 → WU-7 → WU-8 → WU-9`

The full plan text (per-unit RED tests, file scopes, Done-when table) lives in
the plan document above. This file is the pointer; `docs/context/execution-state.md`
tracks progress.

## Gate status

- **Design review gate: PASSED 5/5** — rounds 1–4, all five reviewers
  (`drg-architect`, `drg-cto`, `drg-security`, `drg-product`, `drg-designer`)
  approved design rev 5. Records in `docs/superpowers/specs/2026-12-22-context-compaction-gate-round{1..4}.md`.
- **Plan review gate: iteration limit reached (3 of 3)** — Scope & Alignment PASS
  (rounds 2 and 3); Feasibility and Completeness FAIL on 5 findings at round 3,
  all applied in rev 4 and **not re-reviewed**. Records in
  `docs/superpowers/plans/2026-12-22-context-compaction-plan-gate-round{1..3}.md`.
  The operator approved rev 4 on 2026-12-22 with these residual risks noted.

## Operator decisions recorded (2026-12-22)

1. **Scope**: phase 1 = frozen behaviour 6 (DoD 16–20) + amendment A1
   (prune old tool results before any summary, DoD 23–27).
2. **The distinct too-large failure cause lands now** (not deferred to
   behaviour 4), as **one generic text-carrying constructor** `CauseNamed Text`
   rather than one constructor per condition — WU-0b.
3. **WU-0 is a prerequisite** for behaviour 3's DoD 6/7, and deliberately does
   **not** claim DoD 10's `max_tokens` config key (the cap is an argument).
