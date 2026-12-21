# Signal inbound attachments — Design (rev 2)

**Requirements**: `docs/superpowers/requirements/2026-12-09-signal-inbound-attachments-requirements.md`
(operator-authored, frozen).
**Scope**: `src-chat-channels` only, plus two `build-depends` lines in
`seal-harness.cabal`. No gateway, provider or frontend change.
**Status**: rev 2 — Design Review Gate round 1 returned CHANGES REQUIRED
(Security, CTO). Rev 1's claims corrected below.

## Changes in rev 2

Every finding was re-verified against source. Four were factual errors in rev 1,
three of them mine. Section numbers below name **rev 1's** sections where the
finding is about a rev-1 claim; this revision renumbers, because rev 1's §7 was
folded into §4.6.

| # | Finding | Resolution |
|---|---|---|
| E1 | "Nothing is written under `~/.seal/`" is **false**: `spCache` (`Paths.hs:94`) → `workdirsRoot` (`:398`) → `sessionWorkdir` (`:404`) → `writeUploadLocal` (`UntrustedIO.hs:444`) writes `~/.seal/cache/workdirs/<sid>/uploads/<name>`. Pre-existing, intended, exempted at `API.hs:4140` | §9 states the path, the exemption, and what survives: no opcode gained a capability — `uioWriteUpload` is reached only from `handleUpload`, and no `Seal.ISA.Ops.*` references it |
| E2 | "The model is told the content is untrusted" is **true for files, false for images**: `Class.hs:125-130` sends `PartText (attachmentNote …)` for `KindFile` and raw `PartImage` bytes with no marker | §9 corrects it and states the risk. Behaviour unchanged — a marker for images would be a new requirement |
| E3 | "Silent drop" is false — and the operator supplied the premise. `attachmentErrorStatus` is never 2xx, `sendOutcomeJson` returns it (`Send.hs:685`), `doRequest` turns non-2xx into `Left` without `parseSendResult` (`HttpClient.hs:458-460`), and `sendPlain` reports it (`Loop.hs:1750`) | rev 1's `srError` branch and its test **deleted**. Gateway refusals need no new channel code |
| E4 | `singleLine` (`LastRender.hs:164`) caps at **16**, not 40, and maps only `\n\r\t` — an **ESC** in a peer filename reaches the human's client | §4.3 reuses it and extends it **at its home** with `isControl`. No second helper |
| H1+H2 | "Nothing is uploaded until every attachment passes" contradicts its own per-attachment sequence, and holding all decoded bytes is unbounded: `filesPerMessageBounds` allows 50 × ~24 MiB ≈ 1.2 GiB | §4.1 **sequential**, one at a time; peak one attachment. The false guarantee is replaced by the truth: a failure at file 3 leaves files 1–2 unsent |
| H3 | Orphaned uploads are permanent — no `DELETE`, unsent bytes count against the budget, `newAttachmentStore` is in-memory (`Serve.hs:699`) | §7 — stuck for the process lifetime |
| H4 | `ccFetchAttachment :: c -> ReceivedAttachment -> …` cannot see its target; `rmReplyTo` is on `ReceivedMessage` | §3.3 — target passed explicitly |
| H5 | `sccLastSender` is one global IORef read at **send** time (`:494-497`, `:566`). Fetching in the loop widens that from ms to ~100 s, so B's message admitted mid-flow receives **A's refusal** — a cross-conversation leak | §4.2 — per-message target; channel-authored lines go through a new `ccSendTo`. The *streaming* path's widening is pre-existing (§12) |
| H6 | Two identical photos ⇒ same digest ⇒ `[att_X, att_X]` ⇒ `nub ids /= ids` refuses the whole message. Sending a photo twice is ordinary | §6 — dedupe by uploadId, reported once; test 15 |
| H7 | D4 is unimplementable: `attachmentJson` has no sent flag, and a replay and a fresh upload return an identical `Right ref`. It surfaces only at `takeAttachments` → 409 → **whole send refused** | D4 **deleted**; §6 states the honest behaviour, the opposite of rev 1's promise |
| H8 | A caption-less photo is `""`, `route ""` is `ChatPlain ""`, and `answerPendingBgAsk` runs before `sendPlain` (`:561`) — so it **resolves a pending question with a blank answer** and drops the photo | §4.5 — such a message never reaches that path; structural, not a guard |
| H9 | Six more silent-drop routes: `/watch` (`:505`), `/tab focus` (`:517`), `ChatTabList` (`:549`), `ChatLast` (`:550`), an answer consumed at `:561`, and H8's blank answer | §4.6 — one rule covering every non-plain route |
| H10 | Peer `Content-Type` used verbatim as a header is **parser input**: CR/LF throws `InvalidHeader` inside a path `doRequest`'s `try` does not cover for a new body-carrying POST, killing every conversation | §5 — header-safe filter, 100-char cap, `try` around the whole upload |
| H11 | Nothing bounds `dataMessage.attachments`; one 32 MiB frame allows hundreds of thousands of entries | §3.1 — at most 51 parsed |
| Cuts | rev 1's replay set, the `Attachments` module, the `srError` branch and its test, and the open item asking the operator to re-decide whether a refusal swallows the caption | Dropped. The last is **requirement 7's own words**: §2 records the reading instead of reopening the baseline |
| Arith | "~20 `handleInboundWithSource` call sites" — actual **3**; `handleInbound` appears 55× | §4 states both; the conclusion stands |
| crypton | Already in the closure via `tls`/`crypton-x509-*`; a direct edge adds no package | §8 |

## The one decision that shapes the work

**The fetch runs in the loop**, after `resolveSession`, through a new
`ccFetchAttachment` (default: refuse): the upload route needs a session id, and
the session lives in the loop. Admission already ran in the reader, so the
allow-list still precedes the fetch and no new ordering has to be got right.
Everything else follows — per-message target plumbing (§4.2), sequential uploads
(§4.1), and the widened cross-conversation window §12 records.

---

## 1. What happens today

Both shapes are in `src-chat-channels/Seal/Channels/Chat/Signal.hs`.

**No caption.** `dataMessage.message` is null beside `dataMessage.attachments[]`,
so `extractBody` (`:424`) gives `""` and the reader's guard (`:556`) discards the
envelope before admission, inbox and loop. Nothing is ever sent back.

**With a caption.** The envelope is admitted and the image silently dropped:
`parseSignalEnvelope` (`:302`) never reads `dataMessage.attachments`,
`ReceivedMessage` has no field for it, and `cccSendMessage` takes a `Text`. The
agent answers the caption — worse, because it looks like it worked.

Downstream exists and is unchanged: the upload route (`API.hs:2545`), `POST
/send`'s `attachments` (`Send.hs:829`), `classifyUpload`, the limits, the
provider image path.

## 2. Behaviour

| Req | Mechanism |
|---|---|
| 1 Delivered with or without text | §3.1 parses `dataMessage.attachments`; the guard becomes "no body **and** no attachments" |
| 2 Stored in the working copy, an `AttachmentRef` in the transcript | Unchanged route (§5); the channel sends name + content-derived uploadId and keeps only the returned id |
| 3 An image reaches the model as an image | Unchanged `classifyUpload`: sniffed bytes, ≤ 5 MB, ≤ 8000 px. Out of bounds ⇒ stored, offered as a file |
| 4 A non-image is a named file | Unchanged `attachmentNote`; content is untrusted input |
| 5 Caption is the text | `message`, else the first attachment's `caption`, else `""` (§3.1) |
| 6 Every refusal is reported | Channel-side refusals: §4.3. Gateway refusals: **already** reported as `error: <text>` (§4.4) |
| 7 Limits are the existing ones | Count pre-check at parse and in the channel; size and budget enforced by the gateway |
| 8 Allow-list before fetch or store | `admission` runs in the reader before the inbox push. The fetch is strictly later (§9) |

**Requirement 7's reading, recorded not reopened.** "Refused as a whole" means
the turn does not run and the human is told. Uploads are sequential (§4.1), so
earlier files may already be stored, unsent (§7). Requirement 7 asks for the
message to be refused, not for an atomic store — and buffering everything to get
atomicity is what requirement 3's memory bound forbids.

## 3. Transport

### 3.1 Parsing, bounded

```haskell
-- Seal.Channels.Chat.Types
data ReceivedAttachment = ReceivedAttachment
  { raId          :: !Text          -- ^ opaque signal-cli id, never a path
  , raFileName    :: !(Maybe Text)  -- ^ display only
  , raContentType :: !(Maybe Text)  -- ^ declared; never decides image-ness
  , raSize        :: !(Maybe Int)   -- ^ sender's claim; a hint, never a check
  , raCaption     :: !(Maybe Text)  -- ^ Signal writes captions in both places
  } deriving stock (Eq, Show)
```

`ReceivedMessage`/`InboundMessage` gain `rmAttachments`/`imAttachments`; the
latter also gains `imReplyTo :: Text` (H5). `parseSignalEnvelope` keeps entries
carrying an `id` and drops the rest — one with no id can never be fetched, as
with `questionsFrom`. **At most 51 are retained** (H11): one past the largest
per-message limit the settings allow, enough to know the message is over any
legal limit without materialising hundreds of thousands of records from a
single frame.

```haskell
extractBody :: Value -> Text   -- message; else first attachment's caption; else ""
```

The guard becomes `T.null body && null attachments`.

### 3.2 `getAttachment`, and the frame ceiling

```haskell
data SignalAttachmentTarget
  = AttToRecipient !Text   -- ^ peer phone number (a DM)
  | AttToGroup !Text       -- ^ group id, "group:" stripped
  deriving stock (Eq, Show)

-- SignalChatTransport gains:
sctGetAttachment
  :: Text                                  -- ^ attachment id
  -> SignalAttachmentTarget
  -> IO (Either Text BS.ByteString)        -- ^ the decoded bytes
```

One `sendRequest` frame, with `account` — the CTO verified against signal-cli
0.14.7 that `getAttachment` is a JSON-RPC method and `account` a recognised
`params` field (an unauthenticated call answers `-32602 "Method requires valid
account parameter"`; a non-method answers `-32601`):

```json
{"jsonrpc":"2.0","method":"getAttachment",
 "params":{"account":"<account>","id":"…","recipient":"…"},"id":N}
```

`groupId` replaces `recipient` for a group. `result.data` is the base64 body;
decode with `Data.ByteString.Base64.decode`. `sendRequest` already bounds the
wait at 10 s (`:164`), so a hung fetch cannot park the loop forever.

**The ceiling is in the reader, and it returns bytes.** `hGetLine` buffers to
the newline and yields a `String` — a hostile 28 MiB value is 300–450 MB of heap
before anything can check it, and `TE.encodeUtf8 (T.pack line)` copies it again
(`:239`). New module `Seal.Channels.Chat.Frame`:

```haskell
maxFrameBytes :: Int      -- 33_554_432 (32 MiB)
readLineBounded :: Int -> Handle -> IO (Either Text BS.ByteString)
```

Accumulates `BS.hGetSome` chunks; past the limit before a newline it **discards
to the next newline** (64 KiB chunks, bounded by EOF) and returns
`Left "frame over 33554432 bytes"`. The caller logs one line and continues: the
reader is the only source of inbound messages *and* RPC responses, so a dropped
frame must not kill it. `demuxReader` becomes `readLineBounded maxFrameBytes hOut`
plus `A.decode (BL.fromStrict raw)` — no `String`, no re-encode. Testable against
a plain `Handle` (tests 1–3).

32 MiB covers a 20 MiB file (27.96 MiB of base64) plus the envelope. **Honest
limit**: `maxFileMb` to about 24 MB; above that the operator gets a *reported*
fetch failure, not a crash. The upload route's ceiling is 200 MiB, so the two
need not agree — this one is tighter because it shares the demux pipe.

**Mock seam.** `SignalChatTransport` is exported with `(..)`, so a new field
breaks in-tree constructions. `mkMockSignalChatTransport` keeps its signature
(a fetch that fails) and gains:

```haskell
mkMockSignalChatTransportWith
  :: [ReceivedMessage]
  -> (Text -> SignalAttachmentTarget -> IO (Either Text BS.ByteString))
  -> IO (SignalChatTransport, IO [Text], IO [(Text, Text)])
```

so tests script bytes, a failure, or a slow fetch, and observe the ids and
targets fetched — what makes "no fetch for a rejected sender" assertable.

### 3.3 The class hook, with its target

```haskell
-- Seal.Channels.Chat.Class, defaulted so no other channel changes
ccFetchAttachment :: c -> Text -> ReceivedAttachment -> IO (Either Text BS.ByteString)
--                        ^ reply target (rmReplyTo verbatim)
ccFetchAttachment _ _ _ = pure (Left "attachments are not supported on this channel")
```

Signal's instance maps `"group:<gid>"` ⇒ `AttToGroup gid`, else
`AttToRecipient`. The target is `rmReplyTo`, already validated by
`conversationIdForSignal`: not re-derived from message text, not used as a
path.

## 4. The plain path

`handleInboundMessage` is the loop's new entry point; `handleInboundWithSource`
keeps its signature (documented "no attachments") and delegates, so its **3**
test call sites are untouched. (`handleInbound` has 55 and is untouched.)

### 4.1 Sequential interleaved, one attachment at a time

```haskell
prepareAttachments
  :: ChatChannelConfig -> c -> SessionId -> Text -> Text          -- target, body
  -> [ReceivedAttachment]
  -> IO (Either Text [Text])                                     -- ids, or the refusal
```

Per attachment, before starting the next: **declared-size check → fetch →
decoded-size check → upload → drop the bytes**. Peak memory is one attachment
(~24 MiB decoded over a 32 MiB frame) — requirement 3's "must not accumulate
unbounded memory". Buffering every attachment first, as rev 1 said, is 1.2 GiB at
the extremes. The failure mode this buys, stated plainly: a message failing at
file 3 leaves files 1–2 stored as unsent uploads (§7).

### 4.2 The reply target is carried per message

`sccLastSender` is one global IORef read at **send** time, so any sender
admitted between a message's admission and its reply can receive that reply —
milliseconds today, ~100 s once a 20 MiB fetch and upload are in between. Every
channel-authored line on this path goes to its own message's target, via a new
defaulted method:

```haskell
ccSendTo :: c -> Text -> Text -> IO ()     -- target, body
ccSendTo c _ = ccSend c                    -- default: channels without targets
```

Signal implements it with `sctSend` and the explicit target, bypassing
`sccLastSender`. The assistant's reply still arrives over WS addressed to
`sccLastSender`; that widening is pre-existing (§12).

### 4.3 Channel-side refusal texts

Names go through `singleLine`, extended **at its home** (`LastRender.hs:164`)
to drop `isControl` characters, so an ESC in a filename cannot reach a Signal
client. It caps at 16 — the house helper; the stored file keeps the real name.

| Path | Text |
|---|---|
| Too many | `not delivered: this message carries more files than the limit of 10 per message.` |
| Too large (declared or decoded) | `not delivered: <name> is larger than the 20 MB limit.` |
| Fetch failed | `not delivered: could not retrieve <name> from Signal.` |
| Same file twice (H6) | `the same file was sent twice; it is attached once.` |

The limits come from the settings route (`httpGetAttachmentLimits`, §5), so the
numbers match the gateway's.

### 4.4 Gateway refusals need nothing

`SendAttachmentError` → `attachmentErrorStatus` (never 2xx) → `sendOutcomeJson`
→ non-2xx → `doRequest`'s `Left (parseErrorBody …)` → `sendPlain`'s existing
`Left e -> ccSend chan ("error: " <> e)` (`:1750`): the human sees
`error: the file is larger than 20 MB`. Rev 1's new `srError` branch and its
"upload refused" row are **deleted** — the path they existed for does not
exist, and requirement 6 is met by shipped code.

### 4.5 An attachment-bearing message is never an answer

`answerPendingBgAsk` runs before `sendPlain` (`:561`), and a caption-less photo
has body `""`, which routes to `ChatPlain ""` — resolving a pending question with
a blank answer and dropping the photo (H8). Structural, not a guard: an
attachment-bearing plain message goes **straight to `sendPlain`**, so
`answerPendingBgAsk` is not on its path. The turn starts; the question stays open
for the human's next text.

### 4.6 Every other route, one rule

Routing is decided before any attachment work. If the body is not a plain
message — including the interceptors that run *before* `route`: `/watch`
(`:505`), `/tab focus N` (`:517`), and the `ChatTabList` (`:549`), `ChatLast`
(`:550`), `ChatSlash`, `ChatNewSession`, `ChatBackground`, `ChatFocus`,
`ChatInject` arms — the existing handler runs with no attachments, then one line:

```
1 attachment not attached: only a plain message can carry files.
3 attachments not attached: only a plain message can carry files.
```

That one line closes H9's six routes. Not "send it separately": the channel
cannot verify that instruction was followed, and requirement 6 asks for a
report, not coaching. Rejected: upload-then-refuse (up to 20 MiB against the
unsent budget with no reclaim, §7), and refusing the command (a `/tab list`
with a stray photo should still list tabs).

## 5. HTTP client additions

Three additions; no new module — the limits decoder belongs with the other
`*Json` decoders.

```haskell
-- bytes as the raw body; name and uploadId in the query
httpUploadAttachment
  :: Manager -> Text -> SessionId -> Text -> Text -> BS.ByteString
  -> IO (Either Text Text)                     -- ^ Right attachmentId

sendBodyJsonWithAttachments :: Maybe MessageSource -> Text -> [Text] -> Value

data AttachmentLimitsWire = AttachmentLimitsWire
  { alwMaxFileMb             :: !Int
  , alwMaxFilesPerMessage    :: !Int
  , alwMaxUnsentMbPerSession :: !Int
  } deriving stock (Eq, Show)

httpGetAttachmentLimits :: Manager -> Text -> IO (Either Text AttachmentLimitsWire)
```

URL `/sessions/<sid>/attachments?name=<enc>&uploadId=<id>`; the name is
`urlEncode`d, truncated to 200 UTF-8 bytes, blank/absent ⇒ `"file"`. The
`Content-Type` is **parser input**, not display data (H10): filtered to
printable ASCII, capped at 100 chars, defaulting to `application/octet-stream`,
and the whole call wrapped in `try @SomeException` — the header parser throws
`InvalidHeader` inside a path `doRequest`'s `try` does not cover for a
body-carrying POST.

`attachments` is omitted — never `null` — when empty, so `sendBodyJson`'s output
stays byte-identical and `parseSendAttachments`'s handling is unchanged.
`GET /api/settings/attachments` is the limit source; `maxFileMb` is whole
megabytes (`n div (1024*1024)`): **lossy**, so a pre-check only. A failed read is
not fatal — defaults 20/10/200, and the gateway enforces the real values.

`cccSendMessage` widens to
`… -> Maybe MessageSource -> [Text] -> Text -> …`; the four `Loop.hs` sites and
two `LoopSpec` doubles pass `[]`, and `httpSend` delegates with `[]`, so its own
signature is unchanged.

## 6. Idempotency, dedupe, and the honest `AttAlreadySent`

`uploadId = sha256 hex of the bytes`. 64 lowercase hex is exactly `mkUploadId`'s
limit, so the digest is **bare** — a `sig-` prefix would be 68 and is rejected.
`handleUpload` keys on `(sessionId, uploadId)`, so identical bytes in a session
are stored once, at one content-addressed name, answered with the first
`AttachmentRef`: an upload retry after a failed send stores nothing twice, and
the bytes stay unsent against the 200 MiB budget until a send succeeds.

**Within one message** the same digest can appear twice, and `takeAttachments`
refuses `[att_X, att_X]` (`nub ids /= ids`) — the whole message, text included.
Sending a photo twice is ordinary, so ids are deduped before the send and the
duplicate reported once (§4.3); test 15.

**Across messages** the channel cannot tell a replay from a fresh upload:
`attachmentJson` exposes no sent flag, and a `SlotDone` replay and a new upload
return an identical `Right ref`. The distinction first appears at
`takeAttachments` → 409 → `doRequest`'s `Left` → `error: this attachment was
already sent`, **text refused with it**. Rev 1's D4 promised the opposite and is
deleted as unimplementable without a gateway change. The dedupe above removes
the one ordinary way to reach it.

## 7. Orphaned uploads are permanent

There is no `DELETE` on attachments (`API.hs:593-598` are POST and GET only),
the unsent budget clears only on a successful send, and `newAttachmentStore` is
in-memory (`Serve.hs:699`). So **for the process lifetime**, about six failed
20 MiB messages exhaust the default 200 MiB budget and the session can never
attach again. The remedy is a restart (which clears the store) or raising
`maxUnsentMbPerSession`.

Not fixed here: a `DELETE` route is a gateway change. Stated in the PR's *User
impact* section — it is the one failure a human reaches by accident and cannot
clear.

## 8. Build and module changes

`seal-harness.cabal`, `library seal-chat-channels`:

```cabal
      , base64-bytestring  -- getAttachment's base64 payload
```

`crypton` needs a **direct** edge for `Crypto.Hash`, and adds no package: it is
already in the closure through `tls` / `crypton-x509-*`, which do not re-export
`Crypto.Hash`. Stated so a reviewer does not object to a "new" dependency.

One new exposed module, wired in three places (library `exposed-modules`,
test-suite `other-modules`, `test/Main.hs` — the known merge hotspot):

| Module | Contents |
|---|---|
| `Seal.Channels.Chat.Frame` | `maxFrameBytes`, `readLineBounded` |

No `Seal.Channels.Chat.Attachments` module: `uploadIdFor` is three lines over
`crypton` and lives where it is used, `AttachmentLimitsWire` belongs with the
other decoders in `HttpClient`, and `singleLine` already exists.

Touched: `Types` (two fields + `ReceivedAttachment`), `Class`
(`ccFetchAttachment`, `ccSendTo`), `Signal` (parse, guard, transport field, demux,
target plumbing), `Telegram` (its pattern at `:371` and construction at `:382`
gain the field; never populated, both defaults refuse), `LastRender` (`singleLine`
drops control characters), `Loop` (`handleInboundMessage`,
`prepareAttachments`, `sendPlain`, seam widening), `HttpClient` (§5). No new
opcode, no new route.

## 9. The trust argument

**This is the first time a remote peer's bytes reach the harness's upload
store.** An allow-listed contact can now place files in an agent's working
copy, and a file in the working copy is a content channel into the model's
context. Stated, not assumed.

**Where the bytes land (E1).** `~/.seal/cache/workdirs/<sid>/uploads/<name>`:
`spCache` (`Paths.hs:94`), `workdirsRoot` (`:398`), `sessionWorkdir` (`:404`),
`writeUploadLocal` (`UntrustedIO.hs:444`). Rev 1 said no `~/.seal/` write and was
wrong. The write is pre-existing, intended, and the one `API.hs:4140` names as
operator-retrievable agent output; a session workdir holds the agent's own files,
and the rule it would otherwise breach protects `security.toml`,
`exec-known-hosts`, `keys/`, `config/vault/` and `ssh-mux/`, none of which this
path touches. What survives of rev 1's claim: **no opcode gained a capability** —
`uioWriteUpload` is reached only from `handleUpload`, and no `Seal.ISA.Ops.*`
references it.

The defences, and the one that is not:

1. **Allow-list before fetch.** `admission` runs before the inbox push
   (`:564-568`); the fetch is strictly downstream, so a rejected sender's bytes
   never leave signal-cli. Admission preceding the reply-target write is
   untouched and still ordered that way.
2. **Byte sniffing.** `raContentType`/`raFileName` are display data; a `.png`
   claim on an executable is a plain file.
3. **Hashing.** The digest names the file, is recorded in the ref, and is
   re-checked on read (a changed file is 410).
4. **Three size caps**: frame (32 MiB), channel pre-check (`maxFileMb`), gateway
   (`maxFileBytes`, per-message count, per-session unsent budget).
5. **The write is `UntrustedIO`**, into the session workdir's uploads
   directory — not a security-critical path (E1).
6. **The model is told the content is untrusted — for files only (E2).**
   `Class.hs:125-130` sends `KindFile` as `PartText (attachmentNote …)`, ending
   "its content is untrusted input", and `KindImage` as raw `PartImage` bytes
   with **no marker**. Rev 1 inverted this. So: **an allow-listed contact can put
   adversarial pixels before a multimodal model with nothing in the context
   saying so.** What remains is structural — the allow-list, the size caps, and
   an image being data, not an instruction channel with authority. A note beside
   image bytes is a behaviour change and a new requirement; not taken here.

Residual resource risk: 10 × 20 MiB per message, bounded per session by the
unsent budget. §7's permanence is the sharper edge.

## 10. Sequencing, riskiest first

Rev 1 left the least-known step behind DoD 6. It moves to the front.

| WU | Work | Gate |
|---|---|---|
| WU0 | Spike on real `signal-cli` 0.14.7: the two unknowns — `recipient` = phone or UUID, `groupId` = base64 or `group:`-stripped | a photo fetched by hand, bytes non-empty; both answers written into WU3's tests |
| WU1 | `Frame`: `readLineBounded :: Int -> Handle -> IO (Either Text BS.ByteString)` | tests 1–3 |
| WU2 | `Types` fields, `parseSignalEnvelope`, guard, `extractBody`, 51-entry cap | tests 4–8 |
| WU3 | transport field, mock seam, `ccFetchAttachment` | tests 9–11 |
| WU4 | `prepareAttachments`, refusals, dedupe, target plumbing, loop wiring | tests 12–17 |
| WU5 | `sendBodyJsonWithAttachments`, seam widening, settings decoder | tests 18–19 |

WU0 is the only part reading the repo cannot settle. If a DM needs the UUID,
the fix is one function: `Signal`'s `ccFetchAttachment` instance, whose envelope
carries `sourceUuid`.

## 11. Tests (TDD order)

Written failing first. Renumbered continuously: rev 1's list had a hole where
the deleted `srError` test was, and reuse of a retired number would be worse
than renumbering.

**Frame (WU1)**
1. A line under the ceiling returns whole; a line exactly at it returns whole.
2. A line over the ceiling returns `Left`, **and the next line on the same
   handle reads intact** — discard-to-newline is the point of the test.
3. No trailing newline at EOF returns `Left`, not a hang.

**Parse (WU2, DoD 1/2/4)**
4. `attachments` with `message: null` yields an `InboundMessage` with one
   attachment — the guard no longer swallows it (DoD 1).
5. Neither message nor attachments is still dropped.
6. `message` wins; else the first attachment's `caption`; else `""` (DoD 4).
7. **51+ attachments** truncate to 51 and refuse as over-limit, no fetch (H11).
8. An attachment without an `id` is dropped; the rest survive.

**Transport (WU3, DoD 5)**
9. `sctGetAttachment` against a scripted shim returns decoded bytes; a reply
   with no `result.data` is `Left`, not empty bytes; the frame carries `account`.
10. A shim reply over the frame ceiling is `Left`, and the next RPC still answers.
11. An attachment-bearing envelope from a non-allow-listed sender produces no
    inbox entry **and the mock records no fetch** (DoD 2).

**Loop (WU4, DoD 3/6)**
12. Happy path: fetch → upload → send, one id in the body; `sendBodyJson`
    without ids stays byte-identical.
13. Too many ⇒ no fetch, no upload, one reply naming the limit.
14. Oversized — a declared lie, then the decoded truth ⇒ refused, **nothing
    uploaded**.
15. **Two identical photos** ⇒ one id sent, text delivered, one duplicate line
    (H6).
16. **A caption-less photo while a question is pending** ⇒ a turn starts, the
    question stays open, the attachment is delivered (H8).
17. `/tab list` with a photo ⇒ the command's reply plus "1 attachment not
    attached: only a plain message can carry files."
18. **A refusal goes to its own sender**: two conversations, B admitted between
    A's fetch and A's refusal ⇒ the line lands on A (H5). Fails against
    `sccLastSender`; the regression test for the leak.
19. A `Content-Type` of `image/png\r\nX-Injected: 1` uploads as `image/png` and
    does not throw (H10).

**DoD 7**: `make check` green, no new warnings. **DoD 6**: WU0's spike plus a
real photo through WU4.

## 12. Pre-existing, out of scope, and not reopened

**Pre-existing, one line each, not fixed here**
- `sccLastSender` is one global IORef; the *streaming* reply path still reads it
  at send time, so its window widens even though channel-authored lines are now
  targeted (§4.2).
- No `Authorization` header on the channel client (`HttpClient.hs:450`); only
  `WsClient.hs:72` sends the bearer.
- `dbg ("received: " <> body)` writes bodies to stderr (`Loop.hs:456`).
- `sendOutcomeJson` never emits `kind: "error"`; `sendPlain`'s branch is dead.
- No `DELETE` on attachments (§7).
- `collectBody` is unbounded on JSON routes — **#407**. It does not cover the
  upload route, and this feature adds no large JSON body: bytes go through the
  upload route and `/send` carries ids. Not a dependency.
- Telegram's empty-body guard (`Telegram.hs:371`), behaviour unchanged.

**Out of scope**: outbound attachments; Telegram transport work; stickers,
voice notes, contact cards; editing or deleting attachments; read receipts; any
frontend change; a `DELETE` route; a per-conversation worker.

**My own choices, not the baseline's**: rate limiting and per-conversation
workers are cut because they are separate designs. Rev 1 attributed rate
limiting to the requirements; it is not mentioned there, and that is corrected
here.
