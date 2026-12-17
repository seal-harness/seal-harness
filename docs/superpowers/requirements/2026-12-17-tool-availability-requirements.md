# Tool availability and missing-tool alerts — Requirements

**Status**: approved (operator, 2026-12-17) — FROZEN. Changing a requirement
now needs an explicit scope-change request, not a review fix.
**Created**: 2026-12-17.
**Origin**: operator report — *"I tried to start a session on tokyo, but it
failed to clone the seal-harness repo."*

**Operator-approved answers** (2026-12-17, taken at approval in place of the
draft's defaults — all eight defaults accepted):

1. Checks appear in Settings › Machines, the System health page, and the failure itself.
2. A missing tool blocks nothing — it warns.
3. Only tools for capabilities this install actually configures are reported.
4. No timer and no check-on-page-open; Test connection, a failed operation, and an explicit Check tools only.
5. No Tools row in the setup wizard.
6. A machine never checked is unknown, not missing.
7. The health row names missing tools on any machine it has a result for; it does not run a check.
8. No new notification outside the browser.

> **What this document is.** The operator's review surface: the complete
> user-facing behaviour, and nothing else. It is the baseline every later
> design and plan is measured against. If it is not something a person can do
> or see, it belongs in the design, not here.
>
> **Review cost**: ~2 minutes.

---

## Why

A session on `tokyo` failed to clone `seal-harness` with:

> SETUP_REPO failed — could not clone git@github.com:seal-harness/seal-harness.git:
> clone failed (transport): SSH connection to the remote execution host failed
> (unreachable or authentication failed)

Every part of that is wrong. The machine answered, the key was accepted, and
`git` is installed. The clone never started: the repository is registered with
a token credential, so the harness asked for `gh repo clone`, and `gh` is not on
the PATH a non-interactive SSH session gets on that machine. It is at
`/usr/local/bin/gh`; sshd's default PATH is
`/Users/doug/.cargo/bin:/usr/bin:/bin:/usr/sbin:/sbin`. The remote command
exited 127 (`command not found`), and the harness reported that exit code as
"unreachable".

The same command sent to a machine where the tool *is* reachable works, and a
clone of a repository that is not registered (which uses `git`, not `gh`) works
on the very same machine.

So there are two holes:

1. **A missing tool is discovered by failing.** Nothing checks that the tools a
   capability needs are present on the machine that will run it.
2. **The failure describes something else.** A missing command and an
   unreachable host are reported with the same words.

## Behaviour

### The check runs where the command will run, against the PATH it will get

A tool is present or missing **per machine**, and the answer is about *the
shell the harness actually uses there* — a non-login, non-interactive SSH
session. A tool that is only reachable from an interactive login shell is
**missing** for the harness's purposes, and the message says so, because that
is the trap that started this.

The local machine is one such machine; a session is not.

### When a tool is missing, the person is told before the work, not after

Three places, in the order a person meets them:

| Where | What it shows |
|---|---|
| **Settings › Machines → Test connection** | After reaching the machine, a **Tools** list: every tool this install needs on that machine, present or missing. |
| **System health** | A **Tools** row for the gateway machine. Names each missing tool and the machine. |
| **The operation that needed it** | A failure that names the tool — never "unreachable", never "connection failed", never a bare exit code. |

And one on demand: a **Check tools** control on a machine's row in
Settings › Machines, which runs the same check and is the only thing that
starts one.

### The alert says four things

Every missing-tool message — in the list, in the health row, and in the failed
operation — carries all four:

1. **the tool** (`gh`), by its command name;
2. **the machine** (`tokyo`, or "this machine");
3. **what it blocks**, in capability words a person recognises ("cloning a
   repository that signs in with a token"), not in opcode names;
4. **what to do**.

When the tool exists but is not reachable by the harness, the message says
**that**, naming where it was found, instead of telling the person to install
something that is already there:

> `gh` is not on tokyo's PATH. Seal found it at `/usr/local/bin/gh` but cannot
> reach it from the shell it uses.

Otherwise the message says it is not installed.

**A missing tool is never reported as a connection failure.** "Could not reach
the machine" and "the machine does not have this tool" are different sentences,
and no message may use one for the other — including in the existing
`SETUP_REPO` / remote-exec failure text and the `Test connection` failure text.

### Only tools this install needs are mentioned

A tool is reported only when a capability it serves is **actually configured
for this install**:

- no Signal channel is configured → `signal-cli` is never mentioned, and the
  Tools list does not show it at all;
- no credential-protected repository is registered → `gh` is not a tool this
  install needs;
- a repository registered with a deploy key needs `git` and `ssh`, not `gh`.

A tool that is optional for a feature (for example the code-graph builder, or a
web-search sidecar) is never a warning. It is at most a quiet line in the
Tools list, and only when the feature is in use.

### What is not blocked

- **A machine can be saved, and a session started on it, with tools missing.**
  The Tools list warns; it never disables `Save changes` or a session.
- **A missing tool does not make the health overall state read as broken.** It
  is "needs attention" with the tool named, on the same footing as a locked
  vault.
- **An unchecked machine is unknown, not missing.** A machine whose tools have
  never been checked says so, and does not guess.

### No timer

Nothing runs a check on a schedule, and the health page does not run one when
it is opened. A check runs only:

- during **Test connection**, on that machine;
- when an **operation fails** for a missing tool, on that machine;
- when the person presses **Check tools**, on that machine.

A Tools result is therefore as fresh as the last one of those, and is displayed
with when it was taken.

## What the user sees

**Settings › Machines — Test connection result** (the OS line it already shows,
then tools):

```
Test connection — tokyo
  ✓ Reached tokyo (linux)
  Tools
    ✓ git
    ✓ ssh
    ✓ rsync
    ✗ gh     Not on tokyo's PATH — found at /usr/local/bin/gh
             Cloning a repository that signs in with a token needs it.
             Add /usr/local/bin to the PATH a non-interactive SSH session
             gets, or install gh somewhere on it.
    – codegraph   Not in use
```

**System health** — one row, like the others:

```
  Tools      Needs attention — gh is not on tokyo
  Tools      Working — 6 tools, 5 needed on this machine
```

**The operation that needed it** — naming the tool, the machine, the
capability, and the fix:

```
SETUP_REPO failed — could not clone git@github.com:seal-harness/seal-harness.git:
gh is not on tokyo's PATH. Seal found it at /usr/local/bin/gh but cannot
reach it from the shell it uses.
  Cloning a repository that signs in with a token needs it. Add
  /usr/local/bin to the PATH a non-interactive SSH session gets, or
  install gh somewhere on it.
```

## Out of scope

- **Installing anything.** Seal never installs, updates or moves a tool or
  edits a machine's PATH. It reports and explains.
- **Tool versions.** Whether a tool is a version Seal supports is not decided
  here.
- **The harness's own build-time tools** (`cabal`, `ghc`, `hlint`, `npm`, the
  nix shell). Those are a developer's, not a gateway's.
- **The remote-execution transport.** Which SSH options are used, and how a
  machine is reached, are unchanged.
- **A provider's availability.** An unreachable model provider is already a
  health check and a turn failure of its own.

## Flagged for the operator — answered 2026-12-17; all eight defaults accepted

1. **Where the checks appear** — default: Settings › Machines (per machine) and
   the System health page (the gateway machine), plus the failure itself.
2. **Does a missing tool block anything?** — default: no. It warns; it never
   disables a save or a session.
3. **What counts as "needed"** — default: only tools for capabilities this
   install actually uses. Nothing is listed for a feature that is not configured.
4. **When a check runs** — default: no timer, no check-on-page-open. Test
   connection, a failed operation, and an explicit Check tools.
5. **A Tools row in the setup wizard** — default: not in the wizard. Its rows
   are things the person set up; tools are a property of the installation.
6. **A machine never checked** — default: unknown, not missing.
7. **Does the health row cover remote machines?** — default: it names missing
   tools on any machine it has a result for, and links to Settings › Machines.
   It does not run a check to find out.
8. **Does a missing tool reach a person who is not in the browser?** — default:
   no new notification. The session transcript shows the true failure, and the
   health page shows the row when they look.

## Done when

1. `Test connection` on a machine reports a Tools list covering the tools this
   install needs there, each present or missing, with the tool's name and what
   it is for.
2. A machine that has never been checked reports unknown, not missing.
3. The System health page reports the gateway machine's missing tools by tool
   name and machine.
4. Every missing-tool message names the tool, the machine, the capability it
   blocks, and the fix.
5. A tool that is installed but not reachable on the non-interactive PATH is
   reported as such — and names where it was found — not as "not installed".
6. `SETUP_REPO` on a machine without the tool its credential needs fails with
   the missing-tool message, naming the tool — not "unreachable" or
   "connection failed".
7. A remote command that exits 127 for a missing command is never reported as
   an unreachable host.
8. A tool serving a capability that is not configured is not mentioned
   anywhere.
9. A machine can still be saved, and a session still started on it, with a
   tool missing; nothing is disabled.
10. No check runs on a timer, and opening the health page does not run one.
11. A Tools result shows when it was taken.

## Notes for the design phase

Not requirements — facts the design should not have to rediscover.

- **The inventory comes from the code, not from this document.** The harness
  shells out to at least: `git`, `gh`, `ssh`, `ssh-keygen`, `ssh-add`,
  `ssh-agent`, `rsync`, `tmux`, `age`, `age-keygen`, `age-plugin-yubikey`,
  `rg`, `qrencode`, `signal-cli`, `docker`; and softly to `codegraph` and
  `agent-browser`. Which of these a given install needs is a function of its
  configuration (`repos.toml`, channels, vault key type, provider).
- **The PATH asymmetry is the whole bug.** `sshd` runs a remote command under
  its compiled default PATH, and `path_helper` only runs for a login shell.
  Verified on the affected machine: `/bin/sh -c 'echo $PATH'` →
  `/Users/doug/.cargo/bin:/usr/bin:/bin:/usr/sbin:/sbin`; `/bin/zsh -lc` →
  adds `/usr/local/bin`. A probe must use the same shell the harness's
  commands use, not a login shell.
- **Exit 127 is overloaded.** `Seal.Tools.Exec.Remote.runReal` maps
  `ExitFailure 127` to `ExecRemoteUnreachable` ("ssh not on PATH"), but for a
  remote command that runs through ssh, 127 is the *remote* command's own
  exit code. `Seal.Tools.Exec.Local.runFixedArgv` already distinguishes the
  two (`treat127AsMissing`). The remote arm does not.
- **The health checks currently run nothing.** `Seal.Gateway.Health` says so
  explicitly — every check reads memory or local settings, and none touches
  the network. A per-machine probe breaks that rule on purpose, which is why
  the default above is "only where a command is already being run".
- **`Test connection` already has the shape an answer wants.**
  `handleMachineTest` (`Seal/Gateway/API.hs`) → `probeMachineConnection`
  (`Seal/Tools/Exec/MachineProbe.hs`) runs one probe and returns a record;
  it already records the discovered OS on the machine afterwards
  (`recordDiscoveredOs`). A tool probe is the same round trip.
- **Health vocabulary.** `CheckStatus` is ok / attention / failed /
  not_checked / unknown / not_applicable, and `overallOf` treats `attention`
  as "needs attention" without failing. A missing tool maps to `attention`.
- **The clone path that failed.** `Seal.ISA.Ops.Repo.cloneWithCredential`
  branches on the credential: a PAT goes to `gh repo clone` with `GH_TOKEN`,
  a deploy key goes to `git clone` with an agent. Which tool is needed is
  therefore a property of the repository's credential, not of the repository.
