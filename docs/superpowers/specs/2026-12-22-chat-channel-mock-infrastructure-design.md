# Chat-channel mocking infrastructure — Design

**Requirements**: `docs/superpowers/requirements/2026-12-22-chat-channel-test-fakes-requirements.md`
(operator-approved 2026-12-22, FROZEN).

**Review history**
- **Round 1** — 5 reviewers; Architect and Security timed out, CTO / Designer /
  Product returned CHANGES REQUIRED (15 blockers, all verified and fixed).
- **Round 2** (run on `glm-5.3` after the default review model timed out 11 times)
  — Architect **APPROVE**; Security, Designer, CTO, Product **CHANGES REQUIRED**
  (9 findings, all verified below and fixed in rev 3).
- **Round 3** (same model) — Architect, Security, Designer, Product
  **CHANGES REQUIRED**; CTO timed out. Five findings (4 blockers, 1 minor), all
  verified against source and fixed in rev 4.
- **Round 4** (same model) — Product **APPROVE**; Security, Designer, CTO
  **CHANGES REQUIRED**; Architect timed out. Eight findings, all verified and
  fixed in rev 5.
- **Round 5** (same model) — Security, Designer, CTO, Product **CHANGES
  REQUIRED**; Architect timed out. Ten findings, all verified and fixed in
  rev 6.
- **Round 6** (same model) — Security **APPROVE**, Product **APPROVE**;
  Designer and CTO **CHANGES REQUIRED**; Architect timed out. Six findings,
  all verified and fixed in rev 7.
- **Round 7** (same model) — Designer **APPROVE**, Security **APPROVE**
  (re-verified rev 7 introduced no regression); CTO timed out; Architect has
  timed out in every round since round 2 (where it APPROVED rev 2).
- **Round 8** (same model, five fresh reviewers on rev 7) — Product
  **APPROVE**; Designer, Security, CTO **CHANGES REQUIRED**; Architect timed
  out again (sixth consecutive round). Fifteen raw findings, twelve
  distinct (Designer 5, Security 4, CTO 6; three of the CTO's overlap
  Security's), all verified against source and fixed in this rev; Product
  returned no findings.

- **Round 9** (same model, five fresh reviewers on rev 8) — Product, Architect
  and Security **CHANGES REQUIRED**; Designer and CTO **APPROVE** (4 minor
  findings each). Fifteen raw findings, fourteen distinct (CTO 2 overlaps
  Architect 1), all verified against source and fixed in this rev: a wrong
  per-session claim about the transcript write queue, a missing second flush
  path, a dangling `origin` binding, an unstated "never `gatewayManager`"
  discipline, the required WS token override, a missing class constraint, two
  anchors, a count line, a recipe dependency triple; two of them widen an
  existing §6 row. Architect broke its six-round timeout and confirmed the facade
  assembly, the deny arm, the bind-first ordering and the visibility plan
  exact; CTO called it "the first revision where I could not break a
  mechanism".

- **Round 10** (same model, five fresh reviewers on rev 9) — Designer,
  Security and CTO **CHANGES REQUIRED**; Architect and Product timed out.
  Four findings, two of them defects in rev 9's own text: §3.7's
  `CompletionResponse` anchor was `:284` (`Usage`) not `:295`; the "never
  `tgManager`" sentence round-9 row 5 promised for §3.7 never landed; §4.3's
  added WS assertion was not executable as worded (a plain inbound message
  opens no WS connection); and §6 row 8's range stopped one line short of
  the `show ex` at `:650`. All four fixed here. Security found no new
  trust-boundary problem; CTO's judgement: "nothing else in the document
  needs another round".

**Status**: rev 10 — **not formally passed**: at 10 rounds all five reviewers
have not APPROVED the same revision. Rounds 9 and 10 have each found only
defects in prose (anchors, a missing sentence, a range) — no round has
contradicted a frozen requirement or changed a mechanism since round 4, and
round 10's reviewers confirmed the mechanism-level changes of rev 9 correct
against source. The operator decides whether to accept rev 10 and move to the
TDD plan.

**Scope**: `seal-harness.cabal`, `src-chat-channels` (two constructors + their
callers), `Seal.Command.Serve` (three call sites + one export), the `Makefile`
lint glob, the recipe doc, and a new public sub-library in `seal-harness`. No
gateway behaviour change, no frontend change, no in-tree test added or edited.

---

## Round-2 triage

| # | Finding | Reviewer | Bucket | Action in rev 3 |
|---|---|---|---|---|
| 1 | "There is no narrower mechanism" for module reachability is false — a `reexported-modules` shim exists, so the 16-module widening was justified on a false uniqueness claim | Security 2, Product | IN SCOPE | §0.2 rewritten: the shim is named as the alternative, and the choice is a stated trade-off, not a uniqueness claim |
| 2 | `seal-gateway-types` visibility is unjustified and self-contradictory ("costs nothing" vs §6.2 "real, permanent cost") | Security 1, Product | IN SCOPE | §0.2: **dropped**. Measured: the suite needs no direct `seal-gateway-types` dependency (see §0.3) |
| 3 | The facade's local-execution posture is undocumented and unconfigurable; `sdTmuxRunner = mkRealTmuxRunner` is a real tmux runner outside the temp tree | Security 3 | IN SCOPE | §3.3: `tgoUntrustedExec` option, fail-closed `sdTmuxRunner` and `sdRemoteRunner` (the `Deny` arm is corrected in rev 4 — round-3 #1-#3) |
| 4 | "A request without the token gets `AuthSetupRequired`" is false for the three `unconfiguredAllow` auth paths; `mintFor` mints for `AccessUnconfigured` too; the token source is unnamed | Security 4 | IN SCOPE | §3.3 corrected; `naServiceToken` named; `mintFor` statement fixed |
| 5 | The wait→read contract between `tgAwaitTurn` and `tgTranscript` is unspecified (is the transcript durable on disk when `sdTurnComplete` fires?) | Designer 1 | IN SCOPE | §3.4: the guarantee is established from source and stated (acked writes fsync before `sdTurnComplete`; the async case is scoped in rev 4 — round-3 #4) |
| 6 | The assertion keys (`"channel"`, `"userId"`) and which entry direction carries them are never named | Designer 2, Product | IN SCOPE | §3.4 names them, with the request-only fact |
| 7 | `tgTranscript`'s `model` / `fallbackTs` arguments are unmentioned | Designer 3 | IN SCOPE | §3.4: read per call from the `SessionMeta` |
| 8 | `tgAwaitTurn` queue semantics (FIFO, stale entries, drain) unstated | Designer 4, Product | IN SCOPE | §3.4 |
| 9 | **The port is needed before the bracket that provides it** (`withApplicationSettings` evaluates `mkApp` before binding) — the same defect class round 1 was rejected for | CTO F1 | IN SCOPE | §3.3: bind **first** with `openFreePort`, build the deps with the real port, serve on that socket with `runSettingsSocket` |
| 10 | The triage table miscounts itself ("two CONSTRAINT CORRECTIONs" — there is one) | CTO F2 | IN SCOPE | this table's counts are stated below and checked |
| 11 | `ApiTestHarness.hs:657` → `:644`; cabal `:452`/`:519` → `:451`/`:525` | CTO F3, Security, Architect | IN SCOPE | fixed wherever cited |
| 12 | `defaultTestGatewayOptions` has no default for `tgoScript`; `tgScript` pop semantics unspecified | Product | IN SCOPE | §3.2: `tgoScript` defaults to `[]`; pop is `atomicModifyIORef'` FIFO, exhausted → the `done` reply |
| 13 | The §3.2 snippet binds `watchState` from nowhere | Architect 3, Product | IN SCOPE | §3.2: `newWatchState` (exported from the now-public `Loop`) |
| 14 | The facade must build a server-side `Seal.Gateway.Config.GatewayConfig` for `gatewayManager` | Architect 4 | IN SCOPE | §3.3: named, with the two fields it needs |
| 15 | `tgManager` must be pinned to `gatewayManager`, or the one-stamping-site decision is void | Product | IN SCOPE | §3.3: `tgManager = gatewayManager …`, stated |
| 16 | The facade's own imports (~35 main-library modules) were never checked for reachability | CTO (observation) | IN SCOPE | §0.3: measured and recorded |
| 17 | Telegram `getUpdates` leaks `show ex` on a token-bearing URL (`Telegram.hs:770`) | Security 5 | PRE-EXISTING | to be filed as an issue; one line in §6 |
| 18 | The in-tree `PATH` shim in `SignalAdapterSpec` stays | Security 6 | PRE-EXISTING | follow-up recorded in §6; conformance with the frozen requirements ("specs stay as they are") |

Counts: 16 IN SCOPE (all fixed in rev 3), 2 PRE-EXISTING, 0 CONSTRAINT
CORRECTION, 0 NEW REQUIREMENT. (A finding that contradicts a frozen constraint
is corrected in the design; none of these did.)

---

## Round-3 triage

| # | Finding | Reviewer | Bucket | Action in rev 4 |
|---|---|---|---|---|
| 1 | `sdAutonomy = Locked` names a constructor that does not exist (`AutonomyLevel = Full \| Supervised \| Deny`, `Policy.hs:18`) | Architect, Security, Product | IN SCOPE | §3.3: `Deny` |
| 2 | `TestExecDeny`'s guarantee is false: `Deny` sends an untrusted opcode to the human confirmation gate (`Agent/Loop.hs:864-906`), not a denial; and `sdIsRemote = False` pinned unconditionally forecloses the codebase's real no-local-executor mechanism (`Serve.hs:733`) | Architect, Security | IN SCOPE | §3.3: the deny arm now derives `sdIsRemote` from the option and uses a fail-closed `sdRemoteRunner`; the honest `Deny` semantics are stated separately |
| 3 | The default arm leaves the **real** remote runner armed: `sdRemoteRunner = Nothing` → `mkRealRemoteRunner` (`API.hs:3330`), whose `sshMuxBaseDir` is an `unsafePerformIO` on `getHomeDirectory` that creates `~/.seal/ssh-mux` (`Remote.hs:198-208`, `:259`). Contradicts Done-when 9 | Security | IN SCOPE | §3.3: `sdRemoteRunner` is `Just (mkFakeRemoteRunner (Left ExecRemoteRequired))` in **both** arms |
| 4 | §3.4 overclaims: `itwRecordAsync` is also used for Trusted/Audited invocation entries (`Dispatch.hs:153`, `:160`), so "the one entry that is not acked is the user-message entry" is false and an assertion on tool evidence after a failed turn can be unreliable | Designer | IN SCOPE | §3.4: the guarantee is restated to cover acked entries and async entries flushed by a later acked write; the failure case is called out |
| 5 | §3.1 omits `network` (needed for `Network.Socket.close` on the `openFreePort` bracket); §4.3's proof package lacks `build-depends: seal-harness` and so cannot name `AllowAll` | Architect | IN SCOPE | §3.1 and §4.3 fixed |
| 6 | `gatewayManager logger (gatewayConfig port)` — no such function; `defaultGatewayConfig` is a record, not a function of the port | Product | IN SCOPE | §3.3: record literal |
| 7 | `sdRepeatReg` named with no value | Security | IN SCOPE | §3.3: `newSessionRepeatRegistry` |

Counts: 7 IN SCOPE (all fixed in rev 4), 0 PRE-EXISTING, 0 CONSTRAINT CORRECTION,
0 NEW REQUIREMENT. Two round-2 PRE-EXISTING items remain carried in §6 (rows 8-9).

---

## Round-4 triage

| # | Finding | Reviewer | Bucket | Action in rev 5 |
|---|---|---|---|---|
| 1 | `adMkSessionExec = Nothing` leaves a **second** `mkRealRemoteRunner` site armed: `handleSessionAgents` calls `cachedSessionExec … mkRealRemoteRunner …` at `API.hs:3272`, ignoring `sdRemoteRunner`, so the "nowhere to go" guarantee is false on a route the facade serves | Security F1 | IN SCOPE | §3.3: `adMkSessionExec = Just (\sid -> … mkFakeRemoteRunner …)` — the seam the design already names |
| 2 | `~/.seal/ssh-mux` is created by merely **building** an ssh argv: `muxArgs` interpolates `sshMuxBaseDir` (`Remote.hs:183-191`) and `sshExecArgv` calls it unconditionally (`:104`), so the pure builder forces the `unsafePerformIO` CAF. The real invariant is "no machine is configured", which the design never named | Security F2 | IN SCOPE | §3.3: the full force set is named, "no `machines.toml` written" is the stated load-bearing fact, and it is asserted at facade construction |
| 3 | The design never says `newBackends`/`bCronStore`/`newAttachmentStore` take the temp `SealPaths` (a real `~/.seal` resolution would reach them) | Security F3 | IN SCOPE | §3.3: stated — every constructor takes the facade's `SealPaths`; `newBackends :: SealPaths -> ConfigRepo -> EmbeddingBackend -> IO Backends` (`Backends.hs:85`) is the only path-taking one |
| 4 | `tgoAllowLocalhost :: Bool` contradicts the deny table (`TestExecDeny` writes `allow_localhost = False`); under one reading `TestExecDeny` with the default `True` re-enables local execution and voids the deny arm | CTO 1 | IN SCOPE | §3.2: the field is **dropped**. `allow_localhost` is derived from `tgoUntrustedExec` only — one source of truth |
| 5 | The §3.2 channel snippet does not compile (`watchState = newWatchState` is an `IO`; `chan = withSignalChatChannel …` is an unexecuted `IO`) and `runChatChannel` must be forked | Designer 1 | IN SCOPE | §3.2: `watchState <- newWatchState`, `forkIO`, and `allow`/`limit`/`signalTransport` named as the suite's to provide |
| 6 | §3.4 cites the **legacy** `TranscriptHandle` (`:147`, `:173-176`) for the indexed writer's ack; the real anchors are `:217-221`, `:625-652`, fsyncs at `:373-375`/`:402` (three fds); `recordDenialEvidence` is at `Loop.hs:993` not `:987`; the acked-site list under-counts (a successful untrusted call's result is acked at `Dispatch.hs:314`) | Designer 2-3 | IN SCOPE | §3.4 citations corrected; the acked/async lists tightened |
| 7 | The bind snippet binds `ready`/`waitFor` from nowhere | CTO 2 | IN SCOPE | §3.3: `newEmptyMVar`/`putMVar`/`takeMVar` spelled out |
| 8 | `Scope` line omits the `Makefile` and the recipe doc that §5 lists | Product note 1 | IN SCOPE | header fixed |
| 9 | `openFreePort` is cited from the unexposed `.WithApplication` module; it is exported from `Network.Wai.Handler.Warp` — say so, since the same paragraph establishes the module is hidden | Product note 2 | IN SCOPE | §3.3: the export is named |
| 10 | "`checkConfirmation` returns `Right ()` only for `Full`" — also for `mOp = Nothing` (`Loop.hs:867-869`) | Product note 3 | IN SCOPE | §3.3: qualified |
| 11 | `cloneDepsForApiDeps` hardcodes `Clone.cdSshAgent = mkRealSshAgentHandle` (`API.hs:3239`), so `SETUP_REPO` on the test gateway spawns a real `ssh-agent` | Security F4 | PRE-EXISTING | one line in §6; not a Done-when violation |
| 12 | A `tgFlush` acked no-op would close the failed-turn durability residual | Designer 4 | NEW REQUIREMENT | **declined** — not requested; the scoping in §3.4 is honest |

Counts: 10 IN SCOPE (all fixed in rev 5), 1 PRE-EXISTING, 0 CONSTRAINT
CORRECTION, 1 NEW REQUIREMENT (declined) — 12 rows. Carried PRE-EXISTING
items: §6 rows 8-11.

---

## Round-5 triage

| # | Finding | Reviewer | Bucket | Action in rev 6 |
|---|---|---|---|---|
| 1 | `handleMachineTest` (`POST /api/machines/:name/test`) hardcodes `mkRealRemoteRunner` twice (`API.hs:2977`, `:2978`), ignoring `sdRemoteRunner` and `adMkSessionExec` — so "no ssh argv is ever built" is false on a route the facade serves, and it builds the argv from the request, so the empty-machines invariant does not foreclose it | CTO F1 | IN SCOPE | §3.3: the claim is narrowed and this route recorded as an inherited residual; §6 row 12 |
| 2 | The `machines.toml` assert names `<tmp>/config/machines.toml`, but `machinesFilePath paths = spHome paths </> "machines.toml"` (`Paths.hs:166-167`), i.e. `<tmp>/home/machines.toml` — the assert could never fire; and a construction-time assert cannot catch a test-side write | Security 1 | IN SCOPE | §3.3: path corrected, scope of the assert stated honestly, residual scoped |
| 3 | The constructor list calls `newUiStateHandle` path-free; it takes `SealPaths` (`UiState.hs:135`) | Security 2, Product 2 | IN SCOPE | §3.3: regrouped |
| 4 | `mkFakeSessionExec` is a helper defined nowhere | Security nit, Product 3 | IN SCOPE | §3.3: the real spelling (`cachedSessionExec … mkFakeRemoteRunner …`) |
| 5 | The fsync anchors `:373-375`/`:402` are wrong; actual `fileSynchronise` calls at `Handles/Transcript.hs:380`, `:381`, `:401` | Designer 1 | IN SCOPE | §3.4: corrected |
| 6 | `Machines.hs:664` does not resolve (the module is `Seal.Config.Machines`) | Product 5 | IN SCOPE | §3.3: `Config/Machines.hs:668-673` |
| 7 | The round-4 triage count said 9 IN SCOPE; the table has 10 | Product 1 | IN SCOPE | count line fixed |
| 8 | `race_` around `runSettingsSocket` can return green if the server thread dies before `putMVar ready` | CTO F2 | IN SCOPE | §3.3: `takeMVar ready` is bounded and a dead server fails the call |
| 9 | `mkCloneDepsTurn` (`TurnEngine.hs:1214`) hardcodes `mkRealSshAgentHandle` on the turn path too | Security 3 | PRE-EXISTING | §6 row 10 widened to all three sites |
| 10 | `Loop.hs:459` / `Remote.hs:585` — signature vs definition lines | Product 4 | IN SCOPE | cited as ranges (`:458-459`, `:585-586`) |

Counts: 9 IN SCOPE (all fixed in rev 6), 1 PRE-EXISTING, 0 CONSTRAINT CORRECTION,
0 NEW REQUIREMENT — 10 rows. Carried PRE-EXISTING items: §6 rows 8-12.

---

## Round-6 triage

| # | Finding | Reviewer | Bucket | Action in rev 7 |
|---|---|---|---|---|
| 1 | `race_` needs `async`, which §3.1's stanza does not list (and `common settings` carries no `build-depends`) | Designer F1, CTO 1 | IN SCOPE | §3.1: `async` added |
| 2 | §0.3's reachability enumeration omits `Seal.Tools.Exec.Remote` (`mkFakeRemoteRunner`), `Seal.Tools.Exec.Types` (`ExecRemoteRequired`), `Seal.Security.Policy`, `Seal.Providers.OllamaReadiness`, `Seal.Ingest`, `Seal.Session.Store` — all named in §3.3 | Designer F2 | IN SCOPE | §0.3: list completed; all six verified present in the main library's exposed-modules (cabal `:277`, `:280`, `:262`, `:145`, `:234`, `:241`) |
| 3 | Socket ownership unstated: the bracket closes `sock` after `runSettingsSocket` has served on it | CTO 2 | IN SCOPE | §3.3: warp does the same (`Run.hs:192-201` → `:214-218`), so the bracket mirrors warp's own `runSettings` |
| 4 | `tgoTurnTimeoutUs` now bounds two waits (turn and boot) with only the first documented | Designer F4, CTO 3 | IN SCOPE | §3.2: the field doc names both |
| 5 | `:2967` should be `:2963` for `buildTestSshConfig` | Designer F3 | IN SCOPE | §3.3: corrected |
| 6 | (re-verified, no action) `handleMachineTest` residual, machines.toml path, `newUiStateHandle`, `mkFakeSessionExec` gone, Machines anchor, range citations | Security, Product | — | confirmed by both reviewers |

Counts: 5 IN SCOPE (all fixed in rev 7), 0 PRE-EXISTING, 0 CONSTRAINT CORRECTION,
0 NEW REQUIREMENT — 6 rows. Carried PRE-EXISTING items: §6 rows 8-12.

---

## Round-8 triage

| # | Finding | Reviewer | Bucket | Action in rev 8 |
|---|---|---|---|---|
| 1 | `adSecurityConfig` is `IO (Either Text SecurityConfig)` (`API.hs:288`), not an `IORef` — the row cannot typecheck as written | CTO 1 | IN SCOPE | §3.3 table: `pure (Right secCfg)`, the value the in-tree harness writes (`ApiTestHarness.hs:700`) |
| 2 | "Shared instances" says "exactly ten" then lists 11, and `adBackends` does not exist — `sdBackends` (`Send.hs:181`) is SendDeps-only | CTO 2 | IN SCOPE | §3.3: the backends dropped from the overlap list; the real overlap is the ten named |
| 3 | `newBackends`' third argument (`EmbeddingBackend`) is never named, and `ProviderRuntime` has five fields (`Provider.hs:84-89`) of which the design names three | CTO 3, Security 2 | IN SCOPE | §3.3: `nullEmbeddingBackend` (`Embedding.hs:46`) named and fail-closed; `prOllamaReadiness = \_ -> pure RdPending` and `prCallCounter = newIORef 0` named |
| 4 | §0.3's module enumeration omits five modules §3.3/§3.5 name (`Seal.Core.TurnEngine`, `Seal.Memory.Embedding`, `Seal.Vault.Commands`, `Seal.Security.Adoption`, `Seal.ISA.RepeatDetect`) and lists `Seal.Session.Store` twice under a "~35" header | CTO 4 | IN SCOPE | §0.3: list completed and de-duplicated; all five verified in the main library's exposed-modules (cabal `:138`, `:378`, `:339`, `:180`, `:375`) |
| 5 | `API.hs:3237` is `cdVault`; `cdSshAgent = mkRealSshAgentHandle` is `:3239` | CTO 5, Security 4 | IN SCOPE | corrected in §6 row 10 and the round-4 triage row |
| 6 | `Stream.hs:125-141` stops one line short of `sgAccessControl` (`:142`); the wildcard arm is `:272`, the no-Origin arm `:271`, and `:273` is the allowlist arm | CTO 6, Security 3 | IN SCOPE | §3.3: range `:125-143`; arms `:272` and `:271` |
| 7 | §6 row 12 understates `handleMachineTest`: it makes real outbound egress (`probeHostKeys` → `ssh-keyscan`, `HostKeyAdoption.hs:134`) to a request-supplied host — not only a local `~/.seal/ssh-mux` write | Security 1 | IN SCOPE | §6 row 12 rewritten: the network egress named, mitigations (per-boot bearer token, loopback bind) beside it |
| 8 | `tgoMaxTurns` has no documented meaning — its only stated effect is "writes `config.toml` when `Just`" | Designer 1 | IN SCOPE | §3.2: field doc names `rcMaxTurns` / `defaultMaxTurns` (200) and the clamp (`Config/File.hs:178-182`, `:593-601`) |
| 9 | §3.4's normal-case bullet states the FIFO-flush guarantee with the per-session caveat only in the failed-turn bullet | Designer 2 | IN SCOPE | §3.4: the per-session scoping moved into the normal-case bullet |
| 10 | §3.4 steers a failed-turn assertion at `recordApprovalEvidence`/`recordDenialEvidence` without saying `itwRecordAndAck` can throw (`TranscriptError`, `Handles/Transcript.hs:625-651`) | Designer 3 | IN SCOPE | §3.4: the throw and `tgTranscript`'s `[]`-for-missing-session behaviour stated |
| 11 | `tgTranscript`'s field doc does not say it must be read after `tgAwaitTurn` | Designer 4 | IN SCOPE | §3.2: the field doc carries the ordering |
| 12 | `TestExecLocal`'s name does not say it executes real untrusted opcodes in the test process | Designer 6 | IN SCOPE | §3.2: field doc says so at the type |
| 13 | (verified, no defect) the §3.2 snippet, the 35/37 field tables, the Telegram/Signal enumerations, the deny-arm table, the access-control posture, the durability chain | Product 1-12, Designer 5 | — | confirmed; nothing to change |

Counts: 12 IN SCOPE (all fixed in rev 8), 0 PRE-EXISTING, 0 CONSTRAINT
CORRECTION, 0 NEW REQUIREMENT — 13 rows. Carried PRE-EXISTING items: §6 rows 8-12.

## Round-9 triage

The five reviewers ran on rev 8: Product, Architect and Security returned
CHANGES REQUIRED; Designer and CTO returned APPROVE, each with four minor
non-blocking findings folded in below.

| # | Finding | Reviewer | Bucket | Action in rev 9 |
|---|---|---|---|---|
| 1 | The escalation paragraph mischaracterizes rev 8's own change set: "every round-8 fix is a haddock sentence, a count line or a line anchor" is falsified by its own table — row 7 rewrote §6 row 12 to disclose a new egress residual, row 1 was a type fix, row 3 named two facade values | Product F1 | IN SCOPE | the header now states what the last five rounds actually changed, and names the egress disclosure |
| 2 | §3.4's "the queue and its daemon are per **session**" cites `Handles/Transcript.hs:544-545`, which is the fd-owning bracket's cleanup arm and body lambda — not the queue, and not a session fact | Architect 1, CTO 2 | IN SCOPE | §3.4 rewritten: the queue is per `withIndexedTranscript` invocation (`:338`, daemon forked `:601`), which is per turn bracket (`TurnEngine.hs:1488`), one live per session under the session lock (`Session/Lock.hs:8`) |
| 3 | §3.4 omits a second flush path: the bracket-exit shutdown drain (`Handles/Transcript.hs:478-492`) writes and fsyncs every remaining `ITWrite` before acking `ITShutdown`, and runs before `sdTurnComplete`; queued async writes are lost only when the daemon died (`:567-575`) | Architect 1 | IN SCOPE | §3.4: the drain named; the loss narrowed to the dead-daemon case |
| 4 | §3.3's `BootPlan` literal binds `bpOrigin = Just origin` and no `origin` binding exists anywhere in the document — the class of round-2 #13 and round-4 #7 | Security F1 | IN SCOPE | §3.3: `origin = "http://127.0.0.1:" <> tshow port` written in the literal |
| 5 | The design never says the platform transport must not be given `tgManager` — the one manager the facade hands out is the token-stamping `gatewayManager`, so the obvious wiring sends the gateway's bearer token to the stand-in on every Bot API call. Production states the discipline explicitly (`Serve.hs:390`, `:644`) | Security F2 | IN SCOPE | §3.2 (at `tgManager`) and §3.7: the transport takes a **separate** manager, never `tgManager` |
| 6 | §3.2's snippet overrides `cccStartWs` with the token but no prose says the override is *required*: the default is `startWsClient (gcWsSecure gw) (gcTlsCert gw) Nothing` — no token (`Loop.hs:441`) — and this gateway rejects a tokenless handshake (`Stream.hs:163-170`) | Designer 1 | IN SCOPE | §3.2: the default's tokenless third argument, and the failure an author sees if they drop the override |
| 7 | §3.2's `runChatChannel :: ChatChannelConfig -> c -> WatchState -> IO ()` omits the class constraint | Designer 3 | IN SCOPE | `runChatChannel :: ChatChannel c => …` (`Loop.hs:458-459`) |
| 8 | §4.3's throwaway proof asserts `GET /api/health` 200 only, which does not exercise the token-gated WS handshake that Done-when 4 promises | Designer 2 | IN SCOPE | §4.3: also assert the forked channel's WS connection comes up |
| 9 | §3.7's recipe-contents list omits the external package's `build-depends` triple; it appears only in §4.3 | Designer 4 | IN SCOPE | §3.7: the triple, and why the main library is needed |
| 10 | §3.4 cites `InFlight.hs:103` unqualified, against the sentence's own path-qualified convention | CTO F1 | IN SCOPE | `Transcript/InFlight.hs:103` |
| 11 | §3.3's "overlap on exactly ten values … no `ApiDeps` counterpart" omits an eleventh field-type overlap: `sdHttpManager` (`Send.hs:204`) and `adHttpManager` (`API.hs:329`), both `Maybe Manager` | CTO F3 | IN SCOPE | §3.3: the pair named, with why it needs no sharing (both `Nothing`) |
| 12 | §1.1's "Nine call sites read it" — row 1 (`:209`) passes `telegramApiOrigin` to `tgFetchAttachment`; eight read `telegramApiBase` | CTO F4 | IN SCOPE | §1.1: "nine sites take the origin; eight read the constant" |
| 13 | `Seal/Command/Channel.hs:647-649` builds a token-bearing `getMe` URL and wraps `show ex` into its failure message — a second instance of the §6 row 8 leak class | Security F3 | PRE-EXISTING | §6 row 8 widened to cover both sites |
| 14 | `mkSessionUntrustedIO` (`Session/Workdir.hs:611-616`) hardcodes `mkRealRemoteRunner` with no seam — a fourth site of the class §3.3/§6 enumerate; verified to have no callers | Security F4 | PRE-EXISTING | §6 row 10 widened |
| 15 | the warp-internal claims (`openFreePort`'s loopback bind, `WithApplication.hs:35-48`, `Run.hs:192-201`) could not be re-verified — the nix store ships no warp sources — and the loopback-bind half of §6 row 12's bound carries no file:line | Security, CTO, Architect (disclosure) | CONSTRAINT CORRECTION | the out-of-tree dependency is named beside the claim |

Counts: 12 IN SCOPE (all fixed in rev 9), 2 PRE-EXISTING (both widen an
existing §6 row), 1 CONSTRAINT CORRECTION (out-of-tree source), 0 NEW
REQUIREMENT — 15 rows. Carried PRE-EXISTING items: §6 rows 8-12.

---

## Round-10 triage

The five reviewers ran on rev 9: Designer, Security and CTO returned CHANGES
REQUIRED; Architect and Product timed out (round 10 of 10 for both). Four
distinct findings, all verified against source and fixed in this rev.

| # | Finding | Reviewer | Bucket | Action in rev 10 |
|---|---|---|---|---|
| 1 | §3.7's new `CompletionResponse` anchor is `Seal.Providers.Class:284` — that line is `data Usage`; `data CompletionResponse` is `:295` | Designer C, Security 1, CTO F1 | IN SCOPE | `:295` |
| 2 | §3.7 does not carry the "never `tgManager`" discipline its round-9 row 5 claims; a third-channel author reading only the recipe is never told the platform transport must take its own bare manager | Designer A, CTO F2 | IN SCOPE | §3.7: the sentence added — one line of the recipe's content spec |
| 3 | §4.3's added assertion ("the forked channel's WS connection comes up") is not executable as worded: `cccStartWs` has only two call sites, the background and watch paths (`Loop.hs:784`, `:929`), so a plain inbound message opens no WS connection and the assertion would time out on a correct build | Designer B | IN SCOPE | §4.3: the handshake driven directly — `startWsClient False Nothing (Just token) "127.0.0.1" port (\_ -> pure ())` returns `Right` — with the reason it cannot be driven through the channel |
| 4 | §6 row 8's widened range `Channel.hs:647-649` stops at the `case eReq` line; the `show ex` interpolation it names is at `:650` (again `:654`) | Security 2, CTO | IN SCOPE | `:647-650`, both sites named |
| 5 | (nit, same sentence) §3.2's `WsClient.hs:55-58` cites the haddock that states the 5 s/`Left` behaviour; the code is `:102-104` | Designer (nit) | IN SCOPE | `:102-104` |

Counts: 4 distinct IN SCOPE findings (5 rows; the anchor finding came from
three reviewers), 0 PRE-EXISTING, 0 CONSTRAINT CORRECTION, 0 NEW REQUIREMENT.
No rev-9 mechanism verified wrong: Designer, Security and CTO each confirmed
the queue/drain rewrite, the `origin` binding, the WS token override, the
class constraint, the origin count and the two widened §6 rows against
source; Security found no new trust-boundary problem; CTO's judgement was
"nothing else in the document needs another round".

---

## 0. The shape in one page

Three seams, each a *parameter* instead of a constant, plus the visibility
needed to reach the modules an out-of-tree package must name, plus one library
that owns the gateway assembly.

1. **Telegram origin is a parameter.** `telegramApiBase` (a top-level constant)
   becomes a `TelegramOrigin` passed to every Bot API call. `seal serve` passes
   the constant, so shipped behaviour is identical.
2. **Signal's program is a parameter.** `mkRealSignalChatTransport` takes the
   `signal-cli` program (path + extra argv) instead of hardcoding
   `proc "signal-cli"`. `seal serve` passes today's value.
3. **A public test-support library** (`seal-harness:test-harness`) exports a
   small options record and `withTestGateway`: it builds `ApiDeps` /
   `SendDeps` **inside** `seal-harness`, binds a real gateway on an ephemeral
   port (HTTP + WS on one port, as production does), and hands the caller the
   port, the service token, the token-bearing manager, the scripted provider
   ref, the turn-completion feed, a transcript reader and the `SealPaths`.
4. **`seal-chat-channels` becomes a public sub-library** so an out-of-tree
   package can name `ChatChannel`, both adapters, `runChatChannel`, the parsers
   and both transport records.

### 0.1 Measured constraint: a sub-library is private by default

Cabal 3.16, throwaway package. Depending on a named sub-library of another
package with no `visibility`:

```
Rejecting: proj-0.1.0.0 (library 'kit' is private, but it is required by consumer)
```

With `visibility: public` on the stanza (cabal-version 3.0, which
`seal-harness.cabal` already declares at line 1), the external package built
cleanly. `seal-harness.cabal` today has **no** `visibility` line on any stanza.

### 0.2 Measured constraint: reachability, and the trade-off it forces

Rev 1 claimed "everything else the suite needs is already exposed" — that
conflated `exposed-modules` with `visibility`. Measured against this repo:

```
ext.cabal: build-depends: seal-harness:seal-chat-channels
→ Rejecting: seal-harness-0.1.0.0
    (library 'seal-chat-channels' is private, but it is required by ext)
```

There are **two** ways to make `Seal.Channels.Chat.*` and
`Seal.Gateway.Types.*` usable by an out-of-tree package. Both were measured:

**(a) `visibility: public` on the sub-library** (what this design does for
`seal-chat-channels`). The external package depends on
`seal-harness:seal-chat-channels` and imports the modules directly. Cost: 16
chat-channel modules become a permanent public API, and any module later added
to that stanza is automatically public too.

**(b) `reexported-modules` in `test-harness`** (the narrower alternative). The
public face is exactly the list written out; a module missing from it is a
loud compile error in the suite (the same property §6.1 relies on). Cost: a
hand-maintained list of ~16 module names that must be extended by hand when a
channel module is added.

**Decision: (a).** The list in (b) is the same size as the list in (a) today,
but (b) has to be kept in step by hand by an out-of-tree maintainer who cannot
see a rename land, while (a) is maintained by the compiler. The trade-off is
stated rather than hidden: **this is the operator's call** and the round-2
security finding was correct that rev 2 asserted a false uniqueness.

### 0.3 What is *not* made public, and what was measured for it

`library seal-gateway-types` stays **private** (round-2 finding 2). Two
measurements say it does not need to be public:

1. **The suite never has to name a `seal-gateway-types` type to use the
   channel API.** Measured with a three-library throwaway package: a consumer
   that depends only on the public `chat` sub-library can *call* `Chat.wrap`,
   *construct* `Chat.Cfg`, and *update a record field* whose type mentions a
   type from the private sibling `gw` — all without importing `Gw` (a direct
   `import Gw` is rejected: "a member of the hidden package `pkg:gw`"). What a
   consumer cannot do is name those types in its own signatures.
   The suite's needs are exactly the allowed shape: `withSignalChatChannel`,
   `runChatChannel`, `defaultChatChannelConfig`, `startWsClient`,
   `mkMessageSource`, `mkUserId` — the types they mention (`MessageSource`,
   `ConversationId`, `ServerEvent`, `AllowList`, `UserId`, `ChannelKind`) are
   all *arguments to or fields of* the functions the public library exposes,
   never types the suite writes down itself.
2. The main library already re-exports the same types from its own modules —
   `Seal.Core.AllowList` (`src/Seal/Core/AllowList.hs:21`), `Seal.Core.ChannelKind`
   (`src/Seal/Core/ChannelKind.hs:14`), `Seal.Core.MessageSource`
   (`src/Seal/Core/MessageSource.hs:28`), `Seal.Core.Types` (`SessionId`,
   `ModelId`, … `src/Seal/Core/Types.hs:24`) are all `import`-re-exports of the
   `Seal.Gateway.Types.*` definitions, not copies. If a suite assertion needs
   one, it can import it from there.

**If round 3 finds a type the suite genuinely must name and cannot reach**, the
fix is one line (`visibility: public` on `seal-gateway-types`) and is called
out here as the pre-authorised fallback. Rev 3 does not spend it.

**Measured for the facade's own imports** (round-2 observation, list
completed in round 8): every main-library module the facade imports is already
in the main library's exposed-modules — `Seal.Gateway.{API,Send,Stream,Server,
AccessControl,Setup,StreamBroker,Transcript,Config,Attachments}`,
`Seal.Command.{Serve,Provider,Tab}`, `Seal.Config.{BootPlan,Security,Paths,
Machines}`, `Seal.Session.{Store,Meta,Lock,ExecCache}`,
`Seal.Tools.Exec.{FileExplorer,Abort,Remote,Types}`,
`Seal.Handles.{Tab,Harness,AskReply}`, `Seal.Harness.{Tmux,Registry}`,
`Seal.Providers.{Class,Registry,OllamaReadiness}`, `Seal.Core.{Backends,
TurnEngine}`, `Seal.Memory.Embedding`, `Seal.Security.{Policy,Adoption}`,
`Seal.Vault.Commands`, `Seal.Git.Repo`,
`Seal.SourceControl.{Registry,AgentRegistry}`, `Seal.Tabs`, `Seal.Web.UiState`,
`Seal.Logging.Logger`, `Seal.ISA.{Registry,RepeatDetect}`, `Seal.Ingest`,
`Seal.Channels.Config` — 49 modules, no duplicates. Every one is in the main
library's exposed-modules (the round-8 five: cabal `:138`, `:378`, `:339`,
`:180`, `:375`; the six round-6 named: `:145`, `:234`, `:241`, `:262`, `:277`,
`:280`; the rest were checked in round 2). No `exposed-modules` row is needed
for any of them.

---

## 1. Telegram: the origin becomes a parameter

### 1.1 What is hardcoded today

`telegramApiBase = telegramApiOrigin <> "/bot"` where
`telegramApiOrigin = "https://api.telegram.org"` (`Telegram.hs:185-189`). Nine
call sites take the origin; eight of them read the constant:

| Function | Line | Call |
|---|---:|---|
| `mkRealTelegramChatTransport` | 209 | `tgFetchAttachment mgr telegramApiOrigin token` |
| `getUpdates` | 467 | `… "/getUpdates"` |
| `sendViaApi` | 748 | `… "/sendMessage"` |
| `tgSetCommandsViaApi` | 997 | `… "/setMyCommands"` |
| `tgSendMessageViaApi` | 1045 | `… "/sendMessage"` |
| `tgEditMessageViaApi` | 1075 | `… "/editMessageText"` |
| `tgSendWithKeyboardViaApi` | 1131 | `… "/sendMessage"` |
| `answerCallbackQueryViaApi` | 1159 | `… "/answerCallbackQuery"` |
| `editReplyMarkupViaApi` | 1177 | `… "/editMessageReplyMarkup"` |

Plus the two thin wrappers that delegate to `tgSendMessageViaApi` and so need
the origin threaded: `tgSendWithIdViaApi` (1028) and
`tgSendWithIdSilentlyViaApi` (1035).

### 1.2 The change

A newtype with a smart constructor, so a hand-built origin cannot smuggle a
path, query or userinfo into a URL that also carries the bot token:

```haskell
-- Seal.Channels.Chat.Telegram
newtype TelegramOrigin = TelegramOrigin Text
mkTelegramOrigin :: Text -> Either Text TelegramOrigin
-- only "http://" or "https://" + a non-empty host[:port], no path, no query,
-- no fragment, no userinfo, no trailing slash. Scheme-first, so a leading
-- dash — and therefore option injection — is impossible.
telegramApiOrigin :: TelegramOrigin       -- the production value
```

`TelegramChatTransport` gains **no** field: the origin is captured when the
transport is constructed, as the token and manager already are:

```haskell
mkRealTelegramChatTransport
  :: TelegramOrigin -> Text -> Manager -> IO TelegramChatTransport
```

Every private helper above takes the origin as its argument. `tgSetCommandsViaApi`
— which `Serve` calls directly, not through a transport field — gains it
explicitly:

```haskell
tgSetCommandsViaApi :: Manager -> TelegramOrigin -> Text -> [BotCommand] -> IO (Either Text ())
```

This is the easiest site to miss: the command menu is registered by `Serve`, so
a test that drives a transport against a fake Bot API still reaches
`api.telegram.org` unless this signature changes too. No spec calls it
(`TelegramCommandsSpec.hs:4` says so).

### 1.3 No in-tree spec edits

To satisfy "the existing channel specs keep passing unchanged":

- `tgFetchAttachment :: Manager -> Text -> Text -> Text -> IO (Either Text ByteString)`
  keeps its signature, `mkTelegramOrigin`-ing its argument and returning `Left`
  on a bad origin. `TelegramFetchSpec` passes `"http://127.0.0.1:<port>"`, which
  the smart constructor accepts, so the spec is unchanged.
- `mkRealTelegramChatTransport`'s only in-tree caller is `Serve.hs:1236`
  (verified), so it takes the origin directly.
- `tgSetCommandsViaApi`'s only caller is `Serve.hs:1245` (verified), so it takes
  the origin directly.

Result: **no file under `test/` is edited.**

### 1.4 What does NOT change

- No env var, config key or flag. `seal serve` passes `telegramApiOrigin`.
- `TelegramChatTransport`, `TelegramChatChannel`, `parseTelegramUpdate`, the
  two-step `getFile`+download, and the token-redaction rules in
  `tgFetchAttachment` / `logFetchFailure` — redaction runs on the value the
  function holds; moving the origin into an argument does not widen what
  reaches a log line.
- An `http://` origin is accepted because a loopback stand-in needs it. No
  config path can select one: the production value is the constant.

---

## 2. Signal: the program becomes a parameter

### 2.1 What is hardcoded today

`mkRealSignalChatTransport` (`Signal.hs:158-166`) runs `probeSignalCli`
(`signal-cli --version`, `:360`), then `proc "signal-cli" ["--output=json",
"--trust-new-identities=always", "-u", account, "jsonRpc"]`. The in-tree
ordering test works around it by writing a shim into a temp dir and prepending
to `PATH` (`SignalAdapterSpec.hs:495-509`) — a process-global mutation.

### 2.2 The change

```haskell
-- Seal.Channels.Chat.Signal
data SignalCliProgram = SignalCliProgram
  { scpPath :: !FilePath   -- ^ absolute path, or a bare name resolved on PATH
  , scpArgs :: ![String]   -- ^ argv prepended before the transport's own
  }
signalCliDefault :: SignalCliProgram    -- SignalCliProgram "signal-cli" []

mkRealSignalChatTransportWith
  :: SignalCliProgram -> Text -> IO (Either Text SignalChatTransport)

-- kept as a wrapper so the in-tree spec is untouched (§2.3)
mkRealSignalChatTransport :: Text -> IO (Either Text SignalChatTransport)
mkRealSignalChatTransport = mkRealSignalChatTransportWith signalCliDefault
```

- `probeSignalCli` takes the same `SignalCliProgram`, so the `--version` probe
  and the spawn can never disagree about which binary runs.
- `scpPath` is the *program* argument of `proc`, never an element of the argv
  list — the option-injection rule (argv values are smart-constructed newtypes)
  is unchanged, and neither field is derived from message content.
- `scpArgs` lets a stand-in be an interpreted script without a wrapper file.

### 2.3 Callers

- `src/Seal/Command/Serve.hs:1223` → `mkRealSignalChatTransportWith signalCliDefault accountText`
  (so `seal serve` is visibly the default-program caller).
- `test/.../SignalAdapterSpec.hs:522` → unchanged; it calls the wrapper.

### 2.4 What does NOT change

JSON-RPC framing, `demuxReader`, `Frame`, `parseSignalEnvelope`, the
retry/backoff loop, `sctClose`, admission order, chunking, `ccSendTo`,
`ccFetchAttachment`, and the `signal-cli` argv contents.

---

## 3. The test-support library

### 3.1 Stanza

```cabal
library test-harness
    import: settings
    visibility: public
    exposed-modules:
        Seal.TestSupport.Gateway
        Seal.TestSupport.Vault
        Seal.TestSupport.ScriptProvider
    build-depends:
        base, seal-harness, seal-gateway-types, seal-chat-channels,
        aeson, async, bytestring, containers, directory, filepath, http-client,
        network, stm, text, time, temporary, warp, wai, wai-websockets, websockets
    hs-source-dirs: src-test-harness
```

- A **new `hs-source-dirs`** (`src-test-harness`), not `test/` — the in-tree
  `test-suite` and its `other-modules` are untouched.
- `temporary` is already a dependency of the main library (`seal-harness.cabal:451`)
  and of the test-suite (`:525`); the new stanza lists it explicitly rather
  than relying on a sibling.
- The in-tree `test-suite` does **not** depend on it (no in-tree test added;
  the shared `ScriptProvider` name would collide; §3.5).

### 3.2 `Seal.TestSupport.Gateway` — the facade

An out-of-tree package cannot mirror `ApiDeps` (35 fields) and `SendDeps` (37).
The facade owns the assembly and exposes options → a running gateway.

```haskell
data TestGateway = TestGateway
  { tgPort         :: !Int            -- ^ the ephemeral port bound
  , tgBaseUrl      :: !Text           -- ^ "http://127.0.0.1:<port>"
  , tgServiceToken :: !Text           -- ^ the gateway's per-boot service token
  , tgManager      :: !Manager        -- ^ HTTP manager from gatewayManager
  , tgScript       :: !(IORef [CompletionResponse])
  , tgPaths        :: !SealPaths      -- ^ the temp tree; nothing under ~/.seal/
  , tgDeps         :: !ApiDeps        -- ^ escape hatch for direct assertions
  , tgSessions     :: !(IO [SessionMeta])
  -- | read AFTER 'tgAwaitTurn' returns: the turn's acked writes are on disk by
  --   then (§3.4). Reading early returns [], indistinguishable from a turn
  --   that produced no entries (readTranscriptEntries returns [] for a
  --   missing/invalid session, Transcript.hs:175-180).
  , tgTranscript   :: !(SessionId -> IO [Value])
  , tgAwaitTurn    :: !(IO (Maybe (SessionId, Either Text ())))
  }

withTestGateway :: TestGatewayOptions -> (TestGateway -> IO a) -> IO a

data TestGatewayOptions = TestGatewayOptions
  { tgoScript         :: ![CompletionResponse]   -- ^ default []
  , tgoUntrustedExec  :: !TestUntrustedExec      -- ^ default TestExecLocal, which
                                --   EXECUTES real untrusted opcodes in the test
                                --   process; TestExecDeny runs none (see §3.3)
  , tgoMaxTurns       :: !(Maybe Int)            -- ^ default Nothing. When Just n,
                                --   writes max_turns = n into config.toml
                                --   (rcMaxTurns, Config/File.hs:178-182): the cap
                                --   on tool-use iterations per turn, NOT a cap on
                                --   turns. Nothing -> defaultMaxTurns = 200
                                --   (Config/File.hs:593-601)
  , tgoTurnTimeoutUs  :: !Int   -- ^ default 10_000_000; bounds BOTH the
                                --   tgAwaitTurn wait and the bind wait (§3.3)
  }

data TestUntrustedExec = TestExecLocal | TestExecDeny   -- see §3.3: the Local
                                                        -- arm executes real opcodes
defaultTestGatewayOptions :: TestGatewayOptions
```

`withTestGateway` brackets: temp tree → config → handles → bind → build
`ApiDeps`/`SendDeps` with the **real** port → serve → body → stop server →
delete the tree.

**No channel type, and nothing that forks a channel** (round-1 finding #2).
The suite assembles the channel from the already-exposed surface:

```haskell
-- allow, limit, signalTransport: the suite's own (a stand-in, §2.2)
gwCfg   <- pure (mkGatewayConfig "127.0.0.1" (tgPort gw) False Nothing)
watchState <- newWatchState                       -- Loop.hs:195 (IO WatchState)
let chanCfg = (defaultChatChannelConfig (tgManager gw) gwCfg)
      { cccStartWs = startWsClient False Nothing (Just (tgServiceToken gw)) }
-- the override is REQUIRED, not optional: the default is
-- 'startWsClient (gcWsSecure gw) (gcTlsCert gw) Nothing' (Loop.hs:441), whose
-- third argument is the bearer token and it is Nothing, while this gateway
-- rejects a tokenless handshake (Stream.hs:163-170 -> AccessControl.hs:351-355).
-- Drop it and 'startWsClient' returns 'Left' after its 5 s timeout
-- (WsClient.hs:102-104) with nothing naming the token.
-- runChatChannel blocks until the channel's ccReceive returns EOF, so fork it.
tid <- forkIO $ withSignalChatChannel allow limit 100000 signalTransport $ \chan ->
                  runChatChannel chanCfg chan watchState
-- ... the test body ...
killThread tid   -- or hold it in a bracket
```

`mkGatewayConfig :: Text -> Int -> Bool -> Maybe Text -> GatewayConfig`
(`Types.hs:188`), `defaultChatChannelConfig :: Manager -> GatewayConfig ->
ChatChannelConfig` (`Loop.hs:430`), `startWsClient :: Bool -> Maybe Text ->
Maybe Text -> Text -> Int -> WsEventCallback -> IO (Either Text WsClient)`
(`WsClient.hs:68`), `withSignalChatChannel` (`Signal.hs:703`),
`runChatChannel :: ChatChannel c => ChatChannelConfig -> c -> WatchState -> IO ()`
(`Loop.hs:458-459`), `newWatchState :: IO WatchState` (`Loop.hs:195`).

**`tgManager` is for the gateway only.** It stamps the per-boot service
token on every request (`Serve.hs:1145`, `:1151`, `:1157`), which is exactly
what the *gateway client* needs — the snippet above passes it to
`defaultChatChannelConfig`, and that is right. The **platform** transport
takes a **separate** bare `newManager defaultManagerSettings` — never
`tgManager` — or every Bot API call to the stand-in carries the gateway's
bearer token. Production states the same discipline at `Serve.hs:390` and
`:644`.

### 3.3 What the facade builds

**Temp tree** (all under `withSystemTempDirectory`):

```
<tmp>/home/    spHome   (memory/, workdirs/)
<tmp>/state/   spState  (sessions/*)
<tmp>/config/  spConfig (config.toml, .git, skills/, agents/, cron/)
<tmp>/keys/    spKeys
<tmp>/cache/   spCache
```

Then `ensureConfigRepo configRoot`, `saveSecurityConfig` with
`allow_localhost` derived from `tgoUntrustedExec` **only** (there is no separate
allow-localhost knob — one source of truth; §3.3), and `config.toml` only when
`tgoMaxTurns` is `Just`. No `machines.toml` is written (§3.3).

Every constructor the facade calls takes the facade's own `SealPaths` — so
nothing resolves a real `~/.seal` (`resolveSealHome`, `Paths.hs:86-95`):
`newBackends :: SealPaths -> ConfigRepo -> EmbeddingBackend -> IO Backends`
(`Backends.hs:85`) builds skills, agent defs, memory and the cron store from
`spConfig`/`spHome` (`:87-98`). Its third argument is
`nullEmbeddingBackend` (`Embedding.hs:46`) — the no-op backend, the same value
the in-tree harness passes (`ApiTestHarness.hs:528`) — so no engram subprocess
and no network is reachable from a test gateway's memory search; `bCronStore` is that backends' store;
`mkAgentRegistryHandle (sshAgentsDir paths)` (`Paths.hs:267-268`);
`newUiStateHandle :: SealPaths -> IO UiStateHandle` (`Web/UiState.hs:135`)
takes the same paths (as the table row `adUiState` shows); `newTabsHandle`,
`newSessionExecCache`, `newAttachmentStore` and `testSealLogger` take no path at
all.

**Order — bind first (round-2 finding #9).** `withApplicationSettings`
evaluates `mkApp` *before* binding (`warp-3.4.13.1 WithApplication.hs:35-48`),
so an `ApiDeps` built inside it cannot see the port. The facade therefore:

```haskell
-- opts :: TestGatewayOptions is in scope (the withTestGateway argument)
withSystemTempDirectory "seal-test" $ \tmp ->
  bracket openFreePort (close . snd) $ \(port, sock) -> do
    ready <- newEmptyMVar
    ... build handles and ApiDeps with `port` ...
    let ss = setHost "127.0.0.1" $ setPort port $
               setBeforeMainLoop (putMVar ready ()) defaultSettings
    -- ready is bounded: a server that dies before binding fails the call
    -- (takeMVar times out) instead of letting race_ return a green pass.
    race_ (runSettingsSocket ss sock app)
          (timeout (tgoTurnTimeoutUs opts) (takeMVar ready) >>=
             \case Nothing -> fail "gateway did not bind"
                      Just () -> body gw)
```

`openFreePort :: IO (Port, Socket)` binds `127.0.0.1` on an ephemeral port. It
**is** exported from `Network.Wai.Handler.Warp` (verified in warp 3.4.13.1's
export list), even though the module that defines it
(`Network.Wai.Handler.Warp.WithApplication`, `:102-103`) is not exposed —
round-1 finding #7. Every warp anchor in this document (`WithApplication.hs`,
`Run.hs`, the export list, and the `bindRandomPortTCP "127.0.0.1"` loopback
bind §6 row 12's mitigation leans on) is an **out-of-tree dependency's**
source: it cannot be verified from this repository, and a review round that
lacks the warp sources must record it as unverified rather than confirmed
(round-9 disclosure). The mechanism is still `cabal build`-checked and the
bind is observed by the `ready` handshake. `runSettingsSocket`, `setHost`, `setPort`,
`setBeforeMainLoop`, `defaultSettings` are exported from the same module.
`ready` is a plain `MVar ()` filled by `setBeforeMainLoop`; `takeMVar ready`
gives the same "await the bind, never a sleep" guarantee
`withApplicationSettings` does.

**Socket ownership.** The bracket closes `sock` after `runSettingsSocket` has
served on it — which is exactly what warp's own `runSettings` does
(`Run.hs:192-201` brackets `bindPortTCP` with `close` and hands the socket to
`runSettingsSocket` at `:200`), so the facade mirrors warp rather than
inventing an ownership rule. `runSettingsSocket` does not close the socket
itself (`:214-218`).

Every value that needs the port can now be built correctly:
`adCanonicalOrigin = Just ("http://127.0.0.1:" <> tshow port)`,
`adWsHealth = pure (StreamHealth "up" port)`, and `bpOrigin` (§below).

**`ApiDeps` — 35 fields** (counted from `src/Seal/Gateway/API.hs:246`; every
one named, no ellipsis):

| Field | Value |
|---|---|
| `adSessionRuntime` | `SessionRuntime paths configPath activeRef` |
| `adTabsHandle` | `newTabsHandle` |
| `adHarnessRegistry` | `newHarnessRegistry` |
| `adAdoptConsent` | `Just CcWeb` |
| `adAgentDefs` / `adSkills` | `bAgentDefs` / `bSkills` of `newBackends` |
| `adProviders` | `pure knownProviders` |
| `adOllamaReadiness` | `\_ -> pure RdPending` |
| `adUiState` | `newUiStateHandle paths` |
| `adSend` | `Just sendDeps` |
| `adDefaultAgent` | `pure Nothing` |
| `adBroker` | `Just broker` (`newStreamBroker 10`) |
| `adTabCloseNotifier` | `noTabCloseNotifier` |
| `adRepoRegistry` | `mkRepoRegistryHandle <config>/repos.toml` |
| `adAgentRegistry` | `mkAgentRegistryHandle (sshAgentsDir paths)` |
| `adConfigRepo` | `openConfigRepo configRoot` |
| `adVault` | fake **unlocked** `VaultRuntime` (§3.5) |
| `adPaths` | the temp paths |
| `adWsHealth` | `pure (StreamHealth "up" port)` |
| `adSecurityConfig` | `pure (Right secCfg)` — the field is `IO (Either Text SecurityConfig)` (`API.hs:288`), the same value the in-tree harness writes (`ApiTestHarness.hs:700`) |
| `adMkSessionExec` | `Just (\sid -> cachedSessionExec … (mkFakeRemoteRunner (Left ExecRemoteRequired)) …)` — see below (never `Nothing`) |
| `adCanonicalOrigin` | `Just ("http://127.0.0.1:" <> tshow port)` |
| `adSetup` | `stubSetupDeps` |
| `adAbortReg` | `newSessionAbortRegistry` |
| `adCronStore` | `bCronStore backends` |
| `adFileExplorer` | `mkFailClosedFileExplorer` |
| `adFileExplorerEnabled` | `False` |
| `adDownloadPromptBytes` | `268435456` |
| `adDownloadChunkBytes` | `4194304` |
| `adMediaPreviewBytes` | `33554432` |
| `adDownloadAllowBlocked` | `False` |
| `adHttpManager` | `Nothing` |
| `adIconCache` / `adHealth` / `adPartCache` | `Nothing` |

**`SendDeps` — 37 fields** (counted from `src/Seal/Gateway/Send.hs:172`):
`sdPaths`, `sdVault` (same fake), `sdRepoReg`, `sdAgentReg`, `sdProvider`
(a five-field `ProviderRuntime`, `Provider.hs:84-89`: `prConfigPath =
configRoot </> "config.toml"`, `prVault` = the same fake vault, `prManager` = a
fresh `newManager defaultManagerSettings`, `prCallCounter = newIORef 0`,
`prOllamaReadiness = \_ -> pure RdPending` — the literal shape the in-tree
harness builds at `ApiTestHarness.hs:581`),
`sdSession` (the **same** `SessionRuntime` as `adSessionRuntime`), `sdBackends`,
`sdConfigRepo`, `sdPreprocess = emptyChain`, `sdRegistry = mkRegistry []`,
`sdResolve` = the scripted resolver (§3.5), `sdAutonomy` (see below),
`sdBroker = Just broker`, `sdHarnessRegistry`, `sdTmuxRunner` = the fail-closed
runner (see below), `sdHttpManager = Nothing`, `sdAskReply = newAskReplyStore 0`,
`sdApprovals = newApprovalCache`, `sdReplies = newReplyRegistry`,
`sdLocks = newSessionLocks`, `sdAbortReg`, `sdRepeatReg =
newSessionRepeatRegistry`, `sdTabsHandle`, `sdLogger = testSealLogger`,
`sdIsRemote` (see below), `sdExecCache = newSessionExecCache`,
`sdRemoteRunner` (see below), `sdAttachments = newAttachmentStore`,
`sdHostKeyAdoption = Nothing`, `sdMkWorker = Nothing`,
`sdResolveProviderOverride = Nothing`, `sdMkWorkerStubDepth = 2`, `sdWakeMutex
= newSessionWakeMutex`, `sdTurnComplete` = the turn feed (§3.4),
`sdEnableIdleWake = False`, `sdOnTurnFailure = Nothing`,
`sdOnProviderAnswered = Nothing`.

**Shared instances — what actually has to be shared.** The two records overlap
on exactly ten values, and they must be the same *instance*, not merely equal:
`paths` (`adPaths` / `sdPaths`), the vault (`adVault` / `sdVault`), both
registries (`adRepoRegistry` / `sdRepoReg`, `adAgentRegistry` / `sdAgentReg`),
the session runtime (`adSessionRuntime` / `sdSession`), the config repo
(`adConfigRepo` / `sdConfigRepo`), the harness registry, the tab handle
(`adTabsHandle` / `sdTabsHandle`), the abort registry (`adAbortReg` /
`sdAbortReg`) and the broker — ten pairs. `sdBackends :: Backends`
(`Send.hs:181`) is **SendDeps-only** (there is no `adBackends`). One further
field *type* is shared but needs no instance sharing: `sdHttpManager`
(`Send.hs:204`) and `adHttpManager` (`API.hs:329`) are both
`Maybe Manager`, and this design sets both to `Nothing`. The remaining
`SendDeps`-only fields (`sdAskReply`, `sdApprovals`, `sdReplies`, `sdLocks`,
`sdRepeatReg`, `sdExecCache`, …) have **no `ApiDeps` counterpart**; the only
route by which a gateway request reaches them is the injected
`adSend = Just sendDeps`, so a gateway-delivered ASK_HUMAN answer lands in the
same `sdAskReply` the turn is blocked on by construction.

**Untrusted execution — pinned, and honest about what each value does
(round-2 finding #3, round-3 findings #1-#3).**

| | `TestExecLocal` (default) | `TestExecDeny` |
|---|---|---|
| `allow_localhost` written to `security.toml` | `True` | `False` |
| `sdIsRemote` (→ `tdIsRemote`, `Send.hs:351`) | `False` | **`True`** |
| `sdAutonomy` (`Policy.AutonomyLevel = Full \| Supervised \| Deny`, `Policy.hs:18`) | `Full` | `Deny` |
| `sdRemoteRunner` (`RemoteRunner`, `Remote.hs:225`) | `Just (mkFakeRemoteRunner (Left ExecRemoteRequired))` | same |
| `sdTmuxRunner` | `TmuxRunner (const (pure (Left HeTmuxMissing)))` | same |
| `adMkSessionExec` | `Just (\sid -> …)` using the fake runner (below) | same |

Five facts make this table the story (and name what is outside it):

- **`sdRemoteRunner` is never `Nothing`.** `Nothing` means the real runner
  (`fromMaybe mkRealRemoteRunner`, `API.hs:3330`), so the facade passes
  `Just (mkFakeRemoteRunner (Left ExecRemoteRequired))` — the exported
  fail-closed runner (`Remote.hs:585-586`) — so an SSH attempt has nowhere to go.
- **`adMkSessionExec` is never `Nothing` either.** The `Nothing` branch of
  `handleSessionAgents` bypasses `sdRemoteRunner` entirely and hardcodes the
  real runner (`cachedSessionExec … mkRealRemoteRunner …`, `API.hs:3272`), so
  the guarantee above would not hold on `GET /api/sessions/:id/agents`. The
  facade sets `adMkSessionExec = Just (\sid -> cachedSessionExec … (mkFakeRemoteRunner (Left ExecRemoteRequired)) …)`
  — the seam already exists for exactly this (`API.hs:3265-3268`).
- **`sdTmuxRunner` is never `mkRealTmuxRunner`** (a real, machine-global `tmux`
  invocation, `Tmux.hs:167-178`): it is `TmuxRunner (const (pure (Left
  HeTmuxMissing)))`, the value the real runner already degrades to when tmux is
  absent (`:170`).
- **The real invariant behind "nothing writes `~/.seal/ssh-mux`" is: no machine
  is configured and no ssh argv is composed.** `sshMuxBaseDir` is an
  `unsafePerformIO` CAF on `getHomeDirectory` (`Remote.hs:198-208`) and it is
  forced not only by a spawn (`:259`/`:322`/`:373`) but by the **pure** argv
  builder: `muxArgs` interpolates it into `ControlPath` (`:183-191`) and
  `sshExecArgv` calls `muxArgs "m"` unconditionally (`:104`). So merely
  composing an ssh command creates the directory.

  The facade writes **no `machines.toml`**, so the machine registry is empty
  (`loadMachinesConfig` returns `defaultMachinesConfig` when the file is absent
  — `Config/Machines.hs:668-673`, `defaultMachinesConfig = MachinesConfig
  Nothing Map.empty` at `:158-159`) and no `SshConfig` exists to build an argv
  from. The file is `machinesFilePath paths = spHome paths </> "machines.toml"`
  (`Paths.hs:166-167`) — **`<tmp>/home/machines.toml`, not under `config/`**.
  The facade asserts at construction that `<tmp>/home/machines.toml` is absent.

  **What that assert does and does not do.** It guards *facade boot*: it fails
  loudly if the facade itself ever starts writing that file. It **cannot**
  catch a test-side write — a test body runs after construction, so a test that
  adds a machine (through the gateway's own machine routes, which write
  `machines.toml`) and then runs any ssh opcode will compose an argv and create
  `~/.seal/ssh-mux`, even with the fake runner armed. That residual is recorded
  in §6 row 12; it is a property of the codebase's CAF, not of this design.
- **One route the facade serves still hardcodes the real runner.**
  `handleMachineTest` (`POST /api/machines/:name/test`, `API.hs:2873`) calls
  `withDirectSecret … mkRealRemoteRunner` / `withMachineKeyRunner …
  mkRealRemoteRunner` (`API.hs:2977-2978`), ignoring both `sdRemoteRunner` and
  `adMkSessionExec`; it builds its ssh config from the *request* (`:2963`) and
  accepts unsaved machines. The facade cannot fence it through `ApiDeps` as it
  stands. So the guarantee is **scoped**: no `ApiDeps`-driven route arms the
  real runner, and this one route is recorded (§6 row 12).
- **`sdIsRemote` follows the option, not a constant.** `Serve.hs:733` derives
  `isRemoteExec = not (allowLocalhostFromSecurity secCfg)` and passes it as
  `sdIsRemote` (`:822`); that is the codebase's actual "no local executor"
  mechanism, so `TestExecDeny` sets `sdIsRemote = True` and
  `allow_localhost = False`.

What the defaults therefore mean, stated rather than implied: with
`TestExecLocal` an untrusted opcode runs **in the test process**, exactly as the
in-tree harness's local arm does (`ApiTestHarness.hs:644` sets
`sdAutonomy = Policy.Full` and `sdIsRemote = False` for its local arm).

What `TestExecDeny` therefore does **not** mean: `sdAutonomy = Deny` does not
make the loop deny. `checkConfirmation` returns `Right ()` outright for `Full`, or for a tool
block with no resolved opcode (`Agent/Loop.hs:864-869`); any other value sends
an untrusted opcode with no cached approval to the human confirmation gate
`gatePromptLoop`
(`:897`, limit 3 at `:145-146`), which on a channel test is an ASK_HUMAN
interaction, not a silent denial. `TestExecDeny` blocks execution by removing
the local executor (`sdIsRemote = True` + `allow_localhost = False`) and by
arming no real remote runner — not by relying on `Deny`.

**Access control (round-1 finding #5).** `bpMode = AccessUnconfigured`, built
as a **record literal** — not via `bootPlan`, because `mintFor` returns
`Just CliToken` for `AccessUnconfigured` too (`BootPlan.hs:253`, and for
`AccessOpen` at `:254`), which would mint a grant, append an audit entry and
write into the temp tree:

```haskell
let origin = "http://127.0.0.1:" <> tshow port   -- the same value as adCanonicalOrigin
BootPlan { bpMode = AccessUnconfigured, bpOrigin = Just origin
         , bpRpId = Just "127.0.0.1", bpCreds = Map.empty
         , bpMintGrant = Nothing }
```

`BootPlan` has exactly these five fields (`BootPlan.hs:137-146`). This choice is
load-bearing: `AccessOpen` returns `AuthAllow` at `AccessControl.hs:350`
**before** the `hasServiceToken` branch, so the token path would never run. In
`AccessUnconfigured` the live arms are `:353-354`, and the WS handshake goes
through the same `accessControlAuthorize` (`Stream.hs:164-167`). The token is
`naServiceToken` (`AccessControl.hs:163`, `:314`), minted per boot by
`newAccessControlHandle` (`:256`) regardless of `bpMintGrant`.

**Precisely what the token does and does not protect (round-2 finding #4).** In
`AccessUnconfigured`: the three `unconfiguredAllow` paths
(`["api","auth","status"]`, `["api","auth","register","options"]`,
`["api","auth","register","verify"]` — `AccessControl.hs:390-395`) are
`AuthAllow` **without** the token (`:352`), and `["api","health"]` is always
allow (`:348`). Every other `api/*` path requires the bearer token (`:354`),
and a request without it gets `AuthSetupRequired`. That is the production
posture of a gateway whose operator has not finished setup, and the facade
deliberately reproduces it rather than weakening it.

The manager that stamps the header is **`gatewayManager`**, exported from
`Seal.Command.Serve` (round-1 finding #12 — one decision):

```haskell
gatewayManager :: SealLogger -> GatewayConfig -> Text -> Text -> IO Manager
```

`tgManager = gatewayManager logger gwCfgServer "127.0.0.1" serviceToken`,
where `gwCfgServer` is a record literal
(`defaultGatewayConfig { gcHost = "127.0.0.1", gcPort = port }`, `Config.hs:73`)
— a server-side `Seal.Gateway.Config.GatewayConfig` (exposed, cabal `:299`)
left otherwise at its defaults (`gcTls = False`, `gcTlsCert = Nothing`,
`gcTlsKey = Nothing`), so `tlsEnabled` is `False` (`Config.hs:263-264` is
`gcTls || (isJust gcTlsCert && isJust gcTlsKey)` — all three must stay
`False`/`Nothing`, which the literal does by taking the record default). The
header is security-relevant and must not have two versions.

**Bind and serve.** `gatewayAppWithStream logger (Just access) deps Nothing
guard broker`, with

```haskell
guard = StreamGuard { sgAllowedOrigins = []      -- accept any origin
                    , sgGlobalCap = 10
                    , sgTabsHandle = tabsH
                    , sgPaths = paths
                    , sgHeartbeatSeconds = 3600  -- out of the way of assertions
                    , sgAccessControl = Just access }
```

`StreamGuard` has exactly these six fields (`Stream.hs:125-143`, the record
closing at `:143`);
`sgAllowedOrigins = []` takes the wildcard arm (`:272`) and a loop client sends
no Origin at all (`:271`). (`:273` is the allowlist-membership arm, not the
wildcard one.)

### 3.4 Observation: waiting on an observed condition

- `sdTurnComplete` (`Send.hs:297`; called at `:954-957`) records
  `(SessionId, Either Text ())` into a `TQueue`; `tgAwaitTurn` reads it under
  `tgoTurnTimeoutUs` (`System.Timeout`), returning `Nothing` on timeout so a
  slow turn is distinguishable from a failed one.
- **FIFO, and stale entries are possible.** The queue is per-gateway, in turn
  completion order. A test that runs more than one turn (a failure case
  followed by a recovery turn) must assert the `SessionId` it got, not just
  that one arrived. The queue is drained when the gateway bracket exits.
- **Durability (round-2 finding #5, corrected in round 3).** `tgTranscript`
  reads **on-disk** files (`readTranscriptEntries`, `Transcript.hs:175-200`).
  Two write modes exist on the same per-session FIFO queue: `itwRecordAndAck`
  blocks until the write is fsync'd (`Handles/Transcript.hs:625-652`, the
  `ackWrite` that `itwRecordAndAck` is bound to at `:651`; declared `:217-221`),
  and `itwRecordAsync` is fire-and-forget (`:652`, `:221`). `sdTurnComplete`
  runs *after* the turn body returns (`Send.hs:948-957`), i.e. after the last
  acked write — so **every acked entry is durable before `tgAwaitTurn`
  returns**.

  The daemon's `fileSynchronise` calls are at `Handles/Transcript.hs:380`
  (conversation), `:381` (index) and `:401` (entries). The acked sites include `Agent/Loop.hs:296/390/537/603/631/712/734/987/1013`,
  `ISA/Dispatch.hs:120/131/138/314/360/388` (note `:314` — a *successful*
  untrusted call's result entry, which is exactly the tool evidence a
  failed-turn test may assert on), `Transcript/InFlight.hs:103` and
  `TurnEngine.hs:1166/1204/1644`. The **async** sites are the user-message
  entry when the surface does not ask for the ack (`Agent/Loop.hs:300`), and
  the Trusted/Audited opcode-invocation entries (`ISA/Dispatch.hs:153`, `:160`).
  On this gateway the user-message entry is acked too: the web turn path sets
  `taOnUserMessage = const (Just (pure ()))` (`Send.hs:645`), so
  `aeOnUserMessage` is `Just` (`Agent/Loop.hs:294-300`).

  **What that means for an assertion, stated plainly:**
  - A **normally completing** turn writes a final acked response entry, which
    flushes every earlier async entry in the same queue (one FIFO queue, one
    daemon), so every entry a test would look for is on disk by the time
    `tgAwaitTurn` returns — **for the session that completed**. The queue is
    created per `withIndexedTranscript` invocation (`Handles/Transcript.hs:338`,
    the daemon forked at `:601`), and that invocation is per **turn bracket**
    (`TurnEngine.hs:1488`), with the session lock (`Session/Lock.hs:8`) making
    at most one live per session at a time. So a facade test with several
    sessions must not read one turn's flush as covering another session's
    entries: a flush in one session cannot reach another session's files or
    queue. (`tgAwaitTurn` hands back the `SessionId` it saw — assert on it.)
  - A turn that **fails or is aborted** writes no final acked response, so the
    last flush is the **bracket-exit shutdown drain**: `shutdown` enqueues
    `ITShutdown` and the daemon's `drain` writes and fsyncs every remaining
    queued write before acking (`Handles/Transcript.hs:475-500`, the cleanup
    arm `:544`), and this runs before `sdTurnComplete` (`Send.hs:954-957`).
    Queued async writes are therefore lost only when the daemon itself died —
    `safeDaemon`'s handler drains the queue *without* writing
    (`Handles/Transcript.hs:567-575`) — which is exactly the dead-daemon case
    the paragraph below hedges. Even so, a test that asserts on
    *tool-invocation evidence* after a failed turn should prefer the entries
    that are acked (the request entry; `recordToolError` at `Dispatch.hs:388`;
    a successful untrusted result at `:314`; and the denial/approval evidence
    `recordApprovalEvidence`/`recordDenialEvidence` at `Agent/Loop.hs:967-993`,
    whose acked writes are `:987`/`:1013`) or retry `tgTranscript` briefly.
    Two caveats on that advice. `itwRecordAndAck` is not infallible: it
    **throws** `TranscriptError` when the write daemon is dead or the ack times
    out (`Handles/Transcript.hs:625-651`), and a failed turn is exactly when a
    daemon can be dead or stuck — so a test asserting on a failed turn should
    tolerate the read failing rather than assume it returns a short list. And
    `tgTranscript` returns `[]` for a missing or invalid session
    (`Gateway/Transcript.hs:175-180`), indistinguishable from a turn that
    wrote nothing: pass the `SessionId` that `tgAwaitTurn` handed back.
    This is the one place the wait→read contract is weaker than "always", and
    it is called out rather than left to be found.
- **The assertion keys (round-2 finding #6).** `readTranscriptEntries` returns
  the frontend's JSON objects, one per entry, with a top-level `"channel"`
  (e.g. `"telegram"`) and `"userId"` (the sender id), plus `"direction"`
  (`"request"` / `"response"`). They are stamped on the **request** entry's
  `teMeta` and are `null` on response entries
  (`Gateway/Transcript.hs:506-507`, `:586-587`, `:822-823`, `:770-781`). A test
  asserts on the entry whose `"direction"` is `"request"`.
- **`model` and `fallbackTs` (round-2 finding #7).** `readTranscriptEntries`
  takes a `model` label and a `fallbackTs` string (`Transcript.hs:175-178`).
  The facade reads both per call from `readSessionMeta paths sid` (`Meta.hs:92`)
  — `smModel` and `showIso (smCreatedAt)` — mirroring the `/transcript` handler
  (`API.hs:5067-5072`).
- `tgSessions` is `listSessions` (`Session/Store.hs:208`), for a test that would
  rather discover the session than take it from the queue.

### 3.5 `Seal.TestSupport.Vault` and `Seal.TestSupport.ScriptProvider`

- **Vault**: `Seal.TestHelpers.FakeVault` (in the test-suite, unreachable
  out-of-tree) carries a `VaultHandle` over an `IORef Map`. The test-support
  library carries the same shape, with `makeFakeVaultRuntime ::
  [(Text, ByteString)] -> IO VaultRuntime`. It stands in for key material a
  test cannot have — not for a chat platform. The facade constructs the
  `SealPaths` itself, so the fake vault can never be paired with real paths.
- **ScriptProvider**: the in-tree one is a 20-line `newtype` over
  `IORef [CompletionResponse]` (`test/Seal/TestHelpers/ScriptProvider.hs`).
  The new library ships its own copy and the in-tree 3 importers are **not**
  repointed (round-1 finding #18): touching `test-suite` is out of scope.
  `sdResolve = \_ -> pure (Right (SomeProvider (ScriptProvider tgScript),
  ModelId "test"))` — the shape `ApiTestHarness.resolveStub` uses (`:589-590`).
  The queue pops with `atomicModifyIORef'` (FIFO, safe under concurrent
  children); an exhausted script yields `CompletionResponse [CbText "done"]
  StopEnd (Usage 0 0)`, as the in-tree one does.

### 3.6 The stand-in contract (documented, not a knob)

`getUpdates` sends `timeout=30` and sets `responseTimeout` to 60 s
(`Telegram.hs:465-480`). A stand-in that answers empty *immediately* makes the
reader loop spin. The design adds **no** poll-interval knob; the contract is
documented in the recipe: a stand-in honours the `timeout` it is given — hold
the request when its inbox is empty, release it when a message arrives or the
timeout lapses. That is what the real Bot API does.

### 3.7 The recipe (Done-when 7)

`docs/superpowers/plans/2026-12-22-adding-a-chat-channel.md` carries: the
external package's `build-depends` triple — `seal-harness`,
`seal-harness:test-harness` and `seal-harness:seal-chat-channels`, with the
main library needed because `AllowAll`/`AllowOnly`
(`Seal.Core.AllowList:12-16`) and `CompletionResponse`
(`Seal.Providers.Class:295`) are only nameable from it; what a channel's
transport constructor must take (its platform address as a parameter), which
class it implements (`ChatChannel`), what the external suite must provide (a
stand-in bound on localhost that honours the platform's long-poll, how it
observes outbound calls, and **that the platform transport takes a bare
manager of its own — never `tgManager`, which stamps the gateway's service
token on every request**), the four seams that must not be hardcoded (base URL,
program path, credential source, message-id format), and how a test asserts on
the transcript (`channel` / `userId` on the request entry). It names Signal and
Telegram as the two worked examples, and records the pre-existing hardcoded
`api.telegram.org` in `Seal.Command.Channel.hs:647` (`getMe`, setup wizard) as
not-on-this-path.

---

## 4. Test plan

No in-tree test is added or edited. The change is proved by:

1. `cabal build all` clean under `-Werror` with the new stanza.
2. `make check` green — the existing 6,997 examples, hlint, frontend.
3. A throwaway external package in `/tmp` (never committed) with
   `build-depends: seal-harness, seal-harness:test-harness,
   seal-harness:seal-chat-channels` — the main library is needed because
   `AllowAll`/`AllowOnly` are nameable only from its re-export
   (`Seal.Core.AllowList:12-16`) — that calls `withTestGateway`, forks a Signal
   channel against it, and asserts `GET /api/health` answers 200 with the
   service token **and** that a token-bearing WS handshake succeeds —
   `startWsClient False Nothing (Just (tgServiceToken gw)) "127.0.0.1"
   (tgPort gw) (\_ -> pure ())` returns `Right` (exported, `WsClient.hs:8-11`).
   That handshake is the token-gated surface Done-when 4 promises, and a
   `/health` probe alone would pass with a broken one. Drive it directly rather
   than through the forked channel: a plain inbound message opens no WS
   connection — `cccStartWs` has only two call sites, the background and watch
   paths (`Loop.hs:784`, `:929`). Run by hand.
4. Grep proof: no unparameterised `api.telegram.org` and no bare
   `proc "signal-cli"` remains in `src-chat-channels` or the channel path of
   `Serve.hs`.

---

## 5. File scope

| File | Change |
|---|---|
| `seal-harness.cabal` | new `library test-harness` (`visibility: public`, `hs-source-dirs: src-test-harness`); `visibility: public` on `library seal-chat-channels` |
| `src-chat-channels/.../Telegram.hs` | `TelegramOrigin` + `mkTelegramOrigin` + `telegramApiOrigin`; 12 helpers thread the origin; `mkRealTelegramChatTransport` and `tgSetCommandsViaApi` take it; `tgFetchAttachment` keeps its `Text` signature |
| `src-chat-channels/.../Signal.hs` | `SignalCliProgram` + `signalCliDefault`; `mkRealSignalChatTransportWith`; `mkRealSignalChatTransport` stays a wrapper; `probeSignalCli` takes the program |
| `src/Seal/Command/Serve.hs` | 3 call sites (`:1223`, `:1236`, `:1245`) + export `gatewayManager` |
| `src-test-harness/Seal/TestSupport/{Gateway,Vault,ScriptProvider}.hs` | new |
| `docs/superpowers/plans/2026-12-22-adding-a-chat-channel.md` | the recipe |
| `Makefile` | `lint` target also covers `src-test-harness/` |

**Not touched**: `test/` (nothing), `Seal.Channels.Chat.{Loop,Class,Types,
HttpClient,WsClient,Bubble,Route,RateLimit,Admit}`, the gateway modules, the
frontend, `Seal.Command.Channel.hs`.

---

## 6. Risks

1. **`ApiDeps`/`SendDeps` drift.** The facade names 72 fields. A field added to
   either record is a **compile error** in `src-test-harness`, caught by
   `make check`. This is why the facade lives in `seal-harness`.
2. **The public surface widens** (§0.2): 16 chat modules become importable by
   any package. Accepted as the cost of Done-when 1, with the
   `reexported-modules` alternative recorded.
3. **`ScriptProvider` exists twice** (§3.5). Follow-up: repoint the 3 in-tree
   importers.
4. **`sdAutonomy = Full` by default** (§3.3) — a channel test runs real local
   untrusted opcodes unless `tgoUntrustedExec = TestExecDeny`; and `Deny`
   routes to the human confirmation gate, so the deny arm works by removing the
   local executor (`sdIsRemote = True`), not by `Deny` itself.
5. **A `signal-cli` stand-in path with spaces** is fine: `proc` takes argv.
6. **`adFileExplorerEnabled = False`** — the file explorer is irrelevant to a
   channel test.
7. **The pre-existing `api.telegram.org` in `Seal.Command.Channel.hs:647`**
   (setup wizard `getMe`) is not on the channel path; named in the recipe so
   the grep proof is not read as a claim about the whole tree.
8. **To file (round-2, PRE-EXISTING; widened in round 9):** two sites leak
   `show ex` beside a token-bearing URL: `Telegram.hs:770` admits the
   `getUpdates` path does (errors at `:471`/`:476`), and
   `Seal/Command/Channel.hs:647-650` builds
   `"https://api.telegram.org/bot" <> token <> "/getMe"` and wraps `show ex`
   into its failure message (`:650`, again at `:654`). This change threads the origin through the first
   pair and does not widen either leak, but a security-first product should
   fix both — one issue covers both sites.
9. **To file (round-2, PRE-EXISTING):** `SignalAdapterSpec.hs:495-522` still
   mutates `PATH`; once `mkRealSignalChatTransportWith` exists the spec can be
   repointed and the shim deleted.
10. **To file (round-4/5, PRE-EXISTING; widened in round 9):** three sites
    hardcode the real `ssh-agent` handle: `cloneDepsForApiDeps` (`API.hs:3239`,
    the `SETUP_REPO`/gateway path), `mkCloneDepsTurn` (`TurnEngine.hs:1214`,
    the turn path, reachable from untrusted git opcodes) and production's
    `Serve.hs:1053`. Not a stand-in platform, and it persists only into the
    temp registry, so not a Done-when violation — but a real subprocess the
    facade inherits silently. A fourth site of the same class is
    `mkSessionUntrustedIO` (`Session/Workdir.hs:611-616`), which hardcodes
    `mkRealRemoteRunner` with no `Maybe` seam; verified to have no callers in
    `src/` or `src-chat-channels/`, so the "no `ApiDeps`-driven route arms the
    real runner" guarantee is not voided — dead but exported.
11. **To file (round-2, PRE-EXISTING, declined as a new requirement):** a
    `tgFlush`/acked-no-op would close the failed-turn durability residual in
    §3.4 outright. Not requested by the frozen requirements; recorded so the
    operator can see the option.
12. **Inherited residuals: real ssh egress and `~/.seal/ssh-mux` (§3.3).**
    Two routes the facade serves compose an ssh argv, which forces the
    `sshMuxBaseDir` CAF (`Remote.hs:198-208`) even with the fake runner armed:
    - `handleMachineTest` (`POST /api/machines/:name/test`) hardcodes
      `mkRealRemoteRunner` (`API.hs:2977-2978`) and builds its config from the
      request (`:2963`), so no `ApiDeps` seam can fence it. It does more than
      write a local directory: `ensureTestHostKey` probes the request-supplied
      host over a real `ssh-keyscan` (`HostKeyAdoption.hs:134`, `:196`) and
      `probeMachineConnection` (`API.hs:2982`) then spawns a real `ssh` through
      the runner — i.e. **unfenced network egress to an arbitrary host**, not
      only a `~/.seal/ssh-mux` write. The mitigations are real and bound it:
      the route needs the per-boot bearer token (`AccessControl.hs:354`) and
      the gateway binds `127.0.0.1` only (`openFreePort` →
      `bindRandomPortTCP "127.0.0.1"` — warp-internal, out-of-tree, see §3.3),
      so only the test process itself can reach it;
    - a test that adds a machine entry makes `machines.toml` non-empty, and any
      subsequent ssh opcode composes an argv (and, through the same host-key
      path, can egress).
    Both are pre-existing (`~/.seal/ssh-mux` is created by the CAF, and the
    `handleMachineTest` hardcode predates this design); recorded here so the
    "nothing new under `~/.seal/`" and "reaches localhost only" claims in the
    requirements are read against the real surface. Fixing it means routing
    the host-key probe and the mux dir through `SealPaths` — a separate
    change.
