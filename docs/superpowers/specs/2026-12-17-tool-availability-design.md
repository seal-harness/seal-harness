# Tool availability and missing-tool alerts — Design

**Status**: revision 3.6, **APPROVED by all five reviewers**.
**Requirements**: `docs/superpowers/requirements/2026-12-17-tool-availability-requirements.md`
(approved 2026-12-17, **frozen**).
**Branch**: `docs/tool-availability-requirements`

> Every decision below is measured against the frozen requirements. A finding
> that contradicts a stated constraint or an out-of-scope item is a
> CONSTRAINT CORRECTION, not a blocker. A finding that would change user-facing
> behaviour is a NEW REQUIREMENT and needs human sign-off; the default is to
> decline it.

## What revisions 3.1 – 3.6 changed

The five revisions between round 2 and this one, in one place (each gate round
has its own file: `…-gate-round1.md`, `…-gate-round2.md`):

- **3.1** — Security's four implementation-time mitigations: `tpUnreachable`
  became a classified value (not `explain err`'s text), the state file sets 0600
  explicitly, `POST .../tools` takes no body and has a single-flight ceiling,
  and `toolFactFromRecorded` validates before writing.
- **3.2** — Round-4 findings: `parseToolProbe` no longer takes a `MachineName`;
  the layer that calls `needsFor` is named; the in-flight / 429 / keep-the-
  previous-result states are pinned; `tsFoundAt` joined `ToolStatus`.
- **3.3** — The CTO's five blockers: strict fields and `Eq`/`Show` on
  `MissingTool`/`ToolNeed`/`InstallFacts`; `UnreachableWhy` withdrawn in favour
  of the existing `UnreachableReason`; `probeCommandFor` returns `Either`;
  PR 3 depends on PR 1 as well as 2; two non-writable §11 entries moved or
  dropped.
- **3.4** — The CTO's suggestions: `ifCodegraph`/`ifBrowserAgent` on
  `InstallFacts`, the `ExecNotImplementedReason` mapping named.
- **3.5** — The Designer's blocker: per-tool `tsCheckedAt` (the merge rule and
  its test needed it, the schema did not have it).

## What round 2 changed (revision 2 → 3)

Round 2: the Architect and the CTO both returned **NEEDS_REVISION** (2 and 6
blockers); the **Security reviewer errored again** on the same locked keyfile
(`~/.seal/keys/machines/askpass: resource busy`). Its verdict is still missing
and is not counted. The triage record is
`docs/superpowers/specs/2026-12-17-tool-availability-gate-round2.md`.

| # | Verified problem in revision 2 | Revision 3 |
|---|---|---|
| 1 | **A single `ToolScope` per tool cannot express a tool used on both planes.** `git` is also spawned *by the gateway* (config-repo commits — `Git/Repo.hs:143`, from `gitCommitAll`), and `ssh` is also spawned *on the workspace machine* by a `git@…` clone (`Clone.hs:258-263`) | §3: `tnScopes :: [ToolScope]`; `git` and `ssh` are both-scope; `needsFor` keeps a need if **any** scope matches |
| 2 | **§4.6's "append to the existing OS probe" had no seam**: `probeCommand` is a monomorphic `Text` CAF and `probeMachineConnection` takes no need list | §4.6 names the new signatures and the call sites they change |
| 3 | **The probe could not deliver the rendered message**: `probeTools` took no machine name and `parseToolProbe` neither name nor `MissingTool`, yet `tsMessage` must come from `renderMissingTool` which needs `mtMachine` | §4.3/§4.5: `probeTools` takes the machine; **the probe** fills `tsMessage`, the parser does neither |
| 4 | **`–` / `codegraph` contradicted §3** and requirement 122: §3 says an optional tool is listed only when in use, while §6.4 showed `– codegraph Not in use` and kept `–` in the mark set | §6.4: `–` is **dropped** (unreachable by construction); an in-use optional tool that is missing gets `✗`, its sentence, and is excluded from `missing[]`, `CheckAttention` and `needed` |
| 5 | **§8.3's single-fact record had no merge rule** and would erase a good prior result, breaking `total`/`needed` | §8.3: a **per-tool merge** — the observed tool is updated, every other tool keeps its state and its own `checked_at` |
| 6 | **§8.2 and §8.3 belonged to no PR** | §10: both land in **PR 3**; PR 1 alone leaves the clone reporting the raw `[exit code: 127]` output — honest, not Done #6 |
| 7 | **The runner seam dropped `ShellCommand`**, and the local probe had no injectable runner (its test would assert the developer's own PATH) | §4.5: `tprRun :: ShellCommand -> IO (Either Text Text)`; the local runner is threaded from the wiring site so a test injects one |
| 8 | **The new records lacked strict fields and `Eq`/`Show`**, while every neighbour has them and §11 needs `Eq` for `shouldBe` | §4.3: `!` on every field, `deriving stock (Eq, Show)` on every new record |
| 9 | `mkMachineName "local"` **refuses** — the new routes must special-case it before parsing | §6.2 |
| 10 | `CloneMissingTool` needs a branch in `runSetupRepo`'s `(target, status, isErr)` and in `renderCloneResult` | §8.2 |
| 11 | `ConnectionTest` gains a field → its four constructions plus `handleMachineTest`'s early returns must carry `"tools": null` | §6.1 |
| 12 | `HealthSources` gains a field → three construction sites | §6.3 |
| 13 | rsync's citation pointed at the spawn, not the literal | §3 cites `AgentMetaCache.hs:233` |
| 14 | `docker`'s predicate had no config counterpart | §3 derives it from `wscProvider` + a localhost URL |
| 15 | `parseOsProbe`'s `pair` maps a line with no `=` to `(line, "")` | §4.6 states the invariant that makes that safe |
| 16 | Use `MachineName` not `Text`; name the pure test targets; `needed` counts only non-optional tools; each PR names its cabal registration and `hlint` | §4.3, §6.3, §10, §11 |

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

-- | Where a tool has to be installed to do its job. A tool may need BOTH:
-- `git` is spawned by the gateway (config-repo commits) and on the workspace
-- machine (a clone), and `ssh` is spawned by the gateway (the transport) and on
-- the workspace machine (a `git@…` clone's own ssh).
data ToolScope
  = ScopeGateway     -- ^ spawned by the gateway process itself
  | ScopeWorkspace   -- ^ spawned on the machine that runs a session's commands
  deriving stock (Eq, Ord, Show)

data ToolNeed = ToolNeed
  { tnTool     :: !ToolId
  , tnScopes   :: ![ToolScope]  -- non-empty; two entries when BOTH planes need it
  , tnOptional :: !Bool     -- never a warning; listed only when its feature is in use
  }
  deriving stock (Eq, Show)

toolCommand    :: ToolId -> Text    -- "git", "gh", …
toolCapability :: ToolId -> Text    -- the user-facing words; the ONLY home of them
```

### Scope is not a guess — it is where the code spawns the process

| Tool | Capability (the words in every message) | Scope | Needed when |
|---|---|---|---|
| `git` | cloning and working with a repository | **both** | any repository is registered |
| `gh` | cloning a repository that signs in with a token | Workspace | any repo cred is `CredPat` or `CredMachineUser` |
| `ssh` | reaching an execution machine | **both** | any non-local machine exists |
| `rsync` | reading an agent's and skills from an execution machine | Gateway | any non-local machine exists |
| `ssh-keygen` | reading an SSH key's public half | Gateway | any non-local machine exists |
| `ssh-add`, `ssh-agent` | a deploy-key clone | Gateway | any repo cred is `CredDeployKey` |
| `rg` | searching the workspace (`SEARCH_FILES`) | Workspace | always |
| `age`, `age-keygen` | the vault | Gateway | `ifVaultKeyType` is `Just` |
| `age-plugin-yubikey` | the vault's hardware key | Gateway | `ifVaultKeyType == Just "yubikey"` |
| `signal-cli` | the Signal channel | Gateway | `ifSignalChannel` |
| `qrencode` | the Signal sign-in QR code | Gateway | `ifSignalChannel` — **optional** |
| `tmux` | harness tabs | Gateway | always (harness tabs are built in) |
| `docker` | the local web-search sidecar | Gateway | `ifWebSearchDocker` — derived: `wscProvider == SearchSearXNG` and `wscSearXngUrl` is `Nothing` or a localhost URL (Search.hs:101-107, SearXngSetup.hs:36-46) |
| `codegraph` | the code-graph index | Workspace | always — **optional** |
| `agent-browser` | browser automation | Workspace | always — **optional** |

Every scope above traces to a spawn site. **Workspace**: `gh` via
`uioShellExecEnv` (Repo.hs:396), `git` via `uioShellExecGitEnv` (Repo.hs:404),
`rg` via `runRemoteShellText` (UntrustedIO.hs:1573), `codegraph` via
`uioShellExec` (Repo.hs:600), `agent-browser` via `uioBinExec` (Browser.hs:98),
and `ssh` for a `git@…` clone (the remote clone "uses the default ssh + the
forwarded agent", Clone.hs:258-263). **Gateway**: `git` via `runGit`
(`readProcessBinaryCwd … "git"`, Git/Repo.hs:143, reached from `gitCommitAll` at
Skills/Backend.hs:451,671 and Agent/Def/Backend.hs:173,202), `proc "tmux"`
(Harness/Tmux.hs:184), the rsync literal at AgentMetaCache.hs:233,
`proc "ssh-keygen"` (API.hs:6493), `"age"` (Vault/Age.hs:147), `"signal-cli"`
(Command/Channel.hs:547), `"qrencode"` (Command/Channel.hs:769), `"docker"`
(Web/SearXngSetup.hs:50), and ssh itself (Remote.hs:97,151).

**So probing `tokyo` never asks about `age`, `docker`, `signal-cli`, `tmux`,
`ssh-keygen` or `rsync`.** A tool whose scopes do not include the machine is not
in the list at all — not even as a dash.

### `local` is the gateway and the workspace machine

`local` runs a session's commands *and* is the machine the gateway runs on, so
it takes any need whose scopes include **either** plane. The filter is pure and
tested:

```haskell
needsFor :: MachineTarget -> [ToolNeed] -> [ToolNeed]
-- local  → keep when tnScopes contains ScopeGateway OR ScopeWorkspace (i.e. all)
-- remote → keep when tnScopes contains ScopeWorkspace
```

Both-scope tools (`git`, `ssh`) appear **once** in `local`'s list — the list is
keyed by `ToolId`, in catalog order — and `total`/`needed` (§6.3) count that
list.

### What counts as "needed"

```haskell
data InstallFacts = InstallFacts
  { ifRepoCreds       :: ![RepoCredential]  -- srCredential of every registered repo
  , ifRemoteMachine   :: !Bool              -- any non-local machine in machines.toml
  , ifSignalChannel   :: !Bool              -- any channel with kind Signal
  , ifVaultKeyType    :: !(Maybe Text)      -- security.toml vault_key_type
  , ifWebSearchDocker :: !Bool              -- the searxng sidecar is configured
  }
  deriving stock (Eq, Show)

requiredTools :: InstallFacts -> [ToolNeed]
```

Consequences, because the requirements name them:

- No Signal channel → `signal-cli` appears nowhere, not even as a dash.
- No token-credential repo → `gh` is not a tool this install needs; its absence
  anywhere is not reported.
- A deploy-key repository needs `git` (workspace) and `ssh` + `ssh-add`
  (gateway), not `gh`.
- **An optional tool is listed only when its feature is in use** (requirement
  122, Done #8). **In v1 no optional tool is ever listed**: there is no
  configuration fact that says "code-graph is in use" or "browser automation is
  in use" at a machine-probe call site — code-graph detection is per session
  workdir (`codegraphSkillBodyFor`, TurnEngine.hs:2005) and `agent-browser` is an
  always-registered opcode, neither of which a `/api/machines/…` handler can see.
  So `requiredTools` emits neither, which satisfies the rule ("only when the
  feature is in use"). `tnOptional` stays on the type and both `ToolId`s stay in
  the catalog so a later fact source can list them; this is a **declared v1
  limitation**, caught by the plan review gate when the earlier `ifCodegraph` /
  `ifBrowserAgent` fields turned out to have no source. The requirements' own
  sample block showing `– codegraph Not in use` contradicts its normative rule;
  the rule governs. **The requirements' sample block shows
  `– codegraph Not in use`, which contradicts its own normative rule and Done
  #8; the rule governs.** There is therefore no `–` mark (§6.4).
- The same reading applies to `rsync`: the sample lists it on `tokyo`, but §3
  scopes it to the gateway, so a remote machine's list will not contain it. The
  inventory comes from the code (and each scope cites its spawn site), not from
  the sample.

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
  { tsTool      :: !ToolId
  , tsState     :: !ToolState
  , tsWhere     :: !(Maybe Text)   -- the resolved path, when ToolOk
  , tsFoundAt   :: !(Maybe Text)   -- where it WAS found, when ToolMissingOnPath
  , tsMessage   :: !(Maybe Text)   -- the server-rendered sentence, when not ToolOk
  , tsCheckedAt :: !UTCTime        -- WHEN this tool's state was learned
  }
  deriving stock (Eq, Show)

data ToolProbe = ToolProbe
  { tpMachine     :: !MachineName  -- the smart-constructed name, not raw Text
  , tpCheckedAt   :: !UTCTime
  , tpUnreachable :: !(Maybe UnreachableReason)  -- the EXISTING nullary type
  , tpTools       :: ![ToolStatus]   -- in catalog order
  }
  deriving stock (Eq, Show)
```
`tpUnreachable` reuses **`UnreachableReason`** (Tools/Exec/Machine.hs:122-131 —
`UrConnectFailed`, `UrAuthRejected`, `UrHostKeyUnknown`, `UrProbeFailed`, …),
which is nullary by construction and whose own comment says a free-text reason
"would be the drift hazard typed payloads exist to kill". No new type, and no
`UrOther !Text` arm: an unmapped `ExecError` becomes `UrProbeFailed`, so the
"no raw child-process output" guarantee stays type-enforced.

`tpUnreachable` is **not** `explain err`'s `Text`: `renderExecError` passes
child stderr through verbatim for `ExecAuthFailed why` / `UeExec`
(UntrustedIO.hs:269-280), and ssh's own errors routinely name the identity file
and the askpass path. `renderUnreachableReason` renders the sentence.

The mapping is total by a catch-all: `ExecNotImplementedReason e` (which
`probeCommandFor`'s `Left` produces at the existing call site,
MachineProbe.hs:197) and every other unmapped arm become `UrProbeFailed`.

The JSON keys are exactly `tool`, `state`, `where`, `found_at`, `message`,
`checked_at`, and each path key has one meaning: `where` is present only for
`ok`; `found_at` only for `missing_on_path`. `message` is present for every
non-`ok` state and carries the sentence already rendered (§7), so a client never
needs `found_at` to compose anything — `found_at` is for a future reader and for
the record. **`tsCheckedAt` is per tool**, which is what makes the per-tool merge
(§8.3) expressible: one tool's fact must not re-date the others, and the
machine's `tpCheckedAt` is the newest of its tools'.

`tsMessage` is filled by **`probeTools`** — not by the parser — for every
non-`ToolOk` row. For `ToolMissing`/`ToolMissingOnPath` it is
`renderMissingTool` (§7) with `tpMachine`, which is why the probe takes the
machine name. For `ToolUnknown` it is the fixed line *"Could not be read."* — a
`MissingTool` has no state, so `renderMissingTool` cannot produce it and is not
asked to. **No client composes the sentence.** Every field is strict and
every record derives `Eq`/`Show`, so §11's assertions can compare values
directly (the house pattern: `ConnectionTest` MachineProbe.hs:74-84, `Check`
Health.hs:69-73, `ExecOutput` Capture.hs:156-157).

`ToolUnknown` exists because an unparseable probe must yield unknown, never
missing (§13) — and because a probe whose output is empty (a minimal
shell without `command -v`) must not be reported as "everything is missing".

### 4.4 A probe that cannot run

`tpUnreachable` is set (to an `UnreachableReason`, §4.3) when the
transport fails (ssh refused, host key not pinned, command exited non-zero).
Every tool is then `ToolUnknown`, never
`ToolMissing`, and the list says **"could not reach the machine"** — it is not a
tool answer. This is the state the previous revision wrongly claimed was
impossible: the probe goes over the same SSH transport as Test connection, so a
machine whose key is broken **cannot** be checked. What it *can* do is report
that plainly, which is a different sentence from "no tools".

### 4.5 Two runners, one per plane

```haskell
data ToolProbeRunner = ToolProbeRunner
  { tprRun :: ShellCommand -> IO (Either Text Text) }  -- one command → stdout

-- The probe fills tsMessage (it has tpMachine and the need list); the parser
-- does NOT — it gets no machine name and no catalog.
probeTools     :: ToolProbeRunner -> MachineName -> [ToolNeed] -> UTCTime
               -> IO ToolProbe
parseToolProbe :: Text -> [ToolId] -> [ToolStatus]
```
The probe parses with `parseToolProbe`, then **attaches `tsMessage`** for every
non-`ToolOk` row by calling `renderMissingTool` with `tpMachine` (and
`tsFoundAt`, §4.3).

**Which layer filters.** `needsFor :: MachineTarget -> [ToolNeed] -> [ToolNeed]`
(§3) is called **once**, by the caller that built the probe input —
`handleMachineTest` / the `POST .../tools` handler — with that machine's
`MachineTarget`. The filtered list is what `probeTools` receives and what
`probeCommandFor` maps to `ToolId`s, so the command and the `total`/`needed`
counts (§6.3) are computed from the same list.
`tprRun` takes a **`ShellCommand`**, not raw `Text` — the same typed seam every
other command runs through (`mkShellCommand`, Tools/Args.hs:60-67; cf.
MachineProbe.hs:132,196, UntrustedIO.hs:1573). That makes §11's "the probe
command is built only from catalog names" a property of the constructor's input
rather than a string check.

- **remote**: `runRemoteShell runner cfg` — the same function
  `probeMachineConnection` uses (MachineProbe.hs:168), the same `sshExecArgv`,
  the same shell. Not `ssh -lc`: a login shell would answer a different
  question.
- **local**: `/bin/sh -c` inheriting the gateway process's environment — the
  same way the local `uioShellExec` arm runs a command (UntrustedIO.hs:392).
  The runner is **constructed at the wiring site and passed in**, so a test
  injects one instead of asserting the developer's own PATH. It is built from
  the untrusted-plane local executor (`runLocalFixedArgvEnv` /
  `mkLocalUntrustedIO`, UntrustedIO.hs:392) — not `Seal.Tools.Exec.Local.runFixedArgv` —
  so invariant 1 stays obvious to the implementer.

  Answering CTO Q3 explicitly: `local` reuses the gateway's environment
  **verbatim** — a `PATH` the operator set for the gateway is the answer — so
  `local` can legitimately report `missing_on_path` for a directory the gateway
  itself cannot see.

`parseToolProbe` is pure and total, so parsing is unit-testable with no machine.

### 4.6 Cost — one round trip

The tools section is **appended to the existing OS probe command** and parsed
from the same output: one SSH round trip for Test connection, not two. Check
tools runs the same combined command on its own.

That needs two signature changes, named here so §6.1 and this section cannot
disagree at implementation time:

```haskell
-- was: probeCommand :: Text   (a monomorphic CAF, MachineProbe.hs:92)
probeCommandFor :: [ToolId] -> Either Text ShellCommand

-- was: probeMachineConnection :: RemoteRunner -> SshConfig -> IO ConnectionTest
probeMachineConnection :: RemoteRunner -> SshConfig -> MachineName -> [ToolNeed]
                       -> IO ConnectionTest
```

Call sites updated: `API.hs:2921`, `MachineProbeSpec.hs:74`, and
`probeOperatingSystem` (MachineProbe.hs:130-138), which shares the CAF.
`parseOsProbe` looks up by key and ignores lines it does not know, so it is
untouched; its `pair` maps a line with no `=` to `(line, "")`
(MachineProbe.hs:124-126), which is safe for the tools section **only because
the catalog is closed** — the keys are tool names from `ToolId`, so none can
collide with `os`/`arch`/`release`/`distro`.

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
                            "checked_at": "2026-12-17T06:10:02Z",
                            "message": "`gh` is not on tokyo's PATH. …" }
                        , { "tool": "git", "state": "ok",
                            "where": "/usr/bin/git",
                            "checked_at": "2026-12-17T06:10:02Z" } ] },
    "local": { … }
  } }
```

- Path helper `toolChecksPath :: SealPaths -> FilePath` → `<state>/tool-checks.json`,
  mode 0600, written through the same atomic helper as the other state files.
  **0600 is set explicitly** (`setFileMode`), not inherited: `Paths.hs` creates
  `config/` and `state/` umask-governed, so the mode is not 0600 by default.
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

A new field means **every** site must carry it: the four `ConnectionTest`
constructions inside `MachineProbe.hs` (172, 184, 187, 189) and the two
success-shaped payloads in `handleMachineTest` (API.hs:2905-2913 and
2925-2932) — so `"tools": null` is a stable shape on every **machine-answered**
path, not only on success. (The `errJson` arms at API.hs:2815-2819 have no
`ConnectionTest` shape and are left as they are.)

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
Because `mkMachineName "local"` **refuses** (Config/Machines.hs:121-122), both
routes special-case `"local"` to `localMachineName` (Machines.hs:104) *before*
parsing — the same shape `handleMachineTest` already uses at API.hs:2814.

`POST .../tools` takes **no request body**: the need list is `requiredTools`
computed at the wiring site (§3), never anything the caller sent. It opens one
SSH connection (or a `local` shell) per call, so it carries a **single-flight
ceiling** — a second concurrent call for the same machine returns 429 rather
than spawning another ssh — matching the posture of the existing
`POST .../test` (a security-review medium risk; not a regression, just stated).

The same ceiling governs the failed-op locate probe (§8.2): it takes the
per-machine slot before spawning and releases it after. So a failing `SETUP_REPO`
and a Check tools on one machine cannot put two ssh sessions in flight there —
the loser is answered with the same 429 text and records nothing.

### 6.3 System health

`Seal.Gateway.Health` gains a `tools` check that **reads the recorded state
only** — no probe, no network, no shell — which keeps the module's stated rule
intact for every other check and adds exactly one reader:

```haskell
_healthSources_tools :: IO (Maybe (Map MachineName ToolProbe))
-- Nothing = no machine has ever been checked
```

That field has three construction sites: `Serve.hs:444`, `HealthSpec.hs:33`
and `SetupApiSpec.hs:708`.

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
  `needed` how many of them are **not optional**. Both count that machine's own
  list — after `needsFor` (§3) — so they describe *that* machine.
- **Optional tools never make the check `attention`.** `missing[]` and
  `CheckAttention` exclude any `tnOptional` need, per the requirement that an
  optional tool "is never a warning".
- The check's `checkedAt` is the **newest of its tools' `tsCheckedAt`** on the
  machine whose record it reported (Health.hs:73 already carries a
  `Maybe UTCTime` per check) — the same phrase §8.3 uses — not the time the
  check was built. That is Done #11.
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

**While a check is running** — a check opens an SSH connection and takes
seconds, so a second press is the obvious thing to do. Pinned behaviour:

- The button reads *"Checking…"* and is disabled, on both the row and the
  editor, with the house `.result.is-working` treatment (no new spinner
  vocabulary — the same class the health page uses).
- A concurrent call for the same machine answers **429**, rendered *"A tools
  probe is already running on tokyo."* — worded for the shared slot, because the
  loser may be a failed op's locate probe (§8.2) rather than a check. The
  `local` variant reads *"A tools probe is already running on this machine."*,
  pinned in the same exact-text test.
- A generic failure (500, network) renders *"Could not check tokyo: …"* and
  **keeps the previous result visible** — the list never blanks to `?` on a
  transport error.
- `GET` on open still shows whatever was last recorded, so closing and
  reopening the editor is never a blank list.

**The list itself** — one row per tool, in catalog order (so the list is stable
and testable), each with a mark, the command name, and on a non-ok row the
rendered sentence:

```
✓ git        /usr/bin/git
✗ gh         `gh` is not on tokyo's PATH. Seal found it at /usr/local/bin/gh
             but cannot reach it from the shell it uses.
             Cloning a repository that signs in with a token needs it. Add
             /usr/local/bin to the PATH a non-interactive SSH session gets,
             or install gh somewhere on it.
? rg         Could not be read.
```

(`rg` and not `ssh-keygen` in the example: §3 scopes `ssh-keygen` to the
gateway, so a probe of `tokyo` never asks about it.)

| state | mark | aria-label |
|---|---|---|
| `ok` | `✓` | Working |
| `missing` / `missing_on_path` | `✗` | Not installed / Not on the PATH |
| `unknown` | `?` | Unknown |

A needed tool and an in-use optional tool both show `✗`. To keep the mark's
meaning single, the optional row's `message` is its one quiet line and its row
carries `data-optional` — so the `✗` that drives `attention` is always the
needed-tool one (the health row's own set is the source of truth for that).

**There is no `–` mark and no "Not in use" row.** Revision 2 had both while
also saying an optional tool is listed only when in use (§3) — so the row was
unreachable by construction. An optional tool whose feature is unused is simply
**absent from the list**.

**An optional tool that IS in use and missing** shows `✗` with its sentence like
any other, but is **not** a warning: it is excluded from `missing[]` and from
`CheckAttention` (§6.3), and it is not counted in `needed`. The requirements
allow optional tools to be mentioned "at most a quiet line"; this is that line.

`?` therefore means only "the probe ran but this tool's line could not be read"
(or "the probe could not run at all", §4.4) — it never means "not in use".

Below the list: *"Last result: ${when}."* from `checked_at` (Done #11) —
tense-neutral, because a failed op's single-fact record (§8.3) sets
`checked_at` without a Check tools having run.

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
  { mtTool    :: !ToolId
  , mtMachine :: !(Maybe MachineName)  -- Nothing = "this machine" (local)
  , mtFoundAt :: !(Maybe Text)
  }
  deriving stock (Eq, Show)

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

The callers that read `Right _` as success and will now read a 127 that way are
named here so the change is stated, not discovered:

- **Seven callers do NOT tolerate it — PR 1 fixes all seven with one shared
  helper.** `runRemoteShell` has 21 `src/` callers; these consume `Right out` as
  content, so deleting the 127 arm hands them a `[exit code: 127]` line where
  they used to get `Left`:
  - `FileExplorer.hs:554,589,649,737,906` — the annotation would be parsed as
    file names / paths;
  - **`FileExplorer.hs:714` (`remoteResolveHome`) — would cache
    `[exit code: 127]` as `$HOME`**, a wrong answer that persists;
  - `Session/Workdir.hs:181-187` (`ensureRemoteSessionWorkdir`) — `Right
    remoteWd`, so the session proceeds believing the workdir exists.

  PR 1 adds `exitCodeOf :: Text -> Maybe Int` beside `formatExitResult` and
  guards each of the seven (`Left …` on 127). *An earlier revision of this
  section named only `ensureRemoteSessionWorkdir` and said the other callers
  tolerated it; the plan review gate found the other six — the gate exists for
  exactly this.*
- `uioProcessKill` (UntrustedIO.hs:1567-1569) discards via `const (Right ())`,
  and `tryCodegraphInit`'s gate (Repo.hs:601-604) only checks `Left`/`Right` —
  both genuinely tolerate it.

PR 1 also updates the two places that still document the old rule: the comment
block at RemoteSpec.hs:194-208 and `logRemoteResult`'s "(launch fail, exit 255,
exit 127)" at Remote.hs:516.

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

The new constructor has to be handled everywhere `CloneResult` is matched:
`runSetupRepo`'s `(target, status, isErr)` tuple (Repo.hs:556-565 — a
`CloneMissingTool` is `("", "missing_tool", True)`) and `renderCloneResult`
(Repo.hs:525-533). Both are named here because a missed arm is a `-Werror`
warning.

**Why a string match on `[exit code: 127]` and not a structured code:**
`CloneResult` is built from the *text* `uioShellExecEnv` returns, and
`patchExitAnnotation` (UntrustedIO.hs:646) already parses that annotation back
out for the same reason. The alternative — widening `uioShellExecEnv` to return
an `ExecOutput` with a code — is a capability-signature change across every
arm; the string match is the existing idiom and is accepted here.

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
`Maybe MachineName`). It reads `missing_tool` out of `orRecorded` and calls the
merge below. No new seam; the web setup-repo path goes through the same
dispatcher, so it is covered too.

`orRecorded` is **text from an opcode result**, so it is validated before it can
land in a 0600 gateway file: the tool must parse to a `ToolId` from the closed
catalog, and `found_at` must be a bounded absolute path (rejecting anything
else → `Nothing`). `toolFactFromRecorded` does that, and a rejected fact writes
nothing.

**The merge is per tool, not per machine.** A single-fact record must not erase
a prior full result: `recordToolFact :: SealPaths -> MachineName -> ToolId ->
ToolStatus -> IO ()` updates **one** tool's entry in that machine's list. Every
other tool keeps its state **and its own `checked_at`**; the machine's
`checked_at` becomes the newest of its tools'. That is what keeps `total` and
`needed` (§6.3) honest after a failed op — replacing the whole entry with a
one-tool probe would silently turn "6 tools, 5 needed" into "1 tools, 1 needed"
and lose Done #11's meaning.

The single-fact path is also a **named pure function** so it can be tested
without the turn engine: `toolFactFromRecorded :: Value -> Maybe (ToolId, ToolStatus)`
reads `orRecorded`'s `missing_tool` object, and `toolStatusFromFact` builds the
`ToolStatus` (with `tsMessage` from `renderMissingTool`).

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
reads or writes it; (d) no secret — and **no raw child-process output** — is in
the probe output, the recorded file or the health payload (hence the classified
`UnreachableReason`, §4.3).

The health payload carries `found_at` paths and rendered messages from every
checked machine. That is fine for the single-operator passkey gate this ships
with; a future change to multi-viewer viewing must re-review it.

**Security review, round 3: APPROVED**, with those four controls confirmed
against `Server.hs:69-79` (every `api:` route is wrapped by
`accessControlMiddleware`; the bypass list is `passkeyAllow` only), `Paths.hs:104`,
`Remote.hs:536` and the opcode registry. Its two medium risks — raw stderr in
`tpUnreachable`, and no rate ceiling on the new POST — are addressed above, and
its four implementation-time mitigations are folded into §4.3, §5, §6.2 and
§8.3.

## 10. Rollout — four PRs, split by seam

1. **The 127 fix** (`Remote.hs`, `RemoteSpec`). Independently shippable: a
   missing command stops being reported as an unreachable host. No UI, no new
   module. **On its own it does not satisfy Done #6** — the clone still reports
   `clone did not land — git output: … [exit code: 127]` (verifyClone,
   Repo.hs:430-441), which is honest but unnamed. PR 3 finishes it.
2. **Catalog + probe + message + state** (`Seal.Tools.Inventory`, `ToolProbe`,
   `Missing`, `State`). Pure and unit-testable with a fake runner; no route.
3. **The routes, the health check, and §8.2/§8.3** (API handlers, `Health`,
   `Serve` wiring, `HealthSpec`, `CloneMissingTool` + `runSetupRepo` +
   `renderCloneResult`, the TurnEngine post-call hook and the per-tool merge).
   Depends on **1 and 2**: `CloneMissingTool` is reachable only once 127 falls
   through (PR 1) — before that the clone ends as `CloneFailed` from the
   transport arm, so the new branch is dead and its spec cannot go RED. §8.2/§8.3
   are here because they also need the catalog and the state from PR 2.
4. **The frontend** (`MachineRow`, the editor's list, the health row and link).
   Depends on 3.

Each PR names its own cabal registration (`exposed-modules:` for a new
`Seal.Tools.*` module, `other-modules:` for its spec, `test/Main.hs`), runs
`hlint`, and — because `-Werror` is on — adds the `OpenApi.hs` arms for the two
new routes and every missing `CloneResult`/`ConnectionTest` arm.

## 11. Testing

Stated so each can be written RED first. Anything unreachable by construction is
not listed.

- **`requiredTools` (pure)** — no Signal channel ⇒ `signal-cli` absent; no repo
  ⇒ no `gh`; deploy-key repo ⇒ `git` + `ssh` + `ssh-add`, never `gh`; a
  token-credential repo ⇒ `gh`; an optional tool whose feature is unused is
  **absent**; every need carries a scope.
- **`needsFor` (pure)** — a remote probe asks for **no** gateway-only tool
  (`age`, `docker`, `signal-cli`, `tmux`, `ssh-keygen`, `rsync` absent from
  `tokyo`'s list); `git` and `ssh` (both-scope) **are** in it; `local` keeps
  everything and lists a both-scope tool **once**.
- **`parseToolProbe` (pure)** — reachable; absent with a find; absent without
  one; an unknown line ignored; empty output ⇒ every tool `unknown`, never
  `missing`. (It takes no machine name, so nothing about `tsMessage` is asserted
  here.)
- **`probeTools` (a fake runner)** — after parsing, a non-`ToolOk` row's
  `tsMessage` names **the machine it was given** and the sentence is the
  rendered one from `renderMissingTool`; a probe with `tpUnreachable` set yields
  every tool `ToolUnknown` and no `missing`.
- **`renderMissingTool` (pure)** — the two exact sentences, each carrying tool,
  machine, capability, fix; the fix differs between them; the `local` variant
  reads "this machine".
- **`probeCommandFor` (pure)** — returns `Either Text ShellCommand`; the
  `Left` arm is unreachable for catalog-only input (asserted with a `shouldSatisfy`
  on `Right`); the text contains only `command -v` and `-x` tests and the
  catalog's command names; an empty need list yields a command that asks nothing.
  "No operator-supplied text can reach it" is a **property of the signature**
  (`[ToolId]`, a closed ADT) and is not asserted as a string check — a refactor
  to `[Text]` would pass such a test.
- **`recordToolCheck` / `readToolChecks`** — one machine's entry does not disturb
  another's; a corrupt file reads as empty; the file is 0600; `checked_at`
  updates; `unreachable` round-trips.
- **`recordToolFact` (the per-tool merge)** — a one-tool fact for `gh` updates
  `gh` in a machine that already has a 5-tool result and leaves the other four
  untouched, with **their** `tsCheckedAt` preserved; the machine's `tpCheckedAt`
  is the newest of its tools'; a fact for a tool the machine had no entry for
  adds it.
- **`toolFactFromRecorded` (pure)** — reads `missing_tool` out of `orRecorded`;
  an `orRecorded` without it yields `Nothing`.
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
- **Frontend, the in-flight and 429 copy** — the Check tools button reads
  "Checking…" and is disabled while a check runs; the 429 renders
  *"A tools probe is already running on tokyo."* verbatim, and
  *"A tools probe is already running on this machine."* for `local`; a failed
  check keeps the previous result on screen.
- **Frontend, nothing is disabled (Done #9)** — with a missing tool in the list,
  `Save changes` stays enabled and a session still starts on that machine.
- **Frontend** — the Tools list renders ✓ / ✗ / ? per state with the rendered
  sentence on a non-ok row, and has **no** "Not in use" row; an in-use optional
  tool that is missing shows ✗ but does not make the health row `attention`;
  the health row's three codes and its link; `local`'s editor has Check tools;
  a machine row's Check tools does not open the machine; nothing retries on a
  timer (no `setInterval`).
- **Contrast** measured on the shipped `styles/app.css`, both themes, for a
  missing row and an unknown row; numbers in the PR. (No "Not in use" fixture:
  that row no longer exists — §6.4.)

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

## 14. Gate status — PASSED

| Round | PM | Designer | Architect | CTO | Security |
|---|---|---|---|---|---|
| 1 (rev 1) | NEEDS_REVISION | NEEDS_REVISION | timed out | timed out | errored |
| 2 (rev 2) | — | — | NEEDS_REVISION | NEEDS_REVISION | errored |
| 3 (rev 3, alone) | — | — | — | — | **APPROVED** |
| 4 (rev 3.1) | **APPROVED** | NEEDS_REVISION | NEEDS_REVISION | errored (keyfile) | — |
| 5 (rev 3.2, alone) | — | — | — | NEEDS_REVISION | — |
| 6 (rev 3.3–3.4, alone) | — | — | — | **APPROVED** | — |
| 7 (rev 3.5, alone) | — | **APPROVED** | — | — | — |
| 8 (rev 3.6, alone) | — | — | **APPROVED** | — | — |

**All five have approved.** Every blocker from every round is resolved in this
revision; the gate record is `…-gate-round1.md` and `…-gate-round2.md`, and the
changelog at the top of this document records each later fix.

One thing to know about how this ran: **every parallel round lost at least one
agent** to a locked `~/.seal/keys/machines/askpass` (the Security reviewer three
times, the CTO twice). Every solo run returned a verdict. Reviewers are not
blamed for this — the runner was.

## 15. Not designed (declared, not hidden)

1. **Tool *versions*** — out of scope by the requirements.
2. **Installing or fixing anything** — out of scope by the requirements.
3. **A Tools row in the setup wizard** — declined by decision 5.
4. **A notification outside the browser** — declined by decision 8.
5. **Re-tagging a `missing` tool as `unknown` when the machine's OS changes** —
   the next check overwrites the entry; no invalidation rule is added.

## 16. Out of scope (restated so it is not re-litigated)

Installing anything; tool versions; the harness's build-time tools; the
remote-execution transport itself; provider availability; a Tools row in the
setup wizard; a scheduled check; a check on opening the health page; a
notification outside the browser.
