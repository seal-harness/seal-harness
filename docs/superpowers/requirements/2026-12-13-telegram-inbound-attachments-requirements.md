# Telegram inbound attachments — Requirements

**Status:** draft, awaiting operator sign-off.
**Created:** 2026-12-13. Origin: operator report — *"I tried the same image/attachment
test with Telegram and it's not working there either."*

Informed by the just-merged Signal implementation
(`docs/superpowers/requirements/2026-12-09-signal-inbound-attachments-requirements.md`,
PR #446), including the defect that a live test found there.

## What this is

A person talking to the harness over Telegram should be able to send a photo or a
file with their message, and have the agent receive it: the bytes stored in the
session's working copy, the attachment named in the transcript, and an image
handed to the model as an image.

Today they cannot.

**A photo with no caption** arrives with no `text` field. The reader loop drops any
envelope whose body is empty:

```haskell
-- src-chat-channels/Seal/Channels/Chat/Telegram.hs:371
| not (T.null body) -> do
...
| otherwise -> go initialBackoff
```

So the message is discarded before admission, before the inbox, before the loop,
and no reply is ever sent.

**A photo with a caption** carries the caption in `message.caption`, but
`extractText` (`Telegram.hs:556`) reads only `text`, so the body is empty and the
message is **still dropped** — worse than Signal's with-caption case, where the
caption at least got through.

There is no inbound attachment path: `parseTelegramUpdate` hardcodes
`rmAttachments = []` (`Telegram.hs:495`), and `TelegramChatTransport` has no
`getFile`/download member.

Everything *downstream* of the channel already exists, is tested, and is
hardened — the same upload route, store, limits, sniffing and provider image path
the Signal work uses. This is channel-side plumbing, plus one genuinely new
transport shape (§3.2).

## What the Signal work already settled, and what is different here

The shared types, the loop, the upload path, the refusal texts, the dedupe and
the error-reporting fixes all landed in PR #446 and are **reused unchanged**.
Three things genuinely differ.

| | Signal | Telegram |
|---|---|---|
| Fetch | one JSON-RPC call returns the bytes | **two calls**: `getFile` returns a `file_path`, then an HTTPS GET downloads it |
| Platform size limit | 200 MiB store ceiling, frame-limited to ~24 MB | **20 MiB, enforced by Telegram**, not by us |
| Caption field | `message.message`, else the attachment's `caption` | `message.caption` — a *separate top-level field*, not `text` |

## Behaviour

1. **A Telegram message carrying one or more attachments is delivered.** The
   agent receives a turn for it, whether or not the message has a caption. A
   photo with no caption is a complete message, not a malformed one.
2. **Each attachment is stored in the session's working copy** through the
   existing upload route. The transcript records an `AttachmentRef` (stored name,
   size, media type, hash) — never the bytes.
3. **An image is given to the model as an image.** The existing classification
   applies unchanged: PNG/JPEG/WebP/GIF, decided by sniffing the bytes, within
   5 MB and 8000 px on a side. An image outside those bounds is stored and
   offered as a plain file; it is not an error.
4. **A non-image is offered to the model as a named file in the working copy**,
   with the existing attachment note. Its content is untrusted input.
5. **The caption becomes the message text.** `message.caption` when present;
   otherwise `message.text`; otherwise empty. A message with neither but with an
   attachment still produces a turn.
6. **A refusal is reported to the sender.** Whenever an attachment is not
   delivered — too large, too many, download failed, upload refused — the
   channel says so in the conversation. Silence is not an acceptable outcome for
   any path.
7. **Limits.** 20 MiB per file (Telegram's own limit), 10 attachments per
   message, 200 MiB of unsent uploads per session, with the operator's settings
   able to lower them. A message over a limit is refused as a whole, with a
   message naming the limit.
8. **The sender allow-list is checked before any attachment is fetched or
   stored.** A non-allow-listed sender's bytes never reach the working copy, and
   the existing rule that admission precedes the reply-target write is preserved.
9. **An album is delivered as its parts, each with its own turn.** Telegram
   splits an album ("media group") into one update per item, sharing a
   `media_group_id`. Each item becomes a message. **Do not** wait for, batch or
   reassemble them; see §6 for why, and for what the sender sees.

## What the user sees

- Send a photo from Telegram → the agent replies in the conversation, and its
  answer refers to the image it was shown.
- Send a 30 MB video → a reply saying the file is too large and naming the
  Telegram 20 MB limit. The conversation does not go silent.
- Send an attachment while the download fails → a reply saying it could not be
  retrieved, **and why**, when Telegram reported a reason.
- Send from an account that is not on the allow-list → nothing is stored; the
  channel behaves exactly as it does today for a rejected sender.
- Send an album of three photos → three turns, each seeing one photo (§6).

## Constraints

- **No changes to the gateway, the provider layer, or the frontend.** The upload
  route, `POST /send`'s `attachments` field, the store, the limits, the image
  sniffing, and the provider image path all exist and are used unchanged.
- **The download URL contains the bot token.** `https://api.telegram.org/file/bot<token>/<file_path>`
  (`getFile` documentation, verified 2026-12-13). This is the sharpest constraint
  in the feature: the token must never reach a log line, an exception message, a
  refusal text, the transcript, or the model. The existing code already treats
  this as a hazard — `logSendFailure` carries only a fixed classifier, and its
  comment says exception text renders the token. **This feature must not undo
  that.** Concretely: no `show ex`, no `T.pack (show e)` and no raw URL on the
  download path; failures are reported as fixed categories plus Telegram's own
  `description` (which does not contain the token).
- **`getFile` returns a `file_path` that expires.** The documentation guarantees
  the download link for "at least 1 hour". Fetch immediately after `getFile`;
  never cache a path across a turn.
- **Every read of attachment data is bounded**, and the ceiling is Telegram's
  own: **20 MiB**. Unlike Signal there is no base64 inflation (the download is
  raw bytes), so the existing 32 MiB `Seal.Channels.Chat.Frame.maxFrameBytes`
  covers it — but the download must still enforce a ceiling of its own rather
  than trusting `Content-Length` or the platform.
- **The `uploadId` is minted by the harness**, from content — never taken from
  the sender's frame. Reuse `sha256Hex` and the loop's existing dedupe.
- **A sender-supplied filename is display data only.** Telegram's `file_name` is
  often absent and `getFile` "may not preserve the original file name and MIME
  type" (documented); a missing name is normal, not a failure.
- Style, error handling, and test requirements are those of CONTRIBUTING.md:
  TDD, exact assertions, `hlint` clean.

## Out of scope

- **`message.animation`, `voice`, `video`, `video_note`, `sticker`, `contact`,
  `location`, `poll`** and the rest of the media taxonomy. This is **photos and
  documents** — the two that carry a `file_id` a bot can download and that people
  send as "a file". A voice note is not an attachment in that sense (§7).
- **Attachments in the other direction** — the harness sending a file out over
  Telegram.
- **Assembling albums.** Each item is its own turn (§6).
- **Editing or deleting a message's attachments** after it was sent.
- **Any UI change in the web frontend.**
- **A local Bot API server.** Its 2 GB upload and unlimited download limits are
  a deployment option a future change could use; nothing here depends on it.

## Done when

1. A unit test drives a Telegram update containing a photo and no text through
   the adapter and observes an `InboundMessage` carrying that attachment — i.e.
   the empty-body guard no longer swallows it.
2. A test asserts an attachment-bearing update from a non-allow-listed sender
   produces no stored upload, no inbox entry, and **no `getFile` call**.
3. A test asserts each refusal path (oversized, too many, `getFile` failure,
   download failure, upload failure) results in a message to the sender rather
   than silence.
4. A test asserts the caption stands in for absent text, and that a message with
   neither caption nor text still produces a turn.
5. **A test asserts the bot token never appears** in a refusal text or a log
   line on the download path. This is the DoD item specific to this platform.
6. The mocked-transport seam carries attachments, so the adapter's behaviour is
   testable without Telegram; the real transport's `getFile` + download calls
   are covered by transport-level tests against the seam and a scripted HTTP
   server.
7. **A test fails against the class default.** The Signal work shipped a bug
   where the channel never overrode `ccFetchAttachment`, so the class default
   answered every fetch and nothing was downloaded. Its tests all stubbed the
   loop seam and so never touched the channel→transport wiring. Telegram needs a
   wiring test that would have caught that, written before the instance exists.
8. Manual verification against a real bot: send a photo from a phone, observe
   the agent's reply referring to the image, and confirm the file is present in
   the session workdir.
9. `make check` passes; no new warnings.

## Notes for the design phase

- **The wiring defect from Signal is the most important lesson.** PR #446 merged
  with `sctGetAttachment` implemented on the transport but no
  `ccFetchAttachment` on `SignalChatChannel`; every fetch answered "attachments
  are not supported on this channel". DoD 7 exists because of it. The design
  should say, in one place, exactly which instance methods Telegram must
  override — `ccFetchAttachment` and `ccSendTo` — and the plan should put that
  wiring test first, not last.
- **Two calls, two failure modes.** `getFile` can fail (bad `file_id`, file too
  big for the bot to download, expired) and the download can fail (link expired,
  network, truncated response). They need distinct refusal texts, because a
  sender who is told "could not retrieve" cannot tell whether to resend.
- **`getFile`'s 20 MB is a bot-download limit, not the store's.** A 25 MB
  document is refused by Telegram before we see it. Our own 20 MiB default
  happens to coincide; do not assume the two are the same number — the operator
  may lower ours, and Telegram's is not configurable.
- **Photos arrive as an array of sizes, not one file.** `message.photo` is
  `Array of PhotoSize` (verified against the Bot API docs) — typically the same
  image at four resolutions. The design must pick one explicitly (the largest by
  pixel area is the obvious rule) rather than taking the first or last, and say
  why. Sending every size would put the same image in the model's context four
  times.
- **`file_size` may be absent.** `PhotoSize.file_size` is optional in the API.
  The declared-size pre-check must handle absence by fetching and checking the
  real length, not by refusing.
- **`media_group_id` and the reply target.** Each album item is a separate
  update with the same chat id, so the per-message reply target mechanism
  (`imReplyTo`, added in #446) works unchanged. The design should confirm this
  rather than assume it, because #446's target was per-message for exactly this
  reason.
- **Reuse over invention.** `prepareAttachments`, `AttachmentLimitsWire`,
  `httpUploadAttachment`, `sendBodyJsonWithAttachments`, `sha256Hex`, the dedupe,
  the `ccSendTo` addressing, and the non-plain-route notice all exist and were
  reviewed in #446. The only genuinely new code should be: the two-call
  transport, the parser, and the `ccFetchAttachment` instance.
- **A note on how #446 failed in practice.** It merged with the live photo path
  unverified (no Signal account on the build machine), the DoD item for it
  marked unverified, and the wiring bug found only by the operator's manual
  test. That is the process this document is trying to improve: DoD 7 and DoD 8
  are deliberately separate, because a passing suite and a working feature were
  not the same claim last time.
