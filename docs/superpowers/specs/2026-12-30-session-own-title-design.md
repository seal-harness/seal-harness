# A session names itself — Design

**Status**: **APPROVED** (Design Review Gate, round 5/6 — PM, Architect, Designer, Security, CTO all APPROVE).
**Date**: 2026-12-30
**Requirements baseline**: `docs/superpowers/requirements/2026-12-30-session-own-title-requirements.md` (frozen 2026-12-30; read it first — this document does not restate it)
**Branch**: `session/own-title-requirements`, cut from `main`.

## 0. Triage log

### Round 1 (design rev 1 → rev 2)

| # | Finding | Reviewer | Bucket | Action |
|---|---|---|---|---|
| 1 | The refusal sentence is 123+ chars; the transcript clips a tool result line at 120 (`frontend/src/core/transcript/tools.ts:22-30,46-48`), losing its last clause | Designer | IN SCOPE | §4.5 — every sentence ≤ 90 chars; a test asserts it |
| 2 | The person-facing path is unnamed: does a person see `orParts` or `orRecorded`? `orRecorded` is only surfaced for `SKILL_LOAD`/`SETUP_REPO` (`Dispatch.hs:244-256`) | Designer | IN SCOPE | §4.5 — the row shows `orParts` via `CbToolResult` → `resultLine`; `orRecorded` is durable metadata only |
| 3 | 80 vs 81 chars: §2.3 said "80 + ellipsis", §8 said "≤ 80, or ≤ 81"; `truncateSnippet 80` yields 81, the frozen Constraint 4 says "cut at 80" | Designer, CTO, PM | IN SCOPE | §2.3 — **at most 80 characters total**, ellipsis included; no longer claimed to be "the same rule as `truncateSnippet`" |
| 4 | A blank/missing `title` routed to an authorize `Left` renders as an error row — decided silently | Designer | IN SCOPE | §4.2 — kept as an authorize refusal, with the reason stated |
| 5 | Accessible name / no live region: a rail row whose name changes announces nothing to a screen reader | Designer | IN SCOPE | §7 gap 4 — stated explicitly: no `aria-live` is added |
| 6 | `resolveTabName` (`src/Seal/Command/Tab.hs:118-131`) reads `smDescription` then the snippet; the session's own title never shows in the CLI `/tab list` | PM | IN SCOPE | §6.1 — `resolveTabName` reads the own title between description and snippet; **and rev 3 adds the test** (§8) |
| 7 | The rail updates from the *end-of-turn broadcast*, which a failed turn skips (`Send.hs:954-961`), and a synthetic wake turn never broadcasts at all | CTO, PM, Architect | IN SCOPE | §7 rewritten: the **`turn ended` activity frame** drives a lists reload on every outcome; **and rev 3 closes the wake-turn gap with one `triggerBroadcast` call** (§7) |
| 8 | A `session_id` in the input is silently ignored — a model asking to rename another session is told "title set" | Architect | IN SCOPE | §4.2 — a targeting field is **refused**; rev 3 widens this to aliases (§0 r2 #9) |
| 9 | §8's child-registry assertion contradicts §5 and is unfalsifiable; `Wu5Spec.hs:396` asserts a string that appears nowhere | CTO | IN SCOPE | §8 — exact-set comparison on the child enum; `Wu5Spec:396` noted as PRE-EXISTING |
| 10 | §5 over-claims the compiler force: only the `case` arm is typed; the enum list and the `T.replace` literal are untyped promises | CTO | IN SCOPE | §5 — restated as independent promises; rev 3 adds the child `toRun` arm to the table |
| 11 | The doc's "~20 `saveSessionMeta` sites, incl. `Send.hs`" is wrong: 38 sites in 11 files, `Send.hs` has none | CTO | IN SCOPE | §2.1 corrected |
| 12 | §10's RepeatDetect claim is wrong in kind: it blocks the 4th identical call, the first three still run | CTO | IN SCOPE | §10 — claim removed |
| 13 | `SessionExtras` lives in an **exposed** module: it must be exported | CTO | IN SCOPE | §6, §9 |
| 14 | New `autoSummary` cases were proposed inside `MachineDisplaySpec` | CTO | IN SCOPE | §8 — new `test/Seal/Gateway/SessionJsonSpec.hs` |
| 15 | No test for the chat-channel cascade (Done-when 8); `sessionDisplayTitle` has no test at all | CTO | IN SCOPE | §8 — `TabRenderSpec` case + a `sessionDisplayTitle` case |
| 16 | No test for the `untitled` heuristic change (`liveLists.ts:50`) | CTO | IN SCOPE | §8 — one case in `liveLists.test.ts` |
| 17 | `test/Main.hs` needs each new spec imported **and** added to the `spec` list | CTO | IN SCOPE | §9 |
| 18 | `frontend/e2e/visual/fixtures.ts:15` hardcodes `autoSummary: null`; no scene exercises it | CTO | IN SCOPE | §8 — stated; nothing to change |
| 19 | `manageDescription` is *not* golden-tested; `Wu5Spec` never asserts the action list | CTO | IN SCOPE | §4.4 + §8 — positive action-list assertion |
| 20 | `Wu5Spec.hs:396` asserts `"new (create session)"`, a string in no code path | CTO | PRE-EXISTING | §10 — left alone |
| 21 | No sanitiser on a model-written string shown to people: ANSI/CSI, C0/C1, bidi, zero-width, Zl/Zp pass through | Security | IN SCOPE | §2.3 — category strip (precedent `sanitizeField`, `Analyze/Types.hs:167-187`) |
| 22 | `readOwnTitle` is unbounded and runs per session on every lists frame | Security | IN SCOPE | §2.3 — reads at most 4 KiB; rev 3 makes the over-cap rule deterministic (§0 r2 #3) |
| 23 | `sessionOwnTitlePath` has no `isValidSessionId` assert (unlike `sessionWorkdir`, `Paths.hs:605-611`) | Security | IN SCOPE | §2.2 — asserts, for the write path; rev 3 stops the read from throwing on it (§0 r2 #2) |
| 24 | "description outranks autoSummary in **every** reader" is overstated — `PageHead.tsx:69` deliberately shows `autoSummary` while `description` is set | Security | IN SCOPE | §3, §6.1 — "every reader that shows the session's *name*" |
| 25 | `writeOwnTitle … Nothing` deletes a file under `~/.seal` with no reachable caller | Security | IN SCOPE | §2.3 — no delete path (and rev 3 drops the rollback that reintroduced one) |
| 26 | The stale-read race writes a hidden `own-title` file while a person's description is being set | Product | IN SCOPE | **REVERSED in rev 3** (§0 r2 #1) — the rollback destroyed prior state and bought nothing |
| 27 | A blank arm returned `OwnTitleRefused ""` → the sentence would read `named this session ""` | Architect, PM | IN SCOPE | **REV 3**: a fourth constructor `OwnTitleUnreadable`; `OwnTitleRefused` loses its payload (§0 r2 #4) |
| 28 | `sessionSearchOnlyOp`'s refusal shape was not stated | Architect | IN SCOPE | §5 — `orIsError = True`, nothing written |
| 29 | Line citations were off by a few lines | CTO | IN SCOPE | §9 corrected |
| 30 | Consider leaving `manageDescription`'s first sentence untouched and appending the clause | CTO | IN SCOPE | declined (§4.4) |
| 31 | `Seal.ISA.Ops.Session` module header already omits `summarize_output`/`read_output` | CTO | PRE-EXISTING | §10 |
| 32 | The `~/.seal` rule: `sessionDir` is `spState/sessions/<id>` | Security | PRE-EXISTING, verified consistent | §10 |
| 33 | A per-`lists` extra file read per session | Product | IN SCOPE (accepted) | §10 |

### Round 2 (design rev 2 → rev 3)

| # | Finding | Reviewer | Bucket | Action |
|---|---|---|---|---|
| 1 | §3 step 4's "remove the file just written" contradicts §2.3's "no delete path" — and is **harmful**: temp+rename makes "the file it just wrote" indistinguishable from a *prior* good title, so a person renaming in the window deletes the session's earlier title, breaking Done-when 5's hand-back | Security, Architect, Designer, PM | IN SCOPE | **step 4 removed.** The re-read guard is dropped entirely: a title written during a person's rename is invisible (the display prefers `description`) and must not be deleted. §3 says so |
| 2 | `OwnTitleOutcome` has 3 constructors but §4.5/§8 need a "no readable characters" outcome; step 3 still returned `OwnTitleRefused ""` | Designer, PM, Architect | IN SCOPE | §3 — 4th constructor `OwnTitleUnreadable`; `OwnTitleRefused` carries **no** payload; step 3 rewritten; §4.5 and §8 agree |
| 3 | `normalizeSessionTitle`'s category filter drops `Control` (Cc) **before** collapsing whitespace — `"fix the\nbuild"` becomes `"fixthebuild"` | Architect | IN SCOPE | §2.3 — step 1 maps **every `isSpace` character to one space** first (the `sanitizeField` order, `Analyze/Types.hs:180`), then the category filter with `not . isControl`, then the collapse |
| 4 | §4.5's "every sentence ≤ 90 chars" is false for the applied sentence (`22 + 80 + 2 = 104`) | Designer | IN SCOPE | §4.5 — the applied sentence quotes at most 60 chars of the title (ellipsis included); the ≤ 90 test uses a 200-char title |
| 5 | §4.2 refuses only the literal key `session_id`; `sessionId` is an alias that still gets "title set" | Security | IN SCOPE | §4.2 — any targeting-looking key (`session_id`, `sessionId`, `id`, `session`, `target`) is refused; a `title`-only read |
| 6 | §2.2 makes the path assert "fail loudly" while §2.3/§6 run the read per session on the `lists` path where "no read can throw" — one bad id crashes the snapshot | Security | IN SCOPE | §2.2/§2.3 — the **write** path asserts; `readOwnTitle` checks `isValidSessionId` and returns `Nothing`, and wraps the read in `try` |
| 7 | The 4 KiB cap is underspecified ("over-long reads `Nothing`" vs "yields a ≤80-char title **or** `Nothing`"), and a 4096-**byte** read can split a multi-byte sequence | Security | IN SCOPE | §2.3 — **a file larger than 4 KiB reads as `Nothing`** (a title cannot be that big); decode with the lenient decoder `readSessionMark` uses, so no byte sequence can throw |
| 8 | §7's second bullet is wrong: `triggerBroadcast` in `Send.hs` is on the success branch only | Architect, PM | IN SCOPE | §7 — bullet removed; only the activity frame is every-outcome |
| 9 | Done-when 1's "live, without a reload" is unmet on the synthetic wake turn (`Send.hs:~592`) — exactly when a background session works and names itself | PM | IN SCOPE | §7 — the wake path calls `triggerBroadcast deps` after the synthetic turn (one line, `Send.hs` wake loop); gap 1 closed |
| 10 | Triage row 6 promises a test for `resolveTabName`; §8/§9 list none; `resolveTabName` is not exported | PM | IN SCOPE | §8 — `resolveTabName` exported for its spec (the `authorizeManage` precedent) + a case in `test/Seal/Command/TabSpec.hs` |
| 11 | The `Format` strip removes U+200C ZWNJ / U+200D ZWJ, mangling Persian/Indic names and compound emoji | PM | IN SCOPE | §2.3 — ZWNJ/ZWJ are kept; bidi overrides and zero-width space are dropped |
| 12 | A title of only combining marks / private-use passes "no readable characters"; no alphanumeric requirement | Security | IN SCOPE | §2.3 — the normalized title must contain at least one letter or number, else `Nothing` |
| 13 | Cutting at 79 can leave a trailing space before `…` | Security | IN SCOPE | §2.3 — trailing whitespace is dropped again before `…` is appended |
| 14 | The child `toRun` arm is *also* `-Werror`-exhaustive; §5's table omitted it | Architect | IN SCOPE | §5 — table row added |
| 15 | §4.5's "the person's title shortened where it is quoted" is dead text — the refusal quotes nothing | Designer, Security | IN SCOPE | §4.5 — removed |
| 16 | `OwnTitleRefused Text`'s payload is rendered nowhere | Security | IN SCOPE | §3 — no payload |
| 17 | §4.2's "any other field is ignored" invites a model to think a misspelled target is tolerated | Designer | IN SCOPE | §4.2 — "only `title` is read; no other field is a target" |
| 18 | §7 gap 4's "the agent's reply is the announcement" overstates it | Designer | IN SCOPE | §7 gap 3 — "learns of it when they read the agent's reply" |
| 19 | The title reaches a **terminal** via `resolveTabName`, which is why dropping `Control` matters | Security | IN SCOPE | §2.3 — stated |
| 20 | Done-when 8 rests on one pure `sessionDisplayTitle` case; no test that the notification path re-reads the retitled session | PM | IN SCOPE | §8 — the `sessionDisplayTitle` case plus a `sendWatchNotification`-level read-back test |
| 21 | `Wu5Spec`'s `toDesc` clause list and the baseline's "golden-tested" note are stale | Designer | CONSTRAINT CORRECTION | no change (the baseline note is stale; §4.4 is right) |
| 22 | Homoglyph spoofing is unaddressed by design | Security | NEW REQUIREMENT | declined — out of scope (a title is model-written display text; the person's pencil is the override) |
| 23 | `sessionDisplayTitle` is not exported (`Chat/Loop.hs:1317`, export list ends at `snapshotWatch`) so the §8 chat test cannot compile; §9 wrongly listed `Loop.hs` as unedited | CTO | IN SCOPE | §8 + §9 — export it, move `Loop.hs` into the touched table, name `LoopSpec.hs` |
| 24 | `description` property cited at `:1125-1128`, which is `file`/`find`; the real property is `:1103-1106` | CTO | IN SCOPE | §4.1 + §9 citation corrected |
| 25 | `TurnEngine.hs` paths should be `Core/TurnEngine.hs` | CTO | IN SCOPE | §4.3, §5, §7 citations corrected |
| 26 | Done-when 9 has no named test | CTO | IN SCOPE | §8 — states which cases are its coverage |

### Round 3 (design rev 3 → rev 4)

| # | Finding | Reviewer | Bucket | Action |
|---|---|---|---|---|
| 1 | "> 4 KiB reads as `Nothing`" enforced by a size stat lets a file growing between stat and read through | Security | IN SCOPE | §2.2 — the cap is on **bytes read** (a 4097-byte capped `hGet`), not a stat |
| 2 | `isValidSessionId` might throw on an odd id (outside the `try`) | Security | **CONSTRAINT CORRECTION** | §2.3 — it is a total pure predicate (`T.null`/`T.head`/`T.all`, `Gateway/Types/Core.hs`); stated explicitly so nobody adds a needless catch |
| 3 | A deny-list of five targeting keys leaves aliases (`sessionId_`, `sessionID`) getting "title set" | Security | IN SCOPE | §4.2 — the key set is now **allow-listed** to `{action, title}` |

### Round 4 (design rev 4 → rev 5 — architect round-3 findings)

| # | Finding | Reviewer | Bucket | Action |
|---|---|---|---|---|
| 1 | Step 5's cut undoes step 4's letter/number check: `"!"*79 ++ "ok"` passes then cuts to `"!!!…"`, which re-normalizing refuses — idempotence (§8) broken | Architect | IN SCOPE | §2.3 — **cut first (step 4), then the letter/number check (step 5)** |
| 2 | §8 said U+2028 is "removed", but U+2028 is Zl and `isSpace`, so step 1 turns it into a space and the step-2 Zl/Zp filter is dead code | Architect | IN SCOPE | §2.3 step 1/2 + §8 corrected (U+2028 → a space; belt-and-braces arm noted) |
| 3 | The wake-turn `triggerBroadcast` should sit **inside** the existing `finally` (a wake turn that throws would lose it) | Architect | IN SCOPE | §7 — placed inside the `finally` at `Send.hs:593` |

### Round 5 (design rev 5 → rev 6 — security round-5 finding)

| # | Finding | Reviewer | Bucket | Action |
|---|---|---|---|---|
| 1 | `readOwnTitle` would follow a symlink at `own-title`; an agent that can plant one surfaces the first 4 KiB of another `~/.seal` file in `autoSummary` → web rail, chat notification header and (new) the CLI terminal | Security | IN SCOPE | §2.2 + §2.3 — `lstat` + `isRegularFile`, anything not a regular file → `Nothing`; §8 test |
| 2 | §2.3 step 4's cut reads as unconditional (would double the ellipsis) | Architect, Security | IN SCOPE | §2.3 — "only when the text is over 80" + a note that a ≤80 title is returned unchanged |
| 3 | `lstat`-then-open is a TOCTOU | Security | IN SCOPE (hardening) | §2.2 — the open uses `O_NOFOLLOW`, so the regular-file predicate is atomic |

---

## 1. The shape in one paragraph

The session's own title is **a file in its session directory** (`<sessionDir>/own-title`),
written by a new small leaf module `Seal.Session.Title`, never by rewriting `session.json`.
It is **surfaced on the wire through the `autoSummary` field that already exists** and is
always `null` today, so the frontend's existing title cascade
(`description → autoSummary → firstMessageSnippet → agent → 'New session'`) does the whole
display job with no frontend change and no new wire key. The person's title (`smDescription`)
stays exactly where it is, and the "the person wins" rule is **structural** rather than a
check: the session's write path never touches `smDescription`, and the display prefers
`description` over `autoSummary`. The opcode is one new `SESSION_MANAGE` action, `retitle`,
available to top-level sessions and withheld from the sub-agent registry.

## 2. Storage: a file, beside `mark`

### 2.1 Why not a `SessionMeta` field

`session.json` has **38 whole-record `saveSessionMeta` / `saveChildSessionMeta` call sites
across 11 files** (`Store.hs`, `API.hs`, `TurnEngine.hs`, `Session.hs`, `Model.hs`,
`Tab.hs`, `Cli.hs`, `Branch.hs`, `Worker.hs`, `Command/Registry.hs`,
`Util/AtomicJson.hs`; `Send.hs` writes none), most of them a read-modify-write of the whole
record. A field written by an agent thread and by the person's pencil
(`updateSessionDescription`, `Store.hs:453`) would race: the person's write decodes a
snapshot, sets `smDescription`, and writes the record back — reverting any field an agent
changed in between, and vice-versa.

`Seal.Session.Mark` already faced this exact problem and answered it with a marker file
whose header says why (`Mark.hs:4-12`): *"not a field of `session.json`. That is
deliberate: `session.json` has a dozen whole-record writers across six threads, any of
which could revert a field with a stale snapshot. A file only this module writes cannot
have that race."*

The same reasoning applies here, and it buys more than safety: because the session's title
is a file of its own, **no write path of this feature can revert the person's
`smDescription`**, whatever the interleaving. Constraint 1 ("a person's title is never
overwritten by a session — not once") holds *by construction*, not by a check that has to
be right.

A second benefit: `SessionMeta` gains no field, so the ~60 test `SessionMeta` literals the
mark design had to fixture (its finding 18) do not move.

### 2.2 The file

| | |
|---|---|
| Path | `<sessionDir>/own-title` — `sessionOwnTitlePath :: SealPaths -> SessionId -> FilePath` in `Seal.Config.Paths`, beside `sessionMarkPath` (`Paths.hs:296`) |
| Path assert | **write path only**: `sessionOwnTitlePath` asserts `isValidSessionId` and fails loudly — the `sessionWorkdir` precedent (`Paths.hs:605-611`). `writeOwnTitle` builds its temp file in the directory this builder derives, so the assert covers the temp path too |
| Read path | `readOwnTitle` never asserts and never throws (§2.3) |
| Content | the normalized title, UTF-8, no trailing newline |
| Write | atomic: unique temp file in the session dir, `chmod 0600`, `renameFile` — the shape of `writeSessionMark` (`Mark.hs:97-112`) |
| Absent | "no title of its own" (the session is named by its first message, as today) |
| Read | **regular file only** — open the final descriptor with `O_NOFOLLOW` (or `lstat` + `isRegularFile` before an `O_NOFOLLOW` open, so the predicate is atomic rather than a TOCTOU); a symlink, FIFO or directory → `Nothing`, and no link is ever followed out of the session dir. Then read **at most 4097 bytes** (a capped `hGet`, not a `getFileSize` stat — a file can grow between stat and read); a read that fills the 4097-byte buffer means the file is over the 4 KiB cap → `Nothing`. Absent, unreadable, over-cap or blank → `Nothing`. Otherwise decode leniently (`decodeUtf8With lenientDecode`, the decoder `readSessionMark` uses), so no byte sequence can throw, and normalize. Nothing about a title can exceed 4 KiB, so a bigger file is not a title |

### 2.3 `Seal.Session.Title` (new leaf module)

```haskell
module Seal.Session.Title
  ( normalizeSessionTitle
  , sessionTitleMaxChars
  , readOwnTitle
  , writeOwnTitle
  , setOwnTitle
  , OwnTitleOutcome (..)
  ) where
```

- **`normalizeSessionTitle :: Text -> Maybe Text`** — the pure rule, exported for its own
  spec. In this order:
  1. **map every `isSpace` character to one space** — this is what makes `"fix the\nbuild"`
     read `"fix the build"`: `Control` is Cc and includes `\n`, `\r`, `\t`, so the
     whitespace pass must come **first** or the words would be joined
     (`"fixthebuild"`). Note this also catches U+2028/U+2029 (`LineSeparator`/
     `ParagraphSeparator` are `isSpace`), so those become spaces here and the step-2 filter
     below never sees them. (Precedent: `sanitizeField`, `Analyze/Types.hs:180`, which maps
     only `\n`/`\r` then filters; this rule is the wider `isSpace` map plus the same filter);
  2. **drop the categories that mislead a reader** — `Control` (remaining C0/C1, ESC) and
     `Format` (bidi overrides, zero-width space) by `generalCategory`, plus
     `not . isControl` — **except** U+200C (ZWNJ) and U+200D (ZWJ), kept: they are part of
     real names (Persian, Indic) and compound emoji. (`LineSeparator`/`ParagraphSeparator`
     are also dropped here as a belt-and-braces arm; under step 1 they cannot reach it.)
     Precedent: `Seal.Analyze.Types.sanitizeField`, `Analyze/Types.hs:167-187`, reimplemented
     here because the Analyze module must not become a dependency of the session store. The
     control strip matters beyond the rail: the title reaches a **terminal** through the CLI
     `/tab list` (`resolveTabName`), where an ESC would be interpreted;
  3. collapse each whitespace run to one space and drop leading/trailing whitespace;
  4. **cut to `sessionTitleMaxChars` (80) characters in total, ellipsis included — only when
     the text is over 80**: at most 79 characters, trailing whitespace dropped again, then
     `…`. A title of 80 characters or fewer is returned unchanged (no ellipsis), which is
     what keeps normalization idempotent;
  5. **`Nothing` if what is left is empty, or contains no letter or number.** This check runs
     **after** the cut, so the result is a fixed point: `"!"*79 ++ "ok"` cuts to `"!!…"`,
     which has no letter or number and is therefore `Nothing` — whereas checking first would
     return `Just "!!!…"`, which re-normalizing would refuse, breaking idempotence (§8).

  Note on (5): `truncateSnippet 80` (`Transcript.hs:434`) returns up to **81** characters
  (`T.take 80 <> "…"`), which is why rev 1's "the same rule" was wrong. The frozen
  Constraint 4 says "cut at 80 characters", so this rule is **≤ 80 total**; same shape as
  the snippet's, one character tighter. Idempotent; properties in §8.

- **`readOwnTitle :: SealPaths -> SessionId -> IO (Maybe Text)`** — checks
  `isValidSessionId` first (**`Nothing`** when false, no assert, so one odd id cannot fail a
  `lists` snapshot; the predicate is total and pure — `Seal.Gateway.Types.Core.isValidSessionId`,
  `T.null`/`T.head`/`T.all` on `Text` — so it cannot throw), then **refuses anything that is
  not a regular file** (`lstat` + `isRegularFile`, then an `O_NOFOLLOW` open; a
  symlink/FIFO/directory → `Nothing`) —
  so a planted link cannot pull another `~/.seal` file into the rail, the chat header or the
  CLI terminal — wraps the IO in `try`, applies the 4097-byte cap, normalizes.
- **`writeOwnTitle :: SealPaths -> SessionId -> Text -> IO ()`** — atomic temp+chmod+rename
  under the asserting builder. **No delete path**: nothing in this feature removes a
  session's own title.
- **`setOwnTitle :: SealPaths -> SessionId -> Text -> IO OwnTitleOutcome`** — the single
  guarded write (§3).

## 3. The guard

```haskell
data OwnTitleOutcome
  = OwnTitleSet Text      -- ^ applied; the normalized title
  | OwnTitleRefused       -- ^ the person has named the session
  | OwnTitleUnreadable    -- ^ nothing readable was left (only whitespace/marks/controls)
  | OwnTitleNoSession     -- ^ no session.json for that id
```

`setOwnTitle`:

1. read the session's meta (`readSessionMeta paths sid`, the single reader, `Meta.hs:92`);
   `Nothing` → `OwnTitleNoSession`.
2. `smDescription` is `Just d` with `not (T.null (T.strip d))` → **`OwnTitleRefused`**.
   (A blank or whitespace-only `smDescription` counts as *not named* — the same tolerance
   `updateSessionDescription` applies on the way in, `Store.hs:478-482`.)
3. `normalizeSessionTitle` → `Nothing` → **`OwnTitleUnreadable`** (authorize already refused
   a blank title, §4.2, so an empty result here means the text was only dropped categories,
   marks or punctuation); `Just t` → `writeOwnTitle paths sid t`, then `OwnTitleSet t`.

**There is no post-write re-check and no delete.** Rev 2 proposed re-reading the meta after
the write and removing the file if the person had renamed in between. That is wrong twice
over: the write is temp+rename, so "the file it just wrote" is indistinguishable from a
*previous* good title — a person renaming in the window would have the session's earlier
title deleted, breaking the hand-back in decided default 4; and it buys nothing, because
the display prefers `description` over `autoSummary` in every reader that shows the
session's name (§6.1), so a title that slips past the guard is invisible anyway.

Two notes that matter:

- **The guard is UX, the invariant is structural.** The display prefers `description` over
  `autoSummary` in every reader that shows the session's *name* (§6.1), so a title that
  slips past the check is never shown. `OwnTitleRefused` exists so the *model* is told to
  stop, not to protect the display.
- **Clearing the person's title hands naming back — for free.** `updateSessionDescription …
  Nothing` sets `smDescription = Nothing`; the cascade then falls to `autoSummary`, which
  is the session's own title if it ever set one (decided default 4), and `setOwnTitle`
  stops refusing. No extra state, no "touched by a human" flag (decided default 1: the
  guard keys on the title being set *now*).
- **The title field is uncontrolled in the header** (`PageHead.tsx:60` seeds `typed` once).
  A retitle that lands while a person is typing does not touch what they typed; the
  placeholder under an empty field can swap mid-edit. Harmless, and the reason the input
  must stay uncontrolled.

## 4. The opcode: `SESSION_MANAGE action="retitle"`

### 4.1 Action + dispatch

`Seal.ISA.Ops.Session`:

- `SessionAction` gains `SessRetitle`; `parseSessionAction` (`Session.hs:100-110`) maps
  `"retitle"` to it.
- `authorizeManage` (`Session.hs:1059-1071`) adds `SessRetitle -> authorizeRetitle v`.
- `sessionManageOp`'s `toRun` (`Session.hs:1166-1182`) adds
  `SessRetitle -> handleRetitle paths lineage v`.
- The input schema's `action` enum (`Session.hs:1088`) gains `"retitle"` and a new `"title"`
  property, documented as `retitle`-only. The existing `"description"` property
  (`Session.hs:1103-1106`) is the *person's* title on `new` — a different field, and both
  descriptions must say which is which.
- `manageDescription` (`Session.hs:1186-1198`) gains the `retitle` action and its rules
  (§4.4), and `sessionSearchOnlyOp`'s `T.replace` literal is updated **in the same commit**
  (§5).

### 4.2 `authorizeRetitle :: Value -> Either Text ()` — pure, in authorize

**The key set is allow-listed, not deny-listed.** `authorizeRetitle` accepts the input
object only when its keys are a subset of `{action, title}`:

| Input | Result |
|---|---|
| no `title` field, or not a string | `Left "retitle requires {title:string}"` |
| `title` blank after `T.strip` | `Left "retitle: the title must not be blank"` |
| **any key other than `action`/`title` is present** (`session_id`, `sessionId`, `id`, `target`, anything) | `Left "retitle names only this session and takes no other field"` |

A deny-list of targeting-looking names is not enough: `sessionID`, `sessionId_` or a typo
would still get "Session title set to …" — the misleading confirmation this rule exists to
prevent. Refusing every key outside `{action, title}` has no alias hole, and a model that
believes it is renaming another session is told no (the schema's `title` is documented
`retitle`-only, §4.4).

**Why blank is an authorize `Left` and the person-named refusal is not.** Done-when 3's
"the transcript does not render the refusal as an error" is about the **person-named**
refusal, which is a legitimate call doing what it was designed to do. A missing or blank
argument is a malformed call — the same shape every other malformed `SESSION_MANAGE` input
gets, and the shape the harness uses everywhere to tell a model to fix its call. The two
are different events and render differently on purpose.

### 4.3 The target is the caller, and only the caller

`handleRetitle` takes the target from the **head of `lineage`** — the session's own id,
"self first" in the convention `handleGet` already uses (`Session.hs:859,863`):
`case lineage of (self : _) -> …; [] -> refusal`. `sessionManageOp` is wired with `[sid]`
(the current session) at `Core/TurnEngine.hs:389`, so the head is always the caller.

`handleRetitle` reads **only** `title`, and authorize has already refused a targeting key
(§4.2). No call can rename another session, a parent, or a sub-agent — Done-when 7. An
empty lineage is refused the way `sessionSendOp` refuses a wiring with no lineage
(`noSenderRefusal`, `Session.hs:1683-1689`), never "rename nobody and say ok".

### 4.4 What the tool description says

`manageDescription` (`Session.hs:1186-1198`) is a **substring** spec, not a golden: `Wu5Spec`
asserts the clauses named in `Wu5Spec.hs:381-397` and never the action list. The action
list is added to (`"…search, get, summarize_output, read_output, retitle"`), which is
exactly what makes `sessionSearchOnlyOp`'s `T.replace` literal need the matching edit — the
two change in one commit, and §8 adds the positive action-list assertion the test plan
lacked. (Leaving the first sentence untouched and appending a clause was considered and
rejected: the action list is the first thing the model reads, and hiding `retitle` from it
to save an edit is the worse trade.)

The description gains:

> `retitle` sets this session's own short name, shown in the session rail; it is refused if
> the person has already named the session (the person's title always wins). One line, at
> most 80 characters, and it is shown to people — never put a secret, token or key in it.

The last clause is requirements Constraint 6's obligation: the design must keep the model
from being *encouraged* to put sensitive material in a displayed title, and the tool
description is the only place it is told.

### 4.5 The result shapes, and who sees them

**A person sees `orParts`.** The loop turns `orParts` into the tool result block
(`Loop.hs:1090-1093`), and the transcript row shows the **first line of that result**,
clipped to 120 characters (`frontend/src/core/transcript/tools.ts:22-30,46-48`).
`orRecorded` is durable metadata only: `Dispatch.hs:244-256` records it as an `EKHarness`
entry for `SKILL_LOAD` and `SETUP_REPO` alone. So **every sentence below is ≤ 90
characters** — the applied one quotes the stored title at most 60 characters, ellipsis
included, which the §8 test checks with a 200-char title — and the refusal is not a red row
because `orIsError = False` (`tools.ts:147` maps `is_error` to `failed`).

**Applied** (`OwnTitleSet t`):

```json
// orRecorded
{"session_id": "<self>", "applied": true, "title": "Flaky auth test in CI"}
// orParts  (orIsError = False)   -- title quoted at most 60 chars
Session title set to "Flaky auth test in CI".
```

**Refused — the person named it** (`OwnTitleRefused`):

```json
// orRecorded
{"session_id": "<self>", "applied": false, "reason": "person-named"}
// orParts  (orIsError = False)
Title not changed: the person has named this session. Keep their title.
```

The sentence does not quote the person's title: it is the one part the model does not
control, and the model can read it with `SESSION_MANAGE get`. It also keeps the refusal out
of any channel header that might echo `orParts`.

**Nothing readable left** (`OwnTitleUnreadable`): `orIsError = False`, `orParts`
`retitle: the title had no readable characters.`

**No session / no lineage** — `orIsError = True`, `orParts`
`"retitle: this session has no session record to name"` (a wiring fault, not a model
mistake).

Recording the title in `orRecorded` adds no new class of exposure — the invocation entry
`dispatchOn` writes already contains the input JSON, title included (`Dispatch.hs:150`) —
but the title does then appear in the transcript, the dispatch log, every `lists` frame and
the chat notification header. That is what a session name *is*; the mitigation is the tool
description's "never put a secret in it" (§4.4), not a redaction.

## 5. The child (sub-agent) registry does not offer it

`sessionSearchOnlyOp` (`Session.hs:1209-1285`) is the narrowed opcode a sub-agent gets
(`Core/TurnEngine.hs:1945`). The promises, and what forces each:

| Promise | Where | Forced by |
|---|---|---|
| the `authorizeSearchOnly` arm | `Session.hs:1288-1296` | the exhaustive `case` on `SessionAction` under `-Werror` — the build fails until an arm exists (it can still be `Right ()`, so the *content* is a review matter) |
| the child `toRun` arm | `Session.hs`, child `toRun` | the same exhaustive `case` — compiler-forced; must be the refusal |
| the child `action` enum | `Session.hs`, child schema | **nothing** — a plain string list; a later edit could append `"retitle"` |
| the child description | `T.replace` at `Session.hs:1212-1215` | **nothing** — if the replaced literal drifts, `T.replace` is a silent no-op and the child description advertises `new` and `retitle` |

So each is pinned by its own test (§8): the child enum is **exactly** the five allowed
actions; the child description contains no `retitle` and does not reintroduce `new`; and
`opAuthorize` on `{"action":"retitle",…}` is `Left`. The `toRun` arm for `SessRetitle`
returns an error result (`orIsError = True`) and writes nothing — a direct call by a
sub-agent is refused, not applied, and a sub-agent has no rail to show a name in.

`manageDescription`'s new action-list sentence and the `T.replace` literal change **in one
commit**: an append-only edit that leaves the literal alone would leak `retitle` to the
child's description.

## 6. Display: the `autoSummary` field was the seam

`Seal.Gateway.SessionJson.sessionInfoJson` (`SessionJson.hs:90`) emits
`"autoSummary" .= (Nothing :: Maybe Text)` today, with a comment saying the backend does not
track it yet. It now carries **the session's own title**: `sessionInfoJsonWithSnippet`
(`SessionJson.hs:155-162`) already does one small read per session beside the snippet
(`readSessionMark paths (smId m)`); it gains one more of the same size, bounded to 4 KiB —
`readOwnTitle paths (smId m)`.

`sessionInfoJsonWithSnippet` keeps its signature (its callers — `ListsSnapshot.hs:83-84`,
`API.hs:546`, and the chat channel's `GET /api/sessions` — are unchanged). Only the pure
`sessionInfoJson`, which tests call directly, groups its two per-session file-derived facts
into one record instead of a fifth positional `Maybe Text`:

```haskell
data SessionExtras = SessionExtras
  { seMark      :: SessionMark
  , seOwnTitle  :: Maybe Text
  }

sessionInfoJson :: Maybe MachineName -> Maybe Text -> SessionEntryFacts -> SessionExtras -> SessionMeta -> Value
```

`SessionExtras` is **exported** — `Seal.Gateway.SessionJson` is in `exposed-modules`
(`seal-harness.cabal`), so the record and its fields must leave the module.

### 6.1 Every reader that shows the session's *name*

| Reader | Cascade | Effect |
|---|---|---|
| `frontend/src/core/wire/session.ts:165` `sessionTitle` | `description \|\| autoSummary \|\| firstMessageSnippet \|\| agent \|\| 'New session'` | the session's title shows in the rail and the header; the person's still wins |
| `frontend/src/ui/session/PageHead.tsx:69` input placeholder | `sessionTitle({...session, description: null})` | the empty title field's placeholder is the session's own title — **the one reader that deliberately shows `autoSummary` while `description` is set**, and it is a placeholder *for* the person's field |
| `frontend/src/core/transcript/origin.ts:63` `originOf` | `description \|\| autoSummary \|\| firstMessageSnippet` | a message from this session is labelled with its own title |
| `frontend/src/core/sessions/liveLists.ts:50` `untitled` | `!(description \|\| autoSummary \|\| firstMessageSnippet)` | a retitled session is no longer "untitled" — the reload-on-needs-you heuristic stops firing for it, as it should |
| `src-chat-channels/.../Chat/Loop.hs:1315-1328` `sessionDisplayTitle` | `description → auto_summary/autoSummary → firstMessageSnippet → agent → short id` | the Telegram/Signal notification header names the session by its own title (Done-when 8) |
| `src-chat-channels/.../Chat/TabRender.hs:88-96` `nameOf` | `label → description → autoSummary → firstMessageSnippet → agent → id` | `/tab list` and `/last` headings agree |
| `src/Seal/Command/Tab.hs:118-131` `resolveTabName` | `label → smDescription → snippet` **today** → becomes `label → smDescription → own title → snippet` | **rev 2**: one read added, so the CLI `/tab list` shows the session's own title too, and only normalized text (no ESC) reaches the terminal |

`docs`: `SessionJson.hs:78-84`'s comment ("`autoSummary` … a field the backend doesn't track
yet and are returned as `null`") is corrected to say what it now carries and which title
wins.

**No new wire key, no frontend change, no decoder change.** An older frontend against a
newer server reads a non-null `autoSummary` and shows it, because the field has been in the
cascade since phase 7b.

## 7. Getting the new title to the rail live

The mechanism is the frontend's own reload path, not a new broadcast:

- every web/channel turn broadcasts a **`turn ended` activity frame** on every outcome —
  completed, failed, stopped, or an exception (`Send.hs` `startPlainTurnWith`: `endTurn`
  after the turn and in `onException`) — and the frontend reloads the lists on exactly that
  frame (`frontend/src/core/sessions/liveLists.ts:78`: `a.kind === 'turn' && (a.state ===
  'running' || a.state === 'ended')` → `reload()` → `GET /api/lists` →
  `sessionInfoJsonWithSnippet` → `readOwnTitle`).
- the synthetic idle-wake turn (`Send.hs:592`) runs the same adapter and emits no `turn
  ended` frame, so the wake loop calls `triggerBroadcast deps` **inside the existing
  `finally`** that releases the wake mutex (`Send.hs:593`), not after it — a wake turn that
  throws still broadcasts, and a session that names itself while waking from a sub-agent
  completion shows the new name on the same path a normal turn does.

So a session that retitles itself mid-turn shows the new name **when that turn ends, on
success or failure alike, with no reload by the person**. It does **not** appear mid-turn
— that reading of Done-when 1 ("live, without a reload") is this design's, stated here so
it is not re-litigated.

**Known gaps, stated rather than hidden**:

1. **A CLI turn** broadcasts nothing — but the CLI has no rail.
2. **A process killed mid-turn** never ends the turn; the rail shows the old name until the
   next load (which is the same moment the person would reload anyway).
3. **A screen reader is not announced a renaming**: no `aria-live` region is added (that is
   a frontend change and outside the requirements); a person learns of it when they read
   the agent's reply, and the row's accessible name is its text either way.

Mid-turn display would need a broadcast hook threaded through `buildSessionRegistry`
(`Core/TurnEngine.hs:319-340`, called at `:952` and `:1534`, where `tdBroker`/`tdTabsHandle` are
in scope but not currently parameters) — out of scope for this change, recorded here so the
choice is visible.

## 8. Test plan

**Pure / QuickCheck — `test/Seal/Session/TitleSpec.hs` (new)**

- `normalizeSessionTitle` properties (bounded generators, ≤ 300 chars):
  - output is never `Just ""`;
  - `\n`, `\t`, runs of spaces collapse to **one space** (`"fix the\nbuild"` →
    `"fix the build"`, not `"fixthebuild"`); leading/trailing whitespace gone;
  - **`T.length` of the result ≤ 80, always** (ellipsis included);
  - **idempotent**;
  - a blank input is `Nothing`; a whitespace-only input is `Nothing`;
  - a 200-char single-word title is cut and ends with `…`, with no space before it;
  - control (ESC, NUL), bidi (U+202E) and zero-width space (U+200B) are **removed**;
    U+200C/U+200D (ZWNJ/ZWJ) survive; U+2028/U+2029 become **a space** (they are `isSpace`);
  - a title of only combining marks / punctuation / private-use is `Nothing`, as is one of
    only dropped categories — including after the cut (`"!"*79 ++ "ok"` → `Nothing`, and the
    idempotence property holds for every generated input).
- `readOwnTitle`/`writeOwnTitle`: round-trip; a corrupt/non-UTF-8 file reads `Nothing`
  without throwing; a blank file reads `Nothing`; a **> 4 KiB** file reads `Nothing`; an
  invalid session id reads `Nothing` (never throws); a **symlink** at `own-title` pointing at
  another file reads `Nothing` (the linked file's text never surfaces).
- `setOwnTitle`: fresh session → `OwnTitleSet`, file written; `smDescription = Just "X"` →
  `OwnTitleRefused`, **no file written** and `session.json` byte-identical afterwards;
  `smDescription = Just "   "` → allowed; retitle twice → second wins; a person's rename
  (`updateSessionDescription … (Just "Mine")`) then `setOwnTitle` → refused; clearing the
  person's title then `setOwnTitle` → applied; a title of only zero-width characters →
  `OwnTitleUnreadable`, no file; `OwnTitleSet` of a 200-char title stores ≤ 80 chars; a
  missing session → `OwnTitleNoSession`.
- **The invariant, as a test**: after `setOwnTitle` on any session whose `smDescription` was
  set, the decoded `smDescription` is unchanged; and after `OwnTitleRefused`, no
  `own-title` file exists and any earlier one is **untouched**.

**Opcode, through the real `sessionManageOp` — `test/Seal/ISA/Ops/Session/OwnTitleSpec.hs` (new)**

- applied: `{"action":"retitle","title":"Flaky auth test in CI"}` → parts carry the
  sentence, `orIsError = False`, `orRecorded.applied = true`, file written;
  `T.length` of the part's text ≤ 90 **also when the title is 200 chars**.
- refused: a session with `smDescription = Just "Auth refactor"` → `applied = false`,
  `orIsError = False`, `reason = "person-named"`, sentence ≤ 90 chars and names no title.
- blank (`"   "`), missing `title`, non-string `title`, and **any extra key** —
  `session_id`, `sessionId`, `sessionID`, `id`, `target`, `session`, and one arbitrary key
  (`nonsense`) → `opAuthorize … = Left …`; nothing written.
- a `session_id` naming **another** existing session → refuse (authorize), and that
  session's title is unchanged (proves the target is the caller).
- a title of only zero-width characters → no file, `orIsError = False`, "no readable
  characters" sentence.
- over-long title → applied with an ≤ 80-char stored title.
- empty lineage → `orIsError = True`, nothing written.
- `toInSchema`: `action` enum contains `retitle`; a `title` property exists.
- `toDesc`: contains `retitle`; contains the "never put a secret" clause; the action list
  reads `new, list, search, get, summarize_output, read_output, retitle` (**positive**
  assertion).
- **child registry** (`sessionSearchOnlyOp`): its `action` enum is **exactly**
  `["list","search","get","summarize_output","read_output"]` (set comparison); its `toDesc`
  contains no `"retitle"` and no `"new"`; `opAuthorize` on `{"action":"retitle",…}` is
  `Left`; `opRun` returns `orIsError = True` and writes nothing.

**Wire — `test/Seal/Gateway/SessionJsonSpec.hs` (new; not `MachineDisplaySpec`)**

- `sessionInfoJson` with `seOwnTitle = Just "Flaky auth test in CI"` → `"autoSummary"` is
  that string; with `Nothing` → `null`.
- with both a person's description and an own title → **both** appear in the JSON
  (`description` = person's, `autoSummary` = own).
- `MachineDisplaySpec.hs:40-66`'s eight `sessionInfoJson` call sites move to the
  `SessionExtras` argument (mechanical).

**CLI / tab name — `test/Seal/Command/TabSpec.hs`**

- `resolveTabName` (exported for its spec, the `authorizeManage` precedent) returns the own
  title when `smDescription` is absent, the description when both are set, and the snippet
  when neither is.

**Frontend — `frontend/src/core/wire/session.test.ts`**

- `sessionTitle` with `description: null, autoSummary: 'Flaky auth test in CI'` → that
  title; with `description: 'Mine'` too → `'Mine'`.

**Frontend — `frontend/src/core/sessions/liveLists.test.ts`**

- a session with `autoSummary` set is not "untitled": the needs-you reload does not fire
  for it (extends the fixtures at `:122-123`).

**Chat channel — `test/Seal/Channels/Chat/TabRenderSpec.hs`**

- `nameOf` picks `autoSummary` when `description` is absent, and `description` when both
  are set.

**Chat channel — `sessionDisplayTitle` and the notification path** (new cases in the
chat-channel suite)

- a session object with `autoSummary` and no `description` → that title; with both →
  `description`.
- `sendWatchNotification`'s read-back: given a session JSON whose `autoSummary` is set, the
  header it composes carries that title (the Done-when 8 proof).
- both cases live in `test/Seal/Channels/Chat/LoopSpec.hs`, importing the now-exported
  `sessionDisplayTitle`.

**Done-when 9** (a session that never calls `retitle` behaves as today) is covered by
`SessionJsonSpec`'s `seOwnTitle = Nothing → "autoSummary": null` case plus the extended
`liveLists` fixtures; there is no separate test.

**Not to change**: `Wu5Spec.hs:381-397`'s existing assertions (substring only; growth is
fine). `Wu5Spec.hs:396`'s `"new (create session)"` is vacuous (PRE-EXISTING, §0 #20).

**Visual / e2e**: `frontend/e2e/visual/fixtures.ts:15` hardcodes `autoSummary: null` and no
scene exercises it — no golden moves.

**End-to-end / manual** (recorded in the PR's "How this was verified")

- `make check` (build + test + lint + frontend tests + lint).
- a live run: start a session, have it call `SESSION_MANAGE {"action":"retitle"}`; the rail
  shows the new name at turn end with no reload; rename it with the pencil; have it retitle
  again and see the quiet refusal; clear the pencil's title and see the session's own title
  come back.

## 9. Files touched

| File | Change |
|---|---|
| `src/Seal/Config/Paths.hs` | `sessionOwnTitlePath` (asserting `isValidSessionId`, write path); export |
| `src/Seal/Session/Title.hs` | **new** leaf module (§2.3) |
| `src/Seal/ISA/Ops/Session.hs` | `SessRetitle` ctor; `parseSessionAction` (`:100-110`); `authorizeRetitle`; `handleRetitle`; `toInSchema` (`action` enum `:1088`, `title` property; `description` note `:1103-1106`); `manageDescription` (`:1186-1198`); child enum + `T.replace` literal (`:1212-1215`) + child `toRun` arm + `authorizeSearchOnly` (`:1288-1296`) |
| `src/Seal/Gateway/SessionJson.hs` | `SessionExtras` (**exported**); `sessionInfoJson` emits the own title on `"autoSummary"`; `sessionInfoJsonWithSnippet` gains the `readOwnTitle` read and builds the record; comment |
| `src/Seal/Command/Tab.hs` | `resolveTabName` (`:118-131`) reads the own title between description and snippet; export it for its spec |
| `src/Seal/Gateway/Send.hs` | one `triggerBroadcast deps` **inside the existing `finally`** that releases the wake mutex (`:593`), so a wake turn that throws still broadcasts (§7) |
| `src-chat-channels/Seal/Channels/Chat/Loop.hs` | export `sessionDisplayTitle` (`:1317`; not in the export list `:4-60`) so its spec can call it |
| `seal-harness.cabal` | library `exposed-modules`: `Seal.Session.Title`; test-suite `other-modules`: the new specs |
| `test/Main.hs` | import each new spec **and** add it to the `spec` list |
| `test/Seal/Session/TitleSpec.hs` | **new** (§8) |
| `test/Seal/ISA/Ops/Session/OwnTitleSpec.hs` | **new** (§8) |
| `test/Seal/Gateway/SessionJsonSpec.hs` | **new** (§8) |
| `test/Seal/Gateway/MachineDisplaySpec.hs` | `SessionExtras` at its 8 `sessionInfoJson` call sites (`:40-66`) |
| `test/Seal/Command/TabSpec.hs` | `resolveTabName` cases |
| `test/Seal/Channels/Chat/TabRenderSpec.hs` | `nameOf` `autoSummary` case |
| chat-channel suite (`test/Seal/Channels/Chat/…`) | `sessionDisplayTitle` + `sendWatchNotification` header cases |
| `frontend/src/core/wire/session.test.ts`, `frontend/src/core/sessions/liveLists.test.ts` | cascade + `untitled` cases |

Files verified **not** to need edits: `frontend/src/core/wire/session.ts`,
`frontend/src/ui/session/PageHead.tsx`, `frontend/src/core/sessions/liveLists.ts` (behaviour
only), `frontend/src/core/transcript/origin.ts`,
`.../Chat/TabRender.hs` (`nameOf`), `src/Seal/Session/Store.hs`
(`updateSessionDescription`),
`src/Seal/Session/Branch.hs` (fork: the child directory is created without an own title — a
test asserts `readOwnTitle` on the child is `Nothing`).

## 10. Risks and non-goals

- **Mid-turn display** (§7): the rail shows a new title at turn end, with two named gaps. A
  mid-turn broadcast would need a new `buildSessionRegistry` parameter; out of scope.
- **A stale `lists` frame** from before the write can briefly show the old name; the next
  frame carries the new one.
- **A repeated refused call**: each call re-reads the meta and refuses. Repeat detection
  (`Seal.ISA.RepeatDetect`) covers `SESSION_MANAGE` generally — its first three identical
  calls still execute and the fourth is blocked — so it is **not** a rate limit for retitle
  and is not cited as one. Limiting how often a session may retitle is out of scope.
- **An extra 4 KiB-capped file read per session per `lists` frame** — the same shape as
  `readSessionMark`, and the reason the cap exists.
- **A file larger than 4 KiB reads as "no title"** — a title cannot be that big; the rule is
  a cap, not a parse.
- **`~/.seal` consistency**: the session directory is `spState/sessions/<id>`
  (`~/.seal/state/sessions/<id>`), where `session.json` and the `mark` file are already
  written by earlier opcodes/endpoints; `own-title` sits beside them. No admin config
  (`security.toml`, `machines.toml`, keys) is touched.
- **A `session.json` hand-edited** to a blank `description` counts as "not named" (§3), the
  same tolerance the store's own write path applies.
- **No new `SESSION_RETITLE` opcode** and no legacy shim — the requirements picked the
  consolidated action only.
- **`autoSummary` name kept** though it now means "the session's own title": renaming the
  wire key would break every client for no behavioural gain, and the field has been in the
  cascade since phase 7b.
- **Homoglyph spoofing** (a title that looks like another session's name) is not addressed:
  a title is model-written display text and the person's pencil is the override.
- **Pre-existing, not fixed here**: `Wu5Spec.hs:396`'s vacuous assertion; the module header
  of `Seal.ISA.Ops.Session` (`:3-7`) omits `summarize_output`/`read_output`; `sessionDir`
  itself has no `isValidSessionId` assert (only the new builder does).
