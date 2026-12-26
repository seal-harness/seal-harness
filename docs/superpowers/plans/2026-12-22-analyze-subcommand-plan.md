# `seal analyze` — Implementation Plan

**Design**: [`docs/superpowers/specs/2026-12-22-analyze-subcommand-design.md`](../specs/2026-12-22-analyze-subcommand-design.md) (revision 5 — Design Review Gate: CTO APPROVED at round 3, delta round closed with one real bug fixed; all five lenses' remaining findings were text-level).
**Requirements**: [`docs/superpowers/requirements/2026-12-22-analyze-subcommand-requirements.md`](../requirements/2026-12-22-analyze-subcommand-requirements.md) (approved and frozen 2026-12-22, with the `--session-dir` / `-s` amendment).
**Supersedes**: `docs/superpowers/plans/2026-12-06-transcript-profile-plan.md`.

**Two open operator items** (not blockers for the code, but they gate Done-when acceptance):
1. Done-when 3's denominator: 1,341 `EKRequest` entries include one `convLen = 0`
   preamble → the honest denominator is **1,340**. Recorded as an amendment
   request in design §3.6; **the report must not print 1,340 until the operator
   signs.** Until then the section renders the derived count and the plan's
   human gate flags it.
2. A one-line headline at the top of the report was declined as a new
   requirement. Do not add it.

---

## Execution protocol

Per work unit: **IMPLEMENT** (TDD, failing test first) → **VALIDATE** (`make check`
independently; never trust a subagent's self-report) → **ADVERSARIAL REVIEW**
(a fresh reviewer checks each acceptance criterion with `file:line` evidence) →
**COMMIT**.

After the last unit: **FINAL REVIEW** — a whole-branch pass over the combined
diff (cross-unit integration, the `cabal`/`test/Main.hs` hotspots, and that no
unit's change weakened another's guard).

**Sequencing rule**: WU-1 (the loop extraction) comes first because it is the
only unit that touches `Seal.Agent.Loop` and the highest-risk change; it lands
before the rename so its diff is read against an unchanged tree. The rename
(WU-2) is a mechanical, behaviour-preserving commit that every later unit builds
on — do it early so no later unit has to write `Seal.Profile.*` and then rename.

Rules: never `--no-verify`; never force-push; never self-certify; stay inside the
declared file scope; rebase before the PR.

---

## Work units

Seven units. Each is independently committable and leaves `make check` green.

### WU-1 — `planRequest`: the loop's truncation decision becomes a pure function

**Design §2** (findings 1, 4, 5, 6, 60, 65, 66, 80, 81, 118).

**Files**: `src/Seal/Agent/ContextTruncation.hs`, `src/Seal/Agent/Loop.hs`,
`test/Seal/Agent/ContextTruncationSpec.hs`.

**Scope**:
- `RequestPlan` record (`rpModel`, `rpWindow`, `rpImageCost`, `rpEstimate`,
  `rpMaxTokens`, `rpBudget :: Maybe Int`, `rpTruncate`, `rpKept`, `rpTotal`,
  `rpDropped`, `rpSend`) and
  `planRequest :: ImageCostModel -> Text -> Maybe Text -> [Message] -> [ToolDefinition] -> Int -> RequestPlan`.
- `rpBudget = Nothing` when `contextWindow <= 0`; `rpTruncate` unchanged;
  `rpKept = length rpSend` (pre-`closeOpenToolCalls`, notice included);
  `rpDropped` **by value** against `truncationNoticeMsg`
  (`case sendMsgs of (m:_) | m == truncationNoticeMsg -> length msgs - (length sendMsgs - 1); _ -> 0`)
  — not by length, which misfires when the list shrinks below its own length.
- `Loop.hs:403-414` becomes `plan = planRequest imageCost modelText (aeSystem env) msgs tools defaultMaxTokens; sendMsgs = rpSend plan`.
  **`defaultMaxTokens` stays in `Loop`** (exported at `:9`, used at `:268,409,412,432,659`, imported by `Core/TurnEngine.hs:62`) — passing it avoids the import cycle.

**Tests first** (design §9 tests 1, 2, 3, 27):
- `planRequest` equivalence with the old inline computation over a matrix of
  (window, cap, system, messages).
- `window = 0`: `rpTruncate = False`, `rpBudget = Nothing`, `rpSend == msgs`, and
  `rpKept`/`rpSend` agree with the old inline path.
- Truncating: `rpTruncate = True`, `rpDropped == rpTotal - rpKept + 1`, notice
  present; boundary `rpKept >= 3`; **`rpDropped == 0`** when `rpTruncate` is True
  but the list came back whole; **`rpTotal = 8` forced to `tcMinKeep` →
  `rpDropped == 6`** (finding 118).
- `planRequest` is exported and `Loop.hs` references it (source grep, test 27).

**Acceptance**: the existing `LoopSpec` truncation tests still pass; no other
`Seal.Agent` module's import changes; `defaultMaxTokens` unchanged at `Loop.hs:139`.

---

### WU-2 — the rename: `Seal.Profile.*` → `Seal.Analyze.*`, `seal profile` → `seal analyze`

**Design §1, §6.3, §10** (findings 24, 26, 57, 58, 69, 110, 130, 145).

**Files**: the five modules, the five test files, `seal-harness.cabal`,
`test/Main.hs`, `src/Seal/Types/Command.hs`, `src/Seal/AppMain.hs`,
`test/Seal/CapabilityScopingAnalyzeSpec.hs` (renamed).

**Scope — mechanical, NO behaviour change except the subcommand name**:
- `src/Seal/Profile/{Types,Analyse,Render,Write}.hs` →
  `src/Seal/Analyze/{Types,Analyse,Render,Write}.hs`;
  `src/Seal/Command/Profile.hs` → `src/Seal/Command/Analyze.hs`.
- `test/Seal/Profile/{AnalyseSpec,RenderSpec}.hs` →
  `test/Seal/Analyze/{AnalyseSpec,RenderSpec}.hs`;
  `test/Seal/Command/ProfileSpec.hs` → `test/Seal/Command/AnalyzeSpec.hs`;
  `test/Seal/CapabilityScopingProfileSpec.hs` →
  `test/Seal/CapabilityScopingAnalyzeSpec.hs` (its own header says "the
  structural guards for @seal profile@" — it **is** this command's guard).
- `seal-harness.cabal`: `exposed-modules :210-214` (**five** entries) and
  `other-modules :724-727` (**four** test modules).
- `test/Main.hs`: `:127-130`, `:464-467`, `prime` at `:314`.
- `Seal.Types.Command`: `CommandProfile` → `CommandAnalyze`, `ProfileOptions` →
  `AnalyzeOptions`; `command "profile"` → `command "analyze"` (`:110`); the
  comment literal at `:70`.
- `Seal.AppMain`: import `:24`, case `:56`, `runProfile` `:59`, and `"profile"` →
  `"analyze"` in `subcommands` (`:111`).
- Guard spec: `findRoot`'s marker (`:157`) `src/Seal/Profile` →
  `Seal/Analyze`; the `readSrc` literals (`:45-90`); the forbidden list becomes a
  **prefix** match on `Seal.Profile` and `Seal.Analyze` and
  `Seal.Command.Analyze`, the `src/` scan extends beyond ISA/Gateway/Agent to
  all of `src/` plus `exe/` with a path exclusion accepting **both**
  `src/Seal/Profile/` and `src/Seal/Analyze/` (finding 129), the exempt set is
  enumerated **literally** so `Seal.Command.Analyze` stays in the scanned-for-IO
  set (finding 124), the IO-free list gains all the names in design §8 that
  **exist at this point** — `Seal.Analyze.{Types,Analyse,Render}` (finding 125)
  — and a non-vacuity count is asserted (finding 128). **`Seal.Analyze.Context`
  is added to that list in WU-5, the unit that creates it** (the seam is owned
  there, not here).
- **Vacuity hardening (finding 91)**: `readSrc` returns a **failure** rather
  than `""` on an unreadable file; the resolved `findRoot` is asserted to hold
  `seal-harness.cabal`; the scan asserts the modules scanned ≥ the expected
  count and every named module resolved. Without this the widened all-of-`src/`
  scan can pass silently.
- User-facing literals: `Render.hs:156`, `Write.hs:47,50`,
  `Command/Profile.hs` error prefixes and the comment at `:2`.
- **Pre-implementation step**: `grep -rn -i profile src exe test` and reconcile
  every hit (`test/Seal/Command/HelpSpec.hs` is a candidate).

**Tests first** (design §9 tests 23, 24, 25, 26, 29, 39 — **not** the decision-3
guard; that lives in WU-5 where `Seal.Analyze.Context` exists):
- `seal profile` fails to parse (no alias).
- No module under `ISA/`/`Gateway/`/`Agent/` (or elsewhere outside the analysis
  subsystem) imports any module whose name begins `Seal.Analyze` or
  `Seal.Command.Analyze` — prefix match, non-vacuity asserted.
- **The inverse guard (test 39, finding 126)**: no ISA registry entry named
  analyze; no `Analyze` reference under `src/Seal/ISA/`; `Seal.Analyze.Write`
  imports no ISA dispatch. This is the "never an opcode" requirement's second
  direction.
- Every `Seal.Analyze.*` module except `Write` imports no IO.
- `Write` is still the only writer.
- No `seal profile` **non-comment** literal remains in `src/`.
- **Guard vacuity (finding 91)**: `readSrc` fails rather than returning `""`;
  the resolved root holds `seal-harness.cabal`; the scanned count ≥ expected.

**Acceptance**: `git mv` so history follows; `make check` green; the guard test
fails when an `Seal.Analyze.*` import is added to `Loop.hs` (demonstrate once,
revert).

---

### WU-3 — the security fixes in `Seal.Analyze.Analyse`

**Design §8** (findings 84, 85, 86, 87, 119, 120, 121, 122).

**Files**: `src/Seal/Analyze/Analyse.hs`, `src/Seal/Analyze/Types.hs` (delete
`prLabel`), `test/Seal/Analyze/AnalyseSpec.hs`, **plus the two other `prLabel`
construction sites** — `test/Seal/Analyze/RenderSpec.hs:34` and
`test/Seal/Command/AnalyzeSpec.hs:85` (today
`test/Seal/Profile/RenderSpec.hs:34`, `test/Seal/Command/ProfileSpec.hs:85`),
and the `boundFor "prLabel"` assertion at
`test/Seal/Analyze/AnalyseSpec.hs:153` (today `AnalyseSpec.hs:153`). Without
those, deleting `prLabel` cannot leave `make check` green.

**Scope** — the three pre-existing leaks plus the drop:
- `deriveProgram`: `BIN_EXEC` returns the **first whitespace token** like
  `SHELL_EXEC` (today the whole `binary` string, `Analyse.hs:134-141`);
  `dropAssign` (`:170-174`) returns `Nothing` for a lone assignment and becomes
  quote-aware.
- **`prLabel` deleted** from `ProfileRow` and `Types`; `Render.hs:251`'s suffix
  removed; the CSV has no label column. **`mkLabel` / `labelBound` are deleted
  too** — with `prLabel` gone they have no caller, and their six assertions
  (`test/Seal/Analyze/AnalyseSpec.hs:136-153`, incl. `boundFor "prLabel" ==
  labelBound`) go with them. State the deletion in the commit message.
- One helper `sanitizeField 256 . normaliseRepo` at **every** `prRepo` write
  site: the `SETUP_REPO` site (`:240-241`), the `stRepo` **initialiser**
  (`:226`, today `sanitizeField 256 <$> srcRepo src` with no `normaliseRepo`),
  and `SourceSummary.ssRepo`.
- `normaliseRepo` (`:190-193`): strip userinfo **through the last `@` before
  the first `/` of the pre-`?` authority**, then `?`/`#`.
- `prModel`: accepted only when it passes the registry's strict model-id check.

**Tests first** (design §9 tests 30, 30b, 30c, 30d, 31, 32, 41):
- `normaliseRepo` table: `https://user:pa?ss@host/x`, `https://tok@host/x` lose
  userinfo; `git@host:org/x#frag`, `https://host/@org/repo` survive intact.
- `BIN_EXEC {"binary":"curl -H \"Authorization: Bearer T\""}` → program `curl`,
  and `T` nowhere in the report or CSV.
- The three secret-shape vectors: lone `AWS_SECRET_ACCESS_KEY=wJalr…` → no
  program; `TOKEN="ghp_aaaa bbbb" curl` → `curl`; a `BIN_EXEC` URL with
  `user:pw@` → no userinfo.
- `SETUP_REPO` repo bounded; `prModel` rejects a non-model string; no exec row
  carries a label.

**Acceptance**: `AnalyseSpec`'s existing corpus-derived tests still pass (the
program and repo columns change for `BIN_EXEC` and tokenised URLs — update the
expected values in the same commit and say so).

---

### WU-4 — the row model: ten new fields, closed ADTs, `boundFor` enforced

**Design §4** (findings 13, 14, 16, 17, 49, 52, 88, 105, 141).

**Files**: `src/Seal/Analyze/Types.hs`, `src/Seal/Analyze/Analyse.hs`,
`test/Seal/Analyze/AnalyseSpec.hs`, **plus the two literal `ProfileRow`
construction sites** — `test/Seal/Analyze/RenderSpec.hs`'s `row` helper and
`test/Seal/Command/AnalyzeSpec.hs`'s `mkRow` helper (today
`test/Seal/Profile/RenderSpec.hs:22` and `test/Seal/Command/ProfileSpec.hs:81`)
— each gains the ten new fields as `Nothing`. Without that mechanical edit
this unit cannot leave `make check` green.

**Scope**:
- `ProfileRow` gains `prMessageIndex`, `prMessageRole :: Maybe MessageRole`,
  `prMessageBlocks :: Maybe [BlockTag]`, `prMessageBytes`, `prMessageTokens`,
  `prCtxEstimate`, `prCtxWindow`, `prCtxBudget`, `prCtxTruncated`, `prCtxKept`.
- `MessageRole` (2 constructors) and `BlockTag` (5) closed ADTs with total
  `…Text` renderers — a `ContentBlock` is never `show`n or re-encoded.
- `boundFor` gains `"prMessageRole" -> 8`, `"prMessageBlocks" -> 64`;
  (and loses `prLabel`, deleted in WU-3).
- **`sanitizeField` call sites take their bound from `boundFor`, not a literal**
  (finding 141) — so the guard test is a source grep, not a value test.

**Tests first** (design §9 test 33): source grep that every `sanitizeField` site
reads its bound from `boundFor` and every `Text` field of `ProfileRow` has a
`boundFor` case; the longest `[BlockTag]` renders untruncated.
- **Behavioural canary (finding 14, 56)**: a synthetic conversation whose every
  block kind (`CbText`, `CbThinking`, `CbToolUse.cbInput`, `CbToolResult`,
  `CbAttachment` ref name, sha256 and id) carries a unique marker string; assert
  the marker is absent from **every `ProfileRow`'s `Show`**, from the rendered
  report bytes and from the CSV bytes. This is the binding "no message content"
  constraint's only behavioural test.
- **Source-grep guard (finding 94)**: `Analyse`/`Context`/`Render` never
  reference `encode`/`toJSON` of a `ContentBlock` or an `AttachmentRef`.

**Acceptance**: `-Werror` clean; no `ProfileRow` construction site outside the
smart constructor.

---

### WU-5 — `Seal.Analyze.Context` (new, pure) + the conversation reader (in the IO layer)

**Design §3** (findings 2, 3, 6, 7, 8, 9, 10, 11, 12, 34, 35, 36, 37, 38, 64,
67, 71, 92, 123, 132, 133, 134, 138, 142).

**Files**: `src/Seal/Analyze/Context.hs` (new), `seal-harness.cabal`,
`test/Main.hs`, `test/Seal/Analyze/ContextSpec.hs` (new),
`test/Seal/CapabilityScopingAnalyzeSpec.hs` (**add `Seal.Analyze.Context` to the
literal IO-free list and bump the expected scanned-module count** — this unit
creates the module, so it owns the guard entry), **the `ReportInput` seam**
(`src/Seal/Analyze/Render.hs`'s `ReportInput` record gains the
`ContextResult`/`LoopHealth` fields; `test/Seal/Analyze/RenderSpec.hs`'s
`input` helper at `:61-67` gains them as empty; `buildReportInput` in
`src/Seal/Command/Analyze.hs` threads them per source), **and the callers of
the `analyseSource` signature this unit changes**: `src/Seal/Analyze/Analyse.hs`
(today `analyseSource :: Source -> [ProfileRow]` at `Analyse.hs:216`),
`src/Seal/Command/Analyze.hs` (`concatMap analyseSource` at
`Command/Profile.hs:120`, `buildReportInput` at `:180`), and
`test/Seal/Analyze/AnalyseSpec.hs` (imports `Seal.Profile.Analyse` at `:26`).
Either keep `analyseSource`'s old signature and add
`analyseSourceWith :: ContextResult -> Source -> [ProfileRow]` (smaller blast
radius — **preferred**), or update all three call sites in this unit.

**Scope**:
- **`Context.hs` stays pure** (the guard asserts it is IO-free).
- **The conversation reader lives in the IO layer** — `readConversationFile ::
  FilePath -> IO (Either Text [Message], Int)` in `src/Seal/Command/Analyze.hs`
  (which already reads `entries.jsonl` with `readFileTextStrict`,
  `Command/Profile.hs:148-149`), not in `Context.hs`: it reads
  `<dir>/conversation.jsonl` and decodes with
  `Seal.Transcript.Conv.readConversation` (which skips malformed lines); the
  `Int` is the count of lines that failed to decode, as `decodeEntries` already
  does for `entries.jsonl` (`Analyse.hs:73-78`). **Its failure modes are tested**
  (the "degraded input degrades the report and never fails it" constraint): a
  malformed line is skipped and counted; an **unreadable** file
  (permission-denied — distinct from *absent*, which is WU-7's case) degrades to
  the same "context sections omitted" note rather than failing; an **empty**
  file (0 messages) yields the sections present but empty (not "omitted").
- `ContextResult` — the pure record `Context.hs` returns and WU-6 renders:
  `MsgRow`s, `KindRow`s, `CalibRow`s, `TruncRow`s, `LoopHealth`, and the
  per-source data-quality aggregates.
- `MsgRow` (`mrIndex`, `mrRole`, `mrBlocks :: [BlockTag]`, `mrBytes`,
  `mrEstTokens = estimateTokenCount imageCost Nothing [m] []`), `cumEst` by scan.
- **Attribution** by the writer's own rule (`Handles/Transcript.hs:356-367`):
  `EKHarness` `erConvLen` is a delta, `EKRequest`/`EKResponse`/`EKCompaction` a
  cursor; a running `written` counter with `max 0 (erConvLen - written)`, a
  cursor behind `written` never rewinds, a harness delta additive at 0, clamp to
  `[0, lineCount]`, end-of-stream informational note.
- `KindRow` (block-kind bytes/tokens/share + `system` + `tool-definitions`).
- `CalibRow` (estimate of what was **sent** vs recorded `usage.input`;
  `crFull`); pairing = nearest preceding request with no intervening response;
  unattributed otherwise.
- `TruncRow` per real request (`convLen > 0`); the preamble excluded.
- `LoopHealth`: `lhMaxTurns :: [Int]` — the **message index at each
  `outcome == "max_turns"` response** (requirements §11 "at which message
  indices"); `lhRepeats :: [(Text, Int, Int)]` per **opcode** (`op.name` present,
  `result` **absent** — `error` is not a filter), repeats = invocations −
  distinct inputs; `lhFailedByOp`; **`canonicalKey` used but never emitted**;
  the turn cap derived as requests in a capped turn (200, verified).
- **The integration point**: `analyseSourceWith :: ContextResult -> Source ->
  [ProfileRow]` (a new function beside the unchanged `analyseSource`, which
  keeps `test/Seal/Analyze/AnalyseSpec.hs` and its assertions compiling), or
  change `analyseSource :: Source -> ContextResult -> [ProfileRow]` and update
  all three call sites. **Prefer the new function** — smaller blast radius.
  `Analyse` fills the ten new fields from the `ContextResult` for that source
  (the design pins the attribution rule in §4.1 but not this signature — the
  plan fixes it here).

**Tests first** (design §9 tests 4–12, 34, 35, 36, 37, 38; the SECRET_MANAGE-put
entries-row canary from 12; **and the decision-3 guard**, which belongs here
because this is the unit that creates `Context.hs`): `Seal.Analyze.Context`
imports `Seal.Agent.ContextTruncation` and calls `planRequest` — a source grep
asserting the call exists and that `Context.hs` does not itself call
`modelContextWindow` or `truncateMessages` (a mirror would pass every
behavioural test while breaking the requirement's "the estimate and the decision
are the loop's" invariant):
- **the reader**: `readConversationFile` on a fixture with a malformed line
  returns the good messages and a non-zero bad-line count; an unreadable file
  degrades (no exception); an empty file yields 0 messages and empty sections
  (not the "omitted" note).
- ledger per-message estimate equals the loop's function; sum equals `cumEst`.
- attribution: request cursor, harness `convLen = 1` owns message 0
  (SETUP_REPO), `convLen = 0` preamble owns none.
- preamble excluded, counted as "no usable prefix".
- kind aggregation and shares.
- calibration: sent-estimate vs recorded; unattributed → no `CalibRow`; ratio to
  1 decimal; summary numbers computed from the printed rows.
- truncation replay: truncating session → `trTruncated = True` with `trDropped`;
  fitting → all `False`.
- loop-health **output**: 2 `max_turns` + 3 identical invocations →
  `lhMaxTurns == [<two message indices>]` and `lhRepeatExtra == 2`; a `result`
  entry adds nothing; an `error` on the invocation does **not** exclude it; a
  different input is not a repeat.
- repeats group on `RepeatDetect.canonicalKey` exactly; a `SECRET_MANAGE put`
  fixture renders neither the value nor the name; `Analyse`/`Context`/`Render`
  never import `Seal.ISA.RepeatDetect` (finding 123).
- regime rows include first, last and first-truncation; `--top 0` suppresses the
  list and its "… more" line; the four §10 nil states with `no request could be
  replayed` winning.

**Data-quality aggregates (owned here, not just the per-directory line in
WU-7)**: the list of session directories with no `conversation.jsonl`, and the
count of requests that could not be replayed for an absent envelope
(design §5.3) — each with a test (a fixture with one directory lacking
`conversation.jsonl`, and one with an envelope-less request).

**Acceptance**: `Context` is IO-free per the guard; no `Seal.ISA.*` import
(RepeatDetect is not imported — finding 123); the decision-3 guard passes.

---

### WU-6 — `Seal.Analyze.Render`: the three new sections and the CSV columns

**Design §5, §4.3** (findings 18, 19, 20, 38, 39, 40, 41, 42, 43, 44, 45, 46, 47,
48, 50, 95, 96, 97, 98, 99, 100, 101, 102, 103, 104, 106, 107, 108, 109, 131,
135, 136, 137, 139, 140, 144).

**Files**: `src/Seal/Analyze/Render.hs`, `test/Seal/Analyze/RenderSpec.hs`.

**Seam**: WU-5 already added the `ContextResult`/`LoopHealth` fields to
`ReportInput` and threaded them through `buildReportInput`; this unit only
**renders** them (new sections, CSV columns) and adds the `RenderSpec` tests.
No `src/Seal/Command/Analyze.hs` edit here.

**Scope**:
- §9 Context: block-kind table (`share = est tokens ÷ total`, total row
  `total (est tokens)`, `— = no byte span`), the `thinking is 43.6%…` line,
  growth curve by 0-based message index with the first-truncation marker,
  largest messages, and the calibration table (first / last / first-truncation /
  stride-sampled turn-starts; `over-est.` at 1.25× on the unrounded ratio; `full`
  defined; denominator labelled `1,334 of 1,340 with a recorded count`).
- §10 Truncation: count/%; first occurrence's window/cap/budget/estimate/kept;
  occurrences bounded by `--top` with the bound interpolated; four nil states,
  heading on its own line.
- §11 Loop health: cap value derived; **the capped-turn message-index list**
  (`turns hitting the turn cap (200)  6  (at message index 671, 1073, …)`),
  `--top`-bounded with `… N more` in the same form as the other lists (design
  finding 139); per-opcode `(invocations, redundant)` table (no label, no
  grouping key); failed calls by opcode; the empty-subsection line.
- CSV: the 28 columns in §4.3 order; blanks per §4.2; `true`/`false`.
- **Data quality (design §5.3 — this unit owns the rendering and the test)**:
  the list of session directories with no `conversation.jsonl`, the count of
  requests that could not be replayed for an absent envelope, the
  attribution-counter note, the "unknown effective model" count, and the
  replay-over-redacted note. WU-5 computes them; **this unit renders them into
  the §8 data-quality block and asserts the bytes appear in the report**.
- Conventions: right-aligned grouped numbers in §9–§11 only (§1–§8 ungrouped, the
  legend says so); one `—` legend; the footer says **CSV** for the blank rule.

**Tests first** (design §9 tests 13–17d, 35–38, 140):
- 28-column header order; new columns on the right rows; `ctx_truncated` blank
  when window 0 and on a non-request row; `message_*` blank on a row that created
  no message.
- the three sections render **in one report**; the four §10 nil states; the
  empty-subsection rule; occurrence list bounded by `--top` with the bound
  interpolated; `--top 0` suppression.
- growth curve marker on a row carrying the message index; `message_blocks`
  separator; calibration summary; the footer naming both meanings of blank; the
  `—` legend.
- the `over-est.` mark uses the unrounded ratio (finding 140).
- §11 prints the capped-turn message-index list, bounded by `--top` with `… N
  more` (finding 139).
- the data-quality block renders the absent-envelope count and the directory
  list (design §5.3) — a fixture with an envelope-less request and a fixture
  with a directory lacking `conversation.jsonl` both assert their bytes.

**Acceptance**: `Render` stays pure; `duration_ms` still sums to the span.

---

### WU-7 — `Seal.Command.Analyze`: `--session-dir`, `-s`, the exit codes, one CSV

**Design §6** (findings 21, 22, 23, 68, 93, 127, 147).

**Files**: `src/Seal/Command/Analyze.hs`, `src/Seal/Types/Command.hs`,
`src/Seal/AppMain.hs`, `test/Seal/Command/AnalyzeSpec.hs`.

**Scope**:
- `AnalyzeOptions { aoSessionDir :: [FilePath], aoCsv, aoTop }`; parser `many`
  (not `some`) on `strOption (long "session-dir" <> short 's' <> metavar "DIR")`.
- `--session-dir DIR` resolution: `<dir>/entries.jsonl` (required),
  `<dir>/conversation.jsonl` and `<dir>/session.json` (optional).
- Exit 2: no `--session-dir`; unreadable / not a directory; a directory with no
  `entries.jsonl`; `--csv` equal to one of the three input files; **`--csv`
  inside `~/.seal/`** (resolved via `realpath` on the parent, **before** any temp
  file — finding 127). Exit 1: CSV write failure + optparse.
- A directory with no `conversation.jsonl` → exit 0, time report produced, the
  data-quality line says the context sections were omitted.
- **`prSource` / `SourceSummary.ssPath` becomes the session directory**, not an
  `entries.jsonl` path (requirements — The CSV): the directory is what the
  operator named, and a sub-agent's directory is a source like any other.

**Tests first** (design §9 tests 18–22, 23, 28, 40): no `--session-dir` exit 2;
`-s` == `--session-dir`; no `entries.jsonl` exit 2; no `conversation.jsonl` exit 0
+ quality line; `--csv <dir>/entries.jsonl` exit 2; `--csv <dir>/analysis.csv`
allowed and **exactly one file created**; `--csv ~/.seal/../.seal/config.toml`
and a symlink into `~/.seal/` refused; `seal profile` fails to parse; **test 28 —
the emitted CSV's `duration_ms` column sums to the header's reported span** (in
this unit's failing-test-first list, not only the pre-PR checklist); **`source`
column is the session directory**; **two `--session-dir`s render per-source
headings that repeat the source id** (the amendment explicitly enables several
directories at once).

**Acceptance**: every exit code assertable in-process (`runAnalyzeWith`); the
`AppMain` `exitWith` is the only exit.

---

## Workflow (AGENTS.md — mandatory, from the first commit)

0. **Issue first.** No issue exists for this work; create one (`create-issue`
   skill) and claim it before branching. `Closes #NN` in the PR body is
   unsatisfiable without it.
1. **Branch off an up-to-date `main`**, named `<area>/<desc>-<NN>` — e.g.
   `feat/analyze-subcommand-<NN>`.
2. **Open a draft PR immediately** and push as you go
   (`gh pr create --draft --title "…" --body-file .github/pull_request_template.md`;
   never `--fill`; the `--title` is not optional).
3. **Write *User impact* first**: what a person experiences differently, in
   behaviour not mechanism.
4. `self-reflect` **before finishing the branch**; commit the knowledge-base
   updates so they ride in the PR.
5. Rebase on `main` before `gh pr ready`.

---

## Verification before the PR

- `make check` green (build + test + lint + frontend unit tests).
- **`make hardened`** — CI also builds with `-f remote-only-untrusted`; a new CLI
  command and a loop change are exactly what that build can reject.
- **`make coverage`** — the frontend's coverage is gated; BLOCKING before PR
  creation. (No frontend change here, so it should be unaffected — confirm.)
- **Corpus re-measurement**, recorded in the PR body with the corpus size:
  - Σ`duration_ms` == reported span **exactly** (0 ms);
  - the 28-column CSV header and `duration_ms` sum (test 28);
  - `unaccounted` ≈ 0.01 %.
- **A human must run it** before the PR is marked ready — `seal analyze
  --session-dir <a real session>` on `20261219-225206-751` and confirm what
  *User impact* claims. Name these observations explicitly:
  - the three new sections are populated (§9 Context, §10 Truncation, §11 Loop
    health);
  - the truncation section reports the session's real counts and its first
    truncation's window/cap/budget/estimate/kept;
  - `--csv out.csv` writes ONE file whose `duration_ms` sums to the reported
    span and whose new columns are populated (Done-when 5 — not unit-testable);
  - running the same command twice gives byte-identical stdout and CSV.
- **Operator notes in the PR**: the two open items (the 1,340 amendment; the
  declined headline); the exec label is gone (information loss: only the first
  token survives — a CHANGELOG/handoff line); a `BIN_EXEC` binary path with a
  space truncates to its first token; the `--csv` temp file is
  `openTempFile`-named in the CSV's own directory, so a `SIGKILL` can leave it;
  `--csv` inside `~/.seal/` is refused (a change from today).
- **Environment-dependent**: the `duckdb` cross-check needs `duckdb` on `PATH` —
  if absent, report it as *not run here* and give the query used.

---

## Rollback / backward compatibility

- **A revert is one commit per unit.** WU-1 (`planRequest`) is additive: reverting
  it restores the inline `let` and removes `RequestPlan` — no other unit depends
  on `RequestPlan` except WU-5's replay, so reverting WU-1 after WU-5 needs WU-5
  reverted too (or the replay falls back to the inline arithmetic, which is a
  re-implementation — do not).
- **WU-2's rename is a single mechanical revert**: `git mv` of five source +
  four test modules, plus the cabal / `test/Main.hs` / `AppMain` /
  `Types.Command` edits — no behaviour depends on the module names except the
  guard test's forbidden-prefix list.
- **Consumer-visible changes, stated in the PR**: the CSV gains 10 columns
  (appended, so existing column offsets are unchanged); `source` changes meaning
  from an `entries.jsonl` path to a **session directory**; `prLabel` (the exec
  `command`'s first line) is removed from the text report and the CSV; and
  `--csv` inside `~/.seal/` is now refused.

## Rebase hotspots

`seal-harness.cabal` and `test/Main.hs` are edited by every work unit — rebase
before opening the PR, keep those edits minimal, and expect conflicts if other
work lands first. `src/Seal/Agent/Loop.hs` (WU-1) is a busy file: land it first
and keep the diff to the one `let` plus its replacement.
