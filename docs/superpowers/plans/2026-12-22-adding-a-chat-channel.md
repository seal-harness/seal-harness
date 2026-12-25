# Adding a chat channel — the recipe

<!-- Done-when 7 of docs/superpowers/requirements/2026-12-22-chat-channel-test-fakes-requirements.md -->
<!-- Written by WU-5 of docs/superpowers/plans/2026-12-22-chat-channel-mock-infrastructure-plan.md -->

This is what a person adding Discord/Slack/… (or writing an integration
suite for Signal/Telegram) has to do so that an **out-of-tree** test package
can drive the channel against a stand-in platform, without ever changing
`seal-harness` to add a test.

It answers Done-when 7's three questions in three sections:

| Question | Section |
|---|---|
| Which seam does the transport take? | [§1 The seam](#1-the-seam) |
| Which types does it implement? | [§2 The types](#2-the-types) |
| What must the test package provide? | [§3 The suite](#3-the-suite) |

---

## §1 The seam

**The transport constructor takes its platform address as a parameter** — the
thing that makes a stand-in reachable. `seal serve` passes the production
value; a test passes a localhost one.

The two worked examples:

- **Telegram** — the Bot API origin.
  ```haskell
  mkRealTelegramChatTransport
    :: TelegramOrigin -> Text -> Manager -> IO TelegramChatTransport
  ```
  `TelegramOrigin` is a constructor-private newtype with a scheme-first smart
  constructor `mkTelegramOrigin :: Text -> Either Text TelegramOrigin` that
  accepts only `http://` or `https://` plus a non-empty `host[:port]` — no
  path, query, fragment, userinfo, trailing slash or leading dash. Every Bot
  API call builds its URL from it (`telegramApiBase origin <> token <> "/…"`).
  Production is `telegramApiOrigin :: TelegramOrigin`
  (`TelegramOrigin "https://api.telegram.org"`), passed without unwrapping.
  `tgSetCommandsViaApi` takes the origin too.
- **Signal** — the program to spawn.
  ```haskell
  data SignalCliProgram = SignalCliProgram { scpPath :: !FilePath, scpArgs :: ![String] }
  mkRealSignalChatTransportWith
    :: SignalCliProgram -> Text -> IO (Either Text SignalChatTransport)
  ```
  `signalCliDefault = SignalCliProgram "signal-cli" []` is the production
  value. `probeSignalCli` takes the same `SignalCliProgram`, so the
  `--version` probe and the spawn can never disagree about which binary runs.
  `scpPath` is the **program** argument of `proc`, never an argv element.

A new channel must do the same: **its transport constructor takes the platform
address (host/port/origin/program) as an argument.** That is the seam.

### The four seams that must not be hardcoded

A channel that hardcodes any of these cannot be driven by an out-of-tree
suite:

1. **The base URL** — `https://api.telegram.org` (Telegram's origin), the
   Discord API host, …
2. **The program path** — `signal-cli`, an interpreter, a helper binary.
3. **The credential source** — how the token/account arrives (in both worked
   examples it is a constructor argument, supplied by the suite).
4. **The message-id format** — how a sent message's id comes back (the
   transport's `Send` result), so a test can assert on the id it saw.

Note one **pre-existing** hardcode that is *not* on the channel path:
`Seal.Command.Channel.hs:647` builds `https://api.telegram.org/bot<token>/getMe`
for the setup wizard. It is not reached by a channel test, and fixing it is a
separate change — named here so the grep in the test plan is not read as a
claim about the whole tree.

---

## §2 The types

A channel implements **`ChatChannel`** (`Seal.Channels.Chat.Class`) — the
class the generic loop drives:

- the inbound/outbound operations the loop calls (send, edit, keyboard,
  attachment fetch, …),
- `ccLabel` / `ccPlatformName` — the platform's name (e.g. `"telegram"`),
- the streaming/typing behaviour,
- `chunkMessage` — the platform's message-size unit (Telegram: UTF-16 code
  units; Signal: bytes).

It also has a **transport record** (`TelegramChatTransport`,
`SignalChatTransport`) — the five or six `IO` fields that sit *below* the
wire format (`tctReceive`, `tctSend`, …). A stand-in implements the
transport record; a test that wants the real wire code uses the *real*
transport pointed at the stand-in platform (which is the point of §1).

The loop is driven by **`runChatChannel`**:

```haskell
runChatChannel :: ChatChannel c => ChatChannelConfig -> c -> WatchState -> IO ()
```

with a **`ChatChannelConfig`** (`defaultChatChannelConfig :: Manager ->
GatewayConfig -> ChatChannelConfig`). Its `cccStartWs` field carries the
gateway's service token on the WS handshake — **the override is required**:
the default passes `Nothing` as the token
(`startWsClient (gcWsSecure gw) (gcTlsCert gw) Nothing`) and this gateway
rejects a tokenless handshake.

Each channel has a `with…ChatChannel` helper (`withSignalChatChannel`,
`withTelegramChatChannel`) that brackets the transport's lifecycle:

```haskell
withSignalChatChannel
  :: AllowList UserId -> Int -> Int -> SignalChatTransport
  -> (SignalChatChannel -> IO a) -> IO a
```

The configuration types a suite names are re-exported by the main library:
`AllowAll`/`AllowOnly` from `Seal.Core.AllowList`; `ChannelKind` from
`Seal.Core.ChannelKind`; `MessageSource`/`UserId` from
`Seal.Core.MessageSource`; `ChannelConfig` + `resolveChannelConfig` from
`Seal.Channels.Config`.

---

## §3 The suite

### The dependency triple

An external test package depends on **three** libraries:

```cabal
build-depends:
    seal-harness
  , seal-harness:test-harness
  , seal-harness:seal-chat-channels
```

The main library is needed because two things are only nameable from it:
`AllowAll`/`AllowOnly` (`Seal.Core.AllowList:12-16`, a re-export) and
`CompletionResponse` (`Seal.Providers.Class:295`) for scripting the model.
`seal-harness:test-harness` is the gateway facade + the vault/script-provider
fakes; `seal-harness:seal-chat-channels` is the adapters, the loop and the
transport records.

Its `cabal.project` must also carry this repo's pins: **7**
`source-repository-package` stanzas (`cabal.project` lines `:16`, `:23`,
`:30`, `:37`, `:44`, `:53`, `:61` — quantification, topaz, trasa,
trasa-server, trasa-openapi-hs, openapi-hs, openai) and the `allow-newer:`
list (`:67-74`, which ends with `http-media:*`). `seal-harness` is not on
Hackage and does not configure without them. Run inside the dev shell
(`nix develop`).

### What the suite provides

1. **A stand-in bound on localhost** that speaks the platform's wire format.
   For Telegram that is a fake Bot API; for Signal, a fake `signal-cli` (an
   executable script that answers `--version` and speaks the JSON-RPC stdio
   protocol).
2. **Honours the platform's long-poll.** The real `getUpdates` sends
   `timeout=30`. A stand-in that answers *empty immediately* makes the reader
   loop spin. Hold the request when the inbox is empty; release it when a
   message arrives or the timeout lapses. That is what the real Bot API does.
3. **A manager of its own for the platform transport — never `tgManager`.**
   `tgManager` (from `withTestGateway`) stamps the gateway's per-boot
   `Authorization: Bearer <service token>` on every request. Handing it to a
   platform transport would send the gateway's bearer token to the stand-in on
   every Bot API call. The platform transport takes a **bare**
   `newManager defaultManagerSettings`. (Production states the same
   discipline at `Serve.hs:392` and `:646`.)
4. **How it observes outbound calls** — the stand-in records each inbound
   request (method, path, body); the suite reads the record to assert on it.
5. **Teardown** — `killThread tid` (or a bracket) and `sctClose`/`tctClose`.
   A stand-in blocked on an empty inbox must not hold the test open.

### Driving the gateway

`Seal.TestSupport.Gateway.withTestGateway :: TestGatewayOptions -> (TestGateway
-> IO a) -> IO a` binds a real gateway on an ephemeral localhost port and
hands back `TestGatewayOptions`'s result: the port (`tgPort`), the base URL
(`tgBaseUrl`), the minted service token (`tgServiceToken`), the token-bearing
manager (`tgManager`), the scripted provider ref (`tgScript`), the temp
`SealPaths` (`tgPaths`), the `ApiDeps` (`tgDeps`), a session lister
(`tgSessions`), a transcript reader (`tgTranscript`), and `tgAwaitTurn`.

### Asserting on the transcript

`tgTranscript sid` returns the frontend's JSON objects, one per entry, with a
top-level `"channel"` (e.g. `"telegram"`) and `"userId"` (the sender id),
plus `"direction"` (`"request"` / `"response"`). They are stamped on the
**request** entry and are `null` on response entries — assert on the entry
whose `"direction"` is `"request"`.

Read `tgTranscript` **after** `tgAwaitTurn` returns: a normally-completing
turn's acked writes are on disk by then (for the session that completed —
the write queue is per turn bracket). A failed or aborted turn may leave an
async entry unflushed; assert on the entries that are acked, or retry
`tgTranscript` briefly.

### Worked example (Signal)

```haskell
withTestGateway defaultTestGatewayOptions $ \gw -> do
  -- resolve the channel config the way seal serve does
  let cc  = ChannelConfig { … signal account, chunk limit, allow-list … }
      err = resolveChannelConfig chanId cc Nothing
  case err of
    Left e -> fail (show e)
    Right (ResolvedSignal acct limit allow) -> do
      -- the real transport against the stand-in signal-cli (a /tmp script)
      eTransport <- mkRealSignalChatTransportWith (SignalCliProgram shimPath []) (signalAccountText acct)
      case eTransport of
        Left e -> fail (show e)
        Right transport -> do
          let chanCfg = (defaultChatChannelConfig (tgManager gw) gwCfg)
                { cccStartWs = startWsClient False Nothing (Just (tgServiceToken gw)) }
          -- runChatChannel blocks until the channel's ccReceive returns EOF
          tid <- forkIO $
            withSignalChatChannel allow limit 1000000 transport $ \chan ->
              runChatChannel chanCfg chan watchState
          -- … the test body …
          killThread tid
          sctClose transport
  where
    gwCfg = mkGatewayConfig "127.0.0.1" (tgPort gw) False Nothing
```

Telegram is the same shape: `mkTelegramOrigin "http://127.0.0.1:<port>"`
returns `Either Text TelegramOrigin` (so unwrap it — the Signal example uses
`resolveChannelConfig`'s `Either` the same way), then
`mkRealTelegramChatTransport origin token mgrTelegram` (note:
**`mgrTelegram`**, a bare manager, not `tgManager`) and
`withTelegramChatChannel allow limit 1000000 transport`.
