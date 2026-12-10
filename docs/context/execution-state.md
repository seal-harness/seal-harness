# Execution State — Machine SSH authentication

<!-- updated: 2026-12-10 (WU-1..WU-3 committed; WU-4 implemented, uncommitted) -->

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
| WU-4 password auth (backend) | IMPLEMENTED (uncommitted) | `MkPassword`, `mfcAuth`, authOptions, password CRUD/JSON, fail-closed runner |
| WU-5 frontend three tabs | NOT STARTED | depends on WU-4 JSON |
| WU-6 e2e three tabs | NOT STARTED | depends on WU-5 |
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

## Next step (WU-5)
WU-4 is implemented but **uncommitted**. It added:

- `MachineKey.MkPassword` with total projections and `machineNeedsVaultSecret`;
  `MachineFileConfig.mfcAuth` (additive `dioptional`), `machinePasswordVaultKey`,
  `secretVaultKey`, `RrUnknownAuth`/`UrrUnknownAuth` in both renderers.
- One `authOptions` owner for `BatchMode` (base prefixes dropped it); password
  arm renders password-only options; forwarding skips `-A`.
- `withMachineKeyRunner` now returns `Either Text RemoteRunner` and fails closed
  for a password machine with no stored password; `withDirectSecret` arms a
  typed password without writing the vault; all three session callers read the
  vault via `machineNeedsVaultSecret`.
- API: `auth`/`password`/`pending_key` parsing; non-empty password stored,
  empty keeps, switch-away and delete forget it; closed vault refuses; detail
  JSON gains `auth`/`password_set`/`key_seal_owned`; test handler derives
  `MkPassword`/`MkGenerated pending` and uses `withDirectSecret` for a typed
  password; boot warns on `auth:"password"` plus a key line.

Verification: `make build` OK, `make lint` -> `No hints`, new argv/runner/
password/JSON/resolution tests pass. Full `make test` still fails only on the
same 6 pre-existing failures (`VaultSpec` cross-handle freshness ×5,
`ModelSpec` ollama env ×1).

Next: WU-5 (frontend three tabs), which depends on WU-4's JSON contract. Commit
WU-4 first (operator approval), then start WU-5.

## Open decisions recorded
- "Use no key" on an existing machine clears the stored key; Save requires a test.
- A non-empty password replaces a stored one (withdraws the test pass); empty keeps.
