# Implementation plan — chat-channel mocking infrastructure

<!-- design: docs/superpowers/specs/2026-12-22-chat-channel-mock-infrastructure-design.md (rev 10, operator-accepted 2026-12-23) -->
<!-- requirements: docs/superpowers/requirements/2026-12-22-chat-channel-test-fakes-requirements.md (frozen, operator-approved 2026-12-22) -->
<!-- branch: docs/chat-channel-mock-requirements (continues on this branch; nothing pushed, no PR) -->
<!-- drafted: 2026-12-23 -->

## Gate status

**Design review gate: operator-accepted at rev 10 (2026-12-23).**
Ten rounds, five reviewers each. Rounds 1-8 drove mechanism fixes (the
bind-first ordering, the deny arm's executor removal, the `ApiDeps`/`SendDeps`
field tables, the visibility trade-off). Rounds 9 and 10 produced only prose
defects — wrong anchors, a missing sentence, a range — and round 10's
Designer, Security and CTO each confirmed rev 9's mechanisms correct against
source. Security found no new trust-boundary problem; CTO's judgement was
"nothing else in the document needs another round". The operator accepted rev
10 and directed that the plan be written.

Plan review gate: **nine rounds run, rev 9 is the current text.**
Round 1 (first draft) → all three FAIL (9 findings) → rev 2. Round 2 (rev 2) →
Scope PASS, Completeness FAIL (5) → rev 3. Round 3 (rev 3) → Scope PASS,
Completeness FAIL (5), Feasibility FAIL (2, late) → rev 4. Round 4 (rev 4) →
Scope PASS, Completeness FAIL (4), Feasibility FAIL (1) → rev 5. Round 5 (rev
5) → Scope PASS, Feasibility FAIL (1), Completeness FAIL (2) → rev 6. Round 6
(rev 6) → Scope PASS, Feasibility FAIL (2), Completeness FAIL (2) → rev 7.
Round 7 (rev 7) → Scope PASS, Completeness FAIL (2) → rev 8. Round 8 (rev 8) →
Scope PASS, Feasibility PASS, Completeness FAIL (3) → rev 9. Round 9 (rev 9) →
Scope PASS, Completeness PASS; Feasibility pending → rev 10 (carrying the late
round-7 Feasibility fixes). Round 10 runs on fresh reviewers against rev 10.

Every round since round 2 has found only *verification-shaped* defects — a
wrong sub-step reference, a vacuous grep, a missing teardown, a missing import
line — never a wrong mechanism. The design-level decisions (the two parameters,
the facade, the library visibility) have survived every round unchanged. One
rev-6 change was reverted in rev 7 because it contradicted the accepted design
(§0.3's measurement) — recorded, not hidden.

## Plan review gate — round-by-round record

Nine rounds run so far (round 1 on the first draft, round 9 on rev 9 → rev 10).
Two reviewers answered late and their findings are recorded in the round they
were spawned for.
**Scope & Alignment: PASS from round 2 onward. Feasibility and Completeness:
FAIL in every round — the defects below, each fixed in the revision named.**
Every finding was verified against source before it was fixed. From round 2 on
every finding is *verification-shaped* (a wrong anchor, a vacuous grep, a
missing teardown, a missing import line) — no round has changed a mechanism,
and one rev-6 change was reverted in rev 7 for contradicting the accepted
design.

### Round 9 (run on rev 9) — Scope PASS; Completeness PASS; Feasibility FAIL (1) → rev 10

**First round where Scope and Completeness both pass on the same text.** Its
Feasibility reviewer returned one blocking finding (the `allow-newer` range,
row 3 below — the same one the late round-7 reviewer found). Its two nits are
rows 4-5. The late round-7 Feasibility answer also contributed rows 1-2:

| # | Finding | Rev 10 change |
|---|---|---|
| 1 | WU-2's DoD said `grep -n 'proc "signal-cli"' src-chat-channels/` returns nothing — but `grep` exits 2 on a directory (`grep: src-chat-channels/: Is a directory`) and would "pass" without reading anything | the DoD now uses `rg -n …` → 0 hits (2 today, `Signal.hs:166`, `:360`), with a note on why `grep` is the wrong tool here |
| 2 | `Makefile:8` is a comment; the `nix develop` assignment is `Makefile:9` | corrected |
| 3 | `allow-newer:` was given as `:67-73`; the block is `:67-74` and `:74` is `http-media:*` — a literal copy would have dropped it (found by the round-7 reviewer and, independently, by round 9's Feasibility) | range `:67-74`, the dropped pin named |
| 4 | (nit) `Telegram.hs:834` is inside `tgGetFilePath`, not the `tctGetAttachment` binding | the bullet now names the field's binding (`:209`) and `tgGetFilePath` (`:832-834`) separately |
| 5 | (nit) the "Gate status" header still said "six rounds run, rev 7 is the current text" | header updated to rev 9's count |

### Round 8 (run on rev 8) — Scope PASS; Feasibility PASS; Completeness FAIL (3) → rev 9

**First round where two of three lenses pass.** Scope & Alignment PASS,
Feasibility PASS (it verified ~40 line citations and both greps against the
tree), Completeness FAIL on three findings — all verified and fixed here.

| # | Finding | Rev 9 change |
|---|---|---|
| 1 | WU-5's verification was **circular**: the recipe is "checked by walking it — WU-6 3h", but 3h is itself written from the recipe, so an omission in the recipe produces an omission in the walker, not an error. Nothing asserted the doc *contains* Done-when 7's three answers | WU-5's DoD now names **two** checks, neither circular: a **presence checklist** (one named section per Done-when 7 question — the seam, the types, what a suite must provide) and the walk (3h); the circularity of the walk alone is stated |
| 2 | **`TestExecDeny` was built and never exercised** — WU-4 step 4 wires `sdAutonomy`/`sdIsRemote`/`allow_localhost` from `tgoUntrustedExec`, but no WU-6 sub-step runs the deny arm; nor `tgoMaxTurns = Just` nor an exhausted `tgoScript = []` | new WU-6 step **3i**: a second gateway with `TestExecDeny`, asserting `allow_localhost == False` / `sdIsRemote == True` and that an untrusted opcode does not run locally; plus `tgoMaxTurns = Just 3` writing `max_turns = 3` and `tgoScript = []` answering the `done` reply rather than hanging. Table row 4 cites it |
| 3 | The 3a–3h numbering was **out of order** — rev 8 inserted 3h (the recipe walk) before 3g (Telegram), while the text says "numbered 3a-3h so the table cites them exactly" | 3h is back after 3g; the new deny-arm step is 3i; 3a–3i run in order; the count references say 3a-3i |

### Round 7 (run on rev 7) — Scope PASS; Completeness FAIL (2) → rev 8

| # | Finding | Rev 8 change |
|---|---|---|
| 1 | WU-5's DoD claimed the recipe is "checked by walking it — WU-6's throwaway package is built from the recipe's own text", but no WU-6 step said so: the walk was unowned | new WU-6 step **3h** — the throwaway package is written from the recipe's text, and a step the recipe omits shows up as a compile error; table row 7 cites it |
| 2 | Row 8 cited `git diff --stat test/` is empty, but no numbered step ran it | WU-6 gains step **5** — `git diff --stat test/` empty against the branch base; row 8 cites it; DoD says "steps 1-5" |
| 3 | (nit) 3g says "all eight Bot API calls" but enumerates ten exercises | reworded — eight *methods*, ten exercises |
| 4 | (nit) the plan never said how `TelegramOrigin` renders back to `Text` for the kept-`Text` `tgFetchAttachment` at its one capture site (`Telegram.hs:209`) | WU-1 step 3 names `telegramOriginText :: TelegramOrigin -> Text` (unexported, same module) at that site |

### Round 6 (run on rev 6) — Scope PASS; Feasibility FAIL (2); Completeness FAIL (2) → rev 7

| # | Finding | Rev 7 change |
|---|---|---|
| 1 | `cabal.project` has **7** `source-repository-package` stanzas, not 9 — the plan said "9 … and the two others", naming two that do not exist | the seven lines enumerated (`:16,23,30,37,44,53,61`) with their names; the gate-log count corrected |
| 2 | Rev 6's `seal-gateway-types` drop contradicted design §0.3, which *measured* that a public sub-library may depend on a private sibling (`seal-chat-channels` is public and does) | **reverted** — the `test-harness` stanza is design §3.1 verbatim, `seal-gateway-types` restored, §0.3's measurement quoted |
| 3 | WU-2 never accounted for the **explicit import list** at `Serve.hs:50-51` — unused import + unimported names, a `-Werror` build failure on its own DoD | WU-2 names the import edit; its Files line cites `:50-51` |
| 4 | WU-1 has the same gap — `telegramApiOrigin` is not in `Serve.hs:52-53`'s import list | WU-1 names the `:52-53` edit; its Files line cites it |
| 5 | (nit) `Telegram.hs:1028,1035` are signatures; bodies are `:1030`, `:1037` | annotated in the baseline table |

### Round 5 (run on rev 5) — Scope PASS; Feasibility FAIL (1); Completeness FAIL (2) → rev 6

| # | Finding | Rev 6 change |
|---|---|---|
| 1 | The `BootPlan` literal could not compile: `origin = …` is not a field, 3 of 5 fields were omitted under `-Werror`, and `tshow` is module-private (`BootPlan.hs:259`) | a code block naming all five fields, `T.pack (show port)` |
| 2 | 3g forked the Telegram channel with **no teardown** (frozen Constraints: `sctClose`/`tctClose`); the reader is a blocking `getUpdates` long-poll and `tctClose = pure ()` (`Telegram.hs:210`) | 3g gains `killThread tid` + `tctClose transport` |
| 3 | Row 2 claimed "all eight Bot API calls behaviourally" but 3g never named `getUpdates` (`Telegram.hs:466-467`) | 3g exercises all eight, adding `getUpdates` through `tctReceive` (`Telegram.hs:201`) |

### Round 4 (run on rev 4) — Scope PASS; Completeness FAIL (4); Feasibility FAIL (1) → rev 5

| # | Finding | Rev 5 change |
|---|---|---|
| 1 | The step-4 grep was **vacuous**: `telegramApiBase <\s*\+` matches 0 lines on today's tree (rg reads `\s` literally) | now `telegramApiBase\s*<>` — measured 8 hits today, must be 0 after WU-1 |
| 2 | Done-when 1 half-covered: the loop driven for Signal only; the WS client never driven by a real turn | 3g forks `withTelegramChatChannel … runChatChannel` and asserts a real turn over the HTTP+WS client |
| 3 | Done-when 2's "every Bot API call" rested on the vacuous grep for five of eight calls | 3g exercises all eight behaviourally |
| 4 | The `withSignalChatChannel … $ \chan -> runChatChannel …` call was written flat against the real 5-arg shape (`Signal.hs:695-702`) | spelled out as a code block with the signature and `instance ChatChannel SignalChatChannel` (`:606`) |
| 5 | WU-1's DoD grep disagreed with step 4's, and step 4 said "Two greps" while listing three | WU-1's DoD uses the same pattern; step 4 says "Three commands" |

### Round 3 (run on rev 3) — Scope PASS; Completeness FAIL (5); Feasibility FAIL (2, late) → rev 4

| # | Finding | Rev 4 change |
|---|---|---|
| 1 | 3c never named the transport; no sub-step drove a **real** Signal transport (`scpArgs`, JSON-RPC framing, the `--version` success path unverified) | 3c builds it via `mkRealSignalChatTransportWith` over a stand-in `signal-cli` |
| 2 | 3a's `/nonexistent` → `Left` proves nothing (a hardcoded probe also returns `Left`) | 3a adds the **positive** assertion: a temp shim named by `SignalCliProgram shimPath []` brings the transport up |
| 3 | 3c omitted the forked channel's teardown | 3c ends with `killThread tid` + `sctClose transport` |
| 4 | The plan said "numbered 3a-3e" while WU-6 ran 3a-3g out of order; "see below" for an above step | reordered 3a–3g; claims corrected |
| 5 | The step-4 grep could never return clean (`api.telegram.org` at `Telegram.hs:185` survives by design) | three greps, each with a stated expected output |
| 6 | Done-when 1's owners omitted WU-1/WU-2 | owners are WU-1, WU-2, WU-3, WU-4 |
| 7 | (Feasibility) `/tmp` package could not resolve `seal-harness`: it is not on Hackage and `cabal.project` needs its pins + `allow-newer:` | WU-6 step 3 says to copy them and run in `nix develop` |
| 8 | (Feasibility) `seal-gateway-types` private → dropped in rev 4 | **this was wrong**; reverted in rev 7 (see round 6 #2) |

### Round 2 (run on rev 2) — Scope PASS; Completeness FAIL (5) → rev 3

| # | Finding | Rev 3 change |
|---|---|---|
| 1 | WU-6's DoD demanded the output in a PR body — but this work opens no PR (Constraints: "Local only for now") | recorded in a verification note committed on this branch |
| 2 | WU-4's DoD named "step 3's fourth bullet" while describing 3b + 3c | "3b and 3c" |
| 3 | Done-when 9's "nothing new under `~/.seal/`" had no observation; `sshMuxBaseDir` really does write `~/.seal/ssh-mux` (`Remote.hs:198-204`) | 3f: snapshot `~/.seal/` before/after and diff |
| 4 | `"http://127.0.0.1:8081"` was called what `TelegramFetchSpec` passes — it derives a dynamic port (`:76`), literal only at `:278` | reworded; list uses `http://127.0.0.1:<port>` |
| 5 | Telegram side of Done-when 1/2 only structurally verified | 3g: construct `mkRealTelegramChatTransport` + `withTelegramChatChannel` against a stand-in Bot API |

### Round 1 (run on the first draft) — all three FAIL; nine findings → rev 2

| # | Finding | Rev 2 change |
|---|---|---|
| 1 | (Scope) Done-when 5 ("a channel configured from the public surface runs a real turn, sends observable") had no owner | 3c drives the whole path: `resolveChannelConfig` → forked channel → one scripted turn → `tgAwaitTurn` → transcript + observed send. WU-4 gains step 8 on the reachable `Seal.Channels.Config` seam |
| 2 | (Completeness) Done-when 6 had no verification | 3d names all four fault cases |
| 3 | (Completeness) the table cited "step 3" for checks step 3 did not contain | WU-6's checks numbered 3a–3g; rows cite exactly |
| 4 | (Completeness) Done-when 4's "a service token the test controls" unaddressed | WU-4 step 6: `tgServiceToken` is the minted `naServiceToken` on `NewAccess` (`AccessControl.hs:163`); no knob added |
| 5 | (Completeness) WU-4's DoD was "a compile is the check here" | names 3b/3c and says why a compile is insufficient |
| 6 | (Completeness) `tempfile` vs `temporary` | fixed |
| 7 | (Feasibility) WU-4 never constructed `CloneDeps` (the 5th arg of `cachedSessionExec`, `ExecCache.hs:125`); `cloneDepsForApiDeps` is private (`API.hs:3234`) | WU-4 spells out the 7-field literal (`Clone.hs:244-264`) with `cdSshAgent = mkFakeSshAgentHandle sshCalls (SshAgentEnv "" "")` (`Agent.hs:311`), never `mkRealSshAgentHandle` (`:159`) |
| 8 | (Feasibility) `SessionRuntime` fields cited at `Store.hs:69-73`; they are `:71-75` | fixed |
| 9 | (Feasibility, minor) `probeSignalCli` cited to `:369` (ends `:365`); `Remote.hs` is `Tools/Exec/Remote.hs` | both fixed |

## What this builds

Two constructors lose a hardcoded constant and gain a parameter; one sub-library
becomes public; a new test-support sub-library owns the gateway assembly an
out-of-tree test package cannot; the recipe for adding a third channel is
written down.

One sentence of value: **an out-of-tree Cabal package links `seal-harness` and
drives the real Signal/Telegram channel code against a stand-in platform on
localhost, with the real gateway behind it, without ever editing
`seal-harness` to add a test.**

## Verified baseline (measured on this branch, not assumed)

| Fact | How verified | Result |
|---|---|---|
| `telegramApiOrigin` / `telegramApiBase` are top-level constants | `Telegram.hs:184-189` | `"https://api.telegram.org"` / `<> "/bot"` |
| Sites taking the origin | `Telegram.hs:209` (`tgFetchAttachment mgr telegramApiOrigin token`) | row 1 of design §1.1 |
| Sites reading the constant | `Telegram.hs:467, 748, 997, 1045, 1075, 1131, 1159, 1177` | 8 sites |
| Wrappers delegating to `tgSendMessageViaApi` | `Telegram.hs:1028, 1035` (sig; bodies `:1030`, `:1037`) | need threading |
| `mkRealTelegramChatTransport` in-tree callers | grep `src/` | 1: `Serve.hs:1236` |
| `tgSetCommandsViaApi` in-tree callers | grep `src/` | 1: `Serve.hs:1245` |
| `tgFetchAttachment` signature | `Telegram.hs:813` | `Manager -> Text -> Text -> Text -> IO (Either Text ByteString)` — keeps it (§1.3) |
| `mkRealSignalChatTransport` signature/caller | `Signal.hs:158`; `Serve.hs:1223` | `Text -> IO (Either Text SignalChatTransport)` |
| `probeSignalCli` runs a bare `signal-cli --version` | `Signal.hs:356-365` | hardcodes `proc "signal-cli"` |
| the spawn hardcodes `proc "signal-cli"` | `Signal.hs:164-171` | argv `["--output=json","--trust-new-identities=always","-u",account,"jsonRpc"]` |
| `seal-chat-channels` exposes 16 modules | `seal-harness.cabal:86-126` | all `Seal.Channels.Chat.*` |
| no `visibility` line on any stanza | grep `seal-harness.cabal` | zero hits; `cabal-version: 3.0` at `:1` |
| `Seal.Command.Serve` exports | `Serve.hs:6-8` | `runServeMain` only — `gatewayManager` must be added (`:1145-1151`) |
| `ApiDeps` field count | `API.hs:246` | 35 (`adSecurityConfig :: IO (Either Text SecurityConfig)` at `:288`) |
| `SendDeps` field count | `Send.hs:172` | 37 (`sdTurnComplete` `:297`, `sdIsRemote` `:251`, `sdRemoteRunner` `:259`) |
| `gatewayAppWithStream` | `Server.hs:112-120` | `SealLogger -> Maybe AccessControlHandle -> ApiDeps -> Maybe FilePath -> StreamGuard -> StreamBroker -> Application` |
| `newAccessControlHandle` | `AccessControl.hs:254` | takes `SealPaths` and `BootPlan`; returns `NewAccess`; mints `naServiceToken` per boot (`:256`, field at `:163`) — the handle is opaque (`:149-155`) |
| `cachedSessionExec` | `Session/ExecCache.hs:123-127` | 8 args ending `IO SessionExec` — the `adMkSessionExec` seam |
| `mkFakeRemoteRunner` | `Tools/Exec/Remote.hs:585` | `Either ExecError Text -> RemoteRunner` |
| `CloneDeps` shape | `SourceControl/Clone.hs:244-264` | 7 fields; `cdSshAgent :: SshAgentHandle` is the one that can spawn a process |
| `mkFakeSshAgentHandle` | `Tools/Ssh/Agent.hs:311` | `IORef [FakeAgentCall] -> SshAgentEnv -> SshAgentHandle` — no process spawned |
| `cloneDepsForApiDeps` is private | `API.hs:3234`, not in the export list `:4-21` | the facade must build its own `CloneDeps` literal |
| `newBackends` | `Core/Backends.hs:85` | `SealPaths -> ConfigRepo -> EmbeddingBackend -> IO Backends` |
| `nullEmbeddingBackend` | `Memory/Embedding.hs:46` | yes |
| `SealPaths` fields | `Paths.hs:75-81` | `spHome, spConfig, spState, spKeys, spCache` |
| `VaultRuntime` fields | `Vault/Commands.hs:59` | `vrPaths, vrConfigPath, vrHandleRef :: IORef (Maybe VaultHandle)` |
| `SessionRuntime` fields | `Session/Store.hs:71-75` | `srPaths, srConfigPath, srActive :: IORef SessionMeta` (`:74`) |
| `testSealLogger` | `Logging/Logger.hs:116` | `IO SealLogger` |
| `stubSetupDeps` | `Gateway/Setup.hs:172` | exists in the library |
| `temporary` in deps | `seal-harness.cabal:451` (lib), `:525` (test-suite) | present |
| `Makefile` lint glob | `Makefile:32` | `hlint src/ test/` — needs `src-test-harness/` |
| warp `openFreePort` export | out-of-tree (warp 3.4.13.1) | design §3.3; not verifiable here — recorded as such |

## Scope

**In:** `seal-harness.cabal` (two stanza edits + one new library);
`src-chat-channels/Seal/Channels/Chat/Telegram.hs` (`TelegramOrigin` +
threading); `src-chat-channels/Seal/Channels/Chat/Signal.hs`
(`SignalCliProgram` + `mkRealSignalChatTransportWith`); `Seal.Command.Serve`
(3 sites + 1 export); `src-test-harness/Seal/TestSupport/{Gateway,Vault,
ScriptProvider}.hs` (new); `docs/superpowers/plans/2026-12-22-adding-a-chat-channel.md`
(the recipe); `docs/superpowers/plans/2026-12-22-chat-channel-mock-verification.md`
(the WU-6 output note — created at WU-6); `Makefile` (lint glob).

**Out:** everything in the requirements' "Out of scope" — no stand-in platform,
no fake Bot API or fake `signal-cli` in this tree, no in-tree test added or
edited, no config key/env var/flag, no change to `seal serve`'s behaviour, no
gateway/frontend change, no in-tree `PATH` shim removal, and none of the
PRE-EXISTING items in design §6 (they are filings, not work here).

**No opcode touches `~/.seal/`** — by construction: no opcode is added or
changed, and the facade resolves every path under its own
`withSystemTempDirectory` tree (design §3.3).

---

## WU-1 — Telegram: the origin becomes a parameter

**Files:** `src-chat-channels/Seal/Channels/Chat/Telegram.hs`,
`src/Seal/Command/Serve.hs` (`:1236`, `:1245` and the import list at
`:52-53`).

**No test file is added or edited** — Done-when 8 forbids an in-tree test, and
design §4 says explicitly "No in-tree test is added or edited". So the usual
"RED spec first" is not available here: this WU's RED is the **throwaway
external package** at WU-6 (which exercises `mkTelegramOrigin` and the
threaded origin from outside the tree), plus `make check` staying green with
every existing spec untouched. The pure smart constructor's cases are the
acceptance list for WU-6's external checks:

  `"https://api.telegram.org"` → `Right`; `"http://127.0.0.1:8081"` → `Right`
  (a loopback origin with a port, the shape `TelegramFetchSpec` builds from a
  live socket — `TelegramFetchSpec.hs:76`, and it also passes
  `http://127.0.0.1:1` at `:278`); `""` → `Left`;
  `"ftp://host"` → `Left`; `"https://host/path"` → `Left`;
  `"https://host?q=1"` → `Left`; `"https://host#f"` → `Left`;
  `"https://user@host"` → `Left`; `"https://host/"` (trailing slash) →
  `Left`; `"-https://host"` (leading dash) → `Left`; and for any accepted
  origin `o`, no `/`, `?`, `#` or `@` survives after the scheme.

**TDD order**

1. RED (compile-level): change `mkRealTelegramChatTransport`'s signature and
   `tgSetCommandsViaApi`'s, and watch the two `Serve.hs` call sites fail to
   typecheck. That is the failing test this WU has.
2. GREEN: in `Telegram.hs`
   ```haskell
   newtype TelegramOrigin = TelegramOrigin Text   -- constructor not exported
   mkTelegramOrigin :: Text -> Either Text TelegramOrigin
   telegramApiOrigin :: TelegramOrigin            -- the production value
   telegramApiBase :: TelegramOrigin -> Text      -- origin <> "/bot"
   ```
   The smart constructor is scheme-first: accept only `"http://"` or
   `"https://"` followed by a non-empty `host[:port]`, nothing else. Export
   `TelegramOrigin`, `mkTelegramOrigin`, `telegramApiOrigin`.
   **`TelegramOrigin`'s constructor is not exported** (design §1.2 — a
   hand-built origin could smuggle a path/userinfo next to the token).
3. Thread the origin through the 8 constant readers + the 2 wrappers + the
   transport constructor. Each becomes an explicit-argument function; the
   transport captures it at construction, as the token and manager already
   are:
   ```haskell
   mkRealTelegramChatTransport
     :: TelegramOrigin -> Text -> Manager -> IO TelegramChatTransport
   tgSetCommandsViaApi
     :: Manager -> TelegramOrigin -> Text -> [BotCommand] -> IO (Either Text ())
   ```
   `tgFetchAttachment :: Manager -> Text -> Text -> Text -> IO (Either Text ByteString)`
   **keeps its `Text` signature** and `mkTelegramOrigin`s its argument,
   returning `Left` on a bad one — so `TelegramFetchSpec` (which passes
   `"http://127.0.0.1:<port>"`) is untouched.
   The transport's own capture site (`Telegram.hs:209`,
   `tctGetAttachment = tgFetchAttachment mgr telegramApiOrigin token`) still
   needs a `Text` for it: unwrap the newtype at that one point with a small
   `telegramOriginText :: TelegramOrigin -> Text` helper (in the same module,
   unexported) and write
   `tgFetchAttachment mgr (telegramOriginText origin) token`, where `origin`
   is the constructor argument the transport captured. Nothing else needs the
   unwrap — the other helpers take `TelegramOrigin` and call
   `telegramApiBase origin` themselves.
4. `Serve.hs:1236` → `mkRealTelegramChatTransport ChatTelegram.telegramApiOrigin tokenText mgr`;
   `Serve.hs:1245` → `tgSetCommandsViaApi mgr ChatTelegram.telegramApiOrigin tokenText`.
   **Add `telegramApiOrigin` to the explicit import list at
   `Serve.hs:52-53`** — today it is
   `import Seal.Channels.Chat.Telegram as ChatTelegram
   (withTelegramChatChannel, mkRealTelegramChatTransport, tgSetCommandsViaApi)`,
   so the two new uses would not resolve. Rewrite to add `telegramApiOrigin`
   (and `TelegramOrigin` if the type is named there).
   `seal serve` passes the production constant, so shipped behaviour is
   identical (Done-when 2, 9).

**DoD:** `make check` green with **no edit at all under `test/`**;
`rg -n 'telegramApiBase\s*<>' src-chat-channels/` returns **0** hits (8
today — the same pattern WU-6 step 4 uses, so the two cannot disagree: after
threading, every site reads `telegramApiBase origin <> …`, which the pattern
no longer matches); the `mkTelegramOrigin` acceptance list above is exercised
by WU-6's throwaway package.

---

## WU-2 — Signal: the program becomes a parameter

Depends on nothing (parallel with WU-1).

**Files:** `src-chat-channels/Seal/Channels/Chat/Signal.hs`,
`src/Seal/Command/Serve.hs` (`:1223` and the import list at `:50-51`).

**Again: no in-tree test** (Done-when 8). The acceptance facts, checked from
WU-6's external package:

  `signalCliDefault == SignalCliProgram "signal-cli" []`; the argv for a
  `SignalCliProgram` + account is
  `scpArgs <> ["--output=json","--trust-new-identities=always","-u",account,"jsonRpc"]`
  with `scpPath` as the **program** argument of `proc`, never an argv element
  (a path with spaces is fine: `proc` takes argv — design §6.5); and
  `mkRealSignalChatTransportWith (SignalCliProgram "/nonexistent/signal-cli" [])
  "acct"` returns `Left` (the version probe fails).

**TDD order**

1. RED (compile-level): introduce `mkRealSignalChatTransportWith` and watch
   `SignalAdapterSpec.hs:522` still compile against the kept wrapper — the
   wrapper is what makes "the existing spec is untouched" true.
2. GREEN: in `Signal.hs`
   ```haskell
   data SignalCliProgram = SignalCliProgram
     { scpPath :: !FilePath
     , scpArgs :: ![String] }

   signalCliDefault :: SignalCliProgram
   signalCliDefault = SignalCliProgram "signal-cli" []

   signalCliArgv :: SignalCliProgram -> Text -> [String]

   mkRealSignalChatTransportWith
     :: SignalCliProgram -> Text -> IO (Either Text SignalChatTransport)

   mkRealSignalChatTransport :: Text -> IO (Either Text SignalChatTransport)
   mkRealSignalChatTransport = mkRealSignalChatTransportWith signalCliDefault
   ```
   `probeSignalCli` takes the same `SignalCliProgram`, so the `--version`
   probe and the spawn can never disagree about which binary runs. Export
   the new names; keep `mkRealSignalChatTransport` as the wrapper.
3. Factor the argv into a pure `signalCliArgv :: SignalCliProgram -> Text ->
   [String]` so WU-6's external package can assert on it without spawning.
4. `Serve.hs:1223` → `mkRealSignalChatTransportWith signalCliDefault accountText`
   (so `seal serve` is visibly the default-program caller). **The import list
   at `Serve.hs:50-51` must change too** — it is explicit:
   `import Seal.Channels.Chat.Signal as ChatSignal (withSignalChatChannel,
   mkRealSignalChatTransport)`. Rewrite to `(withSignalChatChannel,
   mkRealSignalChatTransportWith, signalCliDefault)`. Without this the build
   fails under `-Werror` (one unused import, two unimported names) — WU-2's
   own DoD.
5. The existing `SignalAdapterSpec.hs:495-522` writes a `PATH` shim; **do not
   touch it** (design §6.9, a PRE-EXISTING filing).

**DoD:** `make check` green with `SignalAdapterSpec` unchanged;
`rg -n 'proc "signal-cli"' src-chat-channels/` returns **0** hits (2 today, at
`Signal.hs:166` and `:360`) — the `rg` form, not `grep`: `grep -n … src-chat-channels/`
exits 2 on a directory and would "pass" without reading anything. Both the
probe and the spawn go through `scpPath`.

---

## WU-3 — `seal-chat-channels` public; `test-harness` library skeleton

Depends on nothing, but must precede WU-4.

**Files:** `seal-harness.cabal`; new
`src-test-harness/Seal/TestSupport/Vault.hs`,
`src-test-harness/Seal/TestSupport/ScriptProvider.hs`;
`test/Seal/TestSupport/...` — **none** (the in-tree suite does not depend on
the new library; design §3.1).

**TDD order**

1. `seal-harness.cabal`: add `visibility: public` to `library seal-chat-channels`
   (the stanza at `:86`); add a new stanza:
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
           aeson, async, bytestring, containers, directory, filepath,
           http-client, network, stm, text, time, temporary, warp, wai,
           wai-websockets, websockets
       hs-source-dirs: src-test-harness
   ```
   (`temporary` is already a dep at `:451`/`:525`; list it explicitly.)
   The stanza is design §3.1's, verbatim — `seal-gateway-types` **is** in the
   `build-depends` and stays. Design §0.3 **measured** (three-library
   throwaway package) that a consumer of a public sub-library still works
   when that library depends on a private sibling (`seal-gateway-types` has
   no `visibility` line, `seal-harness.cabal:52`); what an out-of-tree
   consumer cannot do is *import* `Seal.Gateway.Types.*` directly, which the
   suite never needs — `Seal.Core.*` re-exports the same types
   (`Seal.Core.AllowList:21`, `Seal.Core.ChannelKind:14`,
   `Seal.Core.MessageSource:28`). §0.3's pre-authorised one-line fallback
   (`visibility: public` on `seal-gateway-types`) is not spent here.
2. Write `Seal.TestSupport.Vault`: `makeFakeVaultRuntime ::
   [(Text, ByteString)] -> IO VaultRuntime` — the same shape as
   `test/Seal/TestHelpers/FakeVault.hs` (`VaultHandle` over an `IORef Map`),
   built over the path-less record literal with `vrHandleRef`. It stands in
   for key material, not for a chat platform (design §3.5).
3. Write `Seal.TestSupport.ScriptProvider`: the in-tree `ScriptProvider` copy
   (`IORef [CompletionResponse]`, `atomicModifyIORef'` FIFO pop, exhausted →
   `CompletionResponse [CbText "done"] StopEnd (Usage 0 0)`). The 3 in-tree
   importers are **not** repointed (design §6.3).
4. Stub `Seal.TestSupport.Gateway` with the exports WU-4 fills in, so the
   package compiles at this WU's end.

**DoD:** `cabal build all` clean under `-Werror` with the new stanza; the
in-tree test-suite still builds and `make check` is green; a throwaway
consumer package can `build-depends: seal-harness:seal-chat-channels` (this is
the measurement design §0.1/§0.2 recorded).

---

## WU-4 — `Seal.TestSupport.Gateway`: the facade

Depends on WU-3. **The largest unit** — it owns the 35 + 37 field assembly and
the bind-first ordering.

**Files:** `src-test-harness/Seal/TestSupport/Gateway.hs`.

**TDD order** (a facade's RED is a compile-failure test: write the call, see
it fail to typecheck, then build the type)

1. RED: write the public surface as types first —
   ```haskell
   data TestGateway = TestGateway
     { tgPort         :: !Int
     , tgBaseUrl      :: !Text
     , tgServiceToken :: !Text
     , tgManager      :: !Manager
     , tgScript       :: !(IORef [CompletionResponse])
     , tgPaths        :: !SealPaths
     , tgDeps         :: !ApiDeps
     , tgSessions     :: !(IO [SessionMeta])
     , tgTranscript   :: !(SessionId -> IO [Value])
     , tgAwaitTurn    :: !(IO (Maybe (SessionId, Either Text ())))
     }

   data TestGatewayOptions = TestGatewayOptions
     { tgoScript        :: ![CompletionResponse]   -- default []
     , tgoUntrustedExec :: !TestUntrustedExec      -- default TestExecLocal
     , tgoMaxTurns      :: !(Maybe Int)             -- default Nothing
     , tgoTurnTimeoutUs :: !Int                     -- default 10_000_000
     }

   data TestUntrustedExec = TestExecLocal | TestExecDeny

   defaultTestGatewayOptions :: TestGatewayOptions

   withTestGateway :: TestGatewayOptions -> (TestGateway -> IO a) -> IO a
   ```
2. Bind **first** (design §3.3 — `withApplicationSettings` evaluates `mkApp`
   before binding):
   ```haskell
   withSystemTempDirectory "seal-test" $ \tmp ->
     bracket openFreePort (close . snd) $ \(port, sock) -> do
       ready <- newEmptyMVar
       -- build paths, handles, ApiDeps/SendDeps with `port`
       let ss = setHost "127.0.0.1" $ setPort port $
                  setBeforeMainLoop (putMVar ready ()) defaultSettings
       race_ (runSettingsSocket ss sock app)
             (timeout (tgoTurnTimeoutUs opts) (takeMVar ready) >>=
                \case Nothing -> fail "gateway did not bind"
                       Just () -> body gw)
   ```
3. Temp tree under `tmp`: `home/`, `state/`, `config/`, `keys/`, `cache/`
   as the five `SealPaths` fields (`Paths.hs:75-81`). Then
   `ensureConfigRepo configRoot`; `saveSecurityConfig` with `allow_localhost`
   derived from `tgoUntrustedExec` only; `config.toml` only when
   `tgoMaxTurns` is `Just`. **Assert `<tmp>/home/machines.toml` is absent**
   (`machinesFilePath paths = spHome </> "machines.toml"`, `Paths.hs:166`)
   and write no `machines.toml`.
4. Build the deps **inside** `seal-harness`. Every `ApiDeps` and `SendDeps`
   field takes the value design §3.3's tables name; the ten shared instances
   are shared, not rebuilt. The load-bearing ones:
   - `adSecurityConfig = pure (Right secCfg)` (`API.hs:288` is
     `IO (Either Text SecurityConfig)`).
   - `adMkSessionExec = Just (\sid -> cachedSessionExec … (mkFakeRemoteRunner
     (Left ExecRemoteRequired)) …)` — **never `Nothing`** (`API.hs:3272`
     hardcodes the real runner in that branch).
   - `sdRemoteRunner = Just (mkFakeRemoteRunner (Left ExecRemoteRequired))` —
     never `Nothing` (`fromMaybe mkRealRemoteRunner`, `API.hs:3330`).
   - `sdTmuxRunner = TmuxRunner (const (pure (Left HeTmuxMissing)))`.
   - **`CloneDeps` — the facade builds its own literal.** `cachedSessionExec`
     takes a `CloneDeps` as its 5th argument (`Session/ExecCache.hs:125`) and
     the in-tree builder `cloneDepsForApiDeps` (`API.hs:3234`) is **not
     exported** (`API.hs:4-21`), so `src-test-harness` supplies the seven
     fields itself (`SourceControl/Clone.hs:244-264`):
     ```haskell
     CloneDeps
       { Clone.cdVault           = fakeVault
       , Clone.cdRepoReg         = repoRegH
       , Clone.cdSshAgent        = mkFakeSshAgentHandle sshCalls (SshAgentEnv "" "")
       , Clone.cdAgentRegistry   = agentRegH
       , Clone.cdPinnedKnownHosts = pinnedGithubKnownHosts
       , Clone.cdKeyfilesDir     = repoKeysDir paths
       , Clone.cdIsRemote        = False
       }
     ```
     `cdSshAgent` is `mkFakeSshAgentHandle` (`Tools/Ssh/Agent.hs:311`) — never
     `mkRealSshAgentHandle` (`:159`), which really spawns `ssh-agent`/`ssh-add`
     (design §6.10's PRE-EXISTING residual). This is the facade choosing the
     fake on its own seam; it does **not** fix the three in-tree sites (those
     stay filed). `sshCalls :: IORef [FakeAgentCall]` is a local the facade
     discards or exposes if a test wants to assert an agent call.
   - `sdAutonomy = if deny then Policy.Deny else Policy.Full`;
     `sdIsRemote = deny`; `allow_localhost = not deny` — one source of truth
     (`tgoUntrustedExec`).
   - `sdResolve = \_ -> pure (Right (SomeProvider (ScriptProvider scriptRef),
     ModelId "test"))`.
   - `sdTurnComplete` records into a `TQueue`; `tgAwaitTurn` reads it under
     `tgoTurnTimeoutUs`, `Nothing` on timeout.
   - `tgTranscript sid` reads `readSessionMeta paths sid` for `smModel` /
     `showIso (smCreatedAt)` then `readTranscriptEntries` (design §3.4).
   - `tgManager = gatewayManager logger gwCfgServer "127.0.0.1" serviceToken`
     with `gwCfgServer = defaultGatewayConfig { gcHost = "127.0.0.1",
     gcPort = port }`.
5. `AccessUnconfigured` `BootPlan` — **all five fields named, no ellipsis**
   (`BootPlan.hs:137-144`: `bpMode`, `bpOrigin`, `bpRpId`, `bpCreds`,
   `bpMintGrant`; a partial literal fails under `-Werror`, the same rule as
   the `StreamGuard` below):
   ```haskell
   let origin :: Text
       origin = "http://127.0.0.1:" <> T.pack (show port)   -- T.pack . show
   BootPlan
     { bpMode      = AccessUnconfigured
     , bpOrigin    = Just origin       -- the same value as adCanonicalOrigin
     , bpRpId      = Just "127.0.0.1"
     , bpCreds     = Map.empty
     , bpMintGrant = Nothing           -- nothing minted: no grant write
     }
   ```
   Built as a record literal, **not** via `bootPlan` — `mintFor` returns
   `Just CliToken` for `AccessUnconfigured` too (`BootPlan.hs:253`), which
   would mint a grant and write into the temp tree. `T.pack (show port)`, not
   `tshow` — `tshow` is module-private at `BootPlan.hs:259` (absent from the
   export list `:21-32`). `newAccessControlHandle paths plan` mints
   `naServiceToken` per boot (`AccessControl.hs:256`), on the `NewAccess`
   it returns (`naHandle` is the handle, `naServiceToken` the token).
6. Serve: `gatewayAppWithStream logger (Just access) deps Nothing guard broker`
   with the **six-field** `StreamGuard` — all six named, no ellipsis
   (`-Werror` fails a partial record literal; `Stream.hs:125-143`):
   ```haskell
   StreamGuard
     { sgAllowedOrigins  = []            -- the wildcard arm (:272)
     , sgGlobalCap       = 10
     , sgTabsHandle      = tabsH
     , sgPaths           = paths
     , sgHeartbeatSeconds = 3600         -- out of the way of assertions
     , sgAccessControl   = Just access
     }
   ```
   The service token is **minted by the gateway**, not chosen by the test:
   `newAccessControlHandle` calls `generateToken 32` (`AccessControl.hs:256`)
   and the returned `NewAccess` carries it as `naServiceToken`
   (`AccessControl.hs:163`; the handle itself is opaque, `:149-155`).
   `tgServiceToken` is that
   value, read from the handle — so "a service token the test controls"
   (Done-when 4) is satisfied by the test *holding* the minted token and
   passing it to `startWsClient`/`gatewayManager`, not by the test picking
   its own. Do **not** add a `tgoServiceToken :: Maybe Text` knob: the
   requirement does not ask for one, and a caller-chosen token would mean the
   facade writing a token into the access-control handle instead of the
   handle minting it — a change to the trust boundary for no gain.
7. `Seal.Command.Serve` exports `gatewayManager` (WU-1/2 edit `Serve.hs`
   already; this is the one export line, `Serve.hs:6-8`).
8. **The channel-config seam is already reachable and needs no new export.**
   `Seal.Channels.Config` is in the main library's exposed-modules
   (`seal-harness.cabal:255`): `ChannelConfig`, `resolveChannelConfig`
   (`Channels/Config.hs:194`), `ResolvedChannel`
   (`ResolvedSignal | ResolvedTelegram`, carrying the account/token, chunk
   limit and `AllowList UserId`). `ChannelKind` is in `seal-gateway-types`
   and re-exported by `Seal.Core.ChannelKind`; `AllowAll`/`AllowOnly` by
   `Seal.Core.AllowList`. A suite therefore configures a channel the way
   `seal serve` does, and WU-6's third bullet drives it.

**DoD:** `cabal build all` clean under `-Werror`; `make check` green. **The
named verification is WU-6 3b and 3c** (`withTestGateway` builds all 72
fields, the gateway answers `/api/health`, the WS handshake returns
`Right`, and a configured channel runs a turn) — there is no in-tree test
because Done-when 8 forbids one. A compile alone is *not* the DoD: a facade
that compiles with a wrong `adMkSessionExec`/`sdRemoteRunner`/`adSecurityConfig`
would still compile and still pass `make check`, which is why WU-6 drives it.

---

## WU-5 — the recipe and the lint glob

Depends on WU-1, WU-2, WU-4 (it describes them).

**Files:** `docs/superpowers/plans/2026-12-22-adding-a-chat-channel.md` (new),
`Makefile` (`:32`).

1. Write the recipe (Done-when 7). It carries:
   - the external package's `build-depends` triple — `seal-harness`,
     `seal-harness:test-harness`, `seal-harness:seal-chat-channels` — and why
     the main library is needed (`AllowAll`/`AllowOnly` via
     `Seal.Core.AllowList`, `CompletionResponse` via
     `Seal.Providers.Class:295`);
   - what a channel's transport constructor must take (its platform address
     as a parameter), which class it implements (`ChatChannel`);
   - what the external suite must provide: a stand-in bound on localhost that
     honours the platform's long-poll, how it observes outbound calls, **and
     that the platform transport takes a bare manager of its own — never
     `tgManager`**;
   - the four seams that must not be hardcoded (base URL, program path,
     credential source, message-id format);
   - how a test asserts on the transcript (`channel` / `userId` on the
     `"direction": "request"` entry);
   - Signal and Telegram as the two worked examples;
   - the pre-existing hardcoded `api.telegram.org` at
     `Seal.Command.Channel.hs:647` (`getMe`, setup wizard) as
     not-on-this-path.
2. `Makefile:32`: `$(NIX) hlint src/ test/ src-test-harness/`.

**DoD:** `make lint` reports `No hints` with the new glob; **and the recipe is
checked two ways, neither circular**:

1. **Presence** — a one-line checklist held in WU-5 against Done-when 7's own
   three questions, each answered by a named section of the document (so an
   omission is caught by reading it, not only by a compiler): *which seam the
   transport takes* (`§1 The seam`), *which types it implements*
   (`§2 The types` — `ChatChannel`, `ChatChannelConfig`, the transport
   record), *what a test package has to provide* (`§3 The suite` — the
   `build-depends` triple, the stand-in, the bare manager for the platform
   transport, the long-poll contract).
2. **Walk** — WU-6 step **3h** builds the throwaway package from the
   recipe's own text, so a step the recipe leaves out shows up as a compile
   error or a dead assertion rather than as a sentence nobody tested. *This
   one alone is circular* (a recipe that omits X produces a walker that omits
   X), which is why the presence check is what makes the pair hold.

---

## WU-6 — the proof (no in-tree test)

Depends on WU-1 … WU-5. **Nothing committed** — the throwaway package lives
in `/tmp` and is never added to the repo.

1. `cabal build all` clean under `-Werror`.
2. `make check` green — the existing 6,997 examples, hlint, frontend.
3. A throwaway external package in `/tmp` whose `cabal.project` pins the
   local tree (`packages: . /path/to/seal-harness`) and whose
   `build-depends: seal-harness, seal-harness:test-harness,
   seal-harness:seal-chat-channels` — the project file is what makes the three
   libraries resolve from this checkout rather than Hackage — whose body
   exercises **each** Done-when
   item (it is the only verification for several of them, since no in-tree
   test may be added).

   **The `/tmp` project file must also carry this repo's
   `source-repository-package` pins and `allow-newer:` block** — copy them
   from `cabal.project` — **7** `source-repository-package` stanzas at lines
   `:16`, `:23`, `:30`, `:37`, `:44`, `:53`, `:61` (quantification, topaz,
   trasa, trasa-server, trasa-openapi-hs, openapi-hs, openai) plus the
   `allow-newer:` list at `:67-74` (it ends with `http-media:*` at `:74`, a
   pin a literal copy would otherwise drop) — and
   inside the dev shell (`nix develop`, `Makefile:9`). `seal-harness` is not
   on Hackage and its dependency set does not configure without those pins,
   so a project file with only `packages:` would not configure the package at
   all — and 3a-3i is the only verification for Done-when 1, 2, 4, 5, 6 and
   9. (Simplest form: copy `cabal.project` verbatim and add
   `packages: . /path/to/seal-harness` or a `packages:` line pointing at both.) Its checks are numbered 3a-3i so the table below cites
   them exactly:

   **3a** — **Done-when 2/3 (the two parameters).** `mkTelegramOrigin` on the
     acceptance list from WU-1 (`"https://api.telegram.org"` → `Right`,
     `"http://127.0.0.1:<port>"` → `Right`, `"https://host/path"` → `Left`,
     `"https://user@host"` → `Left`, …); `signalCliDefault` and
     `signalCliArgv`; `mkRealSignalChatTransportWith
     (SignalCliProgram "/nonexistent/signal-cli" []) "acct"` → `Left`.
     **The `Left` alone proves nothing** — a still-hardcoded probe also
     returns `Left` when no `signal-cli` is on `PATH`. So the assertion that
     does prove the parameter is the **positive** one: a temp shim script
     (executable, answers `--version` with exit 0) named by
     `SignalCliProgram shimPath []` makes `mkRealSignalChatTransportWith`
     return `Right` **on a machine with no `signal-cli` installed** — which
     it can only do if the `--version` probe ran `shimPath`.
   **3b** — **Done-when 4 (the bound gateway).** `withTestGateway` returns a
     `TestGateway`; `GET /api/health` on `tgBaseUrl` answers 200 with the
     service token; and a token-bearing WS handshake succeeds —
     `startWsClient False Nothing (Just (tgServiceToken gw)) "127.0.0.1"
     (tgPort gw) (\_ -> pure ())` returns `Right`. Driven directly, not
     through the forked channel (a plain inbound message opens no WS
     connection — `cccStartWs`'s only two call sites are `Loop.hs:784`,
     `:929`).
   **3c** — **Done-when 5 (a configured channel runs a real turn).** Build the
     channel config from the public surface — `ChannelConfig` via
     `Seal.Channels.Config` (`:255` in the main library's exposed-modules),
     `resolveChannelConfig` (`Channels/Config.hs:194`) → `ResolvedSignal
     acct limit allow`, so the allow-list is a real `AllowList UserId`
     (`AllowOnly` from `Seal.Core.AllowList`). Build the **real** transport
     against a **stand-in `signal-cli`**: an executable script in `/tmp`
     (the one 3a's positive assertion names) that answers `--version` with
     exit 0 and then speaks the `jsonRpc` stdio protocol — reading one JSON
     line at a time from stdin and writing one response line per request
     (`signalCliArgv` carries `--output=json`, `-u <account>`, `jsonRpc`, so
     the script sees them in argv and echoes them on a request that carries
     an `id`). `mkRealSignalChatTransportWith (SignalCliProgram shimPath [])
     acct` → `Right transport`. Then fork the channel:
     ```haskell
     tid <- forkIO $
       withSignalChatChannel allow limit 1000000 transport $ \chan ->
         runChatChannel chanCfg chan watchState
     ```
     (`withSignalChatChannel :: AllowList UserId -> Int -> Int ->
     SignalChatTransport -> (SignalChatChannel -> IO a) -> IO a`,
     `Signal.hs:695-702` — the third `Int` is the initial backoff —
     and `instance ChatChannel SignalChatChannel` is at `Signal.hs:606`.)
     It runs against the gateway with the `cccStartWs` override (design
     §3.2); drive one turn with a **scripted** provider (so no model is
     contacted), wait on `tgAwaitTurn`, and assert
     **the send is observable**: the transcript entry the turn wrote
     (`tgTranscript sid`, `"direction": "request"`, `"channel": "signal"`,
     `"userId"`) and the reply the stand-in saw. **Then tear the channel
     down**: `killThread tid` (or a bracket), and `sctClose transport` — a
     stand-in blocked on an empty inbox must not hold the test open
     (requirements, Constraints: "a stand-in that blocks on an empty inbox
     must also let the test finish — the transport already exposes
     `sctClose`/`tctClose`"). This is the only step that proves the whole
     path end to end; the health/handshake checks above do not.
   **3d** — **Done-when 6 (platform misbehaviour), four cases, one per stand-in
     fault.** The suite's stand-in is code the external package writes, so
     the plan's obligation is that the **seam permits** each fault without
     touching shipped code — and that the channel behaves:
     (a) every `sendMessage` answered 403 → the channel survives, and no
     further send is attempted for that message;
     (b) `editMessageText` fails → the turn still completes;
     (c) `getUpdates` returns an API error (`{"ok":false,"description":…}`) →
     the reader does not die;
     (d) `getFile`/download serves a missing or oversized file → the
     attachment is refused, not silently truncated.
     Each is a stand-in response the suite writes, not a code change here —
     the assertion is that the real code path survives it.

   **3e** — **Done-when 8's "seal serve unchanged"** is `make check`, not a
   suite check: the existing 6,997 examples include the channel specs.

   **3f** — **Done-when 9's "nothing new under `~/.seal/`"**, observed rather
   than argued: take a `ls -la ~/.seal` (and `stat` the mtime of any
   `ssh-mux/`) **before** running the suite and **after**, and diff. The
   pre-existing CAF forces `~/.seal/ssh-mux` on the first ssh argv
   (`Tools/Exec/Remote.hs:198-204`), so if that directory is **absent before
   and absent after**, nothing in this run created it; if it is absent before
   and present after, the facade has leaked — a failure to report, not to
   wave through as PRE-EXISTING. (Recording the state before is what makes
   the claim checkable; design §6.12 records the residual, this step checks
   it was not *newly* triggered.)
   **3g** — **Done-when 1 and Done-when 2, the Telegram side.** 3a/3c cover
   the parameters and a Signal channel; the *Telegram adapter and transport*
   are only named in prose. So the throwaway suite also constructs
   `mkRealTelegramChatTransport mkTelegramOrigin… token mgrTelegram` (with
   `mgrTelegram` a bare manager, **never** `tgManager` — design §3.2) and
   `withTelegramChatChannel allow limit 1000000 transport $ \chan ->
   runChatChannel chanCfg chan watchState` (`Telegram.hs:373-382`) — so the
   **generic loop** is driven for Telegram too, not only for Signal (3c) —
   against the same gateway, with the same `cccStartWs` override, pointed at
   a stand-in Bot API on localhost (`the origin is a parameter` —
   `TelegramOrigin` accepts `http://127.0.0.1:<port>`).

   Three assertions:
   - **all eight Bot API methods** Done-when 2 enumerates reach the
     stand-in's origin (ten exercises: `sendMessage` four ways counts once as
     a method). Each is exercised directly through its transport field or
     exported function:
     * the four send shapes — `tctSend` (`sendMessage` plain), `tctSendWithId`
       (a reply, with id), `tctSendWithIdSilently` (no notification),
       `tctSendWithKeyboard` (inline markup);
     * `tctEditMessage` (`editMessageText`), `tctAnswerCallback`
       (`answerCallbackQuery`), `tctEditReplyMarkup`
       (`editMessageReplyMarkup`), `tctGetAttachment` (the `getFile` +
       download pair — the field is bound at `Telegram.hs:209`; `getFile`
       itself is `tgGetFilePath`, `:832-834`, called from `tgFetchAttachment`
       at `:813`), and `tgSetCommandsViaApi mgr origin token cmds`
       (`setMyCommands`);
     * and **`getUpdates`** — the long-poll, which Done-when 2 names first.
       Not through a transport field (the reader drives it):
       `tctReceive` (`Telegram.hs:201`) blocks on the stand-in's
       `getUpdates` (`Telegram.hs:466-467`), so one stand-in poll that
       answers `{"ok":true,"result":[]}` and then releases — or an
       `tctReceive` call with a short `responseTimeout` — is what proves the
       poll used the parameter. Without this the grep would be the only
       evidence, and a grep proves the constant is gone, not that the
       long-poll uses the parameter.
     A hit on the stand-in's path record proves the origin reached each one.
   - **a real turn over the HTTP+WS client**: deliver one message from an
     allow-listed sender, wait on `tgAwaitTurn`, and assert the reply went
     out — this is where the WS *client* is driven by a real turn (3c does it
     for Signal; 3b's one-shot `startWsClient` is only a handshake).
   - **teardown**, the same rule 3c follows: `killThread tid` (or a bracket)
     and `tctClose transport` (`Telegram.hs:210` — a no-op today, but the
     call is the contract). This matters more on this side than on Signal:
     the Telegram reader is a blocking `getUpdates` long-poll on an empty
     stand-in inbox, so a channel left forked would hang the throwaway
     package (requirements, Constraints: "a stand-in that blocks on an empty
     inbox must also let the test finish — the transport already exposes
     `sctClose`/`tctClose`").

   **3h** — **Done-when 7, the recipe walked.** The throwaway package is
   written **from the recipe's text** (`docs/superpowers/plans/2026-12-22-adding-a-chat-channel.md`),
   not from this plan: the `build-depends` triple, the `withTestGateway` call,
   the `cccStartWs` override, the bare manager for the platform transport, the
   long-poll contract for a stand-in, the two seams. A step the recipe omits
   shows up as a compile error or a dead assertion here rather than as a
   sentence nobody tested. If the walk needs something the recipe did not
   say, the fix is to edit the recipe, then re-walk — not to fix the walker
   quietly.

   **3i** — **`tgoUntrustedExec = TestExecDeny` is exercised, not just
   compiled.** WU-4 step 4 wires `sdAutonomy`/`sdIsRemote`/`allow_localhost`
   from that option, and no other step runs the deny arm — so the throwaway
   suite builds a **second** gateway with
   `defaultTestGatewayOptions { tgoUntrustedExec = TestExecDeny }`,
   confirms `adSecurityConfig`'s `allow_localhost` is `False` and
   `sdIsRemote` is `True` (design §3.3's table), and asserts an untrusted
   opcode attempt does not run locally. Two further option boundaries are
   asserted there too, since neither is exercised elsewhere:
   `tgoMaxTurns = Just 3` produces a temp `config.toml` whose
   `max_turns = 3`; and `tgoScript = []` (an exhausted script) answers the
   turn with the `done` reply (`CompletionResponse [CbText "done"] StopEnd
   (Usage 0 0)`) rather than hanging.

4. Grep proof, **with a pass criterion that can actually be met**. Three
   commands, each with a stated expected output:
   - `rg -n 'telegramApiBase\s*<>' src-chat-channels/` → **no hits**.
     This one is checked against today's tree: it matches **8** lines
     (`Telegram.hs:467,748,997,1045,1075,1131,1159,1177`), so it is not
     vacuous — a WU-1 that leaves any site unparameterised leaves a hit. (An
     earlier draft wrote `telegramApiBase <\s*\+`, which rg reads with a
     literal `s` and which therefore matched **0** lines even before the
     change — a check that could never fail.) The *definition* at
     `Telegram.hs:188-189` (`telegramApiBase :: TelegramOrigin -> Text`) is
     expected to remain and is not a hit; and `telegramApiOrigin =
     "https://api.telegram.org"` at `:185` is expected to remain — the
     production value (WU-1 step 2).
   - `rg -n 'proc "signal-cli"' src-chat-channels/` → **no hits** (both the
     `--version` probe at `Signal.hs:356-365` and the spawn at `:164-171` go
     through `scpPath`).
   - and `rg -n 'api.telegram.org' src/Seal/Command/Channel.hs` still hits
     at `:647` — **expected**, a PRE-EXISTING filing (design §6.7), not a
     failure of this change.
5. `git diff --stat test/` is **empty** — no file under `test/` is added or
   edited by this change (Done-when 8: "no test added in-tree"). Run it
   against the branch's base, not against uncommitted work: the two
   `Serve.hs` import-list edits and everything else in this plan touch
   `src/`, `src-chat-channels/`, `src-test-harness/`, the `.cabal`, the
   `Makefile` and docs — never `test/`.

**DoD:** steps 1-5 all observed by the operator, and their output recorded
**item by item against the nine Done-when entries** in a verification note
committed on this branch (`docs/superpowers/plans/2026-12-22-chat-channel-mock-verification.md`)
— **not** in a PR body: this work pushes nothing and opens no pull request
(requirements, Constraints: "Local only for now"; plan header). (Requirements:
a human must run the change. Not read — run.)

---

## Order

`WU-1` and `WU-2` in parallel → `WU-3` → `WU-4` → `WU-5` → `WU-6`

## Requirement → work unit → verification

| Done-when | Work unit | Verification |
|---|---|---|
| 1 external package constructs the real adapters/loop/gateway | WU-1, WU-2, WU-3, WU-4 | WU-6 **3a-3c** and **3g**: the throwaway package builds against the three libraries, constructs both the Signal and the Telegram adapter + transport, and drives the generic loop + HTTP/WS client through a real turn on each |
| 2 Telegram origin parameter, every Bot API call honours it | WU-1 | WU-6 **3a** (`mkTelegramOrigin` acceptance list) + **3g** (all eight Bot API calls behaviourally: the four send shapes, `editMessageText`, `answerCallbackQuery`, `editMessageReplyMarkup`, `getFile`+download, `setMyCommands`, **and `getUpdates` via `tctReceive`**) + step 4 grep (`telegramApiBase\s*<>` → 0 hits; 8 today) |
| 3 Signal program parameter, version probe still runs | WU-2 | WU-6 **3a** (the positive one: a temp shim named by `SignalCliProgram shimPath []` makes the transport come up on a machine with no `signal-cli`, proving the `--version` probe ran the parameterised path) + **3c** (the real transport over a stand-in that speaks `jsonRpc`) + step 4 grep (`proc "signal-cli"` → 0 hits) |
| 4 gateway assembled from the public surface, ephemeral port, HTTP+WS, scripted provider, controlled token | WU-4 | WU-6 **3b** (`/api/health` 200 + `startWsClient … (Just tgServiceToken)` returns `Right`; the token is read from the handle the gateway minted, `AccessControl.hs:256`); **3i** for the `TestExecDeny` arm, `tgoMaxTurns` and the exhausted script |
| 5 a channel configured from the public surface runs a real turn, sends observable | WU-3, WU-4 | WU-6 **3c**: `resolveChannelConfig` → `ResolvedSignal` → `mkRealSignalChatTransportWith` over a stand-in `signal-cli` → forked channel → one scripted turn → `tgAwaitTurn` → the transcript entry and the stand-in's observed send → `killThread` + `sctClose` |
| 6 platform misbehaviour simulated without touching shipped code | WU-1, WU-2, WU-4 | WU-6 **3d**, all four cases: 403 on `sendMessage`; failed `editMessageText`; an API-error `getUpdates`; a missing/oversized attachment |
| 7 the recipe for a third channel is written down | WU-5 | WU-5's presence checklist (one named section per Done-when 7 question) + WU-6 **3h** (the walk — the throwaway package written from the recipe's text) |

| 8 `seal serve`, existing channel specs, whole suite unchanged; `make check` green; no in-tree test added | all | WU-6 steps 1-2 (`cabal build all`, `make check`) + **3e** + step 5 (`git diff --stat test/` is **empty**) |
| 9 no flag/env/config reaches a stand-in; nothing new under `~/.seal/` | WU-1, WU-2, WU-4 | WU-6 **3f** (a before/after snapshot of `~/.seal/` across the run) + step 4 grep; the facade's temp tree and the `machines.toml` assert (WU-4 step 3); the production callers pass the constants |

## Rollback / compatibility

Every change is additive. The two signature changes
(`mkRealTelegramChatTransport`, `tgSetCommandsViaApi`) have exactly one
in-tree caller each and both are updated in the same WU; the two kept
wrappers (`mkRealSignalChatTransport`, `tgFetchAttachment`) mean no existing
spec is edited. `visibility: public` on `seal-chat-channels` widens the public
surface (design §6.2, accepted) and changes no existing consumer. The new
`test-harness` stanza is a separate library the executable never links.
Reverting the branch restores every file.

## Risks carried from the design

1. **`ApiDeps`/`SendDeps` drift** — 72 fields named in `src-test-harness`; a
   field added later is a compile error caught by `make check` (design §6.1).
2. **The public surface widens** — 16 chat-channel modules become importable
   (design §0.2, §6.2; the operator accepted the trade-off).
3. **`TestExecLocal` is the default** and executes real untrusted opcodes in
   the test process (design §6.4).
4. **Inherited residuals** — `handleMachineTest`'s egress and the
   `~/.seal/ssh-mux` CAF (design §6.12), the three `ssh-agent` sites (§6.10),
   the two `show ex`-on-token-URL leaks (§6.8), the `PATH` shim in
   `SignalAdapterSpec` (§6.9) are all **PRE-EXISTING** and filed, not fixed
   here.
5. **warp anchors are out-of-tree** — the loopback-bind half of §6.12's
   bound cannot be verified from this repo; design §3.3 now says so.
