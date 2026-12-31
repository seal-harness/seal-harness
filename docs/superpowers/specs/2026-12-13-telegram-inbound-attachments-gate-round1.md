# Telegram inbound attachments — Design Review Gate, round 1

**Design under review**: `docs/superpowers/specs/2026-12-13-telegram-inbound-attachments-design.md` (rev 1)
**Requirements baseline (frozen)**: `docs/superpowers/requirements/2026-12-13-telegram-inbound-attachments-requirements.md`
**Date**: 2026-12-13.

## How this round was run — and its one honest limitation

The gate specifies five **fresh, mutually-blind** reviewer instances. That was
not possible: this session runs as a leaf agent, so `AGENT_START` is denied
("its definition is a leaf"), and the repo has no configured external reviewers
(`docs/external-tools.yaml` absent; no `codex`/`gemini` on PATH). The operator
was asked and did not select an option.

**So this round is a single-agent self-review, not an independent gate.** The
five roles were each played in order against their own criteria, and every claim
was re-verified against source before being recorded — which is what makes the
findings below real rather than asserted. But a self-review cannot rule out the
author's own blind spots, and it must not be reported as if it could. If the
operator wants a genuine gate, it needs the orchestrator role (or a human
reviewer) and this document should be re-run.

Evidence discipline: every finding below cites `file:line`. A finding that could
not be verified against source was not recorded.

## Findings

| # | Role | Finding | Bucket | Action |
|---|---|---|---|---|
| 1 | CTO | §3.1 chose `text`-then-`caption`, but requirement 5 states the precedence verbatim: "`message.caption` when present; otherwise `message.text`". The design silently inverted the baseline. Verified `requirements:73-74`. | **IN SCOPE** | Fixed: order is now `caption` then `text`, with the note that the two fields are mutually exclusive so no real update changes and existing text tests stay green. |
| 2 | CTO / Feasibility | §3.2 claims the two-step fetch is testable "without a seam in the production signature", but `mkRealTelegramChatTransport` (`Telegram.hs:165`) builds the URL from the constant `telegramApiBase` (`:157`). A test has no way to point it at `127.0.0.1`. The claim was false. | **IN SCOPE** | Fixed: the fetch becomes an exported `tgFetchAttachment :: Manager -> Text -> Text -> Text -> …` taking the **origin** explicitly; `mkRealTelegramChatTransport` passes `https://api.telegram.org`. Production signature unchanged, tests pass a local origin. |
| 3 | Feasibility | Requirement 7 and DoD 3 both name a **"too many"** refusal. On Telegram it is unreachable from real traffic: `message.photo` folds to exactly one attachment and `message.document` is one object, so a Telegram message yields at most 2 — never the limit of 10. A test that drives the loop with 11 synthetic attachments would prove the shared loop refuses 11 and say **nothing** about Telegram. That is a written-not-executed claim. | **IN SCOPE** | Recorded honestly in §5 and §2: the "too many" row is a shared-loop guarantee, tested at the loop seam, and explicitly **not** claimed as reachable Telegram behaviour. DoD 3's other four paths are Telegram-reachable and are tested through the adapter. |
| 4 | Security | §3.3 proposes a redaction backstop but understates why it is needed. Verified in http-client 0.7.19 source: `Show Request` renders `path` (`Types.hs:670`), and the download request's path **is** `/file/bot<token>/<file_path>`. `InvalidUrlException` also carries the raw URL string (`Request.hs:141`), and `HttpExceptionRequest` carries the whole `Request`. So any `show` of any exception on this path leaks the token — not "might leak". | **IN SCOPE** | §3.3 now cites the mechanism, and the rule is stated as absolute: the exception is pattern-matched by constructor (the `AccessCheck.classifyHttpException` pattern, `:315-327`) and never shown; the redaction pass runs on every `Left` regardless. |
| 5 | Feasibility | Test 12 proposed a 21 MiB download body to prove the ceiling. CONTRIBUTING requires a sub-second suite with no blocking I/O; 21 MiB through a socket is both slow and pointless when the mechanism is what is being tested. | **IN SCOPE** | Fixed: the ceiling becomes a parameter (`tgDownloadCapped :: Int -> …`), tests use a tiny cap to prove the discard-and-stop behaviour, plus one pure assertion that the production constant is 20 MiB. Same discipline as `OllamaReadinessProbe`'s overridable `pcTimeoutMicro`. |
| 6 | PM | DoD 8 (live bot) needs the operator and cannot be claimed by the suite. | **CONSTRAINT CORRECTION** | Already stated: §5 keeps DoD 7's suite and DoD 8's live check as separate claims. Reviewers must not treat a green suite as DoD 8 evidence. |
| 7 | PM | "Album delivered as its parts" (req 9) could be read as needing `media_group_id` handling. | **CONSTRAINT CORRECTION** | §3.4 already records the baseline's own instruction to confirm rather than assume, and confirms it: each item is a separate update, `imReplyTo` is per message, nothing keys on `media_group_id`. No scope added. |
| 8 | Security | No rate limiting on attachment fetches: an allow-listed sender could make the bot pull repeatedly from Telegram. | **PRE-EXISTING** | One line in §9. The channel has no rate limiting on any path today (`RateLimit.hs` is about edit cadence); a `prepareAttachments` fetch is bounded once per message and bounded by the per-session unsent budget. A separate design if wanted. |
| 9 | Security | `getUpdates` (`Telegram.hs:418`) does `T.pack (show ex)` on a request whose URL contains the token. | **PRE-EXISTING** | §9, one line. The requirements' constraint is specific to the **download** path; this is the receive path and predates the feature. Not copied into the new code. Worth its own issue. |
| 10 | Architect | `httpUploadAttachment` (`HttpClient.hs:187`) sends `content-type: encodeContentType name` where `name` is the file name, so the header is always `application/octet-stream`. | **PRE-EXISTING** | §9, one line. From #446. Sniffing decides image-ness so this is inert for the feature. |
| 11 | Architect | `singleLine` (`LastRender.hs:164`) collapses `\n\r\t` and caps at 16 but keeps other control characters, so an ESC in a peer filename reaches `attachmentName`. | **PRE-EXISTING** | §9, one line. From #446. Telegram photo attachments carry no name at all; a `document` can. Not fixed here. |
| 12 | Architect | `parseTelegramUpdate`'s callback-query branch also hardcodes `rmAttachments = []` (`:529`). Should a button tap carry attachments? | **CONSTRAINT CORRECTION** | A `callback_query` has no media; the baseline is photos and documents on a *message*. Recorded in §3.1 as deliberately untouched, not a gap. |
| 13 | Designer | Refusal texts are user-visible copy; should they be reviewed for tone? | **CONSTRAINT CORRECTION** | The texts are the baseline's ("naming the limit", "and why") and the house voice is already set by #446's identical strings. §4.3 changes only the platform name. No new copy. |
| 14 | PM | Add a `--json` / structured refusal for programmatic senders. | **NEW REQUIREMENT** | **Declined.** Not in the baseline; the reader is a person in a chat. Would change user-facing behaviour. |
| 15 | Architect | Fix the `getUpdates` token leak now, while in the file. | **NEW REQUIREMENT** (as scope) | **Declined as scope.** It is a real defect (#9) but a different path and not in the baseline. Note it, do not fix it here. |

## Counts

| Bucket | Count |
|---|---|
| IN SCOPE (design corrected) | 5 |
| CONSTRAINT CORRECTION | 4 |
| PRE-EXISTING (noted, not fixed) | 3 |
| NEW REQUIREMENT (declined) | 2 |

Five of fifteen findings were IN SCOPE, and four of those five were factual
errors in rev 1 — #2 was a false testability claim, #4 understated a verified
leak mechanism, #5 proposed a test that violates the project's own suite rules,
and #3 was a coverage claim that would have been written but never executed.
That ratio says the first draft was not careful enough on verification, not that
the design is too big.

## Revised

Design is at **rev 2**. Changes: §3.1 precedence (§3.1 finding 1), §3.2 exported
origin-taking fetch (finding 2), §3.2 parametrised ceiling (finding 5), §3.3
exception-classification rule with the verified mechanism (finding 4), §5
honesty about the "too many" path (finding 3), §9 the three pre-existing lines.

No finding added scope. The baseline was not reopened.
