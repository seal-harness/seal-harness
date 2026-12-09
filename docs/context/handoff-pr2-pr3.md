# Handoff — agent-usable session search, PR-2/PR-3 (subagent-driven)

**Read this file, then execute the plan at
`docs/superpowers/plans/2026-12-01-session-search-plan.md` using
subagent-driven development, starting at WU-3.**

**Branch**: `session-search/agent-usable-requirements`
**Last green commit**: `0e35589` — `make check` green (5355 examples, 0 failures,
hlint: No hints)
**Working tree**: clean except this handoff's own `docs/context/execution-state.md`
edit. `Esc.hs` untracked at repo root is an unrelated scratch file — not ours,
safe to delete.

---

## What is DONE (do not redo)

| Artifact | State |
|---|---|
| Requirements | `docs/superpowers/requirements/2026-12-01-session-search-agent-usable-requirements.md` — frozen, operator-approved (5 defaults recorded in the doc) |
| Design | `docs/superpowers/specs/2026-12-01-session-search-design.md` — rev 15. Four gate rounds, ~95 findings, all triaged in its §11 |
| Plan | `docs/superpowers/plans/2026-12-01-session-search-plan.md` — 6 WUs, 3 PRs |
| **WU-1** | `50d0591` — `Seal.Agent.Injection` (marker owner + classifier) |
| **WU-2** | `0e35589` — `readConvIndexed` |

**PR-1 is complete and green.** WU-1 + WU-2 touch nothing in
`Seal.Session.Search` (verified: `ConvIndex.hs` has no `Seal.Session.*` import;
`ContextTruncation.hs` imports only `Seal.Providers.Class`). It can be opened as
its own PR immediately if desired.

## What to do

Execute **WU-3, then WU-4, WU-5, WU-6** using **subagent-driven development**:
one fresh coder subagent per work unit, then the orchestrator independently runs
validation (`make check`) and spawns a **fresh** adversarial reviewer before
committing each unit. Do not self-certify. Do not use `--no-verify`.

### Operator decisions already made (binding — do not re-litigate)

1. **`SECRET_MANAGE` argument exposure is OUT OF SCOPE.** Filed as issue **#381**.
   The design only ensures search adds no *new* oracle over that data (§5.3 pins
   the match unit to what `get` renders).
2. **Three PRs**, not two: PR-1 = WU-1+WU-2 (done); PR-2 = WU-3 + handle
   widening; PR-3 = WU-4/5/6.
3. `limit` counts **sessions**, not rows (design §6.1 operator note).
4. `channel` accepts an open set, not the frozen four-value enum (§6.1 note).
5. `idleWakeText` changed `"."` → `"[harness: idle wake]"` (§3.4; needed so
   `from: user` can exclude the synthetic wake without hiding a real `"."`).

---

## ⚠️ KNOWN DEFECTS IN THE PLAN — FIX THESE BEFORE/AS YOU EXECUTE

The Plan Review Gate returned **FAIL from all three reviewers** (Feasibility,
Completeness, Scope). Their findings were not yet applied to the plan document.
**Read them — they are all real, and most are cheap.** The three most important:

### P1 (Feasibility) — WU-3 is under-scoped; PR-2 does not compile as written
Widening `ssbSearch` breaks its only call site,
`src/Seal/ISA/Ops/Session.hs:399` (`ssbSearch searchBackend paths q archived`),
but the plan says WU-3 touches `Session.hs` for `renderBlock = snippetText`
**only**. **Also**: WU-3 is the only WU with no `make check` green DoD row — the
unit with the widest compile cascade is never committed to building green.
→ Add `Session.hs`'s `handleSearch` call site to WU-3's file scope, and add a
`make check` green DoD to WU-3.

### P2 (Feasibility + Completeness) — WU-3 DoD 1 is vacuous
`snippetText b == renderBlock b` is definitional once
`renderBlock = snippetText`, so it can never fail — exactly what
`CONTRIBUTING.md` rejects. It also needs `renderBlock`, which is private.
→ Replace with a real assertion: golden output for each of `snippetText`'s four
`ContentBlock` constructors (including empty content and `[tool error]`), in
`SearchSpec`.

### P3 (Completeness) — DoD 2's handoff and cron cases are absent from the plan
Design §6.2 step 4 requires `sqFirstMessageHarness = True` when it is **a child
transcript OR `smChannel ∈ {"agent","cron"}`**. Handoff sessions are *top-level*
(`smParent = Nothing`) and cron prompts are model-authored — this is the defect
round 1 called a blocker. The plan never mentions `sqFirstMessageHarness`,
`handoff`, or `cron`, and WU-6 says "the **nine** classes" where design §7b lists
**eleven** (10 = handoff, 11 = cron).
→ Add the channel-keyed plumbing and both fixtures.

### Other plan-gate findings (all real, all cheap)

- **No benchmark harness exists.** `seal-harness.cabal` has no `benchmark`
  stanza and no criterion/tasty-bench dep, no WU lists a benchmark file, and a
  200-session/50 MB seed conflicts with CONTRIBUTING's sub-second suite. Either
  add a stanza or restate WU-3 DoD 20 as a measured manual run (§7b already has
  one) — do not leave it as an unrunnable DoD.
- **The fixture script cannot use `encodeConvLine`** — it is Haskell-only and
  the `seal` binary has no line-emitting subcommand. Have the script emit JSONL
  directly (shape is in design §7b) and say so; the anti-drift guarantee is
  lost, which is acceptable for a fixture.
- **WU-4 DoD 7 depends on work no WU owns**: gating child enumeration on
  `include_children` lives in `handleSearch` (`Session.hs:400`, currently
  unconditional), which is WU-5's territory. Assign it explicitly.
- **WU-1 DoD 4 contradicts WU-1 DoD 6** — but WU-1 is already done, so this is
  moot; noting it so you don't "fix" the finished unit.
- **`IndexCorrupt` / unreadable transcript have no plan item.** Add
  `IndexCorrupt ⇒ Left` to WU-2's tests (WU-2 is done — check whether the
  existing `ConvIndexReadSpec` already covers it; it covers missing index and
  torn tail, not corrupt) and give `shUnreadable` a producer test in WU-3.
- **No reply byte-budget DoD.** Design §6.3 pins
  `searchRenderBudgetBytes = 12288`; no WU implements or tests it.
- **Scope reviewer's one blocking finding**: WU-5 DoD 13 registers
  `sessionManageOp` in the child registry, which also makes `action=new`
  reachable by a sub-agent (`Session.hs:582` returns `Right ()` for `SessNew`).
  Design §3.4 says: register a **search-only narrowed** opcode, **or** state the
  grant deliberately. The plan does neither. **Recommend the narrowed opcode** —
  it avoids an unrequested capability widening entirely.

---

## Key implementation facts (verified against source — save the rediscovery)

- `renderBlock` is private in `Seal.ISA.Ops.Session` (export list = 5 opcodes),
  and **`Session.hs:56` already imports `Seal.Session.Search`** — so the engine
  cannot import `renderBlock` back. **The design's fix**: `Search` owns and
  exports `snippetText`; `Session.hs` defines `renderBlock = snippetText`. This
  is a one-line inversion, not a new module.
- `CbToolUse` field order is `(ToolCallId, OpName, Value)` — `cbId`, `cbName`,
  `cbInput` (`Providers/Class.hs:71`). Easy to get wrong.
- `redactMessages :: Set OpName -> [Message] -> [Message] -> [Message]`
  (`Transcript.hs:746`); placeholder is `"<redacted:secret>"` (`:774`). It
  redacts **results only** — `cbInput` is never touched.
- Seed the secret accumulator with **this message's ids ∪ the prior set, BEFORE
  redacting this message** — otherwise a tool-use and its result in the same
  message escape redaction. `redactMessages` builds its id set from the whole
  conversation first; the fold must match that semantics.
- `secretOpcodes = {SECRET_MANAGE}` (`Registry.hs:99-100`). `Registry` does not
  import `Search`, so the engine may import it directly — no need to thread it
  through `SearchQuery`.
- `SessionSearchBackend` must return `(SessionId, SessionHits)` pairs: a bare
  `[SessionHits]` drops the identity the row header needs, and the opcode
  cannot zip positionally because a prefilter may drop sessions.
- `shOtherAuthor` counts **hits** rejected by the author filter. §6.2 step 5's
  drop (`shTotal == 0 && shDescOnly == False`) discards exactly the sessions
  that carry it — a session retained **only** by `shOtherAuthor > 0` must
  survive the drop, render no row, and contribute one to the cross-filter hint.
- `readConvIndexed` and `snippetText` are already done/defined as of WU-2 —
  check `ConvIndex.hs` before writing anything.

## Definition of done for the whole job

- `make check` green on the final commit (build + test + hlint "No hints").
- Every DoD in the plan's WU tables verified, including the plan-gate fixes
  above.
- A human has **run** the change (design §7b): fixtures seeded, Telegram path
  exercised, `from: user` checked via `/call`, a `#N` fed to
  `get around_index`, the fake-secret prefix sweep returning zero hits.
  If `signal-cli` is unavailable, record Signal as **not verified by hand** —
  do not imply otherwise.
- PR opened as **draft** immediately with
  `--body-file .github/pull_request_template.md` (never `--fill`), **User
  impact** written first, and the plan-gate decisions listed in the body.
