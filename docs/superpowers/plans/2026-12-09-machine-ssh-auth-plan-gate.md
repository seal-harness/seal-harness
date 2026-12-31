# Plan Review Gate — machine SSH authentication

**Plan**: `docs/superpowers/plans/2026-12-09-machine-ssh-auth-plan.md`
**User request**: implement the five frozen changes in the 2026-12-09 requirements
delta, following the mandatory workflow (design → 5-agent gate → plan → 3-reviewer
gate → operator picks execution approach → TDD implementation).

## Process disclosure, again

The gate requires three **fresh, isolated** `Task()` reviewers. This session is
`role: leaf` and cannot spawn subagents, so I ran the three passes myself, in
sequence, with the plan read fresh each time. That is weaker than the gate
specifies, and it is why the findings below lean on `file:line` verification
rather than judgement: a finding I can point at in the source is not a matter of
my opinion.

**Status: the plan gate is NOT passed.** Both gates require a session with the
`orchestrator` role.

## Reviewer 1 — Feasibility

| # | Finding | Verdict |
|---|---|---|
| F1 | Every file path in the plan exists (`Machines.hs`, `Migrate.hs`, `API.hs`, `Types.hs`, `Workdir.hs`, `Remote.hs`, `AgentMetaCache.hs`, `Agent.hs`, the five frontend files, `15-machines.spec.ts`, `config/templates/machines.toml`). Verified by `git ls-files` / `grep`. | PASS |
| F2 | **BLOCKING (fixed)**: `MachineFileConfig` is constructed in **five** places, not the two the first draft implied. Adding `mfcAuth` breaks them all; `Migrate.hs:485` is a *second* codec that would otherwise silently drop the field on a migrated machine. | FAIL → fixed |
| F3 | **BLOCKING (fixed)**: the test handler builds `storedKey` from `mfcKey` alone (`API.hs:2484–2491`). As written, a password machine is tested as `MkNone` and falls back to ssh's own methods. Done-when 8 was unimplementable as planned. | FAIL → fixed |
| F4 | **BLOCKING (fixed)**: the plan said `Route.hs` "if routing is table-driven". Verified it is not — routes are matched inline in `API.hs:396–430`. Hedged language removed. | FAIL → fixed |
| F5 | Dependency order is sound: WU-1 and WU-2 are independent; WU-3 needs WU-1; WU-4 needs no WU; WU-5 needs WU-4's JSON contract; WU-6 needs WU-5 and `frontend/dist`. | PASS |
| F6 | `ssh-keygen`-dependent tests need `pendingWith` guards, as `ApiTestHarness.hs:451` already does. Plan says so. | PASS |

**Verdict: FAIL on first draft (F2, F3, F4), PASS after revision.**

## Reviewer 2 — Completeness

| # | Finding | Verdict |
|---|---|---|
| C1 | All twelve "Done when" items map to a work unit (table at the end of the plan). | PASS |
| C2 | Every work unit names how it is verified (`make test` / `make frontend-test` / `make e2e` / `make check`). | PASS |
| C3 | Edge cases are enumerated where they bite: stale/malformed token, abandoned form, vault-closed create, encrypted ed25519, unknown `auth`, switching away from password, empty password field. | PASS |
| C4 | **Fixed**: Done-when 6 ("An encrypted ed25519 key warns without being asked for its passphrase") was only implicit in WU-2; it is now an explicit named test. | PASS after fix |
| C5 | Cross-file integration is named: the 18 files that pattern-match `MachineKey`, the `seal.css` → `e2e/fixtures/seal.css` copy that `make check-agents` diffs, and the golden `error-codes.json`. | PASS |
| C6 | Backward compatibility: `auth` is `dioptional`, absent means `key`, so old files and old binaries both work. Plan states it. | PASS |
| C7 | **Fixed**: the plan did not say that a human must *run* the change before the PR is marked ready — the session brief requires it and "tests pass" does not satisfy it. Added to WU-6/WU-7. | PASS after fix |

**Verdict: PASS after C4/C7 fixes.**

## Reviewer 3 — Scope & Alignment

| # | Finding | Verdict |
|---|---|---|
| S1 | Every one of the five requested changes is planned; nothing else is built. | PASS |
| S2 | No item implements anything from the baseline's "Out of scope": no rotation, no multiple keys, no jump hosts, no strength policy, no keyboard-interactive, no `~/.ssh/config` ownership, no `identity` migration, no deploy-key algorithm change. | PASS |
| S3 | Nothing in the "Done when" list is under-scoped: the table maps all twelve. | PASS |
| S4 | Complexity is proportional: the largest unit (WU-4) is large because a new auth method genuinely touches every total function over `MachineKey`; that is the type doing its job, not over-engineering. | PASS |
| S5 | Simpler alternative considered and rejected with reasons: prompting at save time via `ASK_HUMAN` (rejected — not session-scoped); a server-side pending registry (rejected — a restart orphan and needs GC); `ssh-keygen -l` for the algorithm (rejected — subprocess on a request path, and human-formatted output). | PASS |

**Verdict: PASS.**

## Consolidated

| Reviewer | Round 1 | Round 2 |
|---|---|---|
| Feasibility | FAIL (F2, F3, F4) | PASS |
| Completeness | FAIL (C4, C7) | PASS |
| Scope & Alignment | PASS | PASS |

Seven blocking findings, all fixed in the plan; three of them (F2, F3, C7) were
things that would have shipped as broken or incomplete work. No finding added
scope.

**Gate status: NOT PASSED — reviewers were not independent (see disclosure).**
