# Session Handoff — context-window warning (WU-5 remaining)

> **Update (post-review)**: WU-4's adversarial review returned FAIL on coverage
> only — every behaviour was correct, but four DoD items were unasserted. All
> four are now closed in commit `93a37bf` (full response JSON, null at the
> route, all five refusal kinds leave the file unchanged, and the frontend
> `context-changed` decode test). `make check` green at 6046 tests. **WU-4 is
> complete; only WU-5 remains.**

**Date**: 2026-12-06
**Branch**: `web/context-window-warning` (7 commits off `main` @ `53bbd9c`)
**State**: `make check` green — 6046 tests, 0 failures, hlint clean.

## Read these first, in this order

1. `docs/superpowers/requirements/2026-12-06-context-window-warning-requirements.md`
   — **approved and frozen**, with the five accepted defaults recorded in its
   header. Do not reopen it.
2. `docs/superpowers/specs/2026-12-06-context-window-warning-design.md` (Rev 2)
   — gate-cleared, §0 is the design-gate triage.
3. `docs/superpowers/plans/2026-12-06-context-window-warning-plan.md` — the
   plan of record. **WU-5 is at §"WU-5 — the Context page, and one end-to-end
   run"**; read its DoD list carefully, it is the specification.
4. `docs/context/execution-state.md` — phase tracker.

## What is done

| WU | What | Commits |
|---|---|---|
| WU-1 | `[context] warn_at_percent` (1..100, default 80), `resolveContextThreshold`, the AST-level `contextSectionMalformed` probe, the boot warning in `runServeMainInner` | `c36c8b0`, `a17c813`, `c53413b` |
| WU-2 | `contextWarning` / `renderContextWarning` / `compactCount` in `Seal.Agent.ContextTruncation` | `88f14d4` |
| WU-3 | Warn once at turn end: `markContextWarned` in `StreamBroker`, `contextWarningNotice` in `Broadcast`, `announceContextWarning` + the call in `TurnEngine`'s bracket | `b3fc4bb` (order test first), `4b7a786` |
| WU-4 | `GET`/`PUT /api/settings/context`, `ChangedContext` frame, frontend decode | `f19a55f` |
| WU-4 review fixes | The four coverage gaps the adversarial review found | `93a37bf` |

## What remains: WU-5 only

The Context settings page + one e2e spec. Full DoD in the plan. Summary:

**New files**
- `frontend/src/core/api/context.ts` (+ `context.test.ts`) — `ContextSettings`
  type, `getContextSettings`, `putContextSettings`. Copy
  `core/api/attachments.ts`'s decoders.
- `frontend/src/core/settings/context.ts` (+ test) — `createContextPage`.
  **Copy `createAttachmentsPage` but NOT `createAttachmentLimits`**: that shared
  lazy source exists only because every composer reads the attachment limits.
  The threshold has exactly one consumer (the page), so the extra state machine
  would have no second caller.
- `frontend/src/ui/settings/ContextPage.tsx` (+ test) — copy
  `AttachmentsPage.tsx:13-84`.

**Edited**
- `frontend/src/core/routes.ts` — `SettingsSection` + the `SETTINGS` array.
- `frontend/src/core/routes.test.ts` — its round-trip list enumerates sections
  by hand.
- `frontend/src/ui/settings/SubNav.tsx` — `settings('context', 'Context', 'Sessions')`
  immediately after Attachments.
- `frontend/src/ui/settings/SettingsPage.tsx` — one arm.
- `frontend/e2e/04-settings.spec.ts`, `frontend/e2e/fake-ollama.ts`.

**The five copy slots** (all from design §9 — the last one is the only place a
person learns what the number means and that it fires once):
| Slot | Text |
|---|---|
| h2 | `Context` |
| purpose (`t-meta`) | `Warn when a session's context is nearly full.` |
| field label | `Warn at (% of the context window)` |
| hint | `From 1 to 100 percent. Default 80 percent.` |
| trailing note | `Warning: the session is at or above this share of the model's context window, once per session.` |

**The e2e fixture needs TWO changes**, both verified:
- `fake-ollama.ts:151` hardcodes `prompt_eval_count: 10, eval_count: 20` (30
  tokens — below even the smallest window). Add an optional usage override
  defaulting to today's numbers so existing specs are untouched.
- `/api/tags` advertises only `fake:latest`, which matches no window-table
  prefix ⇒ window 0 ⇒ never warns. Name a **table-known** model id on the
  session — `llama3-e2e` hits the `"llama3"` arm ⇒ window **8192** (the smallest
  in the table, so cheapest to cross). At 80% that needs ≥ 6554 usage tokens.
  Assert the session's model reads back as `llama3-e2e`, or the window guard
  silently wins and the spec passes for the wrong reason.
- Set a **non-default** threshold (e.g. 10) through `PUT /api/settings/context`
  before the turn, so the spec proves a changed value takes effect without a
  restart.

**WU-5's gate is `make check` AND `make coverage`** — the frontend coverage
thresholds (lines 90 / branches 76 / functions 86 / statements 86) are enforced
only by `make coverage`, which is NOT part of `make check`.

## Traps already paid for — do not re-learn these

1. **`Toml.dioptional` demotes a type mismatch to "absent."** Documented in
   `Config/Migrate.hs:25` and `:261-262`. That is why `contextSectionMalformed`
   exists. It must handle **three** spellings: `[context] warn_at_percent = 60`
   (a pair inside the table), `context.warn_at_percent = 60` (a two-piece key in
   `tomlPairs` — it never becomes a table), and `[context.warn_at_percent] …`
   (the key became a sub-table). And the `inTable` branch must check the table
   name, or a `warn_at_percent` in *another* section refuses the whole config.
2. **`sdBroker` is `Nothing` by default in `SendSpec`'s harness.** A test that
   does not set it observes no activities and passes vacuously.
3. **`Usage 0 0` means "never measured"** — `sefTokensUsed` is `Nothing`, so no
   warning. A test of the warning needs a provider that reports real usage
   (see `MeasuredProvider` in `SendSpec.hs`).
4. **The model comes from `session.json`, not the resolver.** `seedSession`
   writes `llama3.2` (window 8192), so an "unknown window" test must write its
   own session meta.
5. **Two sends reach a subscribed channel**, not one: the reply, plus the
   cross-channel mirror of the user's own message (`"[web] hello"`).
6. **`runApiTestLocal` already wraps its body in ONE example** (`it "local"`), so
   assertions inside it are sequential, not separate `it`s.
7. **The percentage must round half up** to match the web status bar:
   `(2*used*100 + window) div (2*window)`, exact for odd windows. Flooring shows
   80% in the notice and 81% in the bar at 161000/200000.
8. Every edit in this session that went wrong went wrong because of a large
   `str.replace`/splice. **Use `FILE_PATCH` against a precise anchor.**

## Known gaps, recorded rather than hidden

- **The boot warning has no unit test.** `ServeWiringSpec.hs:5-6` documents that
  `runServeMainInner`'s wiring is unreachable from tests. It rests on being one
  `logIO` line beside an already-exercised boot log (`Serve.hs:219`). Manual
  verification step 10 covers it.
- **PRE-EXISTING, not fixed**: `[attachments]` has the same `dioptional` hole
  (`max_file_mb = 1.5` is silently dropped). Worth its own issue.
- **PRE-EXISTING, not fixed**: under `mode = "none"` a local same-UID process can
  PUT settings (no `Origin` from curl). Identical for attachments today.
- **WU-4's adversarial review is CLOSED.** It found no behavioural bug — every
  DoD was implemented correctly — but four assertions were missing. All four
  are fixed in `93a37bf`. Nothing is outstanding on WU-4.

## Before the PR

1. `make check` **and** `make coverage` green.
2. Run the plan's §"Verification beyond the unit tests" manually — specifically
   steps 1–3 (web, Telegram, Signal) and step 9 (ask + warning). The PR is not
   ready until a **human has run** at least those; "the tests pass" is a
   different claim.
3. Run `self-reflect` and commit the knowledge updates into this branch.
4. PR body: write **User impact** first. Note the deliberate divergences —
   requirement 8 warns at startup *as well as* per turn (`[attachments]` does
   not), and the `[context]` decode is strict where the rest of the file is
   lenient.
5. `--body-file .github/pull_request_template.md`, never `--fill`. `Closes #NN`.
