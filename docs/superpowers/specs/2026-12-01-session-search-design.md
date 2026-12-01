# Agent-usable session search — Design

**Requirements**: `docs/superpowers/requirements/2026-12-01-session-search-agent-usable-requirements.md` (approved 2026-12-01)
**Status**: rev 2 — Design Review Gate round 1 running (5 reviewers).
Rev 2 folds in six corrections found by re-reading against source before the
gate returned: the child/sub-agent registry gap (§4), the verified call-site
table, the `limit` ambiguity (§6.3), the idle-wake marker change (§3.4), the
`readConvIndexed` error cases (§7), and the date-parsing specification (§6.2).

**Scope**: `SESSION_MANAGE action=search`. No new `/`-command, no frontend change.

---

## 1. Problem shape

Search today answers a different question than the one being asked.

`SessionSearchBackend.ssbSearch :: SealPaths -> Text -> Bool -> IO [SessionSearchResult]`
(`Search.hs:61-67`) takes a query and an archived flag. `SessionSearchResult` is
`(SessionMeta, Text)` — one opaque snippet, no position, no author, no count.
The opcode can therefore only say *"this session mentions it somewhere"*.

Three consequences, each a requirement:

- **No author.** `from: user` cannot be expressed. Worse, the natural
  implementation (`msgRole == User`) is wrong: role `User` on disk also carries
  tool results (`Loop.hs:591,614`), the continuation prompt
  (`Loop.hs:514`), and subagent-completion notices (`Transcript.hs:864`).
- **No position.** A hit cannot be located, so the agent must re-search or page
  blindly to see context — DoD 3.
- **No count.** `fullTranscriptSnippet` stops at the first matching block
  (`Search.hs:111-134`), so "you asked this three times" is unrepresentable —
  DoD 4.

Plus a security asymmetry: `handleGet` redacts (`Session.hs:308-310`), but
`handleSearch` never calls `redactWindowedRead` — a secret-bearing tool result
can surface through search that a transcript read would mask. Constraint 1.

---

## 2. Findings verified against source

Each verified by reading the cited file, not assumed.

| # | Finding | Evidence |
|---|---|---|
| F1 | **The "engram semantic search" tier is a stub.** `engramSearch` delegates to the in-memory backend unconditionally | `Search.hs:270-275` |
| F2 | **The ripgrep tier matches a different set of things** than in-memory: it greps raw JSONL, so it matches role tags, opcode names, and JSON-escaped text; in-memory decodes blocks. A query spanning a JSON escape (`\u2026`) matches in-memory but not rg | `Search.hs:181-205` vs `138-150` |
| F3 | **`readConvLines` silently drops undecodable lines** (`mapMaybe`), so a returned message's list position is *not* its `conversation.jsonl` line index | `ConvIndex.hs:88-93` |
| F4 | **The idle wake-up writes a synthetic `"."` user message with no origin** — indistinguishable from a person typing "." | `Send.hs:499` (`runSessionTurn … Nothing "."`) |
| F5 | **`msgOrigin` cannot identify human text on CLI/web.** CLI sessions set `aeMessageSource = Nothing` | `Env.hs:250,267`; `Loop.hs:205-206` |
| F6 | **Context truncation is request-only** — it never reaches `conversation.jsonl` (applied to `sendMsgs` at build time), so `truncationNotice` cannot appear on the search path | `Loop.hs:332-336` |
| F7 | **The continuation prompt and completion notices *do* reach disk** — both written as `User` role | `Loop.hs:514,531`; `Transcript.hs:864` |
| F8 | **Injection marker text is scattered across four modules** as ad-hoc string literals, with no shared recogniser — editing a prompt silently breaks any literal-based filter | `Loop.hs:154`; `ContextTruncation.hs:52`; `Agent.hs:1464`; `Skill.hs:48` |

F1 and F2 together decide §4: the backend indirection cannot deliver the
requirements (it has no author, no index, no count) and its tiers disagree with
each other. F3 decides §5.2. F4-F8 decide §3.

---

## 3. Classifying a message as human-authored

### 3.1 The definition

```haskell
data Author = AuthorUser | AuthorAssistant | AuthorHarness
  deriving stock (Eq, Show)
```

| Author | Meaning |
|---|---|
| `AuthorUser` | Text a human typed |
| `AuthorAssistant` | The assistant's own prose (`CbText` on an `Assistant` message) |
| `AuthorHarness` | A `User`-role message the harness injected |

`from: user` ⇒ `AuthorUser` only. `from: assistant` ⇒ `AuthorAssistant` only.
`from: any` ⇒ all three, plus tool calls, tool results and thinking — i.e. what
search matches today. `any` is the default, so `from: any` is a strict
superset of current behaviour.

Thinking and tool blocks are deliberately *not* `AuthorAssistant`: they are not
the assistant's words, and `from: assistant` should read as "what it told me".

### 3.2 The mechanism — one owner for the markers

Literal matching is the only mechanism available without a transcript format
change (and a format change would not help: `msgOrigin` is absent on CLI, F5).
So the fragility in F8 is closed structurally rather than by care:

**New module `Seal.Agent.Injection`** owns every injected-message marker:

```haskell
module Seal.Agent.Injection
  ( Injection (..)
  , injectionMarker          -- Injection -> Text  (the literal text)
  , classifyInjected         -- Text -> Maybe Injection
  , isHarnessAuthored        -- Text -> Bool
  , idleWakeText
  ) where

data Injection
  = InContinuation      -- StopMaxTokens auto-continuation
  | InTruncationNotice  -- context-truncation notice (request-only today)
  | InCompletion        -- subagent-completion notice
  | InSkillFollowUp     -- /skill load follow-up prompt
  | InIdleWake          -- synthetic wake-up turn
  deriving stock (Eq, Show)
```

`injectionMarker` is the single source of truth. The existing constants are
redefined in terms of it — `continuationPrompt = injectionMarker InContinuation`,
`truncationNotice = injectionMarker InTruncationNotice`,
`skillLoadFollowUpText = injectionMarker InSkillFollowUp`,
`completionMessage`'s header is built from `injectionMarker InCompletion`, and
`Send.hs:499` uses `idleWakeText` instead of a literal `"."`. Editing a prompt
then edits the recogniser, and they cannot drift.

`classifyInjected` matches on the marker. Four markers are fixed prefixes
(`InCompletion`'s is `"[subagent "` because the rest of its header is
variable); `InIdleWake`'s marker is the whole message. So `classifyInjected` is
prefix-match for `InContinuation`, `InTruncationNotice`, `InSkillFollowUp`,
`InCompletion`, and exact-equality for `InIdleWake` — where the marker is a
distinct string (§3.4), not `"."`.

### 3.3 The classifier

```haskell
classifyMessage :: Message -> (Author, [Text])
```

- `User` + any `CbToolResult`/`CbToolUse` block → not author-classified; no
  text hits (tool content is matched only under `from: any`).
- `User` + `CbText t` where `isHarnessAuthored t` → `AuthorHarness`.
- `User` + `CbText` otherwise → `AuthorUser`. (An origin is *not* required:
  CLI turns have none, F5.)
- `Assistant` + `CbText` → `AuthorAssistant`.

### 3.4 F4 is in scope — and the marker must change, not just be named

The idle wake-up writes `"."` (`Send.hs:504`). As a harness message wearing
user clothing it must be excluded from `from: user` (Constraint 3). But
exact-matching `"."` **misclassifies a human who types a bare "."** — trading a
harness false-positive for a user false-negative.

So the wake text changes, not just its spelling: `idleWakeText` becomes a
marked constant (`"[harness: idle wake]"`), which is unmatchable by ordinary
prose and self-documenting. This is safe because the wake text is a pure
placeholder — the real content the model sees is the sidecar completions
injected by `runTurnBody` (`Send.hs:491-493`), and the turn is only triggered
by the presence of a user message, not its content. It is also a small
improvement: the model is told why it was woken.

**Flagged for the operator**: this changes one model-visible string, beyond a
pure rename. It is the only way to satisfy Constraint 3 for this message
without also excluding real user input.

---

## 4. Retiring the backend indirection

`SessionSearchBackend` is replaced by a directly-called engine.

**Rationale.** The handle cannot express author, index, or count (§1), so it
must be bypassed for every requirement — at which point it is a seam that only
creates divergence (F2). Its semantic tier is a stub (F1). Requirements place
semantic search out of scope, so nothing is lost.

**Action.** `Seal.Session.Search` is rewritten as the engine (§5). The
`SessionSearchBackend` type, `resolveSessionSearchBackend`, the three backend
values, `ripgrepSearch`/`tryRg`, and the `bSessionSearch` field of `Backends`
are deleted. `sessionManageOp`/`sessionSearchOp` drop their
`SessionSearchBackend` parameter; `buildSessionRegistry` and
`Backends.hs:97` stop passing one.

**Every call site, verified** (`bSessionSearch` has no others):

| Site | Path |
|---|---|
| `Backends.hs:50` | the field declaration |
| `Backends.hs:97,102` | construction from `resolveSessionSearchBackend` |
| `TurnEngine.hs:341,343` | the top-level session registry |
| `TurnEngine.hs:1633` | the **sub-agent child** registry |
| `Session.hs:594,736` | the two opcode signatures |
| `SessionSpec.hs` (~20 lines), `SearchSpec.hs` | fixtures pinning the argument |

`TurnEngine.hs:1633` is the one that matters: the child registry registers
`sessionSearchOp` but **not** `sessionManageOp`. So today a delegated
sub-agent has only the legacy shim — `query` and `archived`, no filters, no
author, no hit indices. A chat request handled inside a sub-agent would get
none of this feature.

**Correction (rev 2).** `sessionSearchOp` becomes a thin delegation to the same
`handleSearch` the consolidated opcode uses (it already delegates for `get`),
and the child registry gains `sessionManageOp`. One implementation, no path
that can drift. This is DoD 1/5 coverage, not new scope.

**Consequence to state plainly**: ripgrep's speed on very large stores is given
up. In exchange the match set becomes identical regardless of environment, which
is what makes the author/index/count requirements testable at all. The batched
index read (§5.2) keeps memory bounded, which was rg's real advantage.

`Seal.Session.Search` keeps `SessionMeta`-level filtering and rendering out —
those live in the opcode (§6) — so the engine is a pure-ish scan with no
knowledge of `Value` or `OpResult`.

---

## 5. The engine

### 5.1 API

```haskell
module Seal.Session.Search
  ( SearchQuery (..)
  , AuthorFilter (..)
  , Author (..)
  , Hit (..)
  , SessionHits (..)
  , defaultSearchQuery
  , searchSession
  ) where

data AuthorFilter = FilterUser | FilterAssistant | FilterAny
  deriving stock (Eq, Show)

data SearchQuery = SearchQuery
  { sqText             :: Text          -- ^ already stripped; non-empty
  , sqAuthor           :: AuthorFilter
  , sqMaxSnippets      :: Int           -- ^ per session, default 3
  , sqSnippetWidth     :: Int           -- ^ default 120
  , sqRedactSecretOps  :: Set OpName    -- ^ from Registry.secretOpcodes
  }

data Hit = Hit
  { hitIndex   :: !Int      -- ^ global conversation.jsonl line index
  , hitAuthor  :: Author
  , hitSnippet :: Text      -- ^ redacted, width-bounded, single line
  } deriving stock (Eq, Show)

-- | 'Author' is defined in §3.1 and re-exported here; 'Hit' carries it.

data SessionHits = SessionHits
  { shHits  :: [Hit]        -- ^ at most sqMaxSnippets, in transcript order
  , shTotal :: !Int         -- ^ TRUE total, may exceed length shHits
  } deriving stock (Eq, Show)

searchSession :: SealPaths -> SessionId -> SearchQuery -> IO SessionHits
```

`searchSession` takes an explicit `SessionId` (not a `SessionMeta`) so it can
also serve child transcripts, whose meta lives in a nested dir.

### 5.2 Index-preserving batched read (F3)

The existing `readConvLines` cannot report a hit's true line index because it
drops undecodable lines. Add to `Seal.Transcript.ConvIndex`:

```haskell
-- | Read lines [start, end) as (absolute line index, decoded value).
-- Index alignment is preserved: an undecodable line is omitted, but the
-- indices of the lines that survive are their true conversation.jsonl
-- positions. Batched: memory is bounded by (end - start) lines.
readConvIndexed :: FilePath -> FilePath -> Int -> Int
                -> IO (Either ConvIndexError [(Int, A.Value)])
```

Implementation mirrors `readConvLinesRaw` (`ConvIndex.hs:99-127`), pairing each
line with `start + i` *before* the `mapMaybe` decode. The index path is the only
path: `ensureIndex` is called first (`Search.hs:119` already does), so a large
store is read in 500-line windows and never fully resident.

Decode boundary: the `Value` is decoded once into `Message` at the engine
boundary, not twice — `A.fromJSON` on the paired `Value`, keeping the integer
index alongside the `Maybe Message` so an undecodable line yields *no* hit but
does not shift its neighbours' indices. This is the same skip-malformed
semantics as `readConvLines`, with the position preserved.


Batching bound: `searchBatchSize = 500`, matching the existing convention
(`Search.hs:128`).

### 5.3 The scan

`searchSession` folds over windows, carrying a secret-tool-call accumulator:

```haskell
go :: Int -> Set ToolCallId -> [Hit] -> Int -> SessionHits
```

Per message, in order:
1. If `from: any` and the query matches, emit hits for the matching *blocks*
   (text, thinking, tool name, tool-result text).
2. If `from: user`/`assistant`, emit only for a matching `CbText` whose
   `Author` matches the filter (§3.3).
3. Redact before emitting: a `CbToolResult` whose tool-call id is in the
   accumulator is replaced by the redaction placeholder, so a secret never
   reaches a snippet. The accumulator is seeded by scanning each scanned
   message's `CbToolUse` blocks for `sqRedactSecretOps` — tool-use precedes its
   result in transcript order, so a single forward pass suffices.
4. `shTotal` counts every hit, including those beyond `sqMaxSnippets`.

Matching: case-insensitive substring via `T.toCaseFold`, matching the existing
`inMemorySearch` semantics (`Search.hs:85`). One helper, one definition —
`F2`'s divergence cannot recur because there is only one matcher.

Snippet: the containing block's text, centred on the first match, collapsed to
a single line (`T.unwords . T.words`), truncated at `sqSnippetWidth`. A
tool-result snippet renders as `"<opcode name>: <text>"` so it reads as an
event, not as prose.

### 5.4 Secret-opcode set

`sqRedactSecretOps` is threaded in from `Registry.secretOpcodes`
(`Registry.hs:99-100`) rather than imported by the engine, keeping
`Seal.Session.Search` free of an ISA dependency. The opcode supplies it (§6).

---

## 6. The opcode

### 6.1 Schema additions

`sessionManageOp`'s `toInSchema` gains:

| Field | Type | Default | Rule |
|---|---|---|---|
| `from` | `user\|assistant\|any` | `any` | enum; unknown → `any` |
| `sessions` | array of string | absent | each must parse via `mkSessionId`; `[]` ⇒ no results |
| `repo` | string | absent | case-insensitive infix on `smRepoUrl` |
| `channel` | string | absent | exact, case-insensitive on `smChannel` |
| `agent` | string | absent | exact on `agentDefIdText <$> smAgent` |
| `since` | string `YYYY-MM-DD` | absent | `smLastActive >= day start` |
| `before` | string `YYYY-MM-DD` | absent | `smLastActive <= day end` |
| `archived` | `active\|archived\|both` | `active` | supersedes the boolean |
| `include_children` | boolean | `false` | **behaviour change** |
| `limit` | integer | 20 | clamped to `[1,50]` |

The legacy `archived: true|false` boolean stays accepted (mapped to
`archived`/`active`) so existing callers and tests do not break; the new enum
takes precedence when both are present. This is a compatibility shim, not new
surface — noted so a reviewer does not read it as scope.

`query` remains required and non-empty (`Session.hs:568-574`).

### 6.2 Scope resolution

1. Enumerate metas: `listSessions` / `listArchivedSessions` / both, per
   `archived`.
2. Apply `repo`, `channel`, `agent`, `since`, `before`, `sessions` as a pure
   `SessionMeta -> Bool` filter. A malformed date is an authorize-time error,
   not a silent no-match.

Date parsing: `parseTimeM True defaultTimeLocale "%Y-%m-%d"` into a `Day`;
the bounds are `UTCTime` values built from that day (start of day, local
zone, for `since`; the same plus one day for `before`) — the same
`Data.Time.Format` idiom already used throughout the repo
(`AccessControl.hs:319`, `EnrollmentGrant.hs:322`). A
`YYYY-MM-DD` is a *local day*: `since` compares `smLastActive >= start of that
day`, `before` compares `<= end of that day`. Timezone is the process's local
zone, consistent with how `smLastActive` is rendered elsewhere
(`Session.hs:823-824`).

3. Subtract the lineage (`lineage` argument, already threaded) — unchanged.
4. Child sessions are enumerated only when `include_children` is true, and they
   are additionally lineage-filtered.
5. For each surviving session, `searchSession`; drop sessions with `shTotal == 0`.
6. Sort by `smLastActive` descending; total = count after step 5.

### 6.3 Rendering

```
<sid> | <provider>/<model> | <desc> | last active: <YYYY-MM-DD HH:MM>
  hits: <shTotal>
  #<hitIndex> [<author>] <snippet>
  …
```

Row cap: `limit` sessions (default 20, max 50) — this is the `searchResultCap`
replacement; the constant is deleted. Footer when cut:
`(showing N of M sessions — narrow by repo, date, or author)`.

**`limit` counts sessions, and the requirements are ambiguous here.** The field
table labels it "max result rows"; the worked example says *"84 sessions match.
Here are the 20 most recent"* — a session count. The two disagree, so this
design takes the example as authoritative (it is the behaviour the operator
described, and it is what makes the "narrow it" advice meaningful). Recorded
explicitly rather than silently chosen. Per-session snippet count is fixed at
`sqMaxSnippets = 3` and is not caller-tunable, matching Decision 3.

Empty, matching the requirements' examples exactly:

| Case | Rendered |
|---|---|
| `from: any` / `assistant` | `(no sessions found)` — unchanged, so the existing test (`SessionSpec.hs:512`) still holds |
| `from: user` | `No sessions match "<query>" in your own messages.` |

The `from: user` wording is taken verbatim from the requirements' worked
example, because it does real work: it tells the person the query *was* run and
that the author filter is why nothing came back, rather than implying the
store is empty.

`[user]` is used for `AuthorUser`, `[assistant]` for `AuthorAssistant`,
`[harness]` for `AuthorHarness`, giving the agent a truthful signal about what
it matched.

### 6.4 `orRecorded`

Secret-free by construction (`Session.hs:9-12`): `query`, `from`, the filter
echo, `session_count`, `match_total`, `session_ids`. **No snippets, no
indices' content** — indices are integers and are not secret, but snippets are
transcript content and belong in `orParts` only.

---

## 7. TDD plan → DoD mapping

Each work unit is red-first. DoD items from the requirements are the
acceptance criteria.

### WU-1 — `Seal.Agent.Injection` (F8)

Red: `InjectionSpec` — round-trip `injectionMarker`/`classifyInjected` for all
five constructors; `isHarnessAuthored` true for each marker, false for ordinary
prose including a message that merely *contains* `"[System:"` mid-string.
QuickCheck: `classifyInjected (injectionMarker i) == Just i` for every `i`.

Then: define the module; redefine `continuationPrompt`,
`truncationNotice`, `skillLoadFollowUpText`, `completionMessage`'s header, and
`Send.hs:499` in terms of it. Existing specs (`LoopSpec.hs:2631`,
`ContextTruncationSpec`, `SkillSpec`) must stay green — they pin the exact
text, so they are the regression guard that the constants did not change.

### WU-2 — `readConvIndexed` (F3)

Red: malformed line between two valid lines ⇒ surviving entries keep their true
absolute indices; empty range ⇒ `[]`; missing index ⇒ `Left`.
Also: corrupt index (`IndexCorrupt`) ⇒ `Left`, and a range whose end exceeds
the line count clamps rather than erroring — both mirror `readConvLines`
(`ConvIndex.hs:70-91`) so the new reader is not laxer than the old one.

### WU-3 — the engine (§5)

Red-first, one test per behaviour:

| Test | DoD |
|---|---|
| user text matches; assistant text does not, under `FilterUser` | 2 |
| tool-result text does not match under `FilterUser`, does under `FilterAny` | 2 |
| `"[subagent x completed] …"` does not match under `FilterUser` | 2 |
| continuation prompt does not match under `FilterUser` | 2 |
| idle-wake message (`InIdleWake`) does not match under `FilterUser`, does under `FilterAny` | 2 |
| a human message of exactly `"."` DOES match under `FilterUser` (the §3.4 regression) | 2 |
| three user occurrences ⇒ `shTotal == 3`, `length shHits == 3` | 4 |
| seven occurrences, `sqMaxSnippets = 3` ⇒ `shTotal == 7`, 3 hits | 4 |
| `hitIndex` for a known line equals its true line number | 3 |
| secret-op tool result ⇒ snippet is `<redacted:secret>` | 6 |
| query spanning a JSON escape matches (F2 regression) | — |

Property: `shTotal == length` of hits found by an independent naive whole-file
scan, for bounded random transcripts. This is the non-vacuous property — it
compares two implementations, not the engine to itself.

### WU-4 — filters (§6.2)

Table-driven: each of `repo`/`channel`/`agent`/`since`/`before`/`sessions`
narrows a fixed fixture set to the expected ids; `archived` three-way;
`include_children` false excludes a seeded child. Invalid date ⇒
`Left`/error result (DoD 5).

### WU-5 — opcode wiring, rendering, retirement (§4, §6)

Red: schema accepts the new fields; rendered block matches §6.3 exactly
(golden text, not `isInfixOf`); row cap honours `limit`; `orRecorded` contains
no snippet substring; lineage still excluded (DoD 7); `authorizeManage`
rejects an unknown `from` value.

Then delete the backend handle and update `BuildSessionRegistry` call sites.
DoD 8 (grammar unchanged) is guarded by the existing `RouteSpec`/`HelpSpec`
being untouched — no test is *added* for "we did not add a command"; instead the
diff contains no `Route.hs`/`Command/*` change, which review can verify.

### WU-6 — integration

End-to-end through `sessionManageOp`: seed two sessions, one matching only in
assistant text and one in user text; `from: user` returns only the second
(covers DoD 1+2 together at the opcode boundary).

---

## 8. Risks

| Risk | Mitigation |
|---|---|
| **Removing rg slows search on large stores.** Real cost | Batched 500-line windows; index-only reads. If it proves too slow, a `from: any`-only fast path could reintroduce rg *behind* the same engine — the engine's match semantics stay authoritative |
| **Retiring the handle is a wide edit** (Backends, TurnEngine, two ops, specs) | Compiler-driven; `-Werror` catches every missed call site. WU-5 is one commit |
| **Marker literals still drift** if a new injection is added without a constructor | `InjectionSpec` is exhaustive over a closed ADT; adding an injection requires adding a constructor, which the spec forces through `injectionMarker` |
| **`from: user` false positives** — a human typing `"[subagent …"` or `"[System: …"` at the start of a message | Accepted and narrow: the injected markers are machine-shaped prefixes a person does not type. `InIdleWake` no longer exact-matches `"."` (§3.4), so no ordinary input is swept up. The one residual case — a human deliberately reproducing an injected marker verbatim — is indistinguishable by design and costs a missed hit, never a leak |
| **RepeatDetect blocks the 4th identical search** | Distinct narrowing queries are distinct canonical keys, so iteration is unaffected. Add a test: four *distinct* searches in one session all dispatch (`RepeatDetect` uses `canonicalKey`, `RepeatDetect.hs:113`) |
| **Total scan work grows with store size** — every matching session's whole transcript is read | Not a regression: today's in-memory path already scans every session, and rg scans every file. Two mitigations make it no worse: (a) the metadata filters (§6.2 steps 1–2) run *before* any transcript is read, so `repo`/`date`/`channel` narrow the scan set for free; (b) `sessions: [...]` short-circuits enumeration entirely. A hard total-work cap is deliberately **not** added — it would make results depend on scan order, which is worse than slow |

---

## 9. Pre-existing problems, not fixed here

- Tool-call **arguments** reach web clients unredacted (noted in the `/last`
  requirements, still open).
- `allow_from` is parsed but not enforced on chat channels.
- Command rate limiting is absent for every command.

Nothing in this design worsens any of them. Search snippets gain redaction
(Constraint 1), which is a net improvement.

---

## 10. Files

| File | Change |
|---|---|
| `src/Seal/Agent/Injection.hs` | **new** — markers + classifier |
| `src/Seal/Agent/Loop.hs` | `continuationPrompt` derives from `Injection` |
| `src/Seal/Agent/ContextTruncation.hs` | `truncationNotice` derives from `Injection` |
| `src/Seal/ISA/Ops/Agent.hs` | `completionMessage` header derives from `Injection` |
| `src/Seal/Command/Skill.hs` | `skillLoadFollowUpText` derives from `Injection` |
| `src/Seal/Gateway/Send.hs` | idle-wake text uses `idleWakeText` |
| `src/Seal/Transcript/ConvIndex.hs` | **add** `readConvIndexed` |
| `src/Seal/Session/Search.hs` | **rewrite** as the engine; delete backends |
| `src/Seal/ISA/Ops/Session.hs` | schema, filters, rendering, redaction |
| `src/Seal/Core/Backends.hs` | drop `bSessionSearch` |
| `src/Seal/Core/TurnEngine.hs` | drop the backend argument at `:341,343,1633`; add `sessionManageOp` to the child registry |
| `test/Seal/Agent/InjectionSpec.hs` | **new** |
| `test/Seal/Session/SearchSpec.hs` | rewrite to the engine API; child-registry coverage |
| `test/Seal/Transcript/ConvIndexSpec.hs` | add `readConvIndexed` cases |
| `test/Seal/ISA/Ops/SessionSpec.hs` | filter + render + redaction cases |
| `seal-harness.cabal`, `test/Main.hs` | module wiring |

No change to `src/Seal/Routing/Route.hs`, `src/Seal/Command/*`, or the frontend
— that is DoD 8.
