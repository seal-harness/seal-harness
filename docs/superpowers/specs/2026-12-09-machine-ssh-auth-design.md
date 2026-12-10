# Machine SSH authentication — Design

**Status**: **PASSED the five-agent design review gate (2026-12-10).** Rounds 1–3
returned `NEEDS_REVISION` and drove the revisions below; the final document was
approved by the Product Manager, Architect, Designer, Security Design and CTO
reviewers.
**Requirements**: `docs/superpowers/requirements/2026-12-09-machine-ssh-auth-requirements.md`
(frozen delta) over
`docs/superpowers/requirements/2026-12-08-machine-ssh-key-requirements.md`
(parent, still in force where the delta is silent).
**Branch**: `feat/machine-ssh-key` · **PR**: #436 (draft).
**Triage**: `docs/superpowers/specs/2026-12-09-machine-ssh-auth-triage.md`,
`…-gate-round1.md`.

---

## 0. Scope and operator decisions

This design implements exactly the delta. Nothing in the parent's "out of scope"
moves. Two user-facing semantics were decided by the operator on 2026-12-10:

1. **"Use no key" on an existing machine clears the stored key** — the machine
   becomes `MkNone`; a Seal-owned keyfile, its `.pub`, and its vault passphrase
   are deleted; a user-supplied key path is never touched. Saving the clear
   requires a successful test. Clearing happens **only** through this explicit
   action (wire `auth:"none"`); merely emptying the path field does not clear.
2. **The Password tab replaces a stored password.** A non-empty value replaces
   it and withdraws the test pass; an empty value keeps the stored password.

**Repo deploy keys stay on ed25519.** §2 answers the requirements' structural
question without touching the deploy key's algorithm. The *passphrase RNG* is
upgraded to the CSPRNG for both paths (§2.2); that is a security improvement with
no observable change to a deploy key's type or compatibility.

---

## 1. What exists today, and what has to move

| Concern | Today | Delta |
|---|---|---|
| Key algorithm | `generateDeployKey` (`API.hs:5977`) hard-codes `["-t","ed25519"]` at `:5998`. Machine site `:5939` is the `key=""` branch, not a separate path. | Machines get their own generator pinned to `-t ecdsa -b 384`. Deploy keys untouched. |
| When a key is made | As a side effect of create/update/test, inside `resolveMachineKeyOnSave` (`:5865`). | **Create key** button, before Save, into a pending location. |
| The form | `Key` box + `Make a key` + passphrase prompt; `MachineForm` carries `key` + `generateKey?`. | Three tabs; one explicit mode plus pending state. |
| Auth methods | Key only. | Key, or **password**. |
| ed25519 warning | None. | Warn (never refuse), including encrypted keys, without asking for the passphrase. |
| Save gating | Add gated on a test; existing never. | Existing gated when the change affects authentication. |
| Vault keys | `machine-key-passphrase:<name>`. | Plus `machine-password:<name>` and `machine-pending-key-passphrase:<token>`. |

Everything else the parent fixed — `-i`/`IdentitiesOnly`/`IdentityAgent`
exclusivity, host-key pinning, refuse-when-vault-closed, never-delete-a-file-we-
did-not-create, the deprecated `identity` field — is unchanged and must stay
passing.

---

## 2. Key type: the machine path cannot regress to ed25519

### 2.1 The verified trap

```
$ ssh-keygen -t ecdsa   -f k256 -N ""     → ssh-keygen -l → 256 SHA256:… (ECDSA)
$ ssh-keygen -t ecdsa -b 384 -f k384 -N "" → ssh-keygen -l → 384 SHA256:… (ECDSA)
```

`-t ecdsa` alone is **nistp256**. `-b 384` is load-bearing; a test asserting only
"ecdsa" would pass against the bug.

### 2.2 Shape: two named plans, one private primitive, one CI guard

No algorithm parameter and no algorithm default. The algorithm comes only from a
named plan value.

```haskell
-- Seal.Gateway.API
data KeygenPlan = KeygenPlan
  { kpAlgArgs       :: [String]
  , kpCommentPrefix :: String   -- ^ used verbatim; callers include the trailing '-'
  }

machineKeygenPlan :: KeygenPlan
machineKeygenPlan = KeygenPlan ["-t", "ecdsa", "-b", "384"] "seal-machine-key-"

deployKeygenPlan :: KeygenPlan
deployKeygenPlan = KeygenPlan ["-t", "ed25519"] "seal-deploy-key-"

-- | Pure argv projection, exported so a test can assert it byte-for-byte.
keygenArgv :: KeygenPlan -> FilePath -> Text -> Text -> [String]
keygenArgv plan keyfile passphrase comment =
  kpAlgArgs plan
    <> ["-f", keyfile, "-N", T.unpack passphrase
       , "-C", kpCommentPrefix plan <> T.unpack comment]

generateMachineKey :: VaultHandle -> Text -> FilePath -> Text -> IO (Either Text Text)
generateMachineKey = generateKeypairWith machineKeygenPlan

generateDeployKey :: VaultHandle -> Text -> FilePath -> Text -> IO (Either Text Text)
generateDeployKey = generateKeypairWith deployKeygenPlan

-- | CSPRNG 32-byte passphrase → base64 → vhPut → ssh-keygen → read .pub.
-- NOT exported. The algorithm lives only in the plan.
generateKeypairWith :: KeygenPlan -> VaultHandle -> Text -> FilePath -> Text -> IO (Either Text Text)
```

`generateDeployKey`'s argv is byte-identical to today
(`["-t","ed25519","-f",…,"-N",…,"-C","seal-deploy-key-"<>id]`), asserted by
`keygenArgv deployKeygenPlan …`. Machine keys are commented
`seal-machine-key-<name>`.

**Passphrase RNG.** `generateKeypairWith` takes its bytes from
`Seal.Security.Crypto.getRandomBytes` (`Crypto.hs:41`), not `randomByteString`
(`randomRIO`, Mersenne-style). The round-2 security review required the machine
path not to inherit the weaker RNG; the deploy path shares the stronger one
without changing its algorithm or compatibility.

**Exports.** `generateMachineKey`, `keygenArgv`, `machineKeygenPlan`,
`deployKeygenPlan` are exported (same precedent as `validateMachineInput`) so
the tests compile.

### 2.3 Tests

1. **Behavioural** — `generateMachineKey` against the fake vault: `.pub` starts
   `ecdsa-sha2-nistp384`; `ssh-keygen -l -f <pub>` contains `384` and `(ECDSA)`
   (a `256 (ECDSA)` result fails); the `.pub` blob's algorithm field agrees. The
   generated key is encrypted with a random passphrase, so the test must **not**
   run `ssh-keygen -y -P ''` on it (that fails with "incorrect passphrase"); it
   parses the `.pub` blob or, if it needs the private-side blob, passes the
   stored passphrase (`-P <pass>`) read from the fake vault.
   `pendingWith`-guarded like `ApiTestHarness.hs:453`.
2. **Source/structure guard** (non-vacuous after the alias): assert
   `generateMachineKey` is `generateKeypairWith machineKeygenPlan`; assert
   `machineKeygenPlan` contains `ecdsa` and `384` and not `ed25519`; assert
   `keygenArgv machineKeygenPlan …` has `-t ecdsa -b 384`; assert
   `generateDeployKey` is called only from the two deploy-key sites.
3. **Argv** — `keygenArgv deployKeygenPlan …` equals today's deploy argv.

---

## 3. The pending key: Create key before Save

### 3.1 Why not at the final path

For an existing machine the final path *is* `generatedKeyPath paths name`, the
live key. Minting there on button press would destroy a working machine's
authentication the moment someone tried the feature and cancelled — constraint 5.

### 3.2 A client-held token in a dot-directory

The round-2 reviews found that `machineKeysDir </> "pending"` is exactly
`generatedKeyPath` for a machine literally named `pending` (`mkMachineName`
accepts it; `generatedKeyPath` is `machineKeysDir </> name`). So pending
artefacts go in a **dot-directory**, which `mkMachineName` can never produce
(leading `.` is rejected):

```haskell
-- Seal.Config.Machines
pendingMachineKeyDir      :: SealPaths -> FilePath
pendingMachineKeyDir paths = machineKeysDir paths </> ".pending"

pendingMachineKeyPath     :: SealPaths -> Text -> FilePath
pendingMachineKeyPath paths token = pendingMachineKeyDir paths </> T.unpack token

pendingPassphraseVaultKey :: Text -> Text
pendingPassphraseVaultKey token = "machine-pending-key-passphrase:" <> token

pendingOldPassVaultKey    :: Text -> Text
pendingOldPassVaultKey token = "machine-pending-oldpass:" <> token

isValidPendingToken :: Text -> Bool   -- ^[0-9a-f]{32}$ exactly
```

The token is `generateToken 16` (`Crypto.hs:57`, hex of `getRandomBytes`), 32
lowercase hex chars, **validated on every use** before it becomes a path or a
vault key. No separator, dot, or dash, so it cannot escape the directory. No
in-memory registry is needed for Create/Discard. The pending passphrase lives
under the **pending** vault key, never the machine's, so abandoning the form
cannot poison a later machine of the same name.

### 3.3 Endpoints

| Method | Path | Purpose |
|---|---|---|
| `POST` | `/api/machines/:name/key` | Mint a pending key. → `201 {pending_key, public_key}` |
| `DELETE` | `/api/machines/:name/key/:token` | Discard a pending key. → `204` |
| `POST` | `/api/machines/key/classify` | Report a key file's algorithm. → `200 {key_algorithm}` |

`:name` is validated by `mkMachineName`; the machine need not exist. Create and
Discard require an open vault and never write an unencrypted private key.
Discard deletes the keyfile, `.pub`, and pending vault entry, after validating
the token.

`POST /api/machines/key/classify` takes `{ "key": "/path" }`. It **canonicalises
both the input (`realpath`, resolving symlinks) and the seal home, and rejects**
an input under it — the `~/.seal` invariant, which a lexical prefix test alone
would let a (possibly symlinked `SEAL_HOME`) path bypass. It otherwise reads a **bounded prefix of a regular file**
(reject fifo/device, cap ~4 KiB) and runs the pure `keyFileAlgorithm` (§5). No
subprocess, no vault. `key_algorithm` is null for anything unclassifiable; null
never warns. This is the pre-save delivery path for the ed25519 warning
(Done-when 5/6), called (debounced) as the Existing key path changes. It is the
only addition that reads an operator-supplied arbitrary path, so it is bounded,
canonicalised and seal-home-rejecting by construction. The routes sit behind the
gateway's existing origin guard and passkey/access middleware, like every other
machine route.

Routes are declared in `src-gateway-types/Seal/Gateway/Types/Route.hs`
(`SealRoute`, `routeMeta`, `allRoutes`), dispatched in `API.hs`'s `apiApp`, and
added to `src/Seal/Gateway/OpenApi.hs` (which exists and lists the machine
routes at `:82,168–172`). `key/classify` is a distinct four-segment path.

### 3.4 How Save consumes the pending key: a journaled three-store commit

Promotion touches three stores — the keyfile(s), the machine vault key, and
`machines.toml` — and must be recoverable. **Crash model: process crash.** Writes
use tmp+`renameFile` (the repo's `writeSecretFile`/`atomicWrite` primitive); this
design does not claim power-loss durability beyond what those provide. The
journal, recovery and sweeper live in a new module `Seal.Gateway.MachineKeys`
with the `machineKeysLock`; the API machine handlers, `Serve`, `Setup` and
`Provision` all use that lock, so recovery never races a save.

The save runs inside one function (`commitMachineAuth`) so the journal spans the
config write:

```
1. validate token; require .pending/<token> and .pending/<token>.pub to exist
   (else 400 "that key is no longer pending; press Create key again"); require
   an open, usable vault (promotion writes the passphrase)
2. journal .pending/promotion-<token> = { machine: <validated name>,
                                          token, phase: "started" }
3. back up the CURRENT machine passphrase, if any:
     vhGet machinePassphraseVaultKey name
     Right bytes → vhPut bytes under pendingOldPassVaultKey token
   This is done for every promotion, including an encrypted SUPPLIED key whose
   passphrase lives under that same machine vault key — not only for a
   Seal-owned keyfile, whose file is also moved aside:
     if final key is Seal-owned:
       rename final key      → .pending/old-<token>
       rename final <key>.pub→ .pending/old-<token>.pub
   phase "backed-up"
4. rename .pending/<token>     → generatedKeyPath paths name
   rename .pending/<token>.pub → generatedKeyPath … <> ".pub"   (same fs: atomic)
   phase "swapped"
5. vhPut the pending passphrase under machinePassphraseVaultKey name
   phase "secret"
6. saveMachinesConfig (the commit: mfcKey → final path, mfcAuth as intended)
7. vhDelete pendingPassphraseVaultKey token; vhDelete pendingOldPassVaultKey token;
   delete old-<token> files; delete the journal; delete .pending/<token>.pub
```

If step 6 fails in-process, roll back (below) and return the write error. The
only ordering that matters for safety is **3 before 5** (the old secret is
recoverable before the machine key is overwritten) and **4 before 5 before 6**
(the pending vault key survives until the passphrase and config are written). A
crash always has either the old key+passphrase or the new key+pending passphrase
to recover from.

**Recovery** (`recoverPendingMachineKeyPromotions`) re-validates the token
(`isValidPendingToken`), re-derives the machine name with `mkMachineName`, and
**re-derives the old key path from the validated name and current config** — it
never trusts a path stored in the journal. It runs whenever a usable vault handle
is installed (see below) and before each Create/Save; it probes usability with
`vhList` and **defers, deleting nothing, if the vault is closed or locked**. For
each journal it reads `machines.toml` and decides:

- **Roll forward** when the config already reflects the new key (Add: the machine
  exists; supplied→generated: the effective path is the final path;
  replace-generated: the completed swap is detected by `.pending/<token>` gone
  and the final key present). Roll forward ensures **both** the keyfile and its
  `.pub` are at the final path (moving `.pending/<token>.pub` if step 4's second
  rename had not happened), re-puts the machine passphrase from
  `pendingPassphraseVaultKey token` if it still exists, then runs step 7.
- **Roll back** otherwise, **gated on the journal phase** so a restored old key
  is never clobbered:
  - If `phase` is `swapped` or `secret`, a new key is at the final path: first
    move the final **key and `.pub`** back to `.pending/<token>` (restoring the
    pending state); for Add (no old key) remove them instead.
  - Then, if `old-<token>` exists, restore it **and its `.pub`** to the final
    path (this is now the only writer of the final path, so nothing is lost).
  - Restore the machine passphrase from `pendingOldPassVaultKey token` if
    present; if neither a backup nor a previous passphrase exists,
    `vhDelete machinePassphraseVaultKey name` so no stale legacy fallback
    survives.
  - Delete `pendingOldPassVaultKey token` and the journal.
  If `phase` is `started` or `backed-up`, the pending pair is still in
  `.pending/`, so only the `old-<token>` restore (if any) is needed.

For replace-generated the config is unchanged and the restored old key works,
satisfying constraint 5.

**When recovery runs.** "Open" means a usable handle (a successful `vhList`/`vhGet`
probe), not merely a non-`Nothing` ref (`tryOpenVault` can yield a locked startup
handle, and the vault is otherwise unlocked at `POST /api/setup/vault/reopen`).
So recovery is invoked: in `Serve` after the runtime ref is created with a vault
handle; in `Setup.reopenConfigured` right after `writeIORef (seHandleRef env)
(Just handle)`; in `Provision` after a vault is created; and before every
Create/Save. Each call probes and silently defers if the handle is not usable.

**Clearing a key (`auth:"none"`) is config-first and needs no journal.** Set
`mfcKey = Nothing`, `mfcAuth = Nothing`, save `machines.toml`, then best-effort
delete the Seal-owned keyfile, `.pub`, `machinePassphraseVaultKey name` and
`machinePasswordVaultKey name`. A crash after the config write leaves the machine
`MkNone` with harmless orphan files; a crash before it leaves the machine
unchanged. User-supplied paths are never deleted.

A **sweeper** (`sweepPendingMachineKeys`) runs under the same lock, after
recovery, before each Create and on the open-vault hooks. It scans only
`machineKeysDir/.pending/` and deletes `^[0-9a-f]{32}$` keyfiles, their `.pub`, and
the matching pending vault entry when the file mtime is older than **1 hour**,
**skipping any token with a live `promotion-<token>` journal**. It also reaps
orphaned `machine-pending-key-passphrase:<token>` **and**
`machine-pending-oldpass:<token>` entries with no matching pending file or live
journal (found via `vhList`, `Vault.hs:59`), so an out-of-band `.pending/` removal
cannot leave a secret in the vault forever. It never descends into
`machineKeysDir` and never touches a non-token name. Failure logs and continues;
it never blocks boot. A hardlink (not symlink) placed elsewhere to a `~/.seal`
file is outside the canonicalise check; it is accepted as low risk under the
same-user gateway trust model, not silently ignored.

### 3.5 `key = ""` still works; old clients are preserved

`resolveKey`'s existing generate branch stays and calls `generateMachineKey`
(the one machine call site besides the Create-key endpoint). **An auth-less
request (`{key:""}` with no `auth` field) keeps today's meaning: generate at
save.** Only an auth-bearing request changes semantics (§4.5). An API test pins
this.

---

## 4. Password authentication

### 4.1 Model

```haskell
data MachineKey
  = MkNone
  | MkGenerated FilePath Text
  | MkSupplied FilePath (Maybe Text)
  | MkPassword Text
    -- ^ Sign in with a password stored in the vault under this key name (not a
    -- secret). No key file: 'keyFilePath' is 'Nothing', ssh is offered no identity.
```

Projections stay total:

| | `MkNone` | `MkGenerated p vk` | `MkSupplied p mvk` | `MkPassword vk` |
|---|---|---|---|---|
| `keyFilePath` | `Nothing` | `Just p` | `Just p` | `Nothing` |
| `mkVaultKeyName` | `Nothing` | `Just vk` | `mvk` | `Just vk` |
| `keyIsSealOwned` | `False` | `True` | `False` | `False` |

`Show` stays (path + vault key name, never a secret); a test asserts
`show (MkPassword "machine-password:web")` contains only the vault key name. The
round-2 build-break note is honoured: adding a constructor also forces the
exhaustive arms in `Seal.ISA.Ops.Machine.renderUnusableReason`-adjacent matches
once `UrrUnknownAuth` is added (§4.5).

### 4.2 ssh argv: password only, and `BatchMode` has one owner

Today `BatchMode=yes` is emitted unconditionally in the fixed prefix of all three
builders (`Remote.hs:101,148`, `AgentMetaCache.hs:190`). A second `BatchMode` for
the password arm would lose to the first under ssh's **first-wins** precedence.
So `BatchMode` is removed from the base prefixes and owned by one helper:

```haskell
authOptions :: MachineKey -> [(String, String)]
authOptions = \case
  MkNone          -> [("BatchMode", "yes")]
  MkGenerated _ _ -> [("BatchMode", "yes")]
  MkSupplied  _ _ -> [("BatchMode", "yes")]
  MkPassword  _   ->
    [ ("BatchMode", "no")
    , ("PreferredAuthentications", "password")
    , ("PubkeyAuthentication", "no")
    , ("NumberOfPasswordPrompts", "1")
    , ("IdentitiesOnly", "yes")   -- correct HERE: with no -i we want the agent gone
    , ("IdentityAgent", "none")
    ]

-- identity args keep today's per-arm rule: only MkGenerated/MkSupplied emit
-- -i <p> -o IdentitiesOnly=yes -o IdentityAgent=none; MkNone and MkPassword
-- emit no -i at all.
```

`sshExecArgv`/`sshExecArgvForwarding` render pairs as `["-o", k<>=v]`;
`rsyncRshString` renders them single-quoted for the local shell. The askpass
rewrite in `withMachineKeyRunner` still flips `BatchMode=yes`→`no` plus
`PreferredAuthentications=publickey` **for key modes only**; the password arm has
no `BatchMode=yes` token, so it is untouched. `sshExecArgvForwarding` skips `-A`
for `MkPassword` (no agent to forward).

Why each option is load-bearing (verified): `BatchMode=no` (with `yes` the
helper is invoked 0 times); `NumberOfPasswordPrompts=1` (a stale password fails
once, not three retries); `PreferredAuthentications=password` +
`PubkeyAuthentication=no` (password only — no silent key/agent fallback);
`IdentitiesOnly=yes` with no `-i` (the macOS trap only when you *want* agent
keys; here we want them gone); `StrictHostKeyChecking=yes` (unknown host key
never invokes the helper, so a password is never typed into a host-key answer).
The test asserts the **rendered** `ssh -G` value with `-F /dev/null` and a fixed
`HOME`, not token presence.

### 4.3 Reusing the passphrase machinery

`withMachineKeyRunner` (`Workdir.hs:641`) and its three callers
(`Workdir.hs:285,413,501`) both gate on `keyFilePath`, which is `Nothing` for
`MkPassword`. Both move to the auth mode:

```haskell
machineNeedsVaultSecret :: MachineKey -> Bool
machineNeedsVaultSecret = \case
  MkNone -> False; MkPassword _ -> True; MkGenerated _ _ -> True; MkSupplied _ _ -> True

secretVaultKey :: MachineName -> MachineKey -> Maybe Text
secretVaultKey name = \case
  MkNone                  -> Nothing
  MkPassword vk           -> Just vk
  MkGenerated _ vk        -> Just vk
  MkSupplied  _ (Just vk) -> Just vk
  MkSupplied  _ Nothing   -> Just (machinePassphraseVaultKey name)  -- legacy fallback
```

`machineNeedsVaultSecret` is safe in `Seal.Tools.Exec.Types` (it needs only
`MachineKey`); `secretVaultKey` needs `machinePassphraseVaultKey`, so it lives in
`Seal.Config.Machines` — putting it in `Types` would cycle (`Machines` imports
`Types`). Callers read the vault when `machineNeedsVaultSecret (scKey sshCfg)`.
`withMachineKeyRunner` returns `IO (Either Text RemoteRunner)` so a password
machine with a missing secret **fails closed** instead of spawning ssh with
`BatchMode=no` and no askpass (which would tty-prompt or hang — the round-2
security finding):

```haskell
withMachineKeyRunner paths name mVault sshCfg runner =
  case (scKey sshCfg, secretVaultKey name (scKey sshCfg)) of
    (_, Nothing) -> pure (Right runner)                 -- MkNone only
    (k, Just vaultKey) -> case mVault of
      Nothing ->
        if isPassword k then pure (Left noSecretMsg)     -- closed vault: fail closed
        else do required <- keyNeedsPassphrase' k
                when required (warnVaultClosed vaultKey)
                pure (Right runner)
      Just vh -> do
        eSecret <- vhGet vh vaultKey
        case eSecret of
          Left _ -> if isPassword k
                      then pure (Left noSecretMsg)
                      else do required <- keyNeedsPassphrase' k
                              when required (warnNoSecret vaultKey)
                              pure (Right runner)
          Right bytes -> Right <$> armAskpass bytes
  where
    isPassword = \case MkPassword _ -> True; _ -> False
    keyNeedsPassphrase' = \case
      MkNone          -> pure False
      MkPassword _    -> pure True
      k'              -> maybe (pure False) keyFileNeedsPassphrase (keyFilePath k')
```

Callers map `Left` to `failClosedSessionExecWithReason`; the test handler maps it
to an error response. `MkSupplied` still probes (the round-1/2 note that a
`MkSupplied p Nothing -> False` shortcut would suppress today's warning).

The password is delivered by the **same** helper, `SSH_ASKPASS_REQUIRE=force`,
and `SEAL_ASKPASS_SECRET`; `askpassSecretEnv` does not care whether the text is a
passphrase or a password. `runRemoteEnv` (`Remote.hs:214`) sets the *local* ssh
process environment, so the secret is never forwarded to the remote child (the
`UntrustedIO.hs` list is a redaction list, a different mechanism; both facts are
asserted).

**Testing an unsaved credential.**
- A **pending key** resolves to `MkGenerated (pendingMachineKeyPath paths token)
  (pendingPassphraseVaultKey token)` — not `machinePassphraseVaultKey name`.
- A **typed password** is used for one probe and never persisted. Because
  `withMachineKeyRunner` fails closed for `MkPassword` with no *stored* secret,
  the test handler does **not** call it for a typed password: it arms the base
  runner directly with `withDirectSecret :: SealPaths -> Text -> RemoteRunner ->
  IO RemoteRunner`, which reuses the same helper/env and writes nothing. This
  bypasses the stored-secret gate deliberately (the secret is in the request),
  so Done-when 8 does not depend on the fail-closed branch.
- A password with no stored and no typed value is refused (§6.3).

`rsyncTransferIO` (`AgentMetaCache.hs:524`) does not carry `SEAL_ASKPASS_SECRET`,
so a password machine's agent-meta sync falls back (`MetaFallback`); recorded in
§9 beside the `runRemoteBytes`/`Stream` gap.

### 4.4 Storage, never-echo, forgetting

- Vault key `machine-password:<name>` (`machinePasswordVaultKey`), same `vhPut`.
- Never returned: detail JSON gains `"auth"`, `"key_algorithm"`, `"password_set"`
  but no password value. `password_set` is derived from `mfcAuth == "password"`
  (so it is reported even when the vault is closed); the UI needs only the
  boolean.
- Never logged: `Server.hs` installs `requestTimingMiddleware` (method/path/
  status/duration — not the body); the machine handlers are the only body
  consumers. A test pins that the password string is absent from the response.
- **Empty keeps, non-empty replaces.** On a save with `auth:"password"`, a
  non-empty `password` replaces the stored value; absent/empty keeps it (an
  unrelated workspace save cannot clobber it).
- **Switching away forgets it.** Any save resolving to not-`MkPassword` on a
  machine that had one → `vhDelete (machinePasswordVaultKey name)`; failure logs
  and does not fail the save.
- **Deleting a machine forgets its secrets**: `handleMachineDelete` also
  `vhDelete`s `machinePasswordVaultKey name` and `machinePassphraseVaultKey name`
  (warning on failure). The Seal-owned keyfile deletion is unchanged.

### 4.5 Persistence and the request intent

`resolveKey` (`Machines.hs:456`) is pure and reads only `machines.toml`, so the
mode must be a file fact. `MachineFileConfig` gains `mfcAuth :: Maybe Text`:

| `auth` | `key` field | Result |
|---|---|---|
| absent or `"key"` | absent | `MkNone` |
| absent or `"key"` | `""` | `MkGenerated` |
| absent or `"key"` | `"/path"` | `MkSupplied` |
| `"password"` | ignored | `MkPassword (machinePasswordVaultKey name)` |
| any other | — | `RrUnknownAuth value` |

`RrUnknownAuth !Text` (new) renders for the operator (naming the value) and is
content-free for the model (`UrrUnknownAuth` in `Seal.Tools.Exec.Machine`, added
to `Seal.Session.Machine.rejectToUnusable` **and**
`Seal.ISA.Ops.Machine.renderUnusableReason` plus its test — the exhaustive arms
that `-Werror` forces). A `"password"` machine with a `key` line: `auth` wins and
the `key` line is left untouched; a boot warning names it once.

`auth` is additive and `dioptional`. `MachineFileConfig` is constructed
positionally in five source sites — `Machines.hs:235` (codec), `Migrate.hs:485`
(the retired `[untrusted_execution.remote]` block; add `pure Nothing .= mfcAuth`),
`API.hs:2186` (`validateMachineInput`), `API.hs:2336`
(`handleMachineUpdate`'s `merged`), `API.hs:2509` (`emptyMachineFile`) — plus the
test constructors (`MachinesSpec.hs:263,278,403,497`,
`Session/MachineSpec.hs:170`).

**The handlers persist the intent.** When `auth:"password"` is saved, the
handler writes `mfcAuth = Just "password"`; every other auth writes
`mfcAuth = Nothing`. A boot resolves the just-saved machine to `MkPassword`
(test).

**Request intent.** Auth-less requests (`{key:…}` with no `auth`) keep today's
semantics exactly (`key:""` generates at save; absent `key` preserves). When
`auth` is present:

| request | meaning |
|---|---|
| `{auth:'key', key:'/path'}` | supplied; classify |
| `{auth:'key'}` (empty/absent key) on an existing machine | **keep** the stored key (no accidental clear) |
| `{auth:'key'}` on Add | no key |
| `{auth:'none'}` | **clear** the stored key (`MkNone`; delete Seal-owned keyfile + `.pub` + passphrase) |
| `{auth:'generate', pending_key:<token>}` | promote the pending pair (§3.4) |
| `{auth:'generate'}` no token, Add | generate at save (test refuses; §6.3) |
| `{auth:'password', password:<non-empty>}` | store/replace the password |
| `{auth:'password'}` empty | keep stored (or 400 if none is stored) |

The test handler derives `storedKey` from this intent, not `mfcKey` alone:
`password`→`MkPassword` (or a direct secret for the unsaved value);
`generate`+token→`MkGenerated pendingPath (pendingPassphraseVaultKey token)`;
`key`+path→classify; `key`/`none` no path→`MkNone`.

---

## 5. The ed25519 warning, without a passphrase

`keyFileAlgorithm :: ByteString -> Maybe Text` parses
`openssh-key-v1\0`, ciphername, kdfname, kdfoptions, nkeys, then the
length-prefixed public-key blob's first field. `Nothing` for anything else
(legacy PEM RSA, truncated, not a key); `Nothing` never warns.

**Not `ssh-keygen -y -P ''`**: on an encrypted key with stdin open it hangs
(`exit 124` after 8s); `Agent.hs:352`'s `keyFileNeedsPassphrase` is that pattern,
kept only for its existing purpose.

**Bounded read.** Only a regular file, a capped prefix (~4 KiB), shared by the
classify endpoint and the detail path.

Surfacing: detail JSON `"key_algorithm"` (null when none/unclassifiable) —
`machineDetailJson` stays pure, the handler reads the stored key and passes the
value; `localDetailJson` gains the field as null; the classify endpoint supplies
it for a typed path. Detail JSON also gains `"key_seal_owned": bool`, derived by
the handler as `isUnder (machineKeysDir paths) keyfile` — **not**
`keyIsSealOwned`, because a saved generated key is stored as a concrete path and
resolves as `MkSupplied … Nothing`, for which `keyIsSealOwned` is `False`. That
same `isUnder` test is what the delete handler already uses. A test seeds a
stored Seal-generated **ed25519** key and asserts the warning plus the Create-key
affordance appear (a `MkSupplied` projection would get this wrong). The editor and
Existing key tab warn on `ssh-ed25519`:
*"This is an ed25519 key, which Seal does not consider secure. Use an
ecdsa-sha2-nistp384 key instead."* Advice, not refusal (Done-when 5). A stored
ed25519 Seal key reports the warning and offers Create key; nothing is deleted
silently.

---

## 6. Frontend

### 6.1 The form model

```ts
export type AuthMode = 'key' | 'generate' | 'password'   // three tabs

export type MachineForm = {
  name: string; host: string; user: string; port: string; workspace: string
  auth: AuthMode
  key: string
  /** The stored key is one Seal made (under machineKeysDir). From detail. */
  keySealOwned: boolean
  /** The path's/stored key's algorithm, for the ed25519 warning. */
  keyAlgorithm: string | null
  pendingKey: { token: string; publicKey: string } | null
  password: string
  /** Incremented on every password edit; part of the Test probe, never sent. */
  passwordRevision: number
  /** True only when the operator pressed "Use no key" on an existing machine. */
  clearKey: boolean
}
```

Wire (`authField`):

| Mode | Wire |
|---|---|
| `key`, path | `{auth:'key', key:<path>}` (+ `key_passphrase` on the one answering save) |
| `key`, empty, Add | `{auth:'key'}` |
| `key`, empty, existing | `{auth:'key'}` (server keeps; no accidental clear) |
| `clearKey` true | `{auth:'none'}` (clear) |
| `generate` + pending | `{auth:'generate', pending_key:<token>}` |
| `generate` no pending | `{auth:'generate'}` (Test disabled) |
| `password` non-empty | `{auth:'password', password:<value>}` |
| `password` empty | `{auth:'password'}` (keep, if `password_set`) |

`clearKey` is set only by "Use no key"; every other edit clears it. `local` sends
no auth fields.

**Stored generated key.** After a save, `mfcKey` is the concrete generated path
(the handler stores it), so the detail's `key` is a path, not `''`. `formOfMachine`
sets `auth:'key'`, `key:<path>`, `keySealOwned` from a new detail field. Such a
machine is testable and an unrelated edit does not clear it; the Existing key tab
shows the path (and the ed25519 warning + "Create key" when applicable). The
earlier draft's claim that detail `key:''` meant generated was wrong; the
`key_seal_owned` field makes the UI condition explicit.

**Passphrase prompt** stays (moved into the Existing key tab); `key_passphrase`
and `key_passphrase_required` are unchanged and one-shot; the value never enters
`MachineForm`.

**Password rules.** Non-empty replaces (withdraws the test pass); empty keeps.
`machineChanged` compares `auth`, `key`, `pendingKey.token`, `clearKey`, and
`hasReplacementPassword` (`auth==='password' && password!==''`). Leaving the
Password tab clears `password` (and bumps nothing else); visiting does nothing.
`password_set` drives "A password is stored".

### 6.2 The section

One `SshAuthentication` in `MachineFields.tsx`, both editors, copying
`RawJsonDialog.tsx`'s tab ARIA (one tabpanel whose `aria-labelledby` follows the
selected tab); unselected fields are not rendered. Styles go in `app.css`, never
`seal.css`. The public key uses `<textarea className="textarea mono">`. `local`
renders no section.

| Tab | Contents | States |
|---|---|---|
| Existing key | Path input; ed25519 warning; `PassphrasePrompt`; for a stored Seal key, the path and a "Create key" affordance | empty path (Add: no key; existing: keep); warning; encrypted prompt |
| Make new key | Empty: `No key yet.` + `[Create key]` + explanation. Created: read-only public key + `[Copy]` + `[Create a different key]` + `[Use no key]` | not-created / created / busy / vault-closed (verbatim) / error / disabled |
| Password | `type="password"`, `autoComplete="new-password"`; "A password is stored" when `password_set` | empty valid only when `password_set`; replacement typed; invalid (empty, no stored) |

"Create a different key" **DELETEs the old pending token** (best effort) and
creates a new one. "Use no key" in Make new key sets the form to `auth:'key'`,
`key:''`, `clearKey:true` on an existing machine (or just no key on Add), and
discards the pending token; the body builder translates `clearKey` to the wire
**`{auth:'none'}`** on save/test (the only spelling the server treats as a
clear). Password mode is **invalid** (Test/Save disabled with the reason
"Enter a password.") unless `password_set` or a non-empty value is present, so an
Add form or a key→password switch cannot save an unusable `MkPassword`.

### 6.3 Save gating

Both editors send the **unsaved** probe on Test:

```ts
addProbe    = [name, host, user, port, workspace, auth, key, pendingToken,
               hasPassword, passwordRevision, clearKey]
editorProbe = [host, user, port, auth, key, pendingToken,
               hasPassword, passwordRevision, clearKey]
```

`workspace`/default are absent from the editor probe. `passwordRevision` binds the
pass to the *value*: editing the password changes the probe and withdraws the
pass (a `hasPassword` boolean alone would let Save store a differently-typed
password that was never tested). In `generate` mode with no pending key, Test is
disabled and the server refuses, so the Add gate cannot be passed by testing a
keyless machine. The reason Save is unavailable is the same string constant the
Add form uses, with `aria-describedby`.

---

## 7. Tests

**Haskell**

1. `generateMachineKey` produces `ecdsa-sha2-nistp384` (`384 (ECDSA)`, blob
   header agrees); `pendingWith`-guarded (Done-when 3).
2. Source/structure guard on `machineKeygenPlan`/`keygenArgv`; deploy argv
   byte-identical; `ApiSpec.hs:9292`'s `ssh-ed25519` updated (Done-when 4).
3. `keyFileAlgorithm`: ed25519, encrypted ed25519, ecdsa-384, ecdsa-256, PEM RSA,
   junk, truncated, empty, non-regular/huge → typed, bounded, no subprocess.
4. classify: ed25519 path → algorithm; junk → null; seal-home path → 400; writes
   nothing.
5. Pending lifecycle: create → pending files + pending vault key; save → final
   files, pending gone, passphrase moved; abandon → stored key/passphrase
   byte-identical, old key still resolves (Done-when 10).
6. Bad token (stale/malformed/`../`/length) refused; a machine named `pending`
   keeps its working key through Create and the sweeper.
7. Promotion recovery: crash after backup → rollback; after swap → roll
   forward/back per config; after config write → forward; a vault-closed boot
   leaves the journal untouched and recovers on the next open-vault pass.
8. `MkPassword` argv for all three builders: no `-i`, no `BatchMode=yes`, rendered
   `ssh -G` (`-F /dev/null`) password-only. `MkNone/Generated/Supplied` argv
   unchanged (one `BatchMode`).
9. Unsaved password test arms `withDirectSecret` and writes nothing; unsaved
   pending key uses the pending vault key; a saved password with an empty field
   uses the stored one.
10. `withMachineKeyRunner` `MkPassword`: arms askpass; missing secret → `Left`
    (fail closed); all three session callers read the vault for `MkPassword`
    (Done-when 7).
11. Password save non-empty → vault entry, body has no password; empty on a
    password machine keeps it; switch away deletes; delete machine deletes
    password + passphrase.
12. `auth:"password"` resolves to `MkPassword` at boot with no vault/IO (and after
    a form save); `"pasword"` → `RrUnknownAuth`/`UrrUnknownAuth`; absent `auth`
    unchanged; `key:""` with no `auth` still generates; old-binary decode ignores
    `auth`.
13. Detail JSON: `auth`, `key_algorithm`, `password_set`, `key_seal_owned`; no
    password value; `local` nulls.
14. Password + untrusted host key → host-key message, helper not invoked.

**Frontend (vitest)**

15. Three tabs; one panel; other fields absent from the DOM.
16. Add: Create key POSTs, shows public key + Copy before save; Add disabled until
    a test; Test disabled until a key exists in `generate`.
17. Editor: Create key leaves Save disabled until a test; workspace-only edit
    leaves Save enabled; the editor Test sends the unsaved probe.
18. Changing tab withdraws the pass; editing the password changes
    `passwordRevision` and withdraws the pass; switching back to Password with an
    empty field keeps a stored password.
19. Password field type/autocomplete; value never in a text node or
    `aria-describedby`; cleared on tab leave.
20. Encrypted key in Existing key still opens the prompt and retries with
    `key_passphrase`; ed25519 warning appears from classify before Save.
21. `local` renders no section (Done-when 11); "Use no key" clears via
    `auth:'none'`; "Create a different key" discards the old token.

**Playwright** (`frontend/e2e/15-machines.spec.ts`)

22. Existing walkthrough re-baselined against the real file (it presses no
    `Make a key`) and updated for the tabs.
23. Make new key → Create key → `ecdsa-sha2-nistp384`, Copy works,
    `key_algorithm` reported, and Test is enabled and invokable (Done-when 1–3,
    12). The e2e fixture has no sshd and uses unreachable hosts, so a real
    "connection passes" is **not** claimed by e2e: it is covered by backend tests
    10 and a recorded human run. If a password-capable/sshd fixture is added,
    assert the pass there; do not invent one.
24. All three tabs exercised (visibility + one input each). The same fixture
    limitation applies to password auth; tab-level coverage plus backend test 10
    is the recorded Done-when 7/12 evidence.

---

## 8. Migration and blast radius

- **Existing installs.** No `machines.toml` key is rewritten. A stored ed25519
  Seal key keeps working, gains a warning, and is offered Create key. `key:""`
  with no `auth` regenerates only on a save that sends the field.
- **`MachineKey` gains `MkPassword`.** The three projections are exhaustive; the
  semantic work is the three session callers and the three argv builders.
- **`machines.toml` gains `auth`.** Additive, `dioptional`, absent means key.
- **`RejectReason` gains `RrUnknownAuth`; `UnusableReason` gains `UrrUnknownAuth`.**
  Ripples into `Session/Machine.hs`, `ISA/Ops/Machine.hs`, and their specs.
- **API additive**: request `auth`, `pending_key`, `password`; response `auth`,
  `key_algorithm`, `password_set`, `key_seal_owned`. Auth-less clients unchanged.
- **Nothing deletes a user file.** Re-asserted by tests 5, 6, 21.

---

## 9. Risks and closures

| Risk | Closure |
|---|---|
| nistp256 by a missing `-b 384` | Tests 1–2 assert `384 (ECDSA)`, plan, argv. |
| Password never armed (vault gate on `keyFilePath`) | `machineNeedsVaultSecret` at all three callers; test 10. |
| A second `BatchMode=yes` wins first | One `authOptions` owner; base prefixes drop it; test 8. |
| Pending dir collides with a machine named `pending` | `.pending` dot-dir; test 6. |
| Crash mid-promotion breaks a working machine | Journaled three-store commit; recovery reads config; test 7. |
| Recovery deletes state it cannot roll forward (vault closed) | Recovery is vault-open-gated and never deletes an unfinishable journal; test 7. |
| Empty/stale password clobbers or bypasses the test | Empty keeps; `passwordRevision` in the probe; tests 11/18. |
| Unsaved password orphaned | `withDirectSecret` writes nothing; test 9. |
| Password leaks into a response/log/remote env | Test 13, `Show` assertion, `runRemoteEnv` local env. |
| Typos in `auth` silently downgrade | `RrUnknownAuth`; test 12. |
| Key-file read stalls a request | Bounded regular-file prefix; test 3. |
| `key/classify` reads seal secrets | Canonicalise then reject paths under `spHome`; test 4. |
| Password machine with no secret spawns a prompting ssh | `withMachineKeyRunner` returns `Left`, callers fail closed; a typed-password test uses `withDirectSecret`; test 10. |
| Clearing a stored key crashes between file and config | Clear is config-first (§3.4); a crash leaves `MkNone` with harmless orphans or the old machine intact; test 21. |
| Recovery never runs because the vault is unlocked after boot | Recovery hooks the vault-handle install in `Serve`, `Setup.reopenConfigured` and `Provision`, and probes usability with `vhList`; test 7. |

**Known, not fixed here (pre-existing).** `runRemoteBytes` and
`runRemoteStream` bypass the askpass wrapper (`cdb10b3`); `rsyncTransferIO` lacks
the askpass env. Both affect key machines today and are not made worse; recorded,
not expanded.

---

## 10. Not in this design

Key rotation · multiple keys/passwords per machine · keys for non-machines · jump
hosts · password strength policy · keyboard-interactive · `~/.ssh/config`
ownership · migrating off `identity` · repo deploy keys' algorithm (follow-up).
