# `seal analyze` — transcript analysis — Design

**Requirements**: [`docs/superpowers/requirements/2026-12-22-analyze-subcommand-requirements.md`](../requirements/2026-12-22-analyze-subcommand-requirements.md)
(approved and frozen 2026-12-22, with the `--session-dir` / `-s` amendment).

**Status**: revision 5 — Design Review Gate delta round complete (all five
returned CHANGES REQUIRED, on a narrow set of text-level and one-real-bug
items).

## Revision 5 changes (delta round on rev 4)

The delta round confirmed the rev-4 direction and found **one real defect**
(the `rpDropped` guard misfires for a small conversation, shipping a report
that reads "truncated, 0 messages dropped"), **three more pre-existing leaks**
in code rev 4 had not reached, and a clutch of text contradictions in the
examples. Two reviewer claims were wrong and are recorded as such.

| # | Finding | Reviewer | Bucket | Change |
|---|---|---|---|---|
| 118 | `rpDropped = if length sendMsgs > length msgs then … else 0` misfires when `3 <= rpTotal <= ~8`: `truncateMessages` can return `notice : 2` = 3 messages for an 8-message list, so `3 > 8` is False and the report says truncated with 0 dropped. | Architect | IN SCOPE | Detect the notice **by value**, not by length: `rpDropped = case sendMsgs of (m:_) | m == truncationNoticeMsg -> length msgs - (length sendMsgs - 1); _ -> 0`. Test: `rpTotal = 8` forced to `tcMinKeep` → `rpDropped == 6`. |
| 119 | `stRepo`'s initialiser (`Analyse.hs:226`) is `sanitizeField 256 <$> srcRepo src` — it never calls `normaliseRepo`, so `session.json`'s `repo_url` userinfo/`?token` reaches `prRepo`, the CSV, §6 and the header's `ssRepo`. Rev 4 hardened only the `SETUP_REPO` write site. | Security | IN SCOPE | One shared helper — `sanitizeField 256 . normaliseRepo` — applied at **every** `prRepo` write site (init, `SETUP_REPO`, and `SourceSummary.ssRepo`). |
| 120 | Tokenising `program` does not stop a secret in the first token: a lone `AWS_SECRET_ACCESS_KEY=wJalr…` is returned whole by `dropAssign` (`Analyse.hs:170-174`, `rest == null`); `TOKEN="ghp_aaaa bbbb" curl` is not quote-aware and emits `bbbb"`; `BIN_EXEC {"binary":"https://user:pw@host"}` emits the URL. | Security | IN SCOPE | `dropAssign` returns `Nothing` for a lone assignment and is quote-aware; the three literals become test vectors (test 30d). A secret-shaped first token is not emitted (the repo's `Seal.Security.Scrub` or a documented residual). |
| 121 | "strip userinfo first" is inert if `normalizeRepoUrl` ends the authority at `?`; and "result contains no `@`" is a wrong invariant (`https://host/@org/repo`, `git@host:org/x` are legitimate). | Security | IN SCOPE | The stripper drops through the **last** `@` before the first `/` of the pre-`?` authority; replace the `@`-free invariant with a table test over `https://user:pa?ss@host/x`, `https://tok@host/x`, `git@host:org/x#frag`, `https://host/@org/repo`. |
| 122 | `prLabel` is left in `ProfileRow` after the exec label is dropped; test 33 would demand a bound for a field nothing sanitises. | Security | IN SCOPE | Delete `prLabel` from the row type; remove the `Render.hs:251` suffix; assert the CSV has no label column. |
| 123 | `Analyse` importing `Seal.ISA.RepeatDetect` (for `canonicalKey`) drags `Control.Concurrent.STM` into a module the guard declares IO-free; "Render never names `canonicalKey`" is weak. | Security | IN SCOPE | Assert `Analyse`/`Context`/`Render` never import `Seal.ISA.RepeatDetect` at all; extract `canonicalKey` to a pure module (or add RepeatDetect to the IO-free set). |
| 124 | Guard exemption by directory prefix leaves `Seal.Command.Analyze` outside the exempt set (trips IO-free) or, if widened, unguarded. | Security | IN SCOPE | Enumerate the exempt modules **literally**; keep `Seal.Command.Analyze` in the scanned-for-IO set. |
| 125 | The IO-free list omits `Debug.Trace` (a pure-module stderr leak), `Data.Text.IO`, `Data.ByteString.IO`, `System.Directory`, `System.Process`, `System.Posix`, `Unsafe.Coerce`; the check is direct-only. | Security | IN SCOPE | Extend the list; add `Seal.ISA.Dispatch` and `Seal.Security.*` to the forbidden imports; include `ContextTruncation` in the IO-free set. |
| 126 | No test asserts the **inverse** of the opcode guard: no ISA registry entry named analyze, `src/Seal/ISA/` names no `Analyze`, `Seal.Analyze.Write` imports no ISA dispatch. | Security | IN SCOPE | A named guard test for the inverse. |
| 127 | `--csv` inside `~/.seal/` is a lexical prefix test: `../`, relative paths and symlinks defeat it; the temp sibling file is not covered. | Security | IN SCOPE | `realpath` the parent **before** the prefix check and before any temp file; refuse on the resolved path and the temp path. |
| 128 | Non-vacuity: a rename could shrink the guard scan silently. | Security | IN SCOPE | Assert the scanned-module count ≥ expected and each named module resolved. |
| 129 | The `src/` scan excludes only the post-rename path; mid-rename the analysis modules' own `Seal.Profile.*` imports trip it. | Architect | IN SCOPE | The exclusion matches **both** `src/Seal/Profile/` and `src/Seal/Analyze/` until the rename lands. |
| 130 | `:210-214` is **five** entries (`:214` is `Seal.Command.Profile`) and `:724-727` is four test modules; §10 named them as one group. | Architect | IN SCOPE | Name `:214` (`Seal.Command.Profile`) and `:724` (`Seal.Command.ProfileSpec`) as rename sites; `:725` `CapabilityScopingProfileSpec` **is** renamed (its own header says "the structural guards for `seal profile`") — see 145. |
| 131 | Second request denominator: `85 of 1,334` beside §10's `1,241 of 1,340`. | PM, Designer | IN SCOPE | Label it: `1,334 of 1,340 requests had a recorded usage`. |
| 132 | The calibration prose is written for the "present" state only; in the none / window-unknown / no-replay states the truncation clause has no referent. | PM | IN SCOPE | Omit the truncation clause unless the state is "present". |
| 133 | `repeats = invocations − distinct inputs` reads as "one command repeated 155 times"; with per-input rows gone the label misleads. | PM | IN SCOPE | Column named `redundant` with a footnote: `redundant = invocations − distinct inputs (an aggregate, not one command repeated)`. |
| 134 | The summary's left endpoint `1.0x` is typed prose, not drawn from the rows (measured 0.97x). | PM | IN SCOPE | Every number in the summary is computed from the same rows the table prints; a test on a synthetic session whose first request is not 1.0x. |
| 135 | Summary order: `after truncation ~0.9x (median 0.93x); highest 5.0x at request 100` reads as a self-contradiction. | Designer | IN SCOPE | Reorder: untruncated climb → the outlier peak (first truncated) → collapse to ~0.9x. |
| 136 | `full` is an undefined column, and it prints `—` at a truncated row where row 100 has a value. | Designer | IN SCOPE | Define it in the legend (`full = the untruncated estimate for this request`); `—` only when the row is untruncated (where `full == estimate`). |
| 137 | §10's nil lines embed the heading while the present case puts the heading on its own line. | Designer | IN SCOPE | One form: heading on its own line, the nil text indented under it — in §10 and §11 both. |
| 138 | Precedence of the two `unknown` states is unspecified. | Designer | IN SCOPE | `no request could be replayed` wins (the stronger statement). |
| 139 | `--top` governs five lists, but §11's two tables are a sixth and seventh, unbounded, and the cap-hit index list prints inline. | Designer | IN SCOPE | State that §11's two tables print in full (bounded by opcode count), and show the sampled inline index form. |
| 140 | `ratio` at one decimal cannot show whether a row sits above the 1.25x mark. | Designer | IN SCOPE | State the mark uses the unrounded ratio. |
| 141 | Test 33 (`boundFor` equality) is unwritable at value level if the call sites pass literals. | CTO | IN SCOPE | Test 33 is a **source grep**: `sanitizeField` sites take their bound from `boundFor`, not a literal. |
| 142 | Rev-4 render rules (regime always-rows + stride, `--top 0` suppression, four §10 nil states) have no test numbers. | CTO | IN SCOPE | Named as tests 35, 36, 37. |
| 143 | The exec-label drop changes existing rows — needs a note. | CTO | CONSTRAINT CORRECTION | Keep the drop; one CHANGELOG/handoff line that the slowest-events exec label is removed (information loss: only the first token survives). |
| 144 | `BIN_EXEC` first-token truncates a legitimate binary path with a space. | CTO | IN SCOPE | Stated as a known limitation in §8. |
| 145 | **Architect: `CapabilityScopingProfileSpec` is "unrelated" and must not be renamed.** | Architect | **CONSTRAINT CORRECTION — wrong** | Its own header reads "The structural guards for @seal profile@" — it is this command's guard and *is* renamed. |
| 146 | **Architect: `Handles/Transcript.hs` "does not exist".** | Architect | **CONSTRAINT CORRECTION — wrong** | It exists (42 KB); `writeOne` is at `:356-367`. The cite stands. The clamp is to `[0, lineCount]`. |
| 147 | Residual: if `seal` is on the agent's `BIN_EXEC` allowlist, an agent can read the report. | Security | NEW REQUIREMENT | **Declined** — record in the residual-risk table beside "never an opcode". |

## Revision 4 changes (round 3)

Round 3: CTO **APPROVED**; PM, Architect, Designer, Security NEEDS_REVISION.
Two findings are user-visible errors in rev 3's own examples and are fixed
first — the calibration summary line was **false** (it said `last 4.3x`; the
last request is **0.89x**) and the "largest estimated kind" line contradicted
the table above it.

**The corrected calibration story (measured on session 20261219-225206-751).**
The ratio is not a single number that "goes up":

| | n | median | min | max |
|---|---|---|---|---|
| untruncated requests | 99 | 1.85x | 0.85x | **4.28x** (at request 99) |
| truncated requests | 1,235 | 0.93x | 0.53x | 4.99x (at request 100) |

The over-estimate **climbs while the conversation is untruncated** (1.0x at the
start → 4.3x by request 99, as thinking accumulates), **then collapses** when
truncation fires (the sent request is the last 20 messages, so the estimate is
small and the ratio drops to ~0.9x). 85 of 1,334 requests are above 1.25x.
The summary line now states that shape; the regime rows show it.

| # | Finding | Reviewer | Bucket | Change |
|---|---|---|---|---|
| 77 | §9 summary `first 0.9x → last 4.3x` is **false**: 4.3x is the last *untruncated* request; the last request's ratio is **0.89x**. The line also hides the shape (climb, then collapse). | Designer, PM | IN SCOPE | §5.1 §9: the summary states the measured shape — `highest 5.0x (request 100, first truncated); untruncated requests climb 1.0x → 4.3x (median 1.85x); after truncation ~0.9x (median 0.93x); 85 of 1,334 above 1.25x`. |
| 78 | "largest estimated kind: thinking (43.6%)" contradicts the table above it — **tool-result is 53.0%**, the largest. | Designer, PM | IN SCOPE | The line is reworded to what it means: `thinking is 43.6% of the estimate — the kind the estimate counts that the provider path may drop`. Never the word "largest". |
| 79 | "largest over-estimate 5.0x (request 100)" reads as a unique argmax; 5.0x is the max across ~1,235 truncated requests. | Designer | IN SCOPE | `highest 5.0x at request 100 (the first truncated)` + the count above 1.25x. |
| 80 | `rpDropped = rpTotal - (rpKept - 1)` is **wrong when nothing was truncated** (yields 1), and `rpTruncate`'s predicate (system+tools in the estimate) differs from `truncateMessages`'s own guard (`currentTokens <= budget` over messages only, `ContextTruncation.hs:249`), so a boundary band can return the list whole. | Architect | IN SCOPE | `rpDropped` is **0 unless the notice was actually inserted**: `rpDropped = if rpKept > rpTotal then rpTotal - (rpKept - 1) else 0`. Test 3 adds the non-truncating case (`rpDropped == 0`). |
| 81 | `rpKept >= 3` asserted as an invariant; the `:249` guard bypasses `tcMinKeep` and can return 1–2 messages whole. | Architect | IN SCOPE | The invariant is scoped: `rpKept >= 3` **on the truncated path only**; elsewhere `rpKept == rpTotal`. |
| 82 | End-of-stream `written == length conversation.jsonl` false-positives on the `/model`, `/stop` short-list writes (writer advances by `length new`, the analysis by `newLen`). | Architect | CONSTRAINT CORRECTION | The counter clamps to the lines available in `conversation.jsonl`; the check becomes **informational** (`attribution note: N lines not attributed`), not an error. |
| 83 | `imageCost` "model name does not imply" heuristic can disagree with `imageCostModelFor`'s provider-first clause (`ContextTruncation.hs:69-70`) used at `Loop.hs:406`. | Architect | CONSTRAINT CORRECTION | Call `imageCostModelFor sessionProvider modelText` directly — the same call the loop makes. `session.json` records `smProvider`. The only residual is staleness after a mid-session `/model` provider switch, stated as a caveat instead of an "advisory" mode. |
| 84 | `BIN_EXEC` `program` is the **whole `binary` string, un-tokenised** (`Analyse.hs:134-141`) → a `BIN_EXEC {"binary":"curl -H "Authorization: Bearer …""}` writes the token to the CSV (first 64 chars). `SHELL_EXEC` is tokenised; `BIN_EXEC` is not. | Security | IN SCOPE | `BIN_EXEC`'s program is tokenised like `SHELL_EXEC`'s (first token, on whitespace), so a binary name cannot carry a header. Test 30b. |
| 85 | `prLabel` still emits the exec `command`'s raw first line into the report (`Analyse.hs:290-300`) — the same leak rev 3 dropped from repeat rows. The requirement is binding: NO SECRETS EVER. | Security | IN SCOPE | **The exec label is dropped entirely** — `program` already carries the binary. `prLabel` is not emitted for exec rows; finding 76's "pre-existing" classification is overruled for a binding requirement. The slowest-events table shows category/opcode/program/duration only. |
| 86 | `SETUP_REPO`'s repo is stored **unbounded** (`Analyse.hs:240-241` sets `Just (normaliseRepo u)`, no `sanitizeField`), and emitted raw. | Security | IN SCOPE | `sanitizeField 256 . normaliseRepo` at that write site. Test 30c. |
| 87 | `normaliseRepo` cuts at `?`/`#` **before** userinfo is stripped (`Analyse.hs:190-193`) — `https://user:pa?ss@host/x` truncates to `https://user:pa` and prints it. | Security | IN SCOPE | Strip `userinfo@` **first**, then `?`/`#`; post-condition `not (T.any (== '@') result)`. Test 30 already asserts no `@` survives. |
| 88 | `boundFor` is documentation: nothing calls it (bounds are hardcoded at each `sanitizeField` site). | Security | IN SCOPE | A guard test asserts every `Text` field's bound equals `boundFor`; a `Text` field not in the table fails. |
| 89 | Guard scans `ISA`/`Gateway`/`Agent` only; after the rename the old `Seal.Profile.*` is unguarded until every file moves. | Security | IN SCOPE | The prefix list covers **both** `Seal.Profile` and `Seal.Analyze` (plus `Seal.Command.Analyze`), and the scan extends to all of `src/` except the analysis subsystem, plus `exe/`. |
| 90 | The IO-free check is a 4-string shortlist (`System.Directory|Process|Posix|Seal.Config.Paths`); transitive IO passes. | Security | IN SCOPE | The forbidden list adds `System.IO`, `System.IO.Unsafe`/`unsafePerformIO`, `System.Environment`, `Network`, `Data.IORef`, `Control.Concurrent`. |
| 91 | `readSrc` returns `""` on error; a generic `findRoot` marker makes the guard vacuous. | Security | IN SCOPE | Keep a package-unique marker; assert the resolved root holds `seal-harness.cabal`; an unreadable scanned file fails rather than returning `""`. |
| 92 | Repeat grouping on full-input `canonicalKey` is an **equality oracle** (two secret-bearing calls grouping tells the reader the secrets match); `canonicalKey` is exported. | Security | IN SCOPE | Aggregate repeat counts **by opcode only** (no per-input groups): `opcode`, total invocations, and the number of them that are repeats. No grouping key is emitted, so there is no oracle. A guard test asserts `Render` never names `canonicalKey`. |
| 93 | §10 narrows "never writes over an input" to three filenames → `--csv ~/.seal/config.toml` is a legal atomic clobber. | Security | CONSTRAINT CORRECTION | "input" means **any file under the seal home** (`~/.seal/`); `--csv` inside it is refused (exit 2). The three session files remain the named case. |
| 94 | `ContentBlock`/`AttachmentRef` have `ToJSON`; nothing forbids Analyse/Render from encoding them. | Security | IN SCOPE | A guard test asserts `Analyse`/`Context`/`Render` never reference `encode`/`toJSON` of a `ContentBlock`/`AttachmentRef`. |
| 95 | `… N more in the CSV` is printed even when `--csv` was not requested. | PM | IN SCOPE | `… N more (--csv for the full series)` when no CSV was written; `… N more in the CSV` when one was. |
| 96 | Finding 45's row says "four lists" and enumerates five; §11's cap-hit index list has no `--top` wording. | PM | IN SCOPE | Corrected to five, and the index list gains `… N more`. |
| 97 | Growth curve's `--top` sampling rule is unstated while the shown sample contains message 200. | Designer | IN SCOPE | Stated: **the first and last row are always shown**, the first-truncation row is always shown, and the rest are stride-sampled to `--top`. The same rule as the calibration table. |
| 98 | "turn cap (200)" has no stated source field. | Designer | IN SCOPE | It is **derived**, not recorded: the number of requests in the capped turn (between its turn-start and the `max_turns` response) — verified 200 for all six caps in the incident session. No new recording. |
| 99 | Repeat groups are discarded: only opcode roll-ups remain, so the report says "227 repeats" and nothing actionable. | Designer | IN SCOPE | One row per **opcode** with `invocations` and `repeats` (finding 92 removed the per-input grouping; the per-opcode row is what remains). |
| 100 | Repeat `count` ≠ declared "extra invocations"; no groups count. | Designer | IN SCOPE | Columns are `invocations` and `repeats` (repeats = invocations − distinct inputs). |
| 101 | §10's two nil lines embed the heading (two shapes for one section); a session with **zero usable requests** is unrendered. | Designer | IN SCOPE | Heading on its own line; a fourth state: `truncation  unknown — no request could be replayed` (with the data-quality reason). |
| 102 | `--top` ≥ occurrence count, `--top 0`/negative unhandled. | Designer | IN SCOPE | `--top 0` suppresses the list and its "… more" line (the summary line stays). `--top` ≥ count prints `all N`. |
| 103 | Legend hardcodes "never the full 1,340-row series". | Designer | IN SCOPE | Interpolated from the source's real request count. |
| 104 | Legend `recorded = tokens_in` implies one CSV row; §4.3 says they sit on different rows. | Designer | IN SCOPE | The legend says the ratio is computed **in the report**; the CSV carries the two columns apart (as §4.3 already says). |
| 105 | Message-index base: report 1-based, CSV unstated, message 0 exists. | Designer | IN SCOPE | **0-based everywhere** (the `conversation.jsonl` line index, as `message_index`); the report's `message` column and §10's "message index" use the same base. One rule, stated once. |
| 106 | Blank/`—`/grouping conventions: `—` means two things; the footer scopes blank only; totals misalign; §1–§8 ungrouped vs §9–§11 grouped. | Designer | IN SCOPE | One legend for the text report (`—` = unknown or not applicable); the footer says **CSV** blank; numeric headers right-aligned with the values; the overline and total align to the `est tokens` column; §1–§8 stay ungrouped and the legend says so. |
| 107 | `boundFor "prMessageBlocks" -> 64` may silently truncate a tag list. | Designer | IN SCOPE | The list is five tags maximum (a closed ADT), the rendered form ≤ 64 — proved by the ADT, and the test asserts the longest renders untruncated. |
| 108 | Four names for two keys (`#idx`, `message`, `message index`, `request`); `yes/no` vs `true/false`. | Designer | IN SCOPE | One name per key: `message` for the message index, `request` for the request ordinal. `yes`/`no` in the text report, `true`/`false` in the CSV, stated once. |
| 109 | §11 prints a bare heading when every subsection is empty; §9–§11 absence is explained only in the footer block. | Designer | IN SCOPE | In-place nil lines, matching §10's convention (`loop health  none — no cap hit, no repeated calls, no failed calls`). |
| 110 | `other-modules :724-727` labelled "the three test modules" — it is **four**. | CTO | IN SCOPE | Corrected to four; the five paths (four renames + one new) enumerated. |
| 111 | Wiring list unverified outside the named files; `test/Seal/Command/HelpSpec.hs` is a candidate. | CTO | IN SCOPE | §10 adds a pre-implementation step: `grep -rn -i profile src exe test` and reconcile every hit; test 29's scope (src only, non-comment) stated, with `test/`/`exe/` named as excluded. |
| 112 | No single test asserts all three new sections render in one report (Done-when 1's composite). | CTO | IN SCOPE | Test 15 extended: one rendered blob containing the three section headings in order. |
| 113 | `AppMain.hs:24/:56/:59` not line-cited in §10. | CTO | IN SCOPE | Cited. |
| 114 | `findRoot` cited at `:157`, definition begins `:150`; `Transcript.hs:441-446` is a comment, not the write sites. | Architect | IN SCOPE | Cites corrected. |
| 115 | `lhRepeats` declared, `lhRepeatExtra` asserted — one field. | Architect | IN SCOPE | One field: `lhRepeatExtra` (the invocations beyond the first); `lhRepeats` is dropped (§3.7 emits per-opcode rows instead, finding 99). |
| 116 | `AppMain.hs:111` `subcommands` literal and `Command/Profile.hs:86` `--entries` wording not in the wiring list. | Architect | IN SCOPE | Both added. |
| 117 | Done-when 3 quotes 1340 while the operator's amendment says 1341. | CTO | CONSTRAINT CORRECTION | No code change — the number is derived. The operator closes the amendment before the DW-3 human gate. |

## Revision 3 changes (round 2)

Round 2: PM, Architect, Designer, Security, CTO — all NEEDS_REVISION. Every
finding was checked against source and the corpus. Two are **constraint
corrections** (the reviewer's premise was wrong): the pairing rule and the
"1,341 vs 1,340" sign-off note.

| # | Finding | Reviewer | Bucket | Change |
|---|---|---|---|---|
| 34 | The calibration regime set ("turn-starts + first truncation") degenerates to the **full 1,340-row series** when a turn ≈ one request (the incident session: 6 cap-hits at ~402-message spacing at a 200-turn cap); unbounded, the exact defect #10 fixed for §10. | PM | IN SCOPE | §5.1 §9: the regime set is **bounded** — always the first request, the last request, and the first truncation (if any), plus turn-starts **sampled by a stride** to at most `--top` rows; "… N more in the CSV". |
| 35 | The growth curve is rendered "by turn-start" with no bound. | PM, Designer | IN SCOPE | Bound by `--top`, same wording as §10's occurrence list. |
| 36 | No baseline anchor: a gradual drift (0.9x → 4.3x) with **no truncation ever firing** shows only "worst X at request N"; the trend is invisible. | PM | IN SCOPE | Always include the **first** and **last** request rows; the summary line states `first 0.9x → last 4.3x`. |
| 37 | §9's block-kind table never connects the dominant kind (thinking, 43.6%) to the ratio — the root cause is left to the reader. | PM | IN SCOPE | One line in the §9 summary: `largest estimated kind: thinking (43.6%) — the estimate counts it; the provider path may not`. |
| 38 | `over` is used as an `over-estimate` marker but the legend says `>1`; a reader who has just read §10 reads `over` as `over budget`. | Designer | IN SCOPE | One threshold (1.25×), marker renamed `over-est.`, threshold stated once beside it. |
| 39 | "worst 5.0x at request 100" names an already-truncated row; "worst" undefined. | Designer | IN SCOPE | `largest over-estimate 5.0x (request 100); at the last untruncated request (99) 4.3x`. |
| 40 | §9's `↑ first truncation at message 200` has no `message` column in the growth table and conflicts with "convLen 200" / "from message 198". | Designer | IN SCOPE | Growth table gains a `message` column; `convLen` is dropped. *(Base corrected by finding 105: 0-based, the `conversation.jsonl` line, matching the CSV.)* |
| 41 | `share` denominator undefined (token share beside a bytes column); total row unlabelled. | Designer | IN SCOPE | `share = est tokens ÷ total`; total row labelled `total (est tokens)`; `— = no byte span` stated. |
| 42 | `no truncation (model window unknown)` asserts *none* for an unknown state. | Designer | IN SCOPE | Third distinct line: `truncation  unknown — model window not recorded`, with `window —`. |
| 43 | Commas / right-alignment / overline are new to the module (Render.hs:377-380 `tshow`/`pad`). | Designer | IN SCOPE | Declared as a deliberate numeric convention for the new sections; overline width fixed; CSV stays ungrouped. |
| 44 | CSV blank now means unknown **and** not-applicable; Render.hs:292 says blank = unknown only. | Designer | IN SCOPE | The data-quality footer line amended to name both meanings. |
| 45 | `first 15` / `200-turn cap` / row counts hardcode defaults; `--top` scope undeclared. | Designer | IN SCOPE | Interpolate from `--top`; the cap value from the recorded `outcome` context; `--top` governs **five** lists (§9 growth, §9 regime, §9 largest messages, §10 occurrences, §11 cap-hit index list); each prints `… N more`. |
| 46 | Per-source sections carry no source identifier under `--session-dirs`. | Designer | IN SCOPE | Each §9–§11 heading repeats the source id. |
| 47 | §11 repeat identity key unstated; `largest messages` and §11 index list unbounded. | Designer | IN SCOPE | Key stated: `(opcode, canonicalKey input)`; both bounded by `--top`. |
| 48 | Pad widths for the new columns unspecified. | Designer | IN SCOPE | Widths stated using the existing `pad` vocabulary. |
| 49 | `ctx_estimate`/`message_*` blank-on-non-applicable-row unstated; boolean literals unspecified. | Designer | IN SCOPE | Stated: blank outside a request row; `true`/`false`/blank. |
| 50 | `ctx_estimate` vs `tokens_in` disambiguated only in prose. | Designer | CONSTRAINT CORRECTION | §9 legend line: `estimate = ctx_estimate, recorded = tokens_in`. |
| 51 | **Repeat-row exec label** (`deriveProgram`/`mkLabel` over the command) prints raw opcode input — a repeated `BIN_EXEC curl -H "Authorization: Bearer …"` prints the token. | Security | IN SCOPE | Repeat rows emit **opcode + count only** — no label at all. The label is dropped (rev 2 had kept it for exec opcodes). |
| 52 | `boundFor` has no `prMessageRole`/`prMessageBlocks` cases; `_ -> 32` fallthrough would truncate a block-tag list mid-item. | Security | IN SCOPE | Explicit `"prMessageRole" -> 8`, `"prMessageBlocks" -> 64` added to `boundFor` (Types.hs:81). |
| 53 | `lhFailedByOp` keys take opcode Text from arbitrary meta without a closed enum or declared bound. | Security | IN SCOPE | Keys sanitised + bounded (64); an opcode not in the registry set folds to `other`. |
| 54 | `prModel` lacks the acceptance filter `acceptedMachine` applies. | Security | IN SCOPE | Applied: a model string is emitted only if it round-trips a strict model-id check, else `Nothing`. (Pre-existing gap in `Analyse.hs:261`, fixed here because the same value now feeds the replay.) |
| 55 | `prRepo` via `setupRepoUrl`→`normaliseRepo` can carry `user:token@host` userinfo. | Security | IN SCOPE | `normaliseRepo` strips `userinfo@` (it already strips `user@` via `breakOn "@"`; the query/fragment strip is retained) — stated, tested. |
| 56 | Canary test 27 omits `AttachmentRef._attachmentRef_sha256`/id and the new data-quality/replay prose. | Security | IN SCOPE | Markers extended to the sha256 and attachment id; assertions extended to the data-quality text. |
| 57 | Forbidden-string list must match bare prefixes `Seal.Analyze` / `Seal.Command.Analyze`, not enumerated module names. | Security | CONSTRAINT CORRECTION | Guard list uses prefix matching; non-vacuity kept. |
| 58 | Guard is one-directional; nothing stops `Seal.Analyze.* → Write` outside tests 25/26. | Security | CONSTRAINT CORRECTION | Stated explicitly; the purity test extends to every `Seal.Analyze.*` module. |
| 59 | `--csv` may target `<dir>/requests.jsonl` / `seal.log` / `conversation.idx`. | Security | NEW REQUIREMENT | **Declined** (round 1, renewed) — recorded as a residual risk with the promise narrowed in §6.2. |
| 60 | `rpKept`/`rpTotal` undefined against the post-truncation `annotateOrigins (closeOpenToolCalls sendMsgs)` (Loop.hs:429), which can **add** messages. | Architect | IN SCOPE | §2.1: `rpKept = length rpSend` (pre-close, pre-annotate) and the report calls it "messages kept from the conversation", never "sent". |
| 61 | §2.2's `imageCostModelFor ""` is a mirror, not the loop (Loop.hs:407); diverges for a proxied model name (`anthropic` + `gpt-…`). | Architect | IN SCOPE | Recover the provider label where the session records one and the model name does not imply it; otherwise state the estimate as advisory in §2.2. |
| 62 | Attribution counter rules unstated for a **cursor behind** `written` (`/model`, `/stop` notices, Transcript.hs:441-446) and `convLen = 0` harness entries. | Architect | IN SCOPE | `max 0 (erConvLen - written)`; a non-harness cursor never rewinds `written`; a harness delta is additive at 0; and the pass asserts `written == last erConvLen` at end of stream, surfacing a mismatch in data quality. |
| 63 | A legacy session whose first `EKRequest` is a delta rather than a full envelope folds to `envModel = ""`. | Architect | IN SCOPE | An empty effective model is **rejected from the replay** (reported unknown, counted in data quality). |
| 64 | Repeat **invocation** filter: excluding entries that carry `error` drops real invocations (5 in the corpus — the failed `SHELL_EXEC` calls); `mkInvocationEntry` writes `error` on the invocation (Dispatch.hs:223-225). Correct count with `result`-absent only: **227**, not 222. | Architect | IN SCOPE | The filter is `op` present ∧ `result` absent. `error` is NOT a filter. Corpus: 1999 invocations, 227 extra, 104 groups. |
| 65 | `rpDropped = rpTotal - (rpKept - 1)` underflows when `rpKept = 0` (a plan that keeps nothing). | CTO | IN SCOPE | Documented `rpKept >= 1` (a truncation always keeps at least the notice + `tcMinKeep`) and a boundary case added to test 3. |
| 66 | Which side short-circuits when `rpBudget = Nothing`? Test 2 only asserted `Nothing`, not that `kept` agrees with the old inline path. | CTO | IN SCOPE | §4: the renderer keys on `Nothing`; test 2 asserts `rpKept`/`rpSend` agree with the old inline computation. |
| 67 | Done-when 4 has only an "invocation-only" wiring test; the `max_turns` / repeat detector has no **output** assertion. | CTO | IN SCOPE | New ContextSpec test: a synthetic entry list with 2 `max_turns` responses and 3 identical invocations yields `lhMaxTurns == [..,..]` and `lhRepeatExtra == 2`. |
| 68 | Done-when 5's "ONE file" is unasserted. | CTO | IN SCOPE | CommandSpec asserts exactly one file is created (the `--csv` path), no sidecar. |
| 69 | Test 29 (`grep -rn 'seal profile' src`) fails on two **comments** (Types/Command.hs:70, Command/Profile.hs:2). | CTO | IN SCOPE | Test 29 scoped to non-comment lines; §10 also names the two comment literals. |
| 70 | `seal-harness.cabal` (`:210-214`, `:724-727`) absent from the §10 wiring list; test **file** renames not explicit. | CTO | IN SCOPE | §10 names the cabal module lists and the five test-file renames explicitly. |
| 71 | **Pairing rule "no intervening response"**: the Architect claimed it loses every pair in a tool-using turn. | Architect | **CONSTRAINT CORRECTION — not a defect** | Verified against the loop and the corpus: `Loop.hs:737` writes an `EKRequest` for every iteration after a tool round, so there is **never** a response without its own preceding request (max consecutive responses = 1 across all 1340; 0 unattributed). The rule as written loses nothing. The unattributed path is kept for the three genuinely requestless writers (`max_turns` :365-391, aborted :704-725, `savePartial` :533-548), none of which fire in this corpus. |
| 72 | **1,341 → 1,340 denominator**: PM said "the design ships a number the gate will fail against". | PM | **CONSTRAINT CORRECTION** | It is already an **amendment request to the operator** (§3.6), not an applied change; the report reads 1,340 only if the operator signs. No code decision to revert. |
| 73 | Historical docs (`docs/superpowers/2026-12-06-*`, `docs/learnings/2026-12-07-*`) still say `seal profile`. | CTO | PRE-EXISTING | They are a record of the previous design; supersession is noted in the requirements preamble. Not renamed. |
| 74 | `TurnEngine.hs:1189` sets `edMaxTokens` independently of `planRequest`. | CTO | PRE-EXISTING | No change; noted that the two paths are not unified. |
| 75 | Preamble tools come from `ISA.registryToolDefs` (TurnEngine.hs:1188) vs the loop's `registryToolDefs' (aeOnDemandSchemas)` (Loop.hs:403). | Architect | PRE-EXISTING | Filed; notes that the first-request estimate can be short. |
| 76 | A `SHELL_EXEC` label taken from a command can carry inline credentials — already printed on slowest-events rows today (Render.hs:251). | Designer | PRE-EXISTING | Tracked separately; not a rev-3 blocker. |

## Revision 2 changes (round 1)

Round 1: PM, Architect, Designer, Security, CTO — all NEEDS_REVISION. Every
finding below was verified against `Loop.hs`, `Handles/Transcript.hs`,
`ISA/Dispatch.hs` and session `20261219-225206-751` before being accepted.

| # | Finding | Reviewer | Bucket | Change |
|---|---|---|---|---|
| 1 | `planRequest` needs `defaultMaxTokens`, which lives in and is exported from `Loop` — which already imports `ContextTruncation`. Hard import cycle. | Architect, CTO | CONSTRAINT CORRECTION | §2.1: **pass `maxTokens` as an argument**; the constant does not move. Loop passes `defaultMaxTokens`; the analysis passes the envelope's `envMaxTokens`. Smaller blast radius than the move, and more faithful. |
| 2 | Attribution rule `erConvLen n - 1` is wrong: for a **request** row the sent length is `erConvLen`, not `erConvLen − 1`; for a **harness** row `erConvLen` is a *delta*, not a total. | Architect | IN SCOPE | §3.2: mirror the writer's own rule (`Handles/Transcript.hs:356-367`) with a running `written` counter. |
| 3 | A harness entry owns a real message: the `SETUP_REPO` result has `convLen = 1` and owns message 0 (verified: 2681 owned, 1340 request / 1340 response / **1 harness**). The "harness attributes Nothing" rule dropped it. | Architect, PM | IN SCOPE | §3.2, §4.1: the rule is the writer's, not a per-kind guess. |
| 4 | A request with `convLen = 0` and a full envelope (the `recordPreamble` row) replayed against an empty prefix yields `estimate = 0` — a bogus number, not "unknown". | Architect | IN SCOPE | §3.3: a `convLen = 0` request is reported as **unknown**, excluded from the replay, and counted in data quality. |
| 5 | `rpBudget` computed unconditionally goes large-negative when `window = 0` (no truncation is possible then). | CTO | IN SCOPE | §2.1: `rpBudget :: Maybe Int`, `Nothing` when the window is unknown. |
| 6 | `rpKept`/`rpTotal` cannot yield "dropped": `truncateMessages` prepends a synthetic notice, so the counts do not subtract. | Architect | IN SCOPE | §2.1: add `rpDropped` (computed as `rpTotal - rpKept + 1` accounting for the notice, test 3). |
| 7 | Loop-health repeat counts include **secondary** harness entries (result/error rows carry the same `op.name`+`input`): `SETUP_REPO` shows "2" for one call; 228 vs 222 true repeats (verified). | PM | IN SCOPE | §3.7: count **invocation entries only** — exclude any entry carrying `result`, `error` or `timeout_s`. *(Corrected in rev 3, finding 64: `error` is written on the invocation itself and must NOT be a filter; only `result` is. Correct filter: 1999 invocations, 227 extra.)* |
| 8 | Calibration table attributes truncation loss to estimator error: the first-truncation row is est 953,639 vs recorded **27,367** (post-cut) = 35×, while the last untruncated request is 933,930 vs 218,178 = **4.3×**. | PM, Designer | IN SCOPE | §3.5: `CalibRow` compares the **estimate of what was actually sent** against recorded, so every row is apples-to-apples (~4.3–5×), truncated or not. The full-conversation estimate is kept alongside as a separate column. |
| 9 | §9 has **no growth curve** in the report — `cumEst` reaches only the CSV, so the "saw-tooth" is never shown. | PM | IN SCOPE | §5.1 §9: render it, with the first-truncation index marked. |
| 10 | "each occurrence" is **1,241 rows** on the incident session, unbounded, against the design's own `--top` promise. | PM, Designer | IN SCOPE | §5.1 §10: the occurrence list is bounded by `--top` with "… and N more (full series in CSV)". |
| 11 | New sections are not scoped **per session directory**, though `--session-dir` is repeatable. | PM | IN SCOPE | §5.1: each new section is per source, like every existing table. |
| 12 | Repeat rows print **command text** in the example (`BIN_EXEC git diff --stat`), while the type says opcode+count. A repeated `SECRET_MANAGE put` would print the vault value. | Security | IN SCOPE | §5.1 §11: opcode + count only; a label may be filled **only** for exec opcodes, via the existing `deriveProgram`/`mkLabel`; the canonical key is never emitted. Test 26 is the canary. |
| 13 | §8 claims the new fields are "Int/Bool/Role", but `prMessageRole :: Maybe Text` is a `Text` field and would bypass `sanitizeField`/`boundFor`. | Security | IN SCOPE | §4, §8: `BlockTag` / `MessageRole` are closed ADTs with total `…Text` renderers; every `Text` leaving a row passes `sanitizeField` with a declared bound. |
| 14 | No behavioural test that message content cannot reach a row — only an import grep and prose. | Security | IN SCOPE | Test 27: a marker-string canary across every block kind, asserted absent from every row's `Show`, the report, and the CSV. |
| 15 | CSV mixes `message_*` and `msg_*` prefixes for one family. | Designer | IN SCOPE | §4.3: all five are `message_*`. |
| 16 | `ctx_est_tokens` beside the existing `tokens_in` invites a ratio the text defines differently. | Designer | IN SCOPE | §4.3: `ctx_est_tokens` is defined as the **estimate of what was sent**, matching §9's ratio; documented in the column table. |
| 17 | `ctx_truncated` is tri-state; unknown window must be blank, not `false`. | Designer | IN SCOPE | §4.2: blank = not applicable; `ctx_truncated` is blank when the window is unknown. |
| 18 | §10's two empty-state lines contradict the omit-empty rule without being declared an exception. | Designer | CONSTRAINT CORRECTION | §5.1: declared as a second exception beside "where the time went" (`Render.hs:185`). |
| 19 | "kept 20 of 200 messages" is ambiguous; "dropped" ambiguous; no index-space legend. | Designer | IN SCOPE | §5.1 §10: "kept the last 20 of 200 (180 dropped from the head)"; "request #100 (message index 200)". |
| 20 | §11 wording: cap value unnamed; "beyond the first occurrence" not reconcilable; opcode sub-lines unlabelled. | Designer | IN SCOPE | §5.1 §11: "200-turn cap", "228 extra (229 invocations)", `opcode` column label. |
| 21 | `--csv` may overwrite `conversation.idx`, `seal.log`, `requests.jsonl` inside a session directory. | Security | NEW REQUIREMENT | **Declined** — narrow the promise in §6.2 instead: the guard covers the three input files, and any other file is the operator's own choice. |
| 22 | A one-line verdict/headline at the top of the report. | PM | NEW REQUIREMENT | **Declined** (default) — raised to the operator in the gate summary; not added on the design's authority. |
| 23 | `SECRET_MANAGE put` plaintext is written to `entries.jsonl` `meta.input` (`Dispatch.hs:240`). | Security | PRE-EXISTING | **File an issue**; noted in §8 as why `meta.input` is treated as secret-bearing. |
| 24 | The guard test's `findRoot` marker is `src/Seal/Profile` — after the rename the walk returns `"."`, every `readSrc` returns `""`, and every non-vacuity assert fails. `readSrc` literals and `test/Main.hs:314` `prime` also name the old paths. | CTO, Security | IN SCOPE | §10: named in the wiring list; the design says non-vacuity must survive. |
| 25 | No test asserts the CSV's `duration_ms` sums to the reported span (Done-when 5). | CTO | IN SCOPE | Test 28. |
| 26 | `seal profile` still in user-facing strings (`Render.hs:156`, `Write.hs:47,50`, `Command/Profile.hs` error prefixes). | PM, Designer, CTO | IN SCOPE | §10: the rename checklist includes the literals, and test 29 pins it. |
| 27 | Stale test cross-references ("test 40", "test 27"). | CTO | IN SCOPE | Renumbered; the gate's own reference to "§9 test 27" fixed. |
| 28 | Done-whens 1–4 depend on a manual run on the real session. | CTO | IN SCOPE | §10: stated as an explicit human gate, as the 2026-12-06 plan did. |
| 29 | Erratum changes a frozen Done-when (1 341 → 1 340). | CTO | CONSTRAINT CORRECTION | §3.5: recorded as an **amendment request to the operator**, not a silent reconciliation. |
| 30 | Replayed `imageCost` reads `smProvider` from *current* `session.json`; the envelope records no provider. | Architect | IN SCOPE | §2.2: derive `imageCost` from the envelope's model alone (the `ImageCostModel` is a model-name match for every non-Anthropic provider anyway); record the divergence if `session.json` says anthropic. |
| 31 | Replay estimates over **redacted** conversation lines while the live decision ran on unredacted messages. | Architect | IN SCOPE | §3.1: the replay is labelled "recomputed over the recorded (redacted) conversation"; a session that was redacted says so in data quality. |
| 32 | Envelope is collapsed to a delta and re-derived per request; a mid-turn registry change leaves it stale. | Architect | PRE-EXISTING | **File an issue**; not introduced here. |
| 33 | TOCTOU between the guard and `renameFile`. | Security | PRE-EXISTING | Comment only; requires write access to the session dir. |

---

## 0. Summary of the change

`seal profile` becomes `seal analyze`, and grows from *where the time went* to
*what the session did*: context growth, truncation, and loop health, in the
same report and the same CSV. The one structural addition is that the loop's
truncation decision is lifted out of `Loop.hs` into a pure function in
`Seal.Agent.ContextTruncation`, so the loop and the analysis call the same
code and cannot disagree (requirements decision 3).

Three things stay exactly as they are: the row model and its sanitiser
(`Seal.Profile.Types`), the time classification (`Seal.Profile.Analyse`), and
the writer (`Seal.Profile.Write`). The name changes; the behaviour does not.

---

## 1. Module layout

| Old | New |
|---|---|
| `Seal.Profile.Types` | `Seal.Analyze.Types` |
| `Seal.Profile.Analyse` | `Seal.Analyze.Analyse` |
| `Seal.Profile.Render` | `Seal.Analyze.Render` |
| `Seal.Profile.Write` | `Seal.Analyze.Write` |
| `Seal.Command.Profile` | `Seal.Command.Analyze` |
| — | **`Seal.Analyze.Context`** (new) |

`Seal.Analyze.Context` holds the conversation ledger, the truncation replay
and loop health. It is **pure** (no IO), as `Analyse` and `Render` are; the
security guard is extended to assert that (§9 test 23).

- `Types` — row model + sanitiser. No transcript knowledge.
- `Analyse` — events → timed rows (unchanged algorithm).
- `Context` — transcript + entries → context observations. **Pure.**
- `Render` — everything in → text + CSV. **Pure.**
- `Write` — the only module that writes. **Unchanged.**
- `Command.Analyze` — argv → files → report → exit code.

---

## 2. The DRY extraction (requirements decision 3)

### 2.1 What moves

`Loop.hs:403-414` computes the truncation decision inline:

```haskell
let tools = registryToolDefs' (aeOnDemandSchemas env) (aeRegistry env)
    ModelId modelText = aeModel env
    contextWindow = modelContextWindow modelText
    imageCost = imageCostModelFor (aeProviderLabel env) modelText
    totalEstimate = estimateTokenCount imageCost (aeSystem env) msgs tools
    needsTruncation = contextWindow > 0
      && totalEstimate > contextWindow - defaultMaxTokens
    sendMsgs = if needsTruncation
                 then truncateMessages defaultTruncationConfig { tcImageCost = imageCost }
                        (contextWindow - defaultMaxTokens
                           - estimateTokenCount imageCost (aeSystem env) [] tools)
                        msgs
                 else msgs
```

It moves to `Seal.Agent.ContextTruncation` as one pure function. **The output
cap is an argument, not the `defaultMaxTokens` constant** — `Loop` passes
`defaultMaxTokens`, the analysis passes the envelope's `envMaxTokens`:

```haskell
-- | Everything the loop decides about one request's context window, and
-- everything the analysis needs to report on it. Pure: no IO, no AgentEnv.
--
-- 'maxTokens' is the output cap the caller is about to ask for; the loop
-- passes 'defaultMaxTokens', the analysis passes the recorded
-- @envMaxTokens@. It is an argument rather than a constant so that
-- 'ContextTruncation' never needs to import 'Seal.Agent.Loop' (which imports
-- this module — that would be a cycle).
data RequestPlan = RequestPlan
  { rpModel      :: !Text
  , rpWindow     :: !Int            -- ^ the model's context window (0 = unknown)
  , rpImageCost  :: !ImageCostModel
  , rpEstimate   :: !Int            -- ^ estimateTokenCount over system+tools+messages
  , rpMaxTokens  :: !Int            -- ^ the output cap asked for
  , rpBudget     :: !(Maybe Int)    -- ^ window - cap - system - tools; Nothing when window = 0
  , rpTruncate   :: !Bool           -- ^ needsTruncation
  , rpKept       :: !Int            -- ^ length of rpSend (pre-closeOpenToolCalls, notice included)
  , rpTotal      :: !Int            -- ^ length of the messages passed in
  , rpDropped    :: !Int            -- ^ messages dropped (0 unless rpTruncate)
  , rpSend       :: ![Message]      -- ^ what the loop sends (truncated when rpTruncate)
  } deriving stock (Eq, Show)

planRequest
  :: ImageCostModel -> Text -> Maybe Text -> [Message] -> [ToolDefinition]
  -> Int -> RequestPlan
planRequest imageCost modelText mSystem msgs tools maxTokens = RequestPlan
  { rpModel     = modelText
  , rpWindow    = contextWindow
  , rpImageCost = imageCost
  , rpEstimate  = totalEstimate
  , rpMaxTokens = maxTokens
  , rpBudget    = budget
  , rpTruncate  = needsTruncation
  , rpKept      = length sendMsgs
  , rpTotal     = length msgs
  -- Detect the notice BY VALUE: a length comparison misfires when the list
  -- shrinks below its own length (notice : tcMinKeep = 3 for an 8-message
  -- list reads as "not longer", so dropped would print 0).
  , rpDropped   = case sendMsgs of
                    (m : _) | m == truncationNoticeMsg -> length msgs - (length sendMsgs - 1)
                    _ -> 0
  , rpSend      = sendMsgs
  }
  where
    contextWindow  = modelContextWindow modelText
    totalEstimate  = estimateTokenCount imageCost mSystem msgs tools
    -- Nothing when the window is unknown: truncation cannot fire, and a
    -- computed "budget" would be a large negative number.
    budget
      | contextWindow <= 0 = Nothing
      | otherwise = Just (contextWindow - maxTokens
                             - estimateTokenCount imageCost mSystem [] tools)
    needsTruncation = contextWindow > 0
      && totalEstimate > contextWindow - maxTokens
    sendMsgs = if needsTruncation
                 then truncateMessages defaultTruncationConfig { tcImageCost = imageCost }
                        (contextWindow - maxTokens
                           - estimateTokenCount imageCost mSystem [] tools)
                        msgs
                 else msgs
```

`rpDropped` counts messages **dropped from the conversation**, not the notice:
`truncateMessages` prepends one synthetic notice (`ContextTruncation.hs:266`),
so `rpKept - 1` messages of the conversation were kept; dropped is therefore
`rpTotal - (rpKept - 1)` — **only when the notice is actually present**, tested
by value against `truncationNoticeMsg` (a length comparison fails when the list
shrinks to `notice : tcMinKeep` = 3, for an 8-message list that is not longer,
and the report would say truncated with 0 dropped). The two predicates differ
(`rpTruncate`'s estimate includes system and tools, `truncateMessages`'s guard
at `ContextTruncation.hs:249` is over messages alone), so a boundary band can
return the list whole. On the truncated path `tcMinKeep` (2) guarantees
`rpKept >= 3`; elsewhere `rpKept == rpTotal`. Both asserted (test 3).

`rpKept` is `length rpSend` — measured **before** `annotateOrigins
(closeOpenToolCalls sendMsgs)` (`Loop.hs:429`), which can **append** synthetic
tool-result messages for an unanswered tool call. The report calls this count
"messages kept from the conversation", never "messages sent": the sent count is
that plus whatever `closeOpenToolCalls` added, and it is not what the loop
decided.

`Loop.hs` becomes:

```haskell
let tools = registryToolDefs' (aeOnDemandSchemas env) (aeRegistry env)
    plan  = planRequest imageCost modelText (aeSystem env) msgs tools defaultMaxTokens
    sendMsgs = rpSend plan
```

**This is a pure refactor** — the `where` clause is the original `let` with
`defaultMaxTokens` replaced by the argument. Verified by the existing
`LoopSpec` truncation tests plus the equivalence test (test 1).

`rpBudget` is not a strict field, so `contextWindow <= 0` never forces the
extra `estimateTokenCount` pass.

### 2.2 What the analysis passes

| Argument | Source in the analysis |
|---|---|
| `imageCost` | derived from the **envelope's** model alone (§ below) |
| `modelText` | `envModel` of the request's effective envelope |
| `mSystem` | `envSystem` of the effective envelope |
| `msgs` | the `convLen` prefix of `conversation.jsonl` |
| `tools` | `envTools` of the effective envelope |
| `maxTokens` | `envMaxTokens` of the effective envelope |

The effective envelope comes from `Seal.Transcript.Entries` (`effectiveEnvelope`,
`applyDelta`) — the same fold the frontend's reconstruction uses.

**`imageCost` from the model alone.** The live value is
`imageCostModelFor (aeProviderLabel env) modelText` (`Loop.hs:406`), and the
envelope records **no provider** (`Entries.hs:88-96`) — so a replay that read
`smProvider` from *current* `session.json` would be wrong after a `/model`
switch. `imageCostModelFor` checks the provider only for `"anthropic"` and
otherwise matches the model name (`ContextTruncation.hs:68-73`), so the model
alone gives the right answer for every non-Anthropic provider; for Anthropic
the model name (`claude-…`) also selects `ImageCostAnthropic`. The analysis
therefore calls `imageCostModelFor sessionProvider modelText` — **the same call
the loop makes** (`Loop.hs:406`), with `sessionProvider = smProvider` from
`session.json` (`Meta.hs:181`). `imageCostModelFor` is provider-first
(`ContextTruncation.hs:69-70`), so passing the label reproduces the loop
exactly rather than guessing from the model name. The one residual is that the
envelope records the model but not the provider, so a mid-session `/model`
provider switch leaves the replay using the session's current provider — stated
as a caveat, not papered over.

### 2.3 The replay is over the recorded conversation

`conversation.jsonl` lines are written **redacted** (`Handles/Transcript.hs:354`,
`redactMessages`), while the live estimate ran over the unredacted in-memory
messages. For any session that stored a secret, the replayed estimate is
computed over different bytes. The report says so once in data quality
(`replay estimate is computed over the recorded (redacted) conversation`), and
the figures are labelled "estimate", which they are.

---

## 3. The context analysis (`Seal.Analyze.Context`)

### 3.1 Inputs

`[EntryRecord]`, `[Message]`, and an optional `SessionMeta`.

### 3.2 The message ledger and the writer's attribution rule

`conversation.jsonl` is written by `Seal.Handles.Transcript.writeOne`, whose
rule (`Transcript.hs:356-367`) is:

- `EKHarness`: `erConvLen` is a **delta** — the number of *new* lines;
- `EKRequest` / `EKResponse` / `EKCompaction`: `erConvLen` is the **cursor** —
  the total conversation length after the write.

So the analysis mirrors that exactly, with a running `written` counter:

```haskell
-- | Which conversation.jsonl line each entry created, by the writer's own
-- rule (Seal.Handles.Transcript.writeOne). A harness entry appends
-- `erConvLen` new lines; every other kind advances the cursor to `erConvLen`.
attributeMessages :: [EntryRecord] -> [(Int, EntryRecord)]  -- (message index, creator)
```

Verified on session `20261219-225206-751`: 2681 messages attributed, 1340
`request` / 1340 `response` / **1 `harness`** — the `SETUP_REPO` result entry
carries `convLen = 1` and owns message 0. A rule that assumed only
request/response entries own messages would drop it.

Three edges, all in the writer and all stated:

- `max 0 (erConvLen - written)` for a cursor (Transcript.hs:367) — a cursor
  **behind** `written` (the `/model` and `/stop` notice writes,
  Transcript.hs:441-446) yields no new lines and must **not** rewind `written`;
- a harness delta is **additive**, including when `erConvLen = 0` (the
  ACK-before-execute and `recordToolError` entries — they own no rows);
- the counter clamps to `[0, lineCount]`; `written` is compared to the file
  length at the end as an **informational** note (`attribution note: N lines not
  attributed`), not an error — the writer advances by `length new`
  (`Handles/Transcript.hs:367`) and the analysis by `newLen`, and they differ
  exactly on the short-list writes above.

A session whose first `EKRequest` carries a delta rather than a full envelope
folds from `defaultEnv` to `envModel = ""`; such a request is **rejected from
the replay** (reported unknown, counted in data quality) rather than estimated
against an unknown model with zero tools.

```haskell
data MsgRow = MsgRow
  { mrIndex      :: !Int          -- ^ 0-based conversation.jsonl line
  , mrRole       :: !Role
  , mrBlocks     :: ![BlockTag]   -- ^ in order (closed ADT, §8)
  , mrBytes      :: !Int          -- ^ sum of block content lengths — counted, never emitted
  , mrEstTokens  :: !Int          -- ^ estimateTokenCount imageCost Nothing [m] []
  } deriving stock (Eq, Show)
```

`mrEstTokens` is the loop's own function on a single message — not a
re-implementation of chars/4.

### 3.3 The cumulative curve

`cumEst :: [Int]` — a scan, not a per-row recomputation.

A request whose `erConvLen` is `0` (the `recordPreamble` row,
`TurnEngine.hs:1174`) carries a full envelope but **no conversation**: its
prefix is `[]`, so `estimateTokenCount` would return just system+tools. It is
**excluded from the replay** and reported as unknown (§4.2 `ctx_estimate`
blank), and counted in data quality as `requests with no usable message
prefix: N`.

### 3.4 The block-kind table

Aggregate `mrBytes` / `mrEstTokens` by `BlockTag` across all messages, plus
two synthetic rows from the first envelope: `system` and `tool-definitions`.

The kind names are the tags lowercased: `thinking`, `text`, `tool-use`,
`tool-result`, `attachment`.

### 3.5 The calibration — estimate of what was sent, vs recorded

**Revision 1 compared the full-conversation estimate with the recorded input,
which is apples-to-oranges on a truncated request**: at the first truncation
the full estimate is 953,639 but the provider recorded 27,367 (the post-cut
request), a 35× ratio that measures the cut, not the estimator.

So `CalibRow` compares the **estimate of the messages actually sent**:

```haskell
data CalibRow = CalibRow
  { crRequest   :: !Int        -- ^ 1-based request index (convLen > 0 only)
  , crEstimate  :: !Int        -- ^ estimate of what was SENT (rpSend + system + tools)
  , crFull      :: !Int        -- ^ the full-conversation estimate (rpEstimate)
  , crRecorded  :: !Int        -- ^ the provider's usage.input for this request
  , crTruncated :: !Bool
  , crRatio     :: !Double     -- ^ crEstimate / crRecorded, 1 decimal
  } deriving stock (Eq, Show)
```

Now the ratio means one thing on every row: **how far the estimator is from
the provider's count**. On session `20261219-225206-751` it reads ~4.3× at
convLen 198 (untruncated: 933,930 vs 218,178) and ~5.0× at convLen 200
(truncated: 135,929 vs 27,367) — the same story, and the ~4.3× over-estimate is
visible. The `crFull` column keeps the 953,639 for §10's budget arithmetic.

**Pairing.** A response is paired with the nearest preceding request **only
if no other response intervened**; otherwise the response is *unattributed*.
`erCorrelation` is `Nothing` on every writer site, so position is all there
is; the loop writes responses with no fresh request of their own (`max_turns`
stop `Loop.hs:365-391`, the aborted path `:704-725`, `savePartial` `:533-548`),
and the rule emits an explicit unattributed row rather than mis-attributing.

### 3.6 The truncation replay

Per real request (`convLen > 0`), `planRequest` gives `rpEstimate`,
`rpWindow`, `rpBudget`, `rpKept`, `rpDropped`, `rpTruncate`.

```haskell
data TruncRow = TruncRow
  { trRequest   :: !Int
  , trConvLen   :: !Int
  , trEstimate  :: !Int
  , trWindow    :: !Int
  , trBudget    :: !(Maybe Int)
  , trKept      :: !Int
  , trDropped   :: !Int
  , trTruncated :: !Bool
  } deriving stock (Eq, Show)
```

*Amendment request to the operator (not applied).* The frozen Done-when 3 says
"1 241 of 1 341 requests". With the `convLen = 0` preamble excluded the honest
denominator is **1 340** (the file holds 1 341 `EKRequest` entries, one of
which is the preamble). The report reads "1 241 of 1 340 (92.6%)" — same
numerator. This is a change to a frozen requirement, so it is recorded here as
an amendment for sign-off, not silently reconciled.

### 3.7 Loop health

```haskell
data LoopHealth = LoopHealth
  { lhMaxTurns    :: ![Int]        -- ^ convLen at each max_turns response
  , lhRepeats     :: ![(Text, Int, Int)]  -- ^ (opcode, invocations, redundant)
  , lhRepeatExtra :: !Int          -- ^ invocations beyond the first, all opcodes
  , lhFailedByOp  :: ![(Text, Int)]  -- ^ (opcode, count)
  } deriving stock (Eq, Show)
```

`lhRepeats` is **per opcode**, not per input: rev 3 grouped on
`canonicalKey input`, which is an equality oracle — two secret-bearing calls
landing in one group tells the reader the secrets matched, and `canonicalKey`
is exported from `RepeatDetect`. So no grouping key is emitted and no group is
reported: the row is `(opcode, invocations, redundant)` where
`redundant = invocations − distinct inputs`. `lhRepeatExtra` is the sum of
`repeats`, and the single number the report prints.

- **Turn cap**: an `EKResponse` with `erMeta.outcome == "max_turns"`
  (`Loop.hs:388`).
- **Repeats**: group **invocation** harness entries — those carrying `op.name`
  and `meta.input`, and **no `result`** — on `RepeatDetect.canonicalKey`. Only
  `result` marks the secondary entry (`Dispatch.hs:294-306`); `error` is written
  *on the invocation itself* when the call failed (`mkInvocationEntry`,
  `Dispatch.hs:223-225` — 5 in the corpus), so filtering on `error` would drop
  real invocations and undercount. Corpus with the correct filter: 1999
  invocations, **227** beyond the first occurrence, 104 groups. (With
  `result`+`error` excluded: 1994 / 222 — wrong.)
- **Failures**: `erMeta.error` or `erMeta.timeout_s`, the predicate `okOf`
  already uses.

**Only the opcode and two counts are emitted — no label, no grouping key.**
`canonicalKey` is used to count *within* an opcode (was this input seen
before?) and is never emitted — for `SECRET_MANAGE put` it contains the vault
value. Rev 2 allowed an exec-opcode label via `deriveProgram`/`mkLabel`; rev 3
dropped it; rev 4 also stops emitting per-input groups, so there is no oracle
(finding 92). A guard test asserts `Render` never names `canonicalKey`.

---

## 4. The row model

`ProfileRow` keeps its 18 fields (`prSource` now = the session directory) and
gains 10:

```haskell
  , prMessageIndex   :: !(Maybe Int)
  , prMessageRole    :: !(Maybe MessageRole)  -- ^ closed ADT; rendered by messageRoleText
  , prMessageBlocks  :: !(Maybe [BlockTag])   -- ^ closed ADT; rendered by blockTagText
  , prMessageBytes   :: !(Maybe Int)
  , prMessageTokens  :: !(Maybe Int)
  , prCtxEstimate    :: !(Maybe Int)    -- ^ estimate of what was SENT at this request
  , prCtxWindow      :: !(Maybe Int)
  , prCtxBudget      :: !(Maybe Int)
  , prCtxTruncated   :: !(Maybe Bool)
  , prCtxKept        :: !(Maybe Int)
```

`MessageRole` and `BlockTag` are closed ADTs with total `…Text` renderers
(`Role` has two constructors; `BlockTag` has five) — the tag vocabulary is
type-level, and `Render` never `show`s a `ContentBlock`.

### 4.1 Which row carries which message

A row is `(e, n)` (the interval between adjacent entries, `Analyse.hs`
`pairs`). The message it carries is the one **entry `n` created**, by the
§3.2 attribution rule: the message index is `n`'s first new line, from the
running `written` counter. A row whose `to`-endpoint created no line carries
`Nothing`.

Every one of the 2,681 messages belongs to exactly one row; `duration_ms`
still telescopes to the span.

### 4.2 Which row carries the context figures

`prCtxEstimate` is a running value on every row. `prCtxWindow`,
`prCtxBudget`, `prCtxTruncated`, `prCtxKept` are set only on rows whose
`from`-endpoint is an `EKRequest` (the row at which the decision was made).
Blank on a non-request row means **not applicable**. Blank on a request row
means **unknown** (a `convLen = 0` preamble, or no recorded window). The
data-quality footer says both (finding 44), amending `Render.hs:292`'s
"blank = unknown" to "blank = unknown or not applicable on this row".

The renderer keys on `Nothing`, **never** on `<= 0`: a truncating budget is
routinely negative (`defaultMaxTokens = 65536` exceeds most windows,
`Loop.hs:139`) — a real budget, not a blank (finding 66).

### 4.3 The CSV column order

Existing 18 columns unchanged, then 10 new ones (all `message_*`, no `msg_*`):

```
source, session_id, parent_session_id, turn, seq, category, opcode, program,
repo, machine, model, start_ts, end_ts, duration_ms, ok, tokens_in,
tokens_out, stop_reason,
message_index, message_role, message_blocks, message_bytes, message_tokens,
ctx_estimate, ctx_window, ctx_budget, ctx_truncated, ctx_kept
```

- `ctx_estimate` is the **estimate of what was sent** — the same quantity §9's
  ratio uses. It is NOT the same as `tokens_in` (the provider's recorded count
  for that request, on the row the response landed); the ratio is
  `ctx_estimate / tokens_in` only when both are on the same request, which the
  existing row layout does not guarantee — so the report computes the ratio in
  §9 and the CSV leaves both columns for the reader.
- `ctx_truncated` / `ctx_window` / `ctx_budget` / `ctx_kept`: **blank** on a
  non-request row (not applicable) and blank when the window is unknown (never
  `false`, never `0`). `ctx_truncated` literals are `true` / `false` (as the
  existing `ok` column).
- `message_index` / `message_role` / `message_blocks` / `message_bytes` /
  `message_tokens`: **blank** on a row that created no message.
- `message_blocks`: comma-joined `blockTagText`.

`source` is the session directory path.

---

## 5. Rendering

### 5.1 Text report

The eight existing sections keep their order and content; three are inserted
before data quality. Every new section is **per source**, like every existing
table (§1 header, §3 by opcode, etc.).

**§9 Context**

Each new section heading repeats the source id when more than one
`--session-dir` was given (finding 46): `context — <session id>`.

Numbers in the three new sections are right-aligned and thousands-grouped —
a deliberate new numeric convention beside the existing `pad`/`tshow` tables
(`Render.hs:377-380`); the CSV stays ungrouped. Column widths use the existing
`pad` vocabulary (§ below).

```
context — how the conversation grew
  block kind          bytes      est tokens   share
  tool-result         5,675,665  1,418,152    53.0%
  thinking            4,666,945  1,166,251    43.6%
  tool-use            292,839    72,418       2.7%
  text                11,060     2,729        0.1%
  system              —          8,132        0.3%
  tool definitions    —          6,800        0.3%
                                        ─────────
                            total (est tokens) 2,674,482
  share = est tokens ÷ total;  — = no byte span (system, tool definitions)
  thinking is 43.6% of the estimate — a kind the estimate counts that the
  provider path may drop
```

The last line is the root-cause link (finding 37) and is worded to be true
(finding 78): tool-result is the largest kind by share (53.0%), so the line
names the kind the *estimate* over-counts rather than the largest row.

```
  growth   (estimated tokens in the conversation; message = 0-based conversation line)
    message  est tokens
    2        15,330
    ...
    200      953,639   ← first truncation
  ...
```

The growth curve is the "saw-tooth" the requirement asks for: message index,
estimate, and the first-truncation marker **on a row that carries the index**
(finding 40 — the `convLen` column is dropped and the base stated once). Bounded
by `--top` with `… N more in the CSV` (finding 35).

```
  largest messages
    #idx  role       blocks                      bytes     est tokens
    118   assistant  thinking,text,tool-use      110,962   27,740
    ...
```

Bounded by `--top` (finding 47). `#idx` is the message index (finding 11).

```
  estimate vs recorded
    ratio = loop estimate ÷ provider count, computed here (the CSV keeps
    ctx_estimate and tokens_in apart); full = the untruncated estimate for
    this request; over-est. marks a ratio above 1.25x (on the unrounded ratio)
    untruncated requests climb 0.97x → 4.28x (median 1.85x); highest 5.0x at
    request 100 (the first truncated); after truncation ~0.9x (median 0.93x)
    85 of 1,334 requests with a recorded count (of 1,340 total) above 1.25x
    request  trunc  estimate   full       recorded   ratio
    1        no     15,711     15,711     16,203     1.0x
    99       no     934,288    934,288    218,178    4.3x  ← over-est.
    100      yes    136,452    954,020    27,367     5.0x  ← over-est.
    ...
    1334     yes    31,262     2,673,954  35,188     0.9x
```

The summary is ordered as the shape reads: **climb → the outlier peak at the
first truncated request → collapse** (finding 135), every number computed from
the same rows the table prints (finding 134). The denominator is labelled
(1,334 with a recorded count of 1,340 total — finding 131). `full` is defined
in the legend; an untruncated row has `full == estimate`, and a truncated row
still shows the full-conversation estimate it would have sent (finding 136). The calibration summary is suppressed unless §10's state is
"present" (finding 132).

The calibration's default view is **first + last + first-truncation + sampled
turn-starts** (finding 34/36): always the first request, the last request and
the first truncation, plus turn-starts **stride-sampled to at most `--top`
rows** — never the whole series (finding 103 interpolates the count). The
summary states the **measured shape** (finding 77): the over-estimate climbs
while the conversation is untruncated, then collapses when truncation fires
(the sent request is the last 20 messages). `highest 5.0x` names the first
truncated request and the count above 1.25x replaces the misleading "largest"
(finding 79). One threshold (1.25×), marker `over-est.` (finding 38). A row
with no recorded count prints `—` for `recorded` and `ratio`. The `message`
index is **0-based everywhere** (the `conversation.jsonl` line, the same base
as the CSV's `message_index`); the `request` ordinal is 1-based — stated once
(finding 105/108); `yes`/`no` in the text report, `true`/`false` in the CSV.

**§10 Truncation**

```
truncation
  truncated: 1,241 of 1,340 requests (92.6%)
  first at request #100 (message index 200)
    model          deepseek-v4.1-flash:1214-cloud
    window         1,000,000
    output cap     65,536
    budget         934,464
    estimate       953,639   (over budget by 19,175)
    kept           the last 20 of 200 (180 dropped from the head)

  occurrences   (first 15 of 1,241; full series in the CSV)
    request   message index   messages dropped
    100       200             180
    ...
    … 1,226 more in the CSV
```

The occurrence list is **bounded by `--top`** (default 15), and the header
**interpolates** the bound and the total (`first <top> of 1,241`, `… N more in
the CSV`) — no baked-in default (finding 45).

Four states, the heading on its own line, all printed (a declared second
exception to the omit-empty rule, beside "where the time went", `Render.hs:185`):

    truncation
      none — every request fit its budget
    truncation
      unknown — model window not recorded      (window —)
    truncation
      unknown — no request could be replayed    (precedence: this wins)
    (any truncation → the block above)

The heading is always on its own line with the text indented under it
(finding 137, fixing two shapes for one section); the precedence of the two
`unknown` states is stated (finding 138).

**§11 Loop health**

```
loop health
  turns hitting the turn cap (200)   6   (at message index 671, 1073, 1475, 1877, 2279, 2681)
  repeated calls                     227 beyond the first occurrence
    opcode            invocations   redundant
    BIN_EXEC          555           155
    FILE_READ         75            27
    SHELL_EXEC        1286          22
    (redundant = invocations − distinct inputs; an aggregate, not one command
     repeated 155 times; the two tables print in full — bounded by opcode count)
  failed calls                       5
    opcode            count
    SHELL_EXEC        5
```

The turn cap's value is **derived** — the number of requests in a capped turn
(between its turn-start and the `max_turns` response); verified 200 for all six
caps in the incident session (finding 98), so nothing new is recorded.

**No label on a repeat row** (finding 51): the label would be the command's
first line, i.e. raw opcode input. **No grouping key and no per-input group
either** (finding 92): `canonicalKey` is only used to count *within* an opcode,
so the table cannot become an equality oracle for secret-bearing calls. The
columns are `invocations` and `redundant` (redundant = invocations − distinct
inputs), which reconcile with the single headline number; the corrected
filter gives 227 (finding 64). When every subsection is empty the section
prints the heading and an indented `none — no cap hit, no repeated calls, no
failed calls`, matching §10's form (findings 109, 137). The two tables print in
full — they are bounded by the number of opcodes, not by `--top` (finding 139);
the cap-hit index list is `--top`-bounded with `… N more` in the same form as
the other lists.

### 5.2 Under `--csv -`

Text report suppressed; data-quality block to stderr, as today.

### 5.3 Data quality

Adds: `session directories with no conversation.jsonl: N`;
`requests with no usable message prefix: N` (the preamble);
`responses with no paired request: N`; `conversation attribution: written N !=
length M` when the writer's counter and the file disagree (finding 62);
`requests with an unknown effective model: N` (finding 63); and `replay
estimate is computed over the recorded (redacted) conversation` when the
session was redacted.

---

## 6. The command

```haskell
data Command = ... | CommandAnalyze AnalyzeOptions

data AnalyzeOptions = AnalyzeOptions
  { aoSessionDir :: ![FilePath]
  , aoCsv        :: !(Maybe FilePath)
  , aoTop        :: !Int
  }
```

Parser: `many` (not `some`) on
`strOption (long "session-dir" <> short 's' <> metavar "DIR")`. `-s` is free
across the CLI (only `/new` uses short forms).

### 6.1 Exit codes

- `0` — report produced.
- `2` — usage; every message names the offending path:
  - no `--session-dir`: `seal analyze: at least one --session-dir DIR is required`
  - unreadable / not a directory: `seal analyze: cannot read <path>: no such directory`
  - a directory with no `entries.jsonl`:
    `seal analyze: <path> is not a session directory (no entries.jsonl)`
  - `--csv` equal to one of the three input files:
    `seal analyze: refusing to overwrite an input transcript: --csv <path> is
    one of <dir>'s input files`
- `1` — a CSV write failure; and optparse parse failures.

### 6.2 `--session-dir` resolution

```
<dir>/entries.jsonl       required
<dir>/conversation.jsonl  optional (context sections omitted if absent)
<dir>/session.json        optional
```

`checkNotInput` receives the **three resolved file paths**, not `--session-dir`
(passing a directory would make the guard a no-op). **`--csv` inside the seal
home (`~/.seal/`) is refused** (finding 93): "never writes over an input" means
any file under the seal home, not three filenames. `--csv <dir>/analysis.csv`
for a session copied elsewhere is the intended use; for a session under
`~/.seal/`, write the CSV outside it.

### 6.3 Renaming the subcommand

`command "analyze"` replaces `command "profile"`; `reorderGlobalArgs`'s
`subcommands` `"profile"` → `"analyze"`; `dispatch` → `runAnalyze`; `progDesc`
→ `Analyze a session: where the time went, its context, and its truncations`.
**No alias.** The user-facing literals also change: `seal profile` in
`Render.hs:156`, `Write.hs:47,50` and the `Command/Profile.hs` error prefixes
(test 29).

---

## 7. Determinism

Total orders, fixed-decimal ratios, no clock/random/locale. The growth curve
and regime rows iterate sorted lists.

---

## 8. Security

Round 3 found that the "no secrets ever" constraint was **not** met by the
existing rows, and that the constraint is binding, so rev 4 fixes three
pre-existing leaks rather than filing them:

- **The exec `command` label is dropped entirely and `prLabel` leaves the row
  type.** `prLabel` today emits the command's first line (`Analyse.hs:290-300`);
  the `program` column already carries the binary. Rev 3 dropped it only on
  repeat rows; rev 4 dropped it for exec rows in the slowest-events table too;
  rev 5 **deletes `prLabel` from `ProfileRow`** (otherwise test 33 would demand a
  bound for a field nothing sanitises) and asserts the CSV has no label column.
  (findings 85, 122)
- **`BIN_EXEC`'s program is tokenised like `SHELL_EXEC`'s, and a lone assignment
  is not a program.** Today `deriveProgram` for `BIN_EXEC` returns the whole
  `binary` string (`Analyse.hs:134-141`) — a binary of
  `curl -H "Authorization: Bearer TOKEN"` wrote the token to the CSV. It becomes
  the first whitespace token — and `dropAssign` (`Analyse.hs:170-174`) returns
  `Nothing` for a lone assignment (`AWS_SECRET_ACCESS_KEY=wJalr…`, today emitted
  whole because `rest == null`) and becomes quote-aware (`TOKEN="ghp_aaaa bbbb"
  curl` today emits `bbbb"`). The three literals are test vectors (test 30d); a
  secret-shaped first token is not emitted. A legitimate binary path containing
  a space (`/Applications/My App/bin/tool`) truncates to `/Applications/My` — a
  known limitation. (findings 84, 120, 144)
- **Every `prRepo` write site uses one helper** — `sanitizeField 256 .
  normaliseRepo`: the `SETUP_REPO` site (`Analyse.hs:240-241`, today unbounded),
  the `stRepo` **initialiser** (`Analyse.hs:226`, today
  `sanitizeField 256 <$> srcRepo src` with no `normaliseRepo` at all — so
  `session.json`'s `repo_url` userinfo or `?token` reaches `prRepo`, the CSV, §6
  and the header's `ssRepo`), and `SourceSummary.ssRepo`. (findings 86, 119)
- **`normaliseRepo` strips userinfo, then `?`/`#`** — and the stripper drops
  through the **last** `@` before the first `/` of the pre-`?` authority (a
  naive first-`@` strip is inert when the authority ends at `?`). Today it cuts
  at `?`/`#` first, so `https://user:pa?ss@host/x` truncates to `https://user:pa`
  and prints it (`Analyse.hs:190-193`). The invariant is a **table test**, not
  "no `@`" (which would reject the legitimate `https://host/@org/repo` and
  `git@host:org/x#frag`): `https://user:pa?ss@host/x`, `https://tok@host/x`,
  `git@host:org/x#frag`, `https://host/@org/repo`. (findings 87, 121)

The rest, unchanged from rev 3:

- `prMessageRole` / `prMessageBlocks` are **closed ADTs** (`MessageRole`,
  `BlockTag`) with total `…Text` renderers — a `ContentBlock` is never `show`n
  or re-encoded to get a tag; a guard test asserts `Analyse`/`Context`/`Render`
  never reference `encode`/`toJSON` of a `ContentBlock` or `AttachmentRef`
  (finding 94). The rendered `Text` passes `sanitizeField`; `boundFor`
  (`Types.hs:81`) gains explicit `"prMessageRole" -> 8` and
  `"prMessageBlocks" -> 64` cases, and a **guard test asserts every `Text`
  field's bound equals `boundFor`** (finding 88 — today `boundFor` is
  documentation that nothing calls). The five-tag maximum is proved by the ADT
  (finding 107).
- `lhFailedByOp` keys are opcode names: sanitised, bounded, and an opcode not
  in the registry folds to `other`.
- `prModel` is emitted only when it passes the registry's strict model-id
  check, else `Nothing`.
- **`canonicalKey` and `meta.input` are never emitted** (§3.7); rev 4 also
  stops emitting per-input repeat groups, so there is no equality oracle
  (finding 92). Rev 5 strengthens the guard: **`Analyse`/`Context`/`Render` never
  import `Seal.ISA.RepeatDetect` at all** (that module imports
  `Control.Concurrent.STM`, which would drag STM into an IO-free module; a
  "Render never names `canonicalKey`" grep is too weak). Extract `canonicalKey`
  to a pure module, or add RepeatDetect to the IO-free set. (finding 123)
- **No message content ever reaches a row, the report or the CSV** — test 27 is
  the behavioural canary (a marker in every block kind incl. attachment
  sha256/id, asserted absent from every row's `Show`, the report bytes and the
  CSV bytes).

**The guard is strengthened** (findings 89–91, 93, 124–129):

- the forbidden prefixes cover **both** `Seal.Profile` and `Seal.Analyze` (plus
  `Seal.Command.Analyze`) until the rename completes, and the scan extends to
  all of `src/` **plus `exe/`** — excluding the analysis subsystem, by a path
  match that accepts **both** `src/Seal/Profile/` and `src/Seal/Analyze/` for
  the duration of the rename;
- the exempt set is **enumerated literally** (not a directory prefix), so
  `Seal.Command.Analyze` stays in the scanned-for-IO set rather than slipping
  outside the exemption;
- the IO-free list adds `System.IO`, `System.IO.Unsafe`/`unsafePerformIO`,
  `System.Environment`, `Network`, `Data.IORef`, `Control.Concurrent`,
  `Debug.Trace`, `Data.Text.IO`, `Data.ByteString.IO`, `System.Directory`,
  `System.Process`, `System.Posix`, `Unsafe.Coerce` (today it is a 4-string
  shortlist); the forbidden imports add `Seal.ISA.Dispatch` and
  `Seal.Security.*` (the analysis must never reach the vault); and
  `Seal.Agent.ContextTruncation` is itself in the IO-free set so the whitelisted
  edge is not a transitive hole;
- **a named guard test asserts the inverse of the opcode guard**: no ISA
  registry entry named analyze, no `Analyze` reference under `src/Seal/ISA/`,
  and `Seal.Analyze.Write` imports no ISA dispatch;
- `readSrc` failing returns a failure, not `""`; the `findRoot` marker stays
  package-unique and the resolved root is asserted to hold `seal-harness.cabal`;
  the scan asserts a **non-vacuity count** (modules scanned ≥ expected, every
  named module resolved) so a rename cannot shrink it silently;
- **"input" means any file under the seal home**: `--csv` inside `~/.seal/` is
  refused (exit 2), and the check `realpath`s the parent **before** the prefix
  test and before any temp file is created — refusing the resolved path and the
  temp path, so `../`, relative paths and symlinks cannot defeat it.

`Seal.Analyze.*` may import `Seal.Agent.ContextTruncation` (the loop's
truncation decision); nothing under `src/Seal/ISA/`, `src/Seal/Gateway/` or
`src/Seal/Agent/` may import `Seal.Analyze.*` or `Seal.Command.Analyze`.
The guard's `findRoot` marker and `readSrc` literals are renamed with it and
the non-vacuity asserts stay.

---

## 9. Tests (TDD; each written failing first)

**`Seal.Analyze.ContextSpec`** (new, pure):

1. `planRequest` equivalence with the old inline computation over a matrix of
   (window, cap, system, messages).
2. Unknown model (`window = 0`): `rpTruncate = False`, `rpBudget = Nothing`,
   `rpSend == msgs`, and **`rpKept`/`rpSend` agree with the old inline
   computation** (finding 66 — not just the `Nothing`).
3. Truncating: `rpTruncate = True`, `rpDropped == rpTotal - rpKept + 1`, notice
   present; **boundary**: the smallest truncating input keeps `rpKept >= 3`;
   **and the non-truncating case `rpDropped == 0`** even when `rpTruncate` is
   True but `truncateMessages` returned the list whole (finding 80 — the two
   predicates are not the same test).
4. `mrEstTokens == estimateTokenCount imageCost Nothing [m] []` per message;
   the sum equals the last `cumEst`.
5. Attribution: request `convLen = k` advances the cursor; a harness entry
   with `convLen = 1` owns a message (the SETUP_REPO case); a `convLen = 0`
   preamble owns none.
6. The preamble is excluded from the replay and counted as "no usable prefix".
7. Block-kind aggregation and shares.
8. Calibration: estimate-of-sent vs recorded; an unattributed response yields
   no `CalibRow`; ratio rounds to 1 decimal.
9. Truncation replay: a truncating session yields `trTruncated = True` with
   `trDropped`; a fitting one yields all `False`.
10. Loop health **output** (finding 67): a synthetic entry list with 2
    `max_turns` responses and 3 identical invocations yields
    `lhMaxTurns == [.., ..]` and `lhRepeatExtra == 2`; repeats counted from
    **invocation** entries only (a `result` entry with the same input adds
    nothing; an `error` on the invocation does **not** exclude it — finding
    64); a different input is not a repeat.
11. Repeats group on `RepeatDetect.canonicalKey` exactly.
12. A `Conv`/`Entries` fixture with a `SECRET_MANAGE put` in `meta.input`:
    the rendered repeat row contains neither the value nor the name.

**`Seal.Analyze.RenderSpec`** (extended):

13. CSV header is the 28 columns in §4.3 order.
14. New columns on the right rows; `ctx_truncated` blank when window 0 and
    blank on a non-request row; `message_*` blank on a row that created no
    message (finding 49).
15. The three new sections render **in one report** (finding 112); the
    **four** §10 nil states; the empty-subsection rule; the occurrence list
    bounded by `--top` **with the bound interpolated** (finding 45); `--top 0`
    suppresses the list and its "… more" line (finding 102).
16. Growth curve renders with the first-truncation marker on a row carrying the
    message index (finding 40).
17. `message_blocks` joins with the stated separator.
17b. Calibration summary states `first X → last Y` and `largest
    over-estimate` (findings 36, 39); the `over-est.` marker uses the one
    threshold 1.25x (finding 38).
17c. The data-quality footer names both meanings of blank (finding 44).
17d. The text legend states one meaning for `—` (unknown or not applicable),
     and the footer says **CSV** for the blank rule (finding 106).

**`Seal.Command.AnalyzeSpec`** (extended):

18. no `--session-dir` → exit 2 naming the flag.
19. `-s DIR` == `--session-dir DIR`.
20. no `entries.jsonl` → exit 2 naming the directory.
21. no `conversation.jsonl` → exit 0, time report, quality line.
22. `--csv <dir>/entries.jsonl` → exit 2; `--csv <dir>/analysis.csv` → allowed;
    **exactly one file is created** — no sidecar, no second file (finding 68).
23. `seal profile` fails to parse (no alias).

**`Seal.CapabilityScopingAnalyzeSpec`** (renamed):

24. no module under `ISA/`/`Gateway/`/`Agent/` imports any module whose name
    begins `Seal.Analyze` or `Seal.Command.Analyze` — a **prefix** match, not an
    enumerated list (finding 57); non-vacuity asserted.
25. **every** `Seal.Analyze.*` module except `Seal.Analyze.Write` imports no IO
    (finding 58).
26. `Write` is still the only writer.

**`Seal.Agent.ContextTruncationSpec`** (extended):

27. `planRequest` exported, and `Loop.hs` references it (source grep).
28. **CSV `duration_ms` sums to the reported span** (Done-when 5) — sum the
    emitted CSV column and compare with the header span.
29. No `seal profile` **non-comment** literal remains in `src/` (source grep,
    comment lines excluded; done-when 6 — finding 69).
30. `normaliseRepo` strips `user:token@` userinfo, **including a userinfo
    containing `?`** (`https://user:pa?ss@host/x` → no `@`, no `pa`) — finding 87.
30b. `BIN_EXEC {"binary":"curl -H \"Authorization: Bearer T\""}` yields the
    program `curl`, and `T` appears nowhere in the rendered report or CSV
    (finding 84).
30d. The three secret-shape vectors: a lone `AWS_SECRET_ACCESS_KEY=wJalr…`
    yields no program; `TOKEN="ghp_aaaa bbbb" curl` yields `curl`; a
    `BIN_EXEC` whose binary is a URL with `user:pw@` yields no userinfo
    (finding 120).
30c. `SETUP_REPO`'s repo is bounded (finding 86).
31. `prModel` rejects a non-model string (finding 54).
32. No exec row carries a label (finding 85).
33. **Source grep** (finding 141): every `sanitizeField` call site takes its
    bound from `boundFor` (a value-level test cannot see a literal), and
    every `Text` field of `ProfileRow` has a `boundFor` case.
34. Every repeat row is `(opcode, invocations, redundant)` — no per-input group
    and no `canonicalKey` in the render; `Analyse`/`Context`/`Render` never
    import `Seal.ISA.RepeatDetect` (findings 92, 123).
35. The regime rows always include the first request, the last request and the
    first truncation, the rest stride-sampled to `--top` (finding 142).
36. `--top 0` suppresses the list and its "… more" line (finding 142).
37. §10 renders each of the four nil states, with `no request could be replayed`
    winning over `model window not recorded` (findings 142, 138).
38. The calibration summary numbers are computed from the printed rows — a
    synthetic session whose first request is not 1.0x (finding 134).
39. The inverse opcode guard: no ISA registry entry named analyze (finding 126).
40. `--csv ~/.seal/../.seal/config.toml` (and a symlink into `~/.seal/`) is
    refused — the resolved path is checked before any temp file (finding 127).
41. `https://user:pa?ss@host/x`, `https://tok@host/x`, `git@host:org/x#frag`,
    `https://host/@org/repo` — the first two lose their userinfo, the last two
    survive intact (finding 121).

---

## 10. Wiring

- **`seal-harness.cabal`**: `exposed-modules` `:210-214` — **five** entries:
  `:210-213` `Seal.Profile.{Analyse,Render,Write,Types}` and `:214`
  `Seal.Command.Profile`; `other-modules` `:724-727` — **four** test modules:
  `:724` `Seal.Command.ProfileSpec`, `:725` `Seal.CapabilityScopingProfileSpec`
  (its own header says "the structural guards for @seal profile@" — it **is**
  this command's guard and **is** renamed, finding 145), `:726`
  `Seal.Profile.AnalyseSpec`, `:727` `Seal.Profile.RenderSpec`; plus
  `Seal.Analyze.Context` and `Seal.Analyze.ContextSpec` (findings 70, 110, 130).
- **Five test-file renames** (explicit): `test/Seal/Profile/AnalyseSpec.hs` →
  `test/Seal/Analyze/AnalyseSpec.hs`; `test/Seal/Profile/RenderSpec.hs` →
  `test/Seal/Analyze/RenderSpec.hs`; `test/Seal/Command/ProfileSpec.hs` →
  `test/Seal/Command/AnalyzeSpec.hs`; `test/Seal/CapabilityScopingProfileSpec.hs`
  → `test/Seal/CapabilityScopingAnalyzeSpec.hs`; new
  `test/Seal/Analyze/ContextSpec.hs`.
- `test/Main.hs`: the four `import qualified`/`.spec` entries (`:127-130`,
  `:464-467`), the `prime` call (`:314`), and the module names.
- `Seal.Types.Command`: `CommandProfile` → `CommandAnalyze`,
  `ProfileOptions` → `AnalyzeOptions`, parser with `-s`; the comment literal at
  `:70` also changes (finding 69).
- `Seal.AppMain`: import `:24`, `CommandProfile` case `:56`, `runProfile`
  `:59`, and `"profile"` → `"analyze"` in the `subcommands` list `:111`
  (findings 113, 116).
- `Seal.Agent.Loop`: call `planRequest` (constant stays in `Loop`).
- `Seal.Agent.ContextTruncation`: add `RequestPlan` + `planRequest`.
- `Seal.CapabilityScopingAnalyzeSpec`: `findRoot`'s `src/Seal/Profile` marker
  (`:157`), the `readSrc` literals (`:45-90`), the forbidden-string list
  (prefix match, finding 57) — and the module/file rename itself; non-vacuity
  asserts kept.
- The user-facing `seal profile` literals: `Render.hs:156`, `Write.hs:47,50`,
  `Command/Profile.hs` error prefixes, the `--entries` wording at
  `Command/Profile.hs:86` (finding 116), and the comment at
  `Command/Profile.hs:2`.
- **Pre-implementation step** (finding 111): `grep -rn -i profile src exe test`
  and reconcile every hit — `test/Seal/Command/HelpSpec.hs` is a candidate for
  a subcommand-list assertion. Test 29's scope is `src/` only, non-comment
  lines; `test/` and `exe/` are excluded by design, stated in the test.
- No new dependency.

**Human gate**: Done-whens 1–4 need a run on the real session; the plan must
make that an explicit step (as the 2026-12-06 plan did).

---

## 11. What this design deliberately does not do

- No new transcript field, no change to the write path.
- No change to what the loop does — only where its decision lives.
- No re-implementation of the estimate/truncation: it calls `planRequest`,
  `estimateTokenCount`, `truncateMessages`, `canonicalKey`.
- No `--all-sessions`, database, cost, UI.

---

## 12. Risks

| Risk | Mitigation |
|---|---|
| Replay diverges after a future change | It calls `planRequest` (test 27) |
| Estimate counts thinking the provider path drops | Surfaced by §9's calibration (now apples-to-apples); the fix is the loop's |
| `meta.input` in a repeat row leaks a secret | opcode+count only — **no label**; test 12 canary |
| Message content enters a row | Closed `BlockTag`/`MessageRole` ADTs; test 27 canary |
| Attribution drops the harness-owned message | Writer's own delta/cursor rule (test 5) |
| Attribution counter drifts on a cursor-behind row / a `convLen = 0` harness entry | `max 0`, non-rewind, additive-at-0, and an end-of-stream `written == length` assert (finding 62) |
| `rpDropped` underflows | `rpKept >= 3` asserted; boundary case in test 3 (finding 65) |
| `imageCostModelFor` replays with the wrong provider | calls `imageCostModelFor sessionProvider modelText` — the loop's own call (finding 83); a mid-session `/model` provider switch is a stated caveat |
| A repeat-table label leaks a command's embedded credential | the label was dropped entirely in rev 3 (finding 51) |
| A `BIN_EXEC` binary string or a `SHELL_EXEC` command carries a credential | both tokenised to the first whitespace token (finding 84); the exec label dropped (85); repo userinfo stripped first (87) |
| Repeat counts become an equality oracle for secrets | per-opcode counts only, no per-input group (finding 92); guard test that `Render` never names `canonicalKey` |
| `--csv` clobbers a config file under `~/.seal/` | refused inside the seal home (finding 93) |
| The calibration summary misstates the shape | measured on the incident: climb 1.0x→4.3x untruncated, then ~0.9x after truncation (finding 77) |
| `boundFor` is documentation, not enforcement | guard test asserts every `Text` bound equals `boundFor` (finding 88) |
| Preamble request replayed as 0 tokens | Excluded, reported unknown (test 6) |
| Positional pairing mis-attributes a request-less response | Nearest-reasoning rule, unattributed otherwise (test 8) |
| The guard goes vacuous after the rename | `findRoot` marker + `readSrc` literals renamed; non-vacuity kept (§10) |
| Rename misses a literal | `grep -rn 'seal profile'`; test 29 |
