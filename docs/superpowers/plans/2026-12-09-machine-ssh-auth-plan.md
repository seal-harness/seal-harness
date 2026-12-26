# Machine SSH authentication — implementation plan

**Design**: `docs/superpowers/specs/2026-12-09-machine-ssh-auth-design.md`
(revised after gate rounds 1–3; the five-agent design gate PASSED 2026-12-10).
**Requirements**: `docs/superpowers/requirements/2026-12-09-machine-ssh-auth-requirements.md`
(frozen delta) over `…2026-12-08-machine-ssh-key-requirements.md`.
**Branch**: `feat/machine-ssh-key` · **PR**: #436 (draft).

Execution rule for every work unit: TDD (failing test first), `make check`
green, never `--no-verify`, never force-push. Haskell runs only through
`make`/`nix develop`.

---

## Work units

```
WU-1 keygen ─┐
             ├─→ WU-3 pending key + classify ─→ WU-4 password ─┐
WU-2 parse ──┘                                                 ├─→ WU-5 frontend ─→ WU-6 e2e ─→ WU-7 PR
```

WU-4 depends on WU-3's `pendingPassphraseVaultKey`/`pendingMachineKeyPath` (the
test path derives a pending `MkGenerated`), so WU-3 runs first. WU-3 and WU-4
also both edit `Gateway/API.hs`, `Config/Machines.hs` and `ApiSpec.hs`; they are
not worktree-independent — sequence them or share a worktree.

### WU-1 — `generateMachineKey`, and the machine path stopped being able to be ed25519

**Files**: `src/Seal/Gateway/API.hs`, `test/Seal/Gateway/ApiSpec.hs` (or a new
`test/Seal/Gateway/MachineKeygenSpec.hs` + `test/Main.hs` + the test-suite
`other-modules` entry in `seal-harness.cabal`).

**DoD**

- [ ] `KeygenPlan` (`kpAlgArgs`, `kpCommentPrefix`) + pure `keygenArgv` + private
      `generateKeypairWith`. `deployKeygenPlan = KeygenPlan ["-t","ed25519"]
      "seal-deploy-key-"`; `keygenArgv deployKeygenPlan …` equals today's argv
      byte-for-byte (`-C "seal-deploy-key-" <> id`).
- [ ] `machineKeygenPlan = KeygenPlan ["-t","ecdsa","-b","384"]
      "seal-machine-key-"`; `generateMachineKey = generateKeypairWith
      machineKeygenPlan`, no algorithm parameter.
- [ ] Export `KeygenPlan(..)`, `generateMachineKey`, `keygenArgv`,
      `machineKeygenPlan`, `deployKeygenPlan` (the structure test constructs
      assertions from the fields).
- [ ] `generateKeypairWith` uses `getRandomBytes` (`Seal.Security.Crypto`), not
      `randomByteString`; base64 as today. Remove the now-unused
      `randomByteString` helper and its `replicateM`/`randomRIO` imports, which
      would otherwise fail `-Wall -Werror`.
- [ ] The `key=""` generate branch in `resolveMachineKeyOnSave` uses
      `generateMachineKey`; the Create-key endpoint (WU-3) is the other machine
      site. No machine handler calls `generateDeployKey`.
- [ ] Test: `.pub` starts `ecdsa-sha2-nistp384`; `ssh-keygen -l` reports `384`
      and `(ECDSA)`; the `.pub` blob's algorithm agrees. Do **not** run
      `ssh-keygen -y -P ''` on the generated key — it is encrypted with a random
      passphrase and would fail; pass the stored passphrase (`-P <pass>`) if the
      private-side blob is needed. `pendingWith`-guarded.
- [ ] Structure/argv guard **on the plan, not the alias**: `machineKeygenPlan`
      contains `ecdsa`/`384`, not `ed25519`; `generateMachineKey` is
      `generateKeypairWith machineKeygenPlan`; `keygenArgv machineKeygenPlan …`
      has `-t ecdsa -b 384`; `generateDeployKey` has only the two deploy sites.
- [ ] Update `ApiSpec.hs`'s `key=""` test (`ssh-ed25519` at ~`:9292`) to
      `ecdsa-sha2-nistp384`.

**Verify**: `make test`, `make lint`.

### WU-2 — `keyFileAlgorithm` and the bounded classifier

**Files**: `src/Seal/Tools/Ssh/Agent.hs`, `test/Seal/Tools/Ssh/AgentSpec.hs`,
`src/Seal/Gateway/API.hs` (bounded read + detail JSON).

**DoD**

- [ ] `keyFileAlgorithm :: ByteString -> Maybe Text` — pure; parses
      `openssh-key-v1\0`, ciphername, kdfname, kdfoptions, nkeys, then the
      length-prefixed public-key blob's first field. `Nothing` otherwise. Add it
      to `Seal.Tools.Ssh.Agent`'s export list (`Agent.hs:4-17`) and import it
      explicitly in `API.hs`.
- [ ] Tests: unencrypted ed25519, **encrypted** ed25519, ecdsa-384, ecdsa-256,
      legacy PEM RSA, junk, truncated, empty.
- [ ] Bounded-read helper: regular file only, capped prefix (~4 KiB); the pure
      type is the no-subprocess guarantee (comment, not a runtime assertion).
      Test the reader: a directory and a fifo are rejected, and a file larger
      than the cap is truncated to the prefix (no hang, bounded).
- [ ] No `ssh-keygen -y -P ''` on this path; a comment says why (hangs on an
      encrypted key with stdin open, exit 124).
- [ ] `machineDetailJson` gains `"key_algorithm"` (null when none/unclassifiable);
      stays pure — the handler passes the value. `localDetailJson` gains it as
      null. (The `auth`/`password_set`/`key_seal_owned` fields are WU-4's; WU-2
      owns only `key_algorithm` so the two units do not both edit the same
      builder.)

**Verify**: `make test`, `make lint`.

### WU-3 — Pending key: Create, Discard, classify, journaled promotion, sweeper

**Files**: `src/Seal/Gateway/MachineKeys.hs` (**new module**: pending paths,
journal, `machineKeysLock`, `commitMachineAuth`, recovery, sweeper),
`src/Seal/Gateway/API.hs`, `src/Seal/Config/Machines.hs`,
`src-gateway-types/Seal/Gateway/Types/Route.hs`, `src/Seal/Gateway/OpenApi.hs`,
`src/Seal/Gateway/ApiError.hs` (only if a new code is added — classify and Create
can use `ErrBadRequest`; no golden change is expected), `src/Seal/Command/Serve.hs`,
`src/Seal/Gateway/Setup.hs`, `src/Seal/Vault/Provision.hs`,
`test/Seal/Gateway/ApiSpec.hs`, `test/Seal/Gateway/ApiRouteSpec.hs`,
`test/Seal/Gateway/MachineKeysSpec.hs`, `test/Main.hs`,
`seal-harness.cabal` (library `exposed-modules` + test-suite `other-modules`),
`test/golden/gateway/error-codes.json`.

WU-3 is **self-contained and `make check`-green before WU-4**: it parses and acts
on `auth`/`key`/`pending key` only. It does **not** introduce `mfcAuth`,
`machinePasswordVaultKey`, or `password` parsing — those are WU-4's.

Dependency direction: `Seal.Gateway.MachineKeys` imports **no**
`Seal.Gateway.*` module (not `API`, `Setup`, `Serve`, `Provision`) — reusing
`ApiDeps` there would cycle. It takes `SealPaths` plus a
`VaultRuntime`/`VaultHandle` (from `Seal.Vault.Commands`/`Seal.Security.Vault`).
`commitMachineAuth` takes the **fully-formed `MachineFileConfig`** built by the
API handler (it just saves and promotes that record), so when WU-4 adds `mfcAuth`
the handler sets it and `MachineKeys` needs no change. The lock order is `machinesWriteLock` → `machineKeysLock`;
`Seal.Vault.Provision` imports `MachineKeys`, never the reverse.

**DoD**

- [ ] `pendingMachineKeyDir = machineKeysDir </> ".pending"` (dot-dir, impossible
      via `mkMachineName`), `pendingMachineKeyPath`, `pendingPassphraseVaultKey`,
      `pendingOldPassVaultKey`, `isValidPendingToken` (`^[0-9a-f]{32}$`),
      validated on **every** use.
- [ ] Create uses `generateToken 16`; writes `.pending/<token>` + `.pub`;
      passphrase under `machine-pending-key-passphrase:<token>`.
- [ ] `POST /api/machines/:name/key` → `201 {pending_key, public_key}`; name via
      `mkMachineName`; need not exist; vault closed → refuse, no unencrypted key.
- [ ] `DELETE /api/machines/:name/key/:token` → `204`; deletes keyfile, `.pub`,
      pending vault entry.
- [ ] `POST /api/machines/key/classify` `{key}` → `{key_algorithm}`; **rejects a
      path under `spHome`**; bounded regular-file read; no vault/subprocess.
- [ ] Routes in `Route.hs` (`SealRoute`, `routeMeta`, `allRoutes`), `apiApp`
      dispatch, and `OpenApi.hs`; `key/classify` cannot collide with `:name/key`.
      `test/Seal/Gateway/ApiRouteSpec.hs` hardcodes `expectedRouteCount` (93) and
      asserts `length allRoutes`; raise it by the three new routes (→ 96) in the
      same unit, or `make test` fails.
- [ ] `Seal.Gateway.MachineKeys` owns `machineKeysLock`; the API CRUD handlers
      take it, and `Serve`/`Setup`/`Provision` call recovery under it, so recovery
      never races a save.
- [ ] `commitMachineAuth` performs the journaled three-store promotion of design
      §3.4 (phases started/backed-up/swapped/secret, config write, cleanup) with
      in-process rollback. It **always backs up the current
      `machinePassphraseVaultKey name`** to `pendingOldPassVaultKey token` before
      overwriting it — including an encrypted *supplied* key, not only a
      Seal-owned file — and rolls back to it.
- [ ] `recoverPendingMachineKeyPromotions` re-validates token/name (never trusts a
      path in the journal), **completes both the keyfile and `.pub`** on forward
      and moves both back on rollback, deletes `machinePassphraseVaultKey` when no
      prior passphrase existed, probes usability with `vhList`, and **defers,
      deleting nothing, when the vault is closed/locked**.
- [ ] Recovery is invoked from the vault-handle install points — `Serve` (after
      `newIORef`), `Setup.reopenConfigured` (after `writeIORef (seHandleRef env)`),
      `Provision` (after create) — as well as before each Create/Save. "Open" is a
      successful `vhList`/`vhGet`, not a non-`Nothing` ref.
- [ ] Clearing (`auth:"none"`) is **config-first**: set `mfcKey = Nothing`, save
      `machines.toml`, then best-effort delete the Seal-owned
      keyfile/`.pub`/`machinePassphraseVaultKey`; never a user path; no journal.
      (WU-4 additionally clears `mfcAuth` and deletes the password.)
- [ ] `resolveMachineKeyOnSave`/`commitMachineAuth` consume `pending_key` and the
      `auth` intent **before** the `key` cases. `handleMachineCreate` and
      `handleMachineUpdate` parse `auth`/`key`/`pending_key` explicitly (not
      `password` — that is WU-4), and `handleMachineUpdate`'s `mKeyToResolve`
      (`API.hs:2324-2332`) fires on `auth`/`pending_key`, not only
      `key`/`key_passphrase`, so a PUT with only `{auth:'generate', pending_key}`
      promotes.
- [ ] `POST /api/machines/key/classify` canonicalises (`realpath`) then rejects
      paths under `spHome` before the bounded read.
- [ ] Sweeper `sweepPendingMachineKeys` runs under the lock, after recovery, scans
      only `.pending/`, deletes token-named files + `.pub` + vault entry older
      than 1 hour, **skips tokens with a live journal**, also reaps orphaned
      `machine-pending-key-passphrase:<token>` **and**
      `machine-pending-oldpass:<token>` entries with no matching file via
      `vhList`, and never touches a non-token name or anything outside `.pending/`.
      Forward recovery must run the full step-7 cleanup (delete the pending and
      oldpass vault keys, the `old-<token>` files, the journal, and the pending
      `.pub`) so no secret or journal is left behind.
- [ ] Test: Create key with the vault closed refuses with the delta's wording and
      writes no keypair; classify returns an algorithm for an ed25519 path, null
      for junk, 400 for a path under `spHome` (canonicalised), and writes
      nothing/opens no vault.
- [ ] Test: create → pending artefacts exist, machine's own vault key does not.
- [ ] Test: save → final artefacts exist, pending gone, passphrase moved.
- [ ] Test: **abandon** → stored keyfile/passphrase byte-identical, old key still
      resolves (Done-when 10).
- [ ] Test: replacement over a Seal-owned key; a simulated crash at each phase
      rolls back or forward deterministically (rollback moves the new final key
      and `.pub` back **before** restoring `old-<token>`, so nothing is
      clobbered); vault-closed recovery defers and does nothing.
- [ ] Test: a journal naming an out-of-tree/failed-`mkMachineName` path is
      ignored (the name is re-derived and validated, never trusted).
- [ ] Test: bad token refused; a machine named `pending` keeps its working key
      through Create and the sweeper.
- [ ] Test: auth-less `{key:""}` still generates (old-client compatibility);
      auth-bearing `{auth:'none'}` clears the stored key config-first, deleting
      only Seal-owned files + passphrase and never a user-supplied path.
- [ ] Test: `PUT` with only `{auth:'generate', pending_key:<token>}` (no `key`
      field) promotes, and `POST` (Add) promotes the same way; a crash at each
      promotion phase recovers; a vault-closed recovery defers and recovers after
      the handle is installed.

**Verify**: `make test`, `make lint`.

### WU-4 — Password authentication (backend)

**Files**: `src/Seal/Tools/Exec/Types.hs`, `src/Seal/Config/Machines.hs`,
`src/Seal/Config/Migrate.hs`, `src/Seal/Tools/Exec/Remote.hs`,
`src/Seal/Session/AgentMetaCache.hs`, `src/Seal/Session/Workdir.hs`,
`src/Seal/Session/Machine.hs`, `src/Seal/Tools/Exec/Machine.hs`,
`src/Seal/ISA/Ops/Machine.hs`, `src/Seal/Gateway/API.hs`,
`src/Seal/Gateway/ApiError.hs` if a code is needed, plus `TypesSpec`,
`MachinesSpec`, `RemoteSpec`, `AgentMetaCacheSpec`, `WorkdirSpec`, `ApiSpec`,
`MachineSpec`, `test/Seal/ISA/Ops/MachineSpec.hs`, and
`test/Seal/Tools/Exec/LogRedactionSpec.hs`.

**DoD**

- [ ] `MachineKey` gains `MkPassword Text`; projections total; add
      `machineNeedsVaultSecret` in `Types.hs` and `secretVaultKey` in
      `Config/Machines.hs` (it needs `machinePassphraseVaultKey`; `Types` must not
      import `Machines`). `LogRedactionSpec` gains a `MkPassword` case and a
      `MachineKey` `Show` assertion.
- [ ] WU-4 **owns** the additive `mfcAuth` field, `machinePasswordVaultKey`, and
      `password` request parsing/store/delete (WU-3 deliberately did not add
      them). `mfcAuth` in `machineFileCodec`/`MachineFileConfig`; `resolveKey`
      maps `auth="password"` → `MkPassword (machinePasswordVaultKey name)`;
      unknown → `RrUnknownAuth`. Add `UrrUnknownAuth` and update **both**
      `Session/Machine.hs` and `ISA/Ops/Machine.hs` `renderUnusableReason`, plus
      both specs (build break under `-Werror`). Golden updated.
- [ ] **The five `MachineFileConfig` sites** updated — `Machines.hs:235`,
      `Migrate.hs:485` (positional; carry `auth` as `pure Nothing`),
      `API.hs:2186`, `API.hs:2336`, `API.hs:2509` — plus the test constructors
      (`MachinesSpec.hs:263,278,403,497`, `Session/MachineSpec.hs:170`).
- [ ] Handlers **persist the intent**: `auth="password"` writes
      `mfcAuth = Just "password"`, every other auth writes `Nothing`.
- [ ] Session callers (`Workdir.hs:285,413,501`) read the vault when
      `machineNeedsVaultSecret (scKey sshCfg)`; `withMachineKeyRunner` returns
      `Either Text RemoteRunner` and **fails closed for `MkPassword`** with a
      missing secret. Both probe sites use `keyNeedsPassphrase'`; `MkSupplied`
      still probes.
- [ ] Shared `authOptions :: MachineKey -> [(String,String)]` used by
      `sshExecArgv`, `sshExecArgvForwarding`, `rsyncRshString`; **remove the
      unconditional `BatchMode=yes` from all three base prefixes**. Password arm
      exactly per design §4.2, no `-i`; forwarding builder skips `-A` for
      `MkPassword`; key arms keep today's `-i` exclusivity; the askpass rewrite
      flips `BatchMode` for key modes only.
- [ ] Preserve `-C "seal-deploy-key-" <> id` (now via `keygenArgv`); correct the
      wrong doc comment at `:5973`.
- [ ] CRUD accepts `auth`/`password`: non-empty → `vhPut
      (machinePasswordVaultKey name)`; empty/absent → keep; switch away →
      `vhDelete` (warning, save succeeds); delete machine → `vhDelete` password
      and passphrase. A non-empty password with a closed vault is **refused**
      (never saved plaintext), with a test (constraint 4).
- [ ] `localDetailJson` also emits `auth`/`password_set`/`key_seal_owned`/`key_algorithm`
      as nulls, so the WU-5 decoder sees a consistent shape; the decoder tolerates
      a missing field regardless.
- [ ] `machineDetailJson` gains `auth`, `password_set`, `key_seal_owned` (WU-4
      owns these; `key_algorithm` is WU-2's); never a password value.
      `password_set` is derived from `mfcAuth` (so it is still reported when the
      vault is closed). `key_seal_owned` is `isUnder (machineKeysDir paths) keyfile`
      computed by the handler — **not** `keyIsSealOwned`, which is `False` for the
      stored `MkSupplied` shape; a test seeds a stored Seal-generated **ed25519**
      key and asserts the warning plus the Create-key affordance (Done-when 5).
      The test handler derives `storedKey` from the auth
      intent; the test body accepts `auth`/`password`/`pending_key`; a typed
      password uses `withDirectSecret` **instead of** `withMachineKeyRunner`
      (bypassing the fail-closed stored-secret gate, since the secret is in the
      request); a pending key uses `pendingPassphraseVaultKey token`; password
      with no stored/typed value → 400.
- [ ] A boot warns once for `auth:"password"` with a `key` line, with a test.
- [ ] Tests 8–14 of the design (rendered `ssh -G` with `-F /dev/null`; unchanged
      key argv; vault write/keep/delete; JSON contract; host-key case with the
      helper not invoked; boot resolution of `auth` after a form save and with no
      vault/IO; `RrUnknownAuth`/`UrrUnknownAuth`; pre-save password/pending).

**Verify**: `make test`, `make lint`. Split at the `MachineKey`-arm boundary if
needed (type + argv first, persistence + CRUD second) and re-run the gate on the
second half.

### WU-5 — Frontend: three tabs

**Files**: `frontend/src/core/machines/machines.ts`,
`frontend/src/core/api/machines.ts`,
`frontend/src/ui/machines/MachineFields.tsx`, `MachineEditor.tsx`,
`NewMachineEditor.tsx`, `frontend/src/styles/app.css` (NOT `seal.css`), plus
`machines.test.ts`, `MachineEditor.test.tsx`.

**DoD**

- [ ] `AuthMode = 'key'|'generate'|'password'`; `MachineForm` per design §6.1
      (`keySealOwned`, `keyAlgorithm`, `pendingKey`, `password`,
      `passwordRevision`, `clearKey`); `authField` replaces `keyField`;
      `machineChanged` per design.
- [ ] `SshAuthentication` in `MachineFields.tsx`, both editors,
      `RawJsonDialog.tsx` tab semantics; one tabpanel following the selected tab;
      unselected fields not rendered.
- [ ] All states: empty / created / busy / vault-closed / error / ed25519-warning
      / disabled / long-key-wrap (`textarea mono`).
- [ ] `PassphrasePrompt` moves into the Existing key tab; `key_passphrase`
      unchanged.
- [ ] Stored Seal-generated key: `formOfMachine` uses the stored path,
      `keySealOwned` from detail; the tab shows the path, the ed25519 warning, and
      a Create key affordance; Test against the stored key is allowed; an
      unrelated edit does not clear it.
- [ ] Password: `type=password`, `autoComplete=new-password`; cleared on tab
      leave; `password_set` shows "A password is stored"; non-empty replacement
      withdraws the pass (via `passwordRevision`); empty keeps; invalid when no
      stored and no value ("Enter a password.").
- [ ] "Use no key" → `auth:'none'` (existing) / no key (Add); "Create a different
      key" DELETEs the old pending token first; Test disabled in `generate` until
      a pending key exists.
- [ ] Both editors send the unsaved probe on Test; the editor probe excludes
      `workspace`/default; reason text from the shared constant via
      `aria-describedby`.
- [ ] `local` renders no section.
- [ ] Detail decoder gains `auth`, `key_algorithm`, `password_set`,
      `key_seal_owned`; classify call wired (debounced) for the typed path.
- [ ] Tests 15–21 of the design.
- [ ] `tsc` clean, `frontend-test` green; styles in `app.css` only.

**Verify**: `make frontend-test`, then `make check`.

### WU-6 — e2e for the three tabs

**Files**: `frontend/e2e/15-machines.spec.ts`.

**DoD**

- [ ] Re-baseline the existing walkthrough against the real file (it presses no
      `Make a key`; the earlier plan's claim was stale). Update it for the tabs.
- [ ] New: Make new key → Create key → public key begins
      `ecdsa-sha2-nistp384` → Copy works → `key_algorithm` reported → Test is
      enabled and invokable. The fixture has no sshd and uses unreachable hosts,
      so a real "connection passes" is **not** claimed by e2e; it is covered by
      backend test 10 and a recorded human run. Do not invent an sshd fixture.
- [ ] Exercise all three tabs (visibility + one input each). Same fixture limit
      for password auth; record tab-level coverage plus backend test 10 as the
      Done-when 7/12 evidence.
- [ ] **A human runs it**; recorded in the PR.

**Verify**: `make e2e`.

### WU-7 — Docs, template, PR

**Files**: `config/templates/machines.toml`, PR #436 body.

**DoD**

- [ ] Template documents `auth`, the three ways, ecdsa-only generation, and the
      ed25519 warning — matching the UI's words.
- [ ] PR body: what changed, why, verified facts, the design-gate result and the
      human-run e2e status (not the same as `make e2e` green), the pre-existing
      `runRemoteBytes`/`Stream` and `rsyncTransferIO` askpass gaps, and the
      deploy-key algorithm follow-up not done.
- [ ] `self-reflect`, then update PR #436. Not ready until a human has run it.

---

## Coverage of the delta's "Done when"

| # | Covered by |
|---|---|
| 1 Create key button, no key before | WU-3, WU-5 |
| 2 public key + Copy before save | WU-3, WU-5, WU-6 |
| 3 `384 (ECDSA)` / `ecdsa-sha2-nistp384` | WU-1 |
| 4 no `-t ed25519` for a machine, `-b 384` explicit | WU-1 |
| 5 ed25519 warning, still saves/connects | WU-2, WU-3, WU-5 |
| 6 encrypted ed25519 warns without passphrase | WU-2, WU-3 |
| 7 password stored, session connects without prompt | WU-4 |
| 8 password test before save | WU-4, WU-5 |
| 9 Save disabled until test when auth changed | WU-5 |
| 10 abandoned form leaves machine working | WU-3 |
| 11 `local` has no section | WU-5 |
| 12 `make check` clean, e2e covers three tabs | WU-6, WU-7 |

---

## Risks to sequencing

- **WU-4 is the critical path and the largest.** The `MachineKey` arm and the
  auth-mode restructure ripple through projections, three session callers, three
  argv builders, and `ISA/Ops/Machine.hs`. WU-4 depends on WU-3's pending-path
  helpers, so sequence WU-3 first.
- **WU-3's promotion spans three stores** (keyfile(s) + vault + `machines.toml`)
  and introduces the new `Seal.Gateway.MachineKeys` module. The journal, the
  always-back-up-passphrase step, the both-file recovery and the
  vault-handle-install recovery hooks are load-bearing; do not ship the
  rename/vault/config steps without them.
- **WU-5 depends on WU-4's JSON contract** (`auth`, `password_set`,
  `key_seal_owned`); do WU-2's `key_algorithm` and WU-4's fields before WU-5.
- **WU-6 is blocked on WU-5 and a working `frontend/dist`.**
- **The five-agent design gate PASSED 2026-12-10.** Execution should still wait
  for the plan-review gate to pass, and the PR must record that a human ran the
  e2e (the gate itself is not a human run).
