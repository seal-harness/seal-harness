# Host-key first-use adoption — Requirements

**Status**: approved (2026-11-30, operator) — defaults 1–4 taken as written.

**Operator-approved amendments**:
- (a) A changed-key model-facing error is **path-free** (the prior frozen text
  named `~/.seal/exec-known-hosts`); the remediation path is operator-log only.
- (b) The approved default "no re-prompt after a refusal in the same session"
  is recorded below as a requirement.
**Branch**: `feat/host-key-first-use-adoption` (stacked on `feat/machine-crud-ui` / PR #366)
**Scope**: First access to a machine whose SSH host key is not pinned asks the
current user to confirm it, then pins it and proceeds.

> **What this document is.** The operator's review surface: complete
> user-facing behaviour, nothing else. ~2 minutes to review.

## Behaviour

- A machine is "first accessed" whenever an operation would connect to it and
  its host key is not in `~/.seal/exec-known-hosts`. That includes a session
  starting on the machine, a later tool call routed to it cross-machine, and a
  machine added by either the `/machines` page or hand-edited `machines.toml`.
- On first access, Seal probes the machine's host key and asks the human on the
  interaction medium they are currently using: the CLI prompt, the web session's
  question UI, or the chat channel's question UI.
- The prompt names the machine, the host, the key type, and the SHA256
  fingerprint, and asks whether to trust it.
- On approval, the key is written to `~/.seal/exec-known-hosts`, a one-line
  notice is shown in the session, and the operation that triggered the prompt
  runs (once).
- On refusal, nothing is written; the operation fails with a clear message
  naming the machine.
- After a refusal or timeout, that machine is not offered again for the rest of
  that session; a new session may prompt again.
- On no answer (timeout) or no human available on the current medium, nothing is
  written and the operation fails closed.
- A machine whose key has changed is refused outright and is never offered for
  adoption, regardless of medium.
- An already-pinned machine never prompts.
- Only the human can approve. The agent can neither trigger adoption nor see or
  supply the approval.

## What the user sees

CLI, web, and chat all render the same content (medium-appropriate controls):

```
machine "palermo" is not yet known.
  host: zoe@192.168.80.2
  key:  ssh-ed25519 SHA256:ZxoBTD/Mk9RgBZusWhDjh2G48fhcpO8Hga0bHf94HQ0
Trust this key? [y/N]
```

Approval:

```
pinned host key for machine "palermo".
<the original command's output follows>
```

Refusal:

```
SHELL_EXEC failed: the host key for execution machine "palermo" was not
trusted. The machine is unusable until its key is confirmed.
```

No human available:

```
SHELL_EXEC failed: execution machine "palermo" is not reachable: its host key
is not confirmed. Confirm it from an interactive session.
```

## Constraints

- Never pin a key without an explicit human approval for that machine.
- Never offer adoption for a key that differs from a previously pinned one.
- Never pin the harness machine's own host key.
- The agent may never approve a key, and no opcode may read or write
  `~/.seal/exec-known-hosts`.
- The model-facing error never contains a host, address, key, or local path.
  In particular the changed-key model error is path-free; the
  `~/.seal/exec-known-hosts` remediation is written to the operator log only.
- A failed/refused adoption never falls back to another machine or to `local`.
- Enabling this feature changes no existing trust decision: pinned keys still use
  `StrictHostKeyChecking=yes` and changed keys still hard-fail.

## Out of scope

- Silent/automatic pinning without human confirmation (rejected: TOFU/MITM).
- Pinning at machine-creation time on the `/machines` page.
- A `seal machine pin` admin command for scripted installs.
- **Read-only file-explorer browsing** of an unpinned machine. The Files surface
  has no session prompt context; it fails with an operator-facing message and
  does not pin. Agent tool calls are covered.
- Machine health checks, pre-flight reachability probes, or background retries.
- Any change to which machines are selectable or where sessions may run.

## Done when

1. A web session's first tool call against an unknown-key machine shows the
   trust prompt in that session; approval pins the key and the call runs.
2. The same flow works in a CLI session and on an interactive chat channel.
3. A machine added via `/machines` and one added by hand-editing
   `machines.toml` behave identically on first access.
4. Refusal pins nothing and fails the triggering operation with an error naming
   the machine; the same session does not prompt for that machine again.
5. No human available (non-interactive medium, timeout) pins nothing and fails
   closed, and the same session does not prompt again.
6. A changed host key hard-fails without a prompt.
7. A pinned machine never prompts again in the same or a later session.
8. Concurrent first accesses to the same machine produce one prompt, and both
   operations either proceed (approved) or fail (refused).
9. The agent cannot approve, and no untrusted opcode can write the pin file.

## Notes for the design phase (NOT requirements)

- Today adoption runs only in `mkSessionExec`'s `ExecHostKeyUnknown` branch, but
  production sessions go through `cachedSessionExec → mkSessionExecFor`, whose
  remote arm (`src/Seal/Session/Workdir.hs:348-352`) ignores `mAdoption` and
  collapses the error. Adoption is effectively dead for remote sessions.
- The web gateway sets `sdHostKeyAdoption = Nothing`
  (`src/Seal/Command/Serve.hs:659`) with a note that adoption happens at
  session-exec build time, before a turn (and therefore before a session-scoped
  `ASK_HUMAN`) exists. The design must place the prompt where the active
  medium's ask capability is available — likely lazy bootstrap at first
  dispatch, or threading an ask capability into exec construction.
- `HostKeyAdoption` already owns probe, fingerprint, prompt copy, append, and
  the self-key guard (`src/Seal/Tools/Exec/HostKeyAdoption.hs`); `buildAdoptionPrompt`
  is frozen copy.
- The frozen multi-machine requirements already allow this: an interactive
  session with a human present may confirm a key; unattended runs must refuse.
