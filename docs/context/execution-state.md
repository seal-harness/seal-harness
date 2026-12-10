# Execution State — Machine SSH authentication

<!-- updated: 2026-12-10 (WU-1 and WU-2 committed; WU-3 next) -->

## Task
- Requirements (frozen): `docs/superpowers/requirements/2026-12-09-machine-ssh-auth-requirements.md`
- Design (5-agent gate PASSED): `docs/superpowers/specs/2026-12-09-machine-ssh-auth-design.md`
- Plan (plan-review gate PASSED 3/3): `docs/superpowers/plans/2026-12-09-machine-ssh-auth-plan.md`
- Branch: `feat/machine-ssh-key` · PR #436 (draft)
- Method: Orchestrated execution (operator choice, continuous)

## Work Unit Status
| WU | Status | Commit / notes |
|----|--------|----------------|
| WU-1 keygen (ecdsa-384) | COMPLETE | `18fe4008`; adversarial review PASS |
| WU-2 keyFileAlgorithm + bounded reader + key_algorithm | COMPLETE | `4020f148`; adversarial review PASS |
| WU-3 pending key + classify + promotion/recovery + sweeper | NOT STARTED | next |
| WU-4 password auth (backend) | NOT STARTED | depends on WU-3 |
| WU-5 frontend three tabs | NOT STARTED | depends on WU-4 JSON |
| WU-6 e2e three tabs | NOT STARTED | depends on WU-5 |
| WU-7 docs/template/PR | NOT STARTED | |

## Verified at HEAD (WU-2 commit)
- `make lint` → `No hints`.
- `make build` → success.
- WU-1 targeted tests pass (deploy argv byte-identical, machine plan ecdsa/384, behavioural generate test: `.pub` prefix, `ssh-keygen -l` 384/(ECDSA), decrypt with stored passphrase).
- WU-2 targeted tests pass (8 parser cases + 4 bounded-reader cases: regular file, directory rejected, fifo rejected without hanging, >4 KiB prefix bounded).
- FULL `make test` was observed by the WU-2 reviewer to have 6 failures in **untouched** suites (`VaultSpec` cross-handle mtime freshness; `ModelSpec` ollama env) — pre-existing/environmental, not caused by WU-1/WU-2. Re-check before the final gate.

## Next step (WU-3)
Follow `docs/superpowers/plans/2026-12-09-machine-ssh-auth-plan.md` WU-3:
new `Seal.Gateway.MachineKeys` (`.pending` dir, token `^[0-9a-f]{32}$`,
`machineKeysLock`, journaled promotion/recovery, sweeper), three routes
(`POST machines/:name/key`, `DELETE machines/:name/key/:token`,
`POST machines/key/classify`) in `Route.hs` + `OpenApi.hs` + `apiApp`, raise
`ApiRouteSpec.expectedRouteCount` 93→96, and hook recovery at the vault-handle
install points in `Serve`/`Setup`/`Provision`. WU-3 must be `make check`-green
before WU-4; it must not import `Seal.Gateway.*`.

## Open decisions recorded
- "Use no key" on an existing machine clears the stored key; Save requires a test.
- A non-empty password replaces a stored one (withdraws the test pass); empty keeps.
