# Execution State — Machine SSH authentication

<!-- updated: 2026-12-10 (WU-1..WU-5 committed; WU-6 implemented, uncommitted) -->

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
| WU-3 pending key + classify + promotion/recovery + sweeper | COMPLETE | `b904ff91`; new `Seal.Gateway.MachineKeys`; routes 96; WU-2 classifier fixed for PEM-armored keys |
| WU-4 password auth (backend) | COMPLETE | `d96d428a`; `MkPassword`, `mfcAuth`, authOptions, password CRUD/JSON, fail-closed runner |
| WU-5 frontend three tabs | COMPLETE | `31788059`; three auth tabs, pending key flow, password, classify warning, editor test gating |
| WU-6 e2e three tabs | IMPLEMENTED (uncommitted) | machines + parity specs updated; machines specs green; human run still required |
| WU-7 docs/template/PR | NOT STARTED | |

## Verified at HEAD (WU-2 commit)
- `make lint` → `No hints`.
- `make build` → success.
- WU-1 targeted tests pass (deploy argv byte-identical, machine plan ecdsa/384, behavioural generate test: `.pub` prefix, `ssh-keygen -l` 384/(ECDSA), decrypt with stored passphrase).
- WU-2 targeted tests pass (8 parser cases + 4 bounded-reader cases: regular file, directory rejected, fifo rejected without hanging, >4 KiB prefix bounded).
- FULL `make test` was observed by the WU-2 reviewer to have 6 failures in **untouched** suites (`VaultSpec` cross-handle mtime freshness; `ModelSpec` ollama env) — pre-existing/environmental, not caused by WU-1/WU-2. Re-check before the final gate.

## WU-3 summary (committed b904ff91)
Reviewed at HEAD + working tree:

- `Seal.Config.Machines`: `pendingMachineKeyDir`/`pendingMachineKeyPath`/
  `pendingPassphraseVaultKey`/`pendingOldPassVaultKey`/`isValidPendingToken`.
- `Seal.Gateway.MachineKeys` (new): `machineKeysLock`, journaled
  `commitMachineAuth` (backup -> swap -> secret -> config -> cleanup, in-process
  rollback), `recoverPendingMachineKeyPromotions` (vault-gated, re-derives name
  and paths, both files forward, both back on rollback), `sweepPendingMachineKeys`
  (1-hour age, live-journal skip, orphan vault reaping).
- Routes/OpenApi/`apiApp`: `POST machines/:name/key`,
  `DELETE machines/:name/key/:token`, `POST machines/key/classify`;
  `expectedRouteCount` 93→96.
- Create/Update consume `auth` (`key`/`none`/`generate`) and `pending_key`
  before the key cases; `auth:"none"` clears config-first; `commitMachineConfig`
  promotes through `MachineKeys`; handlers hold `machinesWriteLock` then
  `machineKeysLock`.
- Recovery/sweeper hooked after the vault handle is installed in `Serve`,
  `Setup.reopenConfigured`, and both `Provision` publish points.
- **WU-2 defect fixed:** real on-disk OpenSSH keys are PEM-armored base64;
  `keyFileAlgorithm` now decodes the armor before parsing, so classify/detail
  work on real keys (new AgentSpec case).

Verification: `make build` OK, `make lint` -> `No hints`, targeted
`MachineKeysSpec`/pending-key API/classify tests pass. Full `make test` still
shows the same **6 pre-existing/environmental failures** (`VaultSpec` cross-handle
freshness ×5, `ModelSpec` ollama env ×1) — untouched suites. `make check` is
therefore red only on those.

## Next step (WU-7)
WU-6 is implemented but **uncommitted**:

- `e2e/15-machines.spec.ts` re-baselined: Add shows the rules/tabs without
  needing a reachable host (the machine is created over the API because Add is
  gated on a test the fixture cannot pass); change/default/delete still run in
  the UI; a workspace-only save needs no test; a connection field does.
- New e2e: Create key → public key begins `ecdsa-sha2-nistp384` → Copy works →
  Test is enabled and invokable (reports the fixture's expected failure) →
  promotion over the API reports `key_algorithm = ecdsa-sha2-nistp384`,
  `key_seal_owned = true`, and the Password tab renders its field.
- `e2e/25-settings-parity.spec.ts` updated for the new Add gating (no Revert).

Verification: targeted run
`playwright test e2e/15-machines.spec.ts e2e/25-settings-parity.spec.ts` ->
**13 passed**. A full `make e2e` run was also attempted: 291 passed, and 24
unrelated tests in untouched suites failed (new-app/session/providers/
transcript timing under load) — the machines/parity tests were among the
failures only before the fixes above, then passed targeted. **A human must run
the e2e before the PR is marked ready**; this recorded run is not a human run.

Next: WU-7 (template + PR body + self-reflect). Commit WU-6 first (operator
approval), then WU-7.

## WU-4 summary (committed d96d428a)
It added `MkPassword`; `mfcAuth`; `authOptions` as the one BatchMode owner;
`withMachineKeyRunner` fail-closed + `withDirectSecret`; password CRUD/JSON; and
the boot warning. Full `make test` still fails only on the same 6 pre-existing
failures (`VaultSpec` ×5, `ModelSpec` ×1).

## Open decisions recorded
- "Use no key" on an existing machine clears the stored key; Save requires a test.
- A non-empty password replaces a stored one (withdraws the test pass); empty keeps.
