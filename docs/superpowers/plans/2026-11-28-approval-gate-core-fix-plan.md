# Plan: Approval-Gate Core Anti-Fabrication Fix (final, gate-approved w/ operator escalation)

**Branch:** `fix/approval-gate-false-rejection`
**Requirements:** `docs/superpowers/requirements/2026-11-27-approval-gate-integrity-requirements.md`
— in scope: R1, R3, R4, R7 + flagged decisions 2 and 4. R2/R5/R6/R8-guard,
permissions UI, button label = follow-up issues.
**Gate history:** 3 adversarial iterations; iteration-4 findings resolved by
operator-approved revision (this document). Key late changes: the web
composer NEVER answers gates (R1 absolute); the word grammar lives only on
button-less surfaces; the channel client gets the same kind-partitioned
routing as the server; `apMeta` dropped (R2 pre-staging); the qid REST
route is grammar-gated for gate asks.

## Context — root cause (verified at `f454e59`, gate-checked 3×)

- `src/Seal/Agent/Loop.hs` `checkConfirmation` (:685-726): Untrusted opcodes
  under Supervised block on `ccPrompt`. `parseScopeReply` (:732-740) accepts
  once/for_session/always/rejected then y/yes, and **everything else becomes
  `ScopeRejected`**. Deny text hardcoded `"SHELL_EXEC denied by human"` +
  `(<op>)` (:699, :725). `recordApprovalEvidence` (:757-779) writes
  `approval.scope="rejected"` — fabricated evidence. `recordApproval`
  (AskReply.hs:329-340) caches `ScopeRejected` per (session, op).
- `src/Seal/Gateway/Send.hs` `handleSend` (:633-644): plain composer text is
  offered to the session's oldest pending ask with **no kind filter**.
- `src/Seal/Handles/AskReply.hs` `deliverNextAnswerResolvedId` (:560):
  delivers `AskReply ScopeOnce body` to the oldest pending ask of ANY kind.
- `webAskCaps.ccPrompt` (Send.hs:941-953): `Left _ -> "rejected"` —
  cancel/timeout reported as human rejection; closure shared with the
  ASK_HUMAN opcode (Human.hs:131-137), so the fix must branch on ask kind.
- `src/Seal/Channel/Caps.hs` (:17-20): `AskPrompt` carries only
  question+options; `ccPrompt` default `\_ -> pure ""` (:54).
- Frontend: the gate's Reject button rides the cancel route
  (ChatArea.tsx:1221 → useApi.ts:605 → Send.hs:1142-1152 → `cancelAsk` →
  `AoCancelled`); approve buttons send `{scope}` via the qid route
  (ChatArea.tsx:1212-1218, useApi.ts:559-572); no frontend code sends
  `{scope:"rejected"}`. Synthesized (revived) forms route answers via
  `onSend` → POST /send (ChatArea.tsx:3130-3136) — the same unfiltered FIFO.
- Chat-channel client: `answerPendingBgAsk`
  (src-chat-channels/Seal/Channels/Chat/Loop.hs:2042-2073, called at :555)
  consults the client's OWN `PendingAsks` TVar (:135-144 — no kind),
  populated by `handleAsk` from the WS `ask` event (:1691-1717; payload
  built at Send.hs:946-952 with id/question/options only), and delivers ANY
  text to the oldest pending ask of ANY kind (comment :2035-2037) via the
  qid-scoped REST answer route. `PendingQuestionJson`
  (HttpClient.hs:348-355) has no kind; stale comment at :331-334.
- `src/Seal/Agent/Runtime/Delegation/Worker.hs` `capturingCaps`
  (:312-318): child `ccPrompt` = default no-op `""` → instant fabricated
  "denied by human" for every Untrusted opcode (observed live: the gate's
  own first run was blocked this way).
- CLI direct gate prompt says `? [y/N]` (Loop.hs:741-743).

## Design decisions (final)

**D1 — Ask kind threaded through the caps contract (R1, R7).**
`AskPrompt` (Caps.hs) gains `apKind :: AskKind` (`AkAskHuman` | `AkGate`) —
one field, no meta (meta arrives as an argument to `askGate`; the web
closure passes `Nothing` today, matching current behavior; R2 later threads
it). `ccPrompt` construction/destructure sites updated mechanically: the
gate (Loop.hs:720) passes `AkGate`; ASK_HUMAN (Human.hs:136), admin/vault
prompts (Vault/Backend.hs:222,243-244; Vault/Commands.hs:168,190,195,197;
Secret.hs:192) and the remaining positional sites (Command/Channel.hs:249,
300,324,335,350,356,464; Command/Provider.hs:194,300; Cli.hs:177; plus the
destructures at Cli.hs:165, Cli.hs:212, Send.hs:942 and the test fakes
FakeCaps.hs:29, DispatchSpec.hs:161, SendSpec.hs:852, BroadcastSpec.hs:174,
201,234,248 — hard compile errors enforce completeness) pass/accept
`AkAskHuman`. The list is representative, not exhaustive; WU5's
`make check` catches the rest. `AskReply.hs`: server-side `PendingAsk`
gains `paKind`; new `askGate` (mints `AkGate` asks, meta as an argument);
`askHumanWithOptions` mints `AkAskHuman`. `PendingQuestionInfo` + the
`GET .../questions` payload (API.hs questionJson ~:3257-3267) + the `BeAsk`
WS payload (Send.hs:946-952) each gain `kind` (additive; old frontends and
clients ignore it; new client decoders DEFAULT the field when absent —
new-client-vs-old-server compatible). All `deliverNextAnswer*` family
members get kind-aware filtering (see D1b/D2) — including the
exported-but-test-only `deliverNextAnswer`, `deliverNextAnswerAny`,
`deliverNextAnswerResolved`.

**D1b — Delivery surfaces (R1, R7, R3).**
- **Web composer (button surface): text NEVER answers gates.**
  `handleSend`'s plain-text delivery answers the oldest pending
  ASK_HUMAN only; gate asks are skipped entirely. A gate pends until the
  user clicks a button (`{scope}` qid route) or Reject (kind-aware cancel
  route, D2). This preserves R1's absolute text on its primary surface and
  neutralizes the revived-form vector completely (form labels become
  visible messages, never gate answers).
- **Button-less surfaces (CLI /bg REPL via `deliverNextAnswerResolvedAny`;
  chat-channel client incl. bg path): the word grammar.** Gate asks accept
  ONLY: "allow once" | "once", "allow for session" | "allow for session" |
  "for session" | "for_session", "allow always" | "always",
  "reject" | "rejected" — case-insensitive, trimmed. **Bare y/yes/no are
  NOT delivery words** (they answer the oldest pending ASK_HUMAN, or
  become a visible message). Kind-partitioned routing when both kinds are
  pending — SAME rule on every surface: gate-grammar text → the oldest
  GATE; any other text → the oldest ASK_HUMAN; if no matching ask, the
  text routes as a normal message (visible turn).
- **Interactive readline (CLI direct prompt, Cli.hs:165)** keeps the full
  reply set (y/yes/n/no + all grammar + wire forms) — a button-equivalent.
- **The qid-scoped REST answer route** (`handleAnswerTextDelivery`,
  Send.hs:1101-1114): for GATE asks accepts only D1b grammar text (else
  400, so callers route it as a message); for ASK_HUMAN asks any text, as
  today. The `{scope}` route (approve buttons) is unchanged.
- Known limitation (pre-existing; web composer and channels alike): a
  message routed as a normal turn while a gate blocks queues behind the
  gate-holding turn's session write lock until the gate resolves. R5
  follow-up.

**D2 — Non-answers are not rejections (R3, flagged 2); truthful outcomes (R4).**
`parseGateReply :: Text -> Maybe ApprovalScope` (pure, exported, tested) —
`Nothing` on unrecognized text. The loop first checks the outcome
sentinels (exact-match constants, defined in Caps.hs/AskReply.hs):
`noPromptReply` (child no-op caps) → immediate
"<OP>: child agents cannot prompt — denied by policy"
(`denial.reason=child_no_prompt`, no re-prompt); "timed out" (webAskCaps +
CLI /bg caps map `AoTimedOut`) → "<OP> timed out waiting for approval"
(`timed_out`, no re-prompt, not cached); "cancelled" (maps `AoCancelled`)
→ "<OP> cancelled" (`cancelled`, no re-prompt, not cached; today
unreachable on web — `cancelSessionAsks` is unwired — but defined because
R5 wires it). A residual collision is accepted and harmless: a human
typing the exact sentinel text at a gate receives a truthful denial,
never a fabrication. Unrecognized non-sentinel text → re-prompt up to 3
(`gateRePromptLimit`) → truthful "<OP> no answer given after 3 prompts"
(`no_answer`, not cached). ASK_HUMAN prompts (kind via D1):
`Left AoCancelled/AoTimedOut` → model-visible reply becomes truthful
"(cancelled — no answer given)" / "(timed out — no answer given)" instead
of today's fabricated "rejected". **The web Reject button stays a real
rejection:** `handleAskCancel` (Send.hs:1142-1152) becomes kind-aware via a
kind-returning store lookup — for a GATE ask it delivers
`AskReply ScopeRejected "rejected"` via `deliverAnswer` and broadcasts
`ask_resolved` ("rejected") so the panel unmounts; human rejection: cached
per flagged 1, evidence `approval.scope=rejected`. For an ASK_HUMAN ask it
cancels as today.

**D3 — Truthful deny text + evidence (R4).**
Human rejection: "<OP> rejected by human" (cached, `approval.scope=rejected`
— unchanged shape, flagged 1 kept). Non-human denials: truthful texts above;
evidence entries carry a **top-level** `denial` meta key with `reason` ∈
{no_answer, timed_out, cancelled, child_no_prompt} plus op+input; no
`approval.scope` written for them. Reader note (verified): `harnessPayload`
(Transcript/Reconstruct.hs:233-256) and `reconEntryToFrontend`
(Gateway/Transcript.hs:721-730) surface only the `approval` payload, so
denial-evidence entries are entries.jsonl-visible for now — the
model-visible tool-result text (rendered everywhere) carries the truth;
frontend rendering is a declared follow-up. Old entries render unchanged.
The hardcoded "SHELL_EXEC" prefix is gone.

**D4 — Channel client's bg path (R7).**
(1) The `BeAsk` WS payload carries `kind` (D1); the channel client's
`PendingAsk` record, `handleAsk`/decoders, and `PendingQuestionJson` gain
the `kind` field (decoders default when absent). (2)
`answerPendingBgAsk` applies D1b's kind-partitioned rule: gate-grammar
text → the oldest pending GATE via the qid route (the route's grammar
gate accepts it); other text → the oldest pending ASK_HUMAN; no match →
fall through to normal-message routing (visible turn). ASK_HUMAN asks keep
today's any-text behavior. (3) The stale comments (channel Loop.hs:2035-2037
"any other body is delivered verbatim…"; HttpClient.hs:331-334 "the
confirmation gate parses the text itself") are updated. (4) The gate
prompt's question TEXT is unchanged this PR (the frontend panel matcher
depends on its shape; R2 reworks it); the channel client renders its own
hint listing the accepted scope words when surfacing a gate ask.

## Work units (TDD; failing test first per unit)

- **WU1 — Caps.hs + AskReply.hs:** `AskKind`; `AskPrompt.apKind`; `paKind`;
  `askGate`; kind-aware delivery filtering across the whole
  `deliverNextAnswer*` family with the D1b surface split (web handleSend →
  ASK_HUMAN-only; button-less grammar) and kind-partitioned routing;
  `parseGateReply` + sentinel constants; `PendingQuestionInfo.kind` +
  questions/BeAsk payload `kind`; AskPrompt construction-site updates.
  Tests (AskReplySpec): web-style delivery skips gates entirely;
  button-less delivery resolves each grammar phrase; bare yes/no answer
  ASK_HUMAN, never a gate; both-kinds routing; kind in the payloads.
- **WU2 — Loop.hs + Send.hs:** re-prompt bound; sentinel → truthful deny
  mapping; opcode-named deny text; `denial.reason` evidence; kind-aware
  `handleAskCancel` (+ `ask_resolved` broadcast on the rejection branch);
  ASK_HUMAN truthful outcome text; the gate's AskPrompt call site carries
  the kind; qid REST text route grammar-gated for gates. Tests: LoopSpec
  (fake caps returning sentinels; re-prompt exhaustion; no
  `approval.scope` on non-human denials), ApiSpec (cancel on gate ask →
  rejected+cached; on ASK_HUMAN → cancelled, not fabricated; REST text
  route on gate ask: grammar accepted, other 400), SendSpec (composer
  text with gate pending → NOT delivered, routes as turn).
- **WU3 — Worker.hs:** child `ccPrompt` → `noPromptReply`; test in
  test/Seal/Agent/Runtime/Delegation/WorkerSpec.hs: child gate denies
  once, truthfully, no re-prompt.
- **WU4 — channel client + CLI:** D4 client `kind` threading +
  `answerPendingBgAsk` kind-partitioned routing with an explicit
  both-kinds bg test; CLI `/bg` caps mints GATE asks via `askGate` with
  an integration test (a /bg gate answers only via grammar — bare "yes"
  must not approve); CLI direct prompt accepts `n`/`no`; stale comments
  updated. Tests in the existing chat-channel/CLI specs where possible,
  else unit-level.
- **WU5 — full gate:** `make check` (build + test + lint + frontend
  vitest, inside the Nix dev shell; hlint: no hints).

## Rollback / compatibility

Single revert restores current behavior. Additive wire changes only:
questions payload, BeAsk payload, and `PendingQuestionJson` gain `kind`
(old frontends/clients ignore extra fields; new client decoders default
the field against old servers). `AskPrompt` is in-process (no wire
impact). New `denial` evidence entries are ignored harmlessly by old
readers. `askHumanWithMeta` (dead) is removed or folded into `askGate`.

## Definition of done (verifiable)

1. Typing ANY text (bare "yes"/"no", "reject", "allow once", anything)
   in the web composer while a gate is pending → the message appears as
   a normal user message; the gate stays pending; no approval evidence
   recorded. (If an ASK_HUMAN is also pending, non-grammar text answers
   it — an ask answer, not an approval decision; grammar words also stay
   visible messages on the web.)
2. On button-less surfaces (chat channels incl. bg path; CLI /bg REPL),
   "allow once", "allow for session", "allow always", "reject" (and the
   wire forms) resolve gates; the CLI direct prompt accepts
   y/yes/n/no + grammar; web gates resolve via buttons only.
3. Unknown gate replies re-prompt (≤3) then a truthful "no answer given"
   deny — not cached. The web Reject button remains a cached human
   rejection; cancel/timeout/child denials carry truthful reasons and are
   never `approval.scope=rejected`.
4. No deny text contains "SHELL_EXEC" unless the opcode is SHELL_EXEC;
   ASK_HUMAN cancelled/timed-out replies are truthful, never "rejected".
5. `make check` green.
