# Tool availability and missing-tool alerts — Design

**Status**: revision 1, for the design review gate.
**Requirements**: `docs/superpowers/requirements/2026-12-17-tool-availability-requirements.md`
(approved 2026-12-17, **frozen**).
**Branch**: `docs/tool-availability-requirements`

> Every decision below is measured against the frozen requirements. A finding
> that contradicts a stated constraint or an out-of-scope item is a
> CONSTRAINT CORRECTION, not a blocker. A finding that would change user-facing
> behaviour is a NEW REQUIREMENT and needs human sign-off; the default is to
> decline it.

---

## 1. The problem, restated as a mechanism

A session on `tokyo` failed to clone `seal-harness`. What happened:

1. `seal-harness` is registered with `credential_kind = "pat"`, so
   `Seal.ISA.Ops.Repo.cloneWithCredential` (Repo.hs:393-401) chose the `gh`
   branch: `gh repo clone '<url>' '<name>' -- --depth 1`.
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

The operator has since made `gh` reachable on tokyo by adding
`/usr/local/bin` to `~/.zshenv` (which zsh reads for non-interactive shells).
That fixes the symptom on one machine; the class of failure is untouched and
every other machine is one missing binary away from it.

## 2. The shape of the change

```
        a pure catalog              one probe command              recorded state
  Seal.Tools.Inventory  ──►  Seal.Tools.ToolProbe  ──►  ~/.seal/state/tool-checks.json
        (what is needed)        (what is on the machine)        (what was found, when)
                                          │
              ┌───────────────────────────┼────────────────────────────┐
              ▼                           ▼                            ▼
     POST /api/machines/:n/test   POST /api/machines/:n/tools    a failed op (127)
     (extends the existing test)   (Check tools; works for local)  (SETUP_REPO …)
              │                           │                            │
              └───────────────┬───────────┴────────────────────────────┘
                              ▼
                   System health  (GET /api/health/checks → one "tools" check)
                              │
                   Settings › Machines → the Tools list
```

Three new pieces and two fixes to existing ones:

| Piece | Where | Kind |
|---|---|---|
| The catalog: tool → command → capability → needed-when | `Seal.Tools.Inventory` (new, pure) | new |
| The probe: one command, same shell the harness uses | `Seal.Tools.ToolProbe` (new) | new |
| The recorded result | `Seal.Tools.State` + `state/tool-checks.json` | new |
| Exit 127 is the remote command's exit code, not "unreachable" | `Seal.Tools.Exec.Remote` | fix |
| The missing-tool message, rendered one way | `Seal.Tools.Missing` (new, pure) | new |

## 3. The catalog — `Seal.Tools.Inventory`

Pure. The single place that knows which tool serves which capability and when
this install needs it. A closed ADT so a typo cannot invent a command name, and
so the probe only ever runs a name from *our* list — never operator text.

```haskell
data ToolId = TGit | TGh | TSsh | TSshKeygen | TSshAdd | TSshAgent
            | TRsync | TRg | TTmux | TAge | TAeKeygen | TAeYubikey
            | TSignalCli | TQrEncode | TDocker | TCodegraph | TAgentBrowser
  deriving stock (Eq, Ord, Show, Enum, Bounded)

toolCommand :: ToolId -> Text          -- "git", "gh", …
toolCapability :: ToolId -> Text       -- the user-facing words, see the table below
```

`toolCapability` is the "what it blocks" half of the required message, and it is
the **same sentence** everywhere (`Seal.Tools.Inventory` is its only home).

### What counts as "needed"

Requirement: *only tools for capabilities this install actually configures are
reported.* That is a pure function of a small facts record:

```haskell
data InstallFacts = InstallFacts
  { ifRepoCreds      :: [RepoCredential]   -- srCredential of every registered repo
  , ifRemoteMachine  :: Bool               -- any non-local machine in machines.toml
  , ifSignalChannel  :: Bool               -- any channel with kind Signal
  , ifVaultKeyType   :: Maybe Text         -- security.toml vault_key_type
  , ifWebSearchDocker :: Bool              -- searxng sidecar configured
  }

data ToolNeed = ToolNeed
  { tnTool     :: ToolId
  , tnOptional :: Bool     -- never a warning; shown only as "Not in use"
  }

requiredTools :: InstallFacts -> [ToolNeed]
```

| Tool | Capability (the words in every message) | Needed when |
|---|---|---|
| `git` | cloning and working with a repository | any repository is registered |
| `gh` | cloning a repository that signs in with a token | any repo cred is `CredPat` or `CredMachineUser` |
| `ssh` | reaching an execution machine | `ifRemoteMachine` |
| `rsync` | reading an agent's and skills from an execution machine | `ifRemoteMachine` |
| `ssh-keygen` | reading an SSH key's public half | `ifRemoteMachine` |
| `ssh-add`, `ssh-agent` | a deploy-key clone | any repo cred is `CredDeployKey` |
| `rg` | searching the workspace (`SEARCH_FILES`) | always |
| `age`, `age-keygen` | the vault | `ifVaultKeyType` is `Just` |
| `age-plugin-yubikey` | the vault's hardware key | `ifVaultKeyType == Just "yubikey"` |
| `signal-cli` | the Signal channel | `ifSignalChannel` |
| `qrencode` | the Signal sign-in QR code | `ifSignalChannel` (optional) |
| `tmux` | terminal sessions | always (the TUI ships in the same binary) |
| `docker` | the local web-search sidecar | `ifWebSearchDocker` |
| `codegraph` | the code-graph index | always **optional** |
| `agent-browser` | browser automation | always **optional** |

`optional` means: listed as "Not in use", never counted, never a warning, and
its absence never contributes to the health check's `attention`.

**Consequences, stated because the requirements name them:**

- No Signal channel → `signal-cli` appears nowhere, not even as a dash.
- No token-credential repo → `gh` is not a tool this install needs, and its
  absence on a machine is not reported.
- A deploy-key repository needs `git` and `ssh`, not `gh`.

The facts come from the same handles the gateway already holds (`adRepoRegistry`
→ `rrhList`, `loadRuntimeConfig` → `rcChannels`, `SecurityConfig` →
`scVaultKeyType`). They are computed in one `IO InstallFacts` at the wiring
site and threaded, so no handler re-derives them.

## 4. The probe — `Seal.Tools.ToolProbe`

**One shell command, in the shell the harness actually uses.**

### The command

Built from the catalog (fixed names only — no operator text ever reaches it):

```sh
for t in git gh ssh rsync rg; do
  p=$(command -v "$t" 2>/dev/null) && printf '%s=%s\n' "$t" "$p" || printf '%s=\n' "$t"
done
```

`command -v` is the same test the harness's own `sh -c` would face, so a tool
that is present is *actually reachable by the next command*. That is the whole
point of requirement 5: the answer is about **the shell the harness uses**, not
about a login shell.

### Why a second pass exists — "found at `/usr/local/bin/gh`"

When a tool is absent from PATH, the requirement says to say whether it exists
somewhere instead of telling someone to install what they already have. So for
each absent tool the same command ends with a bounded look at the usual places:

```sh
for d in /usr/local/bin /opt/homebrew/bin /opt/local/bin "$HOME/.local/bin" "$HOME/.nix-profile/bin" /nix/var/nix/profiles/default/bin; do
  [ -x "$d/gh" ] && printf 'found:%s=%s\n' gh "$d/gh"
done
```

Fixed directory list, fixed tool names, `-x` test only — no globs, no `find`.
It is read-only and runs on the untrusted plane like any other probe.

### The probe is a function of a runner

```haskell
data ToolProbe = ToolProbe
  { tpCheckedAt :: UTCTime
  , tpTools     :: [ToolStatus]          -- one per requested ToolNeed
  }

data ToolStatus = ToolStatus
  { tsTool    :: ToolId
  , tsWhere   :: Maybe Text   -- Just the absolute path, when reachable
  , tsFoundAt :: Maybe Text   -- Just a path, when NOT reachable but present somewhere
  , tsOptional :: Bool
  }

data ToolProbeRunner = ToolProbeRunner
  { tprRun :: Text -> IO (Either Text Text) }   -- one command → stdout

probeTools :: ToolProbeRunner -> [ToolNeed] -> UTCTime -> IO ToolProbe
parseToolProbe :: Text -> Text -> Maybe Text   -- (output, tool) → path
```

Two runners, one per plane, each the *existing* transport:

- **remote**: `runRemoteShell runner cfg` — the same function `probeMachineConnection`
  uses (MachineProbe.hs:168), the same `sshExecArgv`, the same shell. Not
  `ssh -lc`, not a login shell: that would answer a different question.
- **local**: `/bin/sh -c` inheriting the gateway process's environment — the
  same way the local `uioShellExec` arm runs a command (UntrustedIO.hs:392). The
  gateway's PATH is not a developer's shell PATH, and the probe reports what the
  gateway will actually get.

`parseToolProbe` is pure and total so the parsing is unit-testable without a
machine: `git=/usr/bin/git` → reachable; `gh=` + `found:gh=/usr/local/bin/gh` →
present but not reachable; `gh=` and no found line → not installed.

### Cost

One SSH round trip per probe, regardless of how many tools are asked about.
`probeMachineConnection` already does one; Test connection will do two (OS,
then tools) — or one, if the tools probe is folded into the OS probe command.
**Decision: fold it in.** The OS probe is already a single `sh -c` command
(MachineProbe.hs:92); the tools section is appended to the same string and
parsed from the same output. One round trip, one place to look.

## 5. Where a result lives — `state/tool-checks.json`

The requirements: *a Tools result shows when it was taken*, *a machine never
checked is unknown*, and *no timer and no check when the health page opens*.
That means the result must outlive the request that produced it, and read
without running anything.

A state file, not `machines.toml`. `machines.toml` is boot-critical,
operator-authored and written only through the machine CRUD; a timestamped
snapshot that changes on every test does not belong in it. `state/` already
holds `tabs.json`, `ui_state.json` and `cursors.json` with the same shape of
lifecycle.

```json
{ "version": 1,
  "machines": {
    "tokyo": { "checked_at": "2026-12-17T06:10:02Z",
               "tools": [ { "tool": "gh", "status": "missing", "found_at": "/usr/local/bin/gh" }
                        , { "tool": "git", "status": "ok", "where": "/usr/bin/git" } ] },
    "local": { … }
  } }
```

- Path helper: `toolChecksPath :: SealPaths -> FilePath` →
  `<state>/tool-checks.json`, written mode 0600 through the same atomic-write
  helper the other state files use.
- `status` is a closed three-value word: `ok`, `missing`, `missing_on_path`
  (`missing_on_path` carries `found_at`).
- Written by `recordToolCheck :: SealPaths -> MachineName -> ToolProbe -> IO ()`,
  which merges one machine's entry and leaves the others untouched. A corrupt
  file is treated as absent (never fatal); the next check rewrites it.
- Read by `readToolChecks :: SealPaths -> IO (Map MachineName ToolCheckRecord)`.

## 6. The two ways to ask

### 6.1 Test connection (extends what exists)

`probeMachineConnection`'s result gains the probe:

```haskell
data ConnectionTest = ConnectionTest
  { ctOk      :: !Bool
  , ctOs      :: !(Maybe MachineOs)
  , ctFailure :: !(Maybe Text)
  , ctTools   :: !(Maybe ToolProbe)   -- Nothing when the machine did not answer
  }
```

The API response (API.hs:2924-2931) gains `"tools"` — `null` when the machine did
not answer, otherwise the list above. `recordToolCheck` runs right after
`recordDiscoveredOs` (API.hs:2925), for a saved machine only. An unsaved machine
is tested but not recorded, exactly as its OS is today.

The frontend `ConnectionTest` type (core/api/machines.ts:146) gains `tools`.

### 6.2 Check tools — a new endpoint, and the one that works for `local`

`POST /api/machines/:name/tools` → runs `probeTools` for that machine, records
it, returns the same `ToolProbe` shape plus `checked_at`.

Why a second endpoint rather than reusing Test connection: `handleMachineTest`
refuses `local` outright (API.hs:2815, *"the local machine is implicit; it runs
here, so there is nothing to test"*). Requirement 3 needs the gateway machine's
tools, and requirement 7 names "a Check tools control on a machine's row". This
route works for `local` (probe through the local runner) and for a named
machine (probe through its SSH config), and it does not require a connection
test to pass first — a machine whose key is broken can still be checked, and a
machine with a missing tool can still be connected to.

It has no body. It refuses an unknown machine (404) and never mutates
`machines.toml`.

### 6.3 Frontend

- **Settings › Machines, the editor** (`MachineEditor.tsx`): a **Check tools**
  button beside **Test connection**, present for `local` too. Its result renders
  the Tools list below the button: one line per tool, a mark
  (✓ / ✗ / –), the command name, and for a missing tool the capability sentence
  and the fix (§8). The list shows "Not checked" and no marks until a result
  exists.
- **Test connection's** existing result line gains the same Tools list on
  success.
- The list is a plain `role="list"` of rows; the copy is fixed strings from the
  catalog, not composed in the view.

## 7. System health — one new check

`Seal.Gateway.Health` gains a `tools` check that **reads the recorded state
only** (no probe, no network, no shell), which keeps the module's stated rule
intact for every other check and adds exactly one reader:

```haskell
_healthSources_tools :: IO (Maybe [ToolCheckSummary])
-- Nothing = no machine has ever been checked
```

| Case | Status | code | data |
|---|---|---|---|
| no machine has a result | `CheckNotChecked` | `tools_not_checked` | `{}` |
| every needed tool present everywhere seen | `CheckOk` | `tools_ok` | `{"checked": n}` |
| any needed tool missing on any machine | `CheckAttention` | `tools_missing` | `{"missing": [{"tool":"gh","machine":"tokyo","found_at":"/usr/local/bin/gh"}]}` |

- **`attention`, never `failed`** — requirement: a missing tool must not make
  the overall state read as broken. `overallOf` (Health.hs:161) already does
  this for `CheckAttention`.
- **Not-applicable is not used**: "no machine checked yet" is *unknown*, not
  "not in use".
- The check names **tool and machine** (requirement 4). That is a deliberate
  widening of the existing "counts and times only" rule for `data`: tool command
  names come from a closed catalog and machine names are already shown in the
  machines list and in `session.json`. No path is included in `data` beyond the
  recorded `found_at`, which is a filesystem path on the operator's own machine
  and already appears in the message the operator reads.
- Frontend: `ORDER` and `LABELS` (core/health/checks.ts:62-63) gain `tools`,
  and `detailFor` gains the three codes.

## 8. The missing-tool message — `Seal.Tools.Missing`

One pure renderer; the Tools list, the health row and the failed operation all
go through it, so the four required parts cannot drift.

```haskell
data MissingTool = MissingTool
  { mtTool     :: ToolId
  , mtMachine  :: Text          -- the machine name, or "this machine"
  , mtFoundAt  :: Maybe Text
  }

renderMissingTool :: MissingTool -> Text
```

It emits, in order: **tool**, **machine**, **capability**, **fix**.

- Tool present elsewhere: *"`gh` is not on tokyo's PATH. Seal found it at
  `/usr/local/bin/gh` but cannot reach it from the shell it uses."* then the
  capability and the fix.
- Not installed at all: *"`gh` is not installed on tokyo."* then the same two.
- The **fix** is chosen by which of those two it is: add the directory to the
  PATH a non-interactive SSH session gets, or install the tool.

`renderMissingTool` is the only place either sentence exists. A test pins the
exact text for both cases.

## 9. The 127 fix, and how `SETUP_REPO` learns to say this

### 9.1 Exit 127 is the remote command's exit code

`Seal.Tools.Exec.Remote.runReal` (Remote.hs:305-307) currently does:

```haskell
Right (ExitFailure 127, _, _) -> do
  logRemoteResult (Left ExecRemoteUnreachable)
  pure (Left ExecRemoteUnreachable)  -- ssh not on PATH
```

That comment is wrong. **If ssh are not on the gateway's PATH the spawn throws
an `IOError`, which the `Left _ioErr` arm already maps to
`ExecRemoteUnreachable`.** What reaches the 127 arm is a command that *ran* and
returned 127 — `command not found` inside the remote shell.

So the arm is deleted, and 127 falls through to the general
`ExitFailure n → Right (formatExitResult n out err)`, which is exactly what the
local shell arm already does (`runShell` = `runFixedArgv False`, Local.hs:90-91
and its spec: "returns exit code 127 on command-not-found (Right, not Left)").

`RemoteSpec` has a test asserting the old behaviour ("exit 127 (ssh not on PATH)
→ Left ExecRemoteUnreachable", RemoteSpec.hs:244). **That test encodes the bug**;
it is rewritten to assert `Right` carrying `[exit code: 127]`, with the reason
recorded in the test.

This makes requirement 7 true for every remote opcode at once, not just clones.

### 9.2 A clone that hits 127 says which tool, and where it is

`cloneWithCredential` (Repo.hs:384) knows which tool it asked for — `gh`
(Repo.hs:396) or `git` (Repo.hs:404). After the command returns, on a result
that carries `[exit code: 127]` for that tool, it renders
`renderMissingTool` instead of the generic transport text:

```haskell
data CloneResult
  = … | CloneMissingTool MissingTool   -- NEW
```

and `renderCloneResult` renders it as:

```
SETUP_REPO failed — could not clone git@github.com:seal-harness/seal-harness.git:
gh is not on tokyo's PATH. Seal found it at /usr/local/bin/gh but cannot
reach it from the shell it uses.
  Cloning a repository that signs in with a token needs it. Add
  /usr/local/bin to the PATH a non-interactive SSH session gets, or
  install gh somewhere on it.
```

To fill `mtFoundAt`, the failure path runs the *locate* half of the probe for
that one tool (one bounded `sh -c`, fixed names). It is only paid on failure.

### 9.3 A failed operation records what it learned

Requirement: a check runs *when an operation fails for a missing tool, on that
machine*. `SETUP_REPO`'s `orRecorded` (Repo.hs:575 `recordWith`) gains a
structured `missing_tool` object on this failure:

```json
{"target":"", "status":"failed",
 "missing_tool":{"tool":"gh","found_at":"/usr/local/bin/gh"}}
```

The existing post-call hook in `Seal.Core.TurnEngine` (the `opNm == "SETUP_REPO"`
branch at TurnEngine.hs:1446) already has `r :: OpResult`, `paths`, and the
resolved machine name from `dispatchOn` (Dispatch.hs:92-96 returns
`Maybe MachineName`). It reads `missing_tool` out of `orRecorded` and calls
`recordToolCheck` with the one known status. No new seam is needed and the
web setup-repo path goes through the same dispatcher, so it is covered too.

The hook does **not** re-probe: it records the single fact the operation
observed. A later **Check tools** fills in the rest.

## 10. What deliberately does not change

- **Nothing is blocked.** A machine with missing tools still saves, and a
  session still starts on it (requirements: "what is not blocked").
- **Nothing is installed or moved.** Seal never edits a PATH, never installs.
- **No new opcode, nothing new on the trust boundary.** All of this runs on the
  gateway and on the untrusted plane through the existing `RemoteRunner` /
  `runRemoteShell` — no `SafePath` change, no vault access, no secret in any
  message or recorded field (`ToolProbe` holds paths and names only).
- **The health page still runs nothing.** `runHealthChecks` reads the state file.
- **`probeCommand`'s existing OS probe output still parses.** The tools section
  is appended after it, and `parseOsProbe` already ignores lines it does not
  know (it looks up by key).

## 11. Rollout — four PRs, split by seam

1. **The 127 fix** (`Remote.hs`, `RemoteSpec`). Independently shippable and
   correct on its own: a missing command stops being reported as an unreachable
   host. No UI, no new module.
2. **Catalog + probe + message** (`Seal.Tools.Inventory`, `ToolProbe`,
   `Missing`, `State`). Pure and unit-testable with a fake runner; no route.
3. **The two routes and the health check** (API handlers, `Health`, `Serve`
   wiring, `HealthSpec`). Depends on 2.
4. **The frontend** (Tools list, Check tools, health row). Depends on 3.

## 12. Testing

Stated so each can be written RED first. Anything unreachable by construction is
not listed.

- **`requiredTools` (pure)** — no Signal channel ⇒ `signal-cli` absent from the
  list; no repo ⇒ no `gh`; deploy-key repo ⇒ `git`+`ssh`, never `gh`; a
  token-credential repo ⇒ `gh` present; optional tools are marked optional and
  never needed.
- **`parseToolProbe` (pure)** — reachable (`git=/usr/bin/git`); absent with a
  find (`gh=` plus `found:gh=/usr/local/bin/gh`); absent without one; an
  unknown line is ignored; empty output yields "nothing found", never a crash.
- **`renderMissingTool` (pure)** — the two exact sentences (present-elsewhere /
  not-installed) both carry tool, machine, capability, fix; the fix differs
  between them.
- **The probe command (pure)** — built only from catalog names; contains no
  operator-supplied text; only `command -v` and `-x` tests.
- **`recordToolCheck` / `readToolChecks`** — one machine's entry does not
  disturb another's; a corrupt file reads as empty; the file is 0600; a second
  check replaces that machine's entry and updates `checked_at`.
- **Exit 127 (remote)** — `runReal` returns `Right` with `[exit code: 127]`
  (the rewritten `RemoteSpec` case); exit 255 is still classified; a spawn
  failure is still `ExecRemoteUnreachable`.
- **`SETUP_REPO` on a machine without `gh`** — a fake runner that answers 127
  yields `CloneMissingTool`, whose rendered text names the tool and does not
  contain "unreachable" or "connection failed".
- **Recorded from a failed op** — the post-call hook writes `gh`/`missing` for
  that machine into the state file.
- **Health check (pure)** — `tools_not_checked` when the state is empty;
  `tools_ok` when all present; `tools_missing` (status `attention`, not
  `failed`) naming tool and machine; `overallOf` reads `attention`.
- **Routes** — `POST /api/machines/:name/tools` for `local` (200) and a named
  machine (200 with a fake runner), 404 for an unknown name; Test connection
  carries `tools` on success and `null` on failure; an unsaved machine's test
  is not recorded.
- **Frontend** — the Tools list renders ✓/✗/– per tool with the capability
  sentence on a missing row; Check tools appears on `local`; the health row
  reads for the three codes; nothing retries on a timer (no `setInterval`).
- **Contrast** measured on the shipped `styles/app.css`, both themes, for a
  missing row and a "Not in use" row; numbers in the PR.

## 13. Risks

| Risk | Mitigation |
|---|---|
| The probe runs a shell command on a machine the operator may not have vouched for | It is built from a closed catalog; names are fixed; only `command -v` and `-x`; same plane and same runner as every other probe; one round trip |
| Folding the tools section into the OS probe breaks an existing parser | `parseOsProbe` looks up by key and ignores unknown lines; a test asserts an OS probe with a tools section still parses |
| Removing the 127 arm silently changes another opcode's behaviour | The behaviour is what the local arm already does; the rewritten `RemoteSpec` case is the only test that asserted otherwise, and the reason is recorded in it |
| The state file grows stale and the health row lies | Every entry carries `checked_at`, the UI shows it, and the check reports `attention` from a recorded miss — never a live claim |
| A remote probe with a missing shell builtin (`command -v` is POSIX, but a hostile minimal shell exists) | A probe whose output cannot be parsed yields **unknown** for every tool, never "missing" |
| The catalog drifts from what the code actually shells out to | The catalog is the only home for command names and capability words; its table is derived from the code (`age`/`age-keygen`/`age-plugin-yubikey`/`ssh-keygen`/`ssh-add`/`ssh-agent`/`tmux`/`rg`/`rsync`/`qrencode`/`signal-cli`/`docker`/`git`/`gh`/`ssh`, plus the soft `codegraph` and `agent-browser`) |

## 14. Not designed (declared, not hidden)

1. **Tool *versions*.** Out of scope by the requirements.
2. **Installing or fixing anything** — out of scope by the requirements.
3. **A Tools row in the setup wizard** — declined by decision 5.
4. **A notification outside the browser** — declined by decision 8.
5. **Which *exact* subset of the catalog is `optional`** is a judgement call
   recorded in the table at §3; the requirements name `codegraph` and a
   web-search sidecar, and the rest of the optional set is the same idea.

## 15. Out of scope (restated so it is not re-litigated)

Installing anything; tool versions; the harness's build-time tools; the
remote-execution transport itself; provider availability; a Tools row in the
setup wizard; a scheduled check; a check on opening the health page; a
notification outside the browser.
