# Telegram inbound attachments — Design

**Requirements**: `docs/superpowers/requirements/2026-12-13-telegram-inbound-attachments-requirements.md`
(operator-authored, frozen).
**Scope**: `src-chat-channels` only. No gateway, provider or frontend change; no
`build-depends` change. Signal's `2026-12-09-signal-inbound-attachments-design.md`
(rev 2) is the reference for everything already built and reused here.
**Status**: rev 2 — Design Review Gate round 1 returned five IN SCOPE findings,
all corrected below. See
`2026-12-13-telegram-inbound-attachments-gate-round1.md` for the triage table
and, importantly, for the gate's one limitation: this session is a leaf agent
and could not spawn five independent reviewers, so round 1 was a single-agent
self-review with every claim re-verified against source. It is not an
independent gate and is not reported as one.

## Changes in rev 2

| # | Finding | Resolution |
|---|---|---|
| R1-1 | §3.1 inverted requirement 5's stated precedence (`caption` then `text`) | §3.1 fixed; the two fields are mutually exclusive, so nothing real changes |
| R1-2 | §3.2 claimed testability "without a seam" while `telegramApiBase` (`:157`) is a constant — false | §3.2 — `tgFetchAttachment` takes the origin; `tgDownloadCapped` takes the ceiling |
| R1-3 | DoD 3's "too many" row is unreachable on Telegram (≤2 attachments per update) yet would have been tested at the wrong seam | §4.5 states it honestly; test 15 claims four of five rows |
| R1-4 | §3.3 understated the leak: `Show Request` renders `path` (`Types.hs:670`), which is the token | §3.3 — pattern-match by constructor, never show; mechanism cited |
| R1-5 | Test 12's 21 MiB body violates the sub-second suite rule and proves nothing | §3.2 ceiling is a parameter; test 12 uses a small cap plus a pure constant assertion |

## The three things this change is

1. **The guard and the parser.** `Telegram.hs:371` drops any message whose body is
   empty, and `extractText` (`:553`) reads only `message.text`, so a photo with a
   caption is dropped too. Both are fixed by reading `message.caption` and
   `message.photo` / `message.document`.
2. **A two-step fetch.** `getFile` returns a `file_path`; a second HTTPS GET of
   `https://api.telegram.org/file/bot<token>/<file_path>` returns the bytes. This
   is the only genuinely new transport shape in the feature.
3. **Two instance methods.** `ccFetchAttachment` and `ccSendTo` on
   `TelegramChatChannel`. DoD 7 exists because PR #446 shipped without the first
   of these, and its tests all stubbed the loop seam so nothing caught it.

Everything downstream — the upload route, the store, the limits, the sniffing,
the provider image path, `prepareAttachments`, the dedupe, `sha256Hex`,
`AttachmentLimitsWire`, `httpUploadAttachment`, `sendBodyJsonWithAttachments` —
is reused unchanged.

---

## 1. What happens today

Both shapes are in `src-chat-channels/Seal/Channels/Chat/Telegram.hs`.

**No caption.** `message.photo` is present and `message.text` is absent, so
`extractText` gives `""` and the reader's guard (`:371`) discards the update
before admission, inbox and loop. Nothing is ever sent back.

**With a caption.** The caption is in `message.caption`, a *separate top-level
field* — not `message.text`. `extractText` reads only `text`, so the body is
still `""` and the guard still drops it. This is **worse than Signal**, where a
caption at least arrived as the body and the photo was silently dropped
alongside it: on Telegram the message vanishes entirely, caption included.

Even if the body were non-empty, there is nowhere for the file to go:
`parseTelegramUpdate` hardcodes `rmAttachments = []` (`:495`, and again at
`:529` for callback queries), and `TelegramChatTransport` has no download member.

Downstream is already built and unchanged: the upload route (`API.hs:2545`),
`POST /send`'s `attachments` (`Send.hs:830`), `classifyUpload`, the limits, the
provider image path, and the loop's `prepareAttachments` (`Loop.hs:1834`).

## 2. Behaviour

| Req | Mechanism |
|---|---|
| 1 Delivered with or without a caption | §3.1 parses `message.photo` / `message.document`; the guard (`:371`) becomes "no body **and** no attachments" |
| 2 Stored in the working copy, an `AttachmentRef` in the transcript | Unchanged route; the channel sends name + content-derived uploadId and keeps only the returned id |
| 3 An image reaches the model as an image | Unchanged `classifyUpload`: sniffed bytes, ≤ 5 MB, ≤ 8000 px. Out of bounds ⇒ stored, offered as a file |
| 4 A non-image is a named file | Unchanged `attachmentNote`; content is untrusted input |
| 5 Caption is the text | `message.caption`, else `message.text`, else `""` (§3.1) |
| 6 Every refusal is reported | Transport failures carry their own reason into the existing `fetchFailedText` (§3.3); gateway refusals are already reported as `error: <text>` (`Loop.hs:1812`) |
| 7 Limits are the existing ones | Count pre-check at parse; size and budget enforced by the gateway; the download has its own ceiling (§3.2) |
| 8 Allow-list before fetch or store | `admission` runs in the reader, before the inbox push (`:377`). The fetch is strictly later (§4.1) |
| 9 An album is its parts, each its own turn | Nothing added: each item is a separate update with the same `chat.id`, and `imReplyTo` is per message (§3.4) |

## 3. Transport

### 3.1 Parsing, folded not accumulated

`Seal.Channels.Chat.Types` already carries `ReceivedAttachment` and
`rmAttachments`; no type change. What changes is that `parseMessage` populates
them:

```haskell
-- Telegram.hs, in parseMessage
let body = extractText mo            -- text, else caption, else ""
    atts = extractAttachments mo     -- photo (largest), then document
Right ReceivedMessage { …, rmAttachments = atts }
```

`extractText` reads `caption` first, then `text` — the order requirement 5 states
verbatim ("`message.caption` when present; otherwise `message.text`"):

```haskell
extractText mo = firstOf [fieldText "caption" mo, fieldText "text" mo]
```

The two fields are mutually exclusive in the API (`caption` exists only on
media; `text` only on text messages), so the order cannot change any real
update — and a plain text message has no `caption`, so it falls through to
`text` and is byte-identical to today. That is what keeps the existing adapter
tests green while following the baseline's stated precedence rather than a
preference of mine.

`extractAttachments` produces at most **two** entries and needs no cap:

```haskell
extractAttachments :: A.Object -> [ReceivedAttachment]
extractAttachments mo = photoSize mo ++ documentSize mo
```

* **`message.photo` is `Array of PhotoSize`** — typically the same image at four
  resolutions. Exactly **one** is taken: the largest by pixel area (`width ×
  height`), tie-broken by larger `file_size`, then by the first encountered.
  Pixel area is a property of the data; "the last element" is an assumption
  about ordering the API does not make. Sending every size would put the same
  image in the model's context four times.
* The array is **folded**, not materialised: `V.foldl'` over the decoded vector
  keeps only the running best. A hostile 100k-entry array costs linear time and
  constant space. This is why Telegram needs no `maxParsedAttachments`
  equivalent — Signal needed one (`Signal.hs:546`) because it had an unbounded
  `attachments` array to turn into records; here one array is folded to a single
  winner and the other is an object.
* **`message.document`** is one object: `file_id`, optional `file_name`, optional
  `mime_type`, optional `file_size`. An entry with no `file_id` is dropped — it
  can never be fetched, and keeping it would make the count check see a file
  that cannot be delivered.
* `PhotoSize` carries no name and no MIME type. `raFileName` and
  `raContentType` are therefore `Nothing` for a photo; `attachmentName`
  (`Loop.hs:1903`) renders "the attachment", and the gateway names the stored
  file from its content hash plus the sniffed format's extension. A missing name
  is normal, not a failure (requirement, Constraints).
* `file_size` is optional on `PhotoSize`. `raSize = Nothing` skips the declared
  check and the fetched length is measured instead — never a refusal.

`message.animation` also sets `message.document` (documented, for backward
compatibility). Such an update is therefore handled as a plain document and
lands as `KindFile` after sniffing. That is a consequence of reading
`document`, not a second media type: no `animation`/`video`/`voice`/
`video_note`/`sticker` branch is added, per *Out of scope*.

### 3.2 The two-step fetch, and two ceilings

```haskell
-- TelegramChatTransport gains:
tctGetAttachment :: Text -> IO (Either Text BS.ByteString)
--                     ^ file_id
```

`getFile` needs only `file_id` — no chat id, no target — which is why
`ccFetchAttachment` ignores the reply target that Signal's version consumes
(§4.2). One call inside `tctGetAttachment` does both steps, so the channel
instance stays a one-liner and the loop cannot see a half-fetch:

```
POST/GET <origin>/bot<token>/getFile?file_id=<id>   -> result.file_path
GET      <origin>/file/bot<token>/<file_path>       -> the bytes
```

`origin` is `https://api.telegram.org`. Splitting origin from the two path
prefixes are the real API's own, not a test fiction.

**The origin is a parameter, and that is what makes DoD 6 reachable.** The
transport builds its URL from the constant `telegramApiBase` (`:157`), so
`mkRealTelegramChatTransport` gives a test no way to point the fetch at
`127.0.0.1`. The fetch is therefore its own exported function taking the origin
explicitly:

```haskell
tgFetchAttachment :: Manager -> Text -> Text -> Text -> IO (Either Text BS.ByteString)
--                   ^mgr    ^origin ^token  ^file_id
tgDownloadCapped  :: Int -> Manager -> Text -> Text -> Text -> IO (Either Text BS.ByteString)
--                   ^ceiling (20 MiB in production)
```

`mkRealTelegramChatTransport` passes `https://api.telegram.org`, so no production
signature changes and no field is added to `TelegramChatTransport` for the
origin. Tests call the same two functions against a scripted server, which is
how the ceiling, the failure categories and the token assertions are exercised
without a live bot.

**`file_path` is spliced into a URL.** It is Telegram's value, but it is still
remote input: it is split on `/`, every segment is `urlEncode`d, and any empty,
`.` or `..` segment rejects the fetch with the fixed category "the response had
an unusable file_path". A `?` or `#` in it would otherwise truncate the path.

**Two ceilings, and why they are not the same number.**

| Ceiling | Where | Value | Purpose |
|---|---|---|---|
| Download ceiling | transport, §3.2 | 20 MiB | Telegram's own bot-download limit. Enforced by counting bytes as they stream, never by trusting `Content-Length` or the platform. |
| Store ceiling | gateway | 200 MiB | The largest the settings may ever permit |
| Policy limit | loop, `prepareAttachments` | settings, default 20 MiB | What the operator allows; the number the refusal names |

The transport cannot know the policy limit — `ccFetchAttachment`'s signature is
fixed by the class and shared with Signal, and adding a size parameter would
leak a policy into a transport. So the transport enforces *its* ceiling and the
loop enforces *the* limit. Files between the two (only possible when the
operator raises `maxFileMb` above 20, which Telegram cannot serve anyway) get a
"could not retrieve … larger than the 20 MB Telegram download limit" refusal;
everything at or under 20 MiB gets the loop's "larger than the N MB limit" with
the operator's own number. Both name a limit; neither is silence.

`getFile`'s response carries `file_size`. When present and already over the
download ceiling, the fetch fails **before** the download starts, so a doomed
20 MiB transfer is not paid for. The streamed cap remains authoritative — the
declared size is a hint, exactly as `raSize` is.

**Bounded read.** `httpLbs` is not used: it reads the whole body, so a hostile
or broken response allocates without bound. The download uses
`withResponse` + a `brReadSome` loop that stops one chunk past the ceiling (the
`OllamaReadinessProbe.readCapped` pattern, `:285`), so "exactly at the ceiling"
is distinguishable from "over it". The declared-length header is not consulted.

Both steps are bounded in time: `responseTimeoutMicro` on the download, and
`getFile` is a small JSON call.

**The ceiling is a parameter because the test must not send 21 MiB.** A 21 MiB
body through a socket is slow and proves nothing the mechanism has not already
proved; CONTRIBUTING requires a sub-second suite with no blocking I/O. Tests
drive `tgDownloadCapped` with a tiny ceiling to assert the discard-and-stop
behaviour, and one pure assertion pins the production constant at 20 MiB. Same
discipline as `OllamaReadinessProbe`'s overridable `pcTimeoutMicro`.

### 3.3 Failure texts, and the token

The token is inside the download URL. The requirements name five places it must
never reach: a log line, an exception message, a refusal text, the transcript,
the model. So on the download path:

- **No `show ex` and no `T.pack (show e)` anywhere.** Every exception is caught
  and **pattern-matched by constructor**, the way
  `Seal.SourceControl.AccessCheck.classifyHttpException` (`:315-327`) already
  does — `InvalidUrlException _ _` and `HttpExceptionRequest _ content` bind the
  `Request` away rather than rendering it. (`getUpdates` at `:418` does
  `show ex` on a token-bearing URL — pre-existing, §9, not copied.)
- **Why this is absolute, not cautious.** Verified in http-client 0.7.19
  (`Network/HTTP/Client/Types.hs`): `Show Request` renders `path` (`:670`), and
  this request's path *is* `/file/bot<token>/<file_path>`. `InvalidUrlException`
  carries the raw URL string (`Request.hs:141`), and `HttpExceptionRequest`
  carries the whole `Request` (`Types.hs:120`). So *any* `show` of *any*
  exception on this path leaks the token. There is no exception here that is
  safe to render.
- **No URL, and no response body** in any text that leaves the function.
- **The reason is a fixed category plus Telegram's own `description`**, which
  the requirements establish does not contain the token.
- **A redaction backstop.** Every `Left` is passed through
  `redactToken token reason`, which replaces any occurrence of the token with
  `[redacted]`. That is the one thing that makes DoD 5 assertable rather than
  argued: it holds even if a category or a future edit is wrong.
- **A fixed-classifier log line**, mirroring `logSendFailure` (`:587`) and its
  comment: `logFetchFailure reason` prints `[telegram] attachment fetch failed:
  <classifier>` — a category, never the URL, the body, or an exception.

| Step | `Left` text (before redaction) |
|---|---|
| `getFile` non-2xx | `Telegram getFile failed: <description>` — else `Telegram getFile failed: HTTP <code>` (reuses `telegramErrorText`, `:600`) |
| `getFile` 2xx, no `file_path` | `Telegram getFile failed: the response had no file_path` |
| `getFile` declared size over 20 MiB | `Telegram reports this file is larger than the 20 MB a bot can download` |
| `file_path` unusable | `Telegram getFile failed: the response had an unusable file_path` |
| download non-2xx | `Telegram download failed: <description>` — else `Telegram download failed: HTTP <code>` |
| download over the ceiling | `Telegram stopped the download at the 20 MB limit` |
| network / request failure | `Telegram getFile failed: request error` / `Telegram download failed: network error` |

The two failure modes are distinct on purpose (requirement, *Notes for the design
phase*): a sender told "could not retrieve" cannot tell whether to resend. With
these, `fetchFailedText` (`Loop.hs:1914`) renders

> not delivered: could not retrieve photo.png from Telegram (Telegram getFile
> failed: Bad Request: file is too big).

and `boundedReason` (`:1924`) strips control characters, collapses to one line
and caps at 200 before it reaches a chat client.

### 3.4 An album is its parts

Requirement 9 asks the design to confirm rather than assume. Confirmed: each
`media_group_id` item is a separate `Update`, each arrives through
`parseTelegramUpdate` on its own, each sets `rmReplyTo = chat.id`, and
`imReplyTo` is carried per message into `prepareAttachments` and `ccSendTo`.
Nothing keys on `media_group_id`; nothing waits, batches or reassembles. Three
photos are three turns, three refusals-to-be, three replies. Pinned by test 12.

## 4. The channel instance

### 4.1 Where the fetch runs

Unchanged from #446, and the reason is the same: the upload route needs a
session id, and the session is resolved in the loop. Admission ran in the reader
*before* the inbox push (`Telegram.hs:377`), so a non-allow-listed sender's
bytes never leave `api.telegram.org` — the fetch is strictly downstream of
`admission`. Nothing about the ordering has to be got right twice.

The reader change is exactly two lines at `:370-382`: the guard becomes
`not (T.null body) || not (null mAtts)`, and `InboundMessage ms body mCbData []
replyTo` becomes `… mCbData mAtts replyTo`.

### 4.2 The two instance methods

```haskell
instance ChatChannel TelegramChatChannel where
  …
  -- Telegram's getFile takes only a file_id; the reply target is not a
  -- parameter, which is why it is ignored here and consumed by ccSendTo.
  ccFetchAttachment ch _replyTo a = tctGetAttachment (tccTransport ch) (raId a)

  ccSendTo ch target t =
    mapM_ (\chunk -> tctSend (tccTransport ch) target chunk)
          (chunkMessage (tccChunkLimit ch) t)
```

`ccSendTo` must **not** read `tccLastChat`. That field is one global `IORef`
read at send time, and a fetch can take seconds; a sender admitted meanwhile
would receive this message's refusal. Signal's instance already reads the field
that way and #446 added `ccSendTo` for exactly this; Telegram now needs it too,
because an attachment fetch is the first thing on this channel that makes the
window wide enough to hit.

Both are overrides of methods that already exist with defaults
(`Class.hs:199-212`), so no other channel changes.

### 4.3 The refusal must name the right platform

`fetchFailedText` (`Loop.hs:1914`) says

> not delivered: could not retrieve `<name>` **from Signal** (`<reason>`).

Hardcoded. A Telegram user would be told a Signal server refused their photo.
That is not a pre-existing defect — it is one this feature would create by
routing a second platform through a channel-agnostic helper.

Fixed at minimum cost with one defaulted class method, so nothing breaks:

```haskell
-- Class.hs
  -- | The platform's name as it appears in a sentence to a person
  -- ("Signal", "Telegram"). Default: the channel label.
  ccPlatformName :: c -> Text
  ccPlatformName = ccLabel
```

`prepareAttachments` already has `chan` in scope, so it calls
`fetchFailedText (ccPlatformName chan) …` and its signature is unchanged.
Signal overrides `ccPlatformName _ = "Signal"`, so its rendered text is
byte-identical to today — pinned by test 16. Telegram overrides `"Telegram"`.
The mock channel keeps `"mock"`.

### 4.4 The mock seam

`mkMockTelegramChatTransport` keeps its 3-tuple signature (a fetch that fails),
mirroring `mkMockSignalChatTransport`; the 17 existing call sites are untouched.
Added beside it:

```haskell
mkMockTelegramChatTransportWith
  :: [ReceivedMessage]
  -> (Text -> IO (Either Text BS.ByteString))
  -> IO (TelegramChatTransport, IO [Text], IO [(Text, Text)], IO [Text])
                                                       -- ^ file ids fetched
```

The fourth component is what makes "a rejected sender's bytes are never fetched"
an assertion (DoD 2) rather than a claim: the mock records every `file_id` it
was asked for.

Adding `tctGetAttachment` to the record breaks in-tree constructions. There are
three: `mkMockTelegramChatTransport`, `mkRealTelegramChatTransport`, and two
inline constructions in `TelegramAdapterSpec.hs` (`:163`, `:195`). All four get
the field.

### 4.5 What Telegram cannot reach, and what that costs DoD 3

DoD 3 names five refusal paths: **oversized, too many, `getFile` failure,
download failure, upload failure.** Four are reachable from real Telegram
traffic. **"Too many" is not**, and the design will not pretend otherwise:

`message.photo` folds to exactly one attachment (§3.1) and `message.document` is
a single object, so *one Telegram message yields at most two attachments* —
never the default limit of 10. There is no update shape that can produce
eleven.

So the "too many" row is a **shared-loop guarantee** (`prepareAttachments`,
`Loop.hs:1846-1848`), already covered by `LoopSpec`'s 11-attachment test. This
feature's Telegram tests assert the other four through the adapter, and the
plan states in its own words that "too many" is verified at the loop seam and
claimed only as such. Writing a Telegram test that drives the loop with eleven
synthetic attachments would prove the loop refuses eleven and say nothing about
Telegram — a claim written but never executed.

## 5. Tests (TDD order)

Written failing first. **Test 1 is DoD 7 and comes first**: it must fail against
the class default before the instance exists.

**Wiring (DoD 7)**
1. `ccFetchAttachment` on a `TelegramChatChannel` returns the transport's bytes
   and the transport records the `file_id`. Against today's code this returns
   `Left "attachments are not supported on this channel"` — the exact #446
   defect.
2. `ccSendTo` addresses the transport's send to the target it was given, and a
   seeded different last chat does not receive it.

**Parse (DoD 1/4, requirement 5)**
3. A photo with **no** caption yields an `InboundMessage` carrying one
   attachment — the guard no longer swallows it (DoD 1).
4. The same photo **with** a caption yields that caption as `imBody` (DoD 4).
5. A message with no `text`, no `caption` and no media is still dropped.
6. A photo array of four sizes yields **one** attachment, and it is the largest
   by pixel area — not the first and not the last.
7. A `document` yields one attachment with its `file_name` and declared size; a
   `document` with no `file_id` is dropped.
8. A photo whose `file_size` is absent still yields an attachment with
   `raSize = Nothing` (no refusal at parse).

**Transport (DoD 6)**
9. Against a scripted server: `getFile` then download returns the exact bytes,
   and the two request paths carried the token and the `file_path`.
10. `getFile` answering `{"ok":false,"description":"Bad Request: invalid
    file_id"}` yields that description in `Left`.
11. `getFile` answering 2xx with no `file_path` yields `Left "…had no
    file_path"`.
12. A download body over a **small test ceiling** yields `Left` without
    accumulating past it; and a pure assertion pins the production constant at
    20 MiB (§3.2). No 20 MiB body is ever moved in the suite.
13. A download answering 404 yields `Left` naming HTTP 404, and the response
    body is not echoed.

**Token (DoD 5)**
14. With a distinctive token, **every** `Left` from §3.3, plus the refusal text
    the loop renders from it **and** the stderr captured around it, does not
    contain the token. Fails today because there is no download path; will fail
    again if anyone adds `show ex`.

**Loop (DoD 3)**
15. Each **Telegram-reachable** refusal path — oversized, `getFile` failure,
    download failure, upload failure — puts a line in the conversation through
    the adapter; no path is silent (DoD 3, four of its five rows). The fifth,
    "too many", is a loop-seam guarantee Telegram cannot trigger (§4.5) and is
    asserted there, not here.
16. A refusal names **Telegram**, not Signal (DoD 3 + §4.3); the Signal
    equivalent still says "Signal".
17. Happy path: fetch → upload → send, with the attachment id in the `/send`
    body.
18. Two updates sharing a `media_group_id` produce two turns, each with its own
    attachment (§3.4, requirement 9).
19. An attachment-bearing update from a non-allow-listed sender produces no
    inbox entry, no upload, and **no fetch** — the mock's recorded `file_id`
    list is empty (DoD 2).

**DoD 8**: a real bot, a photo from a phone, the agent's reply referring to the
image, and the file present in the session workdir. **Needs the operator.** DoD
7's suite and DoD 8's live check are separate claims; a green suite is not
evidence for DoD 8.

## 6. Files

| File | Change |
|---|---|
| `src-chat-channels/.../Telegram.hs` | parser (`extractText`, `extractAttachments`, `parseMessage`), guard (`:371`), `tctGetAttachment` + real two-step fetch + bounded read + redaction + `logFetchFailure`, mock seam, `ccFetchAttachment`, `ccSendTo`, `ccPlatformName` |
| `src-chat-channels/.../Class.hs` | `ccPlatformName`, defaulted (§4.3) |
| `src-chat-channels/.../Signal.hs` | `ccPlatformName _ = "Signal"` only |
| `src-chat-channels/.../Loop.hs` | `fetchFailedText` takes the platform name; `prepareAttachments` passes `ccPlatformName chan` |
| `test/.../TelegramAdapterSpec.hs` | tests 1–15, 17, 18; the four transport constructions gain the field |
| `test/.../SignalAdapterSpec.hs` | test 16's Signal half |
| `test/.../LoopSpec.hs` | test 16 driven through the mock channel |

No new module, no new `build-depends`, no `seal-harness.cabal` change, no
`test/Main.hs` change — the specs already exist and are already wired. `wai`,
`warp`, `http-client` and `http-types` are already test-suite dependencies.

## 7. The trust argument

The trust argument is #446's and has not changed: this is a remote peer's bytes
reaching the harness's upload store, an allow-listed contact can place files in
an agent's working copy, and a file in the working copy is a content channel into
the model's context. The defences are the same and are all reused: allow-list
before fetch, byte sniffing (`raContentType` and `raFileName` are display data),
content hashing, three size caps, an `UntrustedIO` write into the session
workdir's uploads directory, and the model being told file content is untrusted.

What is **new for this platform** is the credential in the request path. §3.3 is
the whole of that argument, and it is the sharpest constraint in the feature:
the download URL embeds the bot token, so every failure is a fixed category,
every exception is caught rather than rendered, and every outgoing reason goes
through a redaction backstop that turns the token into `[redacted]`. The
requirement that this hold for a log line as well as a refusal is why the log
line carries only a classifier — the same discipline `logSendFailure` (`:587`)
already documents, extended to a second path rather than relaxed.

Residual resource risk: 10 attachments × 20 MiB per message, one at a time
(`prepareAttachments` is sequential), bounded per session by the unsent budget.

## 8. Sequencing, riskiest first

| WU | Work | Gate |
|---|---|---|
| WU1 | Wiring test first (test 1), then `tctGetAttachment` field + mock seam + `ccFetchAttachment` + `ccSendTo` | tests 1–2 |
| WU2 | Parser: `extractText` (caption), `extractAttachments` (photo fold + document), the guard, `InboundMessage` | tests 3–8 |
| WU3 | The real two-step fetch: `getFile`, URL assembly, bounded download, failure categories, redaction, `logFetchFailure` | tests 9–14 |
| WU4 | Refusal texts: `ccPlatformName`, `fetchFailedText`, end-to-end refusal reporting | tests 15–18 |

WU1 is first because it is the one that failed last time, and because WU3's
transport field cannot be exercised through the channel until the instance
exists. WU2 is independent of both and could run in parallel — it touches only
the parse half of `Telegram.hs` — but WU1 and WU2 both edit that file, so
sequencing them is simpler than merging them.

## 9. Pre-existing, out of scope, and not reopened

**Pre-existing, one line each, not fixed here**

- `getUpdates` (`:418`) does `T.pack (show ex)` on a request whose URL contains
  the token, so an `InvalidUrlException` would render it to stderr. That is the
  *receive* path, not the download path, and the requirements' constraint is
  specific to the download path. Not copied into the new code; worth its own
  issue.
- `httpUploadAttachment` (`HttpClient.hs:187`) sends
  `content-type: encodeContentType name` where `name` is the **file name**, not
  the declared type, so the header is always `application/octet-stream`.
  Harmless for images (sniffing decides) and it costs a non-image its real media
  type in `AttachmentRef.mediaType`. From #446.
- `singleLine` (`LastRender.hs:164`) collapses `\n\r\t` and caps at 16, but does
  not drop other control characters, so an ESC in a peer-supplied filename
  survives into `attachmentName`. From #446; `isControl` is imported and used in
  `boundedReason` (`Loop.hs:1925`) but not there.
- `getUpdates` uses `httpLbs`, so the *receive* path has no response-size cap.
  The download path here does (§3.2).
- `dbg ("received: " <> body)` writes bodies to stderr (`Loop.hs:474`). Bodies
  only; an attachment's bytes are never in a body.
- No `DELETE` on attachments, so an orphaned upload is permanent for the process
  lifetime (#446 §7).
- `sccLastSender`/`tccLastChat` still back the *streaming* reply path, so that
  window widens even though channel-authored lines are now targeted (§4.2).
- #407 (`collectBody` unbounded on JSON routes) does not cover the upload route,
  and this feature adds no large JSON body.

**Out of scope, unchanged**: outbound attachments; `animation`, `voice`,
`video`, `video_note`, `sticker`, `contact`, `location`, `poll`; album
assembly; editing or deleting a message's attachments; any frontend change; a
local Bot API server; a `DELETE` route.
