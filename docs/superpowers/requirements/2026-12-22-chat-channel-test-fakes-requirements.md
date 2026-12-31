# Chat-channel mocking infrastructure — Requirements

**Status**: approved 2026-12-22 by the operator (four defaults accepted).
FROZEN — changing a requirement now needs an explicit scope-change request.
**Branch**: (none — nothing pushed; work kept local)
**Scope**: shipping the seams and the public, test-reachable surface in
`seal-harness` so that an **out-of-tree** integration test suite can drive the
real Signal and Telegram channel code against stand-in platforms,
without ever changing `seal-harness` again to add a test.

> **What this document is.** The operator's review surface: the complete
> user-facing behaviour of the feature, and nothing else. The baseline every
> later design and plan is measured against. The "user" is a person writing
> tests in a separate test package.
>
> **Review cost**: ~2 minutes.

---

## Decisions taken at approval (the four flagged defaults)

1. **In-process.** The external suite links the library and passes the platform
   address as an argument. No config key, no environment variable, no flag
   makes the shipped binary talk to a stand-in. Out-of-process "run the
   released binary against a fake" is a later addition, not this change.
2. **Ship a gateway-construction facade.** A test-support library exposes a
   small options record and a run-with-gateway entry point that builds
   `ApiDeps`/`SendDeps` inside `seal-harness`, so an `ApiDeps` field added
   later is fixed in one place and never in the external suite.
3. **Ship a scripted model provider** in that test-support library (the
   in-tree `ScriptProvider`), because a channel integration suite needs a
   stand-in LLM.
   It stands in for a model, not a chat platform.
4. **Signal's program path is a parameter** (with its argv), so no test mutates
   `PATH` — a process-global side effect that would poison parallel tests.

Consequence carried by 1: "seal as shipped" is not itself under test; the
library code its serve path runs is. Consequence carried by 2: the facade is
the largest new surface here, and it is what makes "no `seal-harness` change
needed to add a test" true.

---

## Why this is not just the transport mocks

`src-chat-channels` already ships `mkMockSignalChatTransport` /
`mkMockTelegramChatTransport`. Those replace the **transport record** — the
five or six `IO` fields (`tctReceive`, `tctSend`, …) that sit *below* the
platform wire format. Everything a real account makes hard to reach lives
**above** that record and is untouched by those mocks:

| Real-account-hard path | Exercised by the transport mocks? |
|---|---|
| `parseSignalEnvelope` / `parseTelegramUpdate` (the wire shapes) | no |
| JSON-RPC framing (`signalSendFrame`, `id` matching, response demux) | no |
| `getUpdates` long-poll + offset advance, batched updates | no |
| `sendViaApi`, `tgSendWithIdViaApi`, `tgEditMessageViaApi`, `tgSendWithKeyboardViaApi`, `answerCallbackQueryViaApi`, `editReplyMarkupViaApi` | no |
| `setMyCommands` command-menu registration | no |
| `tgFetchAttachment` two-step (`getFile` + download) | no |
| `mkRealSignalChatTransport`'s subprocess lifecycle (`--version` probe, stdio, `sctClose`) | no |
| The reader thread's admission/retry/backoff | partially |
| The generic loop, HTTP client, WS client, gateway turn, transcript | no |

So the transport mocks answer a **unit** question ("given a `ReceivedMessage`,
does the channel behave?"). They cannot answer the **integration** question
("does a Telegram update, sent by a person, produce an answer on the
platform?"). This feature builds the second thing.

## Behaviour

### What ships: a test-reachable surface

`seal-harness` gains a **separately named library** (a test-support component
alongside the existing `seal-chat-channels` and `seal-gateway-types` libraries)
that an external Cabal package can depend on. It exposes everything a channel
integration suite needs to stand up the real system:

- **The real channel adapters and their transports**, with the platform
  *address* as a parameter:
  - Telegram: an origin (so `http://127.0.0.1:<port>` can stand in for
    `https://api.telegram.org`) for every Bot API call — `getUpdates`,
    `sendMessage`, `editMessageText`, `sendMessage` with keyboard,
    `answerCallbackQuery`, `editMessageReplyMarkup`, `getFile` + download, and
    `setMyCommands`.
  - Signal: the program to spawn (so a stand-in `signal-cli` can be a path with
    no `PATH` manipulation), plus the argv it is spawned with.
- **The real generic loop** (`runChatChannel`), the HTTP client, the WS client,
  and the channel `ChatChannel` class — as they are today.
- **A gateway you can actually talk to**: a way to assemble the API routes,
  the WS stream, a `StreamBroker`, and the same `ApiDeps`/`SendDeps` the
  in-tree `ApiTestHarness` builds, and to **bind it on an ephemeral localhost
  port** so an out-of-process channel client reaches it over real HTTP + WS.
- **A scripted model provider**: the provider interface (`Provider`,
  `CompletionResponse`) is public, so an external suite implements its own
  scripted provider without a new export from `seal-harness`.
- **The vault, tabs, harness registry and config seams** the gateway needs,
  constructible by an external suite with in-memory/fakes, so a test needs no
  disk state, no key material and no `~/.seal/`.
- **The channel configuration types** (`ChannelKind`, `AllowList`, the channel
  config + resolution) so a test can configure a Signal or Telegram channel the
  way `seal serve` does.

### What does NOT ship

The **stand-in platforms themselves** — the fake Telegram Bot API and the fake
`signal-cli` — and the per-channel test helpers are **not** in `seal-harness`.
They are built outside this repository, against the public surface above.
`seal-harness` ships the seams they need and nothing that behaves like a
platform.

### Two stand-in shapes the seams must permit

A person writing an external channel test suite should be able to build either:

- **In-process**: a fake platform bound on localhost, the real transport
  pointed at it, the real adapter + loop driven in the same test process.
- **Out-of-process**: a real gateway subprocess (a released `seal` binary or
  the library in another process) talking to a fake platform and to a
  test-driven channel, so "seal as shipped" is what is under test.

The second shape is what makes the suite a genuine integration suite rather
than a large unit test, and it is why the bound-port gateway surface matters.

### Adding a third chat channel later

A person adding Discord/Slack/… must be able to give it the same treatment
**without changing `seal-harness` to add a test**: the channel's platform
address is a parameter to its transport, its adapter implements the
`ChatChannel` class, and an external suite writes its fake platform against the
same address seam. The recipe is written down.

### Diagnostics the suite can assert on

- Every outbound platform call, in order, with its address (chat id /
  recipient / message id), its method, and its body.
- Every platform request the channel made, including ones that produced nothing
  (a `getUpdates` poll, a `getFile` that failed).
- The gateway's transcript for the turn the channel started, including the
  channel kind and sender id attributed to it.

## What the user sees

In a separate test package, a channel test is a short sequence:

```
stand up a gateway on an ephemeral port with a scripted model
point a Telegram channel at a fake Bot API
let the fake Bot API deliver a message from an allow-listed sender
read from the fake Bot API: one sendMessage to that chat

  "**Received:** hello"
```

and a failure test is a scripted platform misbehaviour:

```
fake Bot API refuses every sendMessage (403)
deliver "hello"
the channel survives, and no further sendMessage was attempted
```

The `seal-harness` side of this is invisible to the test author: they import
the test-support component and use the adapters, transports, loop and gateway
that are already there.

## Constraints

- **The real code runs.** The adapter, the reader loop, the platform parsing
  (updates, envelopes, keyboards, edits, attachment metadata), the JSON-RPC
  framing, the generic loop, the HTTP client and the WebSocket client are the
  production modules. No copies, no test-only branches inside them.
- **Production behaviour does not change.** `seal serve` behaves exactly as it
  does today: it passes the real Telegram origin and the real `signal-cli`
  program. The new parameters are how their values arrive, not a new behaviour.
- **No fakes in the shipped binary.** No flag, environment variable or config
  key makes `seal serve` talk to a stand-in platform. The stand-in platforms
  live outside this repository; they are not in the binary, not in this source
  tree, and not reachable from a shipped codepath.
- **No network, no accounts, no secrets.** A channel test reaches localhost
  only, and needs no Signal account, no bot token, no `signal-cli` install.
- **No `~/.seal/` state.** A test writes only in its own temporary directory.
- **No arbitrary sleeps in the API offered.** The surface must let a test wait
  on an observed condition; nothing it needs to use should require a fixed
  delay. (A stand-in that blocks on an empty inbox must also let the test
  finish — the transport already exposes `sctClose`/`tctClose`.)
- **Additive and minimal.** Everything in this feature is new surface plus the
  address parameters. No existing exposed type's shape changes in a way that
  breaks an in-tree caller; the existing channel specs keep passing unchanged.
- **Local only for now.** Nothing is pushed and no pull request is opened as
  part of this work.

## Out of scope

- Building any actual channel integration test (in-tree or out-of-tree). The
  deliverable is the infrastructure; the first tests are a follow-up.
- The stand-in platforms themselves (fake Bot API, fake `signal-cli`) and the
  external suite's helpers.
- The in-tree transport-record mocks and the existing unit specs. They stay as
  they are; this adds a layer above them.
- Any change to what a person experiences on Signal or Telegram.
- A dev/manual mode for running a gateway against a fake platform.
- The browser (Playwright) e2e layer.
- Channels that do not exist yet (the recipe is documented; no fake is built).

## Done when

1. An external Cabal package can depend on the test-support component of
   `seal-harness` and construct: the real Signal adapter + transport, the real
   Telegram adapter + transport, the generic loop, the HTTP and WS clients, and
   the gateway application.
2. The Telegram transport takes its platform origin as a parameter, and every
   Bot API call it makes honours it: `getUpdates`, `sendMessage` (plain, with
   id, silently, with keyboard), `editMessageText`, `answerCallbackQuery`,
   `editMessageReplyMarkup`, the `getFile` + download pair, and
   `setMyCommands`. `seal serve` passes today's value.
3. The Signal transport takes the program it spawns as a parameter (no `PATH`
   manipulation needed) and still probes the version before starting.
   `seal serve` passes today's value.
4. The gateway can be assembled from the public surface and **bound on an
   ephemeral port**, serving the API and the WS stream together, with a scripted
   provider and a service token the test controls — so an out-of-process channel
   client can connect to it.
5. A Signal or Telegram channel configured entirely from the public surface
   (kind, account/token, chunk limit, allow-list) connects to that gateway, runs
   a real turn, and its sends are observable.
6. A channel whose platform refuses sends, fails edits, returns an error, or
   serves a missing/oversized file can be simulated through the seam without
   touching shipped code.
7. The recipe for adding a channel is written down: which seam its transport
   must take, which types it implements, and what a test package has to
   provide.
8. `seal serve`, the existing channel specs, and the whole suite are unchanged
   in behaviour; `make check` green; no test added in-tree.
9. No flag, env var or config key reaches a stand-in platform from the shipped
   binary; nothing new is written under `~/.seal/`.

## Notes for the design phase

Facts the design should not have to rediscover — **not** requirements.

- Today `telegramApiBase` (`src-chat-channels/Seal/Channels/Chat/Telegram.hs:188`)
  is a hardcoded `https://api.telegram.org`; only `tgFetchAttachment` takes an
  origin. Seven call sites build on the constant.
- `mkRealSignalChatTransport` (`Signal.hs:158`) runs `probeSignalCli` (a bare
  `signal-cli --version`) then spawns `proc "signal-cli" [...]`. The in-tree
  test works around it by writing a shim into a temp dir and prepending to
  `PATH` — a **process-global** side effect (`SignalAdapterSpec.hs:495`).
- The chat loop is an HTTP+WS **client**: `ChatChannelConfig.cccGateway`
  (`gcApiBase`, `gcWsUrl`) plus a service token and `cccStartWs`. In-tree it is
  always driven against stubbed `ChatChannelConfig` seams (`LoopSpec`,
  `SignalAdapterSpec`); it has never been driven against a real bound gateway.
- `seal-harness`'s `library` does **not** expose `ApiDeps` construction
  helpers: `Seal.TestHelpers.ApiTestHarness` lives in the `test-suite`'s
  `other-modules`. `ApiDeps` has 35 fields and `SendDeps` 37 — an external
  suite cannot reasonably mirror that, so the assembly seam is the crux, and it
  must be **maintenance-light** (a change to `ApiDeps` must not silently break
  an external suite).
- `AdoptConsent`, `adSetup`, the setup wizard's deps and the vault/secrets
  routes are part of `ApiDeps` even though a channel test does not exercise
  them; `Seal.Gateway.Setup.stubSetupDeps` exists in the library.
- The gateway's WS handshake goes through `accessControlAuthorize`, which
  accepts a service token (`hasServiceToken`); the loop sends one. A test
  gateway therefore needs either access control with a test-controlled token or
  `sgAccessControl = Nothing` — `StreamGuard` carries that `Maybe`.
- `Phase7aSpec` / `StreamSpec` show the in-tree pattern: `testWithApplication`
  + `streamMiddleware guard broker fallback`, `newStreamBroker`, and a raw
  socket server (`test/Seal/TestHelpers/RawHttpServer.hs`) or a WAI app.
- `seal-chat-channels` already exposes the `ChatChannel` class, both adapters,
  both transport records, `mkMock*` transport mocks, `withSignalChatChannel`,
  and the parsers. The seam is *half* there: the address parameters and a
  reachable gateway are what is missing.
