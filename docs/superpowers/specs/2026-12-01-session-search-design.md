# Agent-usable session search — Design

**Requirements**: `docs/superpowers/requirements/2026-12-01-session-search-agent-usable-requirements.md` (approved 2026-12-01)
**Status**: rev 15 — **gate complete on 4 of 5 reviewers** (operator decision).
Round 4: **Security APPROVED**; CTO, Designer and PM returned NEEDS_REVISION
with 14 findings, all fixed in rev 15. **The Architect did not return** in
round 4 (it also timed out in round 1); its round-3 findings are all fixed and
recorded in §11. Rounds 1–3: all 5 returned NEEDS_REVISION; ~95 findings total,
every one triaged in §11.

**Rev 3 changed the plan in one material way**: rev 1/2 proposed deleting
`SessionSearchBackend`; the gate held that this contradicts the frozen
requirements ("the opcode keeps its existing backend selection"). Rev 3 **keeps
and widens the handle** (§4). Every other change is a defect fix within the
established scope.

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
| F4 | **The idle wake-up writes a synthetic `"."` user message with no origin** — indistinguishable from a person typing "." | `Send.hs:504` (`runSessionTurn … Nothing "."`) |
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
            | AuthorTool | AuthorThinking
  deriving stock (Eq, Show)
```

| Author | Meaning |
|---|---|
| `AuthorUser` | Text a human typed |
| `AuthorAssistant` | The assistant's own prose (`CbText` on an `Assistant` message) |
| `AuthorHarness` | A `User`-role message the harness injected |
| `AuthorTool` | A tool call or tool result block |
| `AuthorThinking` | A model reasoning block |

`from: user` ⇒ `AuthorUser` only. `from: assistant` ⇒ `AuthorAssistant` only.
`from: any` ⇒ all five — i.e. what search matches today. `any` is the default,
so it is a superset of current behaviour once description matching is restored
(§6.2 step 5).

Gate finding (rev 3): rev 1 had only three constructors while §5.3 emitted
tool hits under `from: any`, so every tool hit had to render `[user]` — the
agent would report tool output as the operator's own words. `AuthorTool` and
`AuthorThinking` are **unreachable by any `AuthorFilter`**: no `from` value
selects them, so `[tool]`/`[thinking]` appear only under `from: any`.

`AuthorHarness` is display-only (there is no `from: harness`).

Thinking and tool blocks are deliberately *not* `AuthorAssistant`: they are not
the assistant's words, and `from: assistant` reads as "what it told me".

Correction (Designer F-6): "`from: any` is a superset of current behaviour" is
false for tool-call arguments. The engine matches rendered block text, and
CbToolUse renders only `[tool call: <opname>]`, so arguments stop matching. The
rg tier greps raw JSONL today and does match them, so this is a silent narrowing
on rg-backed stores. It is the honest trade — arguments are not redacted (§5.3
covers results only) so matching them would reopen a leak — but the claim is now
scoped to the in-memory path, and the from property description says arguments
are not matched.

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
  , Author (..)              -- §3.1; Hit carries it (Architect finding 2)
  , MessageContext (..)      -- §3.3
  , classifyMessage          -- §3.3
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
`Send.hs:504` uses `idleWakeText` instead of a literal `"."`. Editing a prompt
then edits the recogniser, and they cannot drift.

`classifyInjected` matches on the marker. Four markers are fixed prefixes
(`InCompletion`'s is `"[subagent "` because the rest of its header is
variable); `InIdleWake`'s marker is the whole message. So `classifyInjected` is
prefix-match for `InContinuation`, `InTruncationNotice`, `InSkillFollowUp`,
`InCompletion`, and exact-equality for `InIdleWake` — where the marker is a
distinct string (§3.4), not `"."`.

### 3.3 The classifier

```haskell
-- | Per-block, which is what §3.3 mandates and what Hit's single hitAuthor
-- needs. CTO finding 3: a (Author, [Text]) pair yields ONE author per message,
-- so a message holding both human text and a tool block could not give each
-- block its own hitAuthor — round-1 finding 3 re-surfacing one layer down.
data MessageContext = MessageContext
  { mcFirstMessageHarness :: !Bool -- ^ the first message is model-authored
                                   --   (child goal, handoff goal, or cron
                                   --   prompt) — mirrors
                                   --   SearchQuery.sqFirstMessageHarness
  }

classifyMessage :: MessageContext -> Message -> [(Author, ContentBlock)]
```

MessageContext carries the flag §3.3's delegation exception needs, which rev 4
mentioned but never gave a home.
Classification is **per block**, not per message (gate finding: rev 1 was per
message, so a `User` message mixing human text with a tool block silently
dropped the human's words — the DoD 2 failure mode in reverse):

| Block | Author |
|---|---|
| `CbText t` where `isHarnessAuthored t` | `AuthorHarness` |
| `CbText t` (otherwise) | `AuthorUser` — an origin is *not* required; CLI turns have none (F5) |
| `CbToolUse` / `CbToolResult` | `AuthorTool` |
| `CbThinking` | `AuthorThinking` |
| `CbText` on an `Assistant` message | `AuthorAssistant` |

**Delegation goals are the exception (rev 3, BLOCKER).** `ChildTask.ctGoal`
(`Delegation.hs:326`) becomes the child's first user message
(`Worker.hs:404`), and it is chosen by the **parent model**, not a person. It is
a bare `CbText` with no marker, so the table above would classify it
`AuthorUser` and render `[user]` — the agent telling the operator "you asked
for this, in your own words" about its own delegation prompt.

BLOCKER (Security findings 4 and 5): "is a child transcript" is the WRONG
predicate. Two more model-authored first messages are created as TOP-LEVEL
sessions, so directory nesting cannot identify them:

- AGENT_START action=handoff: the parent model supplies `goal`, the session is
  created top-level (`smParent = Nothing`) with `smChannel = "agent"`
  (Agent.hs:930-946; Worker.hs:579-608), so it appears in `listSessions` and is
  NOT in the caller's lineage. A later search would report the parent model's
  wording as `[user]` — the identical defect round 1 called a blocker.
- CRON_MANAGE action=create: the model supplies `prompt`; the fire path runs it
  as turn text on a session with `smChannel = "cron"` (Cron.hs:60-61,93;
  Serve.hs:467), written as a User message with no origin.

So the exemption keys on the CREATING CHANNEL, not on directory nesting.
`sqFirstMessageHarness = True` when EITHER:

- this is a child transcript (the delegation case), OR
- `smChannel` ∈ {"agent", "cron"} — the handoff and cron cases, which are
  TOP-LEVEL sessions that `listSessions` enumerates.

Cron is classified **blanket-harness** (Security round-3 finding 72): `CronJob`
records no creator (`Cron/Types.hs:174-193`), so an operator-typed and a
model-created prompt cannot be told apart. The blanket rule is fail-safe (a
missed hit, never a leak) and is the stated rule — the earlier sentence
promising operator-typed cron prompts stay human text was unimplementable and
is deleted.

This honours DoD 2 rather than assuming a child exemption the requirements never granted.

Completeness: every User-role construction site, classified (gate finding:
rev 1 asserted DoD 2 without enumerating them, so "we covered them all" was
unfalsifiable):

Pinned target (Security round-3 finding 73): the flag applies to the **first
`User`-role message** of the transcript, not line 0 — otherwise a child whose
goal is not at index 0 fails open and renders `[user]`.

| Site | What it writes | Classified as |
|---|---|---|
| `Loop.hs:205` | the inbound text | `AuthorUser`, or `AuthorHarness` if it matches a marker |
| `Loop.hs:514` | continuation prompt | `AuthorHarness` (`InContinuation`) |
| `Loop.hs:591,614` | tool results | `AuthorTool`, never `AuthorUser` |
| `ContextTruncation.hs:162` | truncation notice | `AuthorHarness` (`InTruncationNotice`), request-only so unreachable here (F6) |
| `Transcript.hs:864` | completion notice | `AuthorHarness` (`InCompletion`) |
| `Worker.hs:404` via `Delegation.hs:326` | delegation goal | `AuthorHarness` (child first message, the exception above) |
| `Provider.hs:62` | a ping probe | never persisted to a transcript, so nothing to classify |

That table is the argument for DoD 2; `InjectionSpec` pins one row per marker.

### 3.4 F4 is in scope — and the marker must change, not just be named

**Capability note** (Security round-3 finding 71): adding `sessionManageOp` to
the child registry also makes `action=new` reachable by a sub-agent whose def
allow-lists SESSION_MANAGE, since `authorizeManage` returns `Right ()` for
`SessNew` (`Session.hs:577-586`). That is a real widening. Either register a
search-only narrowed opcode in the child registry (search/get/list, not `new`),
or state the grant deliberately — not silently, as rev 9 did.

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

## 4. Widening the backend handle (rev 3 — reversal of rev 1)

Rev 1 proposed *deleting* `SessionSearchBackend` and all three backends. The
gate rejected that, correctly: the frozen requirements say under Out of scope
*"Semantic/embedding search. The opcode **keeps its existing backend
selection**."* Deleting the selection removes a capability the baseline froze.
**Rev 3 keeps the handle and widens it** — which is also the smaller diff.

**Action.** `SessionSearchBackend` survives with a widened signature:

```haskell
data SessionSearchBackend = SessionSearchBackend
  { ssbSearch      :: SealPaths -> [SessionMeta] -> SearchQuery
                   -> IO (Either Text [(SessionId, SessionHits)])
    -- ^ Takes the candidate metas (already filtered by §6.2 steps 1-2) and
    -- returns hits PAIRED WITH their session id. Architect round-3 finding 1:
    -- a bare [SessionHits] drops the identity §6.3's row header needs, and the
    -- opcode cannot zip positionally because a prefilter may drop sessions.
  , ssbBackendName :: Text
  }
```

`resolveSessionSearchBackend` keeps its shape and three tiers. What changes is
what each tier is allowed to do:

| Tier | Rev 3 role |
|---|---|
| `inMemory` | the **reference implementation** — authoritative semantics |
| `ripgrep` | **candidate prefilter only**: `rg` narrows which sessions/lines are decoded; the engine then classifies, redacts and counts. ASCII-only queries (F-rg) |
| `engram` | unchanged — still delegates to in-memory (F1); no semantic claim is made |

The engine (§5) is the single owner of *match semantics*. Candidate generation
can only **over-collect**, never decide. That is the property F2 demanded, and
it holds with the handle retained.

**F-rg (new finding).** `rg` greps raw bytes, so a non-ASCII query matches its
`\uXXXX` escape form in the file but not the raw bytes — the same divergence as
F2. A prefilter is therefore used **only when the query is ASCII**; otherwise
the tier falls through to `inMemory`. Rev 1's §8 mitigation silently assumed
rg-as-prefilter was universally safe; it is not.

**Call sites, verified** (`bSessionSearch` has no others):

| Site | Path | Change |
|---|---|---|
| `Backends.hs:50` | field declaration | type widens |
| `Backends.hs:97,102` | construction | unchanged |
| `TurnEngine.hs:341,343` | top-level registry | widened handle |
| `TurnEngine.hs:1633` | **sub-agent child** registry | unchanged |
| `Session.hs:594,736` | two opcode signatures | widened handle |
| `SessionSpec.hs`, `SearchSpec.hs` | fixtures | mechanical |

`TurnEngine.hs:1633` still matters: the child registry registers
`sessionSearchOp` but **not** `sessionManageOp`. So today a delegated
sub-agent has only the legacy shim — `query` and `archived`, no filters, no
author, no hit indices. A chat request handled inside a sub-agent would get
none of this feature.
 
Correction (PM round 2, verified): that last sentence is false. Chat turns run
through `buildSessionRegistry`, which already registers both ops
(`TurnEngine.hs:339-340`). The real motive for touching the child registry is
de-drift — keeping one search implementation across both registries — not a
broken chat path.

**Correction.** `sessionSearchOp` becomes a thin delegation to the same
`handleSearch` the consolidated opcode uses (it already delegates for `get`),
and the child registry gains `sessionManageOp`. One implementation, no path
that can drift. This is DoD 1/5 coverage, not new scope.

**Cost, stated plainly**: the reference implementation decodes each candidate
session's lines and runs `ensureIndex` per candidate, so a store-wide search is
slower than pure `rg -l`. The ASCII prefilter recovers most of it for the common
case. §7 adds a benchmark so this is measured rather than asserted — the gate
correctly flagged that rev 1 called it a "real cost" without a number.

`Seal.Session.Search` keeps `SessionMeta`-level filtering and rendering out —
those live in the opcode (§6) — so the engine has no knowledge of `Value` or
`OpResult`.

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
  , searchTranscriptDir
  ) where

data AuthorFilter = FilterUser | FilterAssistant | FilterAny
  deriving stock (Eq, Show)

data SearchQuery = SearchQuery
  { sqText             :: !Text          -- ^ stripped; non-empty; <= 500 chars
  , sqAuthor           :: !AuthorFilter
  , sqMaxSnippets      :: !Int           -- ^ default 3 (Decision 3 — NOT tunable)
  , sqSnippetWidth     :: !Int           -- ^ default 120
  , sqDescription      :: !(Maybe Text)  -- ^ the session description; the ENGINE
                                         --   decides whether it matches (FilterAny
                                         --   only), not the opcode (PM finding 5)
  , sqFirstMessageHarness :: !Bool       -- ^ True when this transcript's first
                                         --   message was authored by a MODEL:
                                         --   child delegation goal, handoff goal,
                                         --   or cron prompt (§3.3; Security f4/f5)
  } deriving stock (Eq, Show)

defaultSearchQuery :: Text -> SearchQuery
defaultSearchQuery t = SearchQuery
  { sqText = t, sqAuthor = FilterAny, sqMaxSnippets = 3
  , sqSnippetWidth = 120, sqDescription = Nothing
  , sqFirstMessageHarness = False }

data Hit = Hit
  { hitIndex   :: !Int      -- ^ global conversation.jsonl line index
  , hitAuthor  :: !Author   -- ^ see §3.1; AuthorTool for tool blocks
  , hitSnippet :: !Text     -- ^ redacted, width-bounded, single line
  } deriving stock (Eq, Show)

data SessionHits = SessionHits
  { shHits  :: ![Hit]       -- ^ at most sqMaxSnippets, transcript order
  , shTotal :: !Int         -- ^ TRUE total hit count (unit: one per matching
                            --   block, at most one per message index)
  , shDescOnly :: !Bool     -- ^ True when the only match was the description
  , shUnreadable :: !Bool   -- ^ transcript could not be read (Designer F-9), so
                            --   the footer can say so rather than letting the
                            --   caller report "no match" as fact
  , shOtherAuthor :: !Int   -- ^ HITS in this session that matched the query but
                            --   the author filter rejected. Unit: hits, like
                            --   shTotal. The opcode aggregates these into a
                            --   SESSION count for §6.3's hint — see §6.2 step 5
                            --   (CTO F3: the field is hits, the string says
                            --   "session(s)"; both units are now named).
  } deriving stock (Eq, Show)

-- | Directory-based, not session-id-based (gate finding: child transcripts
-- live at sessions/<parent>/agents/<child>/, unreachable from a bare
-- SessionId). The opcode resolves the dir — mirroring sessionReadDir
-- (Session.hs:190-198).
searchTranscriptDir :: SearchQuery -> FilePath -> IO (Either Text SessionHits)
```

Three gate-driven changes from rev 1, each removing a defect rather than
adding surface:

1. **`Author` lives in `Seal.Agent.Injection`**, not here — it is derived from
   the same marker knowledge (§3.2). Re-exported for convenience. Rev 1
   exported it from neither module, so `Hit` could not have compiled.
2. **`Either Text`, matching `readConvLinesRaw`'s sibling**, not
   `ConvIndexError` — which cannot express "file not found" or "offset out of
   bounds" (the failures §5.2 documents). Repo rule: default to `Either Text`.
3. **`shDescOnly`** makes a description-only match (DoD 9) representable
   without inventing a fake `hitIndex`.

### 5.2 Index-preserving batched read (F3)

The existing `readConvLines` cannot report a hit's true line index because it
drops undecodable lines. Add to `Seal.Transcript.ConvIndex`:

```haskell
-- | Read lines [start, end) as (absolute line index, decoded value).
-- Index alignment is preserved: an undecodable line is omitted, but the
-- indices of the lines that survive are their true conversation.jsonl
-- positions. Batched: memory is bounded by (end - start) lines.
readConvIndexed :: FilePath -> FilePath -> Int -> Int
                -> IO (Either Text [(Int, A.Value)])
```

Implementation mirrors `readConvLinesRaw` (`ConvIndex.hs:99-127`), pairing each
line with `start + i` *before* the `mapMaybe` decode. The index path is the only
path: `ensureIndex` is called first (`Search.hs:119` already does), so a large
store is read in 500-line windows and never fully resident.

Decode boundary: the `Value` is decoded once into `Message` at the engine
boundary — `A.fromJSON` on the paired `Value`. An undecodable line yields no
hit but does not shift its neighbours' indices.

Returns `Either Text`, matching its sibling `readConvLinesRaw`
(`ConvIndex.hs:99`) rather than `ConvIndexError`: the ADT's three constructors
cannot express "conversation.jsonl not found" or "index offset out of bounds",
which are the failures this reader actually documents.

Index pairing must happen before BOTH the empty-line filter and the decode.
`readConvLinesRaw` first drops blank lines with `filter (not . BS.null)`
(`ConvIndex.hs:124`); pairing after that filter still shifts every later index
by one. The hazard is a torn tail or short read, not "legal blank lines" —
`Conv.hs:48-52` documents that a well-formed conversation file never has
interior empty lines (Architect finding 10). The pairing rule is still right and
cheap; WU-2 adds the torn-tail case to its red tests.

Batching bound: `searchBatchSize = 500`, matching the existing convention
(`Search.hs:128`).

### 5.3 The scan — redact BEFORE matching

Security correction (rev 3, BLOCKER). Rev 1 ordered the scan as
match, then redact, then emit. That keeps the secret out of a snippet but
leaves a membership oracle: matching ran on raw text, so `hits: 1` versus
`hits: 0` answers "does this secret contain AKIA...?" one bit per query, and
~40 probes recover a token. Distinct queries each get a fresh repeat-detection
key (`canonicalKey` hashes the full input, `RepeatDetect.hs:114-117`), so
nothing blocks the sweep, and every probe is durably recorded in
`entries.jsonl` (`Dispatch.hs:234`). `get` has no such oracle because it is not
query-driven.

Redaction must therefore happen BEFORE matching, so a secret-bearing result
contributes zero hits rather than a redacted one.

`searchTranscriptDir` folds over windows, carrying a secret-tool-call accumulator:

```haskell
go :: Int -> Set ToolCallId -> [Hit] -> Int -> SessionHits
```

Scope note (operator decision, round 3). That a `SECRET_MANAGE put` secret sits
unredacted on disk is a PRE-EXISTING transcript-hygiene bug: `redactMessages`
redacts results only (`redactBlock _ other = other`, `Transcript.hs:770`),
while `put` takes the secret as its `value` argument (`Secret.hs:141-146`,
`178-183`) which `Loop.hs` persists in `cbInput`. It is **filed separately and
is not this feature's work**.

   **REGRESSION FIX (Architect round-3 finding 2): the accumulator is a bare
   `Set ToolCallId` again.** Rev 10 raised it to a `Map ToolCallId OpName` to
   render `<opname>:` in a snippet table — but rev 11's Security-69 resolution
   deleted that table and pinned snippets to `renderBlock`, which emits
   `[tool result] <text>` and never the opcode name. The map now has no
   consumer, so the `Set` suffices; step 1's "since the snippet renders
   `<opname>`" clause cited a rule that no longer exists.

   (Superseded note, kept for the history:) **The map records EVERY tool-use id**, not only secret ones (CTO round-3
   finding 2). Redaction *keys* on `op ∈ secretOpcodes`, but the snippet table
   renders `<opname>: <text>` for every `CbToolResult`, so a non-secret result
   needs its name in the map too. Recording all ids is also strictly safer: a
   future secret opcode needs no change to the accumulator's shape.

   **One function, both uses** (Security round-3 finding 69, BLOCKER). Rev 10
   said the match unit was "exactly what get renders" while the snippet table
   specified <opname>: <text> for a tool result — but renderBlock emits
   "[tool result] " / "[tool error] " / a bare label (Session.hs:999-1001). Two
   different strings meant an implementer could not tell what to match, and the
   <opname>: reading discloses an opcode name at a position get never renders
   one — violating the operator's in-scope criterion verbatim.

   Resolution: renderBlock is the single source for BOTH matching and snippet
   text. There is no separate snippet table. A hit's snippet is
   renderBlock block, width-bounded, and a WU-3 test asserts
   snippetText b == renderBlock b for all four constructors, including the
   empty-content and [tool error] cases.

   **Ownership inverted so there is no import cycle** (CTO round-4 F1).
   `renderBlock` is private in `Seal.ISA.Ops.Session`, which ALREADY imports
   `Seal.Session.Search` (`Session.hs:56`) — so the engine cannot import it
   back. Therefore `Seal.Session.Search` owns and exports
   `snippetText :: ContentBlock -> Text`, and `Session.hs` defines
   `renderBlock = snippetText`: one line, no cycle, no new module, and `get`
   and search stay byte-identical.
What IS this feature's business: search must not become a NEW oracle over that
already-present data. So the match unit is pinned to what `get` renders —
exactly the disclosure `get` already makes, no wider.

Therefore: **the match unit is exactly the text `get` renders** — `renderBlock`
(Session.hs:997-1004). `CbToolUse` matches on `<opname>` only; `cbInput` is
NEVER a match surface. Without this, `from: any` searching a guessed secret
returns `hits: 1` and the oracle round 1 closed via results reopens via
arguments. Pinned by a WU-3 test: a `SECRET_MANAGE put value=<fake>` fixture,
query == the fake value => `shTotal == 0`, no row.

Per message, in this order (steps 1-2 are the correction above):

1. Seed first: add this message's `CbToolUse` ids whose `cbName ∈ secretOpcodes`
   (`Registry.hs:99-100`) to the accumulator, exactly as
   `redactWindowedRead` does (`Session.hs:310`). Seeding must precede redaction
   within the same message, since a message may carry a tool-use and its result
   together; redacting first would miss that case.
2. Then redact: replace every `CbToolResult` whose id is in the accumulator
   with the existing `<redacted:secret>` placeholder (`Transcript.hs:774`),
   reused rather than re-invented.
3. Match against the redacted content only. A secret's bytes are never
   consulted, which is what closes the oracle.
4. Emit hits whose `Author` matches the filter, and count **only those** into
   `shTotal` — including matches beyond `sqMaxSnippets`, but excluding hits the
   filter rejected. (PM finding 3: "count everything" read literally would let a
   `from: user` search report `hits: N` with zero rendered rows.)

   Pinned by a test: a session matching only in tool results, searched with
   `from: user`, yields `hits: 0`, no rows, and is dropped entirely.

The accumulator is threaded through the batch fold, so a tool-use in batch N
redacts its result in batch N+1.

Security finding 2: step 1 must seed the UNION of this message's ids with the
prior accumulator BEFORE step 2 redacts this message. Rev 6 seeded after
redacting, so a secret tool-use and its result in the SAME message escaped
redaction entirely. `redactMessages` gets this right — it builds its id set from
the whole conversation first (Transcript.hs:746-749) — and the fold must match
that semantics, not merely approximate it.

Matching: case-insensitive substring via `T.toCaseFold` (`Search.hs:85`). One
helper, one definition — F2's divergence cannot recur, and any prefilter may
only over-collect.

Hit unit: one matching content block, at most one per message index (the
earlier block wins). This makes `hits: 3` beside three `#N` lines coherent.

Snippet text is renderBlock block — the same function used for matching, no
separate table (Security round-3 finding 69). By constructor, renderBlock emits
(Session.hs:995-1001):

| Block | renderBlock output |
|---|---|
| CbText t | t |
| CbThinking t | [thinking] + t |
| CbToolUse{cbName} | [tool call: <opname>] — cbInput never referenced, so arguments are structurally excluded |
| CbToolResult{...} | [tool result] / [tool error] + content, or the bare label when empty |

The secret-op set is the module-level `Registry.secretOpcodes`
(`Registry.hs:99-100`), imported directly — not threaded through
`SearchQuery`. `Seal.ISA.Ops.Session` already imports it that way for `get`
(`Session.hs:52`); threading it would have been an inconsistency, and it is not
caller-tunable state.

---

## 6. The opcode

### 6.1 Schema additions

Legacy-shim mapping, stated (Architect finding 1, BLOCKER): handleSearch is
shared with the legacy SESSION_SEARCH opcode (Session.hs:757), whose only
non-query property is the boolean archived (Session.hs:748-751). If the rewrite
read only a new key, SESSION_SEARCH archived=true would silently search ACTIVE
sessions — an inversion of an existing opcode. So handleSearch maps archived:
true to the archived scope when the new shape is absent, and WU-5 carries a red
test that the legacy shim still finds archived sessions.

`sessionManageOp`'s `toInSchema` gains:

| Field | Type | Default | Rule |
|---|---|---|---|
| `from` | `user\|assistant\|any` | `any` | enum; **unknown rejects at authorize time** |
| `sessions` | array of string | absent | each must parse via `mkSessionId`; `[]` ⇒ no results |
| `repo` | string | absent | case-insensitive infix on `smRepoUrl` |
| `channel` | string | absent | exact, case-insensitive on `smChannel`; accepts any value — `new` defaults it to `api`, which must stay reachable |
| `agent` | string | absent | matches `bareAgentDefIdText` (bare or repo-qualified, `Def/Types.hs:63`) |
| `since` | string `YYYY-MM-DD` | absent | UTC: `smLastActive >= start of that day` |
| `before` | string `YYYY-MM-DD` | absent | UTC: `smLastActive < start of next day` |
| `archived` | `active\|archived\|both` (string) **or** boolean (legacy) | `active` | **frozen name kept**; see below |
| `include_children` | boolean | `false` | **behaviour change** |
| `limit` | integer | 20 | max result **sessions** (row = header + up to 3 snippets); clamped `[1,50]` |

Four gate-driven corrections, each removing a defect:

1. **`from` rejects unknown.** Rev 1 said "unknown → any" here and "rejects" in
   WU-5 — contradictory. Reject wins: a model passing `from: "human"` would
   otherwise receive assistant and harness text under a filter it believes is
   human-only, which is the Constraint 3 failure mode exactly.
2. **`archived` keeps its frozen name and accepts either shape.** Rev 3 renamed
   it to `archived_scope`; the PM correctly called that a scope change — the
   requirements pin the name and the three values, and shipping a different
   option name than the operator approved is what the frozen baseline forbids.
   So the property accepts a string (`active|archived|both`) or the legacy
   boolean; `handleList` keeps reading the boolean (`Session.hs:361`)
   unchanged, and only the search action interprets either shape. Honours the
   requirements and the legacy caller at once, at the cost of a wider schema.
**`limit` is an intentional re-reading, flagged for the operator** (Architect
round-2 finding 11): the option table says "max result **rows** (default 20,
max 50)" while the worked example says "84 sessions match… the 20 most recent".
Each row now renders a header plus up to 3 snippets, so "row" and "session" are
no longer synonyms. The design follows the **example**, and this note records
the divergence rather than resolving it silently.

**`channel` does not enumerate — recorded for the operator** (PM round-3
finding 6): the frozen table lists `cli|web|telegram|signal`, but the field
accepts any value, because `new` defaults `smChannel` to `api`, delegation and
handoff use `agent`, and cron uses `cron`. An enum would make those sessions
permanently unreachable. Treated consistently with the `limit` note above.

4. **One invalid-input policy, stated once**: `limit` clamps; `from`, dates and
   `sessions` ids reject at authorize time.

`query` stays required and non-empty, and gains a **500-character cap** in
`authorizeSearch` (a multi-MB query makes each `toCaseFold`/`isInfixOf`
superlinear per block).

### 6.2 Scope resolution

1. Enumerate metas: `listSessions` / `listArchivedSessions` / both, per
   the `archived` value (string shape; the search action's reading of it).
2. Apply `repo`, `channel`, `agent`, `since`, `before`, `sessions` as a pure
   `SessionMeta -> Bool` filter. A malformed date is an authorize-time error,
   not a silent no-match.

Date parsing: `parseTimeM True defaultTimeLocale "%Y-%m-%d"` into a `Day`.
**No `src/` precedent exists** (the sites rev 9 cited parse full ISO datetimes
into `UTCTime`, not date-only `Day`s — Architect round-3 finding 3), so this
choice stands on the requirement text ("on/after", "on/before") alone.
**UTC day boundaries** —
the rendered `last active:` timestamps are UTC (`Session.hs:824-825`), so UTC is
the only choice that lets the agent check a date against the timestamps it is
reading. Rev 1 said "local zone", silently off by hours against its own output.

`sessions` narrows only, never widens: applied within the already-enumerated
set, so it cannot reach what the other filters excluded.

Two interactions pinned (both would otherwise silently return nothing): an
archived session named in `sessions` is invisible unless `archived`
includes archived; a child id named in `sessions` is invisible unless
`include_children` is set.

3. Subtract the lineage (`lineage` argument, already threaded) — unchanged.
4. Child sessions are enumerated only when `include_children` is true, and they
   are additionally lineage-filtered. Their dir comes from
   `resolveChildSessionPath` / `agentSessionDir` (`Paths.hs:351-361`), and their
   row keeps `[child of <parent>]` (`Session.hs:843-844`) — rev 1 dropped it,
   making child rows indistinguishable from top-level ones.
   Set `sqFirstMessageHarness = True` (§5.1) when EITHER this is a child
   transcript OR `smChannel` ∈ {"agent", "cron"} — the delegation, handoff and
   cron cases all have a model-authored first message, and handoff/cron
**Every filter gets an agent-facing property description** (Designer round-4
F3 — six had none, and `since`/`before` reject at authorize time so a guessed
ISO datetime is an unrecoverable error):

- `since`/`before`: `YYYY-MM-DD` only, UTC day boundaries
- `sessions`: array of exact session ids; narrows only, never widens
- `repo`: case-insensitive SUBSTRING on the repo URL (not a glob)
- `channel`: exact, case-insensitive; open set (`cli|web|telegram|signal|api|agent|cron`)
- `agent`: bare or repo-qualified agent def id

   sessions are TOP-LEVEL so directory nesting cannot identify them
   (PM round-3 finding 1: rev 8 stated this in §3.3 but plumbed only the child
   case, so a handoff goal would still render `[user]`).
5. Call `searchTranscriptDir` with `sqDescription` populated. The **engine**
   matches the description only under `FilterAny` (Decision 2) and sets
   `shDescOnly`; drop sessions where `shTotal == 0` and `shDescOnly == False`.

   A session retained only by `shOtherAuthor > 0` is NOT a result row: it
   contributes one to the cross-filter hint count (§6.3) and nothing else — no
   header, no snippets — and it must survive this drop to do so. Without that
   carve-out the hint's `<n>` is computed from sessions already discarded
   (CTO F2 and PM finding 77 converge here).

   Single owner, stated plainly (Architect finding 6: §5.1 and §6.2 both
   claimed this, implying different `shTotal` values): the ENGINE owns it. The
   opcode only passes `sqDescription` through and never compares it. `shTotal`
   counts message hits only, so a desc-only row is `shTotal == 0` with
   `shDescOnly == True` — never a fabricated hit.
   Rev 1 had no description path at all, which silently broke DoD 9.

   Ownership matters (PM finding 5): §4 makes the engine the single owner of
   match semantics, so the comparison must not live in the opcode. Splitting the
   `toCaseFold`/`isInfixOf` rule across two modules is the divergence class §4
   exists to prevent.

   Child metadata limits, stated (Architect finding 7): child metas set
   smAgent = Nothing and smDescription = Nothing (Worker.hs:462-472), so the
   agent filter and description matching can never match a child. Child rows are
   therefore EXEMPT from both, stated rather than silently impossible. And
   listChildSessions ignores archived state (Store.hs:206-227), so a child
   inherits its parent's archived state rather than carrying its own marker.
6. Sort by `smLastActive` descending; total = count after step 5.

### 6.3 Rendering

```
<sid> | <provider>/<model> | <desc> | last active: <YYYY-MM-DD HH:MM>
  hits: <shTotal>
  #<hitIndex> [<author>] <snippet>
  …
```

Row cap: `limit` sessions (default 20, max 50); `searchResultCap` is replaced.
Footer when cut: `(showing N of M sessions — narrow by repo, date, or author)`.
Per-session snippets are fixed at 3 (Decision 3) and are **not** caller-tunable.

**Every row header is clamped and collapsed.** `smDescription` is unbounded and
model-settable (`handleNew` writes it verbatim, `Session.hs:335-347`), so an
unclamped description can forge `hits:`/`#N [user]` lines in a later search's
output, and blow the reply budget. Reuse `capHeader` (`Session.hs:525,932`)
with a search-specific budget, and collapse with `T.unwords . T.words` first.
`get` already does exactly this (`getRenderHeaderBytes`); rev 1 omitted it.

**Precedence, stated** (Designer R3-D4): state 1 (`from: user` miss) wins when
`from = user`; state 2 applies otherwise. They can otherwise both be true.

**Total reply budget**: `searchRenderBudgetBytes = 12288` (12 KiB), enforced
across rows, footer `[output truncated — narrow the search]` when hit.

Rev 3 claimed 32 KiB was "one or two chat chunks"; that arithmetic was wrong
(PM finding 4). The limits are `defaultTelegramChunkLimit = 3900`
(`Telegram/Config.hs:100`) and `defaultSignalChunkLimit = 4000`
(`Signal/Config.hs:88`), so 32 KiB is roughly nine chunks — larger than the
~28 KB rev 1 was itself faulted for. 12 KiB is about three chunks on both
platforms, which is the actual intent. The number is now derived from those
limits rather than asserted.

**Author tags** — a truthful signal about what actually matched:

| Tag | Meaning |
|---|---|
| `[user]` | `AuthorUser` — human-typed |
| `[assistant]` | `AuthorAssistant` — the assistant's prose |
| `[tool]` | tool call or tool result (reachable only under `from: any`) |
| `[thinking]` | reasoning block (only under `from: any`) |
| `[harness]` | harness-injected notice (only under `from: any`) |

Rev 1 had only three tags, so a tool hit had to be rendered `[user]` — telling
the agent "you said this" about tool output.

**Description-only rows** (DoD 9) render without an index, since there is none:

```
<sid> | <provider>/<model> | <desc> | last active: <when>
  description matched (not a message hit)
```
The description appears once, in the clamped header (Designer R3-D5; rev 13
printed it twice).

Designer F-4: rev 4's `#— [description] <desc>` was index-*shaped* but not
actionable — a model may copy `—` into `around_index` and get a parse error —
printed `<desc>` twice, invented a sixth tag absent from the tag table, and put
`hits: 0` beside a returned row. No index-shaped token is now emitted.

DoD 3's "every row carries an index" is scoped to *message* hits; a description
is metadata with no message position.

**Empty states are distinguishable** (gate finding: rev 1 rendered four
different causes identically, so the agent retried the same call — and
`RepeatDetect` then blocked the 4th with "no new information expected"):

| Cause | Rendered |
|---|---|
| query matched nothing, `from: user` | `No sessions match "<query>" in your own messages.` (verbatim from the requirements) |
| query matched nothing, other filters | `(no sessions found for "<query>" — <filter echo>)` |
| `sessions: []` | `(sessions: [] selected no sessions)` |
| filters excluded everything | `(0 of <total> sessions survived filters — <filter echo>)` |
| lineage excluded a match (F-1) | `(a matching session was not searched — a session cannot search its own lineage)` |
| `from: user` missed but other authors matched (F-5) | `No sessions match "<q>" in your own messages. (<n> session(s) match assistant/tool/harness text — retry with from: any.)` |
| a transcript could not be read (F-9) | footer `(<n> session(s) could not be read — index corrupt)` |

The filter echo lists only the filters actually applied, so the agent can see
*why* nothing came back and adjust rather than repeat.

The lineage row matters most (Designer F-1). Without it, a query whose only
match is the caller's own session renders `No sessions match` — a falsehood the
agent then repeats — and DoD 7's worked example becomes unreachable. It carries
**no count** (Designer R3-D2): §6.2 step 3 excludes lineage from the metadata
set before any transcript is read, so a step-3 session was never searched and
"n matching" is unknowable without a second scan. Dropping the number keeps the
state implementable and still distinguishes "excluded" from "nothing matched".

The from:user cross-filter hint (F-5) makes the requirements' second example
reproducible: the agent's "(There are sessions whose harness notices mention
it)" needs a second from:any call it would otherwise have to invent.

Empty states 2/5 needed a discriminator (F-7): both leave zero candidates, so a
pre-filter count is required. "Named session not found" is deleted — section
6.2 step 2 makes sessions narrow within the enumerated set, so it cannot fire.
Filter echo format, pinned (Designer F-8: "lists only the filters applied" left
format, ordering and default-handling unset, so the golden test was unwritable):
k=v pairs joined by ", ", fixed order (from, repo, channel, agent, since,
before, archived, sessions, include_children), unquoted values, defaults omitted
(from: any, archived: active, include_children: false never appear), at most 4
pairs then "+n more". The 500-character query cap is stated in the query
property description, so a model can avoid a rejection it was never told about.
The echo key must be the real schema property `include_children` — rev 13 wrote
`children`, which a model would copy back and have rejected (Designer R3-D3).

### 6.4 `orRecorded`

Secret-free by construction (`Session.hs:9-12`): `query`, `from`, the filter
echo, `match_count`, `match_total`, `session_ids`. No snippets, no index
content (indices are integers and not secret; snippets are transcript content
and belong in `orParts` only).

`match_count`/`match_total` keep today's names and meaning (shown vs true
total); rev 1 renamed `match_count` to `session_count` silently, which is an
undocumented change to recorded metadata. `orRecorded` is not model-visible, so
anything the agent needs for its next argument must be in `orParts`, not here.

### 6.5 The `toDesc` rewrite (gate finding: rev 1 left it unspecified)

For an agent-only interface, `toDesc` **is** the UX. The current text ends
"Search renders at most 20 result rows", which becomes false. It must state, at
minimum:

- `from: user` = text a human typed, excluding assistant prose, tool calls and
  results, thinking, and harness-injected notices — use it when the person asks
  what *they* said;
- `include_children` defaults false and covers sub-agent transcripts;
- `archived` is `active|archived|both`;
- `limit` defaults 20 and caps at 50, counting sessions.

**The literal string, so it cannot dangle** (Designer F-2: rev 4 said "specified
in WU-5" while WU-5 specified nothing). WU-5 ships this verbatim and golden-tests
it:

> Search sessions. Use action to select: new, list, search, get. For search:
> from=user means text a HUMAN TYPED — it excludes assistant prose, tool
> calls/results, thinking, and harness-injected notices. Use from=user when the
> person asks what they said; use from=any (default) to search everything. Each
> result row carries #N, a message index — pass it as get around_index=N to read
> the surrounding context. Search never returns this session's lineage (itself
> or ancestors). If from=user returns nothing but the reply says other authors
> matched, retry with from=any. limit defaults to 20 sessions (max 50); query is
> capped at 500 characters. include_children defaults false; archived is
> active|archived|both.

Four clauses are load-bearing and were missing from rev 4's bullets: the
#N to get around_index round trip (DoD 3's whole point), the from-retry rule,
the retained lineage clause, and the query cap.

`archived` and `limit` must each carry BOTH actions' meanings, because one flat
properties bag serves all four actions (Designer F-3, F-10):

- `archived`: `(list/search) list: boolean, true = archived sessions. search:
  active|archived|both, default active; boolean true maps to archived, false to
  active, matching today's behaviour.`
- `limit`: `(get: max messages, default 50, max 200; search: max sessions,
  default 20, max 50, clamped).`

---

## 7. TDD plan → DoD mapping

Each work unit is red-first. DoD items from the requirements are the
acceptance criteria.

### WU-1 — `Seal.Agent.Injection` (F8)

Red: `InjectionSpec` — round-trip `injectionMarker`/`classifyInjected` for all
five constructors; `isHarnessAuthored` true for each marker, false for ordinary
prose including a message that merely *contains* `"[System:"` mid-string.
QuickCheck: `classifyInjected (injectionMarker i) == Just i` for every `i`.

**The regression guard must be a literal, written red first (gate finding:
rev 1's claimed guard was imaginary).** `ContextTruncationSpec:78,86` asserts
`truncationNotice \`T.isInfixOf\` t` against the *imported constant*, so it
passes whatever the constant becomes — it guards nothing. `LoopSpec:2626-2632`
asserts `erMeta internal=true`, not prompt text. Only `SkillSpec:176` pins a
real literal.

So WU-1's first failing test asserts each of the five marker literals
**verbatim**, before the constants are redefined; then `ContextTruncationSpec`
is changed to assert the literal. Without this a refactor could silently
rewrite model-facing prompt text under a green suite.

Then: define the module; redefine `continuationPrompt`,
`truncationNotice`, `skillLoadFollowUpText`, `completionMessage`'s header, and
`Send.hs:504` in terms of it.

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
| one message with two matching blocks ⇒ **one** hit (hit-unit rule) | 4 |
| `hitIndex` for a known line equals its true line number | 3 |
| secret-op tool result ⇒ snippet is `<redacted:secret>` | 6 |
| **query matching only secret-result bytes ⇒ `shTotal == 0`, no row** | 6 |
| **prefix sweep: no single-char extension changes `shTotal`** | 6 |
| tool-call **arguments never appear** in any snippet | 6 |
| child transcript's first message does not match under `FilterUser` | 2 |
| description-only match: absent under `FilterUser`, present under `FilterAny` | 9 |
| query spanning a JSON escape matches (matcher semantics) | — |
| benchmark: p95 < 2s over 200 seeded sessions / ~50 MB (§8) | — |
| child whose ancestor is the caller ⇒ excluded (DoD 7 child-ancestor case) | 7 |

The three bold rows are the secret-oracle defence (§5.3). Rev 1's redaction
test passed while the oracle survived, because it only checked that the snippet
was redacted — never that a secret's bytes contribute **zero** hits.

Property test, specified precisely (gate finding: rev 1's could pass
vacuously):

- the generator produces **more than `searchBatchSize` lines**, so the window
  seam is exercised; **at least one malformed line**; **at least one
  multi-block message**;
- "hit" is the §5.3 unit on both sides, so the comparison is meaningful;
- the property runs under **each** `AuthorFilter`, so the classifier is covered
  by the strongest test, not only by examples;
- it covers the scan/window/redaction fold explicitly, with classification
  covered by WU-1's table tests.
- **the generator includes a secret-op CbToolUse in batch N whose CbToolResult
  lands in batch N+1, and whose bytes the query matches** — the exact case
  §5.3's cross-batch accumulator exists for, and the one rev 4 omitted.

The law, named (CTO finding 4: rev 4 said "both sides" without saying what they
were, so any implementation satisfied whatever property got written):

    searchTranscriptDir q dir  ==  referenceSearch q messages

`referenceSearch` is a second, deliberately simple implementation in `test/` —
whole-file read, no windows, no batching, no short-circuit, applying the same
documented rules. It is NOT the engine. Without a named reference oracle the
property is satisfiable by any implementation at all.

### WU-4 — filters (§6.2)

Table-driven: each of `repo`/`channel`/`agent`/`since`/`before`/`sessions`
narrows a fixed fixture set to the expected ids; `archived` three-way.
**Schema parsing and `authorizeManage` validation live HERE, not in WU-5**
(CTO finding 1: rev 4 said they moved but WU-5's body still claimed them, so
WU-4's tests could not go through `sessionManageOp … Value` and an implementer
could not start red). That means: the new schema fields, the `from` enum
rejection, the date parse, and the `sessions` id parse all land in this WU.

The filter itself is exported pure so WU-4 can test it directly rather than
only through the opcode:

```haskell
data SearchFilters = SearchFilters
  { sfFrom            :: !AuthorFilter
  , sfSessions        :: ![SessionId]
  , sfRepo            :: !(Maybe Text)
  , sfChannel         :: !(Maybe Text)
  , sfAgent           :: !(Maybe Text)
  , sfSince           :: !(Maybe UTCTime)
  , sfBefore          :: !(Maybe UTCTime)
  , sfArchived        :: !ArchivedScope
  , sfIncludeChildren :: !Bool
  } deriving stock (Eq, Show)

matchesFilters :: [SessionId] -> SearchFilters -> SessionMeta -> Bool
```
Also includes
`authorizeManage` validation for this WU's fields (schema parsing lives here,
not in WU-5 — see the dependency note below), and every invalid-input case:
bad date, unknown `from`, malformed `sessions` id ⇒ error result, not silent
no-match (DoD 5).

`include_children` is tested **both ways**: `false` excludes a seeded child,
and `true` returns it as a locatable row carrying `[child of <parent>]`. Rev 1
tested only the negative, which would pass even if the positive path were
unimplementable — as it was.

### WU-5 — opcode wiring, rendering, handle widening (§4, §6)

Red: rendered block matches §6.3 exactly (golden text, not `isInfixOf`); row
cap honours `limit`; `orRecorded` contains no snippet substring; lineage still
excluded (DoD 7). Schema and `authorizeManage` validation belong to WU-4, not
here (CTO finding 1).

Then widen the backend handle (§4), update its call sites, make
`sessionSearchOp` delegate to the same `handleSearch` the consolidated opcode
uses, and add `sessionManageOp` to the child registry (`TurnEngine.hs:1633`).
Those last two are §4's de-drift work, and they live here rather than floating
unassigned (PM finding 7).

DoD 8 (grammar unchanged) gets a **real test**, not a diff-inspection rule: a
test asserting the registry's command-name list is byte-identical to today's.

| legacy shim: `SESSION_SEARCH archived=true` still returns ARCHIVED sessions | — |
| each of the 7 empty states renders its own string (table-driven) | — |
| filter echo with `include_children` set emits the real key, not `children` | — |
| `from: user` miss reports `shOtherAuthor` (the count has a producer) | 2 |
| lineage-excluded string carries no count | 7 |

Cost, stated (CTO round-3 finding 3): coreCommandSpecs needs a ~15-field
CoreCommandDeps, so this test either builds one in the test helpers or asserts
csName/csAliases only for the specs this PR touches. Choose the latter —
cheaper, and it keeps the suite sub-second as CONTRIBUTING.md requires.
Rev 1's rule ("the diff contains no `Command/*` change") was false on this very
PR, because §10 changes `Command/Skill.hs`.

### WU ordering and dependencies (gate finding: rev 1 stated none)

WU-1 (Injection) and WU-2 (ConvIndex) feed WU-3 (engine). WU-3 feeds both
WU-4 (filters + schema) and WU-5 (render + orRecorded); both feed WU-6
(integration).

Rev 1 sequenced WU-4 (filters) before WU-5 (schema), which cannot work: filters
cannot be red-first before the fields parse. Schema parsing and
`authorizeManage` validation move into WU-4.

### PR split (gate finding: rev 1 was ~16 files / 4 concerns)

Three PRs (CTO finding 2: rev 4's two-PR split assigned the handle widening to
both PR-1 and WU-5, and its widened signature returns SearchQuery/SessionHits —
types WU-3 introduces — so PR-1 could not land independently):

- PR-1, self-contained prerequisites: WU-1 (Injection + literal pinning) and
  WU-2 (readConvIndexed). Both genuinely standalone; continuationPrompt,
  truncationNotice, skillLoadFollowUpText and readConvIndexed touch nothing in
  Seal.Session.Search. Human-runnable alone, no throwaway code.
- PR-2, the engine: §5's types and searchTranscriptDir, the §4 handle widening
  and backends, plus a behaviour-preserving handleSearch shim. The rg tier
  becoming a prefilter is declared here as an intentional change, since it
  alters what from:any matches on rg-backed stores.
- PR-3, the feature surface: schema + filters + render + toDesc + registry
  lines + integration (WU-4/5/6), delivering DoD 1-10.

§4's `sessionSearchOp`-delegates-to-`handleSearch` refactor and the child
registry's `sessionManageOp` line now belong explicitly to **WU-5** (PM finding
7: rev 3 left them unassigned, and an unassigned change in a TDD plan is the
one that lands untested).

### WU-6 — integration

End-to-end through `sessionManageOp`: seed two sessions, one matching only in
assistant text and one in user text; `from: user` returns only the second
(DoD 1+2 at the opcode boundary). Plus the search to `get` round trip on a
transcript with a malformed line (DoD 3, which WU-3 alone cannot prove).

## 7b. How a human verifies this (required by CONTRIBUTING.md)

Rev 1 had no manual recipe, so DoD 1, 2, 6, 9 and 10 were unverifiable by a
person. The repo rule is explicit: a diff that compiles and a suite that goes
green is exactly what a plausibly-wrong change also produces.

Fixture script seeds one session per match class, so each DoD is visible:

1. human text containing the query
2. assistant text containing it, no human text
3. tool-result text containing it
4. subagent-completion notice containing it
5. continuation prompt containing it
6. idle-wake message
7. description-only match
8. SECRET_MANAGE tool result containing a fake secret
9. a child session with a delegation goal
10. a handoff session (`smChannel = "agent"`, top-level) whose goal is
    model-authored
11. a cron session (`smChannel = "cron"`)

The fixture script is itself a deliverable (CTO finding 5: rev 4 said "a
fixture script" with no location, no JSONL shape, and no entry in section 10,
so the recipe was not executable):

- location: test/fixtures/session-search/seed.sh, added to section 10
- shape: conversation.jsonl, one Message per line, written via encodeConvLine so
  the encoding cannot drift from the real writer
- fixture 8 must also contain the paired CbToolUse with matching cbForId/cbId
  and cbName = SECRET_MANAGE (Transcript.hs:751-759); without it the redaction
  accumulator never seeds and a human would wrongly conclude DoD 6 passed
- contrast fixtures for DoD 5: two repos, two channels, two agents, a dated
  pair, one archived session, else four filters cannot be shown to narrow

Then by hand:

| Step | Proves |
|---|---|
| ask in Telegram: find where I asked about X | DoD 1 |
| same in Signal | DoD 1 |

**Signal prerequisite** (PM round-4 finding 76; row 45 claimed §7b said this and
it did not): Signal requires `signal-cli`, deliberately absent from the dev
shell (`flake.nix:123`). If unavailable, the PR records Signal as **not verified
by hand** and relies on the shared chat-loop path — both channels route through
`handleSend` → `runSessionTurn`.

| from: user over the fixture set returns only session 1 | DoD 2 |
| take a #N from output, call get around_index=N, confirm it is the hit | DoD 3 |
| hits: matches a manual count | DoD 4 |
| each filter narrows visibly | DoD 5 |
| **searching the fake secret, whole and every 4-char prefix, returns zero hits** — the primary proof (Security round-3 finding 74: the old "shows the placeholder" row cannot distinguish redaction from placeholder content) | DoD 6 |
| search from inside a session does not list it | DoD 7 |
| /help unchanged | DoD 8 |
| session 7 present under from: any, absent under from: user | DoD 9 |
| session 9 absent unless include_children | DoD 10 |

Plus a timed run on a realistic store, reported in the PR.

Option-level DoDs need a mechanical path (Architect finding 8: the recipe had a
human "choosing" from: user etc., but the requirements say the AGENT picks the
options, so the human has no such control in chat):

- DoD 1 only is exercised through Telegram/Signal natural language.
- DoD 2, 5, 6, 9, 10 are exercised by invoking SESSION_MANAGE action=search
  directly (via /call, or the CLI equivalent) with explicit arguments —
  mechanical, repeatable, and it exercises the same opcode the agent uses.

---

## 8. Risks

| Risk | Mitigation |
|---|---|
| **Reference scan slower than pure rg** | ASCII prefilter recovers the common case; batched windows bound memory. **Budget: p95 under 2s over 200 seeded sessions / ~50 MB** (`ensureIndex` amplification is real — it runs per candidate session, where `rg -l` avoided it). WU-3 carries a benchmark row asserting it; §7b reports a timed run against the same fixture set. Rev 4 named a budget three times without ever stating a number (CTO finding 6) |
| **Widening the handle touches every call site** | Compiler-driven; `-Werror` catches every missed site. It lives in PR-2 with the engine that gives the widened type meaning (§7 PR split) |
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
- **`get`'s index space diverges on malformed transcripts**: it renders `#N`
  from `offset + relIdx` over the decode-compacted list (`Session.hs:986`),
  while `readConvLines` drops undecodable lines (`ConvIndex.hs:88-93`). Search
  will be correct; `get` is not. File an issue. WU-6 pins the behaviour so the
  limitation is recorded rather than discovered as a bug report.
- **`SECRET_MANAGE` secrets are persisted unredacted in the tool-call argument**
  (`cbInput`). A pre-existing transcript-hygiene bug, filed as **#381** and
  deliberately out of scope here (operator decision, round 3). For **this**
  data specifically, search adds no new disclosure: the match unit is pinned to
  what `get` renders and `renderBlock` never references `cbInput`. (The one
  case search does worsen — a secret echoed into `CbText` or a description —
  is disclosed separately below.)
- **`BIN_EXEC`/`gh` results are not in `secretOpcodes`** — a command echoing an
  injected token is redacted by neither `get` nor search. This is a *result*
  leak.
- **Child-session search today matches only the first user message**
  (`Session.hs:832-838`), so it is nearly useless independent of this work.
  `include_children` supersedes it; the pre-existing path is not fixed here.

**One case IS worsened, and saying otherwise would be false** (Security round-3
finding 70). A secret a model echoed into its own prose (`CbText`) or into a
session description is already on disk, and `get` is not query-driven — but
search is. So search turns that text into a store-wide membership oracle
(~40 prefix probes; distinct `canonicalKey`s bypass `RepeatDetect`). Fixing it
needs value-based redaction, which the frozen baseline excludes. Disclosed here
rather than denied; Constraint 1 is parity with `get`, not absolute secrecy.

Search snippets gain redaction (Constraint 1) as **parity with `get`** — not as
"no secrets". States that plainly because over-claiming is what produced the
original oracle finding.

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
| `src/Seal/Session/Search.hs` | rewrite as engine; **widen** the handle (§4), keep all three tiers |
| `src/Seal/ISA/Ops/Session.hs` | schema (`from`, `archived` string-or-boolean), filters, description match, rendering, redaction, `toDesc` rewrite |
| `src/Seal/Core/Backends.hs` | handle type widens (no field removal) |
| `src/Seal/Core/TurnEngine.hs` | widened handle at `:341,343`; add `sessionManageOp` to the child registry (`:1633`) |
| `test/Seal/Agent/InjectionSpec.hs` | **new** |
| `test/Seal/Session/SearchSpec.hs` | rewrite to the engine API; child-registry coverage |
| `test/Seal/Transcript/ConvIndexSpec.hs` | add `readConvIndexed` cases |
| `test/Seal/ISA/Ops/SessionSpec.hs` | filter + render + redaction cases |
| `test/fixtures/session-search/seed.sh` | **new** — the §7b fixture script (required for human verification) |
| `seal-harness.cabal`, `test/Main.hs` | module wiring |

DoD 8 invariant, stated precisely (CTO finding 7: rev 4 said no change to
Command/* while its own file table lists Command/Skill.hs — the same falsehood
round 1 flagged, relocated rather than removed):

No change to Route.hs, Command/Parse.hs, Command/Registry.hs, Command/Help.hs,
any csName/csAliases, or the frontend. The single Command/Skill.hs edit is
skillLoadFollowUpText's definition deriving from Injection — not a command
name, so the grammar is untouched.

---

## 11. Gate round 1 — triage of every finding

Four reviewers returned NEEDS_REVISION; the Architect timed out. Findings are
bucketed per the gate protocol.

### IN SCOPE — blocking (all fixed in rev 3)

| # | Finding | Found by | Fixed in |
|---|---|---|---|
| 1 | Description matching silently deleted (DoD 9) | PM, Designer, Security, CTO | §6.2 step 5, `shDescOnly` |
| 2 | Secret membership oracle — redacted on emit, matched on raw text | Security | §5.3 (redact before match) |
| 3 | `Author` cannot represent tool hits | Designer, CTO | §3.1 (+`AuthorTool`, `AuthorThinking`) |
| 4 | Child transcripts unaddressable from a `SessionId` | PM, Designer | §5.1, §6.2 step 4 |
| 5 | Delegation goal classified as human text | Security | §3.3 |
| 6 | `from` contradicts itself (lenient vs reject) | Designer, PM, CTO | §6.1 |
| 7 | `archived` cannot be boolean and enum in one property | Designer, PM, CTO | §6.1 (string-or-boolean, name kept) |
| 8 | Description uncollapsed/unclamped: forged rows, unbounded reply | Security, CTO | §6.3 |
| 9 | WU-1's regression guard is imaginary | CTO | §7 WU-1 (literal pinning, red first) |
| 10 | `get` index space diverges from search's | CTO, PM, Designer | §9 (filed pre-existing), WU-6 pins it |
| 11 | Property test vacuous; hit unit undefined | CTO, PM | §5.3, §7 |
| 12 | No manual verification recipe | CTO | §7b |
| 13 | Plan not executable: `Author` homeless, WU-4 before its schema, WU-5 too large, not one PR | CTO | §5.1, §7 deps, §7 split |

### IN SCOPE — found in round 2 (all fixed in rev 4)

| # | Finding | Found by | Fixed in |
|---|---|---|---|
| 14 | **Delegation-goal flag described but not plumbed** — `classifyMessage`'s `Bool` had no way to reach it; the WU-3 child test was unwritable | PM | §5.1 `sqFirstMessageHarness` |
| 15 | `shTotal` counted filter-rejected hits, so `from: user` could report `hits: N` with no rows | PM | §5.3 step 4 + test |
| 16 | Reply-budget arithmetic false: 32 KiB is ~9 chat chunks, not 1-2 | PM | §6.3 (12 KiB, derived) |
| 17 | Description matching owned by the opcode, contradicting §4's single-owner invariant | PM | §5.1 `sqDescription`, §6.2 step 5 |
| 18 | §4's delegation refactor and child-registry line had no work unit | PM | §7 PR split → WU-5 |
| 19 | PR-1 required throwaway shim code | PM | §7 PR split moved |
| 20 | Child-registry justification was factually wrong (chat turns use `buildSessionRegistry`) | PM | §4 |

### IN SCOPE — found in round 2 by Designer (all fixed in rev 5)

| # | Finding | Severity | Fixed in |
|---|---|---|---|
| 21 | Lineage exclusion invisible: a query matching only the caller's own session rendered "No sessions match", a falsehood, and DoD 7's example was unreachable | Blocker | §6.3 sixth empty state |
| 22 | `from: user` miss gave no cross-filter hint, so the requirements' 2nd example was not reproducible | Major | §6.3 cross-filter state |
| 23 | `toDesc` was a dangling pointer: "specified in WU-5" while WU-5 had no string, and 4 load-bearing clauses were missing | Blocker | §6.5 literal string |
| 24 | `archived`/`limit` overload one property with unstated per-action meanings; `list` silently coerces a string to active | Blocker | §6.1, §6.5 |
| 25 | Description-only row was index-shaped but not actionable (`#-`, `hits: 0`, a 6th tag) | Blocker | §6.3 |
| 26 | "`any` is a superset" is false for tool-call arguments: silent narrowing on rg-backed stores | Major | §3.1 |
| 27 | Empty states 2/5 indistinguishable; "named session not found" unreachable | Blocker | §6.3 |
| 28 | Filter echo not implementable as written | Major | §6.3 pinned format |
| 29 | `Either Text` had no consumer policy: an unreadable transcript was indistinguishable from no-match | Major | `shUnreadable` + footer |
| 30 | `limit` inherits two meanings | Minor | §6.5 |
| 31 | Stale `archived_scope` references after the rename reversal | Major | grep-cleaned |
| 32 | Status header said rev 3 while the body said rev 4 | Minor | header |

The Designer also **verified my round-1 fixes genuinely landed**: Author/tool
rendering, child rows, and `from` validation all confirmed fixed against source.

### IN SCOPE — found in round 2 by CTO (all fixed in rev 6)

| # | Finding | Severity | Fixed in |
|---|---|---|---|
| 33 | **WU-4/WU-5 schema ownership still inverted** — WU-5's body still claimed the schema, so WU-4 could not be red-first | HIGH | §7 WU-4/WU-5 |
| 34 | **2-PR split not a clean seam** — handle widening assigned to both PR-1 and WU-5, and its signature needs WU-3's types | HIGH | §7 three PRs |
| 35 | **`classifyMessage :: Message -> (Author, [Text])` cannot express per-block authorship** — round-1 finding 3 resurfacing one layer down | HIGH | §3.3 `MessageContext` + list of pairs |
| 36 | **Property test stated no law and no reference oracle** — any implementation satisfies the naive property | HIGH | §7 named `referenceSearch` |
| 37 | **§7b's fixture script did not exist** — no location, no shape, and fixture 8 lacked the paired tool-use so DoD 6 would falsely pass | HIGH | §7b |
| 38 | §8's benchmark budget was never quantified | MEDIUM | §8 (p95 < 2s / 200 sessions) |
| 39 | §10 still said "no change to `Command/*`" while listing `Command/Skill.hs` | MEDIUM | §10 |
| 40 | DoD 8 registry test needs an expensive `CoreCommandDeps` | MEDIUM | §7 WU-5 |
| 41 | Untested: description forgery, `sessions` interactions, empty states, child-ancestor | MEDIUM | §7 red lists |
| 42 | §5.2 still said `ConvIndexError` after §5.1 argued `Either Text` | MEDIUM | §5.2 |
| 43 | `Author` missing from the export list | LOW | §5.1 |
| 44 | `InCompletion` "cannot drift" overclaimed (only the prefix is pinned) | LOW | §3.2 |
| 45 | DoD 1's Signal half is environment-blocked (`signal-cli` is not in the dev shell, `flake.nix:123`) | MEDIUM | §7b states the prerequisite; if unavailable, the PR records Signal as **not verified by hand** and relies on the shared chat-loop path. Corrected per PM round-3 finding 4: rev 8 claimed §7b fixed it while §7b had no fallback |

CTO also **verified my round-1 fixes genuinely landed**: §5.3's
redact-before-match, the three oracle tests, `AuthorTool`/`AuthorThinking`,
description matching, and WU-1's literal pinning — including confirming the
three cited test lines are exactly as the design describes.

### IN SCOPE — found in round 2 by Architect (all fixed in rev 7)

| # | Finding | Severity | Fixed in |
|---|---|---|---|
| 46 | **Legacy `SESSION_SEARCH archived=true` would silently search ACTIVE sessions** — `handleSearch` is shared with the shim, whose only non-query control is that boolean | BLOCKER | §6.1 mapping + WU-5 red test |
| 47 | **`Seal.Agent.Injection`'s export list omitted `Author`, `MessageContext`, `classifyMessage`** — `Hit` was unimportable, so the plan did not compile | BLOCKER | §3.2 |
| 48 | **`CbToolResult` carries no opcode name** (only `cbForId`) | BLOCKER | §5.3 pinned the match unit to `renderBlock`, which needs no opcode name; the `Map` was then **reverted to a bare `Set`** in rev 13 (PM round-4 finding 79: this cell previously pointed at a deleted mechanism) |
| 49 | PR-1's seam unclean; idle-wake change contradicts its "match set unchanged" criterion | NON-BLOCKING | §7 (idle-wake noted) |
| 50 | Description matching had two owners (§5.1 vs §6.2) | NON-BLOCKING | §6.2 single owner |
| 51 | Child metas have `smAgent`/`smDescription` = Nothing, so those filters can never match a child | NON-BLOCKING | §6.2 exemption stated |
| 52 | §7b not executable for option-level DoDs (the agent picks options, not the human) | NON-BLOCKING | §7b (/call path) |
| 53 | **Four citation errors**: `Send.hs:499`→504, `ConvIndex.hs:118`→124, `Session.hs:532`→525, and the date-parsing precedent parsed UTCTime not Day | NON-BLOCKING | corrected |
| 54 | §5.2 overstated the blank-line hazard (`Conv.hs:48-52` says well-formed files never have interior blanks) | CONSTRAINT CORRECTION | §5.2 rationale restated |
| 55 | `limit` silently re-read against the frozen baseline | NON-BLOCKING | §6.1 operator note |
| 56 | `limit` "rows" vs "sessions" needs explicit record | NON-BLOCKING | §6.1 |
| 57 | `readByteRange` short-read bug would be inherited | PRE-EXISTING | Recorded only — §5.2 does not carry the mitigation in its body (PM round-4 finding 78: this cell previously implied it did). The pre-existing bug is filed; `readConvIndexed` must read with `BS.hGet` on an explicit fd |
| 58 | DoD 3's index requirement is unconditional; design scopes it to message hits | NON-BLOCKING | §6.3 flagged to operator |

Architect verified **§5.2's index alignment, §5.3's redact-before-match ordering,
§5.1's directory-based API, and §3.3's delegation-goal exception are all
correct** — and checked ~40 citations, finding 4 wrong and 36 right.

### IN SCOPE — found in round 2 by Security (all fixed in rev 8)

| # | Finding | Severity | Fixed in |
|---|---|---|---|
| 59 | **THE SECRET IS A TOOL-CALL ARGUMENT** — `SECRET_MANAGE put value=…` persists plaintext in `cbInput`, and `redactMessages` redacts results only. `from: any` searching a guessed secret reopened the oracle round 1 closed. | BLOCKER | §5.3 match unit pinned to `renderBlock` output; `cbInput` never matched |
| 60 | Seed-after-redact let a tool-use and its result in the SAME message escape redaction | BLOCKER | §5.3 union-before-redact |
| 61 | `classifyMessage`'s flag still had no `SearchQuery` field in the revision reviewed | BLOCKER | `sqFirstMessageHarness` (already present) |
| 62 | **Handoff goals are model-authored but create TOP-LEVEL sessions** (`smParent = Nothing`, `smChannel = "agent"`), so "is a child dir" is the wrong predicate | BLOCKER | §3.3 keys on creating channel |
| 63 | Cron prompts are model-authored on `smChannel = "cron"` | MEDIUM | §3.3 recorded explicitly |
| 64 | `shTotal` can count `<redacted:secret>` placeholder matches, leaking *that* a secret op ran | LOW | **Accepted, not fixed**: matching the placeholder is parity with `get`, which already renders it. Excluding it would require a special case in the matcher for a string that is not transcript content, and the leak is only "a secret op ran", never the value. Stated so nobody later reads `hits: 0` for a secret as proof no secret op ran |
| 65 | DoD 6's manual assertion can't distinguish "redacted" from "contained the placeholder" | MEDIUM | WU-3's prefix sweep is the primary proof (not §7b — corrected per PM round-3 finding 3) |
| 66 | `archived` vs the legacy shim: a caller asking archived-only would get ACTIVE sessions | LOW-MED | §6.1 (same as Architect f1) |
| 67 | Row forgery: same-line `| hits: 99` injection is not prevented | LOW | §6.3 (collapse load-bearing test) |
| 68 | rg prefilter sees `cbInput`; only safe if the engine's decision excludes arguments | MEDIUM | §4 + WU-3 over-collect test |

Security **confirmed safe**: description matching is not a new leak
(`smDescription` is already disclosed in every row header), and
`~/.seal/{security.toml,keys,vault}` is untouched — the only write is
`state/sessions/<sid>/conversation.idx`.

### ROUND 3 — found by PM (all fixed in rev 9)

| # | Finding | Severity | Fixed in |
|---|---|---|---|
| 69 | DoD 2 hole: the channel-keyed exemption was stated in §3.3 but §6.2 plumbed only the child case — handoff (smParent = Nothing) and cron sessions are TOP-LEVEL, so their model-authored first message would render [user] | BLOCKER | §6.2 step 4: children OR smChannel in {agent, cron} |
| 70 | §11 row 64 claimed a placeholder exclusion §5.3 does not contain | MEDIUM | restated as accepted-and-why |
| 71 | §11 row 65 mis-attributed the prefix sweep to §7b | LOW | corrected to WU-3 |
| 72 | §11 row 45 claimed the Signal gap fixed; §7b had no fallback | LOW | row 45 states the substitute proof |
| 73 | Rev-8 patch spliced §3.3 and §9 | EDITORIAL | both repaired |
| 74 | `channel` non-enumeration diverges from the frozen table without an operator note | LOW | §6.1 note |
| 75 | `mcChildFirstMessage` named one case; the field covers three | LOW | renamed `mcFirstMessageHarness` |

PM confirmed both its round-2 blockers are genuinely closed and regression-checked
every round-1/2 fix as still intact.

### NEW REQUIREMENT — needs operator sign-off

**`archived` name.** Rev 3 renamed the frozen option to `archived_scope`; the
PM correctly ruled that a scope change. Rev 4 **restores the frozen name** and
accepts string-or-boolean, so no sign-off is needed. Recorded here because the
alternative (a rename) would have required it.

**Model-visible `idleWakeText` change** (§3.4). This edits prompt text no
requirement mentions, and rev 3 triaged it nowhere. Recorded for sign-off. The
WU-3 regression test (a human typing `"."` still matches `from: user`) is the
compensating control.

### Triage corrections (PM finding 12)

Rev 3's table double-bucketed rows 7 (`archived`) and 10 (`get` divergence):
each appeared as both IN SCOPE and CONSTRAINT CORRECTION/PRE-EXISTING. Fixed —
`archived` is now a NEW REQUIREMENT resolved by restoring the frozen name;
`get`'s divergence is PRE-EXISTING only. Row 5 (delegation goal) was marked
"fixed" when only the mechanism was described; it is now genuinely fixed
(row 14) and the plumbing is named.

### IN SCOPE — non-blocking (fixed opportunistically)

`readConvIndexed` pairing must precede the empty-line filter too (§5.2); `sqText`
capped at 500 (§6.1); `Either Text` rather than `ConvIndexError` (§5.1); `sq*`
and `hit*` strictness (§5.1); UTC not local day boundaries (§6.2); `agent`
matches bare or qualified ids (§6.1); `sessions` narrowing and its two
interactions (§6.2); `toDesc` rewritten (§6.5); `orRecorded` field names kept
(§6.4); duplicate index rows forbidden (§5.3); search gets its own row renderer
(§6.3); test citation corrected (§7).

### CONSTRAINT CORRECTION (design unchanged)

- (`archived` naming: moved to NEW REQUIREMENT above — rev 3 changed the
  design, so it was never a "design unchanged" item.)
- `sq*`/`hit*` prefixes look unconventional against the skill's
  `_<type>_<field>` rule but match this repo's actual convention (`sm*`, `wr*`,
  `cih*`). Recorded so nobody "fixes" them into divergence.
- `since`/`before` inclusive-of-day is correct per "on/after", "on/before".
- The accumulator does carry tool-call ids across batch boundaries.
- `sessions` cannot widen the read surface.
- `ensureIndex` under `~/.seal/state` is ordinary session data, not the
  protected `~/.seal/{security.toml,keys,vault}` set.
- Constraint 1 is parity with `get`, not absolute secrecy.

### PRE-EXISTING (filed, not fixed here)

`get`'s malformed-line index divergence; `BIN_EXEC`/`gh` results absent from
`secretOpcodes`; child-session search matching only the first user message;
uncapped `query` (now capped only because the schema is being rewritten).

### NEW REQUIREMENT (declined by default)

Recording whether the agent actually uses `from: user`, and whether a hit is
followed by `get around_index`. It changes no user-facing behaviour this feature
defines. Reported for the operator, not implemented.
