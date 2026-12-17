# Tool-call success and failure in the status bar — Design

**Date**: 2026-12-16
**Requirements baseline**: `docs/superpowers/requirements/2026-12-16-tool-call-status-requirements.md`
(frozen 2026-12-16 — read it first; this document does not restate it)
**Branch**: `web/tool-call-status-464`

## The problem in one paragraph

The figure is a **session** fact. The page loads only the newest 50 transcript
entries (`FIRST_LOAD = 50`, `frontend/src/core/transcript/load.ts:12`) and
replaces them wholesale as the reader scrolls, so a tally derived on the client
would move with the viewport — the exact defect the token-total change fixed
(`docs/superpowers/plans/2026-11-25-session-token-count-plan.md`). So the
gateway records the counts on disk, reads them in the `entries.jsonl` pass it
already makes per session, and sends them on `SessionInfo` beside `tokensTotal`.

## 1. Where the tally is recorded

The agent loop is the only place a tool call and its result meet: `results <-
mapM dispatchOne toolUses` (`src/Seal/Agent/Loop.hs:669`) returns one
`CbToolResult` per `CbToolUse`, in order. The very next write is the request
entry that carries those results (`Loop.hs:721`, `erMeta = Map.empty`), or — when
the turn was aborted mid-flight — the stopped response entry (`Loop.hs:699`).

**Only the normal request entry (`Loop.hs:721`) gains the key; the aborted
entry (`Loop.hs:699`) deliberately gains none.** An aborted call does come back
with a result: `runWithTimeoutAbortRetry` returns `Left ToolAborted`
(`Seal.Tools.Exec.Timeout:75`), `dispatch` renders it (`Seal.ISA.Dispatch:146`,
`:196`), and `dispatchOne` turns every `Left` into `CbToolResult … True`
(`Loop.hs:773-777`). Tallying that batch would record interrupted calls as
*failed*, which the requirements forbid ("a call that never came back — the turn
was killed or interrupted while it ran"). The aborted batch may contain calls
that did complete, but the loop cannot tell an abort result from a real failure
there, so writing no tally is the honest reading — recorded as a known
undercount in §6.

The key added to that entry's existing `erMeta` map is:

```json
"meta": { "toolCalls": { "ok": 33, "failed": 1 } }
```

(Key named `toolCalls`, not `tools`: `tools` is already the envelope's tool-
definition array in `entries.jsonl`, `Seal.Transcript.Entries:96`, and one word
must not mean two things in the same file.)

`erMeta` is the entry format's extensible slot ("extensible metadata (e.g. `op`
for opcode invocations)", `Seal.Transcript.Entries:185`). Adding a key there
needs no `EntryRecord` field, no JSON shape change, no migration, and — because
`harnessPayload` projects only its named keys (`op`, `input`, `result`,
`channel`, `modelChange`, `stopNote`, `failure`, `approval`;
`Seal.Transcript.Reconstruct:243-255`) — nothing new reaches the transcript
viewer's payloads.

**A key per entry, summed per session.** Each entry that carries results records
that batch's counts; the session's tally is their sum. This keeps the recorded
number next to the results it describes (so a truncated or forked transcript
carries exactly the calls it contains) and needs no read-modify-write of a
running total anywhere.

### 1.1 The pure part: `Seal.Transcript.ToolTally`

New module `src/Seal/Transcript/ToolTally.hs`, pure, no IO:

```haskell
data ToolTally = ToolTally { ttOk :: !Int, ttFailed :: !Int }
  deriving stock (Eq, Show)

-- | The tally of one batch: the tool uses and the results they produced.
tallyOf :: [ContentBlock] -> [ContentBlock] -> ToolTally
-- | Adds the tally to an entry's meta when it counted anything.
withTally :: ToolTally -> Map Text Value -> Map Text Value
-- | The tally recorded on one entry's meta; Nothing when it carries none.
tallyFromMeta :: Map Text Value -> Maybe ToolTally
-- | The exit code a formatted exec result ends with, when it ends with one.
exitCodeAt :: Text -> Maybe Int
```

Rules, each a test:

- **Pairing is by id, in the batch the loop produced together**: the two lists
  are `toolUses` and the `results` `mapM dispatchOne` returns for them, in the
  same order with the same `cbId` (`Loop.hs:669`, `Loop.hs:775-777`). A use
  with no `CbToolResult` carrying its id is not counted.
- **Person ops are not counted**: `ASK_HUMAN`, `SHOW_HUMAN`
  (`tallyOf` skips them by name, from the `CbToolUse`).
- **Every other tool in the batch is counted, whatever its name** — the
  requirement's "whatever the tool". Slash-command entries (`/skill load`, the
  new-session repo setup) never reach this function at all: they are `EKHarness`
  entries with no `CbToolUse` in a response, so there is nothing to count and
  there is no name-based exclusion here.
- **Failed** = the result's `cbIsError` is `True`, **or** its text's last line
  is `[exit code: N]` with `N /= 0` — the same two rules the transcript's step
  rows apply (`frontend/src/core/transcript/tools.ts:110`,
  `steps.ts:106`). `exitCodeAt` mirrors the frontend regex
  `/\[exit code:\s*(\d+)\]\s*$/`: trailing whitespace stripped, the digits
  read with `readMaybe` (no partial `read`).
- **`withTally` writes nothing when the batch counted no call** (`ttOk + ttFailed
  == 0`), so a request entry keeps its `Map.empty` meta and `Nothing` stays
  meaning "no tool call recorded".
- **`tallyFromMeta` is total**: a missing `toolCalls` key, a non-object, a
  non-integer, or a negative count yields `Nothing` rather than throwing.

`isError` alone would be wrong: a non-zero exit arrives as `is_error = false`
(`Seal.Tools.Exec.Types:357-365`), and the transcript already shows such a step
as failed — the figures must agree with what a reader sees.

**Nothing secret is copied.** The tally is computed from the in-memory results
the loop holds (`Loop.hs:669`), before the writer's secret redaction
(`Seal.Handles.Transcript.redactMessages`), so a `SECRET_MANAGE` result is
counted by its `CbToolResult`'s `cbIsError` alone; only the two integers are
recorded — never a tool name, input, result text or path.

## 2. Reading it back: no new file read

`sessionEntryFactsFast` (`src/Seal/Gateway/Transcript.hs:1067`) already reads
and parses **all** of `entries.jsonl` once per session for the session lists
(the token total came from the same pass —
`docs/superpowers/plans/2026-11-25-session-token-count-plan.md`). It gains:

```haskell
data SessionEntryFacts = SessionEntryFacts
  { …
  , sefToolCalls :: Maybe ToolTally
    -- ^ Every recorded batch, summed; 'Nothing' when none was recorded.
  }
```

```
sefToolCalls = sumTallies [ t | e <- es, Just t <- [tallyFromMeta (erMeta e)] ]
```

— one `foldl'`, no second read, no index change, no cache. `Nothing` when the
file is absent (unchanged branch) or when no entry carries a tally.

`sessionInfoJson` (`src/Seal/Gateway/SessionJson.hs:90`) emits it as

```json
"toolCalls": { "ok": 33, "failed": 1 }
```

or `null`. Because `sessionInfoJsonWithSnippet` is the one builder,
`GET /api/sessions`, `GET /api/sessions/archived` and the WS `lists` snapshot
all carry it with no route or plumbing change.

**Freshness** is the token total's existing path: `triggerBroadcast` /
`tellLists` send a fresh `lists` snapshot when a turn ends, and
`createLiveLists` (`frontend/src/core/sessions/liveLists.ts:76-84`) already
reloads on a `turn` `ended` activity frame. Nothing new is needed.

**Older sessions** recorded before this change carry no tally → `null` → no
figures, until they record their next tool call (requirement: no backfill).
**Forks** (`Seal.Session.Branch.foldEntryPrefix`) copy a prefix of the entries,
meta included, so a fork's tally is exactly the calls in its own transcript.

## 3. The frontend

- `frontend/src/core/wire/session.ts`: `ToolCalls = { ok: number; failed: number }`,
  and `SessionInfo.toolCalls?: ToolCalls | null` decoded as
  `nullable(obj({ ok: count, failed: count }))` — `nullable` already maps a
  missing key to `null` (`core/decode.ts:17`), which is the old-gateway case.
  `count` is a local decoder **stricter than `num`** (`decode.ts:13` accepts
  any finite number): a count must be a non-negative integer, and anything else
  throws, which the session-list decoder treats as a damaged payload. Without
  that, a gateway sending `-3` or `2.5` would render `-50%` or `250%` — a
  number the requirements never allow. `count` lives beside the decoder it
  narrows, so other count-shaped fields can reuse it. The TS
  field is **optional**, the repo's convention for an added
  `SessionInfo` field (`machine?`, `branchedFrom?`, `sealFrontMatter?`,
  `session.ts:41-45`), so the ~10 existing `SessionInfo` fixtures
  (`sessions/list.test.ts:8`, `mark.test.ts:7`, `rowFields.test.ts:5`,
  `harness/tabs.test.ts:8`, `sessionProvenance.test.ts:49`,
  `ui/harness/HarnessPage.test.tsx:15`, `ui/shell/SessionRail*.test.tsx`)
  compile unchanged.
- `frontend/src/core/sessions/toolCalls.ts` (new, plain TS): the
  presentation arithmetic, unit-tested without React.

  ```ts
  /** "97%", "100%", "0%", "<1%", ">99%". */
  export function shareText(n: number, total: number): string
  /** Both figures' text and tooltips, or null when no call was counted. */
  export function toolCallFigures(t: ToolCalls | null): { ok: Share; failed: Share; total: number } | null
  ```

  `shareText` is whole numbers: `0` → `0%`; `n === total` → `100%`;
  otherwise `Math.round(n / total * 100)`; `0` → `<1%`, `100` → `>99%`, else
  `${p}%`. Rounded independently, so the pair can add to 99–101 (requirement
  default 1). The tooltips are `${pct} of tool calls succeeded (${ok} of
  ${total})` and `${pct} of tool calls failed (${failed} of ${total})` — the
  same shape for both figures.
- `frontend/src/ui/session/StatusBar.tsx`: new optional prop
  `toolCalls?: ToolCalls | null`; when `toolCallFigures` is non-null the bar
  renders, after the session age:

  ```tsx
  <span className="ok tally" title="…"><Check />97% succeeded</span>
  <span className="bad tally" title="…"><Cross />3% failed</span>
  ```

  `Check` and `Cross` are the existing compact 12px icons
  (`ui/kit/icons.tsx`), the ones the step rows already use for the same
  meanings; `.ok` / `.bad` are the theme's existing success and failure colours.
  The `title` on the element carries the tooltip (the repo's convention — see
  the other status-bar figures). `null` from `toolCallFigures` renders nothing.

  **Both render branches must carry the figures** — the component has two
  returns (`StatusBar.tsx:30` for the offline case, `:35-42` for the normal
  one) — and the early guard at `:34`
  (`if (!since && !tokens && !window && !age) return null`) must gain `&& !tally`,
  or a session whose only figure is the tally renders **no bar at all**. A
  session that is connected with tool calls and nothing else (no context, no
  token total, no age, not running) is exactly that case, and it is the ordinary
  case for a fresh session that has run a few tool calls.
- `frontend/src/ui/session/SessionPage.tsx`: pass
  `toolCalls={session?.toolCalls ?? null}` beside `tokensTotal`.
- `frontend/src/styles/app.css`: one rule,
  `.seal .statusbar .tally { display: inline-flex; align-items: center; gap: 4px; }`
  (seal.css is not edited; the 4px gap matches the step rows' own tally token).

## 4. Alternatives considered

- **Count on the client from the loaded entries.** Rejected: moves with the
  scroll window; the requirement forbids it and the token-count plan is the
  precedent.
- **A running total on `session.json`.** Rejected: a second writer of session
  metadata, and the per-entry sum already gives the right answer under forks
  and truncation with no read-modify-write.
- **A harness entry per tool call.** Rejected: doubles the entry count of every
  turn for two integers; the results-bearing request entry already exists.
- **A new endpoint** `/api/sessions/:id/stats`. Rejected: five touch points
  (route, meta, OpenAPI, dispatch, count) for a number that rides on a payload
  already streamed and already built from this file.
- **Recomputing the percent on the gateway.** Rejected: the wire carries counts;
  rounding is presentation and belongs with the formatter that is unit-tested
  next to the bar.

## 5. Test plan

**Haskell (red first)**

| File | What it asserts |
|---|---|
| `test/Seal/Transcript/ToolTallySpec.hs` (new) | ok/failed pairing in order; `ASK_HUMAN`/`SHOW_HUMAN` not counted; `is_error` fails; `[exit code: 2]` fails and `[exit code: 0]` does not; trailing whitespace; `withTally` writes nothing for an uncounted batch; `tallyFromMeta` on good, missing, wrong-typed and negative input; `exitCodeAt` cases |
| `test/Seal/Gateway/TranscriptSpec.hs` | `sefToolCalls` sums the tallies of several entries; `Nothing` with no tally and with no `entries.jsonl` |
| `test/Seal/Agent/LoopSpec.hs` | a turn with two tool calls, one failing, records `{"ok":1,"failed":1}` on the results request entry; **a turn aborted mid-flight records no tally on the stopped entry** (§1, §6), while the turn's own earlier batches keep theirs; a turn with only `ASK_HUMAN` records none; a denied call and a repeat-blocked call each record as a failure (`Loop.hs:768-775` maps both to `CbToolResult … True`) |
| `test/Seal/Gateway/ApiSessionsSpec.hs` (or the `SessionJson` spec) | `"toolCalls": {"ok":…,"failed":…}` on the session JSON; `null` when none |

**Frontend (red first)**

| File | What it asserts |
|---|---|
| `src/core/sessions/toolCalls.test.ts` (new) | `shareText` at 0, whole, `1/300` (`<1%` — note `1/200` rounds to `1%`, since `Math.round(0.5) = 1`), `199/200` (`>99%`), middle values; `toolCallFigures` null for `null` and for `{ok:0,failed:0}`; the tooltip text |
| `src/core/wire/session.test.ts` | `toolCalls` decoded; absent → `null` (old gateway); wrong type throws |
| `src/ui/session/StatusBar.test.tsx` | both figures rendered with their text and colour class, in **both** render branches (normal and offline); nothing when `toolCalls` is null or zero; the tooltips; **a session whose only figure is the tally still renders the bar** (the `:34` guard); the bar still empty when nothing at all was sent |
| `e2e/22-composer.spec.ts` | a `tool:` turn (the fake provider's one good + one failing call) shows `50% succeeded` and `50% failed` in the status bar, and keeps them after a reload |

**Gates**: `make check` (build, Haskell tests, hlint, frontend test + lint) and
`npm run coverage` (the core threshold is gated).

**Existing tests that touch this surface, checked before the plan was
written:**

- `test/Seal/Gateway/MachineDisplaySpec.hs:120` has a `noFacts :: SessionEntryFacts`
  record literal with all five fields — adding a sixth breaks it to compile;
  the plan lists it as a file to touch, and the new field is `Nothing` there.
- `test/Seal/Gateway/TranscriptSpec.hs:1135-1142` are the `sefTokensTotal`
  tests; the new `sefToolCalls` tests sit beside them.
- `frontend/e2e/sameFacts.ts:148` reads the status bar's children as text and
  `10-same-facts.spec.ts:87` matches `/Working since \d\d:\d\d/` unanchored —
  extra children do not break it, and both views show the same figures.
- `frontend/e2e/visual/fixtures.ts:16` omits `toolCalls`, so the optional field
  means the approved visual references of `/sessions/s-cache` and
  `/sessions/s-nightly` are unchanged.
- `frontend/e2e/12-claims.spec.ts` and `03-new-app.spec.ts` assert the token
  figure by text, not by child index.

## 6. Risks and notes

- **Two implementations of "a failed result"** (Haskell at recording time the
  frontend already had at display time). They are deliberately independent —
  the server must not trust a client — so each has its own tests, and both cite
  the other in a comment.
- **`erMeta` grows by one key on results-bearing request entries.** Entries
  written before this change simply lack it; nothing reads `erMeta` by exact
  shape except the two projections named above, which list their keys.
  `Seal.Gateway.Transcript`'s legacy path (`teLineToFrontend`, `:780-830`)
  projects only `channel`/`userId`/`internal`/`responseId`/`turnId`/`outcome`,
  so the new key is not surfaced there; sessions on that path are read-only
  legacy and show no figures.
- **The percent can add to 99 or 101.** Stated in the requirements (default 1);
  the counts in the tooltip are the exact figures.
- **Not counted, by design**: `ASK_HUMAN`, `SHOW_HUMAN`, and a call whose result
  was never recorded. A `/skill load` a person typed is a slash-command
  *entry* (`EKHarness`, no `CbToolUse` in a response, no `CbToolResult`), so it
  is not counted either — the transcript renders it as a skill preamble row,
  not a step. `SETUP_REPO` is the other way round: when the agent calls it as
  a tool it *is* an ordinary `CbToolUse`/`CbToolResult` pair and is counted,
  but the person-driven repo setup from the new-session page is an `EKHarness`
  entry and is not.
- **A turn stopped mid-batch records no tally for that batch** (§1). The turn's
  earlier batches keep theirs. So stopping a turn with 3 finished calls and 1
  interrupted one leaves the 3 in the session's tally and drops the 1 — an
  undercount of the interrupted call, never a miscount of it as a failure.
- **The exit-code rule is a suffix match on the last line**, as the frontend's
  is. A tool whose own output happens to end with a line literally reading
  `[exit code: 7]` would be read as a failure. Nothing in the harness emits
  that shape except `formatExitResult` (`Seal.Tools.Exec.Types:369-373`) and
  the remote path that copies it (`Exec/Remote.hs:528`).

## 7. Review status

**The Design Review Gate did not complete.** Its five sub-agents were spawned
three times and failed twice on the harness, not on the design: the first batch
with `agent def not found` (unqualified ids), the second with
`/home/doug/.seal/keys/machines/askpass: withBinaryFile: resource busy (file is
locked)` and then `Subagent timed out after 600.0s`. On the third attempt one
reviewer (Architect) completed and returned **NEEDS_REVISION**; its blockers
were verified against the source and fixed here. PM, Designer, Security and CTO
have **not** reviewed this document, and it must not be read as having passed
the gate.

What was done instead, by the orchestrator, on the same five axes — findings
and their buckets:

| # | Finding | Axis | Bucket | Action |
|---|---|---|---|---|
| 1 | `toolCalls` as a **required** `SessionInfo` field breaks ~10 existing TS fixtures that build a `SessionInfo` literal (`sessions/list.test.ts:8`, `mark.test.ts:7`, `rowFields.test.ts:5`, `harness/tabs.test.ts:8`, `sessionProvenance.test.ts:49`, `HarnessPage.test.tsx:15`, `SessionRail*.test.tsx`) | CTO | IN SCOPE | §3 — field made **optional** (`toolCalls?: ToolCalls \| null`), the `machine?`/`branchedFrom?` convention |
| 2 | The meta key `"tools"` collides with the envelope's tool-definition array already stored as `"tools"` (`Seal.Transcript.Entries:96`) | Architect | IN SCOPE | §1 — key renamed `"toolCalls"` |
| 3 | "Pairing is positional (`zip`)" is not the contract; `mapM dispatchOne` returns results in use order but the pairing must be by `cbId` (`Loop.hs:769-777`) | Architect | IN SCOPE | §1.1 — pairing stated by id |
| 4 | §6's exclusion note was wrong about `SETUP_REPO`: an agent-invoked `SETUP_REPO` is an ordinary `CbToolUse`/`CbToolResult` pair and **is** counted; only the person-driven new-session setup is an `EKHarness` entry | PM | IN SCOPE | §6 — note corrected |
| 5 | Adding a sixth field to `SessionEntryFacts` breaks `test/Seal/Gateway/MachineDisplaySpec.hs:120`'s `noFacts` record literal to compile | CTO | IN SCOPE | §5 — that file added to the plan's touched files |
| 6 | A `SECRET_MANAGE` result is counted before the writer's redaction (`Handles/Transcript.hs:768`); could the tally leak? | Security | CONSTRAINT CORRECTION | §1.1 — only two ints are recorded, read from `cbIsError`, never text; the requirement "nothing secret" holds |
| 7 | The `lists` snapshot is rebuilt per turn end (`TurnEngine.hs:1738`) — a figure per tool call would be fresher | PM | NEW REQUIREMENT | declined — requirements default 3 fixes the update point at turn end |
| 8 | A separate `/api/sessions/:id/stats` route would let the figure refresh independently of the list snapshot | Architect | NEW REQUIREMENT | declined — the requirements forbid a new read; §4 records the alternative |
| 9 | Legacy `transcript.jsonl` sessions show no figures | CTO | CONSTRAINT CORRECTION | requirements state no backfill |
| 10 | Visual references include the status bar, so added figures could fail the screenshot check | Designer | CONSTRAINT CORRECTION | §5 — `e2e/visual/fixtures.ts:16` omits `toolCalls`, so the approved scenes are unchanged |

Round-1 finding 1 (the required-field breakage) is the one that would have
blocked a plan; it is fixed in §3 before any plan is written.

### Architect review (round 1, completed on the third attempt)

| # | Finding | Bucket | Resolution |
|---|---|---|---|
| A1 | **BLOCKER** — an aborted tool call *does* produce a result (`Left ToolAborted` → `CbToolResult … True`), so tallying the stopped entry at `Loop.hs:699` counts interrupted calls as failed, contradicting the requirement that a call interrupted while it ran is not counted | IN SCOPE | §1 — the aborted entry gains **no** tally; §6 records it as a known undercount, never a miscount |
| A2 | `tallyOf` was specified as a positional `zip` while §1.1 claimed an id check a `zip` cannot do | IN SCOPE | §1.1 — pairing stated as by `cbId` within the batch |
| A3 | Test plan's `1/200` asserts `1%`, not `<1%` (`Math.round(0.5) = 1`) | IN SCOPE | §5 — the `<1%` case is `1/300` |
| A4 | Adding a sixth `SessionEntryFacts` field breaks `MachineDisplaySpec.hs:120`'s positional record literal | IN SCOPE | §5 already lists that file; noted with the line |
| A5 | §1.1's "skip only `ASK_HUMAN`/`SHOW_HUMAN`" reads as contradicting §6's slash-command note | IN SCOPE | §1.1 — states that every other tool is counted and slash-command entries never reach `tallyOf` |

A1 is the one that would have produced a wrong number; it is fixed above.

### Product Manager review (round 1, completed)

| # | Finding | Bucket | Resolution |
|---|---|---|---|
| P1 | **BLOCKER** — the test plan still asserted "a turn aborted mid-flight records its tally on the stopped entry", the very behaviour A1 removed; the test would have enshrined a requirement violation | IN SCOPE | §5 — the row now asserts the aborted turn records **no** tally and that earlier batches keep theirs |
| P2 | Requirements name denied and repeat-detector-blocked calls as failures; the design derives failure only from `cbIsError`/exit code | IN SCOPE | §5 — LoopSpec gains a denied-call and a repeat-blocked-call test; both map to `CbToolResult … True` (`Loop.hs:768-775`), so no rule change is needed |
| P3 | Only the succeeded tooltip's wording was given | IN SCOPE | §3 — both tooltips stated |
| P4 | PM confirms Done-when 1–10 are each traced to a design section, and no scope creep | — | noted |

### Orchestrator pass 2 (Designer, Security axes — those sub-agents failed)

| # | Finding | Axis | Bucket | Resolution |
|---|---|---|---|---|
| O1 | `num` (`core/decode.ts:13`) accepts any finite number, so a gateway sending `-3` or `2.5` renders `-50%`/`250%` | Security, Designer | IN SCOPE | §3 — a stricter `count` decoder (non-negative integer) beside it |
| O2 | `StatusBar` has **two** render branches (`:30` offline, `:35-42` normal) and an early `return null` at `:34`; adding the tally in one place only would make a connected fresh session with a few tool calls render **no bar at all** | Designer | IN SCOPE | §3 — both branches carry it; the guard gains `&& !tally`; §5 adds the test |

**Still missing:** the Designer, Security and CTO reviews — those sub-agents
failed on the host lock (`askpass: resource busy`) and have not completed.
