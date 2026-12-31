# Implementation plan — a session names itself

<!-- requirements: docs/superpowers/requirements/2026-12-30-session-own-title-requirements.md (frozen) -->
<!-- design: docs/superpowers/specs/2026-12-30-session-own-title-design.md (rev 6, design gate APPROVED) -->
<!-- branch: session/own-title-requirements -->
<!-- drafted: 2026-12-30 (rev 5 — plan gate rounds 1-4 triage applied) -->

## Gate status

**Design review gate: APPROVED 2026-12-30** on design rev 6 — PM, Architect,
Designer, Security and CTO all APPROVE after 5 triage rounds (design §0).

**Plan review gate**: round 1 — Feasibility, Scope PASS; Completeness FAIL
(4 findings, fixed in rev 2). Round 2 — Feasibility, Scope PASS; Completeness
FAIL (1 false positive rebutted, 1 real finding fixed in rev 3). Round 3 — Scope
PASS; a late round-2 Feasibility FAIL (4 findings, applied in rev 4). Round 3
Feasibility PASS. Round 4 — Feasibility PASS; Completeness FAIL (2 verification
gaps, applied in rev 5). Round 5 running on fresh reviewers.

## Plan-gate triage (rev 4 → rev 5)

| # | Finding | Reviewer | Rev 5 change |
|---|---|---|---|
| 1 | WU-5 DoD 3 (`triggerBroadcast` inside the wake `finally`) has no test — the only fix for Done-when 1 on a synthetic wake turn is unasserted | Completeness r4 | WU-5 DoD 3 adds the required `SendSpec` case (a `newStreamBroker 10` + `subscribe` assertion, the existing `SendSpec.hs:346-366` pattern) |
| 2 | Done-when 1's web-rail half has no scripted proof; the only check was a "record what ran" line and `make e2e` is skipped | Completeness r4 | WU-5 DoD 9 makes the live check **required** (the design §8 sequence), names the automated half (WU-3 DoD 5 + `liveLists.test.ts`'s `turn ended` reload case), and says to state in the PR when no live run was possible |

## Plan-gate triage (rev 3 → rev 4)

| # | Finding | Reviewer | Rev 4 change |
|---|---|---|---|
| 1 | WU-1 DoD 2's import allow-list ("`System.*`") is not a Haskell module list and omits the POSIX/Directory/IO modules `readOwnTitle`/`writeOwnTitle` need | Feasibility r2 | WU-1 DoD 2 names the real modules, mirroring `Mark.hs:19-25` plus the `O_NOFOLLOW` open (and explicitly *not* `removeFile`) |
| 2 | `sendWatchNotification` is not exported, so WU-4 DoD 5's header test is unreachable, and `LoopSpec` has no fake-gateway harness (`:2149` is a mock-channel block) | Feasibility r2 | WU-4 DoD 4 also exports `sendWatchNotification`; DoD 5 names the harness to build (`RawHttpServer.serveOnce`/`freePort`, or Warp's `testWithApplication` as `Phase7aSpec.hs` uses) |
| 3 | `Wu5Spec.hs` path in DoD 10 — the file lives at `test/Seal/ISA/Ops/Session/Wu5Spec.hs` | Feasibility r2 | full path given |
| 4 | WU-2 DoD 8's `session_id` case said "refused" without saying the authorize gate is where it is refused, which reads as a handler outcome | Feasibility r2 | DoD 8 says **refused at `opAuthorize`** |
| 5 | `manageDescription` at `:1187-1199` / `description` property at `:1102-1105` | Feasibility r2 | **Rebuttal**: `rg` shows `manageDescription :: Text` at `:1186` and `fromText "description"` at `:1103` — the plan's citations are right |

## Plan-gate triage (rev 2 → rev 3)

| # | Finding | Reviewer | Rev 3 change |
|---|---|---|---|
| 1 | `test/Seal/Session/BranchSpec.hs` does not exist; the fork assertion has no home | Completeness r2 | **Rebuttal with evidence**: the file exists (`test/Seal/Session/BranchSpec.hs`, `module Seal.Session.BranchSpec`), registered at `seal-harness.cabal:807` and `test/Main.hs:54,395`. WU-1 DoD 6 now names the registration so the next reader does not repeat the check |
| 2 | WU-4 DoD 5's escape hatch could leave Done-when 8 verified only by a pure `sessionDisplayTitle` test | Completeness r2 | WU-4 DoD 5: the `sendWatchNotification` header case is **required, not optional**; WU-5 DoD 9 adds the live `/watch` header check as the proof |

## Plan-gate triage (rev 1 → rev 2)

| # | Finding | Reviewer | Rev 2 change |
|---|---|---|---|
| 1 | The `TabRenderSpec.hs` `nameOf` `autoSummary` case (design §8/§9) appeared in no WU and no file scope | Completeness | WU-4 DoD 3 + file scope |
| 2 | The fork assertion (design §9: `readOwnTitle` on a forked child is `Nothing`) was in no DoD | Completeness | WU-1 DoD 6 (in `BranchSpec.hs`) + file scope |
| 3 | WU-3 DoD 6 said "8 `sessionInfoJson` call sites" at `MachineDisplaySpec.hs:40-78`; there are **7** (`:40,47,52,60,66,72,78`) | Completeness | corrected in DoD 6 and the risks table |
| 4 | No rollback consideration | Completeness | risks: orphan file harmless / older binary ignores it / `git revert` is the rollback; plus the wire-revert row |
| 5 | Done-when 9 was only implicit | Completeness | risks row naming its two covering cases |

## What this builds

One new `SESSION_MANAGE` action, `retitle`: a session may set its own display
title, and is refused when a person has already named it. The title lives in
`<sessionDir>/own-title` (a file of its own, beside the existing `mark`), is
surfaced on the wire through the existing `autoSummary` field (always `null`
today), and therefore shows through the display cascades that already prefer
the person's `description`. One new leaf module (`Seal.Session.Title`), one new
opcode action, one new read in `SessionJson` and in `resolveTabName`, one export
in the chat-channel loop, and one `triggerBroadcast` in the wake loop. **No
frontend production file changes.**

## Order

`WU-1 → WU-2 → WU-3 → WU-4 → WU-5` — **each WU leaves the tree compiling and
its own tests green.**

Why this order:

- **The leaf first.** `Seal.Session.Title` and `sessionOwnTitlePath` (WU-1)
  compile and are tested on their own; nothing else can call them until they
  exist.
- **The opcode second** (WU-2) — its tests run the real `sessionManageOp`, so
  the gate, the four outcomes and the child-registry narrowing are pinned before
  the wire ever shows a title.
- **The wire third** (WU-3) — `SessionJson` reads the file and emits
  `autoSummary`; that is the first point a title reaches a screen, and the
  existing cascades are verified then.
- **The remaining readers fourth** (WU-4) — the CLI tab name (`resolveTabName`)
  and the chat-channel loop's export, so the "everywhere a person sees the
  session's name" surfaces all agree.
- **Docs / gates / PR last** (WU-5).
- **The description and the `T.replace` literal land in one commit** (design
  §5), which is WU-2: `manageDescription` grows the action list and
  `sessionSearchOnlyOp`'s replaced literal changes in the same edit. If they
  drift, `T.replace` is a silent no-op and a sub-agent is offered `retitle`.

---

## WU-1 — `Seal.Session.Title` + `sessionOwnTitlePath`: the file and its pure rule

**Depends on**: none
**DoD**
1. `sessionOwnTitlePath :: SealPaths -> SessionId -> FilePath` in
   `Seal.Config.Paths` (beside `sessionMarkPath`, `:296`) returns
   `<sessionDir>/own-title`, **asserting `isValidSessionId` and failing loudly**
   (the `sessionWorkdir` precedent, `:605-611`), and is exported from the module.
2. New module `src/Seal/Session/Title.hs` (a leaf: imports only `Seal.Config.Paths`,
   `Seal.Core.Types`, `Seal.Session.Meta`, `Data.Text`, `Data.Char`, `Data.Maybe` (as
   needed), `Control.Exception` (`try`), `System.Directory`
   (`createDirectoryIfMissing`, `doesFileExist`, `getSymbolicLinkStatus`,
   `removeFile` — no, **not** `removeFile`: no delete path), `System.FilePath`
   (`takeDirectory`, `takeBaseName`, `(</>)`), `System.IO` (`hClose`,
   `openBinaryTempFile`, `hGet`), `System.Posix.Files` (`isRegularFile`,
   `setFileMode`), `System.Posix.IO` (`OpenMode (..)`, `defaultFileFlags`,
   `openFd`, `closeFd`, `fdReadBuf` or `fdToHandle`) — the same import set
   `Seal.Session.Mark` (`Mark.hs:19-25`) uses for its atomic write, plus the
   `O_NOFOLLOW` open. No `Seal.ISA`, no `Seal.Gateway`, no `Seal.Command`.
   exporting
   `normalizeSessionTitle`, `sessionTitleMaxChars`, `readOwnTitle`,
   `writeOwnTitle`, `setOwnTitle`, `OwnTitleOutcome (..)`.
3. `normalizeSessionTitle :: Text -> Maybe Text`, in this order — each step
   individually tested (see DoD 5):
   1. map every `Data.Char.isSpace` character to `' '` (so `"fix the\nbuild"` →
      `"fix the build"`, not `"fixthebuild"`; U+2028/U+2029 are `isSpace`);
   2. drop `generalCategory` `Control`, `Format`, `LineSeparator`,
      `ParagraphSeparator` (plus `isControl`) **except** U+200C (ZWNJ) and
      U+200D (ZWJ);
   3. collapse whitespace runs to one space and trim both ends;
   4. cut to `sessionTitleMaxChars` = **80 characters total, ellipsis included —
      only when the text is over 80**: take 79, drop trailing whitespace, append
      `…`; a title of ≤ 80 is returned unchanged (no ellipsis);
   5. `Nothing` if the result is empty **or contains no letter or number**
      (`Data.Char.isAlphaNum` / `GeneralCategory` letter or number — pick one
      and state it), checked **after** the cut.
4. `writeOwnTitle :: SealPaths -> SessionId -> Text -> IO ()` writes atomically
   (unique `openBinaryTempFile` in the **directory derived from
   `sessionOwnTitlePath`**, `setFileMode tmp 0o600`, `renameFile`), creating the
   directory 0700 first if missing — the shape of `writeSessionMark`
   (`Mark.hs:97-112`). **No delete path.** `readOwnTitle :: SealPaths -> SessionId
   -> IO (Maybe Text)` checks `isValidSessionId` (returns `Nothing`, never
   asserts), **refuses anything that is not a regular file** (`lstat` +
   `isRegularFile`, then an `O_NOFOLLOW` open — a symlink/FIFO/dir → `Nothing`),
   wraps the IO in `try`, reads **at most 4097 bytes** (a capped `hGet`, not a
   size stat; a full 4097-byte buffer means over-cap → `Nothing`), decodes with
   `decodeUtf8With lenientDecode`, and runs the normalizer.
5. New `test/Seal/Session/TitleSpec.hs` covering, at minimum:
   - QuickCheck (bounded generators, ≤ 300 chars) — output is never `Just ""`;
     `\n`/`\t`/space runs collapse to one space (`"fix the\nbuild"` →
     `"fix the build"`); trim; **`T.length ≤ 80` always**; **idempotent**; blank →
     `Nothing`; 200-char single word → ≤ 80 and ends `…` (no space before it);
     ESC/NUL/U+202E/U+200B removed; U+200C/U+200D survive; U+2028 → a space; a
     title of only marks/punctuation/private-use → `Nothing` (including after
     the cut: `"!"*79 ++ "ok"` → `Nothing`);
   - `readOwnTitle`/`writeOwnTitle` — round-trip; corrupt/non-UTF-8 → `Nothing`
     (no throw); blank → `Nothing`; a **> 4 KiB** file → `Nothing`; an invalid
     session id → `Nothing` (no throw); a **symlink** at `own-title` pointing at
     another file → `Nothing`;
   - `setOwnTitle` — fresh session → `OwnTitleSet`; `smDescription = Just "X"` →
     `OwnTitleRefused` and **no file written**; `smDescription = Just "   "` →
     allowed; retitle twice → second wins; a person's rename then `setOwnTitle`
     → refused; clearing the person's title then `setOwnTitle` → applied; a
     zero-width-only title → `OwnTitleUnreadable`, no file; 200-char title stored
     ≤ 80; missing session → `OwnTitleNoSession`; **invariant:** after
     `setOwnTitle`, a set `smDescription` is byte-unchanged.
6. **Fork**: a forked child starts with a fresh, empty session directory, so it
   inherits no own title. `test/Seal/Session/BranchSpec.hs` (exists; registered at
   `seal-harness.cabal:807` and `test/Main.hs:54,395` — no registration change
   needed) gains one case: fork a parent whose `own-title` is set and assert
   `readOwnTitle` on the child is `Nothing` (design §9). No change to
   `Seal.Session.Branch`.
7. `setOwnTitle :: SealPaths -> SessionId -> Text -> IO OwnTitleOutcome` with
   `OwnTitleSet Text | OwnTitleRefused | OwnTitleUnreadable | OwnTitleNoSession`
   (design §3): read meta → `OwnTitleNoSession` if absent; `smDescription` set
   (non-blank) → `OwnTitleRefused`; normalize → `Nothing` → `OwnTitleUnreadable`;
   `Just t` → `writeOwnTitle` → `OwnTitleSet t`. No post-write re-check, no
   delete.
8. `seal-harness.cabal`: `Seal.Session.Title` in the library
   `exposed-modules` (beside `Seal.Session.Mark`, `:273`); `Seal.Session.TitleSpec`
   in the test-suite `other-modules` (`:588`ff) **and** imported + added to the
   `spec` list in `test/Main.hs`.
9. `cabal build all` and `cabal test` green; `hlint` no hints.

**File scope**
- `src/Seal/Config/Paths.hs`
- `src/Seal/Session/Title.hs` (new)
- `test/Seal/Session/TitleSpec.hs` (new)
- `test/Seal/Session/BranchSpec.hs` (one fork case)
- `seal-harness.cabal`
- `test/Main.hs`

---

## WU-2 — The opcode: `SESSION_MANAGE action="retitle"`

**Depends on**: WU-1
**DoD**
1. `SessionAction` gains `SessRetitle`; `parseSessionAction`
   (`src/Seal/ISA/Ops/Session.hs:100-110`) maps `"retitle"` to it; the error
   text for an unknown action is unchanged.
2. `authorizeRetitle :: Value -> Either Text ()` (pure, exported for its spec)
   and wired as `SessRetitle -> authorizeRetitle v` in `authorizeManage`
   (`:1059-1071`). It **allow-lists the key set**: every key of the input object
   must be in `{action, title}`, else
   `Left "retitle names only this session and takes no other field"`. It also
   refuses:
   - no `title` / not a string → `Left "retitle requires {title:string}"`;
   - `title` blank after `T.strip` → `Left "retitle: the title must not be blank"`.
   (A deny-list of `session_id`/`sessionId`/`id`/`target` alone is **not**
   enough — design §4.2.)
3. `handleRetitle :: SealPaths -> [SessionId] -> Value -> IO OpResult`:
   - target is the **head of `lineage`** (`case lineage of (self : _) -> …;
     [] -> refusal`); it reads **only** `title` from the input;
   - `OwnTitleSet t` → `orIsError = False`; `orRecorded`
     `{"session_id": <self>, "applied": true, "title": t}`; `orParts`
     `Session title set to "<t, quoted at most 60 chars including an ellipsis>".`
     (total part text ≤ 90 chars);
   - `OwnTitleRefused` → `orIsError = False`; `orRecorded` `{"session_id", "applied":
     false, "reason": "person-named"}`; `orParts`
     `Title not changed: the person has named this session. Keep their title.`
     (**no** title quoted);
   - `OwnTitleUnreadable` → `orIsError = False`; `orRecorded` `{"session_id",
     "applied": false, "reason": "unreadable"}`; `orParts`
     `retitle: the title had no readable characters.`;
   - `OwnTitleNoSession` or empty lineage → `orIsError = True`; `orParts`
     `retitle: this session has no session record to name`. Write nothing.
   Helper for the applied quote (truncate to ≤ 60 incl. `…`): pure, in
   `Seal.Session.Title` or `Seal.ISA.Ops.Session`, exported and tested.
4. Wired in `sessionManageOp`'s `toRun` (`:1166-1182`):
   `SessRetitle -> handleRetitle paths lineage v`.
5. `toInSchema` (`:1086`ff): the `action` enum (`:1088`) gains `"retitle"`; a new
   `"title"` property documented `retitle`-only (`"The session's own title
   (retitle). One line, at most 80 characters; refused if the person has named
   the session."`); the existing `"description"` property (`:1103-1106`) says it
   is the *person's* title on `new` — the two must say which is which.
6. `manageDescription` (`:1186-1198`) gains `retitle` in the action list and the
   clause: *"`retitle` sets this session's own short name, shown in the session
   rail; it is refused if the person has already named the session (the person's
   title always wins). One line, at most 80 characters, and it is shown to
   people — never put a secret, token or key in it."*
7. **Child registry, in the same commit** (`sessionSearchOnlyOp`, `:1209-1298`):
   - the child `action` enum (`:1219`) stays **exactly**
     `["list","search","get","summarize_output","read_output"]`;
   - the `T.replace` literal (`:1212-1215`) is updated with
     `manageDescription`'s new action list so the child description still drops
     `new` and now drops `retitle`;
   - a `SessRetitle ->` arm in the child `toRun` returns an error result
     (`orIsError = True`, nothing written);
   - `authorizeSearchOnly` gets
     `SessRetitle -> Left "SESSION_MANAGE action=retitle is not available to a sub-agent"`
     (the exhaustive `case` forces the arm under `-Werror`).
8. New `test/Seal/ISA/Ops/Session/OwnTitleSpec.hs`, through the **real**
   `sessionManageOp`:
   - applied: `{"action":"retitle","title":"Flaky auth test in CI"}` → the
     sentence, `orIsError = False`, `applied = true`, file written;
     `T.length ≤ 90` of the part text **also with a 200-char title**;
   - refused (`smDescription = Just "Auth refactor"`): `applied = false`,
     `orIsError = False`, `reason = "person-named"`, sentence ≤ 90 and quotes no
     title;
   - blank, missing, non-string `title`, and **each extra key** (`session_id`,
     `sessionId`, `sessionID`, `id`, `target`, `session`, `nonsense`) →
     `opAuthorize … = Left …`; nothing written;
   - a `session_id` naming another existing session → **refused at `opAuthorize`**
     (never reaching `handleRetitle`), and that session's `own-title` is
     unchanged;
   - zero-width-only title → no file, `orIsError = False`, the "no readable
     characters" sentence; over-long title → stored ≤ 80; empty lineage →
     `orIsError = True`;
   - `toInSchema`: enum contains `retitle`; a `title` property exists;
   - `toDesc`: contains `retitle`, contains `"never put a secret"`, and the
     action list reads
     `new, list, search, get, summarize_output, read_output, retitle`
     (**positive** assertion);
   - child registry: enum is **exactly** the five allowed actions (set
     comparison); `toDesc` contains no `"retitle"` and no `"new"`; `opAuthorize`
     on `{"action":"retitle",…}` is `Left`; `opRun` returns `orIsError = True`
     and writes nothing.
9. `seal-harness.cabal` test-suite `other-modules` + `test/Main.hs` import and
   `spec` list for `OwnTitleSpec`; the legacy `SESSION_*` shims unchanged.
10. `cabal build all`, `cabal test` green, `hlint` no hints.
    `test/Seal/ISA/Ops/Session/Wu5Spec.hs:381-397` still passes (substring
    assertions; growth is allowed) — do **not** edit it.

**File scope**
- `src/Seal/ISA/Ops/Session.hs`
- `test/Seal/ISA/Ops/Session/OwnTitleSpec.hs` (new)
- `seal-harness.cabal`
- `test/Main.hs`

---

## WU-3 — The wire: `autoSummary` carries the session's own title

**Depends on**: WU-1, WU-2
**DoD**
1. `Seal.Gateway.SessionJson` gains, **exported** (it is in `exposed-modules`):
   ```haskell
   data SessionExtras = SessionExtras
     { seMark     :: SessionMark
     , seOwnTitle :: Maybe Text
     }
   ```
   (export `SessionExtras (..)`).
2. `sessionInfoJson :: Maybe MachineName -> Maybe Text -> SessionEntryFacts ->
   SessionExtras -> SessionMeta -> Value` takes the record instead of the bare
   `SessionMark`; `"autoSummary"` is emitted as `seOwnTitle ex` (was always
   `null`). `description` stays `smDescription m`. **Both** are emitted when both
   are set — the cascade decides.
3. `sessionInfoJsonWithSnippet` keeps its signature: it reads the mark
   (`readSessionMark`) and **now also** `readOwnTitle paths (smId m)`, builds
   the `SessionExtras`, and calls `sessionInfoJson`. Its callers
   (`ListsSnapshot.hs:83-84`, `API.hs:546`, the chat channel's `GET /api/sessions`)
   are unchanged.
4. Update the Haddock (`SessionJson.hs:78-84`) that says `autoSummary` is an
   untracked always-`null` field: say it carries the session's own title and
   that the person's `description` wins the cascade.
5. New `test/Seal/Gateway/SessionJsonSpec.hs`:
   - `seOwnTitle = Just "Flaky auth test in CI"` → `"autoSummary"` is that
     string; `Nothing` → `null`;
   - both set (person's `description = Just "Mine"`, own title `Just "Theirs"`)
     → `description = "Mine"` and `autoSummary = "Theirs"` both present.
6. `test/Seal/Gateway/MachineDisplaySpec.hs:40,47,52,60,66,72,78`: the **7** `sessionInfoJson` call
   sites take `SessionExtras MarkActive Nothing` (or the relevant mark), their
   assertions unchanged. (That is the only edit to this file.)
7. `seal-harness.cabal` test-suite `other-modules` + `test/Main.hs` for
   `SessionJsonSpec`.
8. `cabal build all`, `cabal test` green, `hlint` no hints.

**File scope**
- `src/Seal/Gateway/SessionJson.hs`
- `test/Seal/Gateway/SessionJsonSpec.hs` (new)
- `test/Seal/Gateway/MachineDisplaySpec.hs`
- `seal-harness.cabal`
- `test/Main.hs`

---

## WU-4 — The remaining readers: CLI tab name + chat-channel export

**Depends on**: WU-1 (needs `readOwnTitle`)
**DoD**
1. `resolveTabName` (`src/Seal/Command/Tab.hs:118-131`) reads the session's own
   title **between** `smDescription` and `firstUserMessageSnippet`:
   `tLabel` → `smDescription` → `readOwnTitle` → `firstUserMessageSnippet`.
   Export `resolveTabName` (the `authorizeManage` precedent: exported for its
   spec) with its Haddock updated to list the four steps.
2. `test/Seal/Command/TabSpec.hs` gains cases: own title only → the own title;
   both `description` and own title → the description; neither → the snippet.
   (Use a `withSystemTempDirectory` paths fixture as the existing tests do.)
3. `test/Seal/Channels/Chat/TabRenderSpec.hs` gains the `nameOf` case: a session
   object with `autoSummary` and no `description` → that title; with both →
   `description` (design §8). `nameOf` is already exported; no change to
   `TabRender.hs`.
4. `src-chat-channels/Seal/Channels/Chat/Loop.hs` **exports** `sessionDisplayTitle`
   and `sendWatchNotification` (neither is in the export list `:4-60`) so their
   specs can call them — the export list gains exactly those two names; nothing
   else in the module changes.
5. `test/Seal/Channels/Chat/LoopSpec.hs` gains **both**:
   - `sessionDisplayTitle` — a session object with `autoSummary` and no
     `description` → that title; with both → `description`;
   - a `sendWatchNotification`-level case proving the composed header carries the
     session's own title when the session JSON carries `autoSummary` (Done-when
     8). **`sendWatchNotification` is not exported today** (the export list ends at
     `Loop.hs:59`), so WU-4 DoD 4 exports it too. There is no existing fake-gateway
     harness in `LoopSpec` — the watch-all-tabs block (`:2149`) drives
     `handleWatchToggle`/`handleWatchActivity` with a mock channel, not HTTP — so
     the test serves a two-route answer from `Seal.TestHelpers.RawHttpServer`
     (`serveOnce` + `freePort`, the helper that exists for this) or from
     `Network.Wai.Handler.Warp.testWithApplication` (already used by
     `Phase7aSpec.hs`, `ApiProvidersSpec.hs`, `ModelSpec.hs`), and points the
     config's `gcApiBase` at it. **This case is required, not optional** — the
     pure `sessionDisplayTitle` case does not substitute for it, because
     Done-when 8 is about the header a person receives. If it genuinely cannot be
     built, stop and say so in the PR rather than shipping only the pure case, and
     do the live check in WU-5 DoD 9 (`/watch` on a retitled session) as the proof.
6. `cabal build all`, `cabal test` green, `hlint` no hints. The rest of
   `Loop.hs` is untouched (it is a shared file — keep the edit to the export
   line and, if needed, a comment).

**File scope**
- `src/Seal/Command/Tab.hs`
- `test/Seal/Command/TabSpec.hs`
- `src-chat-channels/Seal/Channels/Chat/Loop.hs` (export line only)
- `test/Seal/Channels/Chat/LoopSpec.hs`
- `test/Seal/Channels/Chat/TabRenderSpec.hs`

---

## WU-5 — Frontend tests, wake-turn broadcast, docs, gates, PR

**Depends on**: WU-2, WU-3, WU-4
**DoD**
1. `frontend/src/core/wire/session.test.ts`: `sessionTitle` with
   `description: null, autoSummary: "Flaky auth test in CI"` → that title; with
   `description: "Mine"` too → `"Mine"`. (No change to `session.ts`.)
2. `frontend/src/core/sessions/liveLists.test.ts`: a session carrying
   `autoSummary` is **not** "untitled" — the needs-you reload does not fire for
   it (extends the fixtures at `:122-123`).
3. `src/Seal/Gateway/Send.hs`: the wake loop calls `triggerBroadcast deps` **inside
   the existing `finally`** that releases the wake mutex (`:593`), so a wake turn
   that names the session shows the new name (design §7). No other change to
   `Send.hs`.
   **Test (required):** `test/Seal/Gateway/SendSpec.hs` gains one case that
   subscribes to a `newStreamBroker 10` on the session and asserts a `BeLists`
   event (a `broadcastListsSnapshot` frame) **follows** `wakeIdleSession sendDeps
   sid` — the existing pattern at `SendSpec.hs:346-366` (`newStreamBroker 10` +
   `subscribe broker sid ...` + `sdBroker = Just broker`). Without it the one
   fix for Done-when 1 on a synthetic wake turn is untested; the existing wake
   case at `:2144` only asserts the mark is left alone.
4. `npm --prefix frontend run test` green (core + ui); `npx tsc --noEmit` from
   `frontend/`; `npm --prefix frontend run lint` clean.
5. `make check` green (Haskell build + tests + hlint; frontend tests + lint).
6. `docs`: requirements, design and plan committed; the design's status line
   stays as approved.
7. `self-reflect` run; any learnings committed.
8. Draft PR opened (`--draft --body-file .github/pull_request_template.md`, never
   `--fill`), body lists the default decisions taken at requirements approval
   (the five in the requirements' "Decisions taken"), **User impact** first:
   the rail and header now show a title the session chose, the person's own title
   still wins, clearing it hands naming back, and the chat notification header
   names the session by its own title.
9. `make e2e`? Not run: no e2e spec is changed (frontend is test-only); record in
   *How this was verified* what ran (`make check`, frontend unit tests) and what
   did not (a live browser run).
   **The web-rail half of Done-when 1 needs a proof and has none scripted**
   (`liveLists.ts:69-70` reloads on the `turn ended` frame; `liveLists.test.ts:40`
   already exercises that reload, and WU-5 DoD 2 extends those fixtures for the
   untitled heuristic). So this DoD **requires** a live check — run it, don't list
   it: the design §8 sequence:
   start a session, have it call `SESSION_MANAGE {"action":"retitle"}`, see the
   new name in the rail with no reload; rename it with the pencil; have it retitle
   again and see the quiet refusal; clear the pencil's title and see the session's
   own title come back. **Also**: with `/watch` on, let a retitled session finish a
   turn and read the chat-channel notification header — it must name the session
   by its own title (the live half of Done-when 8).
   **If no live run can be done on this machine**, say so in *How this was
   verified* in one line — do not claim Done-when 1's rail half was verified.
   The automated half is WU-3 DoD 5 (`autoSummary` is the own title in the JSON)
   plus `liveLists.test.ts`'s existing `turn ended` → reload case (WU-5 DoD 2).

**File scope**
- `frontend/src/core/wire/session.test.ts`
- `frontend/src/core/sessions/liveLists.test.ts`
- `src/Seal/Gateway/Send.hs`
- `docs/superpowers/requirements/2026-12-30-session-own-title-requirements.md`
- `docs/superpowers/specs/2026-12-30-session-own-title-design.md`
- `docs/superpowers/plans/2026-12-30-session-own-title-plan.md`

---

## Risks and mitigations

| Risk | Mitigation |
|---|---|
| A person's title is overwritten by a session | Structurally impossible: the session's title is its own file and the write path never touches `smDescription`; WU-1 DoD 5 asserts `smDescription` is byte-unchanged after `setOwnTitle`, and `OwnTitleRefused` writes no file |
| A sub-agent gains `retitle` | WU-2 DoD 7: enum is exactly five actions (set comparison), description has neither `retitle` nor `new`, `authorizeSearchOnly` and `toRun` both refuse; the `T.replace` literal and `manageDescription` land in the same commit |
| The child description silently drifts (`T.replace` no-op) | WU-2 DoD 8's positive description assertion |
| A refusal looks like an error in the transcript | `orIsError = False` for `OwnTitleRefused` / `OwnTitleUnreadable`; WU-2 DoD 8 asserts `orIsError = False`; sentence ≤ 90 chars (transcript clips at 120) |
| A symlink at `own-title` surfaces another `~/.seal` file | WU-1 DoD 4: `lstat` + `isRegularFile` + `O_NOFOLLOW`; DoD 5's symlink case |
| A title carries ESC/bidi/zero-width into the rail or the CLI terminal | WU-1 DoD 3's category filter + DoD 5's property tests |
| Normalizer not idempotent (cut after the letter/number check) | WU-1 DoD 3 step 4 then 5, and DoD 5's idempotence property |
| A `session_id` (or alias) is silently ignored → model thinks it renamed another session | WU-2 DoD 2's allow-listed key set; DoD 8's extra-key cases |
| The wire field name `autoSummary` misleads a reader | WU-3 DoD 4's Haddock correction; no person-facing UI prints the key |
| An older frontend against a newer server, or the reverse | No new wire key, no decoder change — `autoSummary` has been in the cascade since phase 7b |
| A wake turn that throws loses the broadcast | WU-5 DoD 3 puts `triggerBroadcast` inside the existing `finally` |
| `MachineDisplaySpec`'s 7 call sites break | WU-3 DoD 6 (mechanical `SessionExtras` argument) |
| Done-when 9 (a session that never calls `retitle` behaves as today) has no dedicated test | Covered by WU-3 DoD 5's `seOwnTitle = Nothing → "autoSummary": null` case plus WU-5 DoD 2's extended `liveLists` fixtures — the same two cases the design §8 names as its coverage |
| The live update is not mid-turn | Design §7: it appears at turn end; stated, with the gaps; the PR's *User impact* says "at turn end" |
| A revert leaves `<sessionDir>/own-title` files behind, or a re-applied feature resurrects an old title | Additive and harmless: an older binary ignores the file (it never reads `own-title`), and a restored binary shows the file again — the same title the session last chose. Nothing is migrated, no `session.json` field moves, so `git revert` is the whole rollback. Recording the stale file is a known, accepted consequence of the file-based storage (design §2.1) |
| A revert of only the wire change (`autoSummary`) | An older frontend renders `null` → the first-message snippet (today's behaviour); a newer frontend against a reverted server reads `null` the same way. No decoder change on either side |
| `Wu5Spec.hs:396`'s vacuous assertion (`"new (create session)"`) | Pre-existing (design §10); not this change's defect — leave it. Optionally a follow-up issue |
