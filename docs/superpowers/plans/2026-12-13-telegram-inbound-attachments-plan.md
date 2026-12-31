# Telegram inbound attachments — implementation plan (rev 3)

**Design**: `docs/superpowers/specs/2026-12-13-telegram-inbound-attachments-design.md` (rev 2)
**Design gate**: `docs/superpowers/specs/2026-12-13-telegram-inbound-attachments-gate-round1.md`
**Plan gate**: `docs/superpowers/plans/2026-12-13-telegram-inbound-attachments-plan-gate-round1.md`
**Requirements** (frozen): `docs/superpowers/requirements/2026-12-13-telegram-inbound-attachments-requirements.md`
**Branch**: `chat-channel/telegram-inbound-attachments`
**Status**: WU-1, WU-2 and WU-3 implemented, TDD, one commit each. DoD 1–7 and 9
have named green tests; **DoD 8 (live bot) is NOT done and needs the operator**.
See the completion notes at the end for what was proved to bite and what was
found wrong along the way.

Execution rule for every work unit: **TDD (failing test first, watched fail)**,
`make check` green, never `--no-verify`, never force-push, stay inside the
declared file scope.

## Changes in rev 3 (plan gate round 2)

| # | Finding | Resolution |
|---|---|---|
| F6 | The test snippets called `dummyTransport` and `attachmentFor`, neither of which exists in `TelegramAdapterSpec.hs` (verified by `grep`). The two tests DoD 7 rests on did not compile | §WU-1 Step 0 adds both helpers verbatim, and says the two inline constructions are replaced by `dummyTransport { … }` |
| F7 | Nothing tested the `animation` ⇒ `document` consequence the design chose, so a later "helpful" skip would be silent | Test 22 added |
| F8 | Test 22's boundary had to be stated or it becomes precedent for animation support | Test 22's scope is written into the plan: delivered as a document, nothing about animation |
| F9 | Round 1's F3 was only half fixed — tests 20/21 sit at the loop seam without saying why that is right | WU-3's DoD states the rationale and names test 14 as the `ChatChannel`-seam guard |
| — | `tgDownloadCapped`'s signature in rev 2 listed three `Text`s while its call passes four | Signature corrected in §WU-1 |

## Changes in rev 2 (plan gate round 1)

| # | Finding | Resolution |
|---|---|---|
| F2 | WU-1 installed a placeholder `tctGetAttachment` returning `Left "…not wired yet"` in the **real** transport — a string that reaches the chat as a refusal. "No shipped state has it" was true only if WU-3 landed | **WU-1 and WU-3 merged.** The fetch is written once, correctly; DoD 7's test exercises the real function. Four units → three |
| F3 | Nothing asserted the fetched bytes reach `cccUploadAttachment` intact. Uploading `BS.empty` after a correct fetch would pass every planned test and store a photo as a plain file | Tests 20–21 added; the happy-path stub records the bytes handed to it |
| F5 | No per-test statement of **which seam** a test enters — the exact gap DoD 7 exists for | Every test carries a **Seam** column |
| F1 | Withdrawn on re-verification: the test as written does discriminate | Recorded in the gate doc, not silently dropped |
| — | `sha256Hex` is not exported from `Loop` (`grep` of the export list: absent), so an assertion on the digest needs an export added | Test 21 avoids it: it asserts the **bytes**, not the digest. No export change |

---

## Work units and ordering

```
WU-1 wiring + real two-step fetch (DoD 7 FIRST) ──┐
                                                   ├──→ WU-3 refusals + e2e ──→ DoD 8 (operator)
WU-2 parser (DoD 1, DoD 4) ───────────────────────┘
```

Three units. `WU-1` first because it is the exact defect #446 shipped.
`WU-2` is independent but edits the same file, so it is sequenced. All units
touch `Telegram.hs`; they run **sequentially, in order, on one branch**.

### Seam discipline (gate F5)

DoD 7 exists because #446's tests all stubbed the **loop** seam and never
touched channel→transport wiring. Every test below therefore names its seam, and
the three that would have caught the shipped bug enter at **`ChatChannel`**:

| Test | Seam | Would have caught #446? |
|---|---|---|
| 1, 2 | `ChatChannel` | **yes** |
| 14 | `ChatChannel` → `tgFetchAttachment` → stderr | **yes** |
| 15, 19 | `ChatChannel` end to end through the adapter | yes for 19 |
| 3–8, 22 | `parseTelegramUpdate` (pure) | no — parser only |
| 9–13 | `tgFetchAttachment` / `tgDownloadCapped` | partially |
| 16–18, 20, 21 | `prepareAttachments` via `LoopSpec`'s mock | no — loop seam |

---

## WU-1 — The wiring and the real fetch, proved failing first (DoD 5, DoD 6, DoD 7)

**Files**: `src-chat-channels/Seal/Channels/Chat/Telegram.hs`,
`test/Seal/Channels/Chat/TelegramAdapterSpec.hs`.

Merged from rev 1's WU-1 and WU-3 per gate finding F2: one commit writes the
fetch correctly, so no user-visible placeholder ever exists.

### Step 0 — the two helpers the tests need, which do not exist yet

Verified by `grep`: `TelegramAdapterSpec.hs` has `dummyMsg` (`:25`) and `mkMsg`
(`:40`), but **no** `dummyTransport` and **no** `attachmentFor` (the latter
exists only in `SignalAdapterSpec.hs:125`). Round 2's F6. Add both first, and
use `dummyTransport { … }` to replace the two inline constructions at `:163`
and `:195` — that is how those sites stop being extra edit targets.

```haskell
-- | A transport with every field stubbed, so a test overrides only the one
-- or two it cares about. Also the replacement for the inline constructions
-- that used to be duplicated in this module.
dummyTransport :: TelegramChatTransport
dummyTransport = TelegramChatTransport
  { tctReceive = pure (Left "inbox empty")
  , tctSend = \_ _ -> pure ()
  , tctSendWithId = \_ _ -> pure (Just "1")
  , tctSendWithIdSilently = \_ _ -> pure (Just "1")
  , tctSendWithKeyboard = \_ _ _ -> pure (Just "1")
  , tctAnswerCallback = \_ -> pure ()
  , tctEditReplyMarkup = \_ _ -> pure ()
  , tctEditMessage = \_ _ _ -> pure True
  , tctGetAttachment = \_ -> pure (Left "no attachment transport in this mock")
  , tctClose = pure ()
  }

-- | A metadata-only attachment with the given id — the shape Telegram's
-- parser produces for a photo: no name, no declared type.
attachmentFor :: Text -> ReceivedAttachment
attachmentFor fid = ReceivedAttachment
  { raId = fid, raFileName = Just "photo.png"
  , raContentType = Nothing, raSize = Nothing, raCaption = Nothing }
```

### Step 1 — the failing test, before any implementation

Write test 1, **run it, watch it fail with
`Left "attachments are not supported on this channel"`**, and record that output
in the commit message. If it passes before the instance exists, the test is
wrong.

```haskell
it "fetches through the transport, not the class default" $ do
  -- PR #446 shipped with sctGetAttachment implemented but no
  -- ccFetchAttachment on the channel, so the class default answered every
  -- fetch and nothing was ever downloaded. DoD 7.
  fetched <- newIORef ([] :: [Text])
  let transport = dummyTransport { tctGetAttachment = \fid ->
                                     modifyIORef' fetched (fid :) >> pure (Right "BYTES") }
  withTelegramChatChannel AllowAll 1000 testBackoff transport $ \ch -> do
    r <- ccFetchAttachment ch "alice-chat" (attachmentFor "fid-1")
    r `shouldBe` Right "BYTES"
    readIORef fetched `shouldReturn` ["fid-1"]
```

**Seam: `ChatChannel`.**

Test 2 — `ccSendTo` must not read the last chat:

```haskell
it "addresses channel-authored lines to the explicit target, not the last chat" $ do
  -- Seed a DIFFERENT last chat first, so an implementation that reads
  -- tccLastChat sends to "alice-chat" and fails the exact-list assertion.
  targets <- newIORef ([] :: [Text])
  let transport = dummyTransport { tctSend = \chat _ -> modifyIORef' targets (chat :) }
  withTelegramChatChannel AllowAll 1000 testBackoff transport $ \ch -> do
    _ <- ccReceive ch
    waitForSeed
    ccSendTo ch "other-chat" "a refusal"
    readIORef targets `shouldReturn` ["other-chat"]   -- exactly one, not the seed
```

**Seam: `ChatChannel`.**

### Step 2 — implementation

- `TelegramChatTransport` gains
  `tctGetAttachment :: Text -> IO (Either Text BS.ByteString)`.
- `mkMockTelegramChatTransport` keeps its 3-tuple signature; the field returns
  `Left "no attachment transport in this mock"` (mirrors `Signal.hs:104`).
- Add `mkMockTelegramChatTransportWith` (design §4.4), returning captured sends,
  edits, **and the recorded `file_id`s**.
- Fix the four constructions: `mkMockTelegramChatTransport` (`:113`),
  `mkRealTelegramChatTransport` (`:170`), and the two inline ones in the spec
  (`:163`, `:195`).
- Instance methods:

```haskell
  -- Telegram's getFile takes only a file_id; the reply target is not a
  -- parameter, which is why it is unused here and consumed by ccSendTo.
  ccFetchAttachment ch _replyTo a = tctGetAttachment (tccTransport ch) (raId a)

  -- A channel-authored line goes to its own message's target. Reading
  -- tccLastChat here is what lets one conversation receive another's
  -- refusal now that a fetch takes seconds (the H5 defect from #446).
  ccSendTo ch target t =
    mapM_ (\chunk -> tctSend (tccTransport ch) target chunk)
          (chunkMessage (tccChunkLimit ch) t)
```

- **The real fetch, written once, correctly.**

```haskell
telegramApiOrigin :: Text
telegramApiOrigin = "https://api.telegram.org"
-- telegramApiBase = telegramApiOrigin <> "/bot"  (existing call sites unchanged)

-- | Telegram's own bot-download limit.
tgDownloadCeiling :: Int
tgDownloadCeiling = 20 * 1024 * 1024

-- | The two-step fetch. `origin` is a parameter so a test can point it at
-- 127.0.0.1; production passes 'telegramApiOrigin'.
tgFetchAttachment :: Manager -> Text -> Text -> Text -> IO (Either Text BS.ByteString)
tgFetchAttachment mgr origin token fid =
  tgGetFilePath mgr origin token fid >>= \case
    Left e  -> pure (Left e)
    Right fp -> tgDownloadCapped tgDownloadCeiling mgr origin token fp
```

- `tgGetFilePath`: `GET <origin>/bot<token>/getFile?file_id=<urlEncoded fid>`
  (`urlEncode True`, already imported at `HttpClient.hs:65`). Non-2xx ⇒
  `Left ("Telegram getFile failed: " <> telegramErrorText code body)` — reusing
  `telegramErrorText` (`:600`), which prefers Telegram's `description`
  (`:606-610`) and falls back to `HTTP <code>`. 2xx with no `file_path` ⇒
  `Left "Telegram getFile failed: the response had no file_path"`. Declared
  `file_size` over the ceiling ⇒ `Left` naming the 20 MB bot-download limit,
  **before** downloading.
- `buildFilePathSegments`: `T.splitOn "/"` → reject any empty / `.` / `..`
  segment ⇒ `Left "…unusable file_path"`; `urlEncode True` each; rejoin with
  `/`. A `?` or `#` in a segment must not truncate the path.
- `tgDownloadCapped`'s exact signature (rev 2 listed three `Text`s and called
  it with four — round 2's non-blocking finding):

  ```haskell
  tgDownloadCapped :: Int -> Manager -> Text -> Text -> Text -> IO (Either Text BS.ByteString)
  --                  ^ceiling  ^mgr   ^origin ^token ^file_path
  ```

- `tgDownloadCapped ceiling`: `withResponse` + `brReadSome 65536` loop,
  returning `Left` as soon as the total exceeds `ceiling` — the
  `OllamaReadinessProbe.readCapped` shape (`:285`). `Content-Length` never
  consulted. `responseTimeoutMicro` set.
- **Exception discipline (design §3.3, design-gate finding R1-4).** Every
  `try` result pattern-matched **by constructor**, never shown:

  ```haskell
  classify :: HttpException -> Text
  classify = \case
    InvalidUrlException _ _ -> "request error"
    HttpExceptionRequest _ content -> case content of
      ResponseTimeout        -> "request timed out"
      ConnectionFailure _    -> "network error"
      ConnectionClosed       -> "network error"
      NoResponseDataReceived -> "network error"
      _                      -> "request error"
  ```

  Mirrors `AccessCheck.classifyHttpException` (`:315-327`). Verified in
  http-client 0.7.19: `Show Request` renders `path` (`Types.hs:670`), which for
  this request *is* the token; `InvalidUrlException` carries the raw URL
  (`Request.hs:141`). **No `show` of any exception on this path.**
- `redactToken :: Text -> Text -> Text` — replace every occurrence of the token
  with `[redacted]`, applied to **every** `Left` before it leaves
  `tgFetchAttachment`. The backstop.
- `logFetchFailure :: Text -> IO ()` — `[telegram] attachment fetch failed:
  <classifier>`, category only, mirroring `logSendFailure` (`:587`).
- `mkRealTelegramChatTransport`: `tctGetAttachment = tgFetchAttachment mgr
  telegramApiOrigin token`.

### Step 3 — transport tests (design §5, tests 9–14)

| # | Test | Seam | Fails today because |
|---|---|---|---|
| 9 | scripted server: `getFile` then download returns exact bytes; both paths carried the token and the encoded `file_path` | `tgFetchAttachment` | no such function |
| 10 | `getFile` → `{"ok":false,"description":"Bad Request: invalid file_id"}` ⇒ that description | `tgFetchAttachment` | — |
| 11 | `getFile` → 2xx, no `file_path` ⇒ `Left "…had no file_path"` | `tgFetchAttachment` | — |
| 12 | download over a **small passed-in ceiling** ⇒ `Left`, no accumulation past it; plus a pure assertion `tgDownloadCeiling == 20 * 1024 * 1024`. **No 20 MiB body is ever moved** | `tgDownloadCapped` | — |
| 13 | download 404 ⇒ `Left` naming HTTP 404, body not echoed | `tgFetchAttachment` | — |
| 14 | **DoD 5**: with a distinctive token, every `Left` from design §3.3, **plus** the refusal `fetchFailedText` renders from it, **plus** stderr captured around the call, contains no occurrence of the token | `ChatChannel` → `tgFetchAttachment` → stderr | no download path |

### DoD

- [ ] Test 1 written and **observed failing** with the class default; output in
      the commit message.
- [ ] Test 2 written and observed failing.
- [ ] Tests 1, 2, 9–14 pass.
- [ ] `mkMockTelegramChatTransport`'s 3-tuple unchanged — all 17 call sites
      untouched.
- [ ] `grep -n "show ex\|T.pack (show" Telegram.hs` shows only the pre-existing
      `getUpdates` line (`:418`), untouched.
- [ ] Test 14 proved to bite: temporarily add one `show`, watch it fail, remove.
      Record that in the commit message.
- [ ] Suite stays sub-second for these specs.

**Verify**: `make test`, `make lint`.

---

## WU-2 — The parser and the guard (DoD 1, DoD 4, requirement 5)

**Files**: `src-chat-channels/Seal/Channels/Chat/Telegram.hs`,
`test/Seal/Channels/Chat/TelegramAdapterSpec.hs`.

| # | Test | Seam | Fails today because |
|---|---|---|---|
| 3 | photo, **no** caption ⇒ one attachment in the `InboundMessage` | `ChatChannel` (`ccReceive`) | guard `:371` drops it ⇒ `Nothing` |
| 4 | photo **with** caption ⇒ `imBody` is the caption | `ChatChannel` (`ccReceive`) | same guard; `extractText` reads only `text` |
| 5 | no `text`, no `caption`, no media ⇒ still dropped | `ChatChannel` | passes today (regression guard) |
| 6 | four-size photo array ⇒ **one** attachment, largest by `width × height`, not first and not last | `parseTelegramUpdate` | `rmAttachments = []` |
| 7 | `document` ⇒ one attachment with `file_name` and `file_size`; no `file_id` ⇒ dropped | `parseTelegramUpdate` | same |
| 8 | photo with `file_size` absent ⇒ `raSize = Nothing`, still delivered | `parseTelegramUpdate` | same |
| 22 | an update carrying **both** `animation` and `document` yields one attachment, from the document's `file_id` | `parseTelegramUpdate` | same |

**Test 22's boundary is part of the test (round 2's F7/F8).** Telegram documents
that setting `animation` also sets `document`; design §3.1 records that such an
update is handled as a plain document and lands as `KindFile` after sniffing.
Test 22 asserts only *that the attachment is delivered* — nothing about
animation, its classification, its storage or its rendering, all of which the
baseline puts out of scope. Its comment says so, so this test cannot later be
cited as precedent for animation support.

### Implementation

- `extractText` (`:553`): `caption` first, then `text`, else `""` — requirement
  5's own precedence (design §3.1; the fields are mutually exclusive, so a text
  message is byte-identical to today).
- `extractAttachments :: A.Object -> [ReceivedAttachment]`:
  - `photoSize`: `V.foldl'` over `message.photo`, keeping the largest by
    `width × height`, tie-broken by larger `file_size`, then first-seen. Folded,
    not materialised (design §3.1 on why no `maxParsedAttachments` analog).
  - `documentSize`: one entry from `message.document` when `file_id` is present.
  - For a photo, `raFileName` and `raContentType` are `Nothing` (the API
    supplies neither) and `raCaption` is `Nothing` (the caption is the body).
- `parseMessage` (`:479-496`): `rmAttachments = extractAttachments mo`.
- Guard (`:371`): `| not (T.null body) || not (null mAtts) ->`.
- `InboundMessage` construction (`:382`): pass `mAtts`, not `[]`.
- Leave `parseCallbackQuery`'s `rmAttachments = []` (`:529`) — a
  `callback_query` carries no media (design §3.1, design-gate finding 12).

### DoD

- [ ] Tests 3–8 and 22 pass; 3 and 4 both observed failing first.
- [ ] Existing adapter tests (label, chunking, allow-list, retries) unchanged and
      green — a text message is byte-identical.
- [ ] `hlint` clean on the fold.
- [ ] Test 22 passes, and its comment records that it asserts delivery only —
      no animation classification, storage or rendering (round 2's F7/F8).

**Verify**: `make test`, `make lint`.

---

## WU-3 — Refusals name the right platform, end to end (DoD 2, DoD 3)

**Files**: `src-chat-channels/Seal/Channels/Chat/Class.hs`, `Signal.hs`,
`Loop.hs`, `test/.../SignalAdapterSpec.hs`, `test/.../LoopSpec.hs`,
`test/.../TelegramAdapterSpec.hs`.

| # | Test | Seam |
|---|---|---|
| 15 | each **Telegram-reachable** refusal (oversized, `getFile` failure, download failure, upload failure) puts a line in the conversation | `ChatChannel` end to end |
| 16 | a refusal names **Telegram**; the Signal path still says **Signal**, exact string | `prepareAttachments` (both channels) |
| 17 | happy path: fetch → upload → send, attachment id in the `/send` body | `prepareAttachments` |
| 18 | two updates sharing a `media_group_id` ⇒ two turns, one attachment each | `ChatChannel` |
| 19 | non-allow-listed sender ⇒ no inbox entry, no upload, **no fetch** | `ChatChannel` (+ recorded `file_id`s) |
| 20 | the bytes handed to `cccUploadAttachment` **equal** the bytes the transport returned, and are non-empty | `prepareAttachments` |
| 21 | the same, with real PNG header bytes ⇒ still the same bytes uploaded (classification happens gateway-side from them) | `prepareAttachments` |

### Implementation

- `Class.hs`: `ccPlatformName :: c -> Text`, defaulted to `ccLabel`.
- `Signal.hs`: `ccPlatformName _ = "Signal"`.
- `Telegram.hs`: `ccPlatformName _ = "Telegram"`.
- `Loop.hs`: `fetchFailedText :: Text -> Text -> Text -> Text` (platform, name,
  reason); `prepareAttachments` passes `ccPlatformName chan`. It already has
  `chan` in scope (`:1840`), so the signature is unchanged.
- `LoopSpec`'s `MockChan` keeps the default (`"mock"`), so its existing
  `T.isInfixOf "could not retrieve"` assertion (`:662`) still holds — **check
  it rather than assume**.

### Why tests 20/21 sit at the loop seam (round 2's F9)

Round 1 asked that the fetched bytes be proved to reach the upload. Tests 20/21
do that inside `prepareAttachments`, which is not where the fetch lives — so the
seam needs justifying rather than assuming.

It is the right seam because the property under test there is **forwarding**:
`prepareAttachments` receives `bytes` and must hand exactly `bytes` to
`cccUploadAttachment`, with no truncation, no substitution and no empty string.
That code is channel-agnostic (`Loop.hs:1881-1886`), so a loop-seam test proves
it for Telegram and Signal alike. What the loop seam **cannot** prove is that
the fetch produced the right bytes in the first place — that is test 14's job,
at the `ChatChannel` seam. The two together close the path.

### DoD

- [ ] Tests 15–22 pass.
- [ ] Signal's refusal text byte-identical to before (exact-string assertion).
- [ ] Tests 20/21 fail if `prepareAttachments` uploads `BS.empty` — prove it
      once by making that change, watching the failure, reverting.
- [ ] **DoD 3 honesty**: "too many" is asserted at the loop seam
      (`LoopSpec`'s 11-attachment test, already green) and is **not** claimed as
      reachable Telegram behaviour (design §4.5). The PR says so.

**Verify**: `make test`, `make lint`.

---

## Final gates (after WU-3)

- [ ] `make check` — build (`-Werror`), Haskell suite, `hlint` → `No hints`,
      frontend suite, agent-copy drift.
- [ ] `git diff --name-only main..HEAD` ⊆ design §6's file list. **Expected
      exactly**: `Telegram.hs`, `Class.hs`, `Signal.hs`, `Loop.hs`,
      `TelegramAdapterSpec.hs`, `SignalAdapterSpec.hs`, `LoopSpec.hs`, plus the
      five docs (requirements, design, two gate rounds, plan). Anything else is
      out of scope.
- [ ] No new warning in the build log.
- [ ] DoD 1–7 and 9 each mapped to a named green test; DoD 7 to the recorded
      failing-then-passing output.
- [ ] **DoD 8 is not claimed.** Needs the operator and a real bot. The PR's
      *How this was verified* says so in one line.
- [ ] Self-reflection, then open the PR.

## Risk register

| Risk | Mitigation |
|---|---|
| The four transport constructions break silently | WU-1 fixes all four in the same commit as the field |
| Someone reintroduces `show ex` | Test 14 is the regression; its comment names the http-client mechanism |
| A correct fetch uploads `BS.empty` | Tests 20/21, proved to bite |
| A test passes at the wrong seam | The Seam column, and tests 1/2/14 at `ChatChannel` |
| "Too many" claimed as Telegram behaviour | Design §4.5, this plan, and the PR's verification line |
| Building the suite dominates the loop | `cabal build test:tests` once (~4 min cold), incremental per unit |
| A test passes for the wrong reason | Each new test states in a comment what it would take to pass trivially, and is proved to fail once before the change |

---

## Completion notes (implementation, 2026-12-13)

`make check` green: build `-Werror`, 6529 Haskell examples 0 failures, `hlint`
`No hints`, frontend 1432 tests, agent-copy drift unchanged. Scope is exactly
the file list in design §6 plus the docs.

### DoD → test

| DoD | Proved by | Bites? |
|---|---|---|
| 1 caption-less photo delivered | `TelegramAdapterSpec` "delivers a caption-less photo instead of dropping it" | **yes** — reverting the guard fails it with "an attachment-bearing message must be delivered" |
| 2 no fetch for a rejected sender | "does not fetch an attachment from a non-allow-listed sender" (empty recorded `file_id` list) | structurally — the fetch is downstream of admission |
| 3 refusals not silent | LoopSpec's existing refusal tests + the platform-name test + the transport failure tests | yes for the fetch paths |
| 4 caption stands in for text | "reads the caption as the body" | yes |
| 5 token never appears | `TelegramFetchSpec`'s two DoD 5 tests | **yes** — adding `T.pack (show ex)` + dropping redaction fails it; restoring passes |
| 6 transport covered against the seam and a scripted server | `TelegramFetchSpec`, 9 examples against a real socket | yes |
| 7 a test fails against the class default | `TelegramAdapterSpec`'s two wiring tests | **yes** — recorded: `Right "BYTES"` vs `Left "attachments are not supported on this channel"`, and `["other-chat"]` vs `["alice-chat"]` |
| 8 manual verification with a real bot | **not done** | needs the operator |
| 9 `make check` | see above | yes |

`hands the FETCHED bytes to the upload` was also proved to bite (forwarding
`BS.empty` makes it fail), which is what makes requirements 3 and 4 reachable
from this feature at all.

### Things found while implementing

1. **`tgDownloadCapped` returned `Right` for a body over the cap.** The reader
   stops one chunk past the ceiling so the excess is provable; the refusal
   belongs in the caller and was missing. Fixed, and the refusal now names the
   limit that applied (`capText`), so a lowered setting reads correctly.
2. **Two of my own tests were wrong**, and are corrected rather than deleted.
   "still drops a message with no text…" asserted the PARSER rejects an empty
   message — which it correctly does not; the reader guard is what drops it.
   That is now asserted at the reader seam where the decision happens. Similarly
   "drops a document with no file_id" asserted a parse failure when the real
   behaviour is a successful parse carrying nothing.
3. **`makeMockTelegramChatTransport`'s inline constructions** became
   `dummyTransport { … }`, so the record's field list is written once in the
   spec — the next field addition is one edit, not five.
4. **`withServer` in the fetch spec kills its thread rather than joining it.**
   A refusal path that correctly never downloads makes fewer requests than were
   scripted; joining would block in `accept` and hang the suite. Found by
   hanging the suite.
5. **Chunked-response test framing**: chunk sizes are hexadecimal, and a reply
   must not carry `Content-Length` alongside `Transfer-Encoding`. Both mistakes
   were made and are now comments in the spec.

### Not done, by design

- **DoD 8.** No bot token on this machine, and the requirements make it the
  operator's step. The PR's *How this was verified* says so in one line; DoD 7's
  suite and DoD 8's live check are separate claims.
- **DoD 3's "too many" row** is asserted at the loop seam and is not claimed as
  reachable Telegram behaviour (design §4.5): one update yields at most two
  attachments, so no real message can reach the per-message limit.
- The pre-existing items in design §9 (`getUpdates`'s `show ex`, the upload
  Content-Type header, `singleLine`'s control characters) are noted, not fixed.
