# Execution State — New-session field suggestions

<!-- updated: 2026-12-05 -->
**Plan**: `docs/superpowers/plans/2026-12-04-new-session-suggestions-plan.md` (rev 3)
**Branch**: `web/new-session-suggestions` · Issue #400 · **PR #401** (draft)
**Status**: all 11 units implemented and committed; awaiting the human run and the
flaky-test fix.

## Commits (10, off `6408996`)

| Commit | Unit |
|---|---|
| `e84858b` | WU1 `Seal.Providers.Decision` |
| `23abae3` | WU2 `[decision]` config + `resolveDecision` |
| `506925f` | WU3 pure candidates / ranking / trimming |
| `74f20b9` | WU4+WU5 route + dispatch arm + production wiring |
| `ba316c5` | WU6 `core/api/suggest.ts` + cancellable request |
| `6dcdca4` | WU7+WU8 pure merge logic + asking store |
| `eab60cc` | WU9+WU10 marker, live region, page wiring |
| `7fa6bbd` | Cross-unit fix: `none` agent as state, not id |
| `b5b3d6a` | WU11 knowledge base (9 learnings) |
| `d3a9550` | chore: ignore `.build-logs/` |

## Gate evidence (orchestrator-run)

- Haskell **6110 examples, 0 failures, 44 pending** (the 44 pendings are
  pre-existing live-service guards; this feature adds one, the live Ollama one).
- `hlint src/ test/` ⇒ **No hints**.
- Frontend **203 files / 2390 tests**; oxlint **0 warnings / 0 errors**; `tsc --noEmit` clean.
- New specs: `DecisionSpec` 56 examples, `SuggestCandidatesSpec` 50,
  `SuggestApiSpec` 17 (`--match "Seal.Gateway.Suggest"` = 67).
- **Mutation-proven non-vacuity** for WU3 (`qwen3:8b`, SCP strip), WU4 (feature-off ⇒
  zero calls), WU6 (unknown-key drop, wrong-typed skip), WU7 (`>= 5` threshold),
  WU8 (`clearAll` merge), `none`-agent mapping, and **Done-when 8** (reverting
  `NewSessionPage.tsx` to `main` fails the headline test).

## Not run — requires a human

**WU11.3's human run.** No test can establish that the guesses are *right*. Needs a
real `[decision]` config and a person: type a genuine task, confirm repo/agent/model
are correct, clear one and confirm the remembered value returns, hand-change one and
confirm no later guess overwrites it.

## Open item: intermittent full-suite failure (pre-existing)

`make check` is red ~1 run in 4 on three defects in files this branch does not touch:
`RemoteSpec.hs:70` (property asserts `-c` is absent, but the command is appended
verbatim, so a generated `"-c"` legitimately appears), `SendSpec.hs:955` (waits for
`seal.log` to exist, then reads it before the line is written), `NewSpec.hs`
(`listSessions` sees more sessions than the case minted).

Proved pre-existing: a worktree at `6408996` ran the full suite **5/5 clean**; all
three pass in isolation (0/6 alone); `git diff 6408996..HEAD` over those files is
empty. They surface now because this branch adds 124 examples, making the suite
heavier.

**Operator decision: hand off to a separate top-level agent** on branch
`test/fix-flaky-isolation` (off `main`), with a worktree at `/tmp/flaky-tree`.
Target: 10/10 consecutive green full-suite runs. That session was still running
when this note was written; check `/tmp/flaky-tree` and the branch's PR.
**This PR merges after that lands and it rebases green.**

## Findings raised by review, all fixed and mutation-proven

- **WU3 FAIL**: single-colon model ids dropped (`qwen3:8b`) — would have emptied the
  model field for the keyless local-Ollama case. SCP `git@host:path` mangled into an
  unusable URL. `rankCandidates` registration term hard-wired to `0.0`. Two vacuous
  tests (`f x == f x`; a value compared to itself).
- **WU6 FAIL**: strictness only inside `suggestions`; a numeric `skipped` reason was
  silently dropped, with a test pinning that wrong behaviour.
- **WU7 FAIL**: the "four words" test used a five-word input.
- **Cross-unit**: the server's synthetic `none` agent candidate was written by the
  client as `agentId: "none"`.
- **WU8 (self-caught)**: `clearAll` replaced rather than merged `cleared`.

## Incidents worth remembering

1. The reviewer def id is `wu-adversarial-reviewer`; I first used
   `gate--wu-adversarial-reviewer` and five reviews silently never ran.
2. Every coder subagent hit the 90-turn cap; I completed WU3, WU4, WU5, WU8 myself.
3. WU5's first draft used `unsafePerformIO` for the manager (plan-forbidden);
   replaced with the two pure `SetupDeps` fields.
4. One commit swept in another unit's staged files; fixed with `reset --soft` +
   re-staging (unpushed, no force-push).
5. `--match` selects hspec *describe* strings: a wrong pattern reports
   "0 examples, 0 failures", a green run that executes nothing. Always check the count.

## Next step

1. Wait for `test/fix-flaky-isolation`; rebase this branch onto it.
2. Confirm a green `make check` (repeat if needed — it must be reliably green, not
   lucky).
3. Operator does the human run.
4. `gh pr ready 401`.
