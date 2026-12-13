# Signal inbound attachments — Requirements

**Status:** draft, awaiting operator sign-off.
**Created:** 2026-12-09. Origin: operator report — *"I tried sending a Signal
message to Seal Harness with some photo attachments and they didn't come through."*

## What this is

A person talking to the harness over Signal should be able to send a photo or a
file with their message, and have the agent receive it: the bytes stored in the
session's working copy, the attachment named in the transcript, and an image
handed to the model as an image.

Today they cannot, and the failure has two distinct shapes depending on whether
the photo was sent with a caption.

**A photo with no caption** arrives as `dataMessage.message: null` alongside
`dataMessage.attachments[]`. The reader loop drops any envelope whose body is
empty:

```haskell
-- src-chat-channels/Seal/Channels/Chat/Signal.hs:556
| T.null body -> go initialBackoff
```

So the message is discarded before admission, before the inbox, before the loop,
and no reply is ever sent.

**A photo with a caption** carries the caption in `dataMessage.message`, so the
body is non-empty and the envelope *does* get through — with the caption as its
text and the image silently dropped. The agent receives a turn that responds to
the caption and has no idea an image was ever there. This is the more insidious
of the two: the conversation looks like it worked.

There is no inbound attachment path anywhere in the channel:
`ReceivedMessage` has no attachment field, `parseSignalEnvelope` never looks at
`dataMessage.attachments`, `InboundMessage` carries no attachments, and
`cccSendMessage` takes a `Text` and nothing else.

Everything *downstream* of the channel already exists, is tested, and is
hardened. This work is channel-side plumbing onto existing gateway API.

## Behaviour

1. **A Signal message carrying one or more attachments is delivered.** The
   agent receives a turn for it, whether or not the message has a text body.
   A photo with no caption is a complete message, not a malformed one.
2. **Each attachment is stored in the session's working copy** through the
   existing upload route, so the agent can open it with its own file tools. The
   transcript records an `AttachmentRef` (stored name, size, media type, hash) —
   never the bytes.
3. **An image is given to the model as an image.** The existing classification
   applies unchanged: PNG/JPEG/WebP/GIF, decided by sniffing the bytes, within
   5 MB and 8000 px on a side. An image outside those bounds is stored and
   offered as a plain file; it is not an error.
4. **A non-image is offered to the model as a named file in the working copy**,
   with the existing attachment note. Its content is untrusted input, like tool
   output.
5. **The caption becomes the message text.** When `dataMessage.message` is
   present, that is the text. When it is absent and the first attachment carries
   a `caption` field of its own, that is the text. When neither is present, the
   turn still runs with an empty body. Signal puts a photo's caption in
   `dataMessage.message` and an attachment's caption in the attachment entry;
   both occur, so both are read, and neither is required.
6. **A refusal is reported to the sender.** Whenever an attachment is not
   delivered — too large, too many, download failed, upload refused — the
   channel says so in the conversation. Silence is not an acceptable outcome for
   any path in this feature.
7. **Per-message and per-session limits are the existing ones**: 20 MiB per
   file, 10 attachments per message, 200 MiB of unsent uploads per session,
   with the operator's settings able to lower them. A message over a limit is
   refused as a whole, with a message naming the limit.
8. **The sender allow-list is checked before any attachment is fetched or
   stored.** A non-allow-listed sender's bytes never reach the working copy, and
   the existing rule that admission precedes the reply-target write is preserved.

## What the user sees

- Send a photo from Signal → the agent replies in the conversation, and its
  answer refers to the image it was shown.
- Send a 30 MB video → a reply saying the file is too large and naming the
  20 MB limit. The conversation does not go silent.
- Send an attachment while the download fails → a reply saying it could not be
  retrieved.
- Send from a number that is not on the allow-list → nothing is stored; the
  channel behaves exactly as it does today for a rejected sender.

## Constraints

- **No changes to the gateway, the provider layer, or the frontend.** The upload
  route, `POST /send`'s `attachments` field, the store, the limits, the image
  sniffing, and the provider image path all exist and are used unchanged.
- **The attachment bytes come from signal-cli's documented JSON-RPC method**
  (`getAttachment`, returning `{data: <base64>}`), not from a path on disk.
  Reading signal-cli's data directory is rejected: the path is undocumented, it
  lies outside the workdir, and signal-cli is known to leave zero-byte files
  behind after a failed download with no error reported — silent corruption
  arriving in the model's context is worse than a reported failure.
- **Every read of attachment data is bounded.** A 20 MiB file is ~27 MiB of
  base64 on the same pipe as the JSON-RPC demux; the implementation must impose
  a ceiling rather than trusting the inbound frame, and must not accumulate
  unbounded memory on a hostile or malformed value.
- **The `uploadId` is minted by the harness**, from content — never taken from
  the sender's frame. `mkUploadId` accepts `[A-Za-z0-9_-]{1,64}`.
- **A sender-supplied filename is display data only.** It reaches
  `displayName`/`uploadNameFor` and nothing else; those already clean it. The
  stored name is derived by the existing code.
- **Attachments ride the session resolution that already happens.** The upload
  route needs a session id, so the session must be resolved before the upload;
  this belongs on the existing plain-message path, not beside it.
- Style, error handling, and test requirements are those of CONTRIBUTING.md:
  TDD, exact assertions, `hlint` clean.

## Out of scope

- **Telegram.** The same gap exists there (`Telegram.hs:371`, same empty-body
  guard) and will be a separate, smaller follow-up. The shared
  `ReceivedMessage` type gains the field, so Telegram has somewhere to put it
  later; no Telegram transport work happens here.
- **Attachments in the other direction** — an agent or the harness sending a
  file out over Signal. This is inbound only.
- **Stickers, voice notes, contact cards, and other non-file message types.**
  If such an envelope carries no text and no downloadable attachment, today's
  behaviour stands.
- **Editing or deleting a message's attachments** after it was sent.
- **A Signal-side acknowledgement of receipt** (read receipts).
- Any UI change in the web frontend.

## Done when

1. A unit test drives a Signal envelope containing an attachment and no text
   through the adapter and observes an `InboundMessage` carrying that
   attachment — i.e. the empty-body guard no longer swallows it.
2. A test asserts an attachment-bearing envelope from a non-allow-listed sender
   produces no stored upload and no inbox entry.
3. A test asserts each refusal path (oversized, too many, download failure,
   upload failure) results in a message to the sender rather than silence.
4. A test asserts the caption stands in for absent message text, and that a
   message with neither still produces a turn.
5. The mocked-transport seam carries attachments, so the adapter's behaviour is
   testable without signal-cli; the real transport's `getAttachment` call is
   covered by a transport-level test against the seam.
6. Manual verification against a real `signal-cli` (0.14.7 is installed): send a
   photo from a phone, observe the agent's reply referring to the image, and
   confirm the file is present in the session workdir.
7. `make check` passes; no new warnings.

## Notes for the design phase

- The one genuinely new trust argument: **this is the first time a remote
  peer's bytes reach the harness's upload store.** An allow-listed contact can
  now place files in an agent's working copy, which is a content channel into
  the model's context. That is the feature, but the design should state it
  explicitly, and should state why the existing defences are sufficient:
  sender allow-list before fetch, byte sniffing, hashing, size caps, an
  `UntrustedIO` write, and the model being told the content is untrusted.
- The existing `handleSendTurnWithAttachments` refuses attachments on a slash
  command and refuses duplicates. A Signal message whose body happens to start
  with `/` while carrying a photo is an edge case worth a decision.
- `#407` (cap the request body size on JSON routes) is open and becomes more
  relevant, not less: the channel will now POST up to 20 MiB with the service
  bearer token. Worth checking whether that cap covers the upload route, and
  saying so in the design rather than silently depending on it.
- Ordering: admission → fetch → upload → send. The design should say what
  happens when the upload succeeds and the send then fails, so a retry does not
  duplicate files in the working copy.
