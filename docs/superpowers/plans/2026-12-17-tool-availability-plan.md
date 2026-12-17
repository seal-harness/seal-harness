# Tool availability and missing-tool alerts — Implementation Plan

**Design**: `docs/superpowers/specs/2026-12-17-tool-availability-design.md` (revision 3.6, **approved by all five reviewers**)
**Requirements**: `docs/superpowers/requirements/2026-12-17-tool-availability-requirements.md` (frozen 2026-12-17)
**Branch**: `docs/tool-availability-requirements`
**Date**: 2026-12-17

Method: strict TDD per unit. Each unit's RED test is written and **run against the
pre-unit tree, with the failure recorded in the commit message**, before its
implementation. A unit's commit is green: any unit that widens a signature also
updates every call site in the same commit, and its Files list names them.

The plan is **four PRs**, matching the design's §10 rollout exactly:
PR 1 = U1 (the 127 fix, stands alone), PR 2 = U2–U5, PR 3 = U6–U9,
PR 4 = U10–U11. PR 3 depends on PR 1 and PR 2.

## Plan review gate — 3 rounds, iteration limit reached

| Round | Feasibility | Completeness | Scope & Alignment |
|---|---|---|---|
| 1 | FAIL (3) | — | — |
| 2 | FAIL (3) | FAIL (3) | FAIL (1) |
| 3 | FAIL (3) | not re-run | not re-run |

Every finding from all three rounds is **fixed in this revision**. The gate has
**not** reached all-PASS: each round's fixes were followed by a new FAIL, and the
skill's limit is 3 iterations, so this is presented for an operator decision
rather than a fourth round.

What the three rounds caught, in order:

- **Round 1 (Feasibility, 3).** State had no home (a per-machine slot and a
  threaded `InstallFacts` — adding an `ApiDeps` field would break 38 sites); two
  referenced paths did not exist (`checks.test.ts`, `TurnEngineSpec.hs`); the
  frontend API client was in no Files list.
- **Round 2 (all three, 7).** Feasibility: `test/Seal/Session/WorkdirSpec.hs`
  does not exist (it is `test/Seal/Config/WorkdirSpec.hs`); the local probe
  runner had no injection seam; `ifCodegraph`/`ifBrowserAgent` had no source (now
  a declared v1 limitation — no optional tool is listed). Completeness: the route
  files (`src-gateway-types/…/Route.hs`, `DispatchRoutes.hs`, `ApiRouteSpec.hs`,
  `DispatchRoutesSpec.hs`); `ensureRemoteSessionWorkdir` does not tolerate a 127;
  the unsaved-machine and unreachable-probe copy had no unit. Scope: Done #11
  (`checked_at` shown) had no assertion.
- **Round 3 (Feasibility, 3).** The 127 blast radius is **seven** callers, not
  one — `FileExplorer.remoteResolveHome` would have cached `[exit code: 127]` as
  `$HOME`; U8 needs a machine-name seam (`uioCdMachine` in UIOGit.hs); the local
  runner needs a `WorkspaceRoot`, which `mkLocalUntrustedIO` + `seWorkspaceRoot`
  supplies. Also: `probeOperatingSystem` keeps its arity, the
  `atoFakeRemoteRunner` opt-in, the `ifWebSearchDocker` derivation, and
  `HealthSpec`'s `"ok"` fixture.

**Not re-run after round 3's fixes:** Completeness and Scope & Alignment.

## What the plan review gate caught (round 1)

Feasibility FAILed with three blocking findings, all fixed above:

1. **State had no home.** The plan invented a per-machine single-flight slot and
   a threaded `InstallFacts` without saying where either lives — and adding an
   `ApiDeps` field would have broken 38 construction sites (3 `src/`, 35 `test/`).
   Fixed: the slot is a module-level `MVar` on the `machinesWriteLock` pattern
   (API.hs:2060-2062), and `InstallFacts` is a helper over three existing
   `ApiDeps` fields (API.hs:266, 282, 358). **`ApiDeps` is not changed.**
2. **Two referenced paths did not exist.** `frontend/src/core/health/checks.test.ts`
   (the real spec is `summary.test.ts`) and `test/Seal/Core/TurnEngineSpec.hs`
   (the `SETUP_REPO` hook assertions are in `test/Seal/ISA/DispatchSpec.hs`).
   Both corrected, with the existing file named.
3. **The frontend API client was in no unit's Files list.** `core/api/machines.ts`
   is where `testMachine` lives and where the two new calls belong — now U10's.

Two citation drifts were also corrected: `Serve.hs:444` → `:445` and the
exhaustive `MachineProbeSpec` row (missing `:57` and the `API.hs:137` import).

## File-scope discipline

Each unit declares every file it may touch, including the call sites a signature
change forces. Anything outside is a scope violation.

`seal-harness.cabal` and `test/Main.hs` are merge hotspots. Each gets **one edit
per module registration**, in the unit that introduces that module — one line
each. They are rebased before the PR.

The signature changes U6 makes break every caller of `probeMachineConnection`
and `probeCommand`. Those are, exhaustively (`rg -n 'probeMachineConnection|
probeCommand' src/ test/`):

| file | what breaks |
|---|---|
| `src/Seal/Tools/Exec/MachineProbe.hs:92` | `probeCommand` CAF → `probeCommandFor` |
| `src/Seal/Tools/Exec/MachineProbe.hs:132,196` | `mkShellCommand probeCommand` call sites |
| `src/Seal/Tools/Exec/MachineProbe.hs:130-138` | `probeOperatingSystem` — keeps **no** need list (it asks the OS only, `probeCommandFor []`), so `MachineProbeSpec.hs:61,65,69` stay compiling |
| `test/Seal/Tools/Exec/MachineProbeSpec.hs:61,65,69` | only if `probeOperatingSystem` changes arity (it does not) |
| `src/Seal/Tools/Exec/MachineProbe.hs:168` | `probeMachineConnection` signature |
| `src/Seal/Gateway/API.hs:2921` | the one production call |
| `test/Seal/Tools/Exec/MachineProbeSpec.hs:15,46,50,51,57,72,74` | imports + `probeCommand` tests (incl. `:57`) + the one test call |
| `src/Seal/Gateway/API.hs:137` | the `MachineProbe` import list gains `ctTools` |
| `src/Seal/Tools/Exec/MachineProbe.hs:172,184,187,189` | the four `ConnectionTest` constructions (new `ctTools` field) |
| `src/Seal/Gateway/API.hs:2905-2913, 2925-2932` | the two response payloads (new `"tools"` field) |

**No `ApiDeps` field is added.** The two pieces of state U7/U9 need already have
homes without touching its 38 construction sites:

| need | home | precedent |
|---|---|---|
| the per-machine single-flight slot | a module-level `MVar (Set MachineName)` via `unsafePerformIO` + `{-# NOINLINE #-}`; the name is **removed in a `finally`**, so a leaked slot cannot 429 forever | `machinesWriteLock` (API.hs:2060-2062), `machineKeysLock` (MachineKeys.hs:54-56) |
| `InstallFacts` | computed by one `IO InstallFacts` helper *inside* `API.hs`, from: `adRepoRegistry` → `rrhList` → `ifRepoCreds`; `loadMachinesConfig (adPaths deps)` → `ifRemoteMachine` (already called at API.hs:2840); `loadRuntimeConfig (srConfigPath (adSessionRuntime deps))` → `rcChannels` → `ifSignalChannel` **and** `rcWeb` → `ifWebSearchDocker` (the searxng provider is the configured one with a `Nothing`/localhost `wscSearXngUrl`, as TurnEngine.hs:396-405 derives it); `adSecurityConfig` → `scVaultKeyType` | those fields already exist on `ApiDeps` (API.hs:266, 282, 358) |
| **the remote probe runner (the test seam)** | `fromMaybe mkRealRemoteRunner (sdRemoteRunner =<< adSend deps)` — the **existing** test seam; `ApiTestHarness`'s `atoFakeRemoteRunner` already sets it (ApiTestHarness.hs:659) | `sdRemoteRunner :: Maybe RemoteRunner` (Send.hs:259-263) |
| **the local probe runner (the test seam)** | **exported `handleMachineToolsWith :: ApiDeps -> MachineName -> ToolProbeRunner -> …`**, with `handleMachineToolsPost deps n = handleMachineToolsWith deps n (mkLocalProbeRunner root)`; unit tests call `…With` directly with a fake | the same shape as `handleMachineToolsPost`; no `ApiDeps` change |
| **where the local runner's `WorkspaceRoot` comes from** | `mkLocalProbeRunner :: WorkspaceRoot -> ToolProbeRunner` builds it with `mkLocalUntrustedIO` (UntrustedIO.hs:290) + `uioShellExec` — the untrusted-plane executor, NOT `Local.runFixedArgv`. The root is obtained the way `handleSessionAgents` already does it: `cachedSessionExec … → seWorkspaceRoot` (Workdir.hs:236; API.hs:3220). **`runLocalFixedArgvEnv` is not exported** (UntrustedIO.hs:26-46), so this is the only route | `seWorkspaceRoot` on `SessionExec` |

**So the injection seams need no new `ApiDeps` field.** The remote path reuses
`sdRemoteRunner` — **only when the harness opts in** (`atoFakeRemoteRunner =
True`; it defaults `False`, ApiTestHarness.hs:273/626, so a new spec must set it
or the route builds `mkRealRemoteRunner` and really sshs). The local path is
injected through the exported `…With` function, whose production runner is
`mkLocalProbeRunner root` above. `apiApp`-level tests for `local` see that real
runner and assert only the response shape.

`ApiDeps` is **not** changed by this plan. (If it were, 38 construction sites —
3 in `src/`, 35 in `test/`, incl. `ApiTestHarness.hs:677` — would all need the
new field, which is why the design's "threaded from the wiring site" is realised
as a helper over existing fields rather than a new one.)

`CloneResult` gains a constructor. Its users are exactly two files:
`src/Seal/ISA/Ops/Repo.hs` (the type, `runSetupRepo` at :556-565,
`renderCloneResult` at :518-533) and `test/Seal/ISA/Ops/RepoSpec.hs` (:605-624
plus any exhaustive match).

---

## PR 1 — the 127 fix (stands alone)

### U1 — a remote exit 127 is the remote command's exit code, not "unreachable"

**Files**: `src/Seal/Tools/Exec/Remote.hs`, `src/Seal/Tools/Exec/Types.hs`
(`exitCodeOf`), `src/Seal/Tools/Exec/FileExplorer.hs` (the five guarded sites +
`remoteResolveHome`), `src/Seal/Session/Workdir.hs` (the mkdir arm),
`test/Seal/Tools/Exec/RemoteSpec.hs`, `test/Seal/Tools/Exec/FileExplorerSpec.hs`,
`test/Seal/Config/WorkdirSpec.hs`

**RED**: rewrite `RemoteSpec.hs:244` to assert the *correct* behaviour and watch
it fail on the current tree:

```haskell
it "exit 127 (remote command's own exit code) → Right with formatted output" $ do
  res <- runRealSh 127 "" "sh: gh: command not found"
  case res of
    Right out -> do
      out `shouldSatisfy` ("[exit code: 127]" `T.isInfixOf`)
      out `shouldSatisfy` ("command not found" `T.isInfixOf`)
    Left e -> expectationFailure ("a remote command's 127 must not be unreachable: " <> show e)
```

Also update the comment block at `RemoteSpec.hs:194-208` (it documents the old
rule) and `logRemoteResult`'s "(launch fail, exit 255, exit 127)" at
`Remote.hs:516`.

**GREEN**: delete the `ExitFailure 127` arm at `Remote.hs:305-307` so 127 falls
through to `ExitFailure n → Right (formatExitResult n out err)` — what
`runShell = runFixedArgv False` already does (Local.hs:90-91).

**Do not touch** `runRealBytes` / `runRealStream` (Remote.hs:350-356, 403-410):
the design scopes this to `runReal` only.

### U1 has a wider blast radius — it must cover every `runRemoteShell` caller

`runRemoteShell` has **21 `src/` callers**, and at least seven consume `Right out`
as *content*, not as an exit annotation. Deleting the 127 arm hands them a
stripped `[exit code: 127]` line where they used to get `Left`:

| caller | what a 127 now becomes | verdict |
|---|---|---|
| `FileExplorer.hs:554,589,649,737,906` | the annotation is parsed as file names / paths | **must guard** |
| `FileExplorer.hs:714` (`remoteResolveHome`) | **caches `[exit code: 127]` as `$HOME`** — a wrong answer that persists | **must guard** |
| `Session/Workdir.hs:181-187` (`ensureRemoteSessionWorkdir`) | `Right remoteWd` — the session proceeds believing the workdir exists | **must guard** |

**U1's shape changes: it adds ONE shared helper, not seven patches.**

```haskell
-- in Seal.Tools.Exec.Types (beside formatExitResult):
-- the exit code formatExitResult annotates, read back out of the text.
exitCodeOf :: Text -> Maybe Int     -- "[exit code: N]" → Just N
```

Every one of those seven sites gets `Right out | exitCodeOf out == Just 127 →
Left …` (FileExplorer: `FeExec "command not found on the machine"`;
Workdir: `WdRemoteMkdirFailed`). U1's Files list therefore also names
**`src/Seal/Tools/Exec/FileExplorer.hs`** and
**`test/Seal/Tools/Exec/FileExplorerSpec.hs`**, and its RED includes one case
per guarded site. The two callers that genuinely tolerate a 127 stay as they are:
`uioProcessKill` (UntrustedIO.hs:1567-1569, `const (Right ())`) and
`tryCodegraphInit`'s `command -v` gate (Repo.hs:601-604).

The design's §8.1 is corrected to match (it said "one caller").

**DoD**: `make check` green; the rewritten `RemoteSpec` case fails before the
change and passes after; 255 still classified; a spawn `IOError` still
`ExecRemoteUnreachable`.

---

## PR 2 — the catalog, the probe, the message, the state

### U2 — `Seal.Tools.Inventory`: the closed catalog (pure)

**Files**: `src/Seal/Tools/Inventory.hs` (new),
`test/Seal/Tools/InventorySpec.hs` (new), `seal-harness.cabal` (one line each),
`test/Main.hs` (one line)

**RED** (`InventorySpec`):
- `requiredTools` with no Signal channel ⇒ `signal-cli` absent from the list;
  with no repo ⇒ `gh` absent; a deploy-key repo ⇒ `git` + `ssh` + `ssh-add`
  present and `gh` absent; a `CredPat` repo ⇒ `gh` present.
- **no optional tool is in the list in v1.** `requiredTools` never emits
  `codegraph` / `agent-browser`: there is no configuration fact that says
  "code-graph is in use" or "browser automation is in use" at a machine-probe
  call site (codegraph detection is per-session-workdir, TurnEngine.hs:2005;
  agent-browser is an always-registered opcode). The design's rule is "an
  optional tool is listed *only when* its feature is in use" — listing none
  satisfies it. `tnOptional` stays on the type so a future fact source can list
  them; the two `ToolId`s stay in the catalog for `toolCommand`/`toolCapability`.
  **This is a declared v1 limitation** (design §3, §14), not an oversight.
- every `ToolNeed` carries a non-empty `tnScopes`.
- **`needsFor`**: a remote machine keeps only `ScopeWorkspace` tools —
  `age`, `docker`, `signal-cli`, `tmux`, `ssh-keygen`, `rsync` all absent from
  `tokyo`'s list; `git` and `ssh` (both-scope) **are** in it; `local` keeps
  everything and lists a both-scope tool **once**.
- `toolCommand` is total and non-empty for every `ToolId`; `toolCapability` likewise.

**GREEN**: `ToolId` (17 constructors, `Enum`/`Bounded`), `ToolScope`,
`ToolNeed` (strict fields, `deriving stock (Eq, Show)`), `InstallFacts` (strict,
deriving — **five fields only**: `ifRepoCreds`, `ifRemoteMachine`,
`ifSignalChannel`, `ifVaultKeyType`, `ifWebSearchDocker`; no optional-tool
flags in v1),
`requiredTools :: InstallFacts -> [ToolNeed]`,
`needsFor :: MachineTarget -> [ToolNeed] -> [ToolNeed]`, `toolCommand`,
`toolCapability`. No IO.

### U3 — `probeCommandFor`, `parseToolProbe`, `probeTools` (the probe)

**Files**: `src/Seal/Tools/ToolProbe.hs` (new),
`test/Seal/Tools/ToolProbeSpec.hs` (new), `seal-harness.cabal`, `test/Main.hs`

**RED**:
- `probeCommandFor :: [ToolId] -> Either Text ShellCommand` returns `Right` for
  any catalog input; the text contains only `command -v` / `-x` and catalog
  command names; an empty need list yields a command that asks nothing.
- `parseToolProbe :: Text -> [ToolId] -> [ToolStatus]`: reachable
  (`git=/usr/bin/git`), absent with a find (`gh=` + `found:gh=/usr/local/bin/gh`
  → `ToolMissingOnPath` with `tsFoundAt`), absent without one (`ToolMissing`),
  an unknown line ignored, **empty output ⇒ every tool `ToolUnknown`**, never
  `ToolMissing`.
- `probeTools` with a **fake runner** (`tprRun = \_ -> pure (Right ...)`): after
  parsing, every non-`ToolOk` row has `tsMessage` naming the machine it was given
  (and for `ToolUnknown` the fixed line *"Could not be read."*, not
  `renderMissingTool`), and every row has `tsCheckedAt == tpCheckedAt`.
- `probeTools` with a runner that returns `Left` ⇒ `tpUnreachable = Just …`,
  every tool `ToolUnknown`, no `ToolMissing`.

**GREEN**: `ToolState`, `ToolStatus` (strict, `tsCheckedAt`), `ToolProbe` (strict,
`tpMachine :: MachineName`), `UnreachableReason` mapping (reuse
`Seal.Tools.Exec.Machine`'s nullary type; unmapped → `UrProbeFailed`),
`ToolProbeRunner { tprRun :: ShellCommand -> IO (Either Text Text) }`,
`probeCommandFor`, `parseToolProbe`, `probeTools`.

**DoD**: the probe never composes a sentence in the parser; `probeCommandFor`
returns `Either` (no partial `error`).

### U4 — `Seal.Tools.Missing`: the one renderer

**Files**: `src/Seal/Tools/Missing.hs` (new),
`test/Seal/Tools/MissingSpec.hs` (new), `seal-harness.cabal`, `test/Main.hs`

**RED** — the two exact sentences, as frozen strings:
- present elsewhere: `` `gh` is not on tokyo's PATH. Seal found it at
  /usr/local/bin/gh but cannot reach it from the shell it uses. `` + capability +
  fix (add the directory to the PATH a non-interactive SSH session gets).
- not installed: `` `gh` is not installed on tokyo. `` + capability + fix
  (install the tool).
- the `local` variant (`mtMachine = Nothing`) reads **"this machine"**.
- each sentence carries all four parts (tool, machine, capability, fix).

**GREEN**: `MissingTool` (strict, `deriving stock (Eq, Show)`,
`mtMachine :: Maybe MachineName`), `renderMissingTool`.

### U5 — `Seal.Tools.State`: the recorded result

**Files**: `src/Seal/Tools/State.hs` (new), `test/Seal/Tools/StateSpec.hs` (new),
`seal-harness.cabal`, `test/Main.hs`, `src/Seal/Config/Paths.hs`
(`toolChecksPath`)

**RED**:
- `recordToolCheck` for one machine does not disturb another's;
  `readToolChecks` round-trips; a corrupt file reads as empty; the file is
  **0600** (assert the mode, not the umask); `tpCheckedAt` updates;
  `tpUnreachable` round-trips.
- **`recordToolFact`** (the per-tool merge): a one-tool fact for `gh` updates
  `gh` in a machine that already has a 5-tool result and leaves the other four
  **with their `tsCheckedAt` preserved**; the machine's `tpCheckedAt` becomes the
  newest of its tools'; a fact for a tool with no entry adds it.
- `toolFactFromRecorded :: Value -> Maybe (ToolId, ToolStatus)` reads
  `missing_tool` out of `orRecorded`; an `orRecorded` without it yields `Nothing`;
  a tool name outside the catalog yields `Nothing` (validation).

**GREEN**: `toolChecksPath`, `recordToolCheck`, `recordToolFact`,
`readToolChecks`, `toolFactFromRecorded`, the JSON codec.

**DoD**: file mode is set explicitly (`setFileMode`), not inherited.

---

## PR 3 — the routes, the health check, and §8.2/§8.3

### U6 — `ConnectionTest` carries the probe; `handleMachineTest` wires it

**Files**: `src/Seal/Tools/Exec/MachineProbe.hs`, `src/Seal/Gateway/API.hs`,
`test/Seal/Tools/Exec/MachineProbeSpec.hs`

**RED**: with a fake runner answering `os=Linux\n` + a tools section,
`probeMachineConnection` returns `ctTools = Just …`; an unreachable machine
returns `ctTools = Nothing` and the existing `ctFailure`. All four
`ConnectionTest` constructions carry the new field (compile-time).

**GREEN**: `probeCommandFor` replaces the `probeCommand` CAF;
`probeMachineConnection :: RemoteRunner -> SshConfig -> MachineName -> [ToolNeed]
-> IO ConnectionTest`; the two payloads at API.hs:2905-2913, 2925-2932 carry
`"tools"`; `recordToolCheck` runs right after `recordDiscoveredOs` (API.hs:2925),
for a saved machine only.

### U7 — the two `/api/machines/:name/tools` routes

**Files**: `src/Seal/Gateway/API.hs`,
**`src-gateway-types/Seal/Gateway/Types/Route.hs`** (the two `SealRoute`
constructors — this is where the route type lives, NOT `OpenApi.hs`; three
edits: the data decl, the `routeMeta` arm, the `allRoutes` entry),
**`src/Seal/Gateway/DispatchRoutes.hs`** (the hand-maintained `dispatchApi`
mirror — one arm each), `src/Seal/Gateway/OpenApi.hs` (exhaustive match on
`SealRoute` if it needs one),
**`test/Seal/Gateway/ApiRouteSpec.hs`** (`expectedRouteCount = 96` → 98),
**`test/Seal/Gateway/DispatchRoutesSpec.hs`** (the mirror cross-check),
`test/Seal/Gateway/MachineToolsApiSpec.hs` (new), `seal-harness.cabal`, `test/Main.hs`

**RED**:
- `POST .../tools` for `local` → 200 with a fake runner; for a named machine →
  200; unknown name → 404; **no body required**.
- `GET .../tools` returns the record and **runs nothing** (a runner that would
  fail the test if called); an unchecked machine → `null`.
- neither mutates `machines.toml`; `"local"` is special-cased to
  `localMachineName` before `mkMachineName` parsing (which refuses `local`).
- a second concurrent POST for the same machine → **429** with the pinned text
  (*"A tools probe is already running on tokyo."* / *"…on this machine."*). This
  sentence is design-sanctioned (rev 3, round-4 finding B1) but is **new
  user-visible copy** that the requirements' "What the user sees" does not
  list; the plan carries it, and flags it here for the operator to confirm or
  drop the ceiling.
- an unsaved machine is not recorded.

**GREEN**: `handleMachineToolsPost` / `handleMachineToolsGet`, the single-flight
ceiling (per machine slot), the OpenApi arms.

### U8 — `SETUP_REPO` says which tool, and records what it learned

**Files**: `src/Seal/ISA/Ops/Repo.hs`, `src/Seal/Core/TurnEngine.hs`,
**`src/Seal/Tools/Exec/UIOGit.hs`** (a `uioCdMachine :: UIO MachineName`
accessor on the `uioCdCloneDeps` pattern — `CloneDeps` has no machine field and
`Seal.Tools.Exec.UIO` exports no machine accessor, so this is the one new seam),
`test/Seal/ISA/Ops/RepoSpec.hs`, `test/Seal/ISA/DispatchSpec.hs`
(**existing** — the `SETUP_REPO` transcript/hook assertions live at :429-454;
there is no `test/Seal/Core/TurnEngineSpec.hs`), `test/Seal/Tools/StateSpec.hs`
(U5's, for the merge the hook calls)

**The machine name comes from `uioCdMachine`** (§8.2's text says "`gh` is not on
**tokyo's** PATH", so `CloneMissingTool` needs the name and `cloneRepoIO` has
none). `uioCdMachine = UIO $ asks (rtSession . uieMachines)` sits beside
`uioCdCloneDeps` (UIOGit.hs:64-65).

**RED**:
- a fake runner answering 127 on the `gh` branch yields `CloneMissingTool`,
  whose rendered text names `gh` and contains neither "unreachable" nor
  "connection failed".
- `runSetupRepo` returns `("", "missing_tool", True)` for `CloneMissingTool`;
  `renderCloneResult` renders it.
- `toolFactFromRecorded` on the resulting `orRecorded` gives `(TGh, ToolMissing…)`;
  the post-call hook records one fact for that machine without re-probing.

**GREEN**: `CloneMissingTool MissingTool` (needs `Eq`/`Show` from U4), the
`runSetupRepo` branch, the `renderCloneResult` branch, the TurnEngine hook call
to `recordToolFact`.

### U9 — the health check

**Files**: `src/Seal/Gateway/Health.hs`, `src/Seal/Command/Serve.hs` (:445),
`test/Seal/Gateway/HealthSpec.hs` (:33-34), `test/Seal/Gateway/SetupApiSpec.hs` (:708)

**RED**: `tools_not_checked` when `_healthSources_tools` is `Nothing` (the
reader maps an empty map to `Nothing`, so `Just Map.empty` never reaches the
check); `tools_ok` with `total`/`needed`
(only non-optional counted); `tools_missing` (**`attention`, not `failed`**)
naming tool and machine with the rendered message; optional needs excluded from
`missing[]`; `checkedAt` is the newest of the machine's tools' `tsCheckedAt`;
`overallOf` reads `attention`.

**GREEN**: `_healthSources_tools :: IO (Maybe (Map MachineName ToolProbe))` at
the three construction sites (Serve.hs:445, HealthSpec.hs:33-34,
SetupApiSpec.hs:708), `toolsCheck`.

**The existing `HealthSpec` `"ok"` fixture breaks** — `sources` (:34) would read
`tools_not_checked` → `CheckNotChecked` and the assertions at :55/:68/:69 fail.
U9 updates that fixture to a `Just` map whose every needed tool is `ToolOk`
(so `tools_ok`), and the field must be in every `HealthSources` literal.

---

## PR 4 — the frontend

### U10 — `core`: the Tools list state and the health row

**Files**: `frontend/src/core/machines/tools.ts` (new),
`frontend/src/core/machines/tools.test.ts` (new),
`frontend/src/core/health/checks.ts`, `frontend/src/core/health/summary.test.ts`
(**existing** — there is no `checks.test.ts`; `summary.test.ts` is where
`checkRows`/`createHealthChecks`/`liveRow` are tested today),
`frontend/src/core/api/machines.ts`, `frontend/src/core/api/health.ts`

**RED**: `detailFor` for the three codes with the pinned strings; `ORDER`/`LABELS`
gain `tools`; the Tools list store maps `ToolStatus` → a row (mark ✓/✗/? ,
command name, message) and has **no "Not in use" row**;
**Done #11 at the core** — the store's view model exposes the result's
`checkedAt` as a formatted **"last result" time**, and exposes it as
**"never checked"** (not a time) when the GET returned `null`; each row exposes
its own `tsCheckedAt` so a per-tool time cannot be lost.

### U11 — the views: MachineRow, Check tools, the health row link

**Files**: `frontend/src/ui/machines/MachineRow.tsx` (new),
`frontend/src/ui/machines/MachinesPage.tsx`,
`frontend/src/ui/machines/MachineEditor.tsx`,
`frontend/src/ui/machines/MachineFields.tsx`,
**`frontend/src/ui/machines/NewMachineEditor.tsx`** (the unsaved-machine copy
below),
`frontend/src/ui/health/HealthPage.tsx`, plus their tests

**The API client is U10's, not U11's** (`frontend/src/core/api/machines.ts:125`
is the single `path`/`request` helper; `testMachine` is at `:168`). U10 adds the
`tools` field to the `ConnectionTest` decoder and two new calls —
`checkMachineTools(ports, name)` (POST) and `getMachineTools(ports, name)` (GET)
— so U11's views have something to call. Design §6.1 requires the decoder change.

**RED**:
- a machine row's **Check tools** does not open the machine (the `div.lrow`
  shape, no `data-owns-clicks` needed);
- `local`'s editor has Check tools; the list renders ✓/✗/? and the rendered
  sentence on a non-ok row;
- the button reads "Checking…" and is disabled in flight; the 429 renders the
  pinned sentence (both variants); a failed check keeps the previous result;
- **nothing is disabled** with a missing tool: `Save changes` stays enabled and
  a session still starts on that machine (Done #9 — the session half is a
  backend assertion, so U7 also asserts that a machine with a recorded missing
  tool is still selectable and a session can be created on it);
- **Done #11 at the view** — the Tools list renders the *"Last result: …"*
  footer from `checked_at`; a machine never checked renders **"Not checked"**
  and no time; after a Check tools the footer updates;
- the health row's three codes and its link to Settings › Machines;
- **the unsaved machine** (`NewMachineEditor.tsx`) shows the result with the
  pinned line *"Not saved yet, so this result is not kept."* and records nothing
  — a place the control appears beyond "a machine's row", still Settings ›
  Machines and still an explicit press, flagged for the operator;
- **a probe that could not reach the machine** renders *"Seal could not reach
  ${machine}: ${why}. Nothing here says a tool is missing."* above an
  all-`unknown` list — reachable from the Check tools button (the Test
  connection path sets `ctTools = Nothing`, so this is the only path that
  carries a `tpUnreachable` probe to the browser);
- **an in-use optional tool's row** carries `data-optional`, and its `✗` does
  not make the health row `attention`;
- no `setInterval` anywhere.

**GREEN**: `MachineRow`, the `Check tools` button, the list, the health link,
`appLink` for the row link.

---

## Final verification

1. `make check` green on each PR.
2. Each unit's RED failure recorded in its commit message.
3. The two rewritten tests (`RemoteSpec:244`, and the `parseToolProbe` bullet
   that moved) fail on the pre-change tree and pass after.
4. A live run on a machine without `gh` shows the missing-tool message, not
   "unreachable" — the reproduction from the requirements.
5. Contrast measured on the shipped `styles/app.css`, both themes (the design's
   §11).

## Risks carried from the design

- The probe is a shell command on a machine the operator may not have vouched
  for — closed catalog, fixed names, `command -v`/`-x` only, one round trip.
- Folding the tools section into the OS probe must not break `parseOsProbe` —
  it looks up by key.
- Removing the 127 arm changes other opcodes' output — callers named in the
  design §8.1; `runRealBytes`/`runRealStream` untouched.
- The state file can go stale — every surface shows `checked_at`.

## Deliberately not done

Tool versions; installing anything; a Tools row in the setup wizard; a
notification outside the browser; a scheduled check; a check on opening the
health page.
