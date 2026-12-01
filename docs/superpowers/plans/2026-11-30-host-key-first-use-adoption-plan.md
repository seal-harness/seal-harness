# Host-key first-use adoption — Implementation Plan

**Status**: draft (revision 3 — Plan Review Gate round 3)
**Requirements**: `docs/superpowers/requirements/2026-11-30-host-key-first-use-adoption-requirements.md`
**Design**: `docs/superpowers/specs/2026-11-30-host-key-first-use-adoption-design.md` (approved 5/5)
**Branch**: `feat/host-key-first-use-adoption` (stacked on PR #366)
**Repo gates**: TDD, `make check` green per work unit, `hlint` clean, no `--no-verify`.

## Work-unit overview

| WU | Title | Depends on | Primary files |
|---|---|---|---|
| WU-1 | `HostKeyAdoption` core + compile-only call-site adaptation | — | `Tools/Exec/HostKeyAdoption.hs`, new `.../HostKeyAdoption/Internal.hs`, `Session/Workdir.hs` (signature only), `Channel/Cli.hs` (constructor only), cabal, tests |
| WU-2 | Typed machine errors/renderers (path-free, exact frozen copy) | WU-1 | `Tools/Exec/Machine.hs`, `ISA/Ops/Machine.hs`, tests |
| WU-3 | Adoption-aware remote bootstrap + typed `WorkdirError` + routing/bootstrap threading + fail-closed routing | WU-1, WU-2 | `Session/Workdir.hs`, `Tools/Exec/UIO/Internal.hs` (import/export), `Tools/Exec/Machine.hs`, tests |
| WU-4 | Web/chat wiring: shared state, per-session factory, keep-alive ask, notice, `/agents` bypass, API-vs-TOML | WU-1,2,3 | `Gateway/Send.hs`, `Command/Serve.hs`, `Gateway/API.hs`, tests |
| WU-5 | CLI wiring: per-session handles, direct haskeline prompt, pure mapping, bounded wait | WU-1,2,3 | `Channel/Cli.hs`, tests |
| WU-6 | Frontend: prompt pre-wrap/monospace, `ask_resolved` docs/test | WU-4 | `frontend/src/components/ChatArea.tsx`, `frontend/src/types/stream.ts`, vitest |
| WU-7 | Full integration gate | all | build/test only |

## WU-1 — HostKeyAdoption core (+ compile-only adaptation)

**Goal.** Turn the adoption capability into the approved typed, stateful API,
and keep the tree building by adapting the two existing callers' signatures
(behaviour stays unchanged until WU-3/WU-5).

**Files.**
- `src/Seal/Tools/Exec/HostKeyAdoption.hs` (public: `HostKeyAdoption (hkaAdopt)`, `AdoptionOutcome (..)`, `PinLookup (..)`, `mkHostKeyAdoption`, stub; constructor opaque)
- `src/Seal/Tools/Exec/HostKeyAdoption/Internal.hs` (new: `AdoptionState`, `newAdoptionState`, `newHostKeyAdoption` with injected probe/pin/self-key/confirm/notify, `probeHostKey`, `queryPinnedHost`, `isSelfKeyBlob`, `parseSshKeygenFingerprint`, `appendKeyToKnownHosts`)
- `src/Seal/Session/Workdir.hs` — **compile-only** adaptation of the existing `hkaAdopt` call (pass the sid, collapse the outcome); no adoption behaviour wiring here (WU-3).
- `src/Seal/Channel/Cli.hs` — **compile-only** adaptation of `mkHostKeyAdoption` (bind in IO); no per-session behaviour here (WU-5).
- `seal-harness.cabal` — add `Seal.Tools.Exec.HostKeyAdoption.Internal` to the **library `exposed-modules`** (it lives under `src/`; it is not a test-local module).
- `test/Main.hs` — wire the specs listed below (new spec files only).
- `test/Seal/Tools/Exec/HostKeyAdoptionSpec.hs`, `test/Seal/Tools/Exec/SelfKeyGuardSpec.hs`, `test/Seal/CapabilityScopingWorkdirFsFailSpec.hs`.

**RED tests first.**
1. `probeHostKey`: `hkiKeyBlob` is field 3 for a normal line and for a hostname starting `ssh-`/`rsa-`/`sk-`/`ecdsa-`; malformed → `ProbeFailed`; the argv includes `--` before the host (assert with a fake process/argv seam).
2. `parseSshKeygenFingerprint` extracts exactly `SHA256:<...>` from the full `ssh-keygen -lf` line; malformed → error.
3. `queryPinnedHost`: exit 0 → `Pinned lines`; absent file → `NoPins`; present-readable + exit 1 → `NoPins`; unreadable/other exit → `LookupFailed`; hashed line/`[host]:port`/IPv6. (`@revoked` is handled end-to-end in test 5, not by `PinLookup`.)
4. `isSelfKeyBlob` matches field-2 `.pub` blobs, including a hostname that mimics a key type.
5. `newHostKeyAdoption` with injected probe/pin/guard/confirm:
   - `NoPins` + confirm true → append exactly the one probed line, notify exactly `pinned host key for machine "<name>".`, `Adopted`.
   - confirm false → `Declined`, nothing appended.
   - `ConfirmTimedOut` → `TimedOut`, nothing appended.
   - guard true → `SelfKeyRefused`, no confirm, no append.
   - `Pinned` equal blob + guard false → `Adopted` (no confirm/append).
   - `Pinned` equal blob + guard true → `SelfKeyRefused` (no confirm/append).
   - `Pinned` different blob → `DifferentKey`, no confirm/append.
   - `Pinned` containing a `@revoked` line for the host → `DifferentKey` (end-to-end), no confirm/append.
   - `LookupFailed` → `ProbeFailed`, no confirm/append.
   - append IO exception → `AppendFailed`.
6. Shared state: two handles over one `AdoptionState`; terminal `(human sid, machine)` outcome stored and returned on the second call without confirm; `ProbeFailed`/`AppendFailed` not stored; `Adopted` not stored.
7. Single-flight: concurrent calls for one `FlightKey` (barrier in fake confirm) invoke confirm once; both get the same outcome; just-pinned race (second call after leader completes) → `Adopted`.
8. Notify exception does not change `Adopted`.
9. **Capability guard (DW9):** source-grep asserts no `Seal.ISA.Ops.*` imports `Seal.Tools.Exec.HostKeyAdoption` or `.Internal`; the `HostKeyAdoption` constructor is not exported; `UIOEnv` has no `HostKeyAdoption` field.

**Implementation notes.** Named `HostKeyAdoptionConfig` record; `AdoptionState` holds `MVar (Map FlightKey (MVar AdoptionOutcome))` and `MVar (Map (SessionId, MachineName) AdoptionOutcome)`; `FlightKey = (MachineName, Text, Int)`. The handle closes over the human-facing `SessionId`; `hkaAdopt`'s `SessionId` is log-only. Leader re-checks under the lock, publishes+stores+removes atomically; `bracket` cleans up (`ProbeFailed`/`AppendFailed` by phase). Structured blob is the sole guard/append input. The two compile-only callers are adapted without behaviour change.

**DoD.** `make check` green after WU-1; all new/updated specs pass; `hlint` clean; constructor opaque; guard spec covers both modules.

**Verify.** `make check > /tmp/wu1.log 2>&1; page /tmp/wu1.log` (full suite, because WU-1 changes a shared API), then `make lint`.

## WU-2 — Typed machine errors/renderers

**Goal.** Add content-free error constructors and exact frozen copy before the bootstrap consumes them.

**Files.**
- `src/Seal/Tools/Exec/Machine.hs` (`UnreachableReason`: add `UrSelfKeyRefused`, `UrHostKeyNotRecorded`, `UrProbeFailed`; update `UrHostKeyUnknown`; renderers period-free fragments)
- `src/Seal/ISA/Ops/Machine.hs` (`MachineError`: add `MachineHostKeyNotTrusted`; path-free `MachineHostKeyChanged`; map new reasons)
- `test/Seal/Tools/Exec/MachineSpec.hs`, `test/Seal/ISA/Ops/MachineSpec.hs`, `test/Seal/Tools/Exec/ExecErrorMappingSpec.hs`

**RED tests first (exact strings).**
1. `MachineHostKeyNotTrusted nm` = `the host key for execution machine "nm" was not trusted. The machine is unusable until its key is confirmed.`
2. `MachineHostKeyChanged nm` = prior explanation minus path/remediation, ending `Seal will not connect.`; assert **no** `~/.seal` and no `exec-known-hosts`.
3. `MachineUnreachable nm UrHostKeyUnknown` = `execution machine "nm" is not reachable: its host key is not confirmed. Confirm it from an interactive session.` (one period).
4. `UrSelfKeyRefused` / `UrHostKeyNotRecorded` / `UrProbeFailed` bodies; one trailing period.
5. Exhaustive `UnreachableReason` enumeration and `execErrorToMachineError` updated; no path/host/key material.

**DoD.** Exact-string tests pass; `hlint` clean; no other renderer regressions.

## WU-3 — Adoption-aware remote bootstrap

**Goal.** Every remote workdir bootstrap uses one adoption-aware path; retryable failures are not memoized; failures are typed and never fall back.

**Files.**
- `src/Seal/Session/Workdir.hs` (**export** `WorkdirError (..)`, `RemoteBootstrapFailure (..)`, `ensureRemoteWorkdirAdopting` for tests)
- `src/Seal/Tools/Exec/UIO/Internal.hs` (nothing to add — `mkTestUIOEnvWith` is already exported; add its import in the `REMOTE_ONLY_UNTRUSTED` branch of `Workdir.hs`)
- `src/Seal/Tools/Exec/Machine.hs` (`mkFailedRouting`; `resolveVia` skips caching retryable `UrProbeFailed`/`UrHostKeyNotRecorded` failures)
- `test/Seal/Config/WorkdirSpec.hs`, `test/Seal/Session/MachineRoutingSpec.hs`, `test/Seal/Tools/Exec/MachineSpec.hs`

**RED tests first.**
1. `WorkdirError` carries `ExecError` (`WdRemoteMkdirFailed ExecError`); add `WdInvalidMkdirCommand` for the invalid-command arm (currently `Workdir.hs:162`); no `show` substring classification.
2. `ensureRemoteWorkdirAdopting` (exported, injectable log sink) with a fake runner sequence:
   - `ExecHostKeyUnknown` + `Adopted` → retry succeeds.
   - `Adopted` then retry `ExecHostKeyMismatch` → `RbHostKeyChanged` (no re-adopt).
   - `Declined` → `RbHostKeyNotTrusted`; `TimedOut` → `RbHostKeyTimedOut`; `DifferentKey` → `RbHostKeyChanged`; `SelfKeyRefused` → `RbSelfKeyRefused`; `ProbeFailed`/`AppendFailed` → matching.
   - `Nothing` + unknown → `RbHostKeyNoHuman`.
   - `ExecHostKeyMismatch` directly → `RbHostKeyChanged`, adoption not called.
3. **Full mapping table:** each `RemoteBootstrapFailure` projects to the design §6 `MachineError`/body (`RbHostKeyNoHuman`/`TimedOut` → `UrHostKeyUnknown`, `RbHostKeyNotTrusted` → `MachineHostKeyNotTrusted`, `RbHostKeyChanged` → `MachineHostKeyChanged`, `RbSelfKeyRefused` → `UrSelfKeyRefused`, `RbProbeFailed` → `UrProbeFailed`, `RbAppendFailed` → `UrHostKeyNotRecorded`, `RbUnreachable` → `UrConnectFailed`, `RbWorkdirFailed` → `UrBootstrapFailed`).
4. `mkSessionExec` and `mkSessionExecFor` remote + unknown + approved → exec built (remote-shaped), key pinned, routing seeded.
5. `mkSessionExecFor` remote + unknown + refused → fail-closed exec with typed routing (`seWorkspaceRoot == failClosedRoot`) rendering `<OP> failed: MachineHostKeyNotTrusted`, not the old free-text stub.
6. **No fallback:** `mkFailedRouting` resolves every call (session machine and any selectable name) to the stored `MachineError`; a refused cross-machine lazy bootstrap returns B's typed failure and never falls back to local/A.
7. **Retryable not memoized:** a cross-machine `ProbeFailed`/`AppendFailed` leaves the slot unseeded (next call retries); a `MachineHostKeyNotTrusted`/`MachineHostKeyChanged` is memoized (one attempt).
8. Cross-machine: session on A, lazy bootstrap to unpinned B + approved → B's slot ready; second call uses the cached slot (adoption not called again).
9. **Operator log seam:** a changed-key failure logs text containing `~/.seal/exec-known-hosts` while the returned failure/model body is path-free.
10. **Config-level content-free:** unreadable `machines.toml` / invalid session id fail-closed reasons contain no `~/.seal` path; the detail is logged.
11. **DW7 end-to-end:** a machine already pinned → remote bootstrap succeeds with adoption **not called**; a later session on the same machine also succeeds without prompting.
12. `bootstrapMachine`/`withFullRouting`/`mkSessionRoutingFor` thread `Maybe HostKeyAdoption`.

**Implementation notes.** Factor the current `mkSessionExec` adoption branch into `ensureRemoteWorkdirAdopting`; use it from both exec constructors and `bootstrapMachine`. `failClosedSessionExecWithMachineError` sets `seWorkspaceRoot = failClosedRoot`, uses `mkTestUIOEnvWith` + `mkFailedRouting`, with imports in both CPP branches. Config-level failures use the name-free reason stub with a content-free string.

**DoD.** `make check` green in the default build **and** `-f remote-only-untrusted`; tests 1–12 pass.

## WU-4 — Web/chat wiring

**Goal.** One process-wide adoption state; per-session handles; keep-alive ask with cancel; notice; `/agents` bypass; API-vs-TOML equality.

**Files.**
- `src/Seal/Gateway/Send.hs`
- `src/Seal/Command/Serve.hs`
- `src/Seal/Gateway/API.hs` (`handleSessionAgents` direct `mkSessionExecFor ... Nothing`)
- `test/Seal/Gateway/SendSpec.hs`, `test/Seal/Gateway/ApiSpec.hs`, `test/Seal/TestHelpers/ApiTestHarness.hs`

**RED tests first.**
1. `parseTrustReply`: labels `Trust this key`/`Reject`, numbered reply resolved to label, `y/yes/n/no`, whitespace/case, empty/garbage → fail-closed.
2. `sdHostKeyAdoption` factory type; `mkWebTurnDeps deps sid` resolves a handle for `sid` (IO); `Nothing` still typechecks.
3. Web first access: fake runner `ExecHostKeyUnknown` + injected probe (fixed key blob) → `BeAsk` with the frozen four-line question/options; answer `Trust this key` via the answer path → pin file written to a temp path + turn proceeds (sequenced runner).
4. Refusal (`Reject`) → no append, exact refusal body; timeout → keep-alive worker drained, `cancelAsk`, `BeAskResolved "timeout"`, no append; a later chat message starts a turn (not consumed).
5. Shared state: two sessions over the same `AdoptionState` → one confirm (barrier), same outcome; refusal stored per session.
6. Notice: exactly one broadcast of `pinned host key for machine "<name>".` on `Adopted`, none on refusal/timeout; notify exception still `Adopted`.
7. `/agents`: unpinned machine → no `BeAsk`, no pin, no exec-cache write; then a cross-machine tool call still adopts (no poisoned cache).
8. **DW3 automated:** create machine A via `POST /api/machines` and machine B via hand-written `machines.toml`; both first accesses show the same prompt and pin identically.

**DoD.** Web/chat tests green; `make check`; no host/path in model text.

## WU-5 — CLI wiring

**Goal.** CLI uses one state, per-active-session handles, direct haskeline mapping, bounded wait, notice.

**Files.**
- `src/Seal/Channel/Cli.hs`
- `test/Seal/Channel/CliSpec.hs`

**RED tests first.**
1. `cliConfirmOutcome`: `Nothing` → `ConfirmTimedOut`; `Just ""` → `Rejected`; garbage → `Rejected`; `Just "y"`/`Just "yes"` → confirmed; negative variants.
2. **Bounded wait:** injectable micros; a confirm that does not return within the bound yields `ConfirmTimedOut`, writes nothing, and discards the abandoned read's result (append gated on the deadline).
3. Per-session handles: refusal in session A stored under A; a `/new` session B prompts again (shared `AdoptionState`, different bound sid).
4. `bgRunner`/`callDispatcher`/`plainHandler` all use the per-active-session handle.
5. Approval notice via `ccShowHuman` (exact string); notify failure does not change `Adopted`.

**DoD.** CLI tests green; no regression in existing CLI specs.

## WU-6 — Frontend

**Goal.** Render the frozen four-line prompt legibly and dismiss on timeout.

**Files.**
- `frontend/src/components/ChatArea.tsx` (`AskHumanForm` question: `white-space: pre-wrap`, monospace block)
- `frontend/src/types/stream.ts` (`resolution` doc includes `"timeout"`)
- `frontend/src/components/__tests__/ChatArea.test.tsx`

**RED tests first.**
1. The question element preserves newlines and renders in a monospace style.
2. An `ask_resolved` frame with `"timeout"` dismisses the pending form.
3. Existing ASK_HUMAN rendering tests still pass.

**DoD.** `npx tsc --noEmit` and vitest green.

## WU-7 — Integration gate

**Goal.** Final verification and PR evidence.

**Steps.**
1. `make check` (default) — redirect output to a file; page the file.
2. `nix develop --command cabal build all -f remote-only-untrusted` + its tests.
3. Frontend `tsc --noEmit` + vitest.
4. Manual smoke: add an unpinned machine by TOML and via `/machines`; first access prompts on web, CLI, chat; approve pins; reject/timeout fails; changed key refuses; operator log contains the changed-key remediation path; model transcript never does.
5. Update PR #366's stacked branch PR body with the requirements defaults taken and the design/plan links. Keep `Closes #NN` only if an issue is filed.

**DoD.** All gates green; requirements Done-when 1–9 evidenced in the PR body.

## Risks / rollback

- Additive config; rolling back means reverting the branch. **Warning:** an adopted key stays in `~/.seal/exec-known-hosts`; there is no unpin command (out of scope), so removing it is a manual operator edit.
- If the web adapter hangs, the bounded timeout fails closed; rollback restores the old opaque failure.
- Stacked on PR #366: rebase this branch if #366 is rebased/merged.

## Out of scope (from requirements)

- Pin-at-create / `seal machine pin`; file-explorer browsing of an unpinned machine;
  cross-process single-flight; persisted approval notice; abort-aware prompt
  cancellation. PRE-EXISTING issues are filed separately, not fixed here.
