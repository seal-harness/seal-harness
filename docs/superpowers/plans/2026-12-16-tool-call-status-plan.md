# Tool-call success and failure in the status bar — Implementation Plan

**Design**: `docs/superpowers/specs/2026-12-16-tool-call-status-design.md`
**Requirements**: `docs/superpowers/requirements/2026-12-16-tool-call-status-requirements.md` (frozen, operator-approved 2026-12-16)
**Branch**: `web/tool-call-status-468`
**Date**: 2026-12-16
**Issue**: #468
**Plan Review Gate**: round 1 — 1 FAIL (fixed), 2 reviewers never completed; see "Gate status" at the end

Method: strict TDD per unit. Each unit's RED test is written and **run against
the pre-unit tree, with the recorded failure in the commit message**, before its
implementation. A unit's commit is green: any unit that widens a signature also
updates every call site in the same commit, and its Files list names them.

## Starting facts, verified during design (not assumptions)

Do not "correct" these from memory.

| Fact | Verification |
|---|---|
| The transcript window is 50 entries and is replaced wholesale on scroll | `frontend/src/core/transcript/load.ts:7` (`FIRST_LOAD = 50`); the token-count plan's root cause |
| A non-zero exit arrives as `is_error = false`, with `[exit code: N]` appended | `src/Seal/Tools/Exec/Types.hs:357-373`, `formatExitResult` |
| The frontend treats a non-zero exit as a failed step | `frontend/src/core/transcript/tools.ts:140` (the rule), `steps.ts:106` |
| An aborted call **does** produce a result: `Left ToolAborted` → `CbToolResult … True`, and its text is exactly `renderToolError name ToolAborted` | `src/Seal/Tools/Exec/Timeout.hs:75`, `src/Seal/ISA/Dispatch.hs:146`, `src/Seal/Tools/Timeout.hs:151`, `src/Seal/Agent/Loop.hs:774-776` |
| A denied call and a repeat-blocked call both become `CbToolResult … True` | `Loop.hs:768-775` (`RvBlock` arm, `Left denyMsg` arm) |
| Results ride the next **request** entry, and the aborted batch the **stopped response** entry | `Loop.hs:721` (normal), `Loop.hs:699` (aborted) |
| `erMeta` is the entry's extensible metadata map and is omitted when empty | `src/Seal/Transcript/Entries.hs:185`, `:209` |
| `harnessPayload` projects only its named keys, so a new `erMeta` key does not reach the transcript viewer | `src/Seal/Transcript/Reconstruct.hs:243-255` |
| `sessionEntryFactsFast` already reads all of `entries.jsonl` once per session | `src/Seal/Gateway/Transcript.hs:1067-1085` |
| `sessionInfoJsonWithSnippet` is the one builder behind `/api/sessions`, `/api/sessions/archived` and the WS `lists` snapshot | `SessionJson.hs:151-158` → `API.hs:500,508`, `ListsSnapshot.hs:74-76` |
| A decode throw drops the **whole lists frame** | `session.ts:117` (`arr(sessionInfo)`) + `liveLists.ts:89` (swallows) |
| `StatusBar` has **two** render branches and an early `return null` | `StatusBar.tsx:30` (offline), `:34` (guard), `:35-42` (normal) |
| The test-suite depends on the library, so a new module must be **exposed** | `seal-harness.cabal:481-500` (`build-depends: seal-harness`) |
| `-Wall -Werror` makes an unlisted home module fatal | `seal-harness.cabal:41` |
| `requestMeta`'s exact map is asserted | `test/Seal/Agent/LoopSpec.hs:364` |

## File-scope discipline

Each unit declares every file it may touch. Anything outside is a scope
violation.

`seal-harness.cabal` and `test/Main.hs` are merge hotspots. Each gets **one edit
per module registration**, in the unit that introduces that module (U1 only) —
one line each. They are rebased before the PR.

---

## U1 — `Seal.Transcript.ToolTally` (pure, Haskell)

**Files**: `src/Seal/Transcript/ToolTally.hs` (new), `seal-harness.cabal`
(`exposed-modules`, beside `Seal.Transcript.Entries:159`), `other-modules`
(beside `Seal.Transcript.ToolPairingSpec:625`), `test/Main.hs` (import beside
`:177`, spec entry beside `:499`), `test/Seal/Transcript/ToolTallySpec.hs` (new)

**API** (design §1.1):

```haskell
data ToolTally = ToolTally { ttOk :: !Int, ttFailed :: !Int } deriving stock (Eq, Show)
tallyOf       :: Set ToolCallId -> [ContentBlock] -> [ContentBlock] -> ToolTally
withTally     :: ToolTally -> Map Text Value -> Map Text Value
tallyFromMeta :: Map Text Value -> Maybe ToolTally
exitCodeAt    :: Text -> Maybe Int
```

**RED**: `ToolTallySpec`
- Pairing is **by `cbId` within the batch** — two uses, results given in the
  reverse order, still pair correctly (catches a positional zip).
- A use with no result of its id is counted neither way; a result with no use
  is ignored.
- `ASK_HUMAN` and `SHOW_HUMAN` are not counted (a `CbToolUse` of either name
  with its result).
- Every other name is counted, whatever it is (e.g. `PING`, `SETUP_REPO`).
- **An interrupted call is skipped**: a `cbId` in the `interrupted` set is
  neither ok nor failed — and the calls beside it in the same batch still
  count. A call whose id is **not** in the set counts normally even if its text
  says it was aborted (no text matching).
- `is_error = True` counts failed; `is_error = False` counts ok.
- `[exit code: 2]` with `is_error = False` counts **failed**; `[exit code: 0]`
  counts ok; trailing whitespace / newline after the bracket counts as a match;
  the digits are read with `readMaybe` (no partial `read`).
- `exitCodeAt`: a text that does not end with the bracket → `Nothing`; a
  bracket that is not the last line → `Nothing`; `[exit code: 0]` → `Just 0`.
- `withTally` writes **nothing** when `ttOk + ttFailed == 0` (the map is
  returned unchanged, so `Map.empty` stays `Map.empty`).
- `withTally` then `tallyFromMeta` round-trips (QuickCheck over bounded
  non-negative counts).
- `tallyFromMeta` is **total**: missing key, non-object, non-integer, a negative
  count, an extra key — each yields `Nothing`, never an exception.

**GREEN**: the four functions and the type. No IO, no module cycle
(`ToolTally` imports `Providers.Class`, `Core.Types`, `Data.Aeson`,
`Data.Map.Strict`, `Data.Set`, `Data.Text` — nothing from `Seal.ISA`).

**DoD**: `make check` green; `ToolTallySpec` fails on the pre-change tree
(module absent); module registered in cabal and `test/Main.hs`.

---

## U2 — the loop records the tally

**Files**: `src/Seal/Agent/Loop.hs`, `test/Seal/Agent/LoopSpec.hs`

**Change**: `results <- mapM dispatchOne toolUses` (`Loop.hs:669`) currently
returns only the result blocks; the interrupted ids are lost when `dispatchOne`
flattens `Left e` to `show e` text (`Loop.hs:775`). So `dispatchOne` returns
the pair `(ContentBlock, Bool)` — the block, and whether the call was
interrupted: `True` when the dispatch error is `ExecFailed txt` with
`txt == renderToolError name ToolAborted` (`Seal.Tools.Timeout:151`, built at
`Dispatch.hs:146`/`:196`), `False` otherwise. `results` keeps its list of
blocks for the conversation (`fst`-ing the pairs at `Loop.hs:684`, `:706`, and
the second clause `dispatchOne other = pure other` at `Loop.hs:948` becomes
`pure (other, False)` — the change is local to this module, no other caller);
`interrupted` is the set of ids so marked.

Both results writes then build the entry's meta with
`withTally (tallyOf interrupted toolUses results) Map.empty` in place of
`Map.empty` — the normal request entry (`Loop.hs:721`) **and** the aborted
stopped entry (`Loop.hs:699`).

`withTally` must **not** be folded into `requestMeta` (`Loop.hs:178`) —
`LoopSpec.hs:364` asserts that function's exact map, and the tally belongs to
the results entry, not to the request envelope.

**RED**: `LoopSpec`
- A turn whose model asks for two tools — one succeeds, one fails — writes the
  results request entry with `erMeta["toolCalls"] == {"ok":1,"failed":1}`
  (find the entry: `EKRequest`, `isNothing erEnvelope`, and it carries the
  results).
- A turn whose only tool is `ASK_HUMAN` writes **no** `toolCalls` key on any
  entry.
- A turn aborted mid-flight with one completed call and one interrupted call:
  the stopped entry's `erMeta["toolCalls"]` is `{"ok":1,"failed":0}` — the
  completed call counts, the interrupted one is not counted at all (not even as
  a failure).
- A denied call (autonomy `Supervised` + rejection) counts as failed.
- A repeat-blocked call counts as failed. What that takes: `repeatScope` is only
  `SESSION_MANAGE` and `SESSION_GET` (`Seal.ISA.RepeatDetect:93-94`) and the
  4th identical call is the one blocked (`Loop.hs:767-769`), so the script needs
  four identical in-scope calls with a fresh `aeRepeatTrack`. No LoopSpec case
  exists for this path today — this is the first, so it may need a small
  fixture of its own.

**GREEN**: the two `withTally` calls (`Loop.hs:721`, `Loop.hs:699`).

**DoD**: `make check` green; the five cases above observed red first;
`LoopSpec.hs:364` still passes unchanged.

---

## U3 — the gateway reads and sends it

**Files**: `src/Seal/Gateway/Transcript.hs`, `src/Seal/Gateway/SessionJson.hs`,
`test/Seal/Gateway/TranscriptSpec.hs`,
`test/Seal/Gateway/MachineDisplaySpec.hs`, `test/Seal/Gateway/ApiSessionsSpec.hs`

**Change**:
- `SessionEntryFacts` gains `sefToolCalls :: Maybe ToolTally` (§2), filled in
  `sessionEntryFactsFast` from the same `es` parse — one `foldl'`, **no second
  file read**.
- `sessionInfoJson` emits `"toolCalls" .= sefToolCalls facts` (`null` when
  `Nothing`).
- **Two construction sites stop compiling** when `SessionEntryFacts` gains a
  sixth field, and both are in scope for U3:
  - `test/Seal/Gateway/MachineDisplaySpec.hs:120` — the `noFacts` record literal;
  - `src/Seal/Gateway/Transcript.hs:1072` — the **positional**
    `SessionEntryFacts Nothing Nothing Nothing Nothing Nothing` on the
    no-`entries.jsonl` branch. It gains a sixth `Nothing`, and the plan's U3
    File list already names `Transcript.hs`.

**RED**
- `TranscriptSpec`: two entries carrying tallies sum; one entry with none →
  `Nothing`; no `entries.jsonl` → `Nothing`; a malformed `toolCalls` value in
  the file → that entry contributes nothing, no crash.
- `TranscriptSpec` (beside `:273-285`): `reconEntryToFrontend`/`harnessPayload`
  does **not** surface `toolCalls` on the wire payload (the §6 claim).
- `ApiSessionsSpec` (beside the `tokensTotal` cases at `:229-230`, `:313`):
  `GET /api/sessions` carries `"toolCalls": {"ok":…,"failed":…}`; `null` when
  none. No `SessionJson` spec exists, so this is its home.

**GREEN**: the field, the projection, the `noFacts` line and the positional
`Nothing Nothing …` at `Transcript.hs:1072`.

**DoD**: `make check` green; red-first per case; a second read of
`entries.jsonl` is **not** added (grep the diff for `readFileTextStrict`).

---

## U4 — the frontend wire and the arithmetic

**Files**: `frontend/src/core/wire/session.ts`,
`frontend/src/core/sessions/toolCalls.ts` (new),
`frontend/src/core/wire/session.test.ts`,
`frontend/src/core/sessions/toolCalls.test.ts` (new)

**Change**:
- `ToolCalls = { ok: number; failed: number }`; `SessionInfo.toolCalls?: ToolCalls | null`
  (optional — the repo's convention, so the ~10 existing `SessionInfo` fixtures
  compile unchanged).
- A **lenient** `toolCalls` decoder: two non-negative integers, anything else
  `null` — never a throw (§3).
- `shareText(n, total)` and `toolCallFigures(t)` in `core/sessions/toolCalls.ts`.
- **Amendment A1 (2026-12-17): the bar shows counts.** `ToolCount.text` is the
  count (`String(n)`), the count and share live in the tooltip —
  `${n} of ${total} tool calls succeeded (${pct})`. `shareText` is unchanged and
  now feeds the tooltip.

**RED**
- `session.test.ts`: decoded; absent → `null`; **`-1`, `2.5`, `'3'`, `NaN`, a
  non-object each → `null`, not a throw**; and a whole `lists` frame holding one
  session with a bad `toolCalls` still decodes, that session's figure `null`,
  the others intact.
- `toolCalls.test.ts`: `shareText` — `0` → `0%`; `n === total` → `100%`; `1/300`
  → `<1%` (not `1/200`, which is `1%`); `199/200` → `>99%`; a middle value;
  `toolCallFigures` gives the counts as text, the count-with-share tooltips, a
  zero count on either side, and `null` for `null` and for `{ok:0, failed:0}`.

**GREEN**: the type, the decoder, the two functions.

**DoD**: `npm test` green; coverage thresholds (`npm run coverage`) still met —
every `shareText` branch and the lenient decoder's reject path have a case.

---

## U5 — the status bar shows the figures

**Files**: `frontend/src/ui/session/StatusBar.tsx`,
`frontend/src/ui/session/SessionPage.tsx`, `frontend/src/styles/app.css`,
`frontend/src/ui/session/StatusBar.test.tsx`

**Change**:
- `StatusBar` gains `toolCalls?: ToolCalls | null`; when `toolCallFigures` is
  non-null it renders one group: the `Tools` label, a green check with the
  success count, a comma, a red cross with the failure count — `Tools ✓ 33, ✗ 1`
  (amendment A1). Each count carries an `aria-label` saying what it counts.
- **Both** render branches carry them (`:30` offline, `:35-42` normal), and the
  `:34` guard gains `&& !tally`.
- `SessionPage` passes `toolCalls={session?.toolCalls ?? null}`.
- `app.css`: `.tally-group` (one nowrap inline-flex group so the bar's 16px gap
  does not split it), `.tally` (icon beside its number), `.tally-label`,
  `.tally-sep`.

**RED** (`StatusBar.test.tsx`)
- Both counts render, green and red, under the `Tools` label, in the normal
  branch; no `%` appears in the bar.
- The same in the **offline** branch (`offlineSince` set).
- `toolCalls` `null` or `{ok:0,failed:0}` → neither figure, and the bar is as
  before.
- **A session whose only figure is the tally still renders the bar** (the `:34`
  guard) — a connected, idle session with no context/tokens/age.
- The tooltips are the two strings.
- **The figure does not depend on the loaded window**: the same session fact
  yields the same text with >50 rows of transcript around it (Done-when 2).

**GREEN**: the prop, the two spans, the guard, the CSS rule.

**DoD**: `npm test` green; `npm run lint` clean (no HTML strings, exact pins).

---

## U6 — end to end

**Files**: `frontend/e2e/22-composer.spec.ts`

**RED**: a `tool:` turn (the fake provider answers with `HARNESS_LIST` and
`NO_SUCH_TOOL`, i.e. 1 ok + 1 failed) shows `Tools ✓ 1, ✗ 1` in `.statusbar`
(the counts as amendment A1 asks), and both survive a `page.reload()`.

**GREEN**: no production change expected — this verifies U2–U5 across the wire.

**DoD**: `make e2e` green; no existing e2e assertion weakened
(`sameFacts.ts:148` and `10-same-facts.spec.ts:87` are unanchored and keep
passing).

---

## Done-when → plan item

| Requirements Done-when | Covered by |
|---|---|
| 1 — both figures with the check/cross, green/red | U5 (`StatusBar.test.tsx`: text + colour class) |
| 2 — the whole session's; scrolling/reloading/loading earlier does not move them | U3 (`sefToolCalls` sums **every** entry's tally from the full `entries.jsonl` read, not a window) + U5 (the bar's figures come from the `toolCalls` prop alone) |
| 3 — a session with no tool calls shows neither | U5 (`toolCalls` `null` / `{ok:0,failed:0}`) |
| 4 — all succeeded shows the count with a `0`; all failed shows `0` and the count | U4 (`toolCallFigures` counts, amended by A1) |
| 5 — a non-zero exit counts as failure | U1 (`exitCodeAt`, `[exit code: 2]` fails, `[exit code: 0]` does not) |
| 6 — `ASK_HUMAN`/`SHOW_HUMAN` not counted | U1 (skipped by name) |
| 7 — `<1%` and `>99%` edges (now in the tooltip) | U4 (`shareText` at `1/300`, `199/200`) |
| 8 — tooltip gives the percentage and the counts | U4 (the strings), U5 (rendered as `title`) |
| A1 — the bar shows `Tools` and the two counts | U4 (`ToolCount.text`), U5 (the group and label) |
| 9 — a gateway that sends no tally leaves the bar unchanged | U4 (absent → `null`, lenient decoder), U5 |
| 10 — no new per-session read | U3 DoD (one `foldl'` over the existing parse; the diff adds no `readFileTextStrict`) |

## Verification

- `make check` (build + Haskell tests + hlint + frontend test + lint) green.
- `cd frontend && npm run coverage` green (the core threshold is gated).
- Manual, with `make serve`: open a session that has run tools — both figures
  show; hover gives the counts; scroll and reload leave them unchanged; open a
  session with no tool calls — neither figure appears.

## Rollback

Additive and independently revertable: the wire field is one optional field, the
stored key is one `erMeta` entry, and the UI ignores a missing field. Old
entries simply lack the key. Nothing is migrated, so nothing has to be undone.

## Gate status

The Design Review Gate did not complete (3 of 5 reviewers ran: Architect, PM,
CTO — all NEEDS_REVISION, all blockers fixed; Designer and Security crashed on
the host `askpass` lock, their axes covered by the orchestrator — see the
design's §7).

**Plan Review Gate, round 1** (three fresh reviewers):

| Reviewer | Verdict | Outcome |
|---|---|---|
| Scope & Alignment | **FAIL** | one blocker: the aborted batch was dropped whole, contradicting "Counted: every tool call the agent made". Fixed — `dispatchOne` reports `ToolAborted`, `tallyOf` skips exactly that id, the completed calls still count (§1, U1, U2) |
| Feasibility | crashed (`askpass: resource busy`) | orchestrator pass: two citations in these docs were wrong (`FIRST_LOAD` is `load.ts:7`, the failure rule is `tools.ts:140`) — corrected |
| Completeness | timed out (600 s) | orchestrator pass, after the Scope fix: found the **second** construction site of `SessionEntryFacts` (`Transcript.hs:1072`, positional `Nothing Nothing …`), added the Done-when → plan mapping table, and noted the repeat-blocked test needs a fresh `aeRepeatTrack` and four identical in-scope calls (`RepeatDetect:93-94`) |

Round 1 therefore has **no PASS from an independent reviewer**. Completeness
was re-spawned on the revised plan and **timed out again at 600 s**; the
sub-agent runtime is not usable in this session (two different failure modes:
the `askpass` host lock and 600 s timeouts). The three axes were each covered
by an orchestrator pass instead, with the findings above.

**The gate has not passed.** Its independent-completeness and
independent-feasibility verdicts are still owed; the operator has chosen to
proceed on the orchestrator's own passes, which is recorded here rather than
papered over.
