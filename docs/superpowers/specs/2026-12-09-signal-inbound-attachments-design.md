# Signal inbound attachments — Design (rev 1)

**Requirements**: `docs/superpowers/requirements/2026-12-09-signal-inbound-attachments-requirements.md`
(operator-authored, frozen).
**Scope**: `src-chat-channels` only, plus two `build-depends` lines in
`seal-harness.cabal`. No gateway, provider or frontend change.
**Status**: rev 1 — awaiting Design Review Gate round 1.

**Premises verified by the operator before this revision** (settled, not open):

| # | Premise | Consequence |
|---|---|---|
| P1 | `mkUploadId` accepts `[A-Za-z0-9_-]{1,64}`; SHA-256 hex is exactly 64 chars | The uploadId is the **bare hex digest**: no prefix (`sig-` would be 68, rejected), no truncation. Same bytes ⇒ same id ⇒ `handleUpload`'s `SlotDone` path returns the first ref and stores nothing twice; `uploadNameFor` already names the stored file from that same digest |
| P2 | `GET /api/settings/attachments` exists (`API.hs:992`, `Seal.Gateway.AttachmentSettings.attachmentSettingsJson`) | The channel's **only** limit source — the chat-channels package does not depend on `Seal.Attachment`. `maxFileMb` is whole megabytes (`n div (1024*1024)`), so it is **lossy** and adequate only as a pre-check |
| P3 | `src-chat-channels` has no `crypton` dependency; `crypton-x509-*` do not re-export `Crypto.Hash` | Add `crypton` **and** `base64-bytestring` to that library's `build-depends`. In scope: neither is gateway, provider nor frontend |

## Decisions taken in this revision

| # | Decision | Why |
|---|---|---|
| D1 | Fetch happens in the **loop**, after `resolveSession`, via a new `ChatChannel` method `ccFetchAttachment` (default: refuse) | The upload route needs a session id, and the session lives in the loop. Admission already ran in the reader before the message entered the inbox, so the allow-list still precedes the fetch (§9) |
| D2 | A limit violation refuses the **whole message**: no upload, no turn, one reply naming the limit | Requirement 7's words, and the alternative — delivering 2 of 3 photos — makes the model answer as if it saw everything |
| D3 | A `/`-prefixed body with a photo runs the command and does **not** fetch; the reply says the file was not attached | No orphan bytes in the working copy, no silent refusal, the command still works (§7) |
| D4 | An attachment whose id is already `AttAlreadySent` is reported and the message is sent **without** it | Idempotency beats a duplicate file in the model's context; the human is told (§6) |
| D5 | `cccSendMessage` gains a `[Text]` of attachment ids rather than a second parallel seam | Four call sites in `Loop.hs` (`532`, `639`, `745`, `1745`) plus two test doubles (`LoopSpec.hs:349`, `480`), all mechanical; two seams would drift |
| D6 | A frame ceiling lives in the reader (`readLineBounded`), not at the parse site | `hGetLine` buffers the whole line before anything can check it (§3.2) |

---

## 1. What happens today

Two failure shapes, both in `src-chat-channels/Seal/Channels/Chat/Signal.hs`.

**Photo, no caption.** signal-cli sends `dataMessage.message: null` beside
`dataMessage.attachments[]`. `extractBody` (`Signal.hs:424`) returns `""`, so
the reader's guard discards the envelope:

```haskell
-- Signal.hs:556
| T.null body -> go initialBackoff
```

Nothing is admitted, nothing is inboxed, no reply is sent. The message is
indistinguishable from the retry-with-backoff path.

**Photo with a caption.** The caption occupies `dataMessage.message`, the body
is non-empty, the envelope is admitted — and the image is silently dropped.
`parseSignalEnvelope` (`Signal.hs:302`) never looks at `dataMessage.attachments`;
`ReceivedMessage` has no field for it; `InboundMessage` has none;
`cccSendMessage` takes a `Text` and nothing else. The agent answers the caption
and never learns an image existed. This is the worse of the two: the
conversation looks like it worked.

Everything downstream already exists and is used unchanged: the upload route
(`API.hs:2545` → `Seal.Gateway.Attachments.handleUpload`), `POST /send`'s
`attachments` field (`Send.hs:829` → `takeAttachments`), byte sniffing and
image classification (`Seal.Attachment.classifyUpload`), the 20 MiB / 10-file /
200 MiB limits, and the provider image path.

## 2. Behaviour, requirement by requirement

| Req | Mechanism |
|---|---|
| 1 A message with attachments is delivered, with or without text | §3.1 parses `dataMessage.attachments`; the guard becomes "no body **and** no attachments" |
| 2 Stored in the working copy, transcript records an `AttachmentRef` | Unchanged gateway route (§5, item 1); the channel sends name + content-derived uploadId and keeps only the returned id |
| 3 An image reaches the model as an image | Unchanged: `classifyUpload` sniffs bytes, ≤ 5 MB, ≤ 8000 px per side. Out of bounds ⇒ stored, offered as a file |
| 4 A non-image is a named file | Unchanged `attachmentNote`; content is untrusted input |
| 5 Caption is the text | `message`, else the first attachment's `caption`, else empty (§3.1) |
| 6 Every refusal is reported | §4.3, one exact text per path |
| 7 Limits are the existing ones | Pre-check from §5, item 3, authoritative check in the gateway |
| 8 Allow-list before fetch or store | Reader admits before the inbox push; the fetch cannot run before that (§9) |

## 3. Transport

### 3.1 Parsing

`ReceivedMessage` (and so `InboundMessage`) gains one field, shared with
Telegram so that channel has somewhere to put its own attachments later:

```haskell
-- Seal.Channels.Chat.Types
data ReceivedAttachment = ReceivedAttachment
  { raId          :: !Text          -- ^ signal-cli attachment id (opaque, not a path)
  , raFileName    :: !(Maybe Text)  -- ^ display data only
  , raContentType :: !(Maybe Text)  -- ^ declared type; never decides image-ness
  , raSize        :: !(Maybe Int)   -- ^ the sender's own claim; a hint, never a check
  , raCaption     :: !(Maybe Text)  -- ^ per-attachment caption (Signal writes both places)
  } deriving stock (Eq, Show)

-- ReceivedMessage gains:  rmAttachments :: [ReceivedAttachment]
-- InboundMessage gains:   imAttachments :: [ReceivedAttachment]
```

`parseSignalEnvelope` reads `dataMessage.attachments`, keeping entries that
carry an `id` and dropping the rest (an attachment with no id can never be
fetched — the same reasoning as `questionsFrom` dropping a question with no
id). `caption` and `filename` are `null`-tolerant, matching
`JsonAttachment`'s `@JsonInclude(NON_NULL)`.

Body selection becomes:

```haskell
extractBody :: Value -> Text
-- message, when present and non-empty
-- else the first attachment's caption, when present and non-empty
-- else ""
```

The reader's guard becomes `T.null body && null attachments`, and the
`InboundMessage` carries the attachments through.

### 3.2 `getAttachment`, and the frame ceiling

`sctGetAttachment` joins the transport record:

```haskell
data SignalAttachmentTarget
  = AttToRecipient !Text   -- ^ peer phone number (a DM)
  | AttToGroup !Text       -- ^ group id, without the "group:" prefix
  deriving stock (Eq, Show)

-- SignalChatTransport gains:
sctGetAttachment :: Text -> SignalAttachmentTarget -> IO (Either Text BS.ByteString)
--   ^ attachment id, target
```

The real implementation is one `sendRequest` frame:

```json
{"jsonrpc":"2.0","method":"getAttachment","params":{"id":"…","recipient":"…"},"id":N}
```

with `groupId` in place of `recipient` for a group. The answer is
`result.data`, a base64 `Text`. `sendRequest` already bounds the wait at 10 s
(`Signal.hs:164`), so a hung fetch cannot park the loop forever.

**The ceiling must be in the reader.** `demuxReader` uses `hGetLine`, which
buffers to the newline before returning — a hostile or malformed value is
already in memory by the time any parser sees it. New module
`Seal.Channels.Chat.Frame`:

```haskell
maxFrameBytes :: Int          -- 32 MiB (33_554_432)
readLineBounded :: Int -> Handle -> IO (Either Text Text)
```

`readLineBounded` accumulates `BS.hGetSome` chunks; if the count passes the
limit before a newline it **discards to the next newline** (64 KiB chunks,
bounded by EOF) and returns `Left "frame over 33554432 bytes"`. The caller logs
one line and continues: the reader is the only source of both inbound messages
and RPC responses, so a dropped frame must not kill it. `demuxReader` switches
to `readLineBounded maxFrameBytes`.

Why 32 MiB: a 20 MiB file is 27.96 MiB of base64 (4/3 × 20971520) plus the
envelope. **Honest limit**: this supports `maxFileMb` up to about 24 MB; above
that the operator gets a *reported* fetch failure, not a crash and not silent
corruption. The upload route's ceiling is 200 MiB, so the two need not agree —
this one is deliberately tighter because it shares the pipe with the message
demux.

**Mock seam.** `SignalChatTransport` is exported with `(..)`, so adding a
field breaks in-tree constructions. Keep `mkMockSignalChatTransport`'s
signature by giving it a fetch that always fails, and add:

```haskell
mkMockSignalChatTransportWith
  :: [ReceivedMessage]
  -> (Text -> SignalAttachmentTarget -> IO (Either Text BS.ByteString))
  -> IO (SignalChatTransport, IO [Text], IO [(Text, Text)])
```

so tests can script bytes, a failure, or a slow fetch. The mock records the
ids it was asked for, so "the allow-list was checked before the fetch" is
assertable, not merely claimed.

### 3.3 The class hook

```haskell
-- Seal.Channels.Chat.Class, with a default so no other channel changes
ccFetchAttachment :: c -> ReceivedAttachment -> IO (Either Text BS.ByteString)
ccFetchAttachment _ _ = pure (Left "attachments are not supported on this channel")
```

Signal's instance resolves `rmReplyTo`: `"group:<gid>"` ⇒ `AttToGroup gid`,
otherwise `AttToRecipient`. The prefix is stripped here exactly as
`signalSendFrame` already does (`Signal.hs:373`).

The raw `rmReplyTo` is **not** used as a path or a command argument; it
already reaches `sctSend` and `sctEditMessage` as a validated value built by
`conversationIdForSignal`. Nothing new is constructed.

## 4. The plain path

`signalAttachments :: [ReceivedAttachment]` threads from
`runChatChannel`'s `ccReceive` match into the routing function. To avoid
touching ~20 test call sites of `handleInboundWithSource`, that name keeps its
signature (documented: "no attachments") and delegates to a new
`handleInboundMessage`, which the live loop calls.

`sendPlain` becomes:

```haskell
sendPlain … key mSrc text attachments = do
  sid  <- resolveSession … key            -- unchanged; upload needs sid
  plan <- prepareAttachments cfg chan sid text attachments
  case plan of
    Refused replyText        -> ccSend chan replyText
    Deliver bodyText ids extraNotes -> do
      mapM_ (ccSend chan) extraNotes
      eResult <- cccSendMessage cfg mgr apiBase sid mSrc ids bodyText
      …                                     -- existing branches, plus §4.2
```

### 4.1 Ordering

`admission` (reader) → `resolveSession` → limits pre-check → count pre-check →
per-attachment: declared-size check → fetch → decoded-size check → upload →
send.

Nothing is uploaded until *every* attachment has passed every check — that is
what makes "refused as a whole" true rather than aspirational. A failure at
file 3 of 3 leaves zero files in the working copy and zero refs marked sent.

### 4.2 Reading a refusal back

`SendAttachmentError` encodes as `attachmentErrorJson` —
`{error, code, reason}` — with **no `kind` field**. `parseSendResult` therefore
yields `srKind = ""`, `srError = Just …`, and `sendPlain`'s current branches
fall through to `Right _ -> pure ()`: a silent drop. So the attachment path
sends the refusal itself:

```haskell
Right sr | Just e <- srError sr -> ccSend chan e   -- e.g. "the file is larger than 20 MB"
```

The same branch is added to `sendPlain`'s existing ladder, because
`SendAttachmentError` is precisely the shape that sets `error` with no `kind`.
Risk stated: this can only turn silence into a message, never the reverse; the
dead `srKind == "error"` branch is left alone (§12).

### 4.3 Exact refusal texts

Names are reduced to one line and capped at 40 characters before they enter a
message (`singleLine` — the `/last` design's E14 lesson: unbounded,
newline-bearing sender text can spoof a heading).

| Path | Text |
|---|---|
| Too many | `not delivered: this message carries 12 files and the limit is 10 per message.` |
| Too large (declared or decoded) | `not delivered: <name> is larger than the 20 MB limit.` |
| Fetch failed | `not delivered: could not retrieve <name> from Signal.` |
| Upload refused | `not delivered: the gateway refused <name>: <gateway error text>.` |
| Already sent (D4) | `<name> was already sent earlier in this conversation; sending your message without it.` |

The limit numbers come from §5, item 3 (`maxFileMb`, `maxFilesPerMessage`), so the
text matches the gateway's own wording ("the file is larger than 20 MB") when
the gateway is the one that refused.

## 5. HTTP client additions

`Seal.Channels.Chat.HttpClient`, three additions and one change.

```haskell
-- 1. The upload route. Bytes go as the raw body; name and uploadId in the query.
httpUploadAttachment
  :: Manager -> Text -> SessionId -> Text -> Text -> BL.ByteString
  -> IO (Either Text Text)        -- ^ Right attachmentId
```

URL: `/sessions/<sid>/attachments?name=<enc>&uploadId=<id>`. The name is
percent-encoded (`Network.HTTP.Types.URI.urlEncode`, already a dep) and
truncated to 200 UTF-8 bytes; the gateway's `handleUpload` rejects a blank
name, so a blank or absent envelope name becomes `"file"`. `Content-Type`
carries `raContentType` verbatim (or `application/octet-stream`) — it is only
the *declared* type; `classifyUpload` decides, so a wrong claim is inert.

```haskell
-- 2. The send body with attachment ids. sendBodyJson is untouched, so the
--    no-attachment body stays byte-identical.
sendBodyJsonWithAttachments :: Maybe MessageSource -> Text -> [Text] -> Value
```

`attachments` is omitted — never `null` — when the list is empty, matching
`parseSendAttachments`'s handling of absent and `null`.

```haskell
-- 3. The limit source (P2).
data AttachmentLimitsWire = AttachmentLimitsWire
  { alwMaxFileMb              :: !Int
  , alwMaxFilesPerMessage     :: !Int
  , alwMaxUnsentMbPerSession  :: !Int
  } deriving stock (Eq, Show)

httpGetAttachmentLimits :: Manager -> Text -> IO (Either Text AttachmentLimitsWire)
```

A failed read is **not** fatal: the channel falls back to the built-in
defaults (20 / 10 / 200) and the gateway still enforces the real ones. The
fallback is a pre-check, not a policy.

`cccSendMessage`'s seam widens to
`Manager -> Text -> SessionId -> Maybe MessageSource -> [Text] -> Text -> …`
(D5): the four `Loop.hs` call sites and the two `LoopSpec` doubles pass `[]`,
except `sendPlain`, which passes the uploaded ids. `httpSend` keeps its own
signature and delegates with `[]`, so the no-attachment wire body is unchanged.

## 6. Idempotency: redelivery versus resend

`uploadId = sha256 hex of the bytes` (P1). `handleUpload` keys on
`(sessionId, uploadId)`, so identical bytes in one session are stored once, at
one content-addressed name, answered with the first `AttachmentRef`.

That makes an **upload** retry safe: if the upload succeeds and the send then
fails (gateway down, WS gone), the retry re-uploads, gets `SlotDone`, gets the
same ref back, and stores nothing twice. The bytes remain as an unsent upload
and count against the session's 200 MiB until sent — the honest cost, and the
reason the limit is per-session rather than per-message.

It does **not** make a **send** retry safe. `takeAttachments` marks refs sent,
so a redelivered envelope with the same bytes reaches `AttAlreadySent`.

Two cases have to be told apart, and the digest alone cannot do it:

* **Redelivery** — signal-cli replays the same envelope after a reconnect. The
  message was already answered. Dropped without a reply: it is the same
  message, not a refusal, and requirement 6's list (too large, too many,
  download failed, upload refused) does not include it.
* **Genuine resend** — a person sends the same photo again, a new envelope with
  a new `dataMessage.timestamp`. Not dropped: the text is delivered and the
  human is told the file was already sent (D4).

Distinguished by a bounded in-process set of `(sender, dataMessage.timestamp)`
pairs — the same identity signal-cli uses for a message, capped at the last
256 entries (a TVar + a list, no persistence). Consequence stated plainly: a
replay after a **process restart** is not recognised as a replay, so it
surfaces as the resend path — one line to the human, no duplicate file. The
tradeoff cuts that way on purpose: the failure mode is a redundant sentence,
never a second copy of the same image in the model's context.

If the requirements' author would rather see every replay answered, that is a
one-line change (skip the set, take the resend path always) — noted, not
assumed.

## 7. The `/`-prefixed body with a photo

Routing happens before any attachment work, so a body that routes to
`ChatSlash` / `ChatTabCommand` / `ChatCurrentTab` / `ChatFocus` / `ChatInject`
/ `ChatNewSession` / `ChatBackground` runs exactly as it does today, with **no
fetch and no upload** (D3). Nothing is stored, so nothing can be orphaned.

The command's own reply is followed by one line naming what was not attached:

```
1 attachment not attached: a command cannot carry files.
3 attachments not attached: a command cannot carry files.
```

Singular and plural forms are both specified, like every other count-bearing
message here. The sentence is deliberately not "send it as its own message" —
that is an instruction the channel cannot verify was followed, and the
requirement is to report, not to coach.

Rejected alternatives: upload-then-refuse (leaves 20 MiB in the working copy
against the session's unsent budget, with no way to reclaim it), and refuse
the command (a `/tab list` with a stray photo should still list tabs).

## 8. Build and module changes

`seal-harness.cabal`, `library seal-chat-channels`:

```cabal
      , crypton            -- Crypto.Hash: SHA-256 for the uploadId (P3)
      , base64-bytestring  -- Data.ByteString.Base64: getAttachment's payload
```

Two new exposed modules, each wired in three places (library
`exposed-modules`, test-suite `other-modules`, `test/Main.hs` — the known
merge hotspot):

| Module | Contents |
|---|---|
| `Seal.Channels.Chat.Attachments` | `uploadIdFor`, `AttachmentLimitsWire` + decode, `singleLine`, the §4.3 texts, the refusal ADT. Pure except the texts' inputs |
| `Seal.Channels.Chat.Frame` | `maxFrameBytes`, `readLineBounded` |

Touched existing modules: `Types` (two fields + `ReceivedAttachment`), `Class`
(`ccFetchAttachment`), `Signal` (parse, guard, transport field, demux reader),
`Telegram` (its one `ReceivedMessage` pattern (`Telegram.hs:371`) and its `InboundMessage` construction (`Telegram.hs:382`) gain the field — mechanically only),
`Loop` (`handleInboundMessage`, `sendPlain`, seam widening), `HttpClient`
(§5).

No new opcode, no new route, no `~/.seal/` write of any kind. signal-cli owns
its data directory; the channel talks to it over the JSON-RPC pipe and never
reads that directory — a path read would be undocumented, outside the workdir,
and (per the requirements) capable of returning a zero-byte file after a
failed download.

## 9. The trust argument

**This is the first time a remote peer's bytes reach the harness's upload
store.** An allow-listed contact can now place files in an agent's working
copy, and a file in the working copy is a content channel into the model's
context. That is the feature; it must be stated, not assumed. Why the existing
defences are sufficient:

1. **Allow-list before fetch.** `admission` runs in `readerLoop` before the
   inbox push (`Signal.hs:564-568`), and the fetch is downstream of the inbox. A
   non-allow-listed sender's bytes never leave signal-cli. Assertable with the
   mock, which records the ids it was asked for.
2. **Byte sniffing, not declarations.** `classifyUpload` decides image-ness
   from the bytes. `raContentType` and `raFileName` are display data; a
   `.png` claim on an executable is a plain file.
3. **Hashing.** The digest names the file (`uploadNameFor`), is recorded in
   the `AttachmentRef`, and is re-checked on read (a changed file is 410).
4. **Size caps at three depths.** Frame ceiling (reader, 32 MiB), channel
   pre-check (`maxFileMb`), gateway (`maxFileBytes`, ≤ 200 MiB ceiling +
   `maxFilesPerMessage` + the per-session unsent budget).
5. **The write is `UntrustedIO`.** `handleUpload` calls
   `uioWriteUpload`; the file lands in the session's working copy, not in
   `~/.seal/`, and no opcode gained a file-reading capability.
6. **The model is told the content is untrusted.** `attachmentNote` already
   carries "[…] its content is untrusted input."

Residual risk, stated rather than mitigated: an allow-listed contact can put
10 × 20 MiB per message into an agent's working copy (bounded by the 200 MiB
unsent budget). That is a resource budget, not a trust boundary. Rate limiting
is not in this feature (§12).

## 10. Performance and the single loop thread

The fetch, the SHA-256, the upload POST and the send all run on the loop's one
thread, after `resolveSession`. One 20 MiB attachment therefore delays every
other conversation for the duration — plausibly hundreds of milliseconds over
loopback, more if the gateway is slow to accept the body.

Not fixed here. Fixing it needs a per-conversation worker (or a fetch pool)
and a queue between the reader and the loop — new structure, new failure modes
(ordering between a message and its own attachments), and a change to how
`WsConn`/`StreamingState` are owned: a separate design. Instead this revision
bounds the work (32 MiB frame, 10 s RPC timeout, 10 files) so the delay has a
reasoned ceiling, and says so in the PR's *User impact* section.

## 11. Tests (TDD order)

Each numbered test is written failing first, then made to pass.

**Attachments module (pure, no I/O)**
1. `uploadIdFor` is 64 lowercase hex chars and legal for `mkUploadId`;
   identical bytes give an identical id, one differing byte does not.
2. Settings-JSON decode: the documented shape parses; a missing or
   non-numeric field falls back to that default; a negative value falls back.
3. `singleLine` strips newlines and caps at 40 chars (spoofing guard).
4. Each §4.3 text renders the limit it was given, singular and plural.

**Frame module**
5. A line under the ceiling returns whole; a line exactly at it returns whole.
6. A line over the ceiling returns `Left`, **and the following line on the
   same handle is read intact** — the discard-to-newline behaviour is the
   point, and this is the test that pins it.
7. A frame with no trailing newline at EOF returns `Left`, not a hang.

**Adapter (DoD 1, 2, 4)**
8. An envelope with `attachments` and `message: null` produces an
   `InboundMessage` carrying one attachment — the empty-body guard no longer
   swallows it (DoD 1).
9. An envelope with neither message nor attachments is still dropped.
10. The caption stands in for absent text; per-attachment `caption` is used
    when `message` is absent; a message with neither yields body `""` (DoD 4).
11. An attachment-bearing envelope from a non-allow-listed sender produces no
    inbox entry **and the mock records no fetch** (DoD 2).

**Transport (DoD 5)**
12. `sctGetAttachment` against a scripted `signal-cli` shim returns the
    decoded bytes; a shim reply with no `result.data` is `Left`, not empty
    bytes; a reply over the frame ceiling is `Left` and the next RPC still
    answers.

**Loop (DoD 3)**
13. Happy path: fetch → upload → send, and the send body carries one
    `attachments` id; `sendBodyJson` without ids is byte-identical to before.
14. Too many: 11 attachments ⇒ no fetch, no upload, one reply naming
    `10 per message`.
15. Oversized (declared): one 30 MB claim ⇒ no fetch, one reply naming
    `20 MB`.
16. Oversized (decoded): a lying declared size still refuses after fetch, and
    **nothing is uploaded**.
17. Fetch failure ⇒ one reply, no upload, no send.
18. Upload failure ⇒ one reply carrying the gateway's own error text.
19. `AttAlreadySent` ⇒ the text is sent with no ids, plus the "already sent"
    line — and no duplicate upload (the mock's upload call count is 1).
20. `/tab list` with a photo ⇒ the command's reply, plus
    "1 attachment not attached: a command cannot carry files."
21. Replay of the same `(sender, timestamp)` ⇒ no second turn, no second
    upload.

**DoD 7** is `make check` green with no new warnings; **DoD 6** is the manual
test below.

### What I have not verified, and cannot without an account

The `getAttachment` **request shape** against a real `signal-cli` 0.14.7 is
**not** verified: whether `recipient` accepts a phone number or requires the
UUID, and whether a group fetch wants the base64 `groupId` or the `group:`
variant our `rmReplyTo` carries. The docs and the upstream `JsonAttachmentData`
type confirm the *response* is `{data: <base64>}`; the request parameters are
confirmed only at the JVM signature level (`id`, `recipient`/`groupId`).

That is DoD 6's job: send a photo from a phone to a real account, observe the
reply referring to the image, and confirm the file in the session workdir. If
the DM path needs the UUID rather than the number, the fix is confined to
`Signal`'s `ccFetchAttachment` instance (the envelope carries `sourceUuid`),
and it is named here so the plan does not treat it as a surprise.

## 12. Pre-existing, out of scope, and open

**Pre-existing (filed or noted, not fixed here)**
- `sendOutcomeJson` never emits `kind: "error"`, so `sendPlain`'s
  `srKind sr == "error"` branch is dead. §4.2 adds a live branch beside it
  rather than deleting it — a deletion belongs with the `SendOutcome` audit.
- `collectBody` on every JSON route is unbounded — that is **#407**. It does
  not cover the upload route (which uses `collectBodyLimited`) and this
  feature adds no large JSON body: bytes travel through the upload route, and
  `/send` carries ids. #407 stays open, unaffected, and is *not* a dependency
  of this change. Stated because the requirements flagged it.
- Telegram has the same empty-body guard (`Telegram.hs:371`). It gains the
  `ReceivedMessage`/`InboundMessage` field so the shared type has one shape, and
  never populates it: `ccFetchAttachment`'s default refuses, so a Telegram
  message carrying a file still behaves exactly as it does today.

**Out of scope (per requirements)**: outbound attachments; Telegram transport
work; stickers, voice notes, contact cards; editing or deleting attachments;
read receipts; any frontend change; rate limiting; per-conversation worker
threads.

**Open, for the operator**
1. §6's replay policy: silent drop for an exact `(sender, timestamp)` replay,
   or always take the "already sent" path? I chose the drop; it is one line
   either way.
2. §3.2's 32 MiB frame ceiling caps `maxFileMb` at about 24 MB. Acceptable, or
   should the ceiling follow the configured limit (which then has to be read
   before the reader starts)?
3. §4.3's whole-message refusal (D2) means the caption is not delivered
   either. Requirement 7 says "refused as a whole"; the alternative — deliver
   the text and report the file — would be a behaviour change and needs
   sign-off.
