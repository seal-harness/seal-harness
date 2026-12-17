# Tool availability and missing-tool alerts — Design

**Status**: revision 2, for the design review gate.
**Requirements**: `docs/superpowers/requirements/2026-12-17-tool-availability-requirements.md`
(approved 2026-12-17, **frozen**).
**Branch**: `docs/tool-availability-requirements`

> Every decision below is measured against the frozen requirements. A finding
> that contradicts a stated constraint or an out-of-scope item is a
> CONSTRAINT CORRECTION, not a blocker. A finding that would change user-facing
> behaviour is a NEW REQUIREMENT and needs human sign-off; the default is to
> decline it.

## What round 1 changed (revision 1 → 2)

Round 1: the Product Manager and the Designer both returned **NEEDS_REVISION**
(3 and 6 blockers); the Architect and CTO **timed out**, and the Security
reviewer **errored** on a locked keyfile. Their verdicts are not counted; all
three re-run on this revision. The triage record is
`docs/superpowers/specs/2026-12-17-tool-availability-gate-round1.md`.

| # | Verified problem in revision 1 | Revision 2 |
|---|---|---|
| 1 | **The catalog had no machine dimension.** `requiredTools :: InstallFacts -> [ToolNeed]` — probing `tokyo` would have demanded `age`, `docker`, `signal-cli`, `tmux`, `ssh-keygen` there, and every one of those is spawned by the **gateway**, not the machine | §3 adds `ToolScope`; a need carries a scope and the probe filters to it. `local` takes the union |
| 2 | **Check tools could not reach `local`.** `MachinesPage.tsx:58` renders `LocalMachine` (MachineEditor.tsx:32), which has no `TestConnection` at all — so the gateway machine's tools could never be recorded | §6.4 gives `LocalMachine` the control too |
| 3 | **Decision 7's "links to Settings › Machines" was not designed.** `HealthPage`'s `Row` (HealthPage.tsx:16-38) has no link affordance | §6.3 adds an optional link to `CheckRow` and `Row` |
| 4 | **The capability sentence and the fix had no delivery path.** §6 returned `tool`/`where`/`found_at`; §6.3 asked the view to render a sentence nothing carried | §4.3/§6.3/§7: **the server renders**; every surface receives `message` already composed |
| 5 | **The health row's copy was unspecified** and `{"checked": n}` cannot produce the requirements' example | §6.3's `data` carries `total`, `needed`, `missing[].message`; `detailFor`'s strings are pinned in the design |
| 6 | **No read path.** Only a POST existed, so reopening the editor forgot the result and its time (Done #11) | §6.2 adds `GET /api/machines/:name/tools` |
| 7 | **`unknown` existed only in §13 of revision 1.** §5's status word had no `unknown` and `–` already meant "Not in use" | §4.3 adds `ToolUnknown`; §6.4 gives it its own mark and copy |
| 8 | **A probe that could not reach the machine had no outcome**, and "a machine whose key is broken can still be checked" was **false** | §4.4: `tpUnreachable` — never reported as "missing". The claim is withdrawn and stated |
| 9 | **The control was in the editor, not on the row** (requirements line 80); `ItemRow` is a `<button>`, so nesting is invalid HTML | §6.4: a `MachineRow` (a `div.lrow` with an inner open-button and a trailing Check tools button) — the SessionRail shape (SessionRail.tsx:70-89) |
| 10 | `tmux` was justified by "the TUI ships in the same binary", not by a capability | §3: named capability (harness tabs), and it is **gateway-scoped** |
| 11 | **§9.1 of revision 1 overstated** "every remote opcode at once": `runRealBytes`/`runRealStream` (Remote.hs:350-356, 403-410) still collapse every non-zero | §8.1 narrowed; §8.1 also states what other opcodes will now show |
| 12 | `checked_at` was in the state file but never displayed; the check's own `checkedAt` is stamped **now** | §6.3: the tools check stamps the **recorded** time; §6.4 shows it |
| 13 | Optional tools were listed always, against requirement 122 | §3: an optional tool is listed **only when its feature is in use**; otherwise omitted |
| 14 | A sixth `not_checked` check makes a fresh install read `Health unknown` | Accepted and stated (§12) |
| 15 | Display order and the `local` copy were unpinned | §6.4: catalog order; the `local` sentence is pinned in the same exact-text test as `tokyo` |
| 16 | An unsaved machine's result | §6.4: shown, not recorded — the same rule as its OS |

---

## 1. The problem, restated as a mechanism

A session on `tokyo` failed to clone `seal-harness`. What happened:

1. `seal-harness` is registered with `credential_kind = "pat"`, so
   `Seal.ISA.Ops.Repo.cloneWithCredential` (Repo.hs:384-411) chose the `gh`
   branch: `gh repo clone '<url>' '<name>' -- --depth 1` (Repo.hs:396).
2. The command ran over SSH on tokyo. ssh runs the remote user's shell
   **non-interactively and non-login**, so `/etc/paths` (which is what puts
   `/usr/local/bin` on the PATH) was never applied. `gh` lives at
   `/usr/local/bin/gh`.
3. The remote command exited **127** (`command not found`).
4. `Seal.Tools.Exec.Remote.runReal` (Remote.hs:305) maps `ExitFailure 127` to
   `ExecRemoteUnreachable`, whose text is "SSH connection to the remote
   execution host failed (unreachable or authentication failed)"
   (UntrustedIO.hs:274).

So two things must change: **check for the tool** and **say the truth when it is
missing**. They are independent enough to ship separately (§11).

The operator has since made `gh` reachable on tokyo by adding `/usr/local/bin`
to `~/.zshenv`. That fixes the symptom on one machine; the class of failure is
untouched and every other machine is one missing binary away from it.

## 2. The shape of the change

```
        a pure catalog              one probe command              recorded state
  Seal.Tools.Inventory  ──►  Seal.Tools.ToolProbe  ──►  ~/.seal/state/tool-checks.json
    (what is needed, and       (what is on the machine        (what was found, when)
     on WHICH machine)          that will run it)
                                          │
              ┌───────────────────────────┼────────────────────────────┐
              ▼                           ▼                            ▼
     POST /api/machines/:n/test   POST /api/machines/:n/tools   a failed op (127)
     GET  /api/machines/:n/tools  (Check tools)                   (SETUP_REPO …)
     (extends the existing test)        │                            │
              │                         │                            │
              └───────────────┬─────────┴────────────────────────────┘
                              ▼
                   System health  (GET /api/health/checks → one "tools" check)
                              │
                   Settings › Machines → the machine row + the editor
```

| Piece | Where | Kind |
|---|---|---|
| The catalog: tool → command → capability → scope → needed-when | `Seal.Tools.Inventory` (new, pure) | new |
| The probe: one command, the shell the harness uses | `Seal.Tools.ToolProbe` (new) | new |
| The recorded result | `Seal.Tools.State` + `state/tool-checks.json` | new |
| The missing-tool message, rendered once | `Seal.Tools.Missing` (new, pure) | new |
| Exit 127 is the remote command's exit code, not "unreachable" | `Seal.Tools.Exec.Remote` | fix |

## 3. The catalog — `Seal.Tools.Inventory`

Pure. The single place that knows which tool serves which capability, **where
it must be installed**, and when this install needs it. A closed ADT so a typo
cannot invent a command name, and so the probe only ever runs a name from *our*
list — never operator text.

```haskell
data ToolId = TGit | TGh | TSsh | TSshKeygen | TSshAdd | TSshAgent
            | TRsync | TRg | TTmux | TAge | TAeKeygen | TAeYubikey
            | TSignalCli | TQrEncode | TDocker | TCodegraph | TAgentBrowser
  deriving stock (Eq, Ord, Show, Enum, Bounded)

-- | Where a tool has to be installed to do its job.
data ToolScope
  = ScopeGateway     -- ^ spawned by the gateway process itself
  | ScopeWorkspace   -- ^ spawned on the machine that runs a session's commands

data ToolNeed = ToolNeed
  { tnTool     :: ToolId
  , tnScope    :: ToolScope
  , tnOptional :: Bool     -- never a warning; listed only when its feature is in use
  }

toolCommand    :: ToolId -> Text    -- "git", "gh", …
toolCapability :: ToolId -> Text    -- the user-facing words; the ONLY home of them
```

### Scope is not a guess — it is where the code spawns the process

| Tool | Capability (the words in every message) | Scope | Needed when |
|---|---|---|---|
| `git` | cloning and working with a repository | Workspace | any repository is registered |
| `gh` | cloning a repository that signs in with a token | Workspace | any repo cred is `CredPat` or `CredMachineUser` |
| `ssh` | reaching an execution machine | Gateway | any non-local machine exists |
| `rsync` | reading an agent's and skills from an execution machine | Gateway | any non-local machine exists |
| `ssh-keygen` | reading an SSH key's public half | Gateway | any non-local machine exists |
| `ssh-add`, `ssh-agent` | a deploy-key clone | Gateway | any repo cred is `CredDeployKey` |
| `rg` | searching the workspace (`SEARCH_FILES`) | Workspace | always |
| `age`, `age-keygen` | the vault | Gateway | `ifVaultKeyType` is `Just` |
| `age-plugin-yubikey` | the vault's hardware key | Gateway | `ifVaultKeyType == Just "yubikey"` |
| `signal-cli` | the Signal channel | Gateway | `ifSignalChannel` |
| `qrencode` | the Signal sign-in QR code | Gateway | `ifSignalChannel` — **optional** |
| `tmux` | harness tabs | Gateway | always (harness tabs are built in) |
| `docker` | the local web-search sidecar | Gateway | `ifWebSearchDocker` |
| `codegraph` | the code-graph index | Workspace | always — **optional** |
| `agent-browser` | browser automation | Workspace | always — **optional** |

Every scope above traces to the spawn site: `git`/`gh` via `uioShellExecEnv` /
`uioShellExecGitEnv` on the machine (Repo.hs:396-407); `rg` via `runRemoteShellText`
(UntrustedIO.hs:1573); `codegraph` via `uioShellExec` (Repo.hs:600);
`agent-browser` via `uioBinExec` (Browser.hs:98); and on the gateway —
`proc "tmux"` (Harness/Tmux.hs:184), `proc "rsync"` (AgentMetaCache.hs:528-533),
`proc "ssh-keygen"` (API.hs:6493), `"age"` (Vault/Age.hs:147),
`"signal-cli"` (Command/Channel.hs:547), `"qrencode"` (Command/Channel.hs:769),
`"docker"` (Web/SearXngSetup.hs:50), and ssh itself (Remote.hs:97,151).

**So probing `tokyo` never asks about `age`, `docker`, `signal-cli`, `tmux`,
`ssh-keygen` or `rsync`.** A tool absent from a machine's scope is not in the
list at all — not even as a dash.

### `local` is the gateway and the workspace machine

`local` runs a session's commands *and* is the machine the gateway runs on, so
its need set is the **union** of both scopes. `needsFor :: MachineTarget -> [ToolNeed] -> [ToolNeed]`
is that filter, pure and tested:

```haskell
needsForScope :: ToolScope -> [ToolNeed] -> [ToolNeed]
-- local → ScopeGateway ∪ ScopeWorkspace; a remote machine → ScopeWorkspace
```

### What counts as "needed"

```haskell
data InstallFacts = InstallFacts
  { ifRepoCreds       :: [RepoCredential]   -- srCredential of every registered repo
  , ifRemoteMachine   :: Bool               -- any non-local machine in machines.toml
  , ifSignalChannel   :: Bool               -- any channel with kind Signal
  , ifVaultKeyType    :: Maybe Text         -- security.toml vault_key_type
  , ifWebSearchDocker :: Bool               -- the searxng sidecar is configured
  }

requiredTools :: InstallFacts -> [ToolNeed]
```

Consequences, because the requirements name them:

- No Signal channel → `signal-cli` appears nowhere, not even as a dash.
- No token-credential repo → `gh` is not a tool this install needs; its absence
  anywhere is not reported.
- A deploy-key repository needs `git` (workspace) and `ssh` + `ssh-add`
  (gateway), not `gh`.
- **An optional tool is listed only when its feature is in use** (requirement
  122). No code-graph, no `codegraph` line. The requirements' own sample shows
  `– codegraph` because that install had it in use; it is a reading of the
  sample, not a rule that optional tools are always listed.

The facts come from the handles the gateway already holds (`adRepoRegistry` →
`rrhList`, `loadRuntimeConfig` → `rcChannels`, `SecurityConfig` →
`scVaultKeyType`). They are computed once at the wiring site and threaded, so
no handler re-derives them.

## 4. The probe — `Seal.Tools.ToolProbe`

### 4.1 One shell command, in the shell the harness uses

Built from the catalog (fixed names only — no operator text ever reaches it):

```sh
for t in git gh rg; do
  p=$(command -v "$t" 2>/dev/null) && printf '%s=%s\n' "$t" "$p" || printf '%s=\n' "$t"
done
```

`command -v` is the same test the harness's own `sh -c` would face, so a tool
reported present is *actually reachable by the next command*. That is
requirement 5: the answer is about **the shell the harness uses**, not a login
shell.

### 4.2 A second pass: "found at `/usr/local/bin/gh`"

For each absent tool the same command ends with a bounded look at the usual
places:

```sh
for d in /usr/local/bin /opt/homebrew/bin /opt/local/bin "$HOME/.local/bin" "$HOME/.nix-profile/bin" /nix/var/nix/profiles/default/bin; do
  [ -x "$d/gh" ] && printf 'found:%s=%s\n' gh "$d/gh"
done
```

Fixed directory list, fixed tool names, `-x` test only — no globs, no `find`.

### 4.3 The type

```haskell
data ToolState
  = ToolOk            -- reachable on the harness's PATH
  | ToolMissing       -- not installed
  | ToolMissingOnPath -- installed somewhere, not reachable by the harness
  | ToolUnknown       -- the probe ran but this tool's line could not be read

data ToolStatus = ToolStatus
  { tsTool    :: ToolId
  , tsState   :: ToolState
  , tsWhere   :: Maybe Text    -- the resolved path, when reachable
  , tsMessage :: Maybe Text    -- the server-rendered sentence, when not ToolOk
  }

data ToolProbe = ToolProbe
  { tpCheckedAt  :: UTCTime
  , tpUnreachable :: Maybe Text   -- the probe could not run at all, and why
  , tpTools      :: [ToolStatus]  -- in catalog order
  }
```

`tsMessage` is filled by `renderMissingTool` (§8) on the server. **No client
composes the sentence.**

`ToolUnknown` exists because an unparseable probe must yield unknown, never
missing (§13) — and because a probe whose output is empty (a minimal
shell without `command -v`) must not be reported as "everything is missing".

### 4.4 A probe that cannot run

`tpUnreachable` is set when the transport fails (ssh refused, host key not
pinned, command exited non-zero). Every tool is then `ToolUnknown`, never
`ToolMissing`, and the list says **"could not reach the machine"** — it is not a
tool answer. This is the state the previous revision wrongly claimed was
impossible: the probe goes over the same SSH transport as Test connection, so a
machine whose key is broken **cannot** be checked. What it *can* do is report
that plainly, which is a different sentence from "no tools".

### 4.5 Two runners, one per plane

```haskell
data ToolProbeRunner = ToolProbeRunner
  { tprRun :: Text -> IO (Either Text Text) }   -- one command → stdout

probeTools :: ToolProbeRunner -> [ToolNeed] -> UTCTime -> IO ToolProbe
parseToolProbe :: Text -> [ToolId] -> [ToolStatus]   -- pure, total
```

- **remote**: `runRemoteShell runner cfg` — the same function
  `probeMachineConnection` uses (MachineProbe.hs:168), the same `sshExecArgv`,
  the same shell. Not `ssh -lc`: a login shell would answer a different
  question.
- **local**: `/bin/sh -c` inheriting the gateway process's environment — the
  same way the local `uioShellExec` arm runs a command (UntrustedIO.hs:392).

`parseToolProbe` is pure and total, so parsing is unit-testable with no machine.

### 4.6 Cost — one round trip

The tools section is **appended to the existing OS probe command**
(MachineProbe.hs:92) and parsed from the same output: one SSH round trip for
Test connection, not two. `parseOsProbe` looks up by key and ignores lines it
does not know, so its parser is untouched. Check tools runs the same combined
command on its own.

## 5. Where a result lives — `state/tool-checks.json`

Requirement: *a Tools result shows when it was taken*; *a machine never checked
is unknown*; *no timer and no check when the health page opens*. The result
must therefore outlive the request, and read without running anything.

A state file, not `machines.toml`: `machines.toml` is boot-critical,
operator-authored, and written only through machine CRUD. `state/` already
holds `tabs.json`, `ui_state.json` and `cursors.json` with the same lifecycle.

```json
{ "version": 1,
  "machines": {
    "tokyo": { "checked_at": "2026-12-17T06:10:02Z",
               "unreachable": null,
               "tools": [ { "tool": "gh", "state": "missing_on_path",
                            "found_at": "/usr/local/bin/gh",
                            "message": "`gh` is not on tokyo's PATH. …" }
                        , { "tool": "git", "state": "ok", "where": "/usr/bin/git" } ] },
    "local": { … }
  } }
```

- Path helper `toolChecksPath :: SealPaths -> FilePath` → `<state>/tool-checks.json`,
  mode 0600, written through the same atomic helper as the other state files.
- `state` is a closed four-value word: `ok`, `missing`, `missing_on_path`, `unknown`.
- `message` is stored **as rendered**, so the health row and the machines page
  render the same sentence without a second catalog on the client.
- `recordToolCheck :: SealPaths -> MachineName -> ToolProbe -> IO ()` merges one
  machine's entry and leaves the others untouched. A corrupt file is treated as
  absent (never fatal); the next check rewrites it.
- `readToolChecks :: SealPaths -> IO (Map MachineName ToolProbe)`.

## 6. The ways to ask

### 6.1 Test connection (extends what exists)

`ConnectionTest` gains the probe:

```haskell
data ConnectionTest = ConnectionTest
  { ctOk      :: !Bool
  , ctOs      :: !(Maybe MachineOs)
  , ctFailure :: !(Maybe Text)
  , ctTools   :: !(Maybe ToolProbe)   -- Nothing when the machine did not answer
  }
```

The API response (API.hs:2924-2931) gains `"tools"` — `null` when the machine
did not answer, otherwise `{checked_at, unreachable, tools:[…]}`.
`recordToolCheck` runs right after `recordDiscoveredOs` (API.hs:2925), for a
saved machine only. The frontend `ConnectionTest` type (core/api/machines.ts:146)
gains `tools`.

### 6.2 Two routes, and the read path

| Route | What it does |
|---|---|
| `POST /api/machines/:name/tools` | Run `probeTools` for that machine, record it, return the `ToolProbe` |
| `GET /api/machines/:name/tools` | Return the **recorded** result, or `null` if that machine has never been checked. Runs nothing |

`POST` works for `local` (local runner) *and* for a named machine (its SSH
config) — which is what requirement 3 needs and what `handleMachineTest` refuses
(`local` is refused at API.hs:2815). `GET` is what makes Done #11 true after the
editor is closed and reopened, and keeps the machines page and the health row
reading the same record.

Both refuse an unknown machine (404) and neither mutates `machines.toml`.

### 6.3 System health

`Seal.Gateway.Health` gains a `tools` check that **reads the recorded state
only** — no probe, no network, no shell — which keeps the module's stated rule
intact for every other check and adds exactly one reader:

```haskell
_healthSources_tools :: IO (Maybe [ToolCheckSummary])
-- Nothing = no machine has ever been checked
```

| Case | Status | code | `data` |
|---|---|---|---|
| no machine has a result | `CheckNotChecked` | `tools_not_checked` | `{}` |
| every needed tool present everywhere seen | `CheckOk` | `tools_ok` | `{"total": n, "needed": m}` |
| any needed tool missing on any machine | `CheckAttention` | `tools_missing` | `{"total": n, "needed": m, "missing": [{"tool":"gh","machine":"tokyo","message":"…"}]}` |

- **`attention`, never `failed`** — a missing tool must not make the overall
  state read as broken; `overallOf` (Health.hs:161) already does that for
  `CheckAttention`.
- `total` and `needed` are what the requirements' example prints (*"6 tools, 5
  needed on this machine"*): `total` is how many tools that machine's list holds,
  `needed` how many of them are required.
- The check's `checkedAt` is the **recorded** `checked_at` of the most recent
  result it reported (Health.hs:73 already carries a `Maybe UTCTime` per check) —
  not the time the check was built. That is Done #11.
- `data` carries tool command names (a closed catalog) and machine names
  (already shown in the machines list and in `session.json`), plus the rendered
  message. No secret, no path beyond the recorded `found_at`, which the
  operator already sees in the message.
- Frontend `ORDER`/`LABELS` (core/health/checks.ts:62-63) gain `tools`, and
  `detailFor` gains the three codes with **these pinned strings**:

  | code | title | detail |
  |---|---|---|
  | `tools_not_checked` | `Not checked` | `No machine has been checked for tools.` |
  | `tools_ok` | `null` | `${total} tools, ${needed} needed on this machine.` |
  | `tools_missing` | `Needs attention — ${first.tool} is not on ${first.machine}` | each `missing[].message`, joined |

- **The row links to Settings › Machines** (approved answer 7).
  `CheckRow` gains `link?: { to: Route; label: string }` and `Row`
  (HealthPage.tsx:16-38) renders it with `appLink` (kit/AppLink.tsx) — the
  existing nav helper, so modifier-clicks still open a new tab.

### 6.4 Frontend

**On the machines list row.** Requirement line 80 puts **Check tools** on "a
machine's row", and `ItemRow` is a `<button>` (ItemRow.tsx:21), so a nested
button is invalid HTML. The machines list therefore uses a new `MachineRow` in
the shape `SessionRail` already uses (SessionRail.tsx:70-89): a `div.lrow`
containing an open-button and, at the end, a `Check tools` button. A `div`
wrapper makes the nesting valid and needs no `data-owns-clicks`. `ItemRow` and
every other settings list are untouched.

**In the editor** — for a remote machine (`MachineEditor`) *and* for `local`
(`LocalMachine`, MachineEditor.tsx:32, which has no Test connection today):
a **Check tools** button, and the last recorded result below it, read with
`GET` on open. Both show the same list; `local` gains the control because
requirement 3 names the gateway machine and there is no other way to record it.

**The list itself** — one row per tool, in catalog order (so the list is stable
and testable), each with a mark, the command name, and on a non-ok row the
rendered sentence:

```
✓ git        /usr/bin/git
✗ gh         Not on tokyo's PATH — found at /usr/local/bin/gh
             Cloning a repository that signs in with a token needs it.
             Add /usr/local/bin to the PATH a non-interactive SSH session
             gets, or install gh somewhere on it.
? ssh-keygen Could not be read.
– codegraph  Not in use.
```

| state | mark | aria-label |
|---|---|---|
| `ok` | `✓` | Working |
| `missing` / `missing_on_path` | `✗` | Not installed / Not on the PATH |
| `unknown` | `?` | Unknown — distinct from `–` |
| optional, feature unused | `–` | Not in use |

`–` keeps its existing meaning (**Not in use**); `unknown` gets its own mark
because the two must never read alike.

Below the list: *"Check tools ran ${when}."* from `checked_at` (Done #11).

**An unsaved machine** (`NewMachineEditor`, NewMachineEditor.tsx:99) shows the
result but it is **not recorded** — the same rule as its OS — and its line
reads *"Not saved yet, so this result is not kept."*

**A probe that could not reach the machine** shows, above an all-`unknown`
list: *"Seal could not reach ${machine}: ${why}. Nothing here says a tool is
missing."*

## 7. The missing-tool message — `Seal.Tools.Missing`

One pure renderer; the Tools list, the health row and the failed operation all
use it, so the four required parts cannot drift. **It runs on the server**, so
no surface has to carry the catalog.

```haskell
data MissingTool = MissingTool
  { mtTool    :: ToolId
  , mtMachine :: Text          -- the machine name, or "this machine"
  , mtFoundAt :: Maybe Text
  }

renderMissingTool :: MissingTool -> Text
```

It emits, in order: **tool**, **machine**, **capability**, **fix**.

- Present elsewhere: *"`gh` is not on tokyo's PATH. Seal found it at
  `/usr/local/bin/gh` but cannot reach it from the shell it uses."*
- Not installed: *"`gh` is not installed on tokyo."*
- Then the capability sentence and the fix, which differ by case: add the
  directory to the PATH a non-interactive SSH session gets, or install the tool.

For `local` the sentence uses **"this machine"** — pinned in the same
exact-text test as the `tokyo` variant.

## 8. The 127 fix, and how `SETUP_REPO` learns to say this

### 8.1 Exit 127 is the remote command's exit code

`Seal.Tools.Exec.Remote.runReal` (Remote.hs:305-307) does:

```haskell
Right (ExitFailure 127, _, _) -> do
  logRemoteResult (Left ExecRemoteUnreachable)
  pure (Left ExecRemoteUnreachable)  -- ssh not on PATH
```

That comment is wrong. **If ssh were not on the gateway's PATH the spawn would
throw an `IOError`, which the `Left _ioErr` arm already maps to
`ExecRemoteUnreachable`.** What reaches the 127 arm is a command that *ran* and
returned 127 — `command not found` inside the remote shell.

So the arm is deleted and 127 falls through to
`ExitFailure n → Right (formatExitResult n out err)` — what the local shell arm
already does (`runShell` = `runFixedArgv False`, Local.hs:90-91, and its spec
"returns exit code 127 on command-not-found (Right, not Left)").

`RemoteSpec.hs:244` asserts the old behaviour ("exit 127 (ssh not on PATH) → Left
ExecRemoteUnreachable"). **That test encodes the bug**; it is rewritten to
assert `Right` carrying `[exit code: 127]`, with the reason in the test.

**Scope, exactly:** this is `runReal` only. `runRealBytes` and `runRealStream`
(Remote.hs:350-356, 403-410) keep their current classification — those are the
file-explorer paths and changing them is not this feature's business.

**What other opcodes will now show:** a remote command that cannot find a
binary surfaces `Right` with `[exit code: 127]` and the command's stderr, which
is what a local one already does. That is the honest result, not a named
remedy — so the named remedy is the clone path's, below.

### 8.2 A clone that hits 127 says which tool, and where it is

`cloneWithCredential` (Repo.hs:384) knows which tool it asked for — `gh`
(Repo.hs:396) or `git` (Repo.hs:404). On a result carrying `[exit code: 127]`
for that tool it renders `renderMissingTool` (§7):

```haskell
data CloneResult
  = … | CloneMissingTool MissingTool   -- NEW
```

Rendered:

```
SETUP_REPO failed — could not clone git@github.com:seal-harness/seal-harness.git:
gh is not on tokyo's PATH. Seal found it at /usr/local/bin/gh but cannot
reach it from the shell it uses.
  Cloning a repository that signs in with a token needs it. Add
  /usr/local/bin to the PATH a non-interactive SSH session gets, or
  install gh somewhere on it.
```

To fill `mtFoundAt`, the failure path runs **only the locate half** of the
probe for that one tool. It is paid only on failure.

### 8.3 A failed operation records what it learned

Requirement: a check runs *when an operation fails for a missing tool, on that
machine*. `SETUP_REPO`'s `orRecorded` (Repo.hs:575 `recordWith`) gains a
structured object on this failure:

```json
{"target":"", "status":"failed",
 "missing_tool":{"tool":"gh","found_at":"/usr/local/bin/gh"}}
```

The existing post-call hook in `Seal.Core.TurnEngine` (the `opNm == "SETUP_REPO"`
branch, TurnEngine.hs:1446) already has `r :: OpResult`, `paths`, and the
resolved machine name from `dispatchOn` (Dispatch.hs:92-96 returns
`Maybe MachineName`). It reads `missing_tool` out of `orRecorded` and calls
`recordToolCheck` with the single fact observed. No new seam; the web
setup-repo path goes through the same dispatcher, so it is covered too.

The hook does **not** re-probe: it records what the operation saw. A later
**Check tools** fills in the rest.

## 9. What deliberately does not change

- **Nothing is blocked.** A machine with missing tools still saves, and a
  session still starts on it.
- **Nothing is installed or moved.** Seal never edits a PATH, never installs.
- **No new opcode, nothing new on the trust boundary.** The probe runs on the
  untrusted plane through the existing `RemoteRunner`/`runRemoteShell`; no
  `SafePath` change, no vault access, no secret in any message or recorded
  field. The new routes sit behind the same access middleware as every other
  `/api/` route (Server.hs:79 `accessControlMiddleware`), and the state file is
  written by the gateway, not by any opcode.
- **The health page still runs nothing.** `runHealthChecks` reads the state file.
- **`ItemRow` and the other settings lists are untouched.**

Controls the Security reviewer should confirm on this revision: (a) the probe
command is built only from catalog names, so no operator or model text reaches
it; (b) the new `POST` is behind `accessControlMiddleware` and does not mutate
`machines.toml`; (c) the state file is 0600 under `~/.seal/state` and no opcode
reads or writes it; (d) no secret is in the probe output or the recorded file.

## 10. Rollout — four PRs, split by seam

1. **The 127 fix** (`Remote.hs`, `RemoteSpec`). Independently shippable: a
   missing command stops being reported as an unreachable host. No UI, no new
   module.
2. **Catalog + probe + message + state** (`Seal.Tools.Inventory`, `ToolProbe`,
   `Missing`, `State`). Pure and unit-testable with a fake runner; no route.
3. **The routes and the health check** (API handlers, `Health`, `Serve` wiring,
   `HealthSpec`). Depends on 2.
4. **The frontend** (`MachineRow`, the editor's list, the health row and link).
   Depends on 3.

## 11. Testing

Stated so each can be written RED first. Anything unreachable by construction is
not listed.

- **`requiredTools` (pure)** — no Signal channel ⇒ `signal-cli` absent; no repo
  ⇒ no `gh`; deploy-key repo ⇒ `git` + `ssh` + `ssh-add`, never `gh`; a
  token-credential repo ⇒ `gh`; an optional tool whose feature is unused is
  **absent**; every need carries a scope.
- **`needsForScope` (pure)** — a remote probe asks for **no** gateway-scoped
  tool (`age`, `docker`, `signal-cli`, `tmux`, `ssh-keygen`, `rsync` absent from
  `tokyo`'s list); `local` is the union of both scopes.
- **`parseToolProbe` (pure)** — reachable; absent with a find; absent without
  one; an unknown line ignored; empty output ⇒ every tool `unknown`, never
  `missing`.
- **`renderMissingTool` (pure)** — the two exact sentences, each carrying tool,
  machine, capability, fix; the fix differs between them; the `local` variant
  reads "this machine".
- **The probe command (pure)** — built only from catalog names; contains no
  operator-supplied text; only `command -v` and `-x` tests.
- **`recordToolCheck` / `readToolChecks`** — one machine's entry does not disturb
  another's; a corrupt file reads as empty; the file is 0600; `checked_at`
  updates; `unreachable` round-trips.
- **Exit 127 (remote)** — `runReal` returns `Right` with `[exit code: 127]` (the
  rewritten `RemoteSpec` case); 255 is still classified; a spawn failure is still
  `ExecRemoteUnreachable`; `runRealBytes`/`runRealStream` unchanged.
- **`SETUP_REPO` without `gh`** — a fake runner answering 127 yields
  `CloneMissingTool`, whose text names the tool and contains neither
  "unreachable" nor "connection failed".
- **Recorded from a failed op** — the post-call hook writes `gh`/`missing` for
  that machine.
- **Health check (pure)** — `tools_not_checked` on an empty state; `tools_ok`
  with `total`/`needed`; `tools_missing` (`attention`, not `failed`) naming tool
  and machine with the rendered message; `checkedAt` is the **recorded** time;
  `overallOf` reads `attention`.
- **Routes** — `POST .../tools` for `local` (200) and a named machine (200, fake
  runner), 404 for unknown; `GET .../tools` returns the record and runs nothing
  (asserted with a runner that would fail the test if called); Test connection
  carries `tools` on success and `null` on failure; an unsaved machine is not
  recorded.
- **Frontend** — the Tools list renders ✓/✗/?/– per state with the rendered
  sentence on a non-ok row; the health row's three codes and its link;
  `local`'s editor has Check tools; a machine row's Check tools does not open
  the machine; nothing retries on a timer (no `setInterval`).
- **Contrast** measured on the shipped `styles/app.css`, both themes, for a
  missing row, an unknown row and a "Not in use" row; numbers in the PR.

## 12. Accepted noise

Adding a sixth check with a `not_checked` status means a fresh install reads
`Health unknown` (summary.ts:36-40 special-cases only `channels_not_checked`).
That is already true for other reasons on a fresh install, and Done #2 says a
never-checked machine is *unknown*. No summary wording is changed.

## 13. Risks

| Risk | Mitigation |
|---|---|
| The probe runs a shell command on a machine the operator may not have vouched for | Built from a closed catalog; fixed names; only `command -v` and `-x`; same plane and runner as every other probe; one round trip |
| Folding the tools section into the OS probe breaks an existing parser | `parseOsProbe` looks up by key and ignores unknown lines; a test asserts an OS probe with a tools section still parses |
| Removing the 127 arm changes another opcode's behaviour | The new behaviour is what the local arm already does; the only test that asserted otherwise is `RemoteSpec:244`, rewritten with the reason in it; `runRealBytes`/`runRealStream` untouched |
| The state file goes stale and the health row lies | Every entry carries `checked_at`, every surface shows it, and a recorded miss reports `attention` — never a live claim |
| A minimal shell without `command -v` reads as "everything is missing" | Empty or unparseable output yields `unknown` for every tool; a transport failure yields `unreachable` |
| The catalog drifts from what the code shells out to | It is the only home for command names and capability words, and its scope column is derived from the spawn sites (cited in §3) |

## 14. Not designed (declared, not hidden)

1. **Tool *versions*** — out of scope by the requirements.
2. **Installing or fixing anything** — out of scope by the requirements.
3. **A Tools row in the setup wizard** — declined by decision 5.
4. **A notification outside the browser** — declined by decision 8.
5. **Re-tagging a `missing` tool as `unknown` when the machine's OS changes** —
   the next check overwrites the entry; no invalidation rule is added.

## 15. Out of scope (restated so it is not re-litigated)

Installing anything; tool versions; the harness's build-time tools; the
remote-execution transport itself; provider availability; a Tools row in the
setup wizard; a scheduled check; a check on opening the health page; a
notification outside the browser.
