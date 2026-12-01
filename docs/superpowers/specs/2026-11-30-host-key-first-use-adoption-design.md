# Host-key first-use adoption — Design

**Status**: approved (Design Review Gate, 2026-11-30; 5/5 — PM, Architect, Designer, Security, CTO)
**Requirements**: `docs/superpowers/requirements/2026-11-30-host-key-first-use-adoption-requirements.md`
**Branch**: `feat/host-key-first-use-adoption` (stacked on PR #366)
**Revision**: 5 (rounds 1–3 + focused re-reviews; six round-3 blockers, pin-lookup/CLI binding, structured key blob)

## 1. Problem

A machine whose SSH host key is not in `~/.seal/exec-known-hosts` fails the remote
workdir bootstrap with `ExecHostKeyUnknown`, and every tool call fail-closes with
an opaque "execution backend is not available" error. Adoption exists but is dead
for remote sessions: `mkSessionExecFor`'s remote arm ignores `mAdoption`
(`Workdir.hs:348-352`) and production uses that path; the web gateway passes
`Nothing` (`Serve.hs:659`); `bootstrapMachine` has no adoption; `isSelfHostKey`
is never called; changed-key detection relies on `show ExecError`; and the live
fingerprint includes the whole `ssh-keygen -lf` line.

## 2. Goals / non-goals

On first access to an unpinned machine, ask the human over the medium they are
using, pin on approval, and run the operation; refuse cleanly otherwise. The
requirements document is the frozen baseline. File-explorer browsing is out of
scope (requirements).

## 3. Coverage

| Path | Call site | Change |
|---|---|---|
| Turn body | `TurnEngine.hs:750` → `cachedSessionExec` → `mkSessionExecFor` | adoption-aware remote arm |
| Child/agent execs | `TurnEngine.hs:1227,1264,1517,1595` | inherited via the chain |
| `mkSessionExec` | `Workdir.hs:215` | shared helper |
| Cross-machine bootstrap | `Workdir.hs:383` → `bootstrapMachine` | thread adoption + human-facing session |
| `GET /api/sessions/:id/agents` | `API.hs:2151` | build **directly** with `Nothing` (no cache write) |
| CLI / TUI | `Cli.hs:282,340,373` | direct haskeline trust prompt |
| Web / chat | `Send.hs:298` | per-session handle over one shared state |
| File explorer | `Serve.hs:709` | out of scope |

## 4. Adoption capability

### 4.1 Process-lifetime state, typed outputs

```haskell
data ConfirmOutcome = Confirmed | Rejected | ConfirmTimedOut
data AdoptionOutcome
  = Adopted | Declined | TimedOut | DifferentKey | SelfKeyRefused
  | ProbeFailed | AppendFailed
  deriving stock (Eq, Show)

data PinLookup = NoPins | Pinned [Text] | LookupFailed
  -- ^ Pinned carries the existing pin-file lines for this host

newtype HostKeyAdoption = HostKeyAdoption
  { hkaAdopt :: SessionId -> MachineName -> SshConfig -> IO AdoptionOutcome }
  -- ^ the SessionId is the EXEC session, used for logging only

data AdoptionState
  -- ^ opaque; process-lifetime; constructed ONCE (Serve / CLI) and shared

newAdoptionState :: IO AdoptionState
newHostKeyAdoption
  :: AdoptionState
  -> SessionId                       -- ^ human-facing (prompt-bound) session
  -> HostKeyAdoptionConfig           -- ^ probe, pinLookup, selfKey, confirm, notify
  -> HostKeyAdoption
```

`HostKeyAdoptionConfig` is a named record (not five positional args) so the
probe/pin/self-key/confirm callbacks cannot be transposed. The public module
exports `HostKeyAdoption (hkaAdopt)` and `AdoptionOutcome (..)` (Workdir matches
on the outcome); the `HostKeyAdoption` constructor stays opaque. The injected
seams live in `Seal.Tools.Exec.HostKeyAdoption.Internal`. The import guard covers
both modules: no `Seal.ISA.Ops.*` may import either.

**Session identity.** The handle closes over the human-facing `SessionId` at
construction. Outcome/decline state, the prompt, and the notice all use that
session. `hkaAdopt`'s `SessionId` is the exec session and is used only in the
log line. This keeps a child/background exec's prompt and state on the parent's
visible session.

### 4.2 Single-flight + terminal outcomes

```haskell
data AdoptionState = AdoptionState
  { asInflight :: MVar (Map FlightKey (MVar AdoptionOutcome))
  , asOutcomes :: MVar (Map (SessionId, MachineName) AdoptionOutcome)
  }

type FlightKey = (MachineName, Text, Int)  -- name, host, port (Ord for Map)
```

`hkaAdopt execSid name cfg` (handle sid = `hsid`):

1. In one `modifyMVar`, look up `(hsid,name)` in `asOutcomes`; if present return
   it. Otherwise get-or-create the `FlightKey` in-flight `MVar` and record leader.
2. Leader: re-check `asOutcomes` under the lock (close the TOCTOU window). If a
   stored outcome appeared, publish it to the in-flight `MVar` and remove the
   flight, then return it. Otherwise run the guarded adoption (§4.3). Publish +
   insert terminal outcome (if any) + remove in-flight in one lock operation.
   `bracket` **always** removes the in-flight entry and publishes a failure
   (`ProbeFailed` for probe-phase, `AppendFailed` for append-phase) on
   exception, so waiters never park forever.
3. Waiter: `readMVar` the leader's outcome; if terminal (`Declined`, `TimedOut`,
   `DifferentKey`, `SelfKeyRefused`), insert it under its own `(hsid,name)`;
   return. `Adopted` is not stored; `ProbeFailed`/`AppendFailed` are retryable
   and not stored.

Stored terminal outcomes: `Declined`, `TimedOut`, `DifferentKey`,
`SelfKeyRefused`. `Adopted` is durable via the pin file. A new session may
prompt again. `FlightKey` includes host/port so re-pointing a machine name does
not join a stale flight; a stored terminal outcome is per `(session,name)` and
applies to the name's current host (documented).

### 4.3 Guarded adoption (leader)

1. **Pin lookup** `ssh-keygen -F <lookup-name> -f <known-hosts>`:
   - `ssh-keygen -F` exits **0** when the host is found → `Pinned lines`.
   - It exits **1** when the host is not found — for an absent, empty, or
     non-matching file. Before running it, check the file: absent → `NoPins`;
     present-and-readable + exit 1 → `NoPins`; present-but-unreadable / launch
     error / any other exit → `LookupFailed` → `ProbeFailed` (fail closed).
     This is what lets a second new machine be adopted after a first one is
     pinned (the shared file now exists).
   `<lookup-name>` is `host` (port 22) or `[host]:port`. Lines beginning
   `@revoked`/`@cert-authority` are marker lines: a `@revoked` match for this
   host fails closed (`DifferentKey`), and markers are not treated as key blobs.
2. **Probe** `ssh-keyscan -T 10`; parse the `SHA256:...` token from
   `ssh-keygen -lf` for the prompt. Probe returns one `HostKeyInfo` **with the
   key type and the key blob carried as structured fields** (`hkiKeyType`,
   `hkiKeyBlob`), not only the raw line. The structured blob is what the guard
   and the pin comparison use.
3. If `Pinned lines`: extract key blobs from the `ssh-keygen -F` lines with a
   **position-independent** parser (`@revoked`/`@cert-authority` markers fail
   closed; a line whose second token is a key type is `host type blob`, else
   `type blob`). Compare the probed `hkiKeyBlob` with the pinned blobs.
   - equal → run the self-key guard on `hkiKeyBlob` (defence in depth); if it
     is the harness's own key → `SelfKeyRefused`; otherwise `Adopted` (another
     access pinned it, e.g. the just-pinned race); no prompt, no append.
   - different → `DifferentKey`, never prompt.
   - probe failed on this branch → `ProbeFailed`.
4. If `NoPins`: **self-key guard** `isSelfKeyBlob defaultHostKeyPaths
   (hkiKeyBlob info)` → `SelfKeyRefused` (no prompt/append). The guard consumes
   the structured blob, so a hostname such as `ssh-gateway.example.com` (whose
   first token looks like a key type) cannot defeat blob extraction.
5. **Confirm**: `Confirmed` → append this one key line, `notify`, `Adopted`;
   `Rejected` → `Declined`; `ConfirmTimedOut` → `TimedOut`.

Pinning exactly the displayed/confirmed key matches the frozen singular prompt,
the single-key `HostKeyInfo`, and the existing `isSelfHostKey` contract. A later
different key type is caught by the step-1/3 comparison (`DifferentKey`), never
adopted. If OpenSSH later negotiates a different key type than the pinned one,
the connection fails closed and the operator re-confirms; documented.

### 4.4 Confirm adapters

Shared fail-closed parser: `parseTrustReply` (trimmed, case-insensitive) accepts
`y|yes|trust|trust this key` → true, `n|no|reject|reject this key` → false;
anything else is `Rejected`. Option labels are exactly `Trust this key` /
`Reject`, so a web button or chat numbered reply still parses.

**Web/chat** (`mkHostKeyAdoptionWeb` lives in `Seal.Gateway.Send`, which already
imports the capability — no cycle):

- Run `askHumanWithOptions` in a **keep-alive `async` worker**. Its notify
  callback broadcasts `BeAsk sid {id, question, options}` **and** puts the
  `AskId` into an `MVar` handshake. Wait for the id (bounded, so a throwing
  notify cannot hang the turn), then race `wait` against the timeout (default
  120 s; injectable micros for tests).
- On timeout: `cancelAsk`. If it returns true → `ConfirmTimedOut`, broadcast
  `BeAskResolved sid qid "timeout"`, drain the worker (it returns
  `AoCancelled`). If it returns false (answered at the deadline) → `wait` for
  the answer and honour it. `Left AoTimedOut` → `ConfirmTimedOut`;
  `Left AoCancelled` (Cancel/Escape) → `Rejected`.
- Never use `System.Timeout.timeout` to kill the ask (it would drop a
  last-moment answer and can leave a ghost pending entry).

**CLI**: a direct haskeline prompt (`runInputT`/`getInputLine`, same settings as
`ccPrompt`) preserving `Maybe Text`. A pure `cliConfirmOutcome :: Maybe Text ->
ConfirmOutcome` owns the mapping: `Nothing` (EOF) → `ConfirmTimedOut`; empty
Enter → `Rejected` (the prompt's default No); unparseable non-empty →
`Rejected`. The bounded wait (default 120 s, injectable micros for tests) wraps
the read; if haskeline is not interruptible, the worker is abandoned and the turn
still fails closed (documented).

### 4.5 Notice

On `Adopted`, `notify` shows `pinned host key for machine "<name>".`:
- CLI: `ccShowHuman`.
- Web/chat: broadcast a synthetic recorded-entry frame (`BeEntryRecorded` with a
  stable id) so the focused session shows the line. It is **not** appended to
  disk (the turn's transcript daemon owns `conversation.jsonl`; a direct append
  would double-write — see round-3 finding). Persisting the notice is a
  follow-up. Wrap notify in `try`/log: a notice failure never flips `Adopted`
  into a failure after the key is pinned.

## 5. Shared remote-bootstrap path

```haskell
data WorkdirError
  = WdMkdirFailed FilePath Text
  | WdRemoteMkdirFailed ExecError
  | WdInvalidMkdirCommand
  | WdInvalidSessionId Text
  | WdNotUnderWorkdirsRoot FilePath

ensureRemoteWorkdirAdopting
  :: RemoteRunner -> Maybe HostKeyAdoption -> SessionId -> MachineName
  -> SshConfig -> IO (Either RemoteBootstrapFailure Text)

data RemoteBootstrapFailure
  = RbHostKeyNoHuman | RbHostKeyTimedOut | RbHostKeyNotTrusted
  | RbHostKeyChanged MachineName | RbSelfKeyRefused MachineName
  | RbProbeFailed | RbAppendFailed | RbUnreachable | RbWorkdirFailed
```

Flow: `ensureRemoteSessionWorkdir`; on `WdRemoteMkdirFailed e`:

- `e == ExecHostKeyUnknown`, `Just hka` → `hkaAdopt`; map outcomes
  `Adopted` → retry **once**. The retry failure is mapped directly and never
  re-enters adoption: `ExecHostKeyMismatch` → `RbHostKeyChanged`,
  `ExecHostKeyUnknown` → `RbProbeFailed` (the pin was written but the retry
  still failed closed), other → `RbUnreachable`/`RbWorkdirFailed`. Other
  outcomes: `Declined` → `RbHostKeyNotTrusted`,
  `TimedOut` → `RbHostKeyTimedOut`, `DifferentKey` → `RbHostKeyChanged`,
  `SelfKeyRefused` → `RbSelfKeyRefused`, `ProbeFailed` → `RbProbeFailed`,
  `AppendFailed` → `RbAppendFailed`.
- `e == ExecHostKeyUnknown`, `Nothing` → `RbHostKeyNoHuman`.
- `e == ExecHostKeyMismatch` → `RbHostKeyChanged`, never adopt.
- else → `RbUnreachable` / `RbWorkdirFailed`.

`mkSessionExec`, `mkSessionExecFor`, and `bootstrapMachine` use the helper.
The helper takes an operator-log sink (`Text -> IO ()`, default `globalLogIO`) so
the descriptive host/pin-path detail (including the changed-key remediation) is
log-only and testable; the model text comes only from `RemoteBootstrapFailure`.

### 5.1 Threading

```haskell
withFullRouting
  :: SealPaths -> MachineRegistry -> SessionId -> RemoteRunner
  -> Maybe HostKeyAdoption -> Maybe MachineName -> SessionExec -> IO SessionExec

bootstrapMachine
  :: SealPaths -> MachineRegistry -> SessionId -> RemoteRunner
  -> Maybe HostKeyAdoption -> MachineName -> CloneDeps
  -> IO (Either MachineError (UntrustedIO, CloneDeps))
```

## 6. Fail-closed execs carry a typed routing

- `mkFailedRouting :: MachineName -> MachineError -> MachineRouting` in
  `Seal.Tools.Exec.Machine` (pure; `_mrResolve = \_ -> pure (Left err)`;
  selectable is `SelLocal` for `local`, else `SelMachine name`).
- `failClosedSessionExecWithMachineError :: CloneDeps -> MachineName ->
  MachineError -> SessionExec` uses the stub handle +
  `mkTestUIOEnvWith stub deps (mkFailedRouting name merr)` + the workdir stub,
  and **sets `seWorkspaceRoot = failClosedRoot`** so `withFullRouting`
  (`Workdir.hs:371`) leaves the routing intact and the exec is never memoized as
  a success.
- `mkTestUIOEnvWith` is added to the `REMOTE_ONLY_UNTRUSTED` import branch in
  `Workdir.hs` (the helper itself is not CPP-gated).
- Dispatch resolves the failed slot and renders `renderMachineError` — the exact
  `<OP> failed:` shape.

Failure mapping (content-free; reason fragments omit the final period, which
`MachineUnreachable` adds):

| Failure | `MachineError` | Body |
|---|---|---|
| no human / timeout | `MachineUnreachable nm UrHostKeyUnknown` | `its host key is not confirmed. Confirm it from an interactive session` |
| human refused | `MachineHostKeyNotTrusted nm` (new) | `the host key for execution machine "nm" was not trusted. The machine is unusable until its key is confirmed.` |
| changed | `MachineHostKeyChanged nm` | `host key for "nm" does not match the key recorded previously. This can mean the machine was rebuilt, or that something is intercepting the connection. Seal will not connect.` |
| self-key | `MachineUnreachable nm UrSelfKeyRefused` (new) | `its host key is this machine's own key` |
| probe failed | `MachineUnreachable nm UrProbeFailed` (new) | `its host key could not be probed` |
| append failed | `MachineUnreachable nm UrHostKeyNotRecorded` (new) | `its host key could not be recorded` |
| unreachable | `MachineUnreachable nm UrConnectFailed` | existing |
| workdir | `MachineUnreachable nm UrBootstrapFailed` | existing |

Only `MachineUnreachable` appends the terminal period, so its reason fragments
above are period-free. The full-body constructors (`MachineHostKeyNotTrusted`,
`MachineHostKeyChanged`) carry their own terminal period, as shown in the
frozen copy.

Retryable failures (`RbProbeFailed`, `RbAppendFailed`) are **not memoized** in
the routing slot: `resolveVia` skips caching `MachineUnreachable _ UrProbeFailed`
and `MachineUnreachable _ UrHostKeyNotRecorded`, so a same-session retry can
succeed. Every other failure stays memoized (one attempt per session), preserving
the dead-machine cost model.

Config-level failures with no machine name (unreadable `machines.toml`, invalid
session id) keep the reason stub with a content-free string (`execution machine
configuration could not be read`); details are logged. `MachineGone` (which has
a name) uses the typed constructor. Other `MachineUnusable`/`MachineGone`
renderers that name `~/.seal/...` are PRE-EXISTING follow-ups (§12).

## 7. Wiring

### 7.1 Web and chat

`SendDeps` field:

```haskell
sdHostKeyAdoption :: Maybe (SessionId -> IO HostKeyAdoption)
```

`Serve` creates **one** `AdoptionState` (`adoptionState <- newAdoptionState`)
and binds `sdHostKeyAdoption = Just (mkHostKeyAdoptionWeb adoptionState paths
broker store)`. The factory takes the human-facing session:

```haskell
mkHostKeyAdoptionWeb
  :: AdoptionState -> SealPaths -> Maybe StreamBroker -> AskReplyStore
  -> SessionId -> IO HostKeyAdoption
mkHostKeyAdoptionWebWithProbe
  :: AdoptionState -> SealPaths -> HostKeyAdoptionConfig
  -> Maybe StreamBroker -> AskReplyStore -> SessionId -> Int -- timeout micros
  -> IO HostKeyAdoption
```

`mkWebTurnDeps :: SendDeps -> SessionId -> IO TurnDeps`; it resolves the factory
for the request's session and stores the handle in `tdHostKeyAdoption`. Child/
background turns inherit the parent's `TurnDeps`, so their prompt/notify/state
target the parent's visible session. Because the state is shared, refusals
persist across turns for the same session and concurrent sessions dedupe on the
same `FlightKey`.

Call-site/test updates: `Send.hs:432,769,794,870,1044` (all have a sid), and
`SendSpec`/`ApiSpec` `mkWebTurnDeps` calls. Test `SendDeps` records that set
`sdHostKeyAdoption = Nothing` still typecheck.

Chat channels (Telegram/Signal) are HTTP/WS clients of this gateway, not a
separate turn path: they receive `BeAsk` on the session stream and answer via
the same `AskReplyStore`, so no `ChannelDeps` adoption field is needed.

### 7.2 CLI

One `AdoptionState` per CLI process. The turn handlers (`plainHandler`, the
`/call` dispatcher, and `bgRunner`) build a handle **per active session** from
that state (`mkHostKeyAdoption state activeSid cliConfig`), mirroring the web's
per-session binding. So a refusal in one CLI session does not suppress the
prompt in a `/new` session (requirements: a new session may prompt again).
`/bg` uses the same terminal, bound to the active foreground session.

### 7.3 Read-only endpoints

`API.hs:2151` builds the exec **directly** with `mkSessionExecFor ... Nothing`
(not `cachedSessionExec`), so a read-only `/agents` cannot poison the shared exec
cache with a no-adoption routing. The scan cache is still used. Test: pinned
session machine + `/agents` first, then a cross-machine call to an unpinned
machine still prompts/pins.

### 7.4 Background / idle wake

Inherit the parent-bound handle. No human → the adapter times out → `TimedOut` →
fail closed and store the terminal outcome for the parent session. At most one
bounded wait per machine per session.

## 8. UX

- Prompt: frozen `buildAdoptionPrompt`; the web question element gets
  `white-space: pre-wrap` and a monospace block so the aligned four-line copy
  and fingerprint render correctly (frontend test).
- Notice: one line on approval (web/chat transient entry, CLI print).
- Refusal / no-human / changed / self-key / append bodies are the exact strings
  in §6; a same-session retry returns the stored outcome and the same body.
- Web Cancel/Escape = refusal; CLI empty Enter = refusal; CLI EOF = no-human.

## 9. Security

- Adoption only after `Confirmed`; timeout/refusal never writes.
- Host-level pin lookup before prompt; typed `LookupFailed` fails closed; a
  differing key (including a different type) is `DifferentKey`, never adopted.
  A just-pinned key is compared and treated as `Adopted` (no re-prompt).
- Self-key guard runs on the exact key that will be pinned.
- Pin file written only by the harness-level capability; constructor opaque;
  seams in `Internal`; import guard covers both modules.
- Model-facing bodies typed and content-free (§6); host/user/key/pin path are
  log-only; changed-key text is path-free per amendment.
- Timeout cancels the pending ask (`cancelAsk` + `BeAskResolved`) without
  killing the worker; a last-moment answer is honoured.
- Single-flight keyed by machine+host+port, shared process-wide; per-session
  terminal outcomes bound retries; prompt storms bounded.
- `StrictHostKeyChecking=yes` + pinned `UserKnownHostsFile` unchanged.
- `ssh-keyscan`/`ssh-keygen` fixed argv; `ssh-keyscan` gets `--` before the
  host; `ssh-keygen -F` takes the host as its `-F` argument.
- Known limitation: an aborted turn does not cancel an in-flight trust prompt
  (adoption precedes the abort wrapper); the prompt is bounded and the pin is
  only written after approval. Recorded as follow-up; no pin occurs without a
  human `Confirmed`.

## 10. Test plan (TDD; sub-second, no network)

| Requirement / Done-when | Test |
|---|---|
| DW1 web prompt/approve/pin/run | `SendSpec`/`ApiSpec`: injected probe + sequenced fake runner; `BeAsk`; answer with the real label `Trust this key` → pinned + turn proceeds |
| DW2 CLI + chat | CLI: `y` → pin, empty Enter → refusal, EOF → no-human, timeout; chat numbered reply resolves to label → pin; `cliConfirmOutcome` pure mapping + injectable micros |
| CLI /new | refusal in session A; a `/new` session B prompts again (per-session handle, one shared state) |
| DW3 `/machines` = hand-edit | one machine via `/api/machines`, one via TOML; both prompt/pin identically |
| DW4 refusal + no re-prompt | `Declined` → no append, exact `MachineHostKeyNotTrusted`; second call stored, confirm not called |
| DW5 timeout/no-human + no re-prompt | injected timeout → `TimedOut`, keep-alive worker drained, `cancelAsk`, `BeAskResolved "timeout"`, second call stored; chat after timeout starts a turn |
| DW6 changed key | pin lookup `Pinned` + probe different → `DifferentKey`, confirm not called, exact path-free body; second call same |
| DW7 pinned never prompts | existing matching pin → workdir succeeds; adoption not called; later session same |
| DW8 concurrent one prompt | two threads, barrier in fake confirm; confirm once; both `Adopted`; refusal variant both `Declined`; same + cross-session; **just-pinned race**: second `hkaAdopt` after leader completes → `Adopted` |
| DW9 agent cannot approve | import guard public + Internal; constructor non-export; `UIOEnv` has no field |
| self-key | guard True → `SelfKeyRefused`, no append, no confirm |
| notice | broadcast exactly once on `Adopted`; not on refusal/timeout; notify exception still `Adopted` |
| `/agents` | `GET` on unpinned machine → no `BeAsk`, no pin, no block, no cache write; later cross-machine call adopts |
| fingerprint | `computeFingerprint` parses `SHA256:...`; prompt exact |
| pin lookup | production lookup (`queryPinnedHost`/pure `(fileState, exitCode) -> PinLookup`): pin machine A (file now exists), then first access to B → `NoPins` → prompt; exit 0 → `Pinned`; absent file → `NoPins`; present-but-unreadable/other exit → `LookupFailed`; hashed `known_hosts`, `[host]:port`, IPv6 lookup; `@revoked` → fail closed |
| parser | `parseTrustReply` labels, y/yes/n/no, empty, whitespace/case, garbage → fail closed |
| structured blob | `HostKeyInfo` carries `hkiKeyBlob`; `isSelfKeyBlob`; a hostname starting `ssh-`/`rsa-`/`sk-`/`ecdsa-` still extracts the real blob; pinned-matching own key → `SelfKeyRefused` |
| shared state | two per-session handles share one `AdoptionState` (cross-session DW8) |
| exact strings | refusal, no-human, changed, self-key, append; no host/`~/.seal`/key in model text; one trailing period |
| frontend | pre-wrap/monospace renders four-line prompt; `ask_resolved "timeout"` dismisses |

Existing tests updated: `HostKeyAdoptionSpec` (IO API/outcomes/state),
`SelfKeyGuardSpec`, `Tools/Exec/MachineSpec` (`MachineHostKeyChanged`,
`UrHostKeyUnknown`, the exhaustive `UnreachableReason` enumeration, and the new
`UrSelfKeyRefused`/`UrHostKeyNotRecorded` copy), `ISA/Ops/MachineSpec`
(`MachineHostKeyChanged`, new `MachineHostKeyNotTrusted`), `ExecErrorMappingSpec`
(new constructors), `WorkdirSpec`, `ApiSpec`/`SendSpec` (`sdHostKeyAdoption`
factory type + `mkWebTurnDeps` IO), `ApiTestHarness` SendDeps record,
`CapabilityScopingWorkdirFsFailSpec` (import guard). `HostKeyAdoption.Internal`
is added to the library `exposed-modules`/test `other-modules` per the repo
module recipe.

## 11. Risks / breaking changes

| Risk | Mitigation |
|---|---|
| Prompt blocks a turn | Bounded adapter timeout → fail closed |
| Child/background no listener | Parent-bound handle + shared state, timeout, stored outcome |
| Ghost ask / lost late answer | Keep-alive worker, `cancelAsk`, honour answer if cancel loses |
| Changed-key type confusion | Host-level typed pin lookup + probe comparison |
| Model error leak | Typed mapping + exact-string tests; log-only details |
| `sdHostKeyAdoption` / `mkWebTurnDeps` signature change | `Nothing` still typechecks in tests; production binds the factory; call sites updated |
| IO constructors / shared state | Created once in `Serve`/CLI; mechanical call-site migration |
| Notice not persisted | Transient broadcast now; persistence follow-up; requirement only says "shown" |
| Abort during prompt | Bounded wait; no pin without approval; follow-up to cancel on abort |
| Single-key negotiation | Fail-closed; operator re-confirms a legitimate key-type change |

## 12. Out of scope / follow-ups

- `/machines` test-connection + pin at create; `seal machine pin` (requirements).
- File-explorer browsing of an unpinned machine (requirements out of scope).
- Cross-process single-flight (per-process).
- Persisted approval notice; abort-aware prompt cancellation.
- Chat answer binding is FIFO (`deliverNextAnswerResolvedId`); with more than one
  pending ask in a chat session an answer could bind to the older question. One
  pending ask per session is the current assumption; binding by `AskId` is a
  follow-up.
- Single-key pinning: if OpenSSH later negotiates a different key type than the
  pinned one, the connection fails closed and the operator must re-confirm on the
  machine (documented limitation).
- PRE-EXISTING issues to file: other `MachineError` renderers naming
  `~/.seal/...`; `appendKeyToKnownHosts` mode 0600/symlink hardening;
  `mkSshHost` leading-dash rejection; `askHumanCore` timeout cleanup.
