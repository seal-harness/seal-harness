# Telegram inbound attachments — Plan Review Gate, round 1

**Plan under review**: `docs/superpowers/plans/2026-12-13-telegram-inbound-attachments-plan.md` (rev 1 → rev 2)
**Design**: `docs/superpowers/specs/2026-12-13-telegram-inbound-attachments-design.md` (rev 2)
**Requirements** (frozen): `docs/superpowers/requirements/2026-12-13-telegram-inbound-attachments-requirements.md`

## How this round was run — the same honest limitation

The gate specifies three **fresh, mutually-blind** adversarial reviewers. As
recorded in `…-design-gate-round1.md`, this session is a leaf agent
(`AGENT_START` denied) with no external CLI reviewers configured, so three
independent instances could not be spawned. This round is a single-agent
adversarial pass: each reviewer's criteria applied in turn, every claim
re-verified against source before being recorded, and the verdicts are
that *self*-verdicts. It is not an independent gate.

**One finding below is withdrawn after re-verification.** It is left in, marked,
rather than quietly deleted — a gate that only ever reports true positives is a
gate whose findings nobody can calibrate against.

---

## Reviewer 1 — Feasibility

| Claim in plan | Verified against | Verdict |
|---|---|---|
| `mkMockTelegramChatTransport`'s 3-tuple is used at every call site | 17 uses in `TelegramAdapterSpec.hs`, none destructuring a 4th | PASS |
| Four `TelegramChatTransport` constructions | `:113` (mock), `:170` (real), `:163` and `:195` (inline) | PASS |
| `telegramApiBase` is a constant (`:157`), so the origin must be a parameter | Confirmed `:157-158` | PASS |
| `telegramErrorText` prefers `description`, falls back to `HTTP <code>` | Confirmed `:600-610` | PASS |
| `readCapped` is the shape for a bounded read | Confirmed `OllamaReadinessProbe.hs:285-310` | PASS |
| `AccessCheck.classifyHttpException` is the constructor-match precedent | Confirmed `:315-327` | PASS |
| `urlEncode` already imported in this package | Confirmed `HttpClient.hs:65` | PASS |
| `prepareAttachments` has `chan` in scope | Confirmed `Loop.hs:1840` | PASS |

### ~~F1 — Test 2 cannot distinguish the override from the default~~ — **WITHDRAWN**

I recorded this as blocking on first pass; re-checking it, it is **wrong**.
Test 2 asserts `readIORef targets shouldReturn ["other-chat"]`, which is an
**exact list**. Under the default (`ccSendTo c _ = ccSend c`), `ccSend` →
`sendRaw` → `tccLastChat` → `"alice-chat"`, so `targets` would be
`["alice-chat"]` (or `[]` if the seed had not landed). Both fail an exact
`["other-chat"]` assertion. The test does discriminate.

What survives is a much smaller, non-blocking note: the test depends on the
reader thread having seeded `tccLastChat` before the call, and
`waitForSeed` is a 50 ms sleep (`TelegramAdapterSpec.hs:73`). If the seed is
slow the default yields `[]` — still a failure, so still correct, but the
*failure message* would be misleading. **WARNING, not blocking.** Keep the test;
add `targets shouldBe ["other-chat"]` (exact) rather than `shouldReturn`, and a
comment saying why the seeded chat must differ from the target.

### BLOCKING: F2 — WU-1's placeholder fetch ships a refusal that lies

The plan has WU-1 install
`tctGetAttachment = \_ -> pure (Left "attachment download is not wired yet")`
in the **real** transport, to be replaced in WU-3, and claims "no shipped state
ever has it".

That claim is only true if WU-3 lands. Worse, it is true of the *branch* and
false of the *user experience* if the branch were ever cut short: that string is
not an internal marker, it reaches the chat through `fetchFailedText`
(`Loop.hs:1914`). The plan is arranging to ship a user-visible lie and calling
it a placeholder.

**Fix**: merge WU-1 and WU-3's transport work into **one work unit**. The fetch
is written once, correctly, and DoD 7's test exercises the *real* function —
which is strictly better than exercising a stub. The failure taxonomy
(categories, redaction, ceiling, logging) becomes the second half of that same
unit rather than a separate one.

Consequence: four work units become **three**.

---

## Reviewer 2 — Completeness

| Requirement | Plan item | Verdict |
|---|---|---|
| 1 Delivered with or without a caption | parser + guard, tests 3–4 | covered |
| 2 An `AttachmentRef` in the transcript, never the bytes | reused; test 17 | covered |
| 3 An image reaches the model as an image | reused `classifyUpload` | **see F3** |
| 4 A non-image is a named file | reused `attachmentNote` | **see F3** |
| 5 Caption is the text | tests 3–5 | covered |
| 6 Every refusal reported | test 15 | covered |
| 7 Limits | count at parse (unreachable, §4.5); size + budget by the gateway | covered, with the honesty note |
| 8 Allow-list before fetch | test 19 | covered |
| 9 Album is its parts | test 18 | covered |
| DoD 1–9 | mapped | covered |

### BLOCKING: F3 — nothing asserts the fetched bytes reach the upload intact

Stated precisely, because the loose version of this claim is false:
`classifyUpload` **is** well tested — `Seal.AttachmentSpec` covers the sniffing
and the bounds, and `SendSpec`/`AttachmentsSpec` cover the gateway. So
requirement 3 is not untested.

What is untested is this feature's own contribution to it: that the bytes
arriving from Telegram's two-step fetch reach `cccUploadAttachment` **unchanged**
and non-empty. The plan's upload stub ignores the byte argument
(`cccUploadAttachment = \_ _ _ _ _ _ -> pure (Right "att_1")`,
`LoopSpec.hs:566`). An implementation that fetched correctly and then uploaded
`BS.empty` would pass every planned Telegram test, and be classified `KindFile`
by the gateway — a photo silently delivered as a file. That is a user-visible
failure with no test.

**Fix**: two cheap tests.
- **Test 20**: the happy path asserts the **byte string** handed to
  `cccUploadAttachment` equals the bytes the transport returned. One line, in
  the stub, and it is the assertion that makes requirements 3 and 4 reachable at
  all from this feature.
- **Test 21**: a photo whose fetched bytes are a real PNG header is stored with
  a name the gateway's `uploadNameFor` would give an image — or, simpler and
  keeping the seam, assert the digest passed as `uploadId` is the SHA-256 of
  those exact bytes. `sha256Hex` is already exported from `Loop`.

Two lines of assertion; without them the feature's central claim is untested.

---

## Reviewer 3 — Scope & Alignment

Measured against the frozen baseline.

| Plan item | Baseline authority | Verdict |
|---|---|---|
| Parse photo + document | Behaviour 1; §Out of scope limits media to these two | in scope |
| `caption` then `text` | Behaviour 5, verbatim | in scope |
| Two-step fetch | Constraints, `getFile` | in scope |
| `tgDownloadCeiling = 20 MiB` | Constraints: "the ceiling is Telegram's own: 20 MiB" | in scope |
| Token redaction + test 14 | Constraints (sharpest) + DoD 5 | in scope |
| `ccPlatformName` | not named in the baseline | **F4** |
| `ccSendTo` override | DoD 3 + "silence is not an acceptable outcome"; required since a fetch takes seconds | in scope |
| Fold photo array, largest by area | §Notes, verbatim | in scope |
| No `media_group_id` handling | Behaviour 9 says do not | correct |
| No `animation`/`voice`/`video`/`sticker` | §Out of scope | correct |
| No gateway / frontend / provider change | Constraints | correct |

### F4 — `ccPlatformName` is a new class method; the smaller alternative, recorded and rejected

Strictly an implementation detail — the baseline says nothing about *how* the
platform name reaches the refusal text. But the baseline's "the channel says so
in the conversation" is not met by telling a Telegram user their file was
refused **by Signal**, so something must change. **IN SCOPE.**

The smaller alternative: pass the platform name as a plain `Text` to
`prepareAttachments` from `sendPlain`, which already has `chan`. Rejected —
it widens a six-argument internal function to seven and puts the channel's
identity in a place the channel does not own, whereas `ccPlatformName` sits
beside the existing `ccLabel` and costs one defaulted method. Recorded so the
choice is visible; **not a blocker**.

### BLOCKING: F5 — no seam discipline, and the seam is the defect this feature exists to avoid

DoD 7 is in the baseline because #446's tests all stubbed the **loop** seam and
never touched channel→transport wiring. The plan's mitigation for repeating that
is a comment. A comment is not a control.

The plan must state, per test, which seam it enters, and in particular that the
three tests that would have caught the shipped bug — 1 (`ccFetchAttachment`),
2 (`ccSendTo`), 14 (token/redaction through the fetch) — enter at
**`ChatChannel`**, not at `prepareAttachments` and not at `LoopSpec`'s mock.

**Fix**: add a **Seam** column to every test in §5, with one of
`ChatChannel` / `parseTelegramUpdate` / `tgFetchAttachment` / `prepareAttachments`.

---

## Consolidated verdict

| Reviewer | Verdict | Blocking |
|---|---|---|
| Feasibility | **FAIL** | F2 (placeholder fetch is a user-visible lie; merge the two units) |
| Completeness | **FAIL** | F3 (the fetched bytes are never asserted to reach the upload) |
| Scope & Alignment | **FAIL** | F5 (no seam column; the exact failure mode DoD 7 exists for) |

Round 1 not passed. Findings: **3 blocking, 2 recorded-only, 1 withdrawn**.

The withdrawn F1 matters for calibration: of six recorded findings, one was
wrong, and it was wrong in the direction of over-claiming a defect. F2, F3 and
F5 each survived re-verification against source and each describes a plan that
reads complete and is not executable as written.

No finding added scope. The baseline was not reopened.
