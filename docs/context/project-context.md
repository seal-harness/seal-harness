# Project Context — session-mark (#408)

Maintained by the orchestrator. Passed to every coder/reviewer sub-agent.

## Tooling
- Everything runs in the Nix dev shell. Use `make` targets (they wrap `nix develop --command`).
- Build: `make build` (cabal build all, -Werror). Test: `make test`. Lint: `make lint` (hlint, must say "No hints").
- Full local gate: `make check` (build + test + lint + frontend vitest).
- Coverage gate: `make coverage` (.coverage-thresholds.json: frontend-core 90/76/86/86, frontend-ui lines 17; Haskell reported only).
- E2E: `make e2e`. Visual: `npm run test:visual`.
- **SIGPIPE**: never pipe cabal/hlint through head/tail. Redirect to a log file in `.orch/`, then grep/read the file.

## Completed work units
| WU | Title | Key files | Notes |
|----|-------|-----------|-------|
| U1 | Seal.Session.Mark + sessionMarkPath | src/Seal/Session/Mark.hs (new), src/Seal/Config/Paths.hs, test/Seal/Session/MarkSpec.hs (new), cabal, test/Main.hs | sessionMarkPath = <sessionDir>/mark. Write = temp+rename, 0600/0700. Absent = MarkActive. |

## Established patterns in this feature
- **Marker file, never a `session.json` field.** `<sessionDir>/mark`. `MarkActive` = no file.
  Adding a field to `SessionMeta` or a lock means the design decision was reverted (design §9.2 has a test that fails).
- **Tolerant reader / strict parser.** `readSessionMark` maps absent, unreadable and unknown words to `MarkActive`.
  `parseMark` (the route) rejects anything outside the closed set — a typo in a request must be a 400.
- **Store stays a leaf.** `reactivateForMessage` returns `Bool`; the gateway owns the tab and the broadcast (no Store→Broadcast cycle).
- Repo idiom for mode assertions: `fileMode .&. 0o777` (Data.Bits), not `mod 0o1000`.
- Repo idiom for specs: a module-level `describe "<Module.Name>"`, so `--match` works.

## Facts that shape later units
- `ensureTabUnlessArchived` is at src/Seal/Tabs.hs:174; call sites: TurnEngine.hs:766, Send.hs:853, :862, :916 (4 total).
- `shouldAutoTab` guard precedes each Send.hs call site.
- The three message ingress points: Send.hs `Just meta | not (null attachmentIds)` arm (~:804), plain `Just meta` arm (~:813), and
  `handleAnswerDelivery` / `handleAnswerTextDelivery` (~:1367/:1384). Hook goes INSIDE the `Right (Plain t)` arm, never before `route`.
- `wakeIdleSession` calls runSessionTurn directly — must NOT reactivate (negative test).
- `withChangeCapture` (ApiSpec.hs:672) captures `ChangedArea`, not `lists` frames; U4 needs a new lists-recording helper.
- Frontend: `groupSessions` in core/sessions/list.ts; `createArchive` in core/sessions/archive.ts is the shape `createMark` must differ from
  (`shown` must return `to` at `pending`, which createArchive does not).
- `SessionRail.tsx` row is currently one `<a class="srow">`; U8 splits it into a wrapper div[data-session-id] + two anchors.
- `.srow` base rules live in **seal.css** (:199 padding/gap, :204 min-height), not app.css.
- `HarnessGroup.tsx` must NOT change (operator dropped the harness-cell pill, finding 94).
