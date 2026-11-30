# Active Plan
<!-- approved: 2026-11-30 -->
<!-- gate-iterations: 3 -->
<!-- user-approved: true -->
<!-- status: in-progress -->

Host-key first-use adoption: prompt once over the user's current interaction
medium, pin on approval, fail closed otherwise.

Canonical plan (full text, work units, DoD):
`docs/superpowers/plans/2026-11-30-host-key-first-use-adoption-plan.md`

Requirements: `docs/superpowers/requirements/2026-11-30-host-key-first-use-adoption-requirements.md`
Design (approved 5/5): `docs/superpowers/specs/2026-11-30-host-key-first-use-adoption-design.md`
Branch: `feat/host-key-first-use-adoption` (stacked on `feat/machine-crud-ui`, PR #366)
Execution: orchestrated (7 work units), user-selected 2026-11-30.

| WU | Title | Status | Commit |
|---|---|---|---|
| WU-1 | HostKeyAdoption core + compile-only caller adaptation | complete | a9270827 |
| WU-2 | Typed machine errors/renderers | complete | (pending commit) |
| WU-3 | Adoption-aware remote bootstrap (core) | complete | (pending commit) |
| WU-4 | Web/chat wiring (core) | in-progress | (pending commit) |
| WU-5 | CLI wiring (compile-only) | in-progress | — |
| WU-6 | Frontend prompt rendering | pending | — |
| WU-7 | Integration gate | pending | — |
