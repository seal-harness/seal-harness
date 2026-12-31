# Machine SSH key — requirements

**Status:** approved by Mighty 2026-12-08; implementation in progress.
**Issue:** B15 / #424.
**Decision record:** `~/.seal/memory/active/maya/seal-harness/ssh-key-decision.md`
(verified OpenSSH facts). Read that first; it is not repeated here.

## The problem

A machine in `machines.toml` may name an SSH key via `identity`. That field has
no validation, no way to supply a key that Seal generated, and no way to use a
passphrase-protected key at all. A fresh install has no key story whatsoever:
the operator must already have a key on disk, in the right place, with the right
permissions, or the machine simply does not connect.

`#424` was filed because a machine with `identity` set failed to authenticate.
The likely cause is that naming a key does **not** suppress ssh's other identity
sources, so the named key competes against the agent and every default identity
file inside `MaxAuthTries=6`.

## The behaviour

An optional per-machine key. Four inputs, four behaviours:

| Input | Behaviour |
|---|---|
| Field **absent** | No key configured. Today's behaviour exactly: fall back to `identity` if set, else ssh defaults. **No generation.** |
| Field present and **blank** (`key = ""`) | **Generate** an encrypted ed25519 keypair. |
| Path given, file **exists**, unencrypted | Use it directly. |
| Path given, file **exists**, encrypted | Ask the operator for the passphrase once, at save time; store it in the vault. |
| Path given, file **absent** | **Generate**, same as blank. |

**Generate** means: a random 32-byte passphrase, the passphrase stored in the
vault under a key derived from the machine name, an ed25519 private key
encrypted with that passphrase and written to Seal's own keyfile directory, and
the **public** key shown to the operator with a copy control so it can be pasted
into the target's `authorized_keys`.

This is the same shape `SourceRepo` already ships for repo deploy keys
(`CredDeployKey { cVaultKey }`, `srDeployKeyPublic`, `srKeyfilePath`).
`generateDeployKey` (`src/Seal/Gateway/API.hs`) is the implementation to port; it
is not a design problem.

### Why `key` and not `identity`

`identity` already exists and `config/templates/machines.toml` documents it as
`optional; agent if absent`. Anyone who read that and set a path expects
"use this key **in addition to** the agent". Reusing the name with
generate-on-blank would give them a different connection strategy, and — because
a missing path means generate — an install whose key sits on an unmounted volume
would silently mint a brand-new keypair and vault a passphrase, destroying a
working configuration.

So: `key` is added. `identity` keeps today's semantics exactly, is deprecated,
and resolution prefers `key` when both are present. When only `identity` is set,
boot logs one line saying so. This is a migration path, not two permanent
sibling fields.

## Constraints

1. **A private key never leaves the machine**, and never appears in a log, an API
   response, a transcript, or an error message. Only the public key is displayed.
2. **The vault holds every passphrase Seal owns.** Never write a passphrase to
   `machines.toml`, a temp file, or disk.
3. **Never delete a file Seal did not create.** On machine delete, remove the
   generated keyfile only if the path is under Seal's own key directory. A
   user-supplied path is never touched.
4. **`local` has no key.** The field is refused there.
5. **Vault closed → refuse to generate.** Never fall back to writing an
   *unencrypted* private key to disk. This is the worst available outcome in a
   security product.
6. **An install with the old `identity` field set must behave as before.** No
   silent change.
7. `/api/machines` detail JSON must never echo the passphrase or the keyfile
   contents — only the public key.

## Resolution and validation

A `key` value is validated at boot, not at connect time, so a bad key is a boot
report entry rather than a bare exec failure mid-session. Validation:

- Must normalise to an **absolute** path. `~` is expanded (ssh expands it for
  `-i`, but not where argv is built inside a single-quoted `rsync -e` string), and
  a **relative** path is refused — `ssh -G` confirms a relative path is passed
  through verbatim, which is a validation hole.
- Must not start with `-` (option injection).
- Must not contain control characters.
- Must exist, be readable, and be `chmod 600`-able. The classification probe
  `ssh-keygen -y -P '' -f <path>` misreports a permissions failure as a parse
  failure, so the mode is set before the probe runs.

New `RejectReason` arms — typed, not `Text`, so the operator-facing and
model-facing renderings stay two projections of one value:

| Arm | Operator-facing text |
|---|---|
| `RrInvalidKeyKey` | "key is not usable: <reason>" |
| `RrKeyNotAFile` | "key \"/path\" is not a file." |
| `RrKeyNotAKey` | "key \"/path\" is not an SSH private key." |
| `RrKeyUnreadable` | "key \"/path\" could not be read." |

## Exclusivity

Naming a key must make it the *only* identity offered. Confirmed via `ssh -G` on
OpenSSH 10.2p1:

```
-i <path> -o IdentitiesOnly=yes -o IdentityAgent=none
  → identityfile <path>, identityagent none, identitiesonly yes
```

`IdentitiesOnly=yes` with **no** `-i` is actively harmful on macOS's bundled ssh
and suppresses the agent keys you want (the trap already documented at
`SourceControl/Clone.hs:479`). Exclusivity is therefore **conditional on a key
being configured**, never unconditional.

Both argv builders need it: `sshExecArgv`/`sshExecArgvForwarding`
(`Seal/Tools/Exec/Remote.hs`) and `rsyncRshString`
(`Seal/Session/AgentMetaCache.hs`, which single-quotes everything because rsync
runs the rsh program through the local shell).

## Passphrase delivery

An existing encrypted key is used as `-i <path>` with the passphrase supplied by
`SSH_ASKPASS` + `SSH_ASKPASS_REQUIRE=force`. `BatchMode=yes` is **not** an
obstacle — verified — so one code path serves generated and user-supplied keys
and no ssh-agent lifecycle is needed. The askpass helper is the one already in
`Seal/Tools/Ssh/Agent.hs`: it reads `SEAL_ASKPASS_SECRET` from the environment and
contains no secret itself.

The passphrase is needed in the environment of every `ssh` child at connect
time, so the vault lookup happens at the exec seam, not in the (pure) argv
builder.

## Out of scope

Key rotation · multiple keys per machine · keys for anything other than machines
· jump hosts / multi-hop · passphrase strength policy · migrating anyone off
`identity`'s current semantics · `~/.ssh/config` ownership (option D in
`ssh-key-mechanisms.md`, still open).
