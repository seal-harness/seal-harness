# Execution State — Machine SSH authentication

<!-- updated: 2026-12-10 (WU-1..WU-6 committed; operator follow-up: host key in Test; WU-7 drafted) -->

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
| WU-6 e2e three tabs | COMPLETE | `5afe7801`; targeted machines + parity e2e 13 passed; human run still required |
| WU-7 docs/template/PR | PARTIAL | template updated; PR body drafted; `gh` unauthenticated so #436 not updated; human run pending |
| WU-8 host key in Test (operator follow-up) | IMPLEMENTED (uncommitted) | Test shows a fingerprint; only a matching confirm pins it; Add message removed |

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

## WU-8 (operator follow-up, 2026-12-10)
Operator: the Add form's "first session asks to trust the host key" line should
go, because Add is already gated on Test. The gap was real: Test refused an
unpinned key, so a brand-new machine could never satisfy the gate. Fixed by
moving trust into Test with an explicit confirmation:
- `POST .../test` returns `host_key {host, key_type, fingerprint}` when unpinned;
  a later test with `confirm_host_key: <that fingerprint>` re-probes, checks the
  fingerprint still matches, refuses a changed/self key, pins it in
  `exec-known-hosts`, and retries.
- The UI shows the fingerprint in a dialog; only "Trust this key and continue"
  retries with the confirmation. The Add form's old sentence is removed.
- Tests: frontend prompt/confirm flow; targeted e2e 13 passed.

## Next step (finish WU-7)
- Template: `config/templates/machines.toml` now documents `auth`, the three
  ways, ecdsa-only machine keygen, and the ed25519 warning, in the UI's words.
  The shipped-template spec passes.
- PR body: drafted at `/tmp/opencode/pr-436-body.md` (see the file; it includes
  the design/plan gate results, verification, the pre-existing askpass gaps, and
  the deploy-key follow-up). It is a draft for a human to review and apply.
- **Blocked:** `gh` is not authenticated in this environment (`gh auth login` or
  `GH_TOKEN` needed), so PR #436's body was not updated. Everything else is in
  the branch.
- **Not ready:** a human must run the change (including e2e) before the PR is
  marked ready. The recorded e2e run is an agent run, not a human run.
- Learnings: `docs/context/session-reviews/2026-12-10-machine-ssh-auth.md`
  (the PEM-armor test gap, the Add-gating e2e ripple, full-e2e noise).

Commit WU-7 once the operator has reviewed the PR draft and updated #436.

## WU-4 summary (committed d96d428a)
It added `MkPassword`; `mfcAuth`; `authOptions` as the one BatchMode owner;
`withMachineKeyRunner` fail-closed + `withDirectSecret`; password CRUD/JSON; and
the boot warning. Full `make test` still fails only on the same 6 pre-existing
failures (`VaultSpec` ×5, `ModelSpec` ×1).

## Open decisions recorded
- "Use no key" on an existing machine clears the stored key; Save requires a test.
- A non-empty password replaces a stored one (withdraws the test pass); empty keeps.
