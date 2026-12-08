# Transcript profile (`seal profile`) — Design

**Requirements**: [`docs/superpowers/requirements/2026-12-06-transcript-profile-requirements.md`](../requirements/2026-12-06-transcript-profile-requirements.md)
(frozen 2026-12-06, including the operator's rule-3 ruling).

**Status**: revision 7 — Design Review Gate round 7.

**Revision 2 changes** (round 1: PM NEEDS_REVISION, Security NEEDS_REVISION;
Architect/Designer/CTO timed out and are re-run against this revision):

| # | Finding | Bucket | Change |
|---|---|---|---|
| 1 | Approval wait classified as `tool` — `gatePromptLoop` blocks *before* `recordApprovalEvidence` writes | IN SCOPE | §2.1 rules reordered; approval/denial checked on **both** endpoints |
| 2 | `prProgram`/`prMachine`/`prRepo`/`prStop` reach stdout+CSV unstripped, so §8's "only path" was false | IN SCOPE | §8 replaced: one sanitiser applied to every field that leaves the tool |
| 3 | Newline in `BIN_EXEC.binary` (`mkBinName` permits it) forges report lines | IN SCOPE | §8 sanitiser rejects/replaces newlines; test added |
| 4 | CSV formula injection (`= + - @`) into the named spreadsheet consumer | IN SCOPE | §5.2 cell neutralisation; test added |
| 5 | `prMachine` is the raw model string on the resolution-failure path | IN SCOPE | §4: validated `MachineName` only, else empty |
| 6 | Non-exec slowest-event label undefined; `SECRET_MANAGE` is blocking so it lands in top-N | IN SCOPE | §5.1 §5: non-exec label is the opcode name alone |
| 7 | DoD 7's `SECRET_MANAGE` grep test was not implemented (test 16 tested the inverse) | IN SCOPE | §9 test 16 rewritten to DoD 7 verbatim |
| 8 | Repo normaliser weaker than the existing one; leaks `user:token@` | IN SCOPE | §3.2 reuses `Seal.SourceControl.Repo.normalizeRepoUrl` |
| 9 | `--csv` could equal an input path → transcript truncation | IN SCOPE | §6 self-overwrite guard, exit 2 |
| 10 | `--csv -` vs text report unstated | IN SCOPE | §5.2: text report suppressed under `--csv -` |
| 11 | Multi-source span/totals undefined; collided with the sub-agent decision | IN SCOPE | §5.1 §1 aggregation rule; §5.1 §7 row-set rule |
| 12 | CSV `turn` emitted 0 against a 1-based contract | IN SCOPE | §2.4 pre-anchor rows fold into turn 1 |
| 13 | Data quality missing `seal.log` presence + sub-agent count | IN SCOPE | §5.1 §8 |
| 14 | No structural guard against later opcode wiring; rule 3 unstated | IN SCOPE | §10 + operator ruling recorded in requirements |
| 15 | Population count 278 vs 279 | IN SCOPE | §2.3: 279 sessions, 194 919 entries |
| 16 | Humanised durations vs "numbers in seconds" | NEW REQUIREMENT | **declined** — humanised form is user-facing; seconds also printed in the CSV |
| 17 | Unmatched `--session` exit 2 | NEW REQUIREMENT | **accepted as design detail** — a typo must not pass silently |
| 18 | Exit 1 for CSV write failure | NEW REQUIREMENT | **accepted as design detail** — distinguishes I/O failure from usage |
| 19 | §6 triggers on multi-repo across sources, not per source | NEW REQUIREMENT | **declined** — per-source behaviour preserved; wider trigger only adds information |
| 20 | `(not exec)` forced last | NEW REQUIREMENT | **declined as a change** — the proposal to un-force it was declined; §5.1 §4's "last" rule and test 19 stand |
| 21 | 60-char window can hold a short API key | NEW REQUIREMENT | **declined** — frozen requirement authorised a truncated label; §8's sanitiser narrows it further |

**Revision 3 changes** (round 2: Designer NEEDS_REVISION):

| # | Finding | Bucket | Change |
|---|---|---|---|
| 22 | **Σ per-source spans ≠ union span**, so constraint 5 / DoD 2 cannot hold against a union denominator (measured: 12 830 s / 13 % apart on a real 64-child session) | IN SCOPE | §5.1 two distinct numbers; **reported span = Σ per-source spans** is the denominator and the CSV invariant; union span is a labelled caveat |
| 23 | Header omitted `provider`/`model`/`channel`/`repo`, which the requirements' §1 mandates | IN SCOPE | §5.1 §1 restored (available on 100 % of `session.json` files) |
| 24 | Single totals block contradicted decision 2 (sub-agent not added to parent totals) | IN SCOPE | §5.1 §1: totals block covers **non-sub-agent sources only**; §7 is a child's only aggregate |
| 25 | Data quality (constraint 6) went silent under `--csv -` | IN SCOPE | §5.2: quality block goes to **stderr** under `--csv -` |
| 26 | CSV neutralisation applied at row construction leaked an apostrophe into the text report; "duckdb ignores it" was false | IN SCOPE | §5.2/§8: neutralisation moved to the CSV cell writer; prose corrected |
| 27 | Slowest-event labels duplicated other columns; truncation unmarked | IN SCOPE | §5.1 §5 labels redefined |
| 28 | Exit-2/exit-1 message contents unspecified | IN SCOPE | §6 exact message shapes |
| 29 | `unknown` vs blank unstated; turn-1 folding invisible; §8 zero-noise; `(not exec)` misread; no `progDesc` | SUGGESTION | §5.1 legend, footer, zero-collapse, progDesc |
| 30 | Failed CSV write may leave a truncated file | IN SCOPE | §6 temp-then-rename |

**Revision 4 changes** (round 3: Designer NEEDS_REVISION, Security NEEDS_REVISION):

| # | Finding | Bucket | Change |
|---|---|---|---|
| 31 | Reported-span definition and sub-agent exclusion disagreed, so constraint 5 / DoD 2 / DoD 5 could not all hold in DoD 5's own invocation | IN SCOPE | §5.1: **one** denominator — the sum over **non-sub-agent** sources — plus the explicit `parent_session_id = ""` filter that makes it checkable |
| 32 | `prMachine` accepting only `mkMachineName` **rejects `local`**, the only machine value in the corpus (21 295 / 21 295) | IN SCOPE | §4: accept `mkMachineName` **or** reserved `local`; test 13 |
| 33 | Exec label had no row field — §8's single construction point was unachievable | IN SCOPE | §4 adds `prLabel`; §5.1 no longer derives it at render time |
| 34 | `prSource` bypassed the sanitiser into CSV + header | IN SCOPE | §4: every `Text` field sanitised, `prSource` included |
| 35 | `normalizeRepoUrl` leaves `?private_token=` / `#fragment` credentials | IN SCOPE | §3.2: strip at first `?`/`#`, then delegate; test 16b |
| 36 | No bounds for `sessionId`/`parent`/`model` while §8 claimed all fields bounded | IN SCOPE | §8 per-field bounds table |
| 37 | `prOpcode` justified as "a closed set" — false; `entries.jsonl` is untrusted input | IN SCOPE | §8: sanitised like everything else |
| 38 | U+2028/U+2029 (Zl/Zp) survive the Cc/Cf filter | IN SCOPE | §8 filter extended |
| 39 | Self-overwrite guard misses symlinked parent / hardlink | IN SCOPE | §6: canonicalise parent, compare device+inode |
| 40 | Zero-collapse left flags undefined; zero denominator; all-children case | IN SCOPE | §5.1 degenerate-denominator + §5.1 §8 collapse rules |
| 41 | `seal.log` appended in CWD contradicts "writes nothing but --csv" | CONSTRAINT CORRECTION | §8 states the pre-existing exception; tests scoped |
| 42 | Requirements' "wall-clock span" wording is union-based for multi-source | CONSTRAINT CORRECTION | **Erratum added to the requirements** |
| 43 | Test 16 could pass vacuously on an empty report | IN SCOPE | Test 16 asserts non-emptiness + the SECRET_MANAGE row first |
| 44 | §10 said 3 specs; §9 defines 4 | IN SCOPE | §10 corrected to 4 |
| 45 | Exec label drops the program vs requirement §5's literal wording | NEW REQUIREMENT | **needs operator sign-off** — asked in the gate summary |

**Revision 5 changes** (round 4: CTO NEEDS_REVISION; Designer and Security APPROVED):

| # | Finding | Bucket | Change |
|---|---|---|---|
| 46 | Test 29 forbids the `renameFile`/`System.Posix` that §6 requires — a revision-4 self-contradiction | IN SCOPE | Fifth module `Seal.Profile.Write` is the only writer; tests 29/29b restated |
| 47 | Test 10 asserted `request → request` is `model`, which §2.1 forbids (model requires a response) | IN SCOPE | Test 10 rewritten to match the table: `between-turns` / `unaccounted` |
| 48 | Done-when 6, 10, and half of 4/5 had no covering test | IN SCOPE | Tests 26 (adds `session_id`), 26b (§6 by-repo), 26c (`SEAL_HOME` independence), 26d (§7 per-child) |
| 49 | Header's provider/model/channel/repo reached stdout unsanitised | IN SCOPE | §8: routed through `sanitizeField` with bounds |
| 50 | Tests 27–29 could pass vacuously outside the package root | IN SCOPE | Test 27b non-vacuity guard (the in-repo precedent does pass vacuously) |
| 51 | Generator bounds, percentile tolerance, `--top` edges, header count unit unspecified | SUGGESTION | All four stated |

---
**Revision 6 changes** (round 5: Architect NEEDS_REVISION):

| # | Finding | Bucket | Change |
|---|---|---|---|
| 52 | **Duration rounding drifts**: flooring each interval independently breaks Σ`duration_ms` == span by up to n−1 ms (measured **1 308 ms** on a real 2 592-interval session), so constraint 5 / DoD 2 would fail on real data | IN SCOPE | §5.1: row boundaries are **rounded timestamps** so the column telescopes — 0 ms drift across 80 sessions |
| 53 | `marksHuman` described as "a human decision", contradicting `recordDenialEvidence`'s own comment that denials are *not* attributed to a human | IN SCOPE | §2.1: rewritten as "an approval-gate boundary"; denial reasons noted |
| 54 | Test 6 only covered `response(StopToolUse) → approval`, but sequential dispatch makes `harness(op1 result) → approval(op2)` the common real shape | IN SCOPE | Test 6 extended to both shapes |
| 55 | `prLabel` bound 60 would let the sanitiser eat the `…` marker | IN SCOPE | Bound is **59 + 1** `…` = 60 |
| 56 | `poEntries` with optparse `some` makes the exit-2 message unreachable (exits 1 via `handleParseResult`) | IN SCOPE | `many` + command-side check, matching `ConfigureOptions.coPort`'s precedent |
| 57 | Exit table implied `2` was exhaustive; optparse failures exit 1 | IN SCOPE | §6 states it |
| 58 | Temp file naming, symlink/SIGKILL behaviour, and `--csv` inside a session dir unstated | IN SCOPE | §6 specifies `openTempFile` + all three consequences |
| 59 | Test 29's guard should be **path-scoped**, not function-name-scoped | IN SCOPE | Test 29/29b reframed |


**Revision 7 changes** (round 6: Architect NEEDS_REVISION; PM, CTO, Designer, Security APPROVED):

| # | Finding | Bucket | Change |
|---|---|---|---|
| 60 | **Test 6 could not pass**: it asserted `tool` for the post-approval interval, but the approval entry carries both `op` and `approval`, so `marksHuman a` fires first and yields `human-wait` | IN SCOPE | Test 6 corrected to `model, human-wait, human-wait`, with an explicit warning not to delete the from-endpoint check |
| 61 | `--top` negative “rejected by the parser (exit 2)” contradicted the exit-1 sentence | IN SCOPE | Validated in `runProfile`; test 21c |
| 62 | §5.1 “cut to 60” vs §8 “59 + 1” | IN SCOPE | §5.1 reworded to 59 + U+2026, order stated |
| 63 | §8 stale “at most one write handle (the --csv path)” vs 29b’s “exactly one” on the temp path | IN SCOPE | §8 rewritten to match 29b |
| 64 | Reported span from raw timestamps differed from the rounded column total | IN SCOPE | Defined from the same rounded endpoints |
| 65 | §5.1 “omit when empty” vs §2 “always prints five” | IN SCOPE | §2 overrides explicitly |

## 1. The shape of the thing

Three pure modules, one writer, and one IO/CLI module.

```
Seal.Profile.Types     -- the row model, the category ADT, the source model
Seal.Profile.Analyse   -- [EntryRecord] -> [ProfileRow]        (PURE)
Seal.Profile.Render    -- [ProfileRow] -> Text / Builder        (PURE)
Seal.Profile.Write     -- the only writer: guard + atomic CSV write
Seal.Command.Profile   -- read files, call the above, write      (IO glue)
```

Everything that decides a number lives in `Analyse` and `Render`, which take
`[EntryRecord]` and return data. That is what makes the analysis testable
without a filesystem and what makes constraint 7 (determinism) checkable by
calling a pure function twice.

`Seal.Profile.Write` exists because §6 needs `renameFile` (temp-then-rename)
and `System.Posix` (device+inode comparison for the self-overwrite guard), and
an import-grep test cannot both forbid and require those in one module.
Isolating them makes "exactly one module can write" checkable instead of
merely asserted — see tests 29/29b.

Neither `Analyse` nor `Render` imports `System.Directory`, `System.Process`,
`System.Posix`, or anything from `Seal.Config.Paths`. A source-grep test
asserts this.

## 2. The algorithm — verified against the corpus, not proposed

The timeline is a sequence of adjacent intervals. With `e₀ … eₙ` sorted by
`ts`, the interval `[ts(eᵢ), ts(eᵢ₊₁))` is classified by a rule that reads
**both endpoints**. Every interval is assigned, so the categories sum to
`ts(eₙ) - ts(e₀)` — the span — **by construction**. Measured: **0 files with a
partition mismatch** across all 279 real sessions.

### 2.1 The classification table — order matters

Rules are tried **top to bottom; the first match wins**. The precedence is the
whole correctness argument, so it is stated as code, not prose:

```haskell
classify :: EntryRecord -> EntryRecord -> Category
classify a b
  -- 1. A turn starts at b: whatever ran before was the operator's own time.
  | isTurnStart b      = CatBetweenTurns
  -- 2. An approval-gate boundary is recorded at either end of this interval.
  --    (Not strictly 'a human decision': recordDenialEvidence's own comment
  --    says these denials are NOT attributed to a human — DrChildNoPrompt,
  --    DrTimedOut, DrCancelled, DrNoAnswer. The entry still *ends* the gate
  --    interval, and DrTimedOut is genuinely time spent at a prompt, so the
  --    classification holds; DrChildNoPrompt is ~0s in practice.)
  | marksHuman b       = CatHumanWait
  | marksHuman a       = CatHumanWait
  -- 3. Otherwise the interval belongs to what a was doing.
  | isRequest a        = if isResponse b then CatModel else CatUnaccounted
  | isResponse a       = if stopIs a StopToolUse && isHarness b
                            then CatTool else CatBetweenTurns
  | isHarness a        = case opName a of
      Just "ASK_HUMAN" -> CatHumanWait
      Just _           -> CatTool
      Nothing          -> CatUnaccounted
  | otherwise          = CatUnaccounted
  where
    isTurnStart e = erKind e == EKRequest && isJust (erEnvelope e)
    marksHuman e  = erKind e == EKHarness
                    && (Map.member "approval" (erMeta e)
                        || Map.member "denial" (erMeta e))
```

Three rules were **found by measurement**, and the obvious version of each was
wrong:

**Rule 1 — the to-endpoint must win for turn boundaries.** A tool call whose
next event is the *next turn's* start is followed by the operator thinking, not
more tool work. Classifying by the from-event attributed **531 371 s** of idle
time across 717 intervals to tool time.

**Rule 2 — the approval wait is *before* the approval entry, not after.** This
is the deepest bug found. `Agent/Loop.hs`'s `checkConfirmation` calls
`gatePromptLoop` (which blocks on the human) and only afterwards calls
`recordApprovalEvidence` (which writes the `approval` entry). The real order is:

```
response(StopToolUse) → harness(approval) → harness(op invocation)
```

That first interval **is** the entire human wait. Rule 3 alone would classify
`response(StopToolUse) → harness` as `tool` — attributing a 19-minute question
to the opcode being approved, and leaving only the near-zero post-approval
interval as `human-wait`. Checking `marksHuman` on both endpoints before rule 3
fixes it. The approval entry carries **both** `op.name` and `approval`, which is
why the from-endpoint check is required as well as the to-endpoint check.

There are **0 approval entries in the whole corpus** (420 `ASK_HUMAN`), so no
real session can expose this. It is covered by a synthetic adjacency test —
a per-row table test would pass while measuring nothing.

**Rule 3 — `StopToolUse` disambiguates the response→first-tool gap.** That gap
is 0.05 s at the median when the model asked for tools (59 704 intervals,
3 102 s) and 1 920 s at the mean when it did not (666 intervals, 1 278 536 s —
idle). Without the stop-reason check, one 14-day resume gap swamped a session's
whole profile.

### 2.2 Why derive at all

`erDurationMs` is never written — 0 of 194 919 entries carry it. The operator's
decision (requirements, Out of scope #1) is to derive. The derivation is
accurate: on the reference session, derived active time (`model + tool +
human-wait`) is **12 075 s** against `seal.log`'s own `TURN end` totals of
**12 063 s** — **0.1 %** apart. `seal.log` is *not* read by the tool; it is only
the independent witness that the derivation is right.

### 2.3 Corpus validation of the result

Population: **279 sessions / 194 919 entries**. (25 further session directories
hold only `session.json` and are not transcripts.)

| Category | Corpus total | Share |
|---|---|---|
| `between-turns` | 9 581 546 s | 82.25 % |
| `human-wait` | 1 059 920 s | 9.10 % |
| `tool` | 776 842 s | 6.67 % |
| `model` | 229 433 s | 1.97 % |
| `unaccounted` | 1 553 s | **0.01 %** |

`unaccounted` at 0.01 % is the evidence the table is complete. If a future
transcript shape appears it lands here and is *reported*, not silently
attributed.

### 2.4 Turn assignment

A `request` carrying `envelope` opens a turn; anchored turns are numbered from
1. A leading interval before the first anchor (a `SETUP_REPO` before the
person's first message — observed in real sessions) **folds into turn 1**: it
is the run-up to the first turn, and a `1`-based contract with no `0` sentinel
is what the CSV promises.

Verified on all 279 sessions: envelope-carrying requests never exceed total
requests, and sessions with events always have at least one anchor (**0**
without).

## 3. Deriving the two extra dimensions

Both are derived per row from opcode input, and **only** these two derived
values leave the analysis. Section 8 bounds both.

### 3.1 Program

- `BIN_EXEC` → its `binary` field.
- `SHELL_EXEC` → the first token of `command` after stripping, repeatedly: a
  leading `(`, a leading `cd <arg> &&` or `cd <arg> ;`, and leading
  `VAR=value` assignments. Then split on whitespace and shell metacharacters
  and take the first non-empty token.
- **any other opcode → nothing.** Input is read for `BIN_EXEC` and `SHELL_EXEC`
  only. This is a hard rule, not an optimisation: `SECRET_MANAGE put` carries a
  value in its input, and no other opcode's input is ever touched.
- A command that is only a `cd`, or unparseable, → empty (rendered `unknown`),
  and counted in the data-quality section so an odd command is visible rather
  than silently bucketed.

Measured top tokens: `python3`, `grep`, `sed`, `git`, `bash`, `echo`,
`timeout`, `rg`, `sh`, `ls`, `gh`, `nix`, `make`. The grammar handles the
dominant real shapes: `cd ~/.seal/… && make check`,
`(make check > log 2>&1; …)`, `timeout 600 nix develop --command cabal test`.

### 3.2 Repo

Per row, not per session — 7 sessions genuinely switched repos mid-session.

The rule: start from `session.json`'s `repo_url` when `--session` was supplied
and parses; at each `SETUP_REPO`, take `input.url` and set the current repo for
that row and all following rows.

**Normalisation reuses the existing, already-audited function** —
`Seal.SourceControl.Repo.normalizeRepoUrl`. Do **not** reimplement it. The
existing function strips the scheme and **everything before the first `@`**,
which matters: `validateRepoUrl` accepts `https://user:token@host/o/r`, so a
credential-bearing userinfo URL *can* be on disk and in `session.json`. A
weaker hand-rolled normaliser (as revision 1 specified) would have written that
token into the CSV's `repo` column. Revision 1 was wrong here; this is the fix.

**But `normalizeRepoUrl` alone is not enough.** It does not strip a query
string or fragment, and `urlShapeValid` accepts
`https://host/o/r?private_token=SECRET`. A credential in a query parameter
therefore survives normalisation into the CSV `repo` column and the §6 "By
repo" table. The design wraps it: take everything before the first `?` or `#`,
then hand the remainder to `normalizeRepoUrl`. That is a thin, audited wrapper
around the existing function — not a second implementation — because a
divergence between two normalisers is what created the bug in the first place.

## 4. The row model

```haskell
data Category
  = CatModel | CatTool | CatHumanWait | CatBetweenTurns | CatUnaccounted
  deriving stock (Eq, Ord, Show, Enum, Bounded)

data ProfileRow = ProfileRow
  { prSource    :: !Text          -- ^ the --entries path as given
  , prSessionId :: !(Maybe Text)
  , prParent    :: !(Maybe Text)  -- ^ from --session's parent, when known
  , prTurn      :: !Int           -- ^ 1-based; see §2.4
  , prSeq       :: !Int           -- ^ 1-based within the source
  , prCategory  :: !Category
  , prOpcode    :: !(Maybe Text)
  , prProgram   :: !(Maybe Text)
  , prRepo      :: !(Maybe Text)
  , prMachine   :: !(Maybe Text)
  , prModel     :: !(Maybe Text)
  , prLabel     :: !(Maybe Text)  -- ^ slowest-events label, built here (§8)
  , prStart     :: !UTCTime
  , prEnd       :: !UTCTime
  , prDurationMs :: !Int
  , prOk        :: !Bool
  , prTokensIn  :: !(Maybe Int)
  , prTokensOut :: !(Maybe Int)
  , prStop      :: !(Maybe Text)
  } deriving stock (Eq, Show)
```

**Every `Text` field — `prSource` and `prLabel` included, not only the `Maybe`
ones — is produced through the §8 sanitiser at row construction.** That is a
single construction point, so no field can bypass it. Each field declares its
own bound beside it (§8's table), because an enumerated list held elsewhere is
exactly how `prSource`, `prSessionId`, `prParent` and `prModel` escaped the
guarantee in revision 3.

**`prLabel` is a row field, not a render-time computation.** Revision 3 built
the exec label from raw command text during rendering, which was a second,
unmodelled construction point for input-derived text — the exact class of bug
§8 was rewritten to eliminate. Building it in `Analyse` makes §8's claim
literally true, and `Render` receives only already-sanitised data.

`prMachine` is emitted **only when the recorded value is a recognised machine
name**, accepting exactly two shapes:

1. anything `mkMachineName` accepts;
2. **the reserved literal `local`**, which `mkMachineName` deliberately
   *rejects* ("reserved for the harness machine").

Point 2 is essential, not a nicety. `local` is what `localMachineName` records
for the harness machine, and it is **21 295 of 21 295** machine values in the
corpus. A rule accepting only `mkMachineName` — as revision 3 specified —
would have blanked the machine column on **every real row** and reported ~21k
spurious rejections. `Dispatch.hs`'s resolution-failure path still stores the
raw model string (`machineField input`); the `mkMachineName`-or-`local` test is
what excludes it.

`prSessionId` falls back to the source directory's basename when no
`--session` was given. `prParent` is populated only from a `--session`
`session.json`'s `parent` field — `entries.jsonl` carries no parent marker
(verified: 1 333 of 1 333 child `session.json` files carry `parent`; the entry
stream carries none).

## 5. Rendering

### 5.1 Text report

Eight sections, in this order, each omitted when it would be empty — with one
exception: **§2 overrides this.** Its five category lines always print, showing
`—` in the percentage column when the reported span is 0 (a zero-event source,
§9 test 11). “Where the time went” is the question the report exists to answer;
silently omitting it would read as a bug.

**1. Header** — one line per source: `path`, session id, provider, model,
channel, repo (each `unknown` when not known), that source's span, and its five
counts (turns, model calls, tool calls, `human-wait` events, sub-agent
transcripts). The `human-wait` count is in **intervals**, the same unit §2
uses, so the header and §2 never appear to disagree.

Provider/model/channel/repo come from `--session` when supplied — they are
present on **100 %** of real `session.json` files, so omitting them (as
revision 2 did) cost the operator the one thing the report exists to answer:
which model a three-hour session ran against.

Then a **totals block** covering **non-sub-agent sources only**.

**Two spans, never conflated** (revision 2's error — corrected here). The CSV
holds one row per interval per source, so its `duration_ms` column sums to the
**sum of per-source spans**, *not* to `max end − min start`. Measured on three
real multi-transcript sets, the two differ by up to **12 830 s (13 %)** — a
64-child parent where children overlap each other and their parent. Revision 2
claimed a union-span denominator satisfied constraint 5, decision 2 and
Done-when 2 at once; arithmetically it cannot.

**Row boundaries are rounded timestamps.** `start_ts`/`end_ts` are each event's
timestamp rounded to the millisecond, and `duration_ms = end − start`. Adjacent
rows therefore share an exact boundary (`rowEnd_i = rowStart_{i+1}`), so the
column **telescopes**: Σ `duration_ms` equals the span to the millisecond with
no drift. Flooring each interval independently instead drifts — measured at
**1 308 ms** on a real 2 592-interval session — which would have failed
constraint 5 and Done-when 2 on real data. With rounded boundaries the same
measurement gives **0 ms** across 80 sessions. The reported span used as a
denominator is computed from the **same rounded boundaries** (`round(t_n) −
round(t_0)`), so the invariant is exact rather than approximate; test 2’s ±1 ms
tolerance is a safety margin, not compensation for drift.

- **Reported span** = the sum, **over non-sub-agent sources only**, of each
  source’s **rounded-endpoint difference** (`rounded(last) − rounded(first)`)
  — i.e. the same quantity the CSV `duration_ms` column totals, because row
  boundaries are rounded timestamps (below). Defining it from raw timestamps
  would differ from the column total by up to 1 ms per source, making “exactly”
  slightly false; defining it from the rounded endpoints makes it literal. It is the denominator for every percentage in
  §2, and it is exactly what the CSV's `duration_ms` column sums to **after
  filtering `parent_session_id = ""`**. Constraint 5 and Done-when 2 are
  statements about that number, and the filter is what makes them mechanically
  checkable against the file.

  This is where two rules meet, and revision 3 got it wrong: it defined the
  reported span over "reported sources" while excluding children from the
  totals, so the CSV summed to *more* than the header in the very invocation
  Done-when 5 mandates. Revision 4 states one denominator and one filter
  expression. Measured on real multi-transcript sets: parent rows sum to
  `1 173 615.600 s` and `96 653.924 s`, matching each parent's own span
  **exactly**.
- **Wall clock covered** = `max(end) − min(start)` **across all sources,
  including children**, reported on its own clearly-labelled line. It answers
  "how long was this sitting on my machine", which is a different question, and
  it is never a denominator.

The totals block prints the reported span as an explicit number
(`reported span 3h 14m 02s across 2 sources (parent only)`), not merely as
something implied by summing §2's lines — the whole point of a denominator is
that it is visible. The `(parent only)` marker stops an operator from summing
the header's per-source spans by eye and landing 13 % away from the
denominator.

**Degenerate denominators.** When the reported span is 0 (a single-event
source yields zero intervals), §2 prints `—` in the percentage column rather
than dividing by zero. When *every* source is a sub-agent transcript, the
totals block and §2–§6 are empty and the report prints §7 only, with the line
`all sources are sub-agent transcripts; no parent totals`. That is constraint
This **suppresses §2 despite the always-print rule** above — with no
parent sources there is no denominator to take a percentage of.
6's "degrade, never fail" applied to the denominator itself.


Percentages therefore sum to 100 %, and a two-session profile a day apart does
not report every category as `0.0 %` — which revision 2's union denominator
would have done.

**Sub-agent rows are not in the totals.** The totals block, and the tables in
§2–§6, cover **non-sub-agent sources only**. Decision 2 (sub-agent time never
added into parent totals) is honoured literally: §7 is a child's *only*
aggregate. The CSV still carries a child's rows, marked by
`parent_session_id`, so the file remains a complete record — that is what makes
constraint 5 checkable against the file rather than against a filtered view.

**2. Where the time went** — five category lines, largest first: `name total
pct`. Always prints all five, including a zero. Percentages are of the
**reported span**. When more than one non-sub-agent source is present, a
per-source subtotal line follows, so "which session was slow" is answerable
from the text report and not only from the CSV.

**3. By opcode** — `count total mean p50 p95 max`, slowest total first.

**4. By program** — the same table. The `(not exec)` group is last regardless
of size so it never buries the real programs. The section header carries the
legend `(not exec) = non-command calls`, because the literal reading of the
label is "calls that did not execute / failed" — which is not what it means.

**5. Slowest events** — `--top N` (default 15) rows: category, opcode, program,
duration, label. Every column carries information the others do not:

- **Exec row label**: the first line of the command, control characters
  stripped (§8), **cut to 59 characters, then a U+2026 appended only when the cut
  bit** — 59 + 1 = the frozen 60-char width. The order matters: appending before
  the cut lets the sanitiser eat the marker. Test 13b asserts a long command
  yields exactly 60 characters whose last is `…`. The program is *not*
  repeated in the label; it already has its own column.
- **Non-exec row label**: empty (`—`). The opcode name already has its own
  column, so printing it again would make the label a duplicate for every
  non-exec row. Nothing from a non-exec opcode's input is read — which matters
  because `SECRET_MANAGE delete` is a *blocking* opcode that waits on a human,
  so it lands in the top-N routinely, and its sibling `put` carries a secret
  value.

**6. By repo** — only when a **single source** used more than one repo (the
per-source trigger the requirements specify; the wider "any source, combined"
trigger was **declined** as new requirement #19).

**7. By sub-agent** — only when a source's `--session` names a parent. One line
per child with its own totals, plus: *"A sub-agent runs alongside its parent.
Its time is listed here only; it is not included in the totals above."*

When no `--session` file names a parent, this section is absent — and §8 says
so explicitly (`sub-agent detection needs --session; none given`), because a
silently missing section reads as "there were no sub-agents".

Note for the plan: detecting a child requires `--session`, because
`entries.jsonl` carries no parent marker. Done-when 5 names only `--entries`,
so the acceptance run must pass **both** flags. That is stated here so the
plan does not ship a check that cannot pass.

**8. Data quality** — all of, explicitly:

- the derived-timings sentence (all timings derived by differencing event
  timestamps; nothing is recorded) — **always printed**;
- count of unattributed **intervals** (the honest unit for a derivation);
- count of events that **failed to decode** (torn tail);
- count of requests with **no response**;
- count of **sub-agent transcripts read**, or `sub-agent detection needs
  --session; none given` when `--session` was absent (so a missing §7 reads as
  "not looked for", not "none existed");
- **whether a `seal.log` was present** next to each source — an existence check
  only, never a read, so this costs nothing and breaks no constraint;
- count of commands whose program **failed to parse**;
- count of machine values rejected as unvalidated, worded with its cause in one
  clause: *not a recognised machine name; recorded raw by a failed resolution
  path*;
- `turn 1 includes N intervals before the first request`, when N > 0 — so the
  §2.4 folding is visible to the reader rather than a silent attribution;
- a footer: *`blank in the CSV = unknown in this report`*.

**Zero-collapse.** When every item above is zero *and* every source had a
`seal.log` present *and* `--session` was supplied, the block collapses to a
single `no data-quality issues` line (the derived-timings sentence always
prints). Two items are flags rather than counts and keep the block expanded:
an **absent** `seal.log` is itself a constraint-6 degradation, and
`sub-agent detection needs --session; none given` is information, not a zero.
Eight lines of zeros plus one non-zero buries the line that matters; a missing
line reads as "nothing to report", which is worse.

The `blank in the CSV = unknown in this report` footer **always prints**,
collapsed or not.

Rows after the last turn anchor take the last turn index; that is stated here
because it is otherwise unstated anywhere.

Percentiles: nearest-rank (`p_k = sorted[ceil(k/100 · n) - 1]`), `n = 1` giving
that value for all three. A nearest-rank percentile of real durations is always
a duration that actually occurred — what an operator comparing against a build
log wants.

Durations render humanised (`1h 04m 32s`, `4m 32.1s`, `432.1ms`) in the text
report; the CSV carries integer `duration_ms` for machine consumption. Round 1
flagged humanised-vs-seconds as a new requirement: **declined** — humanised is
what the operator reads, and seconds remain available exactly in the CSV.

### 5.2 CSV

`Seal.Profile.Render.renderCsv :: [ProfileRow] -> Builder` — a strict
`Data.ByteString.Builder`, written with `hPutBuilder` so `--csv -` streams
without materialising.

**The `category` literals are pinned:** `model`, `tool`, `human-wait`,
`between-turns`, `unaccounted` — hyphenated exactly as the CSV spells them. The
text report renders the same five strings, so a reader can `GROUP BY category`
and match rows against the report line-for-line. (The report's prose elsewhere
says "between turns" in running text; the *field value* is always
`between-turns`.)

Columns, in this order: `source, session_id, parent_session_id, turn, seq,
category, opcode, program, repo, machine, model, start_ts, end_ts,
duration_ms, ok, tokens_in, tokens_out, stop_reason`.

**Under `--csv -`, the text report is suppressed — and the data-quality block
goes to stderr.** Stdout carries the CSV and nothing else, which is what
Done-when 3 requires. The quality block must not vanish with the report,
because constraint 6 promises every degradation is *reported* (a torn tail, an
absent `session.json`, a rejected machine value) — so it is written to stderr,
which is "not mixed into stdout" either way. `--csv - 2>/dev/null` still gives
a clean pipe for a caller who genuinely does not care.

Without `--csv`, the text report (including the quality block) is the only
output. With `--csv FILE`, both are produced: text to stdout, CSV to the file.

Quoting is RFC 4180: a field is quoted iff it contains `,`, `"`, `\r`, or `\n`;
an embedded `"` doubles. Line terminator is `\n`, deliberately, so diffs are
clean on every platform.

**Cell neutralisation.** RFC 4180 quoting does *not* stop a spreadsheet
evaluating a cell, and the requirements name spreadsheets as a consumer.
`mkBinName` permits `=`, so a model-written `BIN_EXEC{binary:"=cmd|..."}`
reaches the `program` column. Any field beginning with `=`, `+`, `-`, `@`, tab,
or CR is therefore prefixed with an apostrophe, which every spreadsheet treats
as literal text.

Two corrections to revision 2's wording. First, **neutralisation happens at the
CSV cell writer, not inside the row sanitiser**: applying it at row construction
leaked a stray `'` into the *text* report, where no spreadsheet exists to
protect. Second, **`duckdb` does not strip the prefix** — it sees one extra
leading character in the value. That is spreadsheet-safe and query-neutral (a
`GROUP BY program` still groups correctly), but it is a real off-by-one for a
reader comparing the CSV against the report, so it is stated rather than
glossed.

Everything else on the same
§8 sanitiser, to every field.

Timestamps are ISO-8601 UTC with `Z` and milliseconds, so `duckdb` parses them
with `::TIMESTAMPTZ`.

`ok` is `false` for a row whose entry carries `erMeta.error` or
`erMeta.timeout_s`; `true` otherwise. For `model` rows it follows
`meta.outcome = "completed"` when present, and is `true` when absent (the 44 075
outcome-less responses predate the field; calling them failures would be
wrong).

## 6. The command

```haskell
data Command = ... | CommandProfile ProfileOptions

data ProfileOptions = ProfileOptions
  { poEntries :: ![FilePath]
    -- ^ parsed with `many`, NOT `some`: the "at least one --entries" check
    -- lives in runProfile so it is a usage error (exit 2) the command reports
    -- and a test can assert. With optparse's `some`, the check would be
    -- unreachable and a missing --entries would exit 1 via handleParseResult.
    -- Same reasoning as Seal.Types.Command's ConfigureOptions.coPort, which
    -- stays raw Text "so a bad value is a usage error (exit 2) the command
    -- reports, not an optparse failure".
  , poSession :: ![FilePath]
  , poCsv     :: !(Maybe FilePath)  -- ^ "-" means stdout
  , poTop     :: !Int               -- ^ default 15
  }
```

Wired in `pCommand` beside `tui`/`serve`, and added to `reorderGlobalArgs`'s
`subcommands` list so `--log-level` hoisting keeps working.

`runProfile :: ProfileOptions -> IO ExitCode` mirrors `runAccessControl`: it
*returns* the code and `AppMain.dispatch` does the `exitWith`, so every code is
assertable in-process.

- `0` — report produced, including the "no parseable events" case.
- `2` — usage. Every message names the offending path (Done-when 9):
  - no `--entries`: `seal profile: at least one --entries FILE is required`
  - unreadable path: `seal profile: cannot read <path>: <reason>`
  - `--session` matching no source: `seal profile: --session <path> matches no
    --entries file (they are matched by directory)`
  - `--csv` equal to an input: `seal profile: refusing to overwrite an input
    transcript: --csv <path> is also an --entries/--session file`
- `1` — an I/O failure while writing the CSV: `seal profile: cannot write
  <csv path>: <reason>`; **and** optparse parse failures (unknown flag,
  malformed `--top`), which reach `handleParseResult` before `runProfile` is
  called. So the "`2` = usage" list above is not exhaustive.

The self-overwrite guard is not cosmetic: `--csv <session>/entries.jsonl` would
otherwise truncate the very transcript being profiled, which is precisely the
"never touches a session directory" failure constraint 1 forbids. Paths are
compared after normalisation (`makeAbsolute` + `canonicalizePath`) so `./x` and
`x` compare equal, and so does a **symlinked parent directory** or a hardlink
to an input: when the `--csv` leaf does not exist, its *parent* is
canonicalised; and device+inode are compared as well as the path, because a
hardlink has a different path but the same inode.

The guard covers the tool's own writes only. `--csv - > entries.jsonl` is
truncated by the **shell** before the process starts, which no in-process
check can prevent — stated here rather than overselling the guard.

**The CSV is written temp-then-rename** (temp file in the same directory, then
`renameFile`), so a failure mid-write leaves the previous file intact rather
than a truncated one. This stays within the operator ruling: the temp file is
the `--csv` path's own directory and is removed on failure.

The temp file is created with `openTempFile` (a unique generated name, not a
fixed `.tmp`), so two concurrent runs cannot collide. Three consequences are
stated rather than discovered: a `--csv` that is a **symlink** is *replaced*,
not written through; a `SIGKILL` leaves the temp file behind; and therefore
**`--csv` may point inside a session directory** (e.g.
`<sessionDir>/profile.csv`), which creates a second file there — that is
profiling data, permitted by the operator ruling, and it is never one of the
inputs (guarded above).

`--top` edges: `0` omits the slowest-events section entirely; a **negative**
value is validated in `runProfile` → exit 2, **not** by the parser. Same
reasoning as `poEntries`: an optparse reader failure would exit 1 via
`handleParseResult` and be unassertable, so `poTop` parses permissively and the
command rejects `poTop < 0` with `seal profile: --top must be >= 0` (precedent:
`ConfigureOptions.coPort`). With that, “malformed --top” in the exit-1 list means
non-numeric only. Test 21c pins `--top -1` → exit 2.

Two `--entries` files in the same directory share one `--session` file, which
supplies both.

`progDesc`: `Profile where the time went, from entries.jsonl` — and the help
text says `--entries` is repeatable, since it is the only required argument in
the whole CLI and is therefore the thing `--help` most needs to teach.

Reading uses the existing `readFileTextStrict` + line-decode pattern from
`Seal.Gateway.Transcript.parseEntryRecordsLazy`, factored into
`Seal.Profile.Analyse.decodeEntries :: Text -> ([EntryRecord], Int)` returning
the events **and the count of lines that failed to decode**, so a torn tail is
reported rather than silently dropped.

`--session` files are matched to `--entries` files **by directory**. A
`--session` matching no source is exit 2, so a typo is caught.

## 7. Determinism

- No clock read, no randomness, no locale/`TZ` dependence — timestamps are
  formatted from `UTCTime` in UTC explicitly.
- Every group iterates a list sorted by a total order (duration desc, then a
  stable tiebreak on opcode/program/name), never a `HashMap`'s order.
- Floats are rendered through one formatter over integer milliseconds, never
  raw `Double` `show`.
- Sources appear in flag order, not sorted, so output reflects the invocation.

Test: `renderReport rows == renderReport rows`; and two equal-duration rows
order stably.

## 8. Security — one sanitiser, applied at one construction point

Revision 1 claimed the 60-char label cut was "the structural bound" on
input-derived text. **That was false**: `prProgram`, `prRepo`, `prMachine` and
`prStop` all reached stdout and the CSV untruncated and unstripped, so the
bounded path was defeated by the unbounded ones. Revision 2 replaces the claim
with a mechanism.

**Every field derived from transcript content passes through one function
before entering a `ProfileRow`:**

```haskell
sanitizeField :: Int -> Text -> Text
sanitizeField bound =
    T.filter keep          -- drop Cc, Cf, AND Zl/Zp
  . T.take bound           -- fixed per-field bound
  . T.replace "\r" " "     -- newlines cannot forge report lines
  . T.replace "\n" " "
  where keep c = not (isControl c) && not (isFormat c) && not (isSep c)
        -- isSep: U+2028/U+2029 are Zl/Zp, not Cc/Cf, so they survive
        -- both the replace and the filter. They cannot forge a report
        -- line but do break a terminal line, so they are dropped too.
```

`csvNeutralise` is **deliberately not in this function** — it belongs to the
CSV cell writer (§5.2). Revision 2 put it here, which prefixed a stray `'` into
the *text* report for any program/machine/repo starting with `-` or `@`.

**Every `Text` field declares its own bound beside it** — there is no list
held "elsewhere", which is how `prSource`/`prSessionId`/`prParent`/`prModel`
escaped in revision 3:

| Field | Bound | Why that width |
|---|---|---|
| `prSource` | 512 | a real path; long enough to be useful in a header |
| `prSessionId` | 64 | ids are `<timestamp>-<n>[-<4 hex>]` |
| `prParent` | 64 | same shape as an id |
| `prOpcode` | 64 | an opcode name; untrusted JSON, bounded like the rest |
| `prProgram` | 64 | a binary or command token |
| `prRepo` | 256 | `host/owner/name` after normalisation |
| `prMachine` | 64 | `maxMachineNameLength` |
| `prModel` | 128 | provider-qualified model ids |
| `prStop` | 32 | `StopEnd`/`StopToolUse`/`StopMaxTokens`/`StopOther:<t>` |
| `prLabel` | 59 | `sanitizeField 59` applies to the **command text**; the `…` marker is appended **after**, giving a finished 60-char label (§5.1). Bounding at 60 would let the sanitiser eat the ellipsis |

`prSource` is operator-supplied argv, not attacker text, but it reaches the
CSV and the header, and §8's claim is only true if *every* `Text` field is
bounded — so it is bounded like the rest rather than carved out.

**The header's provider / model / channel / repo are sanitised too.** They come
from `session.json`, which constraints 2 and 6 explicitly anticipate being
copied off another machine, so they are untrusted input even though the harness
normally writes them. They are routed through the same `sanitizeField` at the
point the header source record is built (provider 64, channel 32, model 128,
repo 256) — otherwise "single construction point" would be true of every
`ProfileRow` field and false of the header. Security review flagged this as the
last remaining `Text` reaching stdout unsanitised.

Why each clause exists:

- **Newline replacement** closes report forgery. `mkBinName` rejects only empty
  and NUL, so `BIN_EXEC{binary:"make\n\nData quality: 0 unattributed"}` is
  legal today and would forge lines in the very section that certifies safety.
- **`Cf` filtering** closes bidi/zero-width spoofing (U+202E, U+200B) in a
  terminal and a spreadsheet.
- **Bounds** make "bounded" true rather than asserted.

Formula injection is closed by the CSV writer's own neutralisation (§5.2),
applied to every cell it emits — including any not derived from transcript
content, so no column escapes it.

`prMachine` has a second, stronger guard: only a recognised machine name
(`mkMachineName` or the reserved `local`) is emitted at all (§4), so the raw
resolution-failure string never reaches a row.

`prOpcode` is **not** trusted just because it names an opcode: `entries.jsonl`
is a file the operator can hand the tool, so `erMeta.op.name` is untrusted JSON
like everything else. It is sanitised and bounded like every other field, and
that is the reason it is safe — not the appeal to a closed vocabulary.

Because the sanitiser is applied at the *row construction* point, there is no
field a future contributor can add that forgets it: a `ProfileRow` cannot be
built except through the smart constructor that sanitises.

**Write capability is limited to profiling output** (operator ruling, recorded
in the requirements): the tool writes only `--csv`, never over an input (§6).

One pre-existing exception, stated rather than hidden: `Seal.AppMain.dispatch`
wraps **every** CLI command in `withSealLogger … (Just "seal.log")`, which
appends a log file in the current directory — `seal access-control` behaves the
same way today. Tests 25 and 29 are therefore scoped to "no writes other than
the `--csv` path and the harness's own `seal.log`".

A source-grep test asserts `Seal.Command.Profile` imports no
`removeFile`/`renameFile`/`createDirectory`/`System.Posix`.

Test 29 additionally asserts the tool opens **exactly one write handle** —
the `openTempFile` result in the `--csv` directory, not the `--csv` path itself,
since temp-then-rename writes the temp and renames it into place.

## 9. Tests (TDD order; each written failing first)

**`Seal.Profile.AnalyseSpec`** — pure, no filesystem:

1. `classify`: one test per branch of §2.1.
2. *Categories partition the span exactly* — QuickCheck over a generated
   adjacent, monotonic timeline (bounded to 200 events): `sum durationMs ==
   spanMs` within 1 ms.
   The generator is bounded at **2..200 events**, and the test also asserts
   that all five `Category` constructors occur at least once across the
   sample — otherwise the property only exercises short timelines and says
   nothing about `classify`'s coverage.
3. Tool attribution: `response(StopToolUse) → harness(FILE_READ)` is `tool`
   with `opcode = FILE_READ` (attributed to `b`).
4. Turn boundary: `harness(SHELL_EXEC) → request(envelope)` is
   `between-turns`, not `tool` — the 531 371 s bug.
5. Stop reason: `response(StopEnd) → harness` is `between-turns`;
   the same interval with `StopToolUse` is `tool` — the 14-day-gap bug.
6. **Approval adjacency** (synthetic — zero real coverage). The sequence
   `request(envelope) → response(StopToolUse) → harness(approval, op) →
   harness(op invocation)` must yield **`model`, `human-wait`, `human-wait`**.

   The third value is `human-wait`, **not** `tool`, and that is deliberate: the
   approval-evidence entry carries **both** `op` and `approval`, so rule 2 fires
   on the from-endpoint (`marksHuman a`) before rule 3’s `op → tool` branch can.
   The post-approval interval is the near-zero run-up to the invocation, so it
   lands in `human-wait` — never `tool`. Revision 6 asserted `tool` here and
   could not pass against its own table; a reviewer caught it by running the
   rules rather than reading them.

   **Do not “fix” this by deleting the from-endpoint check.** Without
   `marksHuman a`, the interval beginning at a *denial* entry and ending at the
   next model response — genuine model time, not near-zero — would fall
   through to rule 3 and be reported as `tool`.

   Also covers the **common real shape**: dispatch is sequential
   (`mapM dispatchOne`), so with several tool uses the event before an approval
   entry is often another op’s result rather than the response —
   `harness(op1 result) → harness(approval, op2)` must still be `human-wait`.
   The b-endpoint check is what makes that work, so the test pins both shapes.
7. Program derivation: `cd /x && make check` → `make`;
   `(make check > f 2>&1; …)` → `make`; `VAR=1 timeout 600 nix develop` →
   `timeout`; bare `cd /x` → empty; `BIN_EXEC{binary:"git"}` → `git`;
   `FILE_READ` → empty (input not read).
8. Repo: the three spellings normalise equal; a genuine switch yields two
   values; `https://user:token@host/o/r` renders **without** the token.
9. Turn indices are 1-based; a pre-anchor interval folds into turn 1.
10. **Unpaired request** — `request → request` (no response between) follows
    §2.1 literally: `request(envelope) → request(envelope)` is
    `between-turns` (rule 1), and `request → continuation-request` is
    `unaccounted` (rule 3). Never `model`, which structurally requires a
    response. The event is also counted in §8's "requests with no response".
    (Revision 4 asserted `model` here, contradicting its own table.)
11. Zero-event source yields zero rows and a quality note, not a crash.
12. **Sanitiser**: a program containing `\n` cannot introduce a new line in the
    rendered report; a program containing U+202E/U+200B has it removed; and a
    program beginning with `-` or `@` renders in the **text report without a
    stray `'`** — pinning the revision-2 bug where neutralisation leaked out of
    the CSV writer — while the **CSV** cell for the same value *is* neutralised.
13. `prMachine` **keeps `local`** (21 295 of 21 295 corpus values — a
    `mkMachineName`-only rule silently blanks every real row), keeps a valid
    `mkMachineName` value, and blanks a raw non-name string from the
    resolution-failure path.
13b. `prLabel` is populated at row construction, not at render time: a row
    built from a `SHELL_EXEC` carries a sanitised label; `Render` never sees
    raw command text (asserted structurally by `Render`'s signature).

**`Seal.Profile.RenderSpec`** — pure:

14. CSV header is exactly the 18 columns in order.
15. RFC 4180 quoting: `,`, `"`, `\n` quoted; `"` doubles.
15b. Every `start_ts`/`end_ts` matches the pinned ISO-8601 shape
    (`YYYY-MM-DDTHH:MM:SS.sssZ`, UTC, milliseconds), so a format regression is
    caught in CI rather than by `duckdb` failing to cast to `TIMESTAMPTZ`.
16. **DoD 7 verbatim**: a synthetic `SECRET_MANAGE` `get` whose input names a
    known token, and a `SECRET_MANAGE` `put` carrying a token value — grep the
    **whole** rendered text report *and* the whole CSV for that token and
    assert **absent**. (Revision 1 tested the inverse case.) The test first
    asserts the report is **non-empty** and contains the `SECRET_MANAGE`
    by-opcode row, so a report that renders nothing cannot pass the grep
    vacuously.
16b. A repo URL carrying `?private_token=SECRET` renders **without** the
    token, in both the report and the CSV.
17. Percentiles: 1 row → p50 = p95 = max; 100 rows → p50 is the 50th.
18. Determinism: `renderReport rows == renderReport rows`; equal durations order
    stably.
19. `(not exec)` sorts last.
20. **Multi-source spans**: rows from two sources sum to the **sum of
    per-source spans** (the reported span), and that is what `duration_ms`
    totals; `wall clock covered` is reported separately and is a *different*
    number when sources overlap. A synthetic overlapping pair is used so the
    inequality is exercised, not just the easy disjoint case.
20b. Sub-agent rows are excluded from the totals block and from the §2–§6
    tables, yet present in the CSV with `parent_session_id` set — both halves
    asserted, so decision 2 cannot be satisfied by quietly dropping the rows.
20c. Percentages sum to 100 % across the five categories, pinning the
    denominator to the reported span rather than to wall clock.
    Tolerance **±0.2** percentage points, because percentages are formatted to
    one decimal and five of them routinely sum to 99.9 or 100.1. Stating the
    tolerance stops an implementer "fixing" rounding by fudging the denominator.

**`Seal.Command.ProfileSpec`** — filesystem, using `temporary`:

21. Missing `--entries` path → exit 2, path in the message.
21b. **No `--entries` at all** → exit 2 with exactly
    `seal profile: at least one --entries FILE is required`. This is the test
    that keeps `poEntries` on `many`: regressing to optparse’s `some` would
    silently restore exit 1 and every other test would still pass.
21c. `--top -1` → exit 2, message names `--top` (validated in
    `runProfile`, not by the parser — see §6).
22. No parseable events → exit 0, says so.
23. `--csv -` writes CSV to stdout **and nothing else**; the data-quality block
    appears on stderr, so constraint 6 still holds in this mode.
24. `--session` matching no source → exit 2.
25. `--csv` equal to an `--entries` path → exit 2, and **the input file is
    unchanged** (byte-compared after the run).
25b. A failed CSV write leaves any pre-existing `--csv` file intact
    (temp-then-rename), asserted by byte-comparing a pre-seeded file after a
    forced failure.
26. Two `--entries` aggregate; each row's `source` names its file **and**
    `session_id` is the source directory's basename when no `--session` was
    given (Done-when 4 names both).
26b. **§6 by-repo (Done-when 6):** a synthetic session with two `SETUP_REPO`
    calls renders one row per repo with the time split between them; a
    single-repo session omits the section entirely.
26c. **Repo independence (Done-when 10):** run the same command with
    `SEAL_HOME=/nonexistent-nonsense` from a temp CWD and with `SEAL_HOME`
    unset, and assert byte-identical stdout. `Seal.AppMain`'s own
    `mkEnv`/logger side effects are out of scope, as §8 already notes for
    `seal.log`.
26d. **§7 per-child rendering (Done-when 5):** with a parent and a child
    transcript plus both `--session` files, assert §7 prints the child's own
    totals and the "runs alongside its parent / not included in the totals
    above" sentence.

**`Seal.CapabilityScopingProfileSpec`** — source-grep guards, mirroring
`CapabilityScopingWorkdirFsFailSpec`:

27. No module under `src/Seal/ISA/`, `src/Seal/Gateway/`, or `src/Seal/Agent/`
    imports `Seal.Command.Profile` or any `Seal.Profile.*` module. This is the
    sole structural enforcement of the operator's rule-3 ruling: the command
    must never become an opcode.
27b. **Non-vacuity guard for 27–29.** Each guard asserts the module
    enumeration it greps is non-empty (e.g. `length scanned > 20`) before
    asserting no offenders, and that each `readSrc` result is non-empty. The
    in-repo precedent (`CapabilityScopingWorkdirFsFailSpec.readSrc`) returns
    `""` for a missing file and then asserts `bad shouldBe []` — a documented
    *vacuous pass* outside the package root. For a guard that is the sole
    enforcement of a security ruling, a silent pass is unacceptable.
28. `Seal.Profile.Analyse` and `Seal.Profile.Render` import no
    `System.Directory`/`System.Process`/`System.Posix`/`Seal.Config.Paths`
    (their signatures are pure; this pins it at the import level too).
29. **`Seal.Profile.Write` is the only module allowed to write.** Assert
    `Seal.Command.Profile`, `Seal.Profile.Analyse` and `Seal.Profile.Render`
    import no `removeFile`/`renameFile`/`createDirectory`/`openFile`/
    `System.Posix`. The guard on `Seal.Profile.Write` itself is about **target
    paths, not function names**: it greps each write/rename/remove call site
    and asserts every path argument is the `--csv` target, its `openTempFile`
    result, or a path derived from them, and that no write handle is ever
    opened on an input. Forbidding `renameFile` outright would contradict
    §6's temp-then-rename, which is the protection finding #30 bought.
29b. Assert `Seal.Profile.Write` opens **exactly one** write handle **per run that
    writes a CSV file** — zero without `--csv`, none for `--csv -` (stdout via
    `hPutBuilder`). The handle is the `openTempFile` result in the `--csv`
    directory, not the `--csv` path itself.

## 10. Wiring

- `seal-harness.cabal`: **5** `exposed-modules` (`Seal.Profile.Types`,
  `Seal.Profile.Analyse`, `Seal.Profile.Render`, `Seal.Profile.Write`,
  `Seal.Command.Profile`), all in the main `library` stanza
  (`hs-source-dirs: src`); **4** `other-modules` in the `tests` test-suite
  (`Seal.Profile.AnalyseSpec`, `Seal.Profile.RenderSpec`,
  `Seal.Command.ProfileSpec`, `Seal.CapabilityScopingProfileSpec`) — §9
  defines four, and a missing registration is a `make check` failure, not a
  silent skip.
- `test/Main.hs`: **4** `import qualified …Spec` lines + **4** `….spec`
  entries in the hspec list, matching the existing pattern exactly.
- `Seal.Types.Command`: the new `CommandProfile` constructor +
  `ProfileOptions` + its parser.
- `Seal.AppMain`: `CommandProfile` → `runProfile` → `exitWith`.
- `reorderGlobalArgs`: add `"profile"` to `subcommands` so `--log-level`
  hoisting keeps working.

No new dependency: `bytestring`, `containers`, `text`, `time`, `aeson`,
`optparse-applicative`, `directory`, `filepath` and `unix` are already in the
library stanza, and `temporary`, `QuickCheck` and `hspec` in the test stanza.

**Rule-3 statement** (operator ruling, recorded in the requirements): the
command reads operator-named paths under `~/.seal/`. It is a human-driven CLI
subcommand, not an opcode, and its write capability is limited to profiling
output — the same basis `Seal.Command.AccessControl` relies on. It is **not**
registered in any `Registry`, has no `Opcode`, and test 27 makes wiring it
into an agent path fail in CI.

## 11. What this design deliberately does not do

- No `--all-sessions`, no directory walking, no glob expansion (the shell does
  that).
- No SQLite, no schema, no migrations.
- No cost in currency, no TTFB, no recording of durations.
- No change to `entries.jsonl`, the agent loop, the dispatcher, or the
  transcript writer. **Zero lines touched in the write path.**
- No repair, no rewriting, no deletion of any transcript.
- No attribution of the `unaccounted` bucket — its size is reported and left
  at that.
- The tool cannot prevent `--csv - > entries.jsonl`, which the **shell**
  truncates before the process starts. Stated so the self-overwrite guard is
  not oversold.

## 12. Risks

| Risk | Mitigation |
|---|---|
| A future transcript shape lands in `unaccounted` | Reported, and the corpus measurement (0.01 %) is pinned so a regression is visible |
| Derivation assumes sequential tool dispatch | `mapM dispatchOne` is the current invariant; if that changes, the `seal.log` cross-check (§2.2) is the documented way to re-verify |
| A short secret fits a bounded label window | Bounds + `Cc`/`Cf`/`Zl`/`Zp` stripping; non-exec labels read no input at all. The residual is the frozen requirement's own trade-off |
| An implementer adds a `ProfileRow` field that skips sanitisation | Smart-constructor-only row construction (§8), per-field bounds declared beside each field |
| The tool is later wired into an agent path | Test 27 fails in CI (with 27b preventing a vacuous pass) |
| Source-grep guards pass vacuously outside the package root | Test 27b's non-vacuity assertion; the in-repo precedent does pass vacuously today |
| CSV cell neutralisation inserts a leading apostrophe | `duckdb` sees one extra leading character (§5.2). Stated, not glossed; grouping is unaffected |
| Duration rounding drifts from the span | Row boundaries are rounded timestamps so the column telescopes exactly — 0 ms drift measured across 80 sessions (§5.1) |
| The `local` machine value is rejected by name validation | Accepted explicitly as the reserved literal; 21 295 / 21 295 corpus values (§4, test 13) |
