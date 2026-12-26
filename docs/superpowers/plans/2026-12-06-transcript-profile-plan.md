# Transcript profile (`seal profile`) — Implementation Plan

**Design**: [`docs/superpowers/specs/2026-12-06-transcript-profile-design.md`](../specs/2026-12-06-transcript-profile-design.md) (revision 7, **Design Review Gate PASSED** — all five reviewers approved after 7 rounds).
**Requirements**: [`docs/superpowers/requirements/2026-12-06-transcript-profile-requirements.md`](../requirements/2026-12-06-transcript-profile-requirements.md) (frozen, with three operator decisions recorded).
**Execution mode**: **orchestrated execution** (operator's choice, 2026-12-06) — 4-phase loop per work unit.

---

## Execution protocol

Per work unit: **IMPLEMENT** (TDD, failing test first) → **VALIDATE** (`make check`
independently; never trust a subagent's self-report) → **ADVERSARIAL REVIEW**
(a fresh reviewer checks each acceptance criterion with `file:line` evidence) →
**COMMIT**.

After the last unit: **FINAL REVIEW** — a whole-branch pass over the combined
diff (cross-unit integration, the `cabal`/`test/Main.hs` hotspots, and that no
unit's change weakened another's guard), before the Workflow steps below.

**Shared test helper, built in WU-5 before its first test**: no stdout/stderr
capture helper exists anywhere in `src/` or `test/` today. Tests 21–26d, B6 and
23 all assert on captured output, so WU-5 starts by adding
`captureOutput :: IO a -> IO (a, Text, Text)` in `Seal.Command.ProfileSpec`
itself (`hDuplicateTo` + `temporary`; hspec runs sequentially, so redirecting
the process handles is safe). Naming it here stops it being discovered mid-unit.

Rules: never `--no-verify`; never force-push; never self-certify; stay inside
the declared file scope; rebase before the PR.

---

## Work units

Six units. Each is independently committable and leaves `make check` green.

### WU-1 — `Seal.Profile.Types`

**Files**: `src/Seal/Profile/Types.hs` (new) + `seal-harness.cabal`
(exposed-modules).

**No new test module.** Design §10 pins exactly **4** test `other-modules`, and
this unit's assertions live in `Seal.Profile.AnalyseSpec` (WU-2), where §9
already assigns tests 12/12b/12c/13b. Adding a fifth spec would make §10's "4"
false — and a reviewer may not make a scope change on its own authority. If a
separate suite is genuinely wanted later, that is an operator scope-change
request, not a plan edit.

**Sequencing note**: WU-1 lands the module only. Its tests are written in WU-2
alongside the rest of `AnalyseSpec`, so WU-1's own commit is types-only and
`make check` stays green (an unused-exports warning is not a `-Werror`
failure for an exposed module).

**Scope**: `Category` ADT, `ProfileRow` record, `Source` record, the smart
constructor that enforces the §8 sanitiser, and the per-field bounds table.

**Tests** — *written in WU-2, in `AnalyseSpec`* (see the sequencing note above;
there is no `TypesSpec`). Each fails first there, before the assertions are
satisfied:
- `sanitizeField` per field bound: `\n`/`\r` replaced; `Cc`, `Cf`, `Zl`, `Zp`
  removed; length capped at the declared bound.
- A `ProfileRow` cannot be constructed except through the smart constructor:
  building one with a raw `Text` containing `\n` yields a value whose field has
  no newline.
- `prLabel`: `sanitizeField 59` then append `…` only when the cut bit → exactly
  60 chars for a long input; short input unchanged and no `…`.

**Acceptance**: `Category` has exactly the five constructors; bounds table
matches §8; `-Werror` clean; tests fail before, pass after.

---

### WU-2 — `Seal.Profile.Analyse` (the algorithm)

**Files**: `src/Seal/Profile/Analyse.hs` (new), + cabal/test wiring,
`test/Seal/Profile/AnalyseSpec.hs` (new).

**Scope**: `decodeEntries`, `classify`, the interval walk with **rounded row
boundaries**, turn assignment, program derivation, repo resolution, machine
validation, and the sub-agent flag.

**Tests first** (design §9 tests 1–13b):
1. `classify`: one assertion per branch of §2.1's table.
2. QuickCheck partition: generator **bounded 2..200 events**, millisecond-or-wider
   gaps; Σ`duration_ms` == reported span **exactly**; assert all five
   `Category` constructors occur in the sample.
   The `exactly` here is deliberate and *stricter* than the frozen design's §9
   test 2, which allows "within 1 ms": rounded row boundaries telescope, so
   `Σ duration_ms == round(t_n) − round(t_0)` **is** exact on a single
   timeline. If an exact assert ever fails, the frozen tolerance is 1 ms —
   but a failure means the telescoping is broken, not that the test is strict.
3. Tool attribution to `b`'s opcode.
4. Turn boundary → `between-turns` (the 531 371 s bug).
5. Stop reason disambiguation (the 14-day-gap bug).
6. **Approval adjacency**, both shapes, expecting `model, human-wait, human-wait`.
   This is the load-bearing synthetic test — the corpus has **0** approval
   entries. Keep the second shape (`harness(op1 result) → harness(approval, op2)`)
   as its **own assertion**, not a comment.
7. Program derivation (6 cases incl. `FILE_READ` reading no input).
8. Repo normalisation + `?private_token=` stripped + genuine switch.
9. Turn indices 1-based; pre-anchor folds into turn 1.
10. Unpaired request → `between-turns` / `unaccounted`, never `model`.
11. Zero-event source → zero rows, no crash.
12. **Sanitiser at the unit level** (this unit): a sanitised field contains no
    `\n`/`\r`/`Cc`/`Cf`/`Zl`/`Zp` and is `<=` its bound — plus the QuickCheck
    properties below. The **render-level** half of §9 test 12 ("a program
    containing `\n` cannot add a line to the *rendered* report") moves to
    **WU-3's RenderSpec**, because `Seal.Profile.Render` does not exist yet;
    asserting it here would not compile.
12b. `prMachine`: keeps `local` (**21 295 / 21 295** real values), keeps a valid
    `mkMachineName`, and blanks a raw non-name from the resolution-failure path.
12c. `prLabel` built at row construction, not at render time. The *structural*
    half ("`Render` never sees raw command text") is asserted in **WU-3**,
    where `Render` exists — asserting it here would be a forward dependency.

**Also a QuickCheck property, not only examples** (AGENTS.md rule 4: security-critical pure functions get properties). For arbitrary `Text` and any declared bound `b`, `sanitizeField b t` must: (i) contain no `Cc`/`Cf`/`Zl`/`Zp`; (ii) contain no `\n` or `\r`; (iii) have length `<= b`; (iv) be idempotent. `sanitizeField` is the control that closes report forgery, so example tests alone are not enough.

**Acceptance**: `Analyse` has **no `IO` in any signature**; no import of
`System.Directory`/`System.Process`/`System.Posix`/`Seal.Config.Paths`;
re-measure the corpus invariants (Σ == span exactly, `local` preserved on
21 295/21 295) and record the figures in the PR body.

---

### WU-3 — `Seal.Profile.Render` (text + CSV)

**Files**: `src/Seal/Profile/Render.hs` (new), + cabal/test wiring,
`test/Seal/Profile/RenderSpec.hs` (new).

**Scope**: the eight text sections, the 18-column CSV as a
`Data.ByteString.Builder`, RFC 4180 quoting, CSV cell neutralisation at the
writer, the pinned `category` literals, and the eight data-quality lines with
zero-collapse.

**Tests first** (design §9 tests 14–20c):
- CSV header exactly the 18 columns in order; `category` literals hyphenated.
- RFC 4180 quoting (`,"` newline) + `"` doubling.
- Timestamp shape `YYYY-MM-DDTHH:MM:SS.sssZ` (test 15b).
- Nearest-rank percentile: 1 row → p50=p95=max; 100 rows → p50 is the 50th.
- Determinism: `renderReport rows == renderReport rows`; equal durations order
  stably; generator bounded 0..50 rows.
- **16b — repo token, render level**: a `SETUP_REPO` whose url is
  `https://host/o/r?private_token=SECRET` renders the repo **without** the token
  in **both** the §6 table of the text report **and** the CSV `repo` cell.
  Also here (deferred from WU-2): **§9 test 12's render-level half** — a program
  containing `\n` cannot add a line to the *rendered* report, and the
  structural claim that `Render` never receives raw command text.
  (WU-2 covers the derivation; this pins that nothing reintroduces it at render
  time.)
- **Column-content table test** — all 18 columns, one synthetic row each,
  especially `ok`, whose three branches are: `erMeta.error`/`timeout_s` →
  `false`; a model row following `meta.outcome == "completed"`; and an
  **absent** outcome → `true`. The absent branch is not optional: **44 075**
  real responses carry no `outcome` — ~70 % of all responses. Cite the
  **absolute count** (44 075), not a percentage: the frozen requirements record
  the same 44 075 against an earlier 60 404-response snapshot, while this
  measurement saw 62 306. The count is stable; the share moves. A naive
  `maybe False` would therefore mark most real model time as failure. Also pins
  `tokens_in`/`tokens_out`/`stop_reason` populated on model rows and blank
  elsewhere.
- **§1 header, field level**: per-source provider/model/channel/repo (each
  `unknown` when absent), the five counts, and the
  `reported span … (parent only)` marker line.
- **Exec-label substance** (operator amendment): for a `SHELL_EXEC` row the
  label is the command's first line and does **not** repeat the program, which
  appears in its own column.
- **§2 per-source subtotals** print when more than one non-sub-agent source is
  present.
- **§8 individual lines**: unattributed-interval count, failed-to-decode count,
  `turn 1 includes N intervals before the first request`, `seal.log` presence,
  rejected-machine wording, and sub-agent count vs
  `sub-agent detection needs --session`.
- **Ordering**: §2 largest-first; §3/§4 slowest-total-first; §4 `(not exec)`
  last (test 19).
- **`ok` regression guard**: a synthetic set where every response lacks
  `outcome` yields `ok = true` throughout — the inverted-column bug, as a test.
- `(not exec)` sorts last; legend present.
- Reported span vs wall-clock-covered are distinct; percentages sum to 100 %
  **±0.2**; multi-source overlapping pair.
- Sub-agent rows excluded from totals, present in CSV with `parent_session_id`.
- §2 always prints five lines; `—` when span is 0; all-sub-agent suppresses §2.
- **DoD 7 verbatim**: non-emptiness + by-opcode row asserted **first**, then the
  `SECRET_MANAGE get` token and `put` value grepped absent from the whole report
  and whole CSV.
- Text report has **no** stray `'` for a `-`/`@`-leading program, while the CSV
  cell **is** neutralised.
- Zero-collapse keeps an absent `seal.log` and a missing `--session` expanded;
  the blank-vs-unknown footer always prints.

**Acceptance**: `Render` returns only already-sanitised data (no raw command
text enters it); CSV cell neutralisation applied at the writer, not in
`sanitizeField`.

---

### WU-4 — `Seal.Profile.Write` (the only writer)

**Files**: `src/Seal/Profile/Write.hs` (new), + cabal/test wiring.

**Scope**: the self-overwrite guard (canonicalise leaf/parent, compare
device+inode) and the atomic CSV write (`openTempFile` in the `--csv` directory,
then `renameFile`; temp removed on failure).

**Sequencing (same pattern as WU-1)**: §10 pins exactly **4** test
`other-modules` and there is no `WriteSpec`. This unit's commit is **code
only** — its IO-level tests cannot drive it without `runProfile`, so they land
in `Seal.Command.ProfileSpec` (**WU-5**), and the handle-count/import guards
land in `Seal.CapabilityScopingProfileSpec` (**WU-6**). The module exports
everything, so `-Wunused-top-binds` never fires and `make check` stays green.

**Tests** — *written in WU-5 / WU-6*, each failing first there:
- `--csv` equal to an input → rejected, and the input is **byte-identical**
  after the run.
- A failing write leaves a pre-seeded `--csv` file **intact**.
- Symlinked parent directory and hardlink to an input are both caught.
- Exactly one write handle per run that writes a file; zero without `--csv`;
  none for `--csv -`.

**Acceptance**: this module is the only importer of `renameFile`/`removeFile`/
`System.Posix`/`openTempFile`; no `createDirectory`, no `System.Process`.

---

### WU-5 — `Seal.Command.Profile` + CLI wiring

**Files**: `src/Seal/Command/Profile.hs` (new), `src/Seal/Types/Command.hs`,
`src/Seal/AppMain.hs`, + cabal/test wiring,
`test/Seal/Command/ProfileSpec.hs` (new).

**Scope**: `ProfileOptions`, the parser (`many` for `--entries`, permissive
`poTop`), `runProfile :: IO ExitCode`, the exact exit-2/exit-1 messages, the
`progDesc`, and `reorderGlobalArgs`.

**Tests first** (design §9 tests 21–26d):
- Missing path → exit 2 with the path in the message.
- **No `--entries` at all** → exit 2 with the exact message (keeps `many`; a
  regression to `some` would exit 1 and every other test would still pass).
- `--top -1` → exit 2, message names `--top`.
- `--top 0` omits the slowest-events section entirely; the **default is 15**
  when the flag is absent (design §6) — both otherwise untested.
- Two `--entries` files in the same directory share **one** `--session` file,
  which supplies both (design §6).
- No parseable events → exit 0, says so.
- `--csv -` → CSV on stdout, quality block on stderr.
- **B6 — default mode (no `--csv`)**: run `seal profile --entries A` in a temp
  dir. Assert stdout carries the §1 header and the §8 quality block, that
  stdout does **not** contain the CSV header line, and that the temp dir gained
  no file other than `seal.log`.
- **B6 — `--csv FILE` dual output**: run `--entries A --csv out.csv`. Assert
  stdout carries the text report and **not** the CSV header; `out.csv` exists,
  its first line is the 18-column header, and its `duration_ms` sum equals the
  `reported span` printed on stdout. This is the headline invocation in the
  requirements (decision 1) and was previously untested at the output level —
  WU-4/WU-6 only assert handle counts, not what each mode produces.
  Three implementation notes so the assertion is not brittle: (i) the fixture
  uses **whole-second offsets**, or the comparison is done against the parsed
  integer rather than the humanised string (`3h 14m 02s` / `432.1ms`); (ii)
  "the text report" includes the **§8 quality block** explicitly, per §5.2;
  (iii) "the temp dir gained no file" is only meaningful if the test actually
  `setCurrentDirectory`s into it first (precedent: `test/Seal/VersionSpec.hs`).
- `--session` matching no source → exit 2.
- Two `--entries` aggregate; `source` **and** `session_id` asserted.
- §6 by-repo: two repos → split; one repo → section absent.
- `SEAL_HOME=/nonexistent-nonsense` from a temp CWD vs unset → byte-identical
  stdout.
- §7 per-child rendering, with both `--session` files (Done-when 5 needs both
  flags — PM confirmed this is within the frozen CLI contract).

**Acceptance**: every exit code assertable in-process; `AppMain` does the
`exitWith`.

---

### WU-6 — `Seal.CapabilityScopingProfileSpec` (structural guards)

**Files**: `test/Seal/CapabilityScopingProfileSpec.hs` (new), + cabal/test
wiring.

**Scope**: the three source-grep guards that enforce the operator's rule-3
ruling.

**Tests first**:
- No module under `src/Seal/ISA/`, `src/Seal/Gateway/`, `src/Seal/Agent/`
  imports `Seal.Command.Profile` or any `Seal.Profile.*`.
- `Analyse`/`Render` import no `System.Directory`/`System.Process`/
  `System.Posix`/`Seal.Config.Paths`.
- **29, path-scoped half (B1)**: the guard on `Seal.Profile.Write` is about
  **target paths, not function names**. Grep each write/rename/remove call site
  in that module and assert every path argument is the `--csv` target, its
  `openTempFile` result, or a path derived from them — and that no write handle
  is ever opened on an input. Forbidding `renameFile` outright would contradict
  WU-4's temp-then-rename, which is the protection finding #30 bought. (Plan
  revision 1 carried only the function-name half, which is the exact scoping
  design finding #59 removed.)
- **29b**: exactly one write handle **per run that writes a CSV file** — zero
  without `--csv`, none for `--csv -`; the handle is the `openTempFile` result,
  not the `--csv` path.
- **29's call-site set must be non-empty too**: assert at least one
  `openTempFile` site and at least one `renameFile` site are **matched** in
  `Seal.Profile.Write` before asserting every matched path is safe. A grep that
  matches nothing satisfies "every matched argument is safe" vacuously — the
  same trap 27b guards for module enumeration, one level down.
- **Non-vacuity (27b)**: assert the scanned module list is non-empty
  (`length > 20`) and each `readSrc` result is non-empty **before** asserting no
  offenders. The in-repo precedent passes vacuously outside the package root,
  and this guard is the sole enforcement of a security ruling.

**Acceptance**: deliberately breaking a guard (e.g. adding the import to
`Analyse`) makes the test fail — demonstrate this once during VALIDATE,
**then revert it**. The break is never committed: it must not leave a red tree
for the next unit, and a committed deliberate violation would be the opposite
of "never self-certify".

---

## Workflow (AGENTS.md — mandatory, from the first commit)

0. **Issue first.** No issue exists for this work, and `AGENTS.md` step 1 is
   `gh issue edit <NN> --add-assignee @me`. Create one before branching
   (`create-issue` skill), then claim it. **`Closes #NN` in the PR body is
   unsatisfiable without this**, and the plan's "record figures in the PR body"
   step presumes a PR that presumes an issue.
1. **Branch off an up-to-date `main`**, named `<area>/<desc>-<NN>` —
   e.g. `feat/transcript-profile-<NN>`.
2. **Open a draft PR immediately** and push as you go:
   `gh pr create --draft --title "<type>(<area>): <summary>"
   --body-file .github/pull_request_template.md`.
   **Never `--fill`** — it builds the body from commit messages and the
   template never reaches the PR.
   The `--title` is not optional: without it `gh` **prompts** for one, which
   fails non-interactively and stalls step 2 on the first work unit.
3. **Write *User impact* first**, for a reviewer who has not read the diff:
   what a person experiences differently, in behaviour not mechanism. Every
   other section is wasted if that answer is "nothing useful".
4. `self-reflect` **before finishing the branch**; commit the knowledge-base
   updates so they ride in the PR.
5. Rebase on `main` before marking ready (`gh pr ready`).

## Verification before the PR

- `make check` green (build + test + lint + frontend unit tests).
- **`make hardened`** — CI (`gate.yml`) also builds with
  `-f remote-only-untrusted`. Five new modules plus a new CLI command are
  exactly what that build can reject; `make check` alone is not the gate.
- **`make coverage`** — the frontend's coverage is *gated*
  (`.coverage-thresholds.json`, `frontend-core` lines 90 / branches 76 /
  functions 86 / statements 86; `frontend-ui` lines 17). Haskell's HPC is
  reported, not gated. This step is BLOCKING before PR creation.
- **Corpus re-measurement**, recorded in the PR body. Use **one** reference
  figure, stated once:
  - Σ`duration_ms` == reported span **exactly** (0 ms; the rounded-boundary
    telescoping is the invariant).
  - `unaccounted` ≈ **0.01 %** of total intervals.
  - `local` preserved on **21 295 / 21 295** machine values.
  - Derived active time within **0.3 %** of `seal.log`'s own `TURN end` totals —
    this is the frozen requirement's figure (12 029 s vs 12 063 s) and the
    acceptance threshold. The design's 0.1 % is a *different measurement pair*
    (12 075 s vs 12 063 s); do not judge a run against the tighter number.
- **A human must run it** before the PR is marked ready — run `seal profile` on
  a real multi-hour session and confirm what *User impact* claims. "Tests pass"
  is not that claim. Name these observations explicitly:
  - the five category lines sum to the reported span;
  - the slowest-events list shows a real `make check` call by name;
  - the CSV opens in `duckdb` and `GROUP BY category` reproduces the text
    report's numbers (Done-when 2's second half — not unit-testable),
  - running the same command twice gives byte-identical stdout and CSV
    (Done-when 8's end-to-end claim).
- **Operator notes in the PR**: Done-when 5 needs **both** `--entries` and
  `--session`; `duckdb` sees the apostrophe cell-neutralisation prefix as one
  extra leading character (grouping unaffected); the `--csv` temp file is
  `openTempFile`-named in the CSV's own directory, so a `SIGKILL` can leave it.

**Two verification steps are environment-dependent** — say so in the PR rather
than implying they ran:

- the `duckdb` cross-check needs `duckdb` on `PATH`; if it is absent, report
  the Done-when 2 clause as *not run here* and give the exact query used so a
  reviewer can run it;
- the corpus re-measurement needs a real `~/.seal/state/sessions` corpus. State
  the counts **and** the corpus size measured against (`44 075 of 62 306
  responses`, `21 295 machine values`, `N sessions`), since the percentages
  move with the snapshot and the absolute counts are what pin the invariant.

## Rebase hotspots

`seal-harness.cabal` and `test/Main.hs` are edited by every work unit — rebase
before opening the PR, keep those edits minimal, and expect conflicts if other
work lands first.
