# Execution State — New-session field suggestions

<!-- updated: 2026-12-04 -->
**Plan**: `docs/superpowers/plans/2026-12-04-new-session-suggestions-plan.md` (rev 3)
**Branch**: `web/new-session-suggestions` · Issue #400 · PR #401 (draft)

## Progress

| WU | Title | Status | Commit |
|----|-------|--------|--------|
| WU1 | `Seal.Providers.Decision` | **DONE** | `e84858b` |
| WU2 | `[decision]` config | **DONE** | `23abae3` |
| WU3 | candidates/ranking/trimming (pure) | **DONE** | `506925f` |
| WU4 | route + dispatch arm | **DONE** | `74f20b9` |
| WU5 | production wiring | **DONE** | `74f20b9` |
| WU6 | `core/api/suggest.ts` + cancellable request | **DONE** | `ba316c5` |
| WU7 | `core/sessions/suggest.ts` (pure merge) | **DONE** | `6dcdca4` |
| WU8 | `core/sessions/suggestions.ts` (store) | **DONE** | `6dcdca4` |
| WU9 | marker, clear-all, live region, chips | NEXT | — |
| WU10 | page wiring (the red-vs-main test) | PENDING | — |
| WU11 | verification + **human run** | PENDING | — |

## Gate evidence (all orchestrator-run)

- Haskell: **6110 examples, 0 failures, 44 pending**; `hlint`: **No hints**.
- Frontend: **202 files, 2380 tests**; oxlint **0 warnings / 0 errors**.
- Non-vacuity proven by mutation for: WU3 (`qwen3:8b`, SCP strip), WU4
  (feature-off ⇒ zero calls), WU6 (unknown-key drop, wrong-typed skip), WU7
  (`>= 5` threshold), WU8 (`clearAll` merge).

## Findings raised by adversarial review, all fixed

- **WU3 FAIL**: model filter rejected any single colon → `qwen3:8b` dropped →
  the model field would be empty for the keyless local-Ollama case WU11
  depends on. Also SCP `git@host:path` mangled into an unusable URL;
  `rankCandidates` had its registration term hard-wired to `0.0`; two vacuous
  tests (`f x == f x`, and a value compared to itself).
- **WU6 FAIL**: strictness only inside `suggestions` — a numeric `skipped`
  reason was silently dropped and a test *pinned* that wrong behaviour.
- **WU7 FAIL**: the "four words" test used a five-word input, so a `>= 5`
  implementation passed.
- **WU8 (self-caught)**: `clearAll` replaced rather than merged `cleared`, so a
  field cleared individually could be re-filled by a later clear-all.

## Incidents

1. Reviewer def id was `gate--wu-adversarial-reviewer` (wrong); correct is
   `wu-adversarial-reviewer`. Five reviews silently never ran before this was
   caught. Every review since has produced a real verdict.
2. All coder subagents hit the 90-turn cap. I completed WU3, WU4, WU5, WU8
   myself (including writing `SuggestApiSpec.hs` and ~30 compile fixes).
3. WU5's first draft used `unsafePerformIO` for the HTTP manager, which the
   plan forbids; replaced with the two pure `SetupDeps` fields.
4. Commit hygiene: one commit swept in another unit's staged files; fixed with
   `reset --soft` + re-staging (unpushed, no force-push).

## Remaining

- WU9: marker / clear-all / live region / chip restructure (needs `ModelBox`,
   `RepoBox`, `NewSessionPage`, `app.css`).
- WU10: page wiring; its test 1 must fail against `main`.
- WU11: `make check` + **a human run against a real `[decision]` model**; then
  `self-reflect` and `gh pr ready`.
- **Carried from WU7**: the page must carry a mark over when a repeated
  identical answer changes no field, or the summary line blinks off.
