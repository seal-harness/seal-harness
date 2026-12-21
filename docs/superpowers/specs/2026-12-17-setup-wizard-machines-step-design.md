# Setup wizard — optional machine step + one-time local-execution record: design

**Requirements**: `docs/superpowers/requirements/2026-12-17-setup-wizard-machines-step-requirements.md`
(approved 2026-12-17, with the operator-directed amendment; frozen)
**Branch**: `feat/setup-machines-step` (off `main`)
**Date**: 2026-12-17
**Status**: Design — revision 5, after design review gate round 4 (Designer APPROVED, CTO APPROVED)

## Revision log — rev 4 → rev 5

Round 4: Designer and CTO APPROVED. PM returned two blockers, both from wording
in the requirements document; the operator settled both (2026-12-17, "defaults")
and the requirements were amended.

| # | Rev 4 said | Rev 5 says | Why |
|---|---|---|---|
| 1 | "the progress bar and the N of … checks wording count five" (requirements) vs 6 rows | the eyebrow keeps counting **rows** ("N of 6 checks passed"); the rail, the eyebrows and the 5-cell bar count five steps | operator decision; the number names the list the person is reading. |
| 2 | "no optional row can be `bad`" — unverified for the existing Repository row, which *is* `bad` on a failed read (`DoneStep.tsx:78`, pinned by `DoneStep.test.tsx:118`) | the **Machines** row is never `bad` (a failed read is `warn`); the Repository row keeps today's behaviour and a PRE-EXISTING issue is filed | operator decision: do not change a pinned existing behaviour in this change. |
| 3 | "PUT failure" in §3.3 | POST failure | copy |
| 4 | §5 omitted the two `SetupDeps` record literals that gain `sdRecordLocalExecution` (`Serve.hs:896`, `SetupApiSpec.hs:680`) | both listed | `-Wmissing-fields` + `-Werror` makes them hard errors |
| 5 | "the bar stays 5 cells" (it is 4 today) | `ROW_STEP` widens to `1..5`; `bar()` becomes five cells | wording |
| 6 | "so a 6 hand-written payloads" | typo fixed | copy |

## Revision log — rev 3 → rev 4

Round 3: PM, Designer, Security and CTO returned NEEDS_REVISION; Architect
errored. Every blocker re-verified against the tree.

| # | Rev 3 said | Rev 4 says | Why |
|---|---|---|---|
| 1 | one `Notice` under both rows, stub text | the `Notice` sits **directly under the risky option** and is that option's `aria-describedby`; the risky option also carries a `pill pill-warn` "Not recommended"; full text (§3.3) | DoD 6: the warning must be **on** the risky answer and carry the substance. |
| 2 | "optional rows never drive the heading", count still `list.length` | no optional row can be `bad` (worst `warn`); the count stays the row count and the test comment says so; `machines_unreadable` is `warn` | the heading can no longer read "almost ready" for an optional step; the count/bar mismatch is documented, not hidden. |
| 3 | footer row 2 contradictory; row 4 had a live escape | one table, four rows, one primary each; **Not now** disabled while adding; "form revealed again" is its own row | the table contradicted its own bullet. |
| 4 | "focus moves to the card's heading" (no such node); `local-exec-why` unplaced | the card's label is the focus target (`tabIndex={-1}`); `why` is its own `.hint` directly under the disabled option, `aria-describedby` only then | both were referenced and neither existed. |
| 5 | PUT failure as a bespoke `role="status"` | a `field-error` line with `role="alert"` under the button | a refused record is alert-strength. |
| 6 | `PUT /api/setup/local-execution` | **`POST`** `/api/setup/local-execution` | the route 409s on the second call — the one thing PUT is not; every other setup mutation is POST. |
| 7 | migration could wipe the marker | migration **skips** any `scUntrustedExec` rewrite when the marker is set, and `setAllowLocalhost` carries `local_execution_recorded` through | `Migrate.hs:548` drops the whole section; `:564` would overwrite it with `False`. |
| 8 | `personOnlyPaths` "in the middleware" | the check goes **before both hasServiceToken arms** (`AccessControl.hs:349,354`); with no access control the middleware is not installed (`Server.hs:78-79`) | an arm after them never fires. |
| 9 | round-trip asserts vault/access/gateway unchanged | also asserts `scUntrustedExec == Just (UntrustedExecFileConfig allow True)` (and `scVaultPath`/`scVaultUnlock`) | `dioptional (Toml.table …)` decodes an absent section as `Nothing` — the marker could vanish and pass. |
| 10 | IORef written "on a successful write" | the ref is written **once, after the final outcome** (rollback included) | rollback left the ref ahead of the disk. |
| 11 | `adSecurityConfig` was the only writer plumbing; no owner for the ref | `SetupDeps` gains `sdRecordLocalExecution`; `Serve.hs` owns the `IORef` and closes over it for both the reader and the writer | nothing handed the *writer* to the route; `ApiDeps` gains nothing. |
| 12 | counts 32/14 and 14/8 | `adSecurityConfig` **39 sites / 18 files**; `UntrustedExecFileConfig` **17 constructor sites / 9 files** (and `MigrateSpec` is a false positive) | verified by script. |
| 13 | §5 omitted `OpenApi.hs`'s `openApiMeta` arm and the tolerant decoder | both listed; new `SetupState` keys decode **tolerantly** (absent = default) | `openApiMeta` is total with no wildcard; 6 hand-written payloads in tests/fixtures would break. |
| 14 | §5/§6 omitted DoD 7 in-process re-read, DoD 8 negative clauses, DoD 2 reload and the optional-step StateSpec case | all four tests added | three DoD items had no test. |
| 15 | `reachedMachines` counts `mfcOs` | `queryPinnedHost → LookupFailed` means the probe ran **unpinned**: that test does not count as reached | a LookupFailed test would otherwise satisfy the gate. |

Not accepted: the suggestion to rename `reached_machines` — kept, with
`machine_count` beside it (both are counts; `readiness_models` precedent).
`setupToRepository.ts` is dropped from §5 (it stops before any "Not now").

## 0. What this design decides

- **D1 — No new machine endpoint.** `createMachinesPage` + the existing
  `/api/machines*` routes, plus one post-save test call (§2.5).
- **D2 — A server setup-step row** (`machines`, `required: false`) plus facts on
  `SetupState`: `ssMachineCount`, `ssReachedMachines`, `ssLocalExecutionRecorded`,
  `ssAllowLocalhost`, `ssHardenedBuild`.
- **D3 — The one-time choice is a marker written with the value**:
  `[untrusted_execution] allow_localhost` and `local_execution_recorded = true`,
  one `security.toml` write. Only the new route writes the marker; the route
  refuses once it is set, and boot migration never touches a recorded section.
- **D4 — Nothing is written until "Record this choice" is pressed.** Radios are
  staged in flow state.
- **D5 — `adSecurityConfig :: IO (Either Text SecurityConfig)`** over an `IORef`
  owned by `Serve.hs`, written only after the route's final outcome.
- **D6 — "A person, not the service token" is a middleware rule**
  (`personOnlyPaths`), placed ahead of the token arms.
- **D7 — "Reached"** = a machine in `mcMachines` that resolves to a selectable
  `MtSsh` target **and** has `mfcOs` recorded from a passed, **pinned** test.

## 1. Requirements walk-through

| Done when | Where |
|---|---|
| 1 add a reached machine; in Settings; chosen for a session | §3.1 form + §2.5 post-save test |
| 2 "Not now" completes; reload goes in | §3.2 `skipMachines()`; e2e reload; `StateSpec` `required_complete` true with machines Pending |
| 3 several machines; duplicate refused before sending | `newMachineProblem(form, taken)`; list reloaded on entry |
| 4 unreachable machine not stored | server refusal + `TestConnection` line |
| 5 host key shown; pin only on confirm | existing `HostKeyPrompt` |
| 6 warning on the risky answer; "only on machines" disabled until reached | §3.3 |
| 7 record → picker drops `local`; machine becomes default | §2.3, §2.4, `SetupApiSpec` in-process re-read |
| 8 after recording nothing changes it; abandoning writes nothing | the marker + 409; `flow.test` zero-request; no Settings control test |
| 9 completion row + heading never a failure | §3.5 |
| 10 five steps everywhere | §3.6 |
| 11 `make check` + human run | §4 |

## 2. Server

### 2.1 `Seal.Setup.State`

```haskell
steps = [vault, provider, repository, machines]
```

New `SetupInputs`: `siMachineCount` (registered), `siReachedMachines` (D7),
`siMachinesUnreadable`, `siLocalExecutionRecorded`, `siAllowLocalhost`,
`siHardenedBuild`. `SetupState` and `setupStateJson` gain the same six facts:
`machine_count`, `reached_machines`, `machines_unreadable`,
`local_execution_recorded`, `allow_localhost`, `hardened_build`.

The predicate is shared (state and route call the same function) in
`Seal.Config.Machines`:

```haskell
-- | Machines that can actually run now: resolve to a selectable MtSsh target,
-- and a passed, pinned Test connection recorded their OS (mfcOs). @local@ is
-- never counted.
reachedMachines :: MachinesConfig -> MachineRegistry -> [MachineName]
```

`classifyMachines` — M1/M2 count **registered** machines (as the repository step
does):

| # | Condition | Status | Code | Detail | Actions |
|---|---|---|---|---|---|
| M0 | `machines.toml` does not decode | `Blocked` | `machines_unreadable` | "Seal could not read its list of machines. Fix it in a terminal: edit ~/.seal/machines.toml. Optional: press Not now to finish setup." | `[recheck]` |
| M1 | `siMachineCount > 0` | `Ready` | `machines_set_up` | "Set up." | `[]` |
| M2 | none | `Pending` | `no_machines` | "Optional: add a remote machine for sessions to run on. You can do this later in Settings." | `[configure]` |

`stRequired = False`, so `ssRequiredComplete` is unchanged. A hardened build
with no machine is a legitimate finished state.

### 2.2 The record

```haskell
data UntrustedExecFileConfig = UntrustedExecFileConfig
  { uefcAllowLocalhost         :: Bool
  , uefcLocalExecutionRecorded :: Bool
  } deriving stock (Eq, Show)
```

Codec: `allow_localhost` stays the required `Toml.bool`; the marker is
`fromMaybe False <$> Toml.dioptional (Toml.bool "local_execution_recorded")` so
an existing hand-written section still decodes (`False`).

**The one writer** `updateAllowLocalhostSection` (`Seal.Config.Security`), the
`updateVaultKeySection` shape: pure callback `SecurityConfig -> Either e Bool`,
inside `securityWriteLock`; re-decode and assert **`scUntrustedExec == Just
(UntrustedExecFileConfig allow True)`** plus vault / access_control / gateway
unchanged (and `scVaultPath`, `scVaultUnlock`). Refusals in order: `Recorded`
(marker set) → `NoReachedMachine` (`allow == False`, `reachedMachines == []`) →
write.

**Migration must not undo a record** (`Seal.Config.Migrate`): `stripRetiredSection`
and the `saveSecurityConfig … (sec { scUntrustedExec = … })` branch skip the
rewrite entirely when the decoded config already has
`uefcLocalExecutionRecorded == True`; and `setAllowLocalhost` keeps an existing
`local_execution_recorded` key when it rebuilds the table — it sets one key,
not the table.

### 2.3 The route: `POST /api/setup/local-execution`

Body `{"allow_localhost": bool}` (required).

| Case | Status | Code |
|---|---|---|
| written | 200 | — (`{allow_localhost, local_execution_recorded: true, default_machine}`) |
| already recorded | 409 | `setup_recorded` (hint: "change allow_localhost in ~/.seal/security.toml and restart seal serve") |
| `allow: false`, nothing reached | 422 | `no_working_machine` |
| hardened build + `allow: true` | 422 | `hardened_build` |
| body invalid | 400 | `bad_request` |
| service token, not a person | 403 | `forbidden` (D6) |
| unreadable / write failed | 500 | `internal`, fixed sentence (no path); the error text goes to the log |

Three codes join `ApiErrorCode`, `apiErrorCodeText`, `allApiErrorCodes` and
`test/golden/gateway/error-codes.json` (21 → 24).

Handler: load `machines.toml` → `reachedMachines` → `sdRecordLocalExecution`
(§2.7: the writer, which does the check and the write atomically) → **re-read**
and if `allow == False` and nothing is reached any more (a concurrent delete),
restore the previous `UntrustedExecFileConfig` and answer 422. The residual is
stated: `machinesWriteLock` and `securityWriteLock` are distinct and not nested,
so this narrows the window; closing it is a lock-order change — PRE-EXISTING #471.

### 2.4 Default promotion

If `allow == False` and `mcDefault == Nothing`, set `mcDefault` to the
lowest-named reached machine (one `saveMachinesConfig` after the security
write). If that write fails the 200 body says `default_machine: null` with
`default_error: true`, and the page shows the `partial` state. Then
`broadcastMachinesChanged (adBroker deps)`.

### 2.5 A machine added in the wizard is tested after it is saved

`POST /api/machines` writes `mfcOs = Nothing` (`API.hs:2429`); the test records
it only for a saved machine (`unless unsaved`, `API.hs:2925`). The wizard's add:

1. `POST /api/machines/:name/test` with the unsaved body (the form's existing
   gate, and the host-key prompt);
2. `POST /api/machines` (create);
3. `POST /api/machines/:name/test` with **no body** — tests the stored row and
   records `mfcOs`.

A machine is only counted "reached" when step 3 records an OS **and** the host
was pinned (a `LookupFailed` probe does not count, §2.1). If step 3 fails the
machine stays saved and the page says "Added, but Seal could not reach it
again"; nothing is rolled back. Settings' own Add flow is untouched.

### 2.6 D6 — the person-only rule

`Seal.Gateway.AccessControl`: `personOnlyPaths = [["api","setup","local-execution"]]`
(any non-GET `api/setup/*` in future inherits it), checked **before** both
`hasServiceToken` arms (`:349`, `:354`), returning a new `AuthPersonOnly` →
403 `forbidden`. With no access control the middleware is not installed
(`Server.hs:78-79`) and the route is open, as every setup route is.

### 2.7 `adSecurityConfig` and the ref's owner

`SetupDeps` gains one field:

```haskell
  , sdRecordLocalExecution :: Bool -> IO (Either SetupRecordError Bool)
    -- ^ The only writer: §2.2's update + the reached check, atomically.
```

`Serve.hs` owns the `IORef (Either Text SecurityConfig)` seeded with the boot
`secCfg`; `adSecurityConfig = readIORef` and `sdRecordLocalExecution` writes it
**once, after the route's final outcome** (including the rollback branch).
`stubSetupDeps` supplies a failing stub, so no test literal changes for it.
The 39 `adSecurityConfig = …` sites (18 files) become `pure (Right …)`.
**Fail-closed on `Left`**: at every site, `Left` behaves as the boot refusal
(registry unresolved; `allowLocalhostFromSecurity` → `False`), never the
permissive default.

### 2.8 `GET /api/setup`

Adds the six keys of §2.1; `siHardenedBuild` from one CPP helper
(`Seal.Gateway.Setup.Build`, added to `exposed-modules` unconditionally).

### 2.9 The route's six tables

`Types/Route.hs` (constructor, `routeMeta`, `allRoutes`), `DispatchRoutes.hs`
(row in `case` order), `API.hs` (`dispatchApi`), `OpenApi.hs`'s `openApiMeta`
(total, no wildcard), `expectedRouteCount` (96 → 97), the code golden (→ 24).

## 3. Frontend

### 3.1 The page

`frontend/src/ui/setup/MachineStep.tsx`: `Heading eyebrow="Step 5 of 5"
progress={progress(5, failed)} title="Add a machine"`, then the
local-execution card (§3.3), the added-machines list, the new-machine form.
The form imports `MachineFields`, `SshAuthentication`, `TestConnection`,
`HostKeyPrompt`, `PassphrasePrompt` unchanged; the test-gating state moves to
`frontend/src/ui/machines/useAddMachineForm.ts` (new), shared with
`NewMachineEditor.tsx` (parity test, §6).

### 3.2 Flow and state

`SetupPage` + `'machines'`; `KNOWN_STEPS` + `'machines'`; `finish()` →
`'repository'`; repository's `toDone`/`skipRepo` → `'machines'`;
`skipMachines()` → `'done'`; `toMachines()` from `DoneStep`'s `Fix this`;
`reopenForKey()` returns to `'machines'` too (`flow.ts:301-309`).
New: `localChoice`, `localBusy`, `localFailure`, `localPartial`.
`setLocalAllowed(allow)` → `POST`, then `reload()` + `list.reload()`.
The list is built on entering the step and `list.reload()` is awaited before
the first `newMachineProblem` check. `createMachineWriter(ports)` is the
creation half of `createMachinesPage` (no `createSelection`).

`core/api/setup.ts` decodes the six new keys **tolerantly** (`v === true`, `num
default 0`), so the six hand-written payloads in tests and visual fixtures keep working.

### 3.3 The local-execution card

```
<span className="field-label" id="local-exec-label" tabIndex={-1}>Where may sessions run commands?</span>
<div role="radiogroup" aria-labelledby="local-exec-label" className="col">
  <label className="option"> (·) On this machine, and on the machines you add   [pill pill-warn Not recommended]
      <input aria-describedby="local-exec-warn" …/>
  </label>
  <Notice title="Running commands on this machine is not isolated">
    Commands run beside Seal itself, with your files and your keys: a mistake
    reaches this machine. A separate machine is a real boundary. Pick this only
    if you have no other machine to use.
  </Notice>
  <label className="option"> ( ) Only on the machines you add
      <input aria-describedby="local-exec-why" …/>
  </label>
  <span className="hint" id="local-exec-why">…</span>          -- only while the option is disabled
  <div className="row-12"><button className="btn">Record this choice</button> …</div>
</div>
```

- The `Notice` is **always** shown, directly under the risky option, and is that
  option's description; the option also carries the "Not recommended" pill.
- **Record this choice** is a plain `.btn` (the footer owns the single primary),
  enabled when `choice !== null && !recorded && !busy`. `choice === false` cannot
  occur at `reached == 0` (the option is disabled there).
- POST failure: a `field-error` line with `role="alert"` under the button; the
  staged choice is kept; a 409 flips the card to the recorded state.

| State | Card |
|---|---|
| not recorded, `reached == 0` | risky option live; "only on machines" disabled + `why` = "Add a machine and test it first: with local execution off, sessions can only run on a machine Seal has reached." |
| not recorded, `reached > 0` | both live; no `why` |
| recording | rows + button disabled, "Recording…" |
| recorded | rows become static text (inputs removed); label becomes "Where sessions run commands" and takes focus |
| recorded + partial (no default) | a line: "Recorded. No machine is the default yet: choose one in Settings, Machines." |
| hardened build | only the "only on machines" line, static, plus "This build has no local executor." Record is present and enabled when reached > 0 (it records `allow: false`) |
| reload in flight | last values kept; button disabled |

Long text wraps; narrow width uses `.option.is-slim`; added-list rows use `.clip`
on the name and `.wrap` on `host · user`. Light/dark: existing tokens only.

### 3.4 The footer — one table

| State | Buttons |
|---|---|
| form visible, nothing added | **Add machine** (primary; disabled on `problem \|\| mustTest`, reason described) · **Not now** |
| form hidden (after an add) | **Continue** (primary) · **Add another machine** · **Not now** |
| form revealed again (after "Add another machine") | **Add machine** (primary) · **Continue** · **Not now** |
| adding | Add machine "Adding…" (primary styling, disabled) · **Not now** disabled |

After an add the form clears and hides; the machine shows in the list with a
`pill` "Added"; **Add another machine** reveals a fresh form. The added list
feeds `taken`.

### 3.5 `DoneStep`

- `machineRow`: `machine_count > 0` → `ok` "N machines set up." /
  "1 machine set up."; `machines_unreadable` → `warn` (never `bad`) with
  `Fix this`; otherwise `none` "None yet. You can add one in Settings,
  Machines.", `Fix this`.
- The local-execution line is appended in the row's `.grow` cell in every
  state: "Commands may run on this machine and the machines you add." /
  "Commands run only on the machines you add." / (not recorded) "Local
  execution is still allowed (not recorded)."
- **The Machines row is never `bad`** — a failed read is `warn` — so the new
  optional step can never make the heading read "almost ready". The existing
  Repository row is left as today (`repoRow` returns `bad` on a failed read,
  `DoneStep.tsx:78`, pinned by `DoneStep.test.tsx:118`): a PRE-EXISTING
  inconsistency, filed as its own issue (#470) and not changed here.
- The "N of M checks passed" eyebrow keeps counting **rows** (6 rows:
  `DoneStep.test.tsx:56` → "3 of 6 checks passed") — operator decision, the
  number names the list the person reads. `ROW_STEP`'s union widens to `1..5`
  (`Machines: 5`) and `bar()` becomes five cells.
- `allOk` is unchanged in shape; `warn` rows only downgrade the eyebrow.

### 3.6 Rail, eyebrows, back links

`rail.ts` `STEPS` + `{ id: 'machines', title: 'Add a machine', todo: 'Optional' }`;
eyebrows `Step 1 of 5` … `Step 4 of 5` + new `Step 5 of 5`; `SetupGate.tsx`
`done.machines`, `case 'machines'`, `back()` `machines → flow.toMachines`.
`core/setup/report.ts` unchanged (only vault/connect render a report).

## 4. Work units

| WU | Scope | Tests |
|---|---|---|
| WU-1 | `reachedMachines`; `classifyMachines`; 6 new `SetupInputs`/`SetupState` keys; `GET /api/setup` JSON; `Setup.Build` | `StateSpec` (M0–M2, registered vs reached, `required_complete` true with machines Pending, hardened); `Config.MachinesSpec`; `SetupApiSpec` (the keys) |
| WU-2a | `UntrustedExecFileConfig` 2-field + codec; `updateAllowLocalhostSection`; Migrate guard + `setAllowLocalhost`; 17 constructor sites | `SecuritySpec` (marker, refusals, round-trip incl. `scUntrustedExec == Just …True`, old doc → `False`); `MigrateSpec` (marker survives) |
| WU-2b | `adSecurityConfig :: IO (Either Text …)`; `sdRecordLocalExecution` + the ref in `Serve.hs`; 39 `adSecurityConfig =` literals | fail-closed tests (registry; `allowLocalhost` → `False`) |
| WU-2c | `POST /api/setup/local-execution`: the six route tables, 3 codes + golden, `personOnlyPaths` | `SetupApiSpec` 200/400/403 (both modes)/409 (file unchanged)/422/422/500 (no path); `AccessControlSpec`; `ApiRouteSpec`/`DispatchRoutesSpec`/`OpenApiSpec`/`ApiErrorSpec`; **in-process** `GET /api/machines` drops `local` after the write |
| WU-3 | default promotion + re-read/restore | no default + one reached + `allow:false` → `mcDefault` set; delete-between → 422 + restored |
| WU-4 | flow + api: `SetupPage`, `KNOWN_STEPS`, `localChoice`, `setLocalAllowed`, tolerant decoder, `reopenForKey` | `flow.test.ts` incl. **zero requests when leaving without Record** |
| WU-5a | `createMachineWriter` + `useAddMachineForm`; `NewMachineEditor` on it | `MachineEditor.test.tsx` parity |
| WU-5b | `MachineStep.tsx`, rail/eyebrows, `SetupGate`, `DoneStep` (row, optional-never-bad) | §6 component tests |
| WU-6 | e2e + visual | §6 |
| WU-7 | docs + PR | `make check`; human run |

Order: 1 → 2a → 2b → 2c → 3; **4 after 2c** (it calls the route) → 5a → 5b →
6; 7 last.

## 5. Files and tests this breaks

| File | Break | Fix |
|---|---|---|
| `frontend/src/ui/setup/rail.test.ts` | 4-cell `progress()` | 5 |
| `frontend/src/ui/setup/SetupGate.test.tsx` | `done`, `back()`, payload | + `machines`, tolerant keys |
| `frontend/src/core/setup/flow.test.ts` | `finish()`, `toDone()`, `reopenForKey` | repository → machines → done |
| `frontend/src/ui/setup/DoneStep.test.tsx` | rows, `'3 of 5 checks passed'` (:56), payload | 6 rows, Machines row |
| `frontend/src/ui/setup/buttons.test.tsx`, `frontend/e2e/visual/fixtures.ts:46,242` | payload literals | tolerant decoder (no edit) or add keys |
| `frontend/src/core/api/setup.ts` | new keys | tolerant decoder |
| `test/Seal/Setup/StateSpec.hs` | step count 3 | 4 + new cases |
| `test/Seal/Gateway/SetupApiSpec.hs` | JSON shape | 6 keys, route cases |
| `test/Seal/Gateway/{ApiRouteSpec,ApiErrorSpec}.hs` | 96 routes, 21 codes | 97, 24 |
| `src-gateway-types/…/Route.hs`, `src/Seal/Gateway/DispatchRoutes.hs`, `src/Seal/Gateway/OpenApi.hs` (`openApiMeta`), `DispatchRoutesSpec.hs` | a route missing | the new route in all |
| `UntrustedExecFileConfig` — **17 constructor sites / 9 files**: `Security.hs:462` (codec), `Migrate.hs:564`, `SecuritySpec.hs:139,149,184,288,293,433`, `WorkdirSpec.hs:274,415`, `TemplatesSpec.hs:372`, `ApiTestHarness.hs:887`, `ApiMachinesSpec.hs:297`, `ExecCacheSpec.hs:110,234`, `MachineRoutingSpec.hs:84,89` | 2-field record | second field |
| `adSecurityConfig = …` — **39 sites / 18 files** (`Serve.hs:910` + 38 in `test/`; `ApiTestHarness.hs:700` is `= secCfg`); 15 use sites in `API.hs` | type | `pure (Right …)` |
| `frontend/src/ui/machines/MachineEditor.test.tsx` | `NewMachineEditor` rewritten | parity test |
| `SetupDeps` record literals that must gain `sdRecordLocalExecution`: `src/Seal/Command/Serve.hs:896`, `test/Seal/Gateway/SetupApiSpec.hs:680` (`stubSetupDeps` covers the rest) | `-Wmissing-fields` + `-Werror` | add the field |
| `frontend/src/ui/setup/DoneStep.tsx:78` (`repoRow` failed read → `bad`) and `DoneStep.test.tsx:118` | **unchanged** on purpose | PRE-EXISTING issue filed, not changed here |
| e2e walkers pressing "Not now": `fixtures.ts:86`, `01-setup`, `09-lifecycle`, `22-composer-restart`, `29-session-mark`, `34-live-without-reloading`, `42-setup-repository`, `visual/scene-list.ts:207` | one more "Not now" | press it on the machine page |

## 6. Testing plan

**Server** — `StateSpec`: M0–M2; `siReachedMachines` excludes `local`, excludes a
machine without `mfcOs`, excludes a `LookupFailed` test; `siMachineCount` counts
registered; `required_complete` stays true with `machines` Pending; hardened.
`Config.MachinesSpec`: `reachedMachines`. `SecuritySpec`: the writer — marker,
both refusals, round-trip incl. `scUntrustedExec`, old document → `False`.
`MigrateSpec`: a recorded section survives migration. `SetupApiSpec`: `GET`
keys; the `POST` cases (200 / 400 / 403 service token in **both** modes / 409
with the file byte-unchanged / 422 no reached machine / 422 hardened / 500 with
no path in the body); **in-process** `GET /api/machines` stops listing `local`
after the write. `AccessControlSpec`: `personOnlyPaths`. `ApiRouteSpec` /
`DispatchRoutesSpec` / `OpenApiSpec` / `ApiErrorSpec`: route + codes. Fail-closed
tests for `adSecurityConfig`'s `Left`.

**Frontend** — `flow.test.ts`: navigation; staged choice; `POST` 200/409;
**leaving the wizard without Record sends zero requests**; `reopenForKey`
return page. `MachineStep.test.tsx`: the footer table's four states; `problem ||
mustTest`; "only on machines" disabled + sentence at `reached == 0`; the
`Notice` present unpicked with its title and text; the "Not recommended" pill;
Record enabled on either answer; recorded → static + focus; hardened; added
list + **Add another machine**; **duplicate name refused before sending** (DoD
3); **unreachable machine not stored** (DoD 4); **cancelling the host-key
prompt adds nothing** (DoD 5); vault-closed → Reopen; partial default line.
`DoneStep.test.tsx`: row states, local sentence, an optional row is never `bad`,
`'3 of 6 checks passed'`. `rail.test.ts`, `SetupGate.test.tsx`.
`MachineEditor.test.tsx` parity; a `MachinesPage` assertion that it has **no**
local-execution control (DoD 8). In-browser narrow-width test.

**e2e** — `43-setup-machines.spec.ts` (own file): walk to step 5; "Step 5 of 5";
the `Notice`; "only on machines" disabled at 0 reached; "Not now" → done row
"None yet"; **reload goes straight into the app**; after finish `POST
/api/setup/local-execution` → 409 and `security.toml` unchanged; a
service-token request → 403. The real add-against-sshd path is the human run
(harness sshd fixture covers the post-save test server-side).

**Visual** — `Onb*`, `OnbDone`, `SetSetupCheck` re-approved; one new scene.

## 7. Residuals, stated

1. The delete / security-write race is narrowed by the re-read and restore, not
   closed (PRE-EXISTING #NNN: the lock order).
2. A hand edit of `security.toml` still needs a restart (D5).
3. Migration writes `allow_localhost` at boot (idempotent) but skips a recorded
   section.
4. A hardened build may finish setup with no machine; the page says so.
5. `queryPinnedHost → LookupFailed` is treated as **not reached**; a host whose
   pin state cannot be read therefore cannot satisfy the gate.
