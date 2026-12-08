# Setup wizard — a vault Seal can actually open

**Status**: approved (2026-12-08, operator) — frozen. Changes require a scope
change request, not a review fix.
**Branch**: `fix/vault-key-recovery-431`, off `main` (deliberately **not**
`feat/setup-repo-step`: PR #419 is one logical change and a security-boundary
fix must not ride along with it)
**Issues**: #431 (the classifier lie), and the reported dead end
**Scope**: The setup wizard must stop calling a vault "ready" when the recorded
key cannot open it, and must let a person fix either failure from the browser.

> **What this document is.** The operator's review surface: complete
> user-facing behaviour, nothing else. ~2 minutes to review.

## Needs your call (2) — settled

The operator said **"Freeze the requirements"** on 2026-12-08 without asking for
either change, so **both defaults stand** and are frozen into the Behaviour
section below. Recorded here rather than silently, because each was a real
choice:

1. **Where the moved vault file goes** → **next to it**, as
   `vault.age.aside-<date>-<time>`, and the card says the exact name. It stays in
   `~/.seal/config/vault/` where an operator can find it, and Seal never touches
   it again.
2. **Pasted key text** → **accepted**, saved under `~/.seal/keys/` with
   owner-only permissions, never shown again. A secret travels in a request body
   — over the same authenticated channel the vault password already uses — and
   Seal gains one more writer of key material.

A third decision was raised in the notes and is **not** part of this change: the
`[vault]`-table-header trap in `security.toml` (a header above the vault keys
makes them silently ignored). Default taken: **file it separately**, so this
stays one logical fix. Filed as **#432**.

## The two failures, and why they are one change

**A — a key that cannot be read.** `security.toml` names an identity file that
is missing or unreadable. Today: **blocked**, offering only `Check again`, which
cannot change anything. Every other action is refused (`409 a vault key is
already recorded`, `422 round-trip failed`, `409 the vault file does not exist
yet`). Verified against a running gateway.

**B — a key that does not fit the file.** The recorded identity is readable but
belongs to a different vault. Today: **`ready`**, with no action, while the real
vault file cannot be decrypted by it. Verified with `age -d`: the recorded key
fails, the old key succeeds. See #431.

They are one change because B is what makes A dangerous to "just recover from":
a recovery that only changes the config can report success while leaving B in
place.

## Behaviour

### The vault step tells the truth

- The vault step reports **how the recorded key and the vault file stand**:
  - key readable **and** it opens the vault file → **ready**
  - key recorded but the file cannot be read → **blocked**, saying the identity
    is missing or unreadable
  - key readable but it does **not** open the vault file → **blocked**, saying
    the key and the vault do not match
  - no key recorded, no vault file → **pending**, "create a vault"
  - key recorded, no vault file → **pending**, "finish creating it"
  - settings unparseable → **blocked**, as today
- The first and third cases are the ones that change. **A vault Seal cannot read
  is never reported as ready.**

### Every blocked state has a way out, in the browser

The vault step, whenever it is blocked, offers at least one action that can
change the outcome. No state offers only `Check again`.

**Use a key I have** — the primary action when a key is recorded but unusable:

- Type the full path of an identity file that exists, **or** paste the contents
  of one.
- A pasted key is saved under `~/.seal/keys/` with owner-only permissions, and is
  never shown again, never logged, and never put in an error or a report.
- **Seal tests the key against the real vault file before recording it.** A key
  that does not open it is refused, with the field marked, and `security.toml` is
  unchanged.
- When the vault file does not exist, any valid key is accepted and the vault is
  created.

**Start this vault over** — offered when a vault file exists and the recorded key
cannot open it:

- Moves the existing vault file aside to a name it shows (`vault.age.aside-…`),
  records a new key the person chooses, and creates a fresh vault.
- **Nothing is deleted.** The old file keeps whatever the old key could open.
- The card states, once and plainly, that the old vault's contents are not
  readable with the new key, and where the old file now is.
- This is a deliberate, named action — never a side effect of `Check again`.

### What the person sees

Blocked, key missing or unreadable:

```
Step 2 of 4   ▬▬▬

Create your vault
security.toml names `keys.txt`, which cannot be read.

┌─ The key this vault was made with cannot be found ─────────────┐
│ Checking again will not change anything: the file Seal was told │
│ to use is not there any more.                                   │
│                                                                 │
│ Use a key I have                                                │
│   Key file [ /home/you/keys/seal.txt                       ]    │
│   or paste it                                               ▼   │
│                                                                 │
│ [ Use this key ]   [ Start this vault over ]   [ Check again ]  │
└─────────────────────────────────────────────────────────────────┘
```

Blocked, key does not fit the file:

```
Step 2 of 4   ▬▬▬

Create your vault
This key does not open the vault on this machine.

┌─ The key and the vault do not match ───────────────────────────┐
│ The key Seal was told to use is readable, but it cannot open    │
│ the vault file here. That happens when a config is copied from  │
│ another machine, or a vault was made with a different key.      │
│                                                                 │
│ Use the key this vault was made with, or start it over.         │
│                                                                 │
│ [ Use a key I have ]   [ Start this vault over ]                │
└─────────────────────────────────────────────────────────────────┘
```

## Constraints

- **A vault Seal cannot read is never reported as ready**, in the wizard, in the
  completion page's rows, or in anything else that reads setup state.
- **Nothing on disk is deleted.** The one write that moves a file is the named
  "start this vault over" action, and it says where the file went.
- **A key is tested before it is recorded** — against the real vault file when
  one exists.
- **Key material is treated like the vault password**: never shown again, never
  logged, never in an error message, never in a support report.
- **Every path Seal accepts is validated**: absolute, existing, a regular file,
  no control characters, no leading `-` (the existing `mkVaultIdentityPath`
  rules).
- **This is a human-driven admin path**: no opcode, no agent-driven code path,
  nothing reachable without passing the gateway's access control.
- **A vault that currently opens is left alone.** No rekey, no rewrite; the
  existing behaviour for a healthy vault is unchanged.

## Out of scope

- Reading data out of a vault whose key is genuinely lost. Seal cannot, and a
  "recover" that cannot work is worse than saying so.
- Rekeying a vault that currently opens — the CLI's `/vault setup` already does
  that.
- Repairing an unparseable `security.toml`: that needs a text editor.
- The provider and repository steps.
- A general vault-repair console in Settings.
- Migrating or re-encrypting the moved file.

## Done when

1. With the recorded identity missing, the vault step is blocked **and offers a
   working way out**, not only `Check again`.
2. With the recorded identity readable but not the one for the vault file, the
   vault step is **blocked**, not ready. (Today it says ready — #431.)
3. Supplying a key file that opens the recorded vault clears the state and setup
   continues, with no file edited by hand.
4. Pasting valid key text does the same, and that text appears nowhere
   afterwards — not on the page, in a log, in an error, or in a report.
5. A key that does not open the vault is refused in fixed words, with its field
   marked, and `security.toml` unchanged.
6. "Start this vault over" moves the old file to a name the page shows, creates a
   fresh vault, and setup continues; the old file is still on disk afterwards.
7. A gateway stuck in the reported state reaches a completed setup using the
   browser alone.
8. `make check` is green, and a person has reproduced both blocked states against
   a real gateway and walked out of each.

## Notes for the design phase (NOT requirements)

- Both failures reproduced in this session against a real `seal serve`; see #431
  for the B case with exact commands.
- The classifier is `classifyVault` in `src/Seal/Setup/State.hs`. V6 decides
  `ready` from proxies and never tests the pair. `handleLocked` asks `vhStatus`,
  which reports locked/unlocked, not key-fit.
- `siIdentityReadable :: Maybe Bool` is a `doesFileExist`; there is no input yet
  for "does the key open the file". That is the new fact the classifier needs.
- The write gate is `precheck` in `src/Seal/Vault/Provision.hs`: any non-`resume`
  spec with a recorded recipient is `ProvisionAlreadyExists`, and `recordKey`'s
  CAS refuses to overwrite an existing recipient. A replacement path must bypass
  that **deliberately, for these states only**, rather than loosening it.
- Reuse rather than reinvent: `mkAgeEncryptor` (validates a pair by round trip),
  `mkVaultIdentityPath` (path validation), `updateSecurityConfig`
  (`src/Seal/Config/Security.hs:650`, under a lock).
- `vhList` is how `handleVaultReopen` already establishes "can this key open
  it"; the classifier has a handle but does not ask.
- Moving a file needs a timestamped name and must be the *only* new filesystem
  write on the setup path.
- The action vocabulary is the server's `actions` array; a new verb there is how
  `frontend/src/ui/setup/VaultStep.tsx` learns to offer these.
- **Separate trap — filed as #432, not in this change:** the vault keys are
  top-level in `security.toml`. A `[vault]` table header above them makes them
  members of that table, so they are silently ignored and Seal reports a clean
  first-run state while a real config sits in the file. This may be the root
  cause in a copied-config case.
