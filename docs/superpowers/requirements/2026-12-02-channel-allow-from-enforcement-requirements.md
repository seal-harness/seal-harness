# Chat-channel `allow_from` enforcement — Requirements

**Status**: approved (2026-12-02, operator: "defaults").
**Frozen**: 2026-12-02. Changing a requirement from here is a scope change
request, not a review fix.
**Defaults taken at approval**: (1) a rejected sender gets no reply at all;
(2) one log line per rejection, no live counter; (3) `allow_from = []` keeps
meaning "accept everyone"; (4) button taps get the same admission check.
**Branch**: `security/enforce-channel-allow-from-332`
**Scope**: `allow_from` on Signal and Telegram channels becomes an enforced
admission control on the inbound path, instead of being parsed and then ignored.

> **What this document is.** The operator's review surface: complete
> user-facing behaviour, nothing else. ~2 minutes to review.

## Behaviour

A chat channel has an `allow_from` list of sender identities (Signal: phone
number or `uuid:…`; Telegram: numeric user id). It is configured in
`[signal]`/`[telegram]` or per channel in `[channels.<id>]`, and is editable
from the web UI's Channels view and by `seal channel …`.

- When `allow_from` is a non-empty list, a message whose sender is not on the
  list is **rejected**: it is never processed.
- When `allow_from` is absent or empty, every sender is accepted (unchanged).
- Rejection happens **before** the message can influence anything — in
  particular before the channel's reply target is updated.

## What the user sees

- An allow-listed operator's experience is unchanged: same replies, same
  streaming bubble, same commands.
- A non-allow-listed sender gets **no reply at all** — not even an error. The
  message is dropped silently from their side, so the bot does not confirm its
  own existence to a stranger.
- The operator sees it: each rejection writes one line to the session log
  naming the channel and the rejected sender id, e.g.

  ```
  [channel] rejected message from non-allow-listed sender 5551234 on telegram
  ```

  Repeated rejections are counted and the count is visible in `seal serve`
  output, so a sustained probing attempt is noticeable rather than invisible.
- `seal channel signal` / `seal channel telegram` finishing with
  "Locked down! Access is now restricted to: …" now means that. Before this
  change the statement was false; after it, a second sender is actually
  refused.

## Constraints

- **Never processed.** A rejected message must not reach the agent loop, must
  not mint a session, must not be able to answer a pending `ASK_HUMAN` or a
  confirmation gate, and must not be forwarded to the gateway.
- **Never retargets the channel.** A rejected message must not change where
  subsequent replies and progress edits are sent. One message from a stranger
  must not be able to redirect the operator's output into the stranger's chat.
- **No new secrets in logs.** The rejection line carries the sender identity
  (needed to diagnose) and the message is *not* logged.
- **Fail closed on missing identity.** If `allow_from` is a non-empty list and
  the transport could not determine the sender id, the message is rejected.
  An unidentifiable sender is not an allow-listed sender.
- **Both channels.** Signal and Telegram behave identically. A fix in one only
  is not a fix.
- **Configuration keeps its meaning.** An absent/empty `allow_from` still
  means "accept everyone". This change must not turn silence into a lockout
  and strand an existing deployment whose config predates this control.

## Out of scope

- **Reply-target design.** The reply target remains a last-writer-wins ref
  updated by accepted messages. Issue #332 argues for deriving it from the
  authorized conversation instead; that is a larger refactor and is *not* this
  change. Enforcing before the write is sufficient to stop an unauthorised
  retarget, which is what the constraint above demands.
- **Rate limiting / flood control** on inbound messages. Pre-existing gap,
  every channel lacks it, not specific to this fix. File separately.
- **Allow-list on the web UI and CLI.** These are authenticated by passkey /
  local process and are not sender-identified the same way.
- **Per-group vs per-user granularity.** `allow_from` matches one identity;
  matching a group id or an allow-listed *admin in a group* is not part of
  this.
- **Retroactive scrubbing** of transcripts already written from messages that
  should have been rejected.

## Done when

1. With `allow_from = ["<A>"]`, a message from `<B>` produces no agent turn, no
   session, and no reply — for both Signal and Telegram.
2. With `allow_from = ["<A>"]`, a message from `<B>` does not change the
   channel's reply target: `<A>`'s next accepted turn still replies to `<A>`.
3. With `allow_from = ["<A>"]`, a message from `<A>` works exactly as before.
4. With `allow_from` absent or empty, a message from any sender is accepted.
5. With `allow_from = ["<A>"]` and a transport that reports no sender id, the
   message is rejected.
6. Each rejection writes exactly one log line naming the channel and sender,
   and the message body is absent from the logs.
7. `make check` is green (build, tests, `hlint` clean), and each of 1–6 is
   asserted by a test that fails without the change.

## Notes for the design phase

Facts a designer should not have to rediscover — explicitly **not**
requirements:

- The two live receive paths are `readerLoop` in
  `src-chat-channels/Seal/Channels/Chat/Signal.hs` and
  `.../Chat/Telegram.hs`. `Seal.Channels.Loop` no longer contains a receive
  loop (only `ChannelDeps`), so it is not a third site.
- `sccAllowList` / `tccAllowList` already hold the correct `AllowList UserId`;
  the value is threaded correctly from config through `resolveChannelConfig`
  and `forkResolvedChannel` and then never read. `isAllowed` already exists in
  `Seal.Gateway.Types.AllowList` with property tests.
- In Telegram the reply target write is
  `writeIORef (tccLastChat ch) (Just replyTo)`; in Signal,
  `writeIORef (sccLastSender ch) (Just replyTo)`. The check must precede it.
- `mkMessageSource` takes `Maybe UserId`; the `Maybe` is where a missing
  identity surfaces.
- Callback queries (Telegram button taps) arrive on the same reader loop and
  must be subject to the same admission decision — they can answer a pending
  gate.
- Existing test suites construct both channels with `AllowAll`, so they should
  be unaffected.
