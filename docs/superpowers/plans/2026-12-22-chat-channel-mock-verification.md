# Chat-channel mocking infrastructure — verification note

<!-- WU-6 of docs/superpowers/plans/2026-12-22-chat-channel-mock-infrastructure-plan.md -->
<!-- The requirements say "Local only for now" (nothing pushed, no PR), so
     this note is the record the plan's WU-6 DoD asks for: the throwaway
     out-of-tree proof's output, item by item against the nine Done-when
     entries. The throwaway package lived in /tmp and is NOT committed. -->

Branch: `docs/chat-channel-mock-requirements`
Date: 2026-12-23

## The proof package

An out-of-tree Cabal executable at `/tmp/seal-chan-proof` (never committed):

- `cabal.project`: this repo's `cabal.project` verbatim (7
  `source-repository-package` pins + the `allow-newer:` block), with
  `packages: . <this checkout>` prepended.
- `build-depends: base, aeson, bytestring, containers, directory, filepath,
  http-client, http-types, stm, text, time, seal-harness,
  seal-harness:test-harness, seal-harness:seal-chat-channels, warp, wai`.
- `ghc-options: -threaded -rtsopts -with-rtsopts=-N` (the gateway and the
  client must run concurrently).
- 61 assertions, all PASS, exit 0. Run inside the dev shell.

## Done-when, item by item

| Done-when | Result | Evidence from the proof run |
|---|---|---|
| **1** — an external package constructs the real adapters/loop/gateway | PASS | the package builds against the three libraries; 3a/3c/3g drive the Signal and Telegram adapter + transport and the generic loop through a real turn |
| **2** — Telegram origin a parameter; every Bot API call honours it | PASS | 3a: 12 `mkTelegramOrigin` cases; 3g: all eight methods reach the stand-in's origin — `sendMessage` (plain / with id / silently / with keyboard), `editMessageText`, `answerCallbackQuery`, `editMessageReplyMarkup`, `getFile`+download, `setMyCommands`, `getUpdates` (via `tctReceive`); grep proof: `telegramApiBase\s*<>` → 0 hits (was 8) |
| **3** — Signal program a parameter; the version probe still runs | PASS | 3a: `signalCliDefault`, `signalCliArgv` shape, `/nonexistent` → `Left`, and the **positive** shim assertion (a temp shim named by `SignalCliProgram` makes the transport come up where no `signal-cli` is on PATH — only possible if the probe ran the parameter); 3c: the real transport over a stand-in `signal-cli`; grep proof: `proc "signal-cli"` → 0 hits (was 2) |
| **4** — the gateway assembled from the public surface, ephemeral port, HTTP+WS, scripted provider, controlled token | PASS | 3b: `withTestGateway` binds a port; `GET /api/health` with the bearer token → 200; `startWsClient … (Just tgServiceToken)` → `Right` |
| **5** — a channel configured from the public surface runs a real turn, sends observable | PASS | 3c: `resolveChannelConfig` → `ResolvedSignal` → `mkRealSignalChatTransportWith` over a stand-in `signal-cli` → forked channel → a real turn → `tgAwaitTurn` → `Just (sid, Right ())`; transcript `channel == signal`, `userId == +15551234567`; the stand-in saw the reply send; torn down (`killThread` + `sctClose`) |
| **6** — platform misbehaviour simulated without touching shipped code | PASS | 3d: (a) 403 on `sendMessage` → survived; (b) `editMessageText` fails → returns `False`, no crash; (c) `getUpdates` API error → the reader does not die; (d) `getFile` missing → refused with `HTTP 404`, not truncated |
| **7** — the recipe for a third channel is written down | PASS | `docs/superpowers/plans/2026-12-22-adding-a-chat-channel.md` — §1 The seam, §2 The types, §3 The suite, each answering one of Done-when 7's questions |
| **8** — `seal serve`, the existing channel specs, the whole suite unchanged; `make check` green; no test added in-tree | PASS | `cabal build all` exit 0; `make lint` → `No hints` (now over `src/ test/ src-test-harness/`); `cabal test` → 7017 examples, **1** failure = the PRE-EXISTING `Seal.Command.Model / list shows a configured section default` (live-ollama-dependent; identical on the clean baseline — verified with a `git stash` run); `git diff --stat test/` is **empty** |
| **9** — no flag/env/config key reaches a stand-in; nothing new under `~/.seal/` | PASS | 3f: a `~/.seal` listing + per-entry mtime snapshot before and after a gateway run is identical, and **`~/.seal/ssh-mux` mtime unchanged** (verified both inside the proof and by an external `stat` before/after); production callers pass the constants (WU-1/WU-2); the facade's temp tree is under `withSystemTempDirectory` and it asserts `machines.toml` is absent after building the deps |

## Additional checks (the 3i arm)

- `TestExecDeny`: `sdIsRemote == True`, `sdAutonomy == Deny`, and
  `allow_localhost = false` in the temp `security.toml`.
- default (`TestExecLocal`): `sdIsRemote == False`, `sdAutonomy == Full`.
- `tgoMaxTurns = Just 3` → `max_turns = 3` in the temp `config.toml`.
- an exhausted `ScriptProvider` answers the `done` reply
  (`CompletionResponse [CbText "done"] StopEnd (Usage 0 0)`).

## Grep proof (WU-6 step 4)

```
rg -n 'telegramApiBase\s*<>' src-chat-channels/   → 0 hits   (was 8)
rg -n 'proc "signal-cli"'     src-chat-channels/   → 0 hits   (was 2)
rg -n 'api.telegram.org'      src/Seal/Command/Channel.hs → :647  EXPECTED (a PRE-EXISTING filing, not on the channel path)
```

## A note on the one flaky, pre-existing failure

On one run the suite reported **2** failures: the ModelSpec one plus
`Seal.Providers.OllamaReadiness / classifyProbeFailure … a real refused
connect is OpeRefused`, which depends on a real local socket being refused.
It passes in isolation (5/5) and the next full run was back to **1**
failure. Neither is caused by this change.
