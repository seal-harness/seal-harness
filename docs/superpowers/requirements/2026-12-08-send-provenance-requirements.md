# SESSION_SEND message provenance — requirements

**Status:** draft, awaiting operator sign-off on the visual/semantic shape.
**Created:** 2026-12-08 (recreated in this session; the original lived in an
uncommitted workdir and was not carried over).

## What this is

`SESSION_SEND` (PR #434, merged) lets an agent send a plain text message to
another session. Its own PR body names provenance as a follow-up:

> The calling agent's session id is not recorded on the message. The message
> arrives as an unattributed user message.

So today, when session A sends to session B, B's transcript shows the text as
though the operator typed it: right-aligned, labelled **You**. Anyone reading
B cannot tell that another agent wrote it, cannot tell *which* session wrote
it, and the model in B is told a human said it.

This document covers recording that attribution and showing it.

## The gap, exactly

`src/Seal/Gateway/Send.hs` (the `SESSION_SEND` wiring in `mkWebTurnDeps`):

```haskell
ssdSend = Just $ \sid msg mode -> do
  tid <- newTurnId
  handleSendPlain deps tid mode sid Nothing msg   -- the Nothing is MessageSource
```

`handleSendPlain` already accepts `Maybe MessageSource` and threads it through
`startPlainTurn` into `runSessionTurn`, where `Seal.Agent.Loop.requestMeta`
stamps it into the request entry as `channel` / `userId` / `conversationId`.
The parameter is simply never supplied on this path.

The sender is already known where the send is initiated: `sessionSendOp
:: [SessionId] -> SessionSendDeps -> Opcode` takes the session lineage, whose
head is the *current* session (it is already used as `self` in the self-send
refusal). It is not passed to the callback.

## What is required

1. **A SESSION_SEND message records which session sent it.** In the receiving
   session's request entry: `channel = "agent"`, `userId = <sender session
   id>`, `conversationId = "agent:<sender session id>"`.
2. **Delivery is unchanged.** The message still opens a turn; the target agent
   still responds. Attribution is metadata, never authorization: if the
   provenance cannot be minted the message is still delivered (it simply
   arrives unattributed, as it does today).
3. **The receiving transcript does not present the message as the operator's.**
   It must not be right-aligned, and it must not be labelled *You*.
4. **The sender is named.** The label carries the sending session's id, which
   is the handle needed to act on it (open the tab, `SESSION_SEND` back).

## Design decisions

### `ChannelKind` gains `Agent` (tag `"agent"`)

`ChannelKind` already carries `Cli | Web | Signal | Telegram | Background |
Other`, and its only behavioural matches are `channelKindToText` /
`channelKindFromText`. Adding a constructor is two lines plus automatic
`ToJSON`/`FromJSON` derivation. The transcript's `channel` field is the
existing, already-plumbed attribution channel — `Seal.Core.MessageSource`,
`Seal.Agent.Loop.requestMeta`, and `Seal.Gateway.Transcript`'s per-entry
`channel` all carry it to the browser with no wire change.

Note `Seal.Channels.Config.restrictChannelKind` only admits `signal` and
`telegram` for channel *configuration*, so `Agent` can never be configured as
an inbound chat channel. It is transport provenance only.

### `ConversationId` = `agent:<session-id>`, `UserId` = the session id

Charsets (verified): `SessionId` is `[A-Za-z0-9_-]`, non-empty, no leading
dot; `ConversationId` allows `[A-Za-z0-9_-:+]`; `UserId` allows
`[A-Za-z0-9_+-:]`. So the composite key is legal for every real session id,
and a bare session id is a legal `UserId`.

The conversation id is server-derived from the session id the opcode already
holds — never from message text — so it keeps the invariant in
`Seal.Gateway.Types.MessageSource` (a sender cannot forge it).

### The callback carries the sender explicitly

`SessionSendDeps.ssdSend` becomes
`Maybe (PlainSendRequest -> IO SendPlainOutcome)` with

```haskell
data PlainSendRequest = PlainSendRequest
  { psrFrom :: SessionId   -- the sending session
  , psrTo :: SessionId     -- the session that receives the message
  , psrMessage :: Text
  , psrMode :: SendMode
  }
```

A record rather than a fourth positional `SessionId`: with two `SessionId`
arguments a caller can silently swap them, and a swap here misattributes a
message to the wrong session — exactly the bug this work exists to prevent.

### Frontend: a fourth `from` kind, `'session'`

`MessageRow.from` today is `'you' | 'agent' | 'seal'`. The recommendation is a
new `'session'` kind, left-aligned, with its own label — **not** a badge on
`'you'` — because right-alignment and the *You* label are the operator's
visual signature, and a second thing wearing them makes the transcript lie
about who spoke.

Every place that branches on `from === 'you'` needs a deliberate answer, which
is the main argument for a distinct kind (a badge would need the same
decisions in the same five places, with more ambiguity):

| Site | Decision |
|---|---|
| `groupTurns` (turn opener) | **Opens a turn.** The send did open one, so the reply that follows belongs to it. `Turn.you` is renamed `Turn.opener`, since the opener is no longer always the operator. |
| `render.ts` `conversationRow` | **Always emitted**, like your own message: it is a message from another party, not this turn's detail. |
| `notices.ts` (notice placement) | Treated as turn-starting: the session's message is stored before the request, so a notice goes after it. |
| `sendAgain` / `failedMessage` | **Not yours.** Nothing to put back in the composer. |
| `Transcript.tsx` "jump to my last message" | **Not mine.** Skips session rows. |
| `MessageRow` `SENDER_CLASS` | Its own class: accent-free muted weight, since accent is this session's agent and `bad` is Seal/error. |
| `ForkDraftPage.pointText` | "a message from another session". |

Label: `Agent · <sender session id>`. The full id is intentional — it is the
handle you would use to act on the message.

**This visual shape is not yet approved.** The backend half is uncontroversial;
the PR flags the frontend shape as awaiting sign-off.

## Non-goals

- Attachments on `SESSION_SEND` (separate follow-up).
- Slash-command routing of agent-sent text (deliberately plain text).
- Retroactive attribution of messages sent before this change.
- Rendering a peer session's *name* rather than its id: the receiving
  transcript has no lookup for it, and the id is what is actionable.

## Acceptance

- A message delivered by `SESSION_SEND` carries `channel = "agent"`,
  `userId = <sender sid>`, `conversationId = "agent:<sender sid>"` in the
  receiving session's request entry.
- The receiving session still starts a turn and replies.
- A transcript row for such a message is `from: 'session'`, is not right
  aligned, is not labelled *You*, and does not open "send again".
- Missing/invalid provenance degrades to today's behaviour (delivery succeeds,
  message unattributed) — it never fails the send.
- `make check` green.
