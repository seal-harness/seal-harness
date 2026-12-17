# Active Plan — Setup wizard machine step + one-time local-execution record

<!-- requirements: docs/superpowers/requirements/2026-12-17-setup-wizard-machines-step-requirements.md (frozen, operator-approved) -->
<!-- design: docs/superpowers/specs/2026-12-17-setup-wizard-machines-step-design.md (rev 5, design gate PASSED 5/5) -->
<!-- plan: docs/superpowers/plans/2026-12-17-setup-wizard-machines-step-plan.md (rev 4, plan gate PASSED 3/3) -->
<!-- branch: feat/setup-machines-step -->
<!-- status: in-progress -->
<!-- approved: 2026-12-17 (operator: executed via orchestrated execution) -->

## Canonical documents
- Requirements (frozen): `docs/superpowers/requirements/2026-12-17-setup-wizard-machines-step-requirements.md`
- Design: `docs/superpowers/specs/2026-12-17-setup-wizard-machines-step-design.md`
- Plan: `docs/superpowers/plans/2026-12-17-setup-wizard-machines-step-plan.md`

## Order
`WU-0 → WU-1 → WU-2a → WU-2b → WU-2c → WU-3 → WU-4 → WU-5 → WU-6 → WU-7`

# Implementation plan — optional machine step + one-time local-execution record

<!-- design: docs/superpowers/specs/2026-12-17-setup-wizard-machines-step-design.md (rev 5) -->
<!-- requirements: docs/superpowers/requirements/2026-12-17-setup-wizard-machines-step-requirements.md (frozen, operator-approved 2026-12-17) -->
<!-- branch: feat/setup-machines-step -->
<!-- drafted: 2026-12-17 -->

## Gate status

**Design review gate: PASSED 2026-12-17** on design rev 5 (Designer, CTO, PM,
Security, Architect all APPROVED after four rounds; revs 1–4 returned
NEEDS_REVISION and drove the revisions recorded in the design's revision logs).

Plan review gate: **round 3** — Completeness PASS, Scope & Alignment PASS,
Feasibility FAIL on one ordering error (WU-1 reads `uefcLocalExecutionRecorded`,
a field WU-2a introduces). Fixed in rev 4 by moving the codec change first; the
plan is otherwise unchanged from the round-3-approved text.

## Plan review gate log — rev 3 → rev 4

| # | Round-3 finding | Rev 4 change |
|---|---|---|
| 1 | WU-1 emits `local_execution_recorded` from `scUntrustedExec`, but `uefcLocalExecutionRecorded` + its codec land in WU-2a → WU-1's test cannot go green | **WU-0** (new): the `UntrustedExecFileConfig` field + codec + its 17 sites. Order is now `WU-0 → WU-1 → WU-2a(writer + migrate) → 2b → 2c → 3 → 4 → 5 → 6 → 7` |
| 2 | `SetupApiSpec.hs` has no `{-# LANGUAGE CPP #-}` for WU-2c's guarded assertion | stated in WU-2c |
| 3 | WU-2c's GREEN handler already calls the promotion WU-3 formalises | noted: the promotion lives in one place, WU-3 is its tests + the re-read/restore |
| 4 | `reachedMachines`'s `LookupFailed` branch left undecided | decided: `mfcOs` is the sole fact, and that is right — `probeMachineConnection` runs the probe on `LookupFailed` too (`MachineProbe.hs:178`), so an OS is recorded only after a command answered on the machine. `MachinesSpec` gets that case; the design's residual 5 is corrected |
| 5 | table rows 5, 9, 11 thin | row 5 cites the human run for the positive pin path; row 9 cites `StateSpec` too; row 11 says `make check` **and** `make hardened` (CI does not run the hardened build) |
| 6 | WU-1 numbered two steps "6" | fixed |



## Plan review gate log — rev 2 → rev 3

| # | Round-2 finding | Rev 3 change |
|---|---|---|
| 1 | `44-setup-machine-added.spec.ts` assumed a reachable sshd; there is none (`15-machines.spec.ts:32-33`) | the spec creates the machine over `POST /api/machines` (as `15-machines.spec.ts` does — the server does not require a test; only the UI's Add gates on it), then asserts `GET /api/machines` lists it, the new-session picker offers it, and a reload goes straight into the app. The *form's* add path stays the human run (WU-7) — stated, not implied |
| 2 | `BuildSpec` asserted `hardenBuild is False` unconditionally, red under `-f remote-only-untrusted` (the test suite gets `-DREMOTE_ONLY_UNTRUSTED` too, `seal-harness.cabal:491-492`) | `BuildSpec` is CPP-guarded: `False` in the default build, `True` in the hardened one; plus the behavioural hardened assertion — `POST /api/setup/local-execution {allow_localhost: true}` → 422 `hardened_build` — in `SetupApiSpec`, CPP-guarded the same way |
| 3 | the UI never verifies the server's own refusals | WU-4 `flow.test`: a 422 `no_working_machine`, a 422 `hardened_build` and a 500 each record `localFailure` with the server's code; WU-5 renders that sentence in the `role="alert"` line |
| 4 | the post-save-test failure test stopped short | WU-5 asserts the consequence: `reached` stays 0, "only on machines" stays disabled, and Record cannot store `false` for that machine |
| 5 | two successful adds in one visit untested | WU-5 adds it (DoD 3) |
| 6 | WU-6 Files line omitted the 44-spec; the requirement table row 1 did not cite it | both fixed |



## Plan review gate log — rev 1 → rev 2

| # | Round-1 finding | Rev 2 change |
|---|---|---|
| 1 | DoD 1's "in Settings and chosen for a session" had only the human run | WU-6 adds a Playwright assertion against the real gateway: `GET /api/machines` lists the added machine and the new-session page's machine picker offers it |
| 2 | DoD 2's reload was only tested after "Not now", not after an add | WU-6 case: add → reload → the machine page is not shown again (setup completes) |
| 3 | DoD 4: the "plain words" line and the post-save-test failure had no test | WU-5 test asserts the sentence shown for both (`TestConnection`'s line, and "Added, but Seal could not reach it again") |
| 4 | the hardened build (`make hardened`) was never run and `hardenBuild` had no test | WU-1 adds a `Setup.Build` test and the DoD of WU-1 and WU-7 are `make check` **and** `make hardened` |
| 5 | `machines_unreadable` on the machine page undefined | WU-5 defines it: M0 renders a `Notice` with the server's detail + Check again, the form is not offered, "Not now" stays enabled |
| 6 | `localChoice === false` while `reached` falls to 0 undefined | WU-5 defines it: the staged choice is re-validated on every `reload()`; a staged `false` with `reached == 0` clears the choice and shows the `why` sentence again, and the Record button is disabled |

## What this builds

A fifth, optional page in the first-run wizard where the operator can add one
or more remote execution machines (the same ones Settings › Machines manages),
and make a one-time, recorded choice of whether commands may run on this
machine (`allow_localhost`) — a choice no web page or API request can change
after it is recorded.

One sentence of value: **the operator who wants remote execution can set it up
before the first session, and the one security decision that must be made once
is recorded once.**

## Verified baseline (measured on `main` @ d5619ed, not assumed)

| Fact | How verified | Result |
|---|---|---|
| `ssRequiredComplete` is already true at step 5 | `State.hs:183-192`; repository is `required: false` (`:435`) | yes — hence the marker (D3), not `ssRequiredComplete` |
| `required: false` cannot gate the wizard | `isSatisfied`, `State.hs:186` | `not (stRequired step) \|\| stStatus step == StepReady` |
| `local` is implicit, never in `mcMachines` | `Machines.hs:350-355` (local is injected after the file's entries) | confirmed — so counting `mcMachines` excludes `local` |
| `POST /api/machines` writes `mfcOs = Nothing` | `API.hs:2429` | confirmed |
| A test records `mfcOs` only for a saved machine | `API.hs:2925` (`unless unsaved`), `unsaved = isNothing mStored` (`:2859`) | confirmed — hence the post-save test (§WU-5) |
| `POST /api/machines/:name/test` accepts a body-less request | `API.hs:2817-2860` (`mHost` absent + stored row → stored fields) | confirmed |
| `queryPinnedHost → LookupFailed` returns `Right ()` | `API.hs:2947` | confirmed — treated as not-reached |
| `hasServiceToken` arms grant `AuthAllow` | `AccessControl.hs:349,354` | confirmed — the person check must precede them |
| The middleware is not installed with no access control | `Server.hs:78-79` | confirmed |
| `ApiDeps` has no `AccessControlHandle` | grep `API.hs` | confirmed — hence the middleware rule (D6) |
| `adSecurityConfig =` literal sites | script over `*.hs` | **39 sites / 18 files** (`Serve.hs:910` + 38 in `test/`; `ApiTestHarness.hs:700` is `= secCfg`) |
| `UntrustedExecFileConfig` constructor sites | script over `*.hs` | **17 / 9 files** (list in design §5) |
| `expectedRouteCount` | `ApiRouteSpec.hs:17` | 96 |
| Error-code golden | `test/golden/gateway/error-codes.json` | 21 codes, `allApiErrorCodes = [minBound..maxBound]` |
| `openApiMeta` is total | `OpenApi.hs:79` | no wildcard arm |
| `Migrate` rewrites the whole `[untrusted_execution]` section | `Migrate.hs:548`, `:564`, `:583-590` | confirmed — hence the migration guard |
| `rail.ts` hardcodes 4 steps; `progress()` 4 slots | `rail.ts:3-23` | confirmed |
| `DoneStep` eyebrow counts rows | `DoneStep.tsx:153` (`passed of list.length`) | 6 rows after this change |
| `repoRow` returns `bad` on a failed read | `DoneStep.tsx:78`; pinned by `DoneStep.test.tsx:118` | **left unchanged** (PRE-EXISTING issue) |
| `createMachinesPage` binds a `createSelection` | `machines.ts:185`; `create()` calls `selection.choose` (`:205-206`) | confirmed — hence `createMachineWriter` |
| e2e spec numbers are free above 42 | `ls frontend/e2e/*.spec.ts` | `42-*` is the highest |
| `make check` = build + test + lint + frontend tests | `Makefile` | confirmed; e2e and visual are separate (`make e2e`, `npm run test:visual`) |
| Frontend coverage is gated; Haskell's is reported | `.coverage-thresholds.json` | `frontend-core` lines 90, `frontend-ui` lines 17, `haskell.gated false` |

## Scope

**In:** `Seal.Config.Machines` (`reachedMachines`), `Seal.Setup.State`,
`Seal.Gateway.Setup` (+ a new `Seal.Gateway.Setup.Build`), `Seal.Config.Security`
(`UntrustedExecFileConfig` + `updateAllowLocalhostSection`),
`Seal.Config.Migrate` (the guard), `Seal.Gateway.AccessControl`
(`personOnlyPaths`), `Seal.Gateway.API` (`adSecurityConfig`, the route,
`sdRecordLocalExecution`), `Seal.Command.Serve` (the `IORef`),
`src-gateway-types/.../Route.hs`, `Seal.Gateway.DispatchRoutes`,
`Seal.Gateway.OpenApi`, `Seal.Gateway.ApiError`; frontend
`core/setup/flow.ts`, `core/api/setup.ts`, `core/machines/machines.ts`,
`ui/machines/useAddMachineForm.ts` (new), `NewMachineEditor.tsx`,
`ui/setup/{MachineStep (new),rail,SetupGate,DoneStep}.tsx|ts`,
`app.css` only if a gap is found; the specs below; the e2e walkers and one new
e2e spec; visual references.

**No opcode touches `~/.seal/`** — by construction: no opcode is added or
changed; every new write is a gateway admin handler, the same class as the
vault and provider setup handlers.

**Out:** everything in the requirements' "Out of scope" — no default-machine
choice (beyond the promote-when-local-off case), no edit/delete from the
wizard, no `/setup` page, no `machines.toml` format change, no Settings
behaviour change (Settings keeps its own Add flow; it gains no local-execution
control), no change to `repoRow`'s failed-read behaviour.

## Branch and PR

`git switch -c feat/setup-machines-step` off `main`. Draft PR at WU-2c;
`Closes #NN` once the issue is filed from this plan. One PR.

---

## WU-0 — The record's field and codec (must precede WU-1)

**Files:** `src/Seal/Config/Security.hs`, the 17 `UntrustedExecFileConfig`
constructor sites (design §5), `test/Seal/Config/SecuritySpec.hs`.

1. RED `SecuritySpec`: an old document (`[untrusted_execution]\nallow_localhost
   = false`) decodes with `uefcLocalExecutionRecorded == False`; one carrying
   the key decodes `True`; a round-trip keeps it.
2. GREEN: the two-field `UntrustedExecFileConfig`, the codec's
   `fromMaybe False <$> Toml.dioptional (Toml.bool "local_execution_recorded")`,
   and the 17 sites (`SecuritySpec.hs:433`'s partial application becomes a
   2-arg lambda).

**DoD:** `SecuritySpec` green, everything compiles.

---

## WU-1 — Server state: `reachedMachines`, the row, the new facts

**Why first:** everything else reads these.

**Files:** `src/Seal/Config/Machines.hs`, `src/Seal/Setup/State.hs`,
`src/Seal/Gateway/Setup.hs`, `src/Seal/Gateway/Setup/Build.hs` (new),
`seal-harness.cabal` (`exposed-modules` — **unconditionally**, the `-f
remote-only-untrusted` block sets `-Wno-missing-home-modules`),
`test/Seal/Setup/StateSpec.hs`, `test/Seal/Config/MachinesSpec.hs`,
`test/Seal/Gateway/BuildSpec.hs` (new), `test/Seal/Gateway/SetupApiSpec.hs`,
`seal-harness.cabal` (test-suite `other-modules`).

**TDD order**

1. RED `MachinesSpec`: `reachedMachines cfg reg` returns a machine only when it
   is in `regMachines` as `MtSsh` **and** its `mfcOs` is `Just`; returns `[]`
   for a machine with no `mfcOs`; never returns `local`; returns `[]` for a
   machine in `regRejected`; and a machine whose OS was recorded from a probe
   whose pin lookup failed still counts (the probe ran a command and answered —
   `MachineProbe.hs:178`, `LookupFailed -> runProbe`), so **`mfcOs` is the sole
   fact**.
2. GREEN:
   ```haskell
   reachedMachines :: MachinesConfig -> MachineRegistry -> [MachineName]
   reachedMachines cfg reg =
     [ nm | (nm, MtSsh _) <- Map.toList (regMachines reg)
          , Just mfc <- [Map.lookup (machineNameText nm) (mcMachines cfg)]
          , isJust (mfcOs mfc) ]
   ```
3. RED `StateSpec`: `deriveSetupState` with `siMachineCount = 0` → M2 `Pending`,
   `code = "no_machines"`; `1` → M1 `Ready`, `code = "machines_set_up"`;
   `siMachinesUnreadable` → M0 `Blocked`, `code = "machines_unreadable"`;
   `steps` order `[vault, provider, repository, machines]`; `ssRequiredComplete`
   is **unchanged** by `machines` being Pending or Blocked.
4. GREEN `State.hs`: `classifyMachines`, new fields on `SetupInputs`/`SetupState`,
   `steps = [vault, provider, repository, machines]`, `machineStepId = "machines"`,
   `required = False`.
5. RED `SetupApiSpec`: `GET /api/setup` carries `machine_count`,
   `reached_machines`, `machines_unreadable`, `local_execution_recorded`,
   `allow_localhost`, `hardened_build`; then GREEN `handleSetupState` reading
   `loadMachinesConfig`, `resolveRegistryForSecurity`, `allowLocalhostFromSecurity`,
   `scUntrustedExec`'s recorded flag, and `Build.hardenBuild`.
6. `Seal.Gateway.Setup.Build` (write this before step 5's `handleSetupState`
   uses it):
   ```haskell
   module Seal.Gateway.Setup.Build (hardenBuild) where
   hardenBuild :: Bool
   #if defined(REMOTE_ONLY_UNTRUSTED)
   hardenBuild = True
   #else
   hardenBuild = False
   #endif
   ```

7. RED `BuildSpec` (small, **CPP-guarded** — the test suite gets
   `-DREMOTE_ONLY_UNTRUSTED` too, `seal-harness.cabal:491-492`, so an
   unconditional `False` assertion is red in `make hardened`):
   ```haskell
   #if defined(REMOTE_ONLY_UNTRUSTED)
   it "hardenBuild is True in the hardened build" $ hardenBuild `shouldBe` True
   #else
   it "hardenBuild is False in the default build" $ hardenBuild `shouldBe` False
   #endif
   ```
8. `Setup.Build` needs `{-# LANGUAGE CPP #-}` explicitly (not in
   `default-extensions`; precedent `src/Seal/ISA/Ops/Agent.hs:1`). Write
   `Setup.Build` (step 6) **before** `handleSetupState` (step 5) uses it — the
   two are one commit, so the order inside the WU is cosmetic.

**DoD:** `make build` + the three specs green; the JSON keys present with the
right defaults on an empty install; **`make hardened` green** (the cabal
`exposed-modules` entry is unconditional, so the flag build must compile).

---

## WU-2a — The record: two-field section, the writer, the migration guard

**Files:** `src/Seal/Config/Security.hs`, `src/Seal/Config/Migrate.hs`, the 17
constructor sites (design §5 lists them), `test/Seal/Config/SecuritySpec.hs`,
`test/Seal/Config/MigrateSpec.hs`.

*(The field and its codec landed in WU-0.)*

**TDD order**

1. RED `SecuritySpec`: `updateAllowLocalhostSection path cb` —
   - `cb` returning `Left Refused` writes nothing (file byte-identical);
   - success writes `allow_localhost` = the answer **and**
     `local_execution_recorded = true`;
   - the round-trip assertion fails loudly when the marker would be dropped
     (test by forcing a codec that drops it in a local helper, or assert the
     re-decode equality directly);
   - vault / `access_control` / gateway / `scVaultPath` / `scVaultUnlock`
     unchanged.
2. GREEN: the writer, in the `updateVaultKeySection` shape:
   ```haskell
   data LocalExecutionRefusal = LocalExecutionRecorded | LocalExecutionNoMachine
     deriving stock (Eq, Show)

   updateAllowLocalhostSection
     :: FilePath
     -> (SecurityConfig -> Either LocalExecutionRefusal Bool)
     -> IO (Either Text (Either LocalExecutionRefusal Bool))
   ```
   Under `securityWriteLock`; assert `scUntrustedExec roundTripped == Just
   (UntrustedExecFileConfig allow True)` plus the other sections.
3. RED `MigrateSpec`: a `security.toml` that carries
   `local_execution_recorded = true` and a leftover `[untrusted_execution] mode`
   from a legacy `config.toml` is **not** rewritten (marker still `true`,
   `allow_localhost` unchanged); and `setAllowLocalhost` keeps an existing
   `local_execution_recorded` key.
4. GREEN `Migrate.hs`: skip the `saveSecurityConfig` branch when
   `uefcLocalExecutionRecorded` is `True`; make `setAllowLocalhost` set the one
   key inside the existing table rather than replacing the table.

**DoD:** specs green; `make lint` clean; the 17 sites compile.

---

## WU-2b — `adSecurityConfig :: IO (Either Text SecurityConfig)` and the ref

**Files:** `src/Seal/Gateway/API.hs` (field, 15 use sites, `setupEnv`),
`src/Seal/Gateway/Setup.hs` (`sdRecordLocalExecution`, `SetupDeps`),
`src/Seal/Command/Serve.hs` (the `IORef`, `:896` literal, `:910`),
`test/Seal/TestHelpers/ApiTestHarness.hs:700`, the 38 test literals.

**TDD order**

1. RED (in `SetupApiSpec` or a new `ApiSecurityConfigSpec`): a gateway whose
   security config cannot be read (`adSecurityConfig = pure (Left "…")`) does
   **not** resolve machines and does **not** treat local as allowed.
2. GREEN: change the field type; each site reads once into a local
   (`sec <- adSecurityConfig deps`) and handles `Left` by the fail-closed path
   (registry unresolved → the handler's existing `Left` branch; at
   `API.hs:2539`, `localAllowed = either (const False) allowLocalhostFromSecurity`).
3. GREEN: `SetupDeps` gains
   ```haskell
   , sdRecordLocalExecution :: Bool -> IO (Either LocalExecutionRefusal Bool)
   ```
   wired in `Serve.hs` to the writer + the `reachedMachines` check, and in
   `stubSetupDeps` to `\_ -> pure (Left LocalExecutionNoMachine)`.
   The `IORef (Either Text SecurityConfig)` is created in `Serve.hs` from the
   boot `secCfg`; `adSecurityConfig = readIORef ref`; the writer does
   `writeIORef ref (Right newSec)` **after** the final outcome.
4. Mechanical: 39 `adSecurityConfig = …` sites → `pure (Right …)`
   (`ApiTestHarness.hs:700` → `pure (Right secCfg)`).

**DoD:** the fail-closed test green; all existing specs compile and pass;
`Serve.hs:896` and `SetupApiSpec.hs:680` gain `sdRecordLocalExecution`
(`-Wmissing-fields` + `-Werror`).

---

## WU-2c — The route: `POST /api/setup/local-execution` + `personOnlyPaths`

**Files:** `src/Seal/Gateway/Setup.hs` (`handleSetupLocalExecution`),
`src/Seal/Gateway/API.hs` (dispatch arm), `src/Seal/Gateway/ApiError.hs`
(3 codes), `src-gateway-types/Seal/Gateway/Types/Route.hs` (constructor,
`routeMeta`, `allRoutes`), `src/Seal/Gateway/DispatchRoutes.hs`,
`src/Seal/Gateway/OpenApi.hs` (`openApiMeta`), `src/Seal/Gateway/AccessControl.hs`,
`test/Seal/Gateway/{ApiRouteSpec,DispatchRoutesSpec,OpenApiSpec,ApiErrorSpec,SetupApiSpec,AccessControlSpec}.hs`,
`test/golden/gateway/error-codes.json`.

**TDD order**

*(`test/Seal/Gateway/SetupApiSpec.hs` needs `{-# LANGUAGE CPP #-}` for step 3b;
it has only `OverloadedStrings` today.)*

1. RED `ApiErrorSpec` (golden lists the 3 new codes) and `ApiRouteSpec`
   (`expectedRouteCount = 97`) and `DispatchRoutesSpec` (declared but not
   dispatched / dispatched but not declared).
2. GREEN the six tables: `RouteSetupLocalExecution` (body Req, resp Resp,
   `M.post`), `rt "POST" [Lit "api", Lit "setup", Lit "local-execution"]` in
   `case` order (after `setup/vault/start-over`), the `dispatchApi` arm,
   `openApiMeta` arm, `expectedRouteCount = 97`, golden 21 → 24.
3. RED `SetupApiSpec`: the seven answers — 200 `{allow_localhost,
   local_execution_recorded: true, default_machine}`; 400 bad JSON / missing
   `allow_localhost`; 403 with a service-token bearer; 409 on the second call
   **and the file byte-unchanged**; 422 `no_working_machine`; 422
   `hardened_build` (`allow: true`); 500 with a fixed sentence and **no path in
   the body**. Plus: after a 200, an in-process `GET /api/machines` no longer
   lists `local`.
3b. RED (CPP-guarded, `SetupApiSpec`): in a hardened build
   (`-DREMOTE_ONLY_UNTRUSTED`) `POST {allow_localhost: true}` → 422
   `hardened_build`; in the default build the same request is not refused for
   that reason. (The same guard style as `BuildSpec`.)
4. GREEN `handleSetupLocalExecution`: method/path/content-type guards →
   `callerIsPerson`-equivalent via the middleware rule → body parse → load
   machines → `sdRecordLocalExecution allow` → map refusal → default promotion
   → `broadcastMachinesChanged` → 200. *(The promotion code is written here in
   one place; WU-3 is its tests plus the re-read/restore around it.)*
5. RED `AccessControlSpec`: a bearer service token on `PUT`/`POST`
   `/api/setup/local-execution` → 403 in **both** `unconfigured` and `passkey`
   modes; a signed-in session → allowed; a trailing-slash / percent-encoded
   variant does not reach the route.
6. GREEN `AccessControl.hs`: `personOnlyPaths` checked **before** the
   `hasServiceToken` arms at `:349` and `:354`; new `AuthPersonOnly` →
   `authError status403 "forbidden" …`.

**DoD:** the seven answers + the in-process re-read green; route dispatches and
declares; goldens updated; `AccessControlSpec` green.

---

## WU-3 — Default promotion and the delete-race re-check

**Files:** `src/Seal/Gateway/Setup.hs`.

**TDD order (in `SetupApiSpec`)**

1. RED: `mcDefault = Nothing`, one reached machine, `POST {allow_localhost:
   false}` → 200 with `default_machine: "<name>"` and `machines.toml` carries
   `default = "<name>"`.
2. RED: with the machines list emptied between the write and the re-check (a
   seam in the handler), the answer is 422 `no_working_machine`, `security.toml`
   is back to its previous value, and a **later** `POST` is not refused with
   `setup_recorded` (the restore wrote the whole previous section).
3. RED: the `saveMachinesConfig` failure → 200 with `default_machine: null` and
   `default_error: true`.
4. GREEN: the re-read + restore + the partial response.

**DoD:** the three tests green; `broadcastMachinesChanged` fires on success.

---

## WU-4 — Frontend flow and API

**Files:** `frontend/src/core/setup/flow.ts`, `frontend/src/core/api/setup.ts`,
`frontend/src/core/setup/flow.test.ts`, `frontend/src/core/api/setup.test.ts`
(if absent, the decoder test goes here).

**TDD order**

1. RED `api/setup.test.ts`: `getSetup` decodes the six new keys; an old payload
   without them decodes to `machine_count: 0`, `reached_machines: 0`,
   `machines_unreadable: false`, `local_execution_recorded: false`,
   `allow_localhost: true`, `hardened_build: false`; `setLocalExecution(ports,
   false)` POSTs `{allow_localhost: false}` to `/api/setup/local-execution`.
2. GREEN `core/api/setup.ts` (tolerant decoders: `v === true`, `num` default 0).
3. RED `flow.test.ts`: `finish()` → `'repository'`; `toDone()`/`skipRepo()` →
   `'machines'`; `skipMachines()` → `'done'`; `toMachines()` from done;
   `reopenForKey()` from `'machines'` returns to `'machines'`;
   `setLocalAllowed(false)` POSTs then reloads and the state reflects the
   server's answer; a **409** sets `localFailure` and flips to recorded; a
   **422 `no_working_machine`**, a **422 `hardened_build`** and a **500** each
   record `localFailure` carrying the server's `code`;
   **leaving the wizard (never calling `setLocalAllowed`) issues zero requests**.
4. GREEN `flow.ts`: `SetupPage` + `'machines'`, `KNOWN_STEPS`, the new state
   fields and actions.

**DoD:** `npm test` (core + ui) green with the new cases.

---

## WU-5 — The page (needs WU-4; the form extraction first)

**Files:** `frontend/src/core/machines/machines.ts` (`createMachineWriter`),
`frontend/src/ui/machines/useAddMachineForm.ts` (new), `NewMachineEditor.tsx`,
`frontend/src/ui/setup/MachineStep.tsx` (new), `rail.ts`,
`PasskeyStep/VaultStep/ProviderStep/RepositoryStep.tsx` (eyebrows),
`SetupGate.tsx`, `DoneStep.tsx`, the specs below.

**TDD order**

1. RED `MachineEditor.test.tsx` (parity, before moving anything): the Settings
   add flow still gates on `mustTest`, still refuses an unreachable machine,
   still reveals the host-key prompt.
2. GREEN extraction: `useAddMachineForm(page, names)` holds `probeKey`,
   `tested`, `keyPass`, `testRetry`, `hostKeyAsk`, `confirmHostKey`;
   `createMachineWriter(ports)` = `create`/`test`/`createPendingKey`/
   `classifyKey` with **no** `createSelection`; `createMachinesPage` composes
   `createMachineWriter` + the selection (behaviour unchanged).
3. RED `MachineStep.test.tsx` — one test per DoD:
   - the footer table's four states, one primary each; **Not now** disabled while adding;
   - `Add machine` disabled on `problem` **or** `mustTest`, reason described;
   - the `Notice` is present unpicked with its title and text, is the risky
     option's `aria-describedby`, and the option carries the "Not recommended" pill;
   - "Only on the machines you add" disabled + its `.hint` at `reached == 0`;
   - **Record** enabled on either answer, disabled once recorded;
   - recorded → rows static, the label takes focus;
   - hardened build → only the "only on machines" line, Record still works;
   - after an add: the machine appears in the list, the form clears and hides,
     **Add another machine** reveals it again;
   - **duplicate name refused before sending** (no request);
   - **an unreachable machine is not stored** (the request is made and refused; the page says why);
   - **cancelling the host-key prompt adds nothing**;
   - vault-closed failure → **Reopen the vault**;
   - **an unreachable machine's sentence** ("Not connected: …") is the page's
     words — DoD 4's "plain words";
   - **the post-save-test failure**: the sentence "Added, but Seal could not
     reach it again", the machine is still in the list, **`reached` stays 0**,
     "only on the machines you add" stays disabled, and pressing Record cannot
     store `false` (a machine whose post-save test failed is not reached);
   - **two machines in one visit** (DoD 3): add → Add another machine → add a
     second → both listed, **Continue** present;
   - the `localFailure` sentence from each of the server's refusal codes is
     rendered in the `role="alert"` line;
   - **`machines_unreadable` (M0)**: a `Notice` with the server's detail and a
     **Check again** button; the form is not offered; **Not now** stays enabled;
   - **a staged `false` re-validated**: when `reload()` reports `reached == 0`
     (a machine deleted in another tab), the staged choice clears, the `why`
     sentence returns, and **Record** is disabled;
   - the `partial` line when no default was set;
   - the post-save test call (`POST /api/machines/:name/test` with no body) is
     made after a successful create.
4. GREEN `MachineStep.tsx`.
5. RED `rail.test.ts` (5 cells), `SetupGate.test.tsx` (`done.machines`,
   `back()` by id, the page case), `DoneStep.test.tsx` (Machines row, local
   sentence in every state, `machines_unreadable` is a `warn` not
   `Needs attention`, `'3 of 6 checks passed'`, the Repository row's pinned
   behaviour still passes), and a `MachinesPage` assertion that it has **no**
   local-execution control.
6. GREEN `rail.ts`, the four eyebrows (`Step N of 5`), `SetupGate.tsx`,
   `DoneStep.tsx` (`machineRow`, `ROW_STEP` widened to `1..5`, `bar()` 5 cells).
7. Browser test (`frontend/src/ui/setup/*.browser.test.tsx`): the radio pair
   wraps at narrow width without overflow.

**DoD:** all new tests green; the existing suite green; `npm run coverage`
passes the gated thresholds (`frontend-core` lines 90 — new `core` code must be
covered).

---

## WU-6 — e2e and visual

**Files:** `frontend/e2e/setupToMachines.ts` (new helper, mirroring
`setupToRepository.ts` but stopping at the machine heading),
`frontend/e2e/43-setup-machines.spec.ts` (new),
`frontend/e2e/44-setup-machine-added.spec.ts` (new), the walkers listed below,
`frontend/e2e/visual/scene-list.ts`, the re-approved reference images.

**Walkers that press "Not now" and now need one more:** `fixtures.ts:86`,
`01-setup.spec.ts`, `09-lifecycle.spec.ts`, `22-composer-restart.spec.ts`,
`29-session-mark.spec.ts`, `34-live-without-reloading.spec.ts`,
`42-setup-repository.spec.ts`, `visual/scene-list.ts:207`.
(`setupToRepository.ts` stops before any "Not now" — unchanged.)

**`43-setup-machines.spec.ts`** (own file — the gateway fixture is
worker-scoped): walk to step 5; assert "Step 5 of 5", the `Notice`, "only on
machines" disabled at 0 reached; "Not now" → done row "None yet"; **reload goes
straight into the app**; after finish, `POST /api/setup/local-execution`
→ 409 and `security.toml` unchanged; a service-token request → 403.

**`44-setup-machine-added.spec.ts`** (own file — a fresh gateway, because the
first file must stay machine-less). **The e2e fixture has no reachable sshd**
(`15-machines.spec.ts:32-33` says so), so the form's Add cannot pass its
connection test there, and this spec **creates the machine over
`POST /api/machines`** — the same way `15-machines.spec.ts` does; the server
does not require a test, only the UI's Add button does. It then asserts:
`GET /api/machines` lists the machine; the new-session page's machine picker
offers it (DoD 1's automated leg); a reload goes straight into the app (DoD 2
after a machine exists, not only after "Not now"). **The form's add path
(Test connection → host-key confirm → Add) is verified by the human run**
(WU-7) — stated here rather than left to an assumption.

**Visual:** re-approve `Onb*`, `OnbDone`, `SetSetupCheck`
(`npm run visual:approve`) and add one `Onb5Machines` scene.

**DoD:** `make e2e` green; `npm run test:visual` green (after approval).

---

## WU-7 — Docs, issues, PR

- `docs/context/active-plan.md` → this plan, status in-progress; execution state
  in `docs/context/execution-state.md`.
- File two PRE-EXISTING issues and link them in the design/PR: (a) the
  machines-write / security-write lock order (§7.1); (b) `repoRow`'s failed
  read is `bad` on the completion page, downgrading the heading
  (`DoneStep.tsx:78`, pinned by `DoneStep.test.tsx:118`).
- `config/templates/security.toml`: one comment line under
  `[untrusted_execution]` saying the setup wizard may set `allow_localhost`
  once and records it.
- PR body: the requirements' amendment (operator decisions taken), the
  residuals, the **human run** — a real gateway plus a real reachable SSH host:
  add a machine (host-key confirmation), record "only on the machines you add",
  confirm the new-session picker has dropped `local`, reload, confirm a direct
  POST is refused.
- `make check` **and** `make hardened` green before `gh pr ready`.

---

## Order

`WU-0 → WU-1 → WU-2a → WU-2b → WU-2c → WU-3 → WU-4 → WU-5 → WU-6 → WU-7`.
WU-0 (the codec field) precedes WU-1 because `GET /api/setup` reports
`local_execution_recorded`; WU-4 follows WU-2c because it calls the route.

## Requirement → work unit → verification

| DoD (requirements) | WU | Test |
|---|---|---|
| 1 add a reached machine; in Settings; chosen for a session | 5, 6 | `MachineStep.test` post-save test; `44-` spec (`/api/machines` + picker); human run (the form's add) |
| 2 "Not now" completes; reload goes in | 4, 5, 6 | `flow.test`; `StateSpec` optional; e2e reload |
| 3 several machines; duplicate refused before sending | 5 | `MachineStep.test` |
| 4 unreachable machine not stored | 5 | `MachineStep.test` |
| 5 host key shown; pin only on confirm | 5 | `MachineStep.test` (cancel adds nothing); human run (positive confirm) |
| 6 warning on the risky answer; refusal disabled until reached | 1, 5 | `MachineStep.test` |
| 7 record → picker drops `local`; a machine becomes default | 2c, 3 | `SetupApiSpec` in-process; WU-3 |
| 8 recorded is final; abandoning writes nothing | 0, 2a, 2c, 4, 5 | `SecuritySpec`; `SetupApiSpec` 409; `flow.test` zero-request; `MachinesPage` no control |
| 9 completion row; heading never a failure | 1, 5 | `DoneStep.test`; `StateSpec` (`ssRequiredComplete` unchanged) |
| 10 five steps | 5 | `rail.test`, `SetupGate.test`, `DoneStep.test` |
| 11 `make check` + human run | 7 | `make check` **and** `make hardened` (CI does not run the hardened build); PR body |

## Rollback / compatibility

- An old `security.toml` (no marker) decodes: the record shows as not made; the
  wizard can still record it. A **newer** file read by an older binary would
  lose the marker on the next write: acceptable (same rule as every new key in
  `security.toml`).
- The tolerant frontend decoder means a new UI against an old gateway works
  (machine step shows with `reached == 0`, the record absent).
- Each WU is independently green; WU-2b's type change is the widest mechanical
  edit and is in one commit.
