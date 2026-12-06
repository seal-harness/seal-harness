# Execution State
<!-- updated: 2026-12-06 (session-mark-408, all units committed) -->

## Task
- Issue: #408 — feat(web): session status — On hold, Done, Abandoned in the session rail
- Branch: feat/session-mark-408 (off main, base 806b950)
- Requirements (frozen): docs/superpowers/requirements/2026-12-06-session-status-requirements.md
- Design (gate-approved, Rev 7): docs/superpowers/specs/2026-12-06-session-mark-design.md
- Plan (gate-approved): docs/superpowers/plans/2026-12-06-session-mark-plan.md
- Method: Orchestrated Execution (operator choice)

## Current Position
- All nine units committed.
- Final comprehensive review: in progress (batched adversarial reviewer over U6-U9;
  U1-U5 reviewed per-unit, two rounds of findings fixed and pinned).

## Commits
| Unit | Commit | Content |
|------|--------|---------|
| U1-U3 | 466e7fa | Seal.Session.Mark + sessionMarkPath; updateSessionMark/reactivateForMessage; ensureTabUnlessClosed + 4 call sites |
| U4 | 6c90cfa | PUT /api/sessions/:id/mark + "mark" on sessionInfoJson |
| U5 | 335e436 | reactivation at all three ingress points |
| U6 | 28b5482 | SessionMark wire type, setMark, mark.ts, all nine fixtures |
| U7 | 3c70866 | groupSessions placement (On hold / Recent) + navigation order |
| U8 | 5480aae | the control, the split row, On hold section, seal.css, notice |
| U9 | 957d97b | sameFacts group walk fixed; 29-session-mark.spec.ts added |
| fix | 62c7c16 | mark store uses the real ApiError |
| docs | f557e6e | TurnEngine auto-tab comment matches ensureTabUnlessClosed |

## Gate status at HEAD (f557e6e)
- make check GREEN: 6044 examples / 0 failures / 44 pending, hlint No hints, 201 frontend test files.
- npm run coverage GREEN (frontend-core 90/76/86/86; mark.ts 94.87/82.35/87.5/91.3).
- SessionRail.browser.test.tsx 20/20 in a real browser.
- NOT run by me: `make e2e` (operator instruction), and the design §10 manual checklist.

## Ablations proving the riskiest assertions gate something
Each was broken on purpose, confirmed to fail, then restored:
- Control moved before the whole srow-end column -> adjacency test fails (only it).
- .srow padding rule left unscoped -> "other two .srow buttons" test fails.
- Anchors without color:inherit/text-decoration:none -> title colour test fails.

## Known pre-existing failure (NOT this change)
- test:browser Transcript.browser.test.tsx > "remembers the reading place": fails on
  a clean checkout at 3c70866 too (stash + rerun: identical 70 pass / 2 fail).

## Design decisions honoured (verified, not assumed)
- The mark is a MARKER FILE. Grep confirms no smMark, no MarkLock, no
  saveSessionMetaKeepingMark anywhere in src/.
- TurnEngine's pre-turn save untouched (only the :766 call-site rename).

## Constraints (this session)
- Never --no-verify; never force-push; no ~/.seal/ writes.
- git/gh via BIN_EXEC (credential injection), never SHELL_EXEC.
- No PR unless the operator asks.
- Requirements FROZEN: a finding that would change user-facing behaviour is a NEW
  REQUIREMENT needing operator sign-off.

## Blocked / Escalated
none
