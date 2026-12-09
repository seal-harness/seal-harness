# Machine SSH authentication — Design

**Status**: **round 1 reviewed; gate NOT passed.** Five reviewer passes ran, but
not as five independent agents — this session is `role: leaf` and cannot spawn
subagents. The limitation and the full triage are in
`docs/superpowers/specs/2026-12-09-machine-ssh-auth-triage.md`. This design is
un-gated until a session with the orchestrator role runs the real gate.
**Requirements**: `docs/superpowers/requirements/2026-12-09-machine-ssh-auth-requirements.md`
(the delta, frozen 2026-12-09) over
`docs/superpowers/requirements/2026-12-08-machine-ssh-key-requirements.md` (the
parent, still in force where the delta is silent).
**Branch**: `feat/machine-ssh-key` · **PR**: #436 (draft).
**Verified facts**: `~/.seal/memory/active/maya/seal-harness/ssh-auth-verified-facts.md`,
re-verified on this machine where noted below.

---

## 0. Scope, and the one decision taken without a fresh answer

This design implements exactly the delta. Nothing in the parent's "out of scope"
moves, and nothing here is a new user-facing behaviour beyond the delta's five
changes.

**Repo deploy keys stay on ed25519.** Requirements constraint 1 and "Out of
scope" both say so. The design question the requirements flag — *how do you
make the machine path structurally correct rather than correct at one call
site?* — is answered in §3 without touching `generateDeployKey` at all. I raised
this with the operator as instructed ("ask once, before designing the helper's
shape") and got no reply in this session, so I am proceeding on the frozen
delta's own instruction rather than inventing a scope change. If the operator
wants deploy keys folded in, §3.1 changes shape (a real algorithm parameter) and
everything else here is unaffected.

---

## 1. What exists today, and what actually has to move

| Concern | Today | Delta |
|---|---|---|
| Key algorithm | `generateDeployKey` (`src/Seal/Gateway/API.hs:5977`) hard-codes `["-t","ed25519"]` at `:5998`. Three real call sites: `:3484`, `:5692` (deploy keys), `:5939` (machines). | Machines get their own generator pinned to `-t ecdsa -b 384`. Deploy keys untouched. |
| When a key is made | As a side effect of create/update/test, inside `resolveMachineKeyOnSave` (`:5865`). | **Create key** button, before Save, into a *pending* location. |
| The form | `Key` text box + `Make a key` button + a passphrase prompt. `MachineForm` carries `key: string` and `generateKey?: boolean`. | Three tabs. `MachineForm` carries one explicit mode. |
| Auth methods | Key only (supplied or generated). | Key, or **password**. |
| ed25519 warning | None. | Warn (never refuse) on an existing ed25519 key, encrypted too, without asking for its passphrase. |
| Save gating | Add machine gated on a test. Existing machine never gated. | Existing machine gated when the change affects authentication. |
| Vault keys | `machine-key-passphrase:<name>`. | Plus `machine-password:<name>` and `machine-pending-key-passphrase:<token>`. |

Everything else the parent fixed — `-i <path> -o IdentitiesOnly=yes -o
IdentityAgent=none` exclusivity, host-key pinning, refuse-when-vault-closed,
never-delete-a-file-we-did-not-create, the deprecated `identity` field — is
unchanged and must stay passing.

---

## 2. Key type: the machine path cannot regress to ed25519

### 2.1 The verified trap

Re-verified on this machine just now:

```
$ ssh-keygen -t ecdsa   -f k256 -N ""     → ssh-keygen -l → 256 SHA256:… (ECDSA)
$ ssh-keygen -t ecdsa -b 384 -f k384 -N "" → ssh-keygen -l → 384 SHA256:… (ECDSA)
```

`-t ecdsa` alone is **nistp256**, a different and weaker curve. `-b 384` is
load-bearing, and a test that asserts only "ecdsa" would pass against the bug.
The `.pub` first field is `ecdsa-sha2-nistp256` vs `ecdsa-sha2-nistp384`
respectively; `ssh-keygen -l` reports `256 (ECDSA)` vs `384 (ECDSA)`.

### 2.2 Shape: two named generators, one private primitive, one CI guard

The hazard the requirements name is "a parameterised helper whose default is
still ed25519". A parameter is a value someone can get wrong. So there is **no
algorithm parameter anywhere** on the machine path:

```haskell
-- Seal.Gateway.API (private)

-- | Mint a keypair for a MACHINE. There is no algorithm argument and no
-- default: the argv below is the only place a machine key's type is decided,
-- and it is one visible line. NIST P-384, never ed25519, never nistp256 —
-- `-t ecdsa` without `-b 384` silently produces nistp256 (verified on
-- OpenSSH 10.2p1), which is the trap this line exists to avoid.
generateMachineKey :: VaultHandle -> Text -> FilePath -> Text -> IO (Either Text Text)
generateMachineKey = generateKeypairWith
  (KeygenPlan ["-t", "ecdsa", "-b", "384"] "seal-machine-key")

-- | Mint a keypair for a REPO DEPLOY KEY. Unchanged behaviour, deliberately:
-- see requirements constraint 1 and the follow-up issue.
generateDeployKey :: VaultHandle -> Text -> FilePath -> Text -> IO (Either Text Text)
generateDeployKey = generateKeypairWith
  (KeygenPlan ["-t", "ed25519"] "seal-deploy-key")

-- | The mechanics both share: random 32-byte passphrase → vhPut → ssh-keygen
-- → read .pub. NOT exported. The algorithm lives in the plan, never in a
-- default, so `generateKeypairWith` cannot mint a key whose type it chose.
data KeygenPlan = KeygenPlan { kpAlgArgs :: [String], kpCommentPrefix :: String }
generateKeypairWith :: KeygenPlan -> VaultHandle -> Text -> FilePath -> Text -> IO (Either Text Text)
```

`generateDeployKey`'s argv output is byte-identical to today
(`["-t","ed25519","-f",…,"-N",…,"-C","seal-deploy-key-"<>id]`), so deploy-key
tests and on-disk behaviour do not move. The `-C` comment prefix keeps its
trailing `-`, producing `seal-machine-key-<name>` for machines.

### 2.3 Two test layers, because "structural" is a claim about future edits

1. **Behavioural** — call `generateMachineKey` against the fake vault and assert
   the artefact, not the code: the `.pub` line begins `ecdsa-sha2-nistp384`, and
   `ssh-keygen -l -f <key>.pub` reports a line containing `384` **and**
   `(ECDSA)`. Done-when 3 says a `256 (ECDSA)` result fails, and this test fails
   on it. A second assertion runs `ssh-keygen -y -P '' -f <key>` and checks the
   blob's algorithm field is `ecdsa-sha2-nistp384`.
2. **Source guard** — in the established idiom of
   `test/Seal/CapabilityScopingWorkdirFsFailSpec.hs`, extract
   `generateMachineKey`'s source block from `src/Seal/Gateway/API.hs` and assert
   it contains `ecdsa` and `384` and does **not** contain `ed25519`; and assert
   `generateDeployKey` is called from exactly the two deploy-key sites and never
   from a machine handler. This is what catches the *next* person, which is the
   requirement's actual demand.

---

## 3. The pending key: Create key before Save

### 3.1 Why the key cannot be made at the machine's final path

Requirement: "Create key writes to a pending path; Save moves it into place, so
an abandoned form cannot break a working machine." For an **existing** machine
the final path *is* `generatedKeyPath paths name`, i.e. the live, working key.
Minting there on button press would destroy a working machine's authentication
the moment someone tried the feature and then cancelled. That is precisely
constraint 5's prohibition.

### 3.2 A client-held token, no server-side registry

Create key returns an opaque token; the token mechanically names both halves of
the pending pair:

```haskell
-- Seal.Config.Machines
pendingMachineKeyPath    :: SealPaths -> Text -> FilePath   -- machineKeysDir </> ("pending-" <> token)
pendingPassphraseVaultKey :: Text -> Text                   -- "machine-pending-key-passphrase:" <> token
```

The token is `generateToken 16` — `Seal.Security.Crypto:57`, which is
`getRandomBytes` from crypton's system entropy rendered as lowercase hex. Not
`randomByteString`, which `generateDeployKey` uses and which goes through
`randomRIO`: that is a Mersenne-style generator, and a filename and a vault key
name are exactly the kind of thing this repo already uses `generateToken` for.
32 hex characters, and **validated on every use** as `^[0-9a-f]{32}$` before it
is turned into a path or a vault key.
That regex is what makes the token safe to hold client-side: it cannot contain a
separator, a dot, or a dash, so it cannot escape `machineKeysDir`. There is no
in-memory map, so a gateway restart mid-form does not orphan state, and there is
nothing to garbage-collect.

The passphrase for a pending key is stored under the **pending** vault key, not
the machine's. Otherwise abandoning the form would leave a passphrase under
`machine-key-passphrase:<name>` for a key whose public half was never installed —
and a later machine created with that name would inherit a passphrase for a
keyfile it does not have, which is a silent auth failure of exactly the kind #424
was filed about.

### 3.3 Endpoints

| Method | Path | Purpose |
|---|---|---|
| `POST` | `/api/machines/:name/key` | Mint a pending key for `name`. → `201 {pending_key, public_key}` |
| `DELETE` | `/api/machines/:name/key/:token` | Discard a pending key ("Use no key" / "Create a different key" then leave). → `204` |

`:name` is used only as the label for the eventual comment and for the final
path at Save; **the machine need not exist**, which is what lets the Add form
create a key before the machine does. `name` is validated by `mkMachineName`
first, so it cannot be a path fragment.

Both require an open vault; a closed vault refuses with the delta's wording and
**never** writes an unencrypted private key (constraint 4). Discard deletes the
pending keyfile, its `.pub`, and its vault entry — all three are
Seal-created, so `keyIsSealOwned`-style scruples do not apply, but the token
validation still runs first.

### 3.4 How Save consumes it

`resolveMachineKeyOnSave` gains one input, the body's `pending_key` token, and
one rule that runs **before** the existing `key`-field cases:

```
pending_key present  → pendingMachineKeyPath token must exist (else 400 "that
                       key is no longer pending; press Create key again")
                     → rename pending → generatedKeyPath paths name   (same filesystem, atomic)
                     → rename pending .pub → final .pub
                     → re-put the passphrase under machinePassphraseVaultKey name
                     → vhDelete the pending vault key
                     → mfcKey = Just (generatedKeyPath paths name)
```

Ordering matters and is deliberate: the vault entry is written **before** the
rename, so a crash between the two leaves a passphrase for a keyfile that does
not exist (harmless, overwritten on the next Create key) rather than a keyfile
whose passphrase is missing (a machine that cannot connect). This mirrors the
`vhPut`-before-upsert ordering already relied on at `API.hs:3506`.

A pre-existing Seal-owned keyfile at the final path is replaced by the rename,
which is the requested "create a different key replaces the pending one"
semantics extended to the stored one. A **user-supplied** path is never touched,
because the final path is always under `machineKeysDir`.

### 3.5 `key = ""` in `machines.toml` still works

The parent's TOML surface is unchanged by the delta — `config/templates/machines.toml`
documents `key = ""` as "Seal makes a keypair". So `resolveMachineKeyOnSave`'s
existing generate branch stays and now calls `generateMachineKey`. That is the
**second** machine call site, and the reason §2.3's guard test asserts on call
sites rather than only on behaviour.

### 3.6 Orphans, and why they need a sweeper

The token design has one consequence that must be bounded rather than ignored:
**a pending key whose form was abandoned leaves a keyfile and a vault entry
behind.** Closing the browser tab sends no request, so "Discard" cannot be relied
on. Two files and one vault entry per abandoned attempt, forever, is not
acceptable in a product whose whole posture is about not leaving secrets in
unexpected places — and a vault entry is the worse half, because it is the part
nobody can see.

So pending artefacts are **expired**, on the same principle the repo already uses
for `enrollment-grant.json`: ephemeral state under a known prefix, swept on boot.

- Pending keyfiles are named `pending-<token>` under `machineKeysDir` **and carry
  their creation time in their mtime** — no sidecar, no index.
- At boot, and before each Create key, sweep `machineKeysDir` for `pending-*`
  entries older than **1 hour** and delete the keyfile, its `.pub`, and the vault
  entry named `machine-pending-key-passphrase:<token>`.
- 1 hour is chosen to be longer than any plausible form-filling session and far
  shorter than "forever". It is a constant with a comment, not a requirement.
- Sweeping is **best effort and never blocks boot**: a failure to sweep logs a
  warning and continues, exactly like `recordDiscoveredOs`. A stale pending key is
  not a security problem (it is an encrypted private key whose passphrase is in
  the vault, and it is not named after any machine), it is untidiness.
- The sweep only ever touches `pending-` prefixed names inside its own directory,
  so it cannot delete a machine's working key or anything the operator owns.

---

## 4. Password authentication

### 4.1 Model

`MachineKey` (`src/Seal/Tools/Exec/Types.hs:111`) gains one arm:

```haskell
| MkPassword Text
  -- ^ Sign in with a password stored in the vault under this key. Carries the
  -- key NAME, which is not a secret. There is no key file, so 'keyFilePath' is
  -- 'Nothing' and ssh is offered no identity at all.
```

The three projections stay total and mechanical, which is the whole reason the
type exists:

| | `MkNone` | `MkGenerated p vk` | `MkSupplied p mvk` | `MkPassword vk` |
|---|---|---|---|---|
| `keyFilePath` | `Nothing` | `Just p` | `Just p` | `Nothing` |
| `mkVaultKeyName` | `Nothing` | `Just vk` | `mvk` | `Just vk` |
| `keyIsSealOwned` | `False` | `True` | `False` | `False` |

`Show` stays: it holds a path and a vault key name, never a secret. The
existing `LogRedactionSpec` covers this and gains a `MkPassword` case.

### 4.2 ssh argv: password means password only

Verified on this machine with `ssh -G`:

```
-o BatchMode=no -o PreferredAuthentications=password -o PubkeyAuthentication=no
-o NumberOfPasswordPrompts=1 -o IdentitiesOnly=yes -o IdentityAgent=none
  → preferredauthentications password
    pubkeyauthentication false
    numberofpasswordprompts 1
    identitiesonly yes
    identityagent none
    batchmode no
```

Note `IdentitiesOnly=yes` **with no `-i`** is the documented macOS trap *only
when you want agent keys*. For password auth we want them gone, so the same two
options that are harmful for the keyless default are exactly right here. This is
a per-arm decision, and the comment must say why the two cases differ, or the
next reader will "fix" it.

**ssh options are first-wins, and that is load-bearing here.** Verified on this
machine: `-o PreferredAuthentications=publickey -o
PreferredAuthentications=password` renders `publickey`, and the reverse renders
`password`. `withMachineKeyRunner` rewrites `BatchMode=yes` by *appending*
`["-o","PreferredAuthentications=publickey"]` at the end of the argv, so the
rendered value depends on argument order rather than on which option was meant
to win. For `MkPassword` this is safe for two independent reasons, both of
which must be asserted rather than argued:

1. The password arm emits no `BatchMode=yes` token, so the rewrite does not
   match and nothing is appended.
2. `PreferredAuthentications=password` is emitted **before** any position the
   rewrite could occupy, and first-wins preserves it.

The test therefore asserts the *rendered* `ssh -G` value (or the exact argv
order), not the mere presence of a token — a presence check passes against the
broken order, which is exactly the failure that produced the host-key
classification regression in commit `0bd126c`.

The auth block is built from `scKey`, so it belongs in the pure argv builders —
`sshExecArgv` (`Remote.hs:97`), `sshExecArgvForwarding` (`:144`) and
`rsyncRshString` (`AgentMetaCache.hs:190`) — as one shared `authArgs` helper so
all three cannot drift. Today `Remote.hs` emits `BatchMode=yes` unconditionally
and `withMachineKeyRunner` *rewrites* it to `no` at spawn time; the password arm
emits `BatchMode=no` directly and contains no `BatchMode=yes` token, so that
rewrite is a no-op for it and no ordering hazard is introduced.

Why each option is load-bearing (all verified, none rediscovered):

- `BatchMode=no` — with `BatchMode=yes` the askpass helper is invoked **0
  times** at any `NumberOfPasswordPrompts`. Same trap as key passphrases.
- `NumberOfPasswordPrompts=1` — bounds a stale password to exactly one attempt,
  so a wrong stored password cannot lock an account with three retries.
- `PreferredAuthentications=password` + `PubkeyAuthentication=no` — "Shall try
  the password and **only** the password." Without this, ssh silently falls back
  to keys or the agent, and a machine the operator set to password auth would
  "work" for a reason nobody chose.
- `StrictHostKeyChecking=yes` (already unconditional) — with an unknown host key
  the helper is **never invoked**, so a password can never be typed into a
  host-key answer. Verified: ssh fails with "Host key verification failed"
  instead. This is the delta's host-key requirement, satisfied by the existing
  posture with no new work; it gets a test anyway.

### 4.3 Reusing the passphrase machinery

`withMachineKeyRunner` (`Workdir.hs:641`) is structured around the assumption
that a machine with a secret **has a key file**: it starts
`case keyFilePath (scKey sshCfg) of Nothing -> pure runner`, and every branch
below that first line takes a `keyPath`. `MkPassword` has no key file, so
under the current structure it takes the `Nothing` branch, returns the runner
unwrapped, and the password is never armed. **Password auth would not work at
all.** This is the one genuinely structural defect in the first draft of this
design, and it is why the function is restructured rather than patched.

The restructure is: **dispatch on the auth mode, not on the key path.**

```haskell
withMachineKeyRunner paths name mVault sshCfg runner =
  case secretVaultKey (scKey sshCfg) of
    -- No secret at all (MkNone): nothing to decrypt, nothing to sign in with.
    Nothing -> pure runner
    Just vaultKey -> case mVault of
      -- The vault is closed. Whether that is worth a warning depends on
      -- whether a secret is actually required, which is a property of the
      -- MODE, not of a file: a password machine always needs it; a key only
      -- when the key is encrypted.
      Nothing -> do
        required <- case scKey sshCfg of
          MkPassword _ -> pure True
          MkSupplied p Nothing -> pure False          -- unencrypted by declaration
          _ -> keyFileNeedsPassphrase' (scKey sshCfg)  -- probe only when a key exists
        when required $ globalLogIO WarningS …
        pure runner
      Just vh -> do
        eSecret <- vhGet vh vaultKey
        case eSecret of
          Left _ -> do
            required <- case scKey sshCfg of
              MkPassword _ -> pure True
              _ -> keyFileNeedsPassphrase' (scKey sshCfg)
            when required $ globalLogIO WarningS …
            pure runner
          Right bytes -> … arm askpass, as today …
  where
    -- The machine's OWN vault key when the mode names one; otherwise the
    -- legacy name-derived key for a supplied key whose encryption state the
    -- pure resolver could not learn.
    secretVaultKey k = mkVaultKeyName k <|> case k of
      MkSupplied _ _ -> Just (machinePassphraseVaultKey name)
      _              -> Nothing
```

Two properties matter and both are load-bearing:

- `secretVaultKey` is `Nothing` for `MkNone` only, so a password machine always
  reaches the askpass arming branch.
- `keyFileNeedsPassphrase'` is a **mode-aware** replacement for
  `keyFileNeedsPassphrase`: it returns `False` for `MkNone`, `True` for
  `MkPassword`, and only runs the `ssh-keygen` probe when there is a key file to
  probe. Calling the existing `keyFileNeedsPassphrase` on a password machine
  would run `ssh-keygen -y -P '' -f <no path>`, which is both wrong and the
  prompting trap §5 avoids. Both places that probe today (`Workdir.hs:656`,
  `:670`) go through the replacement.

The existing name-derived vault key stays reachable for exactly one case —
a supplied key that turns out to be encrypted, which the pure resolver cannot
know — so today's key paths keep their current behaviour and the pending and
password modes gain theirs without a special case at any call site.

```haskell
-- The armed-runner table, for reference (unchanged from today except that more
-- modes reach it):
--   MkGenerated  → vaultKey = the mode's own key
--   MkSupplied   → vaultKey = the mode's key, else the name-derived fallback
--   MkPassword   → vaultKey = the mode's own key, never a file probe
--   MkNone       → returns the runner unwrapped
```

The password is delivered by the **same** helper, the same
`SSH_ASKPASS_REQUIRE=force`, and the same `SEAL_ASKPASS_SECRET` env —
`askpassSecretEnv` takes a `Text` and does not care whether that text is a
passphrase or a password. Nothing about the helper changes.

`SEAL_ASKPASS_SECRET` is already in `UntrustedIO.hs:659`'s stripped-env list, so
a password cannot leak into a remote child's environment either. That is a
coincidence worth asserting in a test rather than assuming.

### 4.4 Storage, never-echo, and forgetting

- Vault key `machine-password:<name>` (`machinePasswordVaultKey`), next to
  `machinePassphraseVaultKey`, same `vhPut`.
- Never returned: `machineDetailJson` gains `"auth"` and `"key_algorithm"` but
  **no** password field of any kind, and no boolean that would let a caller
  distinguish "password set" from "password set to X". A `password_set: bool`
  is acceptable and necessary for the UI; the value is not.
- Never logged: the body is never logged today (no access log middleware; the
  machine handlers are the only consumers of `collectBody`), and this design adds
  no logging of it. A test pins that the password string does not appear in the
  API response body.
- **Switching away forgets it.** Any save whose resolved auth is not
  `MkPassword` and whose stored machine had one → `vhDelete (machinePasswordVaultKey name)`.
  Failure to delete is logged as a warning and does not fail the save (the
  machine is already no longer using it).

### 4.5 How the auth mode is persisted

`resolveKey` (`Config/Machines.hs:456`) is **pure and reads only
`machines.toml`**. It is what produces `scKey` for every session, and it runs at
boot with no vault and no IO. So a machine's auth mode must be a *file* fact,
and `MkPassword` is therefore unreachable unless the file says so. Any design
that kept the mode only in a vault entry would be broken for sessions — and
that is precisely the requirement "a session that runs on the machine signs in
with the stored password without asking anyone".

`MachineFileConfig` gains one field, written by the CRUD API and readable by
hand:

```toml
auth = "password"      # absent means "key": the only other value
```

| `auth` | `key` field | Result |
|---|---|---|
| absent or `"key"` | absent | `MkNone` (unchanged) |
| absent or `"key"` | `""` | `MkGenerated` (unchanged) |
| absent or `"key"` | `"/path"` | `MkSupplied` (unchanged) |
| `"password"` | ignored | `MkPassword (machinePasswordVaultKey name)` |

A `"password"` machine that also carries a `key` line is not a new error class:
the tab model makes it unrepresentable in the UI, so at the file layer
`auth = "password"` wins and the `key` line is left untouched on disk — never
rewritten, never deleted. A boot warning names such a machine once, so a
hand-edited contradiction is visible rather than silently resolved.

Two consequences worth stating because they are easy to get wrong:

* **An unknown `auth` value is a rejection, not a silent default.** Otherwise a
  typo (`auth = "pasword"`) would quietly downgrade a password machine to
  keyless auth, which may well connect through the agent and hide the mistake.
  This is a new `RejectReason` arm, `RrUnknownAuth !Text`, rendered for the
  operator and content-free for the model, matching the existing discipline.
* **`auth` is an added codec field, not a change to `key`.** Every field in
  `machineFileCodec` (`Machines.hs:229`) is `Toml.dioptional`, so adding one is
  compatible in both directions: an old file decodes with `auth` absent, and an
  old Seal reading a new file ignores it.

---

## 5. The ed25519 warning, without a passphrase

Verified on this machine: the algorithm name is plaintext in an encrypted
OpenSSH private key. Decoding the wire format of an encrypted key gives
`openssh-key-v1\0`, ciphername `aes256-ctr`, kdfname `bcrypt`, then the
length-prefixed public-key blob whose first field is `ecdsa-sha2-nistp384` /
`ssh-ed25519` / `ssh-ed25519`. No passphrase, no key material, no subprocess.

So the probe is a **pure parse**, `keyFileAlgorithm :: ByteString -> Maybe Text`,
over the first public-key blob:

```
magic "openssh-key-v1\0"
u32-len ciphername, u32-len kdfname, u32-len kdfoptions
u32 nkeys, then u32-len public-key blob  → u32-len algname → algname
```

`Nothing` for anything not in that format (a legacy PEM RSA file, a truncated
file, a file that is not a key). `Nothing` never warns: a legacy PEM key is not
ed25519, and guessing on a parse failure is how a security warning becomes noise.

**Deliberately not `ssh-keygen -y -P ''`.** Verified: on an encrypted key with
stdin held open it hangs until killed (`exit 124` after 8s); that is the trap the
requirements and `Agent.hs:352` both name. `ssh-keygen -l` also works on
encrypted keys and does not prompt (verified), but it puts a subprocess on a
gateway request path that a hostile or unlucky file could stall, and its output
is a human string. The pure parse is bounded by construction and unit-testable
against fixture bytes.

Surfacing:

- Detail JSON gains `"key_algorithm": "ecdsa-sha2-nistp384" | "ssh-ed25519" | … | null`.
- The editor and the Existing key tab show the warning when it is `ssh-ed25519`:
  *"This is an ed25519 key, which Seal does not consider secure. Use an
  ecdsa-sha2-nistp384 key instead."* Advice, not a refusal — Save stays enabled
  and the machine still connects (Done-when 5).
- A machine whose *stored Seal-generated* key is ed25519 (a key minted earlier in
  this feature's history) reports the same warning and offers **Create key**
  (Done-when 6/7 path). No key is deleted or replaced silently.

---

## 6. Frontend

### 6.1 The form model

`MachineForm` (`frontend/src/core/machines/machines.ts:18`) currently encodes the
three-way auth distinction as `key: string` + `generateKey?: boolean`, which is
what makes "no key", "make one" and "a path" collide. One explicit mode replaces
both:

```ts
// ONE vocabulary, shared by the wire request, the wire response and this type.
// The tab labelled "Existing key" is mode 'key'; "Make new key" is 'generate';
// "Password" is 'password'. There is no fourth spelling anywhere.
export type AuthMode = 'key' | 'generate' | 'password'

export type MachineForm = {
  name: string; host: string; user: string; port: string; workspace: string
  /** Exactly one of the three ways to authenticate. */
  auth: AuthMode
  /** The path, when auth === 'key'. Empty means "no key at all". */
  key: string
  /** Where the pending key came from, once Create key has run. */
  pendingKey: { token: string; publicKey: string } | null
  /**
   * The password, when auth === 'password'. Write-only: sent once with a save
   * or a test and never rendered back, because the gateway never returns it.
   */
  password: string
}
```

`keyField` becomes `authField`, producing the wire body:

| Mode | Wire |
|---|---|
| `key`, path given | `{auth:'key', key: <path>}`, plus `key_passphrase` on the one save that answers the prompt |
| `key`, empty path | `{auth:'key'}`, meaning no key at all |
| `generate`, pending key held | `{auth:'generate', pending_key: <token>}` |
| `generate`, no key yet | `{auth:'generate'}` |
| `password` | `{auth:'password', password: <value>}` |

The persisted `auth` in `machines.toml` (§4.5) is this same vocabulary with
`generate` narrowed to `key` at write time — `generate` is a transient intent,
not a lasting state, because once a key exists the machine is a key machine.

**The passphrase prompt does not disappear; it moves.** The delta says Existing
key is "Today's behaviour, moved", and the parent fixes "ask the operator for
the passphrase once, at save time". So the one-shot `key_passphrase` request
field, the `key_passphrase_required` error code, and the `PassphrasePrompt`
component all stay exactly as they are — the prompt is rendered **inside the
Existing key tab** instead of beside a `Key` field. It is one-shot either way:
the value goes from local state straight into the save or test request and is
never put into `MachineForm`, so it cannot be re-rendered into the page or kept
after the request. `keyPassphrase` is therefore absent from `MachineForm` for
the same reason it is absent today, not because encrypted supplied keys stopped
needing it.

`machineChanged` compares `auth`, `key`, the pending token, and *whether* a
password is present — not the password's value, which is always write-only and
would otherwise report "changed" forever once typed. A new password that differs
from nothing in the response is still a change because `d.auth !== 'password'`
before the switch; a re-typed password on an already-password machine is not a
change, and that is the honest answer (there is nothing to compare against, and
re-saving it is not required).

The passphrase for a *created* key is Seal's own random one and never touches the
browser: Create key returns only the public half. A *supplied* encrypted key uses
the one-shot `key_passphrase` request field described above.

`password` is in the form (unlike `keyPassphrase`) because it is an ordinary
field the operator types and may correct before saving, and because on the Add
path it must survive the test-then-add sequence. It is stripped from
`machinePatch` unless `auth === 'password'`, so it cannot ride along on a key save.

One subtlety the tab model introduces, stated because it is the kind of thing
that ships broken: **switching away from Password and back must not resurrect a
typed password.** Leaving the Password tab clears `password` to `''`, so
returning shows an empty field and `machineChanged` reports "no change" against a
password machine with a stored password (`password_set: true`, `password: ''`).
Saving while on a *different* tab is what forgets the stored one (§4.4); merely
visiting the Password tab does nothing.

### 6.2 The section

One `SshAuthentication` component in `MachineFields.tsx`, used by **both**
editors, copying `RawJsonDialog.tsx`'s tab pattern (`role="tablist"` /
`role="tab"` / `aria-selected` / `aria-controls` / `role="tabpanel"` /
`aria-labelledby`; `btn btn-sm`, `btn-primary` for the selected tab). The fields
of the unselected tabs are not rendered at all, which is the delta's "not shown".

`local` renders no `SshAuthentication` at all — `LocalMachine` already returns
before `MachineFields`, so this needs no code, only a test (Done-when 11).

| Tab | Contents | States |
|---|---|---|
| Existing key | Path input; the ed25519 warning when `key_algorithm` says so | empty path is valid ("no key") |
| Make new key | Empty: `No key yet.` + `[Create key]` + the explanation from the delta. Created: read-only public key + `[Copy]` + `[Create a different key]` + `[Use no key]` | created / not-created / **busy** ("Making a key…") / **vault closed** (the gateway's refusal, verbatim) / **error** |
| Password | `type="password"` input, `autoComplete="new-password"` | empty is valid (means "no password" → not this tab) |

The created-key public field is a read-only `<textarea className="input mono">`
so a long line wraps rather than scrolls out of view, and Copy reports through
`role="status"` (the existing `PublicKey` component already does this and is
reused, moved into the tab).

### 6.3 Save gating on an existing machine

A test pass is bound to a JSON probe key, exactly as `NewMachineEditor` already
does. The two editors differ, and the difference is the requirement:

```ts
// Add machine: unchanged — a test must reach the workspace it is about to use.
probe = [name, host, user, port, workspace, auth, key, pendingToken, hasPassword]

// Existing machine: only what can affect reaching the machine.
probe = [host, user, port, auth, key, pendingToken, hasPassword]
```

`workspace` and "making it the default" are absent from the editor's probe, so
those edits never demand a test; a new key, a new password, a changed host/user/
port, or a different tab all withdraw the pass. The reason Save is unavailable is
rendered in the same words the Add form uses, from the same string constant —
`aria-describedby` on the Save button ties it to the button so a screen reader
says why it is disabled.

---

## 7. Tests

Each item names what fails if the behaviour regresses. All Haskell tests go in
the existing spec modules; the frontend in `vitest`; the tabs also in Playwright.

**Haskell**

1. `generateMachineKey` produces `ecdsa-sha2-nistp384`: `.pub` prefix, `ssh-keygen
   -l` reports `384` and `(ECDSA)`, and `ssh-keygen -y`'s blob header agrees
   (Done-when 3; fails on a `256 (ECDSA)` key).
2. Source guard: `generateMachineKey` contains no `ed25519`; `generateDeployKey`
   has no machine call site (Done-when 4).
3. `generateDeployKey` still emits `-t ed25519` — the deploy path did not move.
4. `keyFileAlgorithm`: ed25519, ecdsa-384, ecdsa-256, an **encrypted** ed25519,
   a legacy PEM RSA, junk, truncated, empty → typed answers, no subprocess, no
   hang. The encrypted fixture is the one thing that proves the no-passphrase
   property (Done-when 6).
5. Pending key lifecycle: create → pending files + pending vault key exist and
   the machine's own vault key does not; save → final files exist, pending gone,
   passphrase moved; **abandon** (create, then discard, or create then never
   save) → the machine's stored key and passphrase are byte-identical to before,
   and its test still resolves the old key (Done-when 10).
6. A stale token (already consumed, malformed, `../`, wrong length) is refused
   and never becomes a path.
7. `MkPassword` argv, for all three builders (`sshExecArgv`,
   `sshExecArgvForwarding`, `rsyncRshString`): contains no `-i` and no
   `BatchMode=yes`, and asserts the **rendered** auth outcome via `ssh -G`
   (`preferredauthentications password`, `pubkeyauthentication false`,
   `numberofpasswordprompts 1`, `batchmode no`). A presence check on the
   `-o PreferredAuthentications=password` token is *not* sufficient: ssh is
   first-wins, so a later append could override it and a presence check would
   still pass (§4.2).
8. `MkNone`/`MkGenerated`/`MkSupplied` argv is unchanged — the password work did
   not disturb the key path (this is the regression that would hit #424).
9. Save with a password → vault has `machine-password:<name>`; the PUT response
   body does not contain the password string; switching to `existing` deletes
   the vault entry; switching from `existing` to `password` deletes the
   passphrase entry only if it was Seal's own.
10. `withMachineKeyRunner` with `MkPassword` arms askpass from the password's
    vault key; with a missing vault entry it logs and does not crash (the probe
    path must skip `keyFileNeedsPassphrase` when there is no key file).
    Explicitly: `MkPassword` must **not** return the runner unwrapped — the
    regression that makes password auth silently fall back to ssh's own
    methods (§4.3).
11. `auth = "password"` in `machines.toml` resolves to `MkPassword` at boot with
    no vault and no IO; `auth = "pasword"` is rejected with `RrUnknownAuth`;
    `auth` absent and `key = ""`/`/path` still resolve exactly as before (§4.5).
12. Detail JSON: `auth` and `key_algorithm` present; a password machine reports
    `auth: "password"` and `password_set: true`; no password value anywhere in
    the JSON, and no field whose value changes when the password changes.
13. Password + untrusted host key → the test fails with the host-key message and
    the askpass helper is **not** invoked (Done-when: no password into a host-key
    answer).

**Frontend (vitest)**

14. The three tabs render, exactly one panel is visible, and the other tabs'
    fields are absent from the DOM.
15. Create key in the Add form: pressing it POSTs and shows the public key with
    Copy, **before** any save; Add machine stays disabled until a test passes.
16. Create key in the editor: Save changes stays disabled after Create key until
    a test passes; a workspace-only edit leaves Save enabled with no new test
    (Done-when 9).
17. Changing the tab withdraws a test pass.
18. The password field is `type=password` and its value never appears in a
    rendered text node or an `aria-describedby` target.
19. An encrypted key typed into the Existing key tab still opens the passphrase
    prompt, and answering it retries with `key_passphrase` set (the prompt moved,
    it did not disappear).
20. `local` renders no SSH Authentication section (Done-when 11).

**Playwright** (`frontend/e2e/15-machines.spec.ts`)

21. The existing add/change/default/delete walkthrough, updated for the tabs.
22. A machine added with **Make new key** → Create key shows a public key that
    begins `ecdsa-sha2-nistp384`, Copy works, the API reports
    `key_algorithm: "ecdsa-sha2-nistp384"`, and Test connection passes
    (Done-when 1–3, 12).

---

## 8. Migration and blast radius

- **Existing installs.** No `machines.toml` key is rewritten. A machine with a
  Seal-generated ed25519 key keeps working, gains a warning, and is offered
  Create key. A machine with `key = ""` regenerates only when something asks it
  to — today that is only a save that sends the field, so first boot does not
  rotate anyone's auth.
- **`MachineKey` gains a constructor.** 51 `MachineKey` references and 57
  constructor matches across `src` and `test`; every `case` is exhaustive without
  a wildcard, so the compiler enumerates the work. That is the intended cost: a
  new auth method should not be able to slip past a total function.
- **`machines.toml` gains `auth`.** Additive and `dioptional`, so old files and
  old binaries both read and write it safely (§4.5). No existing key is
  rewritten and no existing machine changes which method it uses, because an
  absent `auth` means `key` — today's meaning.
- **`MachineKey` gains no new reachable state for existing machines.** The
  `MkPassword` arm is produced only by `auth = "password"`, which nothing writes
  unless the operator chooses the Password tab.
- **API is additive.** New request fields (`auth`, `pending_key`, `password`) and
  new response fields (`auth`, `key_algorithm`, `password_set`) are additive; a
  client that sends none of them gets today's behaviour, so an old UI and a new
  gateway do not conflict.
- **Nothing deletes a user file.** Unchanged from the parent, and re-asserted by
  test 5 for the new pending path.

---

## 9. Risks and how each is closed

| Risk | Closure |
|---|---|
| A machine key minted as nistp256 by a missing `-b 384` | Test 1 asserts `384 (ECDSA)`, not "ecdsa"; test 2 asserts the source block. |
| Someone "fixes" `IdentitiesOnly=yes` for the password arm, re-enabling the agent | Comment states the two cases differ and why; test 7 asserts no `-i` and the rendered password-only outcome. |
| `withMachineKeyRunner` returns early for a machine with no key file, so a password is never armed | §4.3 restructures the guard onto the auth mode; test 10 asserts it explicitly. |
| ssh's first-wins option precedence lets an appended `PreferredAuthentications=publickey` override the password arm | Test 7 asserts the `ssh -G` outcome, not token presence (§4.2). |
| A password leaks into a response, a log, or a remote child's env | Test 12 (response), existing `LogRedactionSpec` (+`MkPassword`), `UntrustedIO.hs:659` stripped-env list. **Verified for this design**: `Server.hs` installs no access-log middleware (no `logStdout`, no `RequestLogger`) and the machine handlers are the only readers of `collectBody`, so a request body is not logged — which also closes the unverified item carried in PR #436's body. |
| An abandoned form breaks a working machine | Pending path + token, never the live path; test 5. |
| A pending passphrase orphans and poisons a later machine of the same name | Pending keys live under a token-derived vault key, never the machine's; test 5. |
| A subprocess probe hangs a gateway request | No subprocess: pure parse (test 4 covers the encrypted-key trap). |
| The password path silently falls back to keys, hiding a misconfiguration | `PreferredAuthentications=password` + `PubkeyAuthentication=no`; test 7. |
| A typo in `auth` silently downgrades a password machine to keyless | `RrUnknownAuth` rejection, not a default (§4.5); test 11. |

**Known, not fixed here (pre-existing).** `runRemoteBytes` and `runRemoteStream`
still bypass the askpass wrapper, so an encrypted key cannot decrypt on the
file-explorer download/chunked-read path (commit `cdb10b3` tracks it). It affects
key machines today, independently of this delta, and is not made worse by it.
Filed as a known gap rather than expanded into this change.

---

## 10. Not in this design

Key rotation · multiple keys or passwords per machine · keys for anything other
than machines · jump hosts · password strength policy · keyboard-interactive
(still out of scope, and verified useless: it does not consult the helper) ·
`~/.ssh/config` ownership · migrating anyone off `identity` · repo deploy keys'
algorithm (follow-up issue).
