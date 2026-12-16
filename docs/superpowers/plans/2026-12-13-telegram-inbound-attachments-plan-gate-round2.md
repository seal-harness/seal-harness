# Telegram inbound attachments — Plan Review Gate, round 2

**Plan under review**: `docs/superpowers/plans/2026-12-13-telegram-inbound-attachments-plan.md` (**rev 2**)
**Design**: `…-design.md` (rev 2) · **Requirements**: frozen.
**Round 1**: `…-plan-gate-round1.md` (3 blocking, 1 withdrawn)

Per the gate's own rule, all three reviewers re-run on the revised plan as
**fresh** instances with no knowledge of round 1's findings. As recorded in the
design gate doc, that was not possible in this session (leaf agent, no external
reviewers), so this is again a single-agent pass with every claim re-verified
against source, and the verdicts are self-verdicts.

## Round 1's findings — verified as actually fixed

| # | Fixed? | Evidence |
|---|---|---|
| F2 (placeholder fetch) | **yes** | rev 2 has one `tgFetchAttachment` written correctly; no `"not wired yet"` string appears in the plan (`grep`) |
| F3 (bytes not asserted) | **partly** — tests 20/21 added, but see F9 | rev 2 §WU-3 tests 20–21 |
| F5 (no seam column) | **yes** | every test table has a Seam column; the "would have caught #446" column is a stronger form |

---

## Reviewer 1 — Feasibility: **FAIL**

| Claim in rev 2 | Verified | Verdict |
|---|---|---|
| `urlEncode` imported in the package | `HttpClient.hs:65` | PASS |
| `telegramErrorText` at `:600`, `description` at `:606-610` | confirmed | PASS |
| `readCapped` shape at `OllamaReadinessProbe.hs:285` | confirmed | PASS |
| `classifyHttpException` precedent at `AccessCheck.hs:315-327` | confirmed | PASS |
| `prepareAttachments` has `chan` in scope (`:1840`) | confirmed | PASS |
| 17 call sites of the 3-tuple mock | confirmed | PASS |
| `sha256Hex` not exported, so test 21 avoids it | confirmed absent from `Loop`'s export list | PASS |
| `LoopSpec`'s `"could not retrieve"` assertion at `:662` | confirmed | PASS |

### BLOCKING: F6 — the plan's test snippets call two helpers that do not exist

Tests 1 and 2 in rev 2 are written as

```haskell
let transport = dummyTransport { tctGetAttachment = … }
…
r <- ccFetchAttachment ch "alice-chat" (attachmentFor "fid-1")
```

`grep` over `TelegramAdapterSpec.hs`:

- `dummyTransport` — **not defined**. The spec has `dummyMsg` (`:25`) and
  `mkMsg` (`:40`); there is no `dummyTransport`.
- `attachmentFor` — **not defined in this module**. It exists only in
  `SignalAdapterSpec.hs:125`.

So the two tests that the entire DoD 7 argument rests on do not compile as
written. That is the same class of defect the gate found in rev 1 (a claim that
reads executable and is not), one level down.

**Fix**: the plan must say that WU-1 **adds** both helpers to
`TelegramAdapterSpec.hs`:

```haskell
-- | A transport with every field stubbed; a test overrides the one or two
-- it cares about.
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

-- | A metadata-only attachment with the given id.
attachmentFor :: Text -> ReceivedAttachment
attachmentFor fid = ReceivedAttachment
  { raId = fid, raFileName = Just "photo.png"
  , raContentType = Nothing, raSize = Nothing, raCaption = Nothing }
```

and that adding `dummyTransport` lets the two inline constructions at `:163`
and `:195` be replaced by `dummyTransport { … }`, which is how the fourth and
fifth construction sites disappear.

**FAIL** until the plan names them.

### Second finding (WARNING)

`tgDownloadCapped`'s signature in rev 2 is
`Int -> Manager -> Text -> Text -> Text -> …` with the origin and token but no
`file_path`, while `tgFetchAttachment` calls it with
`tgDownloadCapped tgDownloadCeiling mgr origin token fp` — five arguments after
the ceiling, but the type shows three `Text`s. Either the type is short one
`Text` or the call is. **Fix the signature in WU-1's text.** Non-blocking only
because it is a typo, not a design error — but a plan is the thing an
implementer follows.

---

## Reviewer 2 — Completeness: **FAIL**

Requirement → plan mapping re-checked independently of round 1:

| Req | Covered by | Verdict |
|---|---|---|
| 1 with or without caption | WU-2 tests 3, 4 | covered |
| 2 `AttachmentRef`, never the bytes | reused; test 17 | covered |
| 3 image reaches the model as an image | reused `classifyUpload` + tests 20/21 | **covered now** (round 1's F3) |
| 4 non-image is a named file | reused `attachmentNote` + test 21 | covered |
| 5 caption is the text | WU-2 tests 3, 4, 5 | covered |
| 6 every refusal reported | WU-3 test 15 | covered |
| 7 limits | count (unreachable, §4.5); size/budget gateway | covered with honesty note |
| 8 allow-list before fetch | WU-3 test 19 | covered |
| 9 album is its parts | WU-3 test 18 | covered |

### BLOCKING: F7 — nothing covers `message.animation` setting `message.document`

Design §3.1 states that `animation` also populates `document` (documented by
Telegram for backward compatibility), so an animated GIF arrives as a document
and lands as `KindFile`. The design records that as accepted. **No test
asserts it**, so an implementer who later adds an `animation` branch — or who
"helpfully" skips documents that also carry `animation` — breaks it silently.

This is in scope because it is a consequence of a parse rule the design chose,
not a hypothetical: the requirement's *Out of scope* excludes `animation` as a
*handled media type*, and the design's answer is "it falls out as a document".
That answer needs one assertion.

**Fix**: add **test 22** — an update carrying both `animation` and `document`
yields one `KindFile`-bound attachment (assert the attachment exists and its id
is the document's `file_id`; the kind is decided gateway-side from the bytes, so
assert the attachment is delivered, not its classification). Seam:
`parseTelegramUpdate`.

### Second finding (WARNING)

No test drives "declared `file_size` absent **and** the real body exceeds the
ceiling". Test 12 covers the mechanism with an explicit ceiling; design §3.2
says the streamed cap is authoritative when the declared size is absent. One
extra assertion inside test 12 would close it. **WARNING.**

---

## Reviewer 3 — Scope & Alignment: **FAIL**

Measured against the frozen baseline.

| rev 2 item | Authority | Verdict |
|---|---|---|
| Merging WU-1 and WU-3 | internal restructure, no behaviour change | correct, not scope |
| `ccPlatformName` | not in baseline; needed because "from Signal" on a Telegram refusal fails req 6 in substance | in scope, alternative recorded |
| Test 20/21 (bytes to upload) | req 3 + 4 | in scope |
| Test 22 (animation⇒document) | design §3.1's own consequence | **see F8** |
| No `media_group_id` handling | behaviour 9 | correct |
| No other media types | §Out of scope | correct |
| No gateway/frontend change | constraints | correct |

### BLOCKING: F8 — test 22 would be scope creep under a literal reading, and must be justified not assumed

Reviewer 2 asks for a test. Reviewer 3 must check it is not new scope. It is
not — *provided* the test asserts only what the design already decided: that a
message carrying `document` yields its attachment, and that no `animation`-specific
handling exists. It must **not** assert anything about how an animation is
classified, stored or rendered, because that would be the `animation` support
the baseline excludes.

**Resolution**: test 22 is in scope with that constraint stated. Recorded so
that a later reader cannot cite it as precedent for adding animation support.

### BLOCKING: F9 — round 1's F3 is only half fixed

Round 1 asked that the fetched bytes be asserted to reach the upload. Rev 2 adds
tests 20 and 21 — but both live at `prepareAttachments` via `LoopSpec`'s mock,
which is the **loop seam**. The defect they are protecting against (a correct
fetch, an empty upload) originates in `Telegram.hs`. Testing it at the loop seam
is acceptable *only* because `prepareAttachments` is channel-agnostic and simply
forwards `bytes` to `cccUploadAttachment`; the plan should say so explicitly
rather than leave the reader to work out whether the seam is right.

**Fix**: one sentence in WU-3's DoD stating why the loop seam is the correct
seam for tests 20/21 (the forwarding is the thing under test and it is
channel-independent), and noting that test 14 is the `ChatChannel`-seam guard
for the fetch itself.

---

## Consolidated verdict

| Reviewer | Verdict | Blocking |
|---|---|---|
| Feasibility | **FAIL** | F6 (tests call `dummyTransport` / `attachmentFor`, neither defined) |
| Completeness | **FAIL** | F7 (no test for the animation⇒document consequence) |
| Scope & Alignment | **FAIL** | F8 (test 22's boundary must be stated), F9 (F3 only half fixed; seam rationale missing) |

**Round 2 not passed. Four blocking findings.**

Pattern worth naming: round 1's findings were about the *shape* of the plan
(wrong unit boundaries, missing assertions). Round 2's are about the plan's
*executability at the code level* — undefined helpers, a signature that does not
match its call, a stated consequence with no assertion. That is the expected
progression of an adversarial gate, and it is why the gate runs on the revised
plan rather than the original.

No finding added scope. The baseline was not reopened.
