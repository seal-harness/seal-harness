# Plan: Approval-Gate Core Anti-Fabrication Fix

**Branch:** `fix/approval-gate-false-rejection`
**Requirements:** `docs/superpowers/requirements/2026-11-27-approval-gate-integrity-requirements.md`
— in scope: R1, R3, R4, R7 + flagged decisions 2 and 4. R2/R5/R6/R8-guard,
permissions UI, button label = follow-up issues.

## Context — root cause (file:line, verified against `f454e59`)

- `src/Seal/Agent/Loop.hs` `checkConfirmation` (~:679-736): Untrusted
  opcodes under Supervised autonomy block on `ccPrompt`. The reply is parsed
  by `parseScopeReply` (~:728): `parseApprovalScope` accepts
  once/for_session/always/rejected, then falls back to y/yes, and
  **everything else becomes `ScopeRejected`**. The deny text is hardcoded
  `"SHELL_EXEC denied by human" <> " (<op>)"` (:699, :725).
  `recordApprovalEvidence` (:757) writes `approval.scope="rejected"` into the
  transcript — fabricated audit evidence. `recordApproval`
  (AskReply.hs ~:383) caches `ScopeRejected` per (session, op) — every later
  call auto-denies without prompting.
- `src/Seal/Gateway/Send.hs` `handleSend` (~:637): every plain composer
  message is FIRST offered to the session's oldest pending ask via
  `deliverNextAnswerResolvedId` — with **no ask-kind filter** (the comment
  says "ASK_HUMAN" but a pending confirmation gate matches too). The
  swallowed message starts no turn and leaves no transcript trace (the
  frontend shows an ephemeral "Answer — not saved" bubble).
- `src/Seal/Handles/AskReply.hs` `deliverNextAnswerResolvedId` (~:543):
  delivers `AskReply ScopeOnce body` to the oldest pending ask of ANY kind.
- `webAskCaps.ccPrompt` (Send.hs ~:942): `case outcome of Left _ ->
  "rejected"` — cancel/timeout are also reported as a human rejection.
- Frontend `ChatArea.tsx` (~:3131): synthesized (revived) question forms
  route answers via `onSend` — a regular POST /send — which hits the same
  FIFO. (Frontend guard fix is out of scope; this plan removes the harm.)
- `src/Seal/Agent/Runtime/Delegation/Worker.hs` (~:316): child agents'
  `capturingCaps` use the default `ccPrompt = \_ -> pure ""` → every
  Untrusted opcode in a child is instantly "denied by human".

**Live confirmation (2026-11-27/28):** three fabricated rejections in one
session, including one after a `seal serve` restart with a provably empty
cache and no visible prompt; a 61-byte write's panel rendered and approved
fine post-restart; multi-KB writes' panels never rendered.

## Design decisions

**D1 — Ask-kind tag + explicit-word delivery (R1, R7).**
Add `paKind :: AskKind` (`AkAskHuman` | `AkGate`) to `PendingAsk`.
`askHuman`/`askHumanWithOptions` tag `AkAskHuman`; `askHumanWithMeta` (the
gate's path — it always carries op+input meta) tags `AkGate`.
Text delivery (`deliverNextAnswerResolvedId` + session-agnostic `Any`
variant + the inbox `deliverNextAnswer` family): plain text answers only the
oldest `AkAskHuman`; **explicit scope words** ("allow"/"once"/"y"/"yes" →
ScopeOnce; "for session"/"for_session" → ScopeForSession; "always" →
ScopeAlways; "reject"/"no" → ScopeRejected, case-insensitive, trimmed)
answer the oldest `AkGate`. Any other text is NOT delivered to a gate — the
caller routes it as a normal message (visible in the transcript). When both
kinds are pending: scope words → the gate; other text → the ASK_HUMAN.
The web composer, CLI REPL, and chat-channel inboxes all go through these
functions, so one grammar covers every surface. Web buttons are unaffected
(REST answer route is qid-scoped).

**D2 — Non-answers are not rejections (R3, flagged 2).**
Extract the gate-reply parser from Loop.hs into AskReply.hs as a pure,
tested function: `parseGateReply :: Text -> Maybe ApprovalScope` returning
`Nothing` for unrecognized text (replacing the ScopeRejected fallback).
The loop re-prompts up to 3 times (constant `gateRePromptLimit = 3`);
still-unrecognized → deny with truthful "no answer given", evidence reason
`no_answer`, **not cached**. `webAskCaps.ccPrompt` stops mapping
`AoCancelled`/`AoTimedOut` to "rejected": it returns sentinels the loop
maps to truthful denials (`cancelled`, `timed_out`) — evidence carries the
same reason, never `scope=rejected`, never cached. The child's
`capturingCaps.ccPrompt` returns a `noPromptReply` sentinel (Caps.hs) →
immediate truthful deny "cannot prompt — denied by policy" (flagged 4),
no re-prompt loop.

**D3 — Truthful deny text + evidence (R4).**
Deny messages name the actual opcode: `<OP> rejected by human` (real human
rejections only — semantic unchanged, still cached per flagged 1),
`<OP> cancelled`, `<OP> timed out waiting for approval`,
`<OP> no answer given after 3 prompts`,
`<OP> denied by policy (child agents cannot prompt)`.
`recordApprovalEvidence` gains an optional denial-reason field; human
approvals/rejections keep the existing `approval.scope` shape;
non-human denials record `denial.reason` and NO `scope` field. The
hardcoded "SHELL_EXEC" prefix is gone.

## Work units (TDD; failing test first per unit)

- **WU1 — `AskReply.hs`:** `AskKind` + `paKind`, tag in the three
  constructors, delivery filtering per D1, `parseGateReply` per D2,
  exported constants. Tests (AskReplySpec): gate ask not answerable by
  arbitrary text; explicit words resolve each scope; both-kinds-pending
  routing; ASK_HUMAN FIFO unchanged; `parseGateReply` grammar table.
- **WU2 — `Loop.hs` + `Send.hs`:** re-prompt bound; sentinels (cancelled /
  timed-out / no-prompt) → truthful denials; opcode-named deny text;
  evidence reason plumbed through. Tests: LoopSpec/ApiSpec additions for
  each deny path (incl. a fake caps returning the sentinel); assert no
  `scope=rejected` evidence for non-human denials.
- **WU3 — `Worker.hs`:** child `ccPrompt` → `noPromptReply` sentinel. Test:
  child gate denies once, truthfully (no 3× re-prompt).
- **WU4 — channel + CLI wiring check:** inbox `deliverNextAnswer*` family
  uses the same filtered functions (mostly free via WU1); TUI `ccPrompt`
  interactive path unchanged. Tests where the existing channel-loop specs
  allow; otherwise unit-level.
- **WU5 — `make check` green** (build + test + lint, hlint clean; .cabal
  and test/Main.hs untouched unless a new spec file is added).

## Definition of done (verifiable)

1. Typing arbitrary text while a gate is pending → the message appears as
   a normal user message; the gate stays pending; nothing recorded.
2. "allow once" / "reject" etc. resolve gates on every surface incl. the
   web composer; unknown words re-prompt (≤3) then a truthful
   "no answer given" deny, not cached.
3. ONLY an explicit human rejection writes `approval.scope=rejected` and
   caches; cancel/timeout/no-answer/child denials carry truthful reasons.
4. No deny text contains "SHELL_EXEC" unless the opcode is SHELL_EXEC.
5. `make check` green.
