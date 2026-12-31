# Machine SSH authentication — requirements delta

**Status**: approved (Mighty, 2026-12-09, at requirements time — five flagged
issues answered "defaults").
**Branch**: `feat/machine-ssh-key`
**Parent**: `docs/superpowers/requirements/2026-12-08-machine-ssh-key-requirements.md`
(approved 2026-12-08; still in force except where this document overrides it).
**PR**: #436 (draft)
**Scope**: changes to machine SSH authentication only.

> **What this document is.** The operator's review surface: complete
> user-facing behaviour, nothing else. This is a *delta* — it states what
> changes, and everything it does not mention keeps the behaviour the parent
> document already fixed.

## Why

The parent behaviour shipped and was tested by hand. Three things are wrong with
it:

1. **It mints ed25519 keys.** ed25519 is not acceptable for this product, and a
   user who already has one is never told.
2. **The form is a `Key` text box plus a `Make a key` button plus a passphrase
   dialog.** That is one mechanism, described in four places, and it has no room
   for authenticating with a password at all.
3. **A generated keypair does not exist until `Save changes`.** The operator is
   asked to commit to a machine whose key they have never seen, cannot test, and
   whose public half they cannot paste anywhere yet. If the save then fails —
   vault locked, name taken, gateway gone — the key is either absent or orphaned.

## Behaviour

### The SSH Authentication section

The `Key` field, the `Make a key` button, and the passphrase prompt are replaced
by one section headed **SSH Authentication**, with three tabs:

| Tab | What it does |
|---|---|
| **Existing key** | Type the path of a key file to use. Today's behaviour, moved. |
| **Make new key** | Seal makes a keypair. A **Create key** button, in this tab, creates it. Today's behaviour, but created on demand. |
| **Password** | Sign in with a password. New. |

One tab is selected at a time, and the fields of the others are not shown.

### Key type: ecdsa-sha2-nistp384, never ed25519

- Every keypair Seal makes for a machine is **ecdsa-sha2-nistp384**, and Seal
  makes it with exactly `ssh-keygen -t ecdsa -b 384`.
- The `-b 384` is required, not decoration. `-t ecdsa` on its own produces
  **nistp256** — verified on OpenSSH 10.2p1: `ssh-keygen -t ecdsa` yields
  `256 (ECDSA)` / `ecdsa-sha2-nistp256`. A key made without `-b 384` is a
  different, weaker curve and is never what Seal produces.
- Seal creates no ed25519 key for a machine, at any point.
- If the operator names an **existing** ed25519 key — in the **Existing key** tab,
  or by having one already stored from before this change — Seal warns, saying
  the type is not secure, and recommends `ecdsa-sha2-nistp384`. The key still
  works: the warning is advice, not a refusal.
- The warning is shown for an encrypted key too, without asking for its
  passphrase first. (Verified: the algorithm name is in the clear in every
  OpenSSH private key file, encrypted or not.)
- Nothing about an ecdsa key reads differently to an rsa or ed25519 one.
- A machine already holding an ed25519 key Seal made earlier in this feature's
  history is not silently deleted or replaced: it is reported as not secure, and
  **Create key** is offered to make a nistp384 key in its place.

### Make new key

- **Create key** makes the keypair immediately, and the tab then shows the
  key's **public half** with a Copy control, for pasting into the machine's
  `authorized_keys`.
- The private half never appears anywhere in the UI, and the passphrase is never
  shown.
- **Test connection** can be used as soon as the key exists, before any save.
- After creating, the operator may **create a different key** (which replaces the
  pending one) or **go back to using nothing**.
- Creating a key requires the vault to be open. If it is not, Create key refuses
  and says so; it never writes an unencrypted private key instead.
- If the operator creates a key and then abandons the form (Cancel, navigate
  away, close the tab), the machine keeps working with whatever it had. Nothing
  that was working before is replaced by a key whose public half was never
  installed.

### Password

- The **Password** tab takes a password and stores it in the vault, under the
  machine's name, exactly as a key passphrase is stored.
- The password is never returned by the gateway, never displayed again, and
  never written to `machines.toml` or any log.
- A password set for a machine stays usable for its sessions: a session that
  runs on the machine signs in with the stored password without asking anyone.
- Test connection works with a password, from the form, before the machine is
  saved.
- Seal tries the password and **only** the password: a machine set to password
  auth does not fall back to keys or an agent, and a machine set to a key does
  not fall back to a password.
- Password auth will not be defeated by a host-key first-use question: a password
  is never typed into an answer to a host-key prompt. If the machine's host key
  is not yet trusted, the test fails with the host-key question to answer first,
  and no password is sent.
- Switching a machine away from password auth (to a key, or to no key) forgets
  the stored password.

### Save is gated on a test

- **Add machine**: unchanged — `Add machine` stays disabled until Test connection
  succeeds. The pass is withdrawn by any change to what a test depends on.
- **Existing machine**: `Save changes` is disabled until Test connection succeeds
  **when the change affects authentication** — a new key, a new password, a
  changed host, user or port, or a different tab. A change that cannot affect
  reaching the machine (the workspace, or making it the default) does not require
  a test.
- A test that succeeded before a relevant field changed does not count. There is
  never a moment where Save is enabled on the strength of a stale test.
- The reason Save is unavailable is on screen, in the same words the Add form
  uses.

## What the user sees

The section, with **Make new key** chosen, before and after Create key:

```
SSH Authentication
[ Existing key ] [ Make new key ] [ Password ]
  ┌──────────────────────────────────────────────────────────┐
  │ No key yet.                                              │
  │ [ Create key ]                                           │
  │ Seal makes an ecdsa-sha2-nistp384 keypair and keeps the  │
  │ private half. You paste the public half into this        │
  │ machine's ~/.ssh/authorized_keys.                        │
  └──────────────────────────────────────────────────────────┘
```

```
SSH Authentication
[ Existing key ] [ Make new key ] [ Password ]
  Public key
  ┌──────────────────────────────────────────────────────────┐
  │ ecdsa-sha2-nistp384 AAAAE2VjZHNhLXNoYTItbmlzdHAzODQAAAAI… │
  └──────────────────────────────────────────────────────────┘
  [ Copy ]  Add this line to the machine's ~/.ssh/authorized_keys.
  [ Create a different key ]  [ Use no key ]
```

An existing ed25519 key:

```
  Key
  [ /home/you/.ssh/id_ed25519                    ]
  ⚠ This is an ed25519 key, which Seal does not consider secure.
    Use an ecdsa-sha2-nistp384 key instead.
```

## Constraints

1. **Seal creates no ed25519 key for a machine.** Every keypair Seal makes for
   a machine is ecdsa-sha2-nistp384, at every call site. Repository deploy keys
   are a separate feature with their own compatibility surface and change in a
   follow-up; until then they keep today's behaviour, and the machine path must
   be the one that cannot regress to ed25519 by sharing code with them.
2. **A private key and a password never leave the harness** — never in a log, an
   API response, a transcript, or an error message. Only the public key is
   displayed.
3. **The vault holds every secret Seal owns** — passphrases and machine passwords
   alike. Never `machines.toml`, never a temp file.
4. **Vault closed means refuse**, never an unencrypted private key on disk.
5. **A working machine is never broken by an abandoned form.** Until Save
   succeeds, nothing about the machine's authentication changes.
6. **`local` has no SSH Authentication section.** It has no address to
   authenticate to.
7. **Every existing behaviour in the parent document still holds** unless this
   document changes it: the deprecated `identity` field, exclusivity of a named
   key, host-key pinning, one passphrase per machine.

## Out of scope

Key rotation · multiple keys or passwords per machine · keys for anything other
than machines · jump hosts / multi-hop · password strength policy · keyboard-
interactive authentication · `~/.ssh/config` ownership · migrating anyone off
the deprecated `identity` field · changing the security posture of the deploy
keys already on disk.

## Done when

1. Adding a machine and choosing **Make new key** shows a **Create key** button;
   no key exists before it is pressed.
2. After pressing it, the public key is shown and Copy works, before any save.
3. The file Seal created is an ecdsa-sha2-nistp384 private key: `ssh-keygen -l`
   on its `.pub` reports `384` and `(ECDSA)`, and the `.pub` line begins
   `ecdsa-sha2-nistp384`. **A key reported as `256 (ECDSA)` fails this**, which
   is what `-t ecdsa` without `-b 384` produces.
4. No code path Seal owns runs `ssh-keygen` with `-t ed25519` for a machine, and
   the machine key generation passes `-b 384` explicitly.
5. Naming an existing ed25519 key shows the insecurity warning, and the machine
   still saves and connects.
6. An encrypted ed25519 key warns without being asked for its passphrase.
7. The Password tab stores a password; a subsequent session on that machine
   connects with no prompt.
8. Test connection on a password machine runs before the machine is saved.
9. On an existing machine, changing the key or the auth tab leaves
   `Save changes` disabled until Test connection succeeds.
10. Abandoning a form after Create key leaves the machine's stored key unchanged
    and still connecting.
11. `local` shows no SSH Authentication section.
12. `make check` is clean, and the machine e2e tests cover the three tabs.

## Notes for the design phase

Not requirements — facts established while writing this, so the design does not
rediscover them.

- **Verified on OpenSSH 10.2p1 against a real sshd:**
  - `PreferredAuthentications=password` + `BatchMode=no` + `SSH_ASKPASS` →
    the helper is invoked with `user@host's password:`. Password auth therefore
    reuses the mechanism `withMachineKeyRunner` already builds for key
    passphrases.
  - `BatchMode=yes` → the helper is **never** invoked (0 calls, at any
    `NumberOfPasswordPrompts`). The password path needs the same batch-mode-off
    treatment the passphrase path already has — this is the `9.6p1` trap again.
  - `NumberOfPasswordPrompts=1` bounds a stored-password connection to exactly
    one prompt: a stale password fails once and stops rather than locking an
    account with three retries.
  - With `StrictHostKeyChecking=yes` and an unknown host key, the helper is not
    invoked at all — ssh fails with "Host key verification failed". A password
    cannot be sent to answer a host-key question. This is the existing pinning
    posture and needs no new work.
  - `keyboard-interactive` does **not** call the helper on a real server
    (verified: 0 invocations with password auth disabled), so it is not a
    substitute fallback and is out of scope.
  - The algorithm name is plaintext in an encrypted OpenSSH private key file
    (`openssh-key-v1` header, then ciphername/kdfname); reading it needs no
    passphrase. Do not shell out to `ssh-keygen -y` for this — it prompts.
- **Generation today** is `generateDeployKey` (`src/Seal/Gateway/API.hs:5977`),
  hard-coding `["-t", "ed25519"]` at line 5998. Machines and repo deploy keys
  share it, so `-t ed25519` has two call sites and the machine one must stop
  producing it. The two rules are the operator's decision to keep separate for
  now: deploy keys get a follow-up issue, so the change takes the algorithm as a
  parameter (machine: `["-t","ecdsa","-b","384"]`, deploy keys: unchanged)
  rather than editing the shared default in place. **A parameterised helper
  whose default is still ed25519 is a real hazard**: the design must make the
  machine path impossible to get wrong, not merely correct at one call site.
- **Machine creation today** happens only inside `resolveMachineKeyOnSave`
  (`API.hs:5865`), called from create/update/test. Making `Create key` a button
  means a fourth call site that makes a key for a machine that does not exist
  yet — so key creation must stop being a side effect of saving, and the keyfile
  needs a pending location distinct from the machine's final path.
- `machineKeyPublic` (`API.hs:5950`) already reads only the `.pub`, so showing
  a created key's public half is a read of a file that now exists earlier, not
  new plumbing.
- `keyFileNeedsPassphrase` (`Seal/Tools/Ssh/Agent.hs:352`) probes by running
  `ssh-keygen -y -P '' — it is the pattern to avoid for the ed25519 check, and
  exists only to decide whether a missing vault entry is a problem.
- The frontend form model is `MachineForm` (`frontend/src/core/machines/machines.ts:18`),
  with `key` (path) and `generateKey` (boolean) carrying the three-way
  distinction. Three tabs need that to become one explicit mode plus the
  create-on-demand state; `keyField` and `machineChanged` are the two functions
  that encode the current conflation.
- 16 callers depend on `MachineForm`, and `frontend/src/ui/machines/MachineEditor.test.tsx`
  is the only UI test covering the editor.
