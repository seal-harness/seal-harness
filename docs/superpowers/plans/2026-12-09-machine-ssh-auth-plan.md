# Machine SSH authentication — implementation plan

**Design**: `docs/superpowers/specs/2026-12-09-machine-ssh-auth-design.md`
(round-1 reviewed; **the 5-agent gate is outstanding** — see
`2026-12-09-machine-ssh-auth-gate-round1.md`).
**Requirements**: `docs/superpowers/requirements/2026-12-09-machine-ssh-auth-requirements.md`
(frozen delta) over `…2026-12-08-machine-ssh-key-requirements.md`.
**Branch**: `feat/machine-ssh-key` · **PR**: #436 (draft).

Execution rule for every work unit: TDD (failing test first), `make check`
green, never `--no-verify`, never force-push. Haskell runs only through
`make`/`nix develop`.

---

## Work units

Seven units, ordered by dependency. WU-1 and WU-2 are independent and can run in
parallel; everything after depends on them.

```
WU-1 keygen ─┐
             ├─→ WU-3 pending-key endpoint ─┐
WU-2 parse ──┘                               │
                                             ├─→ WU-5 frontend ─→ WU-6 e2e ─→ WU-7 PR
WU-4 password (backend, independent) ────────┘
```

### WU-1 — `generateMachineKey`, and the machine path stopped being able to be ed25519

**Files**: `src/Seal/Gateway/API.hs`, `test/Seal/Gateway/ApiSpec.hs` (or a new
`test/Seal/Gateway/MachineKeygenSpec.hs` + `test/Main.hs`).

**DoD**

- [ ] `KeygenPlan` + private `generateKeypairWith` extracted from
      `generateDeployKey`; `generateDeployKey = generateKeypairWith (KeygenPlan
      ["-t","ed25519"] "seal-deploy-key")` produces the **identical** argv to
      today (assert the argv list, not just the outcome).
- [ ] `generateMachineKey = generateKeypairWith (KeygenPlan ["-t","ecdsa","-b","384"]
      "seal-machine-key")`, not exported, **no algorithm parameter**.
- [ ] Both machine call sites (`:5939`, and the `key = ""` generate branch) use
      `generateMachineKey`.
- [ ] Test: `.pub` begins `ecdsa-sha2-nistp384`; `ssh-keygen -l -f <pub>` output
      contains `384` and `(ECDSA)` — fails on a `256 (ECDSA)` key.
- [ ] Test: `ssh-keygen -y -P '' -f <key>` blob header is `ecdsa-sha2-nistp384`.
- [ ] Source guard: `generateMachineKey`'s block contains no `ed25519`;
      no machine handler calls `generateDeployKey`.
- [ ] Test: `generateDeployKey` still emits `-t ed25519` (deploy path unmoved).
- [ ] Gates needing `ssh-keygen` are `pendingWith`-guarded like
      `ApiTestHarness.hs:451`.

**Verify**: `make test` (targeted), `make lint`.

### WU-2 — `keyFileAlgorithm`: the ed25519 warning, with no passphrase

**Files**: `src/Seal/Tools/Ssh/Agent.hs`, `test/Seal/Tools/Ssh/AgentSpec.hs`.

**DoD**

- [ ] `keyFileAlgorithm :: ByteString -> Maybe Text` — pure; parses
      `openssh-key-v1\0`, ciphername, kdfname, kdfoptions, nkeys, then the
      length-prefixed public-key blob's first field. `Nothing` on anything else.
- [ ] Tests: unencrypted ed25519, **encrypted** ed25519 (the no-passphrase
      property), ecdsa-384, ecdsa-256, legacy PEM RSA, junk, truncated, empty.
- [ ] Test: no subprocess is spawned (inject the read; assert the function is
      total and pure — `evaluate` it against fixtures only).
- [ ] **No** use of `ssh-keygen -y -P ''` anywhere on this path, and a comment
      says why (it hangs on an encrypted key with stdin open; verified, exit 124).
- [ ] `machineDetailJson` gains `"key_algorithm"` for a stored key, `null` when
      there is none or it cannot be parsed.

**Verify**: `make test`, `make lint`.

### WU-3 — Create key: pending path, token, and Save promotion

**Files**: `src/Seal/Gateway/API.hs`, `src/Seal/Config/Machines.hs`,
`src/Seal/Gateway/ApiError.hs` (+ golden), `src/Seal/Gateway/Route.hs` if routing
is table-driven, `test/Seal/Gateway/ApiSpec.hs`, `test/golden/gateway/error-codes.json`.

**DoD**

- [ ] `pendingMachineKeyPath` / `pendingPassphraseVaultKey` derived from a
      `generateToken 16` token (`Security/Crypto.hs:57`), validated on **every**
      use as `^[0-9a-f]{32}$`.
- [ ] `POST /api/machines/:name/key` → `201 {pending_key, public_key}`; name
      validated by `mkMachineName`; machine need not exist; vault closed → refuse
      with the design's wording and write no unencrypted key.
- [ ] `DELETE /api/machines/:name/key/:token` → `204`; deletes keyfile, `.pub`,
      pending vault entry.
- [ ] `resolveMachineKeyOnSave` consumes `pending_key` **before** the `key` cases:
      vault re-put → rename keyfile → rename `.pub` → delete pending vault entry.
- [ ] Test: create → pending artefacts exist, machine's own vault key does not.
- [ ] Test: save → final artefacts exist, pending gone, passphrase under the
      machine key, machine connects with it.
- [ ] Test: **abandon** → stored keyfile and passphrase byte-identical, machine
      still resolves the old key (Done-when 10).
- [ ] Test: stale/malformed/`../`/wrong-length token → 400, never becomes a path.
- [ ] Test: replacing an existing Seal-owned key works; a user-supplied path is
      never touched.
- [ ] **Pending sweeper** (design §3.6): `sweepPendingMachineKeys paths mVault`
      deletes `pending-*` keyfiles, their `.pub`, and the
      `machine-pending-key-passphrase:<token>` vault entries older than 1 hour.
      Called at boot and before each Create key; best effort, never blocks boot,
      never touches a non-`pending-` name.
- [ ] Test: a 2-hour-old pending key is swept (files **and** vault entry); a
      5-minute-old one is not; a machine's own generated key in the same
      directory is never touched.

**Verify**: `make test`, `make lint`.

### WU-4 — Password authentication (backend)

**Files**: `src/Seal/Tools/Exec/Types.hs`, `src/Seal/Config/Machines.hs`,
`src/Seal/Tools/Exec/Remote.hs`, `src/Seal/Session/AgentMetaCache.hs`,
`src/Seal/Session/Workdir.hs`, `src/Seal/Gateway/API.hs`,
`src/Seal/Gateway/ApiError.hs` if a code is needed, plus the spec files for each
(`TypesSpec`, `MachinesSpec`, `RemoteSpec`, `AgentMetaCacheSpec`, `WorkdirSpec`,
`ApiSpec`) and `test/Seal/Tools/Exec/LogRedactionSpec.hs`.

**DoD**

- [ ] `MachineKey` gains `MkPassword Text`; `keyFilePath`/`mkVaultKeyName`/
      `keyIsSealOwned` total for it; `LogRedactionSpec` gains a case.
- [ ] `auth` field in `machineFileCodec` + `MachineFileConfig`; `resolveKey`
      maps `auth = "password"` → `MkPassword (machinePasswordVaultKey name)`;
      unknown value → new `RrUnknownAuth` (operator + content-free model
      renderings; golden updated).
- [ ] **`MachineFileConfig` is constructed in five places, and every one must be
      updated** or the build breaks (which is the point — list them so the work
      is planned, not discovered): `Machines.hs:235` (the codec),
      `Migrate.hs:485` (a **second, separate** codec for the retired
      `[untrusted_execution.remote]` block, which must gain `auth` too or a
      migrated machine's field is silently dropped), `API.hs:2186`
      (`validateMachineInput`), `API.hs:2336` (`handleMachineUpdate`'s `merged`),
      `API.hs:2509` (`emptyMachineFile`).
- [ ] **The test handler derives `storedKey` from `mfcKey` alone**
      (`API.hs:2484–2491`), so as written a password machine would be tested
      with `MkNone` — no password, silently falling back to ssh's own methods.
      It must dispatch on `auth`: `password` → `MkPassword`; a pending token →
      the pending key as `MkGenerated`; else today's `mfcKey` logic. This is
      Done-when 8's actual implementation, and it is easy to miss because the
      handler already looks as if it handles the key.
- [ ] The test endpoint accepts `auth`, `password` and `pending_key` in its body,
      so the Add form can test an unsaved password or pending machine — without
      which Done-when 8 ("Test connection on a password machine runs before the
      machine is saved") is unimplementable.
- [ ] Shared `authArgs` helper used by `sshExecArgv`, `sshExecArgvForwarding`,
      `rsyncRshString`: password arm = `BatchMode=no`,
      `PreferredAuthentications=password`, `PubkeyAuthentication=no`,
      `NumberOfPasswordPrompts=1`, `IdentitiesOnly=yes`, `IdentityAgent=none`,
      **no `-i`**.
- [ ] Do **not** hand-edit the `-C` comment string into a colon form. It is
      `"seal-deploy-key-" <> repoId` at `API.hs:5999`, producing
      `seal-deploy-key-<id>` — no colon, despite the doc comment at `:5973`
      saying `seal-deploy-key:<id>`. Preserve the exact existing output for
      deploy keys; the doc comment is the thing that is wrong.
- [ ] **`withMachineKeyRunner` restructured onto the auth mode**, not
      `keyFilePath`: `MkPassword` must reach askpass arming. `keyFileNeedsPassphrase`
      replaced by a mode-aware variant at **both** probe sites (`:656`, `:670`).
- [ ] CRUD: `PUT`/`POST` accept `auth` and `password`; password → `vhPut
      (machinePasswordVaultKey name)`; switching away → `vhDelete` (warning on
      failure, save still succeeds).
- [ ] `machineDetailJson` gains `auth` and `password_set`; never a value.
- [ ] Tests 7–13 of the design (rendered `ssh -G` outcome; unchanged key argv;
      vault writes/deletes; JSON contract; host-key case with the helper **not**
      invoked; boot resolution of `auth` with no vault/IO; `RrUnknownAuth`).

**Verify**: `make test`, `make lint`. This unit is the largest; if it exceeds one
sitting, split at the `MachineKey`-arm boundary (type + argv first, persistence +
CRUD second) and re-run the gate on the second half's diff.

### WU-5 — Frontend: three tabs

**Files**: `frontend/src/core/machines/machines.ts`,
`frontend/src/core/api/machines.ts`, `frontend/src/ui/machines/MachineFields.tsx`,
`MachineEditor.tsx`, `NewMachineEditor.tsx`, `frontend/src/styles/seal.css`
(and its `frontend/e2e/fixtures/seal.css` copy — `make check-agents` diffs them),
plus `machines.test.ts`, `MachineEditor.test.tsx`.

**DoD**

- [ ] `AuthMode = 'key' | 'generate' | 'password'`; `MachineForm` per design §6.1;
      `authField` replaces `keyField`; `machineChanged` per design.
- [ ] `SshAuthentication` in `MachineFields.tsx`, both editors, `RawJsonDialog.tsx`
      tab semantics. Unselected tabs' fields are **not rendered**.
- [ ] All states enumerated: empty / created / busy / vault-closed / error /
      ed25519-warning / disabled / long-public-key-wrap.
- [ ] `PassphrasePrompt` moves **into** the Existing key tab; `key_passphrase`
      flow unchanged.
- [ ] Editor gating: probe excludes `workspace` and default; reason text from the
      same constant the Add form uses, wired via `aria-describedby`.
- [ ] Leaving the Password tab clears `password` (no resurrection).
- [ ] `local` renders no section.
- [ ] Tests 14–20 of the design.
- [ ] `tsc` clean, `frontend-test` green, `seal.css` fixture copy refreshed.

**Verify**: `make frontend-test`, then `make check`.

### WU-6 — e2e for the three tabs

**Files**: `frontend/e2e/15-machines.spec.ts`.

**DoD**

- [ ] Existing walkthrough updated for the tabs (it currently presses
      `Make a key`, which no longer exists — this test *will* fail until updated).
- [ ] New: add a machine via Make new key → Create key → public key begins
      `ecdsa-sha2-nistp384` → Copy works → `key_algorithm` reported → Test
      connection passes.
- [ ] **A human runs it.** `make e2e` green is evidence, not the requirement:
      the requirement is that a person has run the change. Recorded in the PR.

**Verify**: `make e2e`.

### WU-7 — Docs, template, PR

**Files**: `config/templates/machines.toml`, PR #436 body.

**DoD**

- [ ] Template documents `auth`, the three ways, ecdsa-only generation, and the
      ed25519 warning — matching the UI's words.
- [ ] PR body: what changed, why, the verified facts, the **outstanding gate**
      disclosure, the pre-existing `runRemoteBytes`/`runRemoteStream` gap, and
      the deploy-key follow-up explicitly not done.
- [ ] `self-reflect`, then update PR #436. Not marked ready until a human has run
      it.

---

## Coverage of the delta's "Done when"

| # | Covered by |
|---|---|
| 1 Create key button, no key before | WU-3, WU-5 |
| 2 public key + Copy before save | WU-3, WU-5, WU-6 |
| 3 `384 (ECDSA)` / `ecdsa-sha2-nistp384` | WU-1 |
| 4 no `-t ed25519` for a machine, `-b 384` explicit | WU-1 |
| 5 ed25519 warning, still saves/connects | WU-2, WU-5 |
| 6 encrypted ed25519 warns without passphrase | WU-2 |
| 7 password stored, session connects without prompt | WU-4 |
| 8 password test before save | WU-4 (**needs WU-4's test endpoint to accept `auth`/`password`**) |
| 9 Save disabled until test when auth changed | WU-5 |
| 10 abandoned form leaves machine working | WU-3 |
| 11 `local` has no section | WU-5 |
| 12 `make check` clean, e2e covers three tabs | WU-6, WU-7 |

---

## Risks to sequencing

- **WU-4 is the critical path and the largest.** The `MachineKey` arm ripples
  through 18 files, all exhaustively matched. Budget for the compiler to drive it
  and split at the boundary named above.
- **WU-5 cannot finish before WU-4's JSON contract exists**, or it will be built
  against a guessed shape. Do WU-4's `machineDetailJson` change before WU-5
  starts.
- **WU-6 is blocked on WU-5 and on a working `frontend/dist`** (the Makefile gates
  `cabal build` on it).
- **The gate is outstanding.** WU-1 may start only if the operator accepts that
  risk explicitly; otherwise the gate runs first.
