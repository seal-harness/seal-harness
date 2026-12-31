# Sub-agent transcripts and status — Design

**Status**: revision 4, for the design review gate.
**Requirements**: `docs/superpowers/requirements/2026-12-14-subagent-transcripts-requirements.md` (frozen 2026-12-14).
**Branch**: `feat/subagent-panel`

> The requirements document is the frozen baseline. Reviewers should not reopen
> it; findings that contradict a stated constraint or an out-of-scope item are
> CONSTRAINT CORRECTIONS, and findings that would change user-facing behaviour
> are NEW REQUIREMENTS for human decision.

## What round 3 changed (revision 3 → 4)

Round 3 returned three CHANGES REQUIRED (CTO, Product, Security); the Architect
had not reported when revision 4 was written. Six defects were mine, and one was
a **false status claim in my own triage record**, which is the worst of the six:

| # | Verified problem | Revision 4 |
|---|---|---|
| 1 | **A provider-resolution failure writes nothing at all.** The `Left err` branch returns at Worker.hs:355, *before* `withIndexedTranscript` (:362) and `writeChildMeta` (:368) — so that child leaves an empty directory. That is exactly DW6's case | Write the spawn record **before** provider resolution |
| 2 | **A timeout or kill leaves `running` forever** (`runChildWithTimeout = timeout`, Delegation.hs:148) | Put the settle write in the masked `onException` (Worker.hs:472-477), which fires on every way out |
| 3 | **`Ended` was an invented sixth state** that contradicts the frozen five-word table, lands in no counter (the tally would read `● 0 ● 0 ● 0` beside a visible row), belongs to neither group, and its timer grows forever | **Withdrawn.** Fixes 1+2 make the case unreachable. Crash/timeout is `Failed`, per the baseline |
| 4 | **`projectState`'s `killed : Bool` had no source** — round 2 killed `rrrSuppressAnnounceReason` and nothing replaced it | **Delete the parameter.** `csInterrupted → stopped`; `csTimeout` is a separate constructor so they cannot collide |
| 5 | **DW10 (the transcript turn row) is absent from the design**, and `gate-round2.md` row 15 falsely claimed it was added | **STILL NOT DONE.** Row 5 of revision 4 also claimed a "§5" that does not exist. Open work item, unbuilt — see "Not designed" below |
| 6 | **"the same one-line summary `toolLabel` already builds" was false** — `rg toolLabel -g '*.hs'` → zero hits; it is TypeScript-only (currentTool.ts:10) | A **new** server-side formatter, stated as new and not required to match the client's |
| 7 | **Redaction was under-specified** — `raw` ships the verbatim line, windowing needs `redactionScanMargin`, and the slice route is a second reader | **OUT OF SCOPE by operator decision** — redaction is separate work. This design adds none and claims none. Stated as a dependency in §1 |
| 8 | **`activity` is tool input and was outside the control filter** | Control/bidi filtered like `goal`/`report` (row integrity, not secrecy). Secret redaction of it is out of scope with the rest |
| 9 | **The recursive walk followed symlinks** — a name check does not stop a link to another parent's child or into `~/.seal/keys` | `getSymbolicLinkStatus`/`isDirectory`, refuse links (pattern: AgentMetaCache.hs:158) |
| 10 | **`report` is outside any redaction** (the last assistant message is `CbText`, never a tool result) | Stated plainly as a limit of this feature, in §1 and in the Requirements' stated limits |
| 11 | **`again` named no authorizer, and would produce a top-level peer** (`authorizeHandoff` builds `topLevel=True` at depth 0, TurnEngine.hs:880) — a session, not a panel row | §4 pins the topology and the authorizer, and restores the goal echo |
| 12 | **DW3 (focus return, stacking) had no design at all** | Specified |
| 13 | **Neither `stopped` nor a blank state mapped into the counters** | Mapping stated and tested |
| 14 | PR 2 was still too big | Split further below; **PR 0 is a spike** answering one question (whether Send again is buildable at all) |

## What round 2 changed (revision 2 → 3)

Round 2 returned three CHANGES REQUIRED (Product, CTO, Security); the Architect
errored and the Designer timed out. Every blocker below was re-verified against
source before revision 3 was written. Two round-2 claims were **false** and are
recorded here so they are not re-raised:

- **"A GET can create a directory under `~/.seal/state/sessions`."** No. A
  sid-derived index path is wrong for a child, but `ensureIndex` returns early
  when `conversation.jsonl` is absent (ConvIndex.hs:368) and `buildIndex` refuses
  without it (:305) — no write, no mkdir. What remains is a *staleness* bug, not
  a reachability bug.
- **"Two children share a part-cache key (cross-session disclosure)."** No.
  `PartKey` already carries `_partKey_session` (ToolResultPreview.hs:193) and the
  call site passes `sidTxt` (API.hs:4983). This was an error in revision 2 that
  round 2 caught; a false security finding is worse than a missing one.

The blockers that survived verification, and what revision 3 does about each:

| # | Verified problem | Revision 3 |
|---|---|---|
| 1 | **Stop is a no-op.** `crhInterrupted` is read nowhere (`rg` → definition + a stale comment). The loop polls `aeAbortFlag` (Loop.hs:482). A child would run on, then flip `Stopped`→`Done` | Stop calls `setSessionAbort (adAbortReg deps) childSid` — the call the session Stop already makes (API.hs:562), on the same registry (`cdAbortReg chanDeps`, Serve.hs:751/787/912). `interruptAgent` only for the display word |
| 2 | **A restart loses name, outcome, duration, provider.** `writeChildMeta` writes `smAgent = Nothing`, `smAgentName = Nothing` and copies the parent's provider/model (Worker.hs:526-537) | Write a durable child record at spawn and at settle (see §3). This is the operator's decision: make it durable, not "unknown ⇒ failed" |
| 3 | **Grandchildren are invisible.** `listChildSessions` descends one level (Store.hs:209-232); a grandchild lives at `…/agents/<child>/agents/<grandchild>` (Worker.hs:336) | A recursive walk with hard depth **and** count caps |
| 4 | **"What it is doing now" has no source.** `AgentStatus` carries no tool (Registry.hs:59-60); child tool calls are explicitly not emitted (Worker.hs:446) | The child writes its current tool into its durable record at each step; the panel reads it. No new frame needed for this field |
| 5 | **No emitter can reach the broker.** No module under `src/Seal/ISA/` imports `Seal.Gateway`; `AgentStartWiring` has no broker field | A `Maybe` callback beside `aswOnIdleCompletion`, closed over `tdBroker` at the wiring site |
| 6 | **The child page shows the parent's model.** `handleTranscript` reads `srActive` (API.hs:4930-4934) | Read the requested session's own meta |
| 7 | §2 put a finished `state` on the wire while §4 defined a client-side projection needing three fields the payload lacks | Projection is **server-side**, once, tested in Haskell |
| 8 | Send again reimplements authorization, or bypasses it | Dispatch `AGENT_MANAGE`, and if that needs wiring the gateway cannot build, the design says so and the operator decides |

## What revision 1 got wrong

Review caught four false foundations. All four were re-verified against source
before this revision was written:

1. **`SubagentRunRecord` is never written in production.** `createRun` and
   `completeRun` have zero call sites outside `RunRecord.hs` and its spec; only
   `cancelRunsForParent` (API.hs:573) and `shouldDeferDelivery`
   (Ops/Agent.hs:992) touch the registry, and both only read it. The same is
   true of `saveRunRecordToDisk`/`loadRunRecord`. Revision 1's "run records carry
   everything, no new persistence" was false, and the panel would have shown an
   always-empty list.
2. **`GET /api/sessions/:id/agents` is already taken** (API.hs:623) by
   `handleSessionAgents` — the session-scoped **agent-defs** list that feeds the
   Session setup agent dropdown. Revision 1 would have shadowed or broken that.
3. **A nested child broadcasts nothing.** `Worker.hs:374` makes the run-start
   hook a no-op unless `topLevel`, and `aeOnToolCall = \_ _ -> pure ()`
   (Worker.hs:446). A plain `AGENT_START` child is `topLevel = False`, so it emits
   no thinking/running/ended state and no tool call. Revision 1's "live updates
   need no new event kind" was false for exactly the feature's subject.
4. **The record's outcome cannot be trusted for failure.** `outcomeForResult`
   maps `CsFailed -> (OutcomeOk, EndComplete)` (RunRecord.hs:700) and the
   registry maps `CsFailed -> Stopped` (Registry.hs:222). Only `crStatus` on
   the `ChildResult` is truthful. A projection on `rrrOutcome` would render a
   failed child as **done**.

Each of these changes the plan, so the design below is restructured rather than
patched.

## The decision: a durable per-child record, written where the child already lives

Round 1's answer was "read the disk, not the registry" — right, because the
run-record registry is never written. But round 2 showed plain disk is not
enough either: a child's `session.json` cannot name the agent (`smAgent =
Nothing`, `smAgentName = Nothing`), cannot report an outcome, and copies the
parent's provider/model. Nor can it say what the child is doing now.

So: **write the missing facts, at the moment they are known, into the child's
own directory.** Nothing new is invented — the child already has a durable
home at `sessions/<parent>/agents/<child>/`, and a settle-time file is written
there today (`entries.jsonl`, via the child's transcript handle).

### The record

`sessions/<parent>/agents/<child>/agent.json` — one file, written atomically
(the same `writeMetaFileAtomic` shape as `session.json`, Store.hs:149), mode
0600, in the child's own 0700 directory:

```json
{
  "agent": "seal-researcher",
  "provider": "ollama-cloud",
  "model": "glm-5",
  "spawn": "background",
  "depth": 1,
  "startedAt": "2026-12-14T14:02:11Z",
  "endedAt": "2026-12-14T14:04:25Z",
  "state": "done",
  "cause": null,
  "activity": null
}
```

It also carries `parentSession`, so the parent binding (§1) has a source that
does not depend on the registry or on a `session.json` that a failed child never
writes.

Written **three** times, on the child's own thread:

- **at spawn, BEFORE provider resolution.** This ordering is load-bearing: the
  `Left err` branch returns at Worker.hs:355, before `withIndexedTranscript`
  (:362) and `writeChildMeta` (:368), so a spawn record written later would not
  exist for a child whose provider failed — which is precisely DW6's case.
  Fields: `agent`, `parentSession`, `depth`, `startedAt`, `state: "running"`,
  and `provider`/`model` from `defNamedProvider` (Worker.hs:351 — a `Maybe`,
  because `adProvider`/`adModel` are non-`Maybe` but may be empty), marked as
  *attempted*. They are rewritten from the resolved `ChildProviderInfo` once
  resolution succeeds, and the rewrite preserves any `activity` written in
  between (read-modify-write, stated so it is not a lost update).

  **`spawn` is not in the record.** `SpawnMode` exists only in the ISA layer
  (Agent.hs:738) and the run record; `DelegationWorkerDeps` and `ChildTask` carry
  no spawn mode, so nothing at the child can write it. Rather than thread a new
  field through the delegation seam for a builder-facing value, the record omits
  it: nothing in the requirements displays spawn mode.
- **at each tool call**, by the body of `aeOnToolCall` (called for every dispatch
  in the shared loop, Loop.hs:751 — it is a no-op for children only because
  Worker.hs:446 gives it an empty body): `activity = {tool, line}`, and only when
  the `(tool, line)` pair changed.
- **at settle, inside the masked `onException`** (`generalRun`, Worker.hs:472-477,
  whose `ended` fires on every way out including an async kill and a timeout):
  `state`, `endedAt`, `cause`. A settle never overwrites an `endedAt` that is
  already set.

`state` stores the raw `ChildStatus`, written by the settle site from the
`ChildResult` it already holds. §4 projects from the stored value to the word;
nothing else projects.
`cause` uses the closed vocabulary that already exists: `causeWire`
(TurnFailure.hs:265), never `show e`.

**One writer, and the settle is in the right place.** Two rounds of review found
the same hole: `generalRun`'s mask starts at Worker.hs:378, but `resolve` (:344),
`withIndexedTranscript` (:362) and `writeChildMeta` (:368) all run before it, and
`catchChildSync` catches outside the builder entirely (Delegation.hs:731). So a
timeout or kill anywhere in that span left `state: "running"` forever — and the
`Left err` provider-failure branch returns at :355 without ever reaching the
settle at all.

The fix is not a bigger mask inside the worker. **The settle write moves to a
`finally` around the whole forked child body**, where the `ChildResult` is built
(Delegation.hs:739-750, :979-985). That place:
- runs however the child ends — normal return, synchronous throw, `timeout`'s
  async exception, `killThread`, or an early `Left err` return, because it wraps
  the whole call rather than the inner action;
- already computes `crStatus` from `cwoExitReason`, so it is the one site that
  can tell `CsTimeout` from `CsInterrupted` (the worker thread cannot — see
  `catchChildSync`, Delegation.hs:141-142);
- needs no `childStatusFor` export and no second projection site;
- is still exactly one writer.

So `agent.json` is written by **two components at two different moments**: the
spawn and `activity` lines by the worker (which is the only thing that knows the
resolved provider and the tool in flight), and the settle line by the
orchestrator's `finally`. That is one writer per field, and it is the honest
statement — not "the worker owns the file".

**A settle never overwrites an `endedAt` that is already set**, with one stated
exception: the orchestrator's `CsTimeout`/`CsInterrupted` settle is authoritative
over a worker-written `running`, and it is applied after the worker's own write.

`state` stores the raw `ChildStatus`, written by the settle site from the
`ChildResult` it already holds. §4 projects from the stored value to the word;
nothing else projects.
`cause` uses the closed vocabulary that already exists: `causeWire`
(TurnFailure.hs:265), never `show e`.

**One writer per field, and it is sequential.** A child runs one turn at a time;
the loop dispatches tools with `mapM` (Loop.hs:669), not concurrently, so the
spawn and activity writes never contend. The gateway's Stop writes nothing here
— it sets the abort flag.

**The settle line has a different writer, and that is deliberate.** `catchChildSync`
rethrows async exceptions untouched (Delegation.hs:141-142), so the worker cannot
tell a `Timeout` from a `ThreadKilled`; it sees only "an async exception". The
caller can: `runWorker` gets `Nothing` from `timeout` and builds
`mkTimeoutResult` with `CsTimeout` (Delegation.hs:917-925, :979-984). So the
settle line is written by **whoever holds the `ChildResult`** — `runWorker` — for
both the normal and the timeout path. That costs `SealPaths` being threaded to
`runWorker` and abandons the neat "the worker owns the file" framing; the honest
statement is *one writer per field*, not one writer per file.

If that threading proves worse than it looks, the alternative is to thread an
explicit reason `IORef` through `withHeartbeat`'s teardown (Delegation.hs:160-172,
which already owns the kill) so the worker can settle correctly itself. Either
way, **a timeout must never be written as `stopped`**: the requirements say a
person must not be told the operator stopped what the provider timed out.

Why the worker writes it: the worker is the only component that knows these
facts at the moment they become true, for **both** a plain child and a nested
one. The opcode does not (it has no per-turn visibility), and the gateway does
not (it is not running the child). This keeps the write inside the child's own
directory, so it needs no new capability and cannot reach `~/.seal/` state that
an agent should not touch — the child may already write `entries.jsonl` and
`conversation.jsonl` there.

**`activity`** is the one field the panel's "what it is doing now" line needs
and nothing currently records. The child's loop calls `aeOnToolCall` with the
tool name and input; for a **child**, that hook is a no-op today
(Worker.hs:446). Revision 3 gives it a body that rewrites `agent.json`'s
`activity` to `{tool, line}` — the same one-line summary `toolLabel` already
builds for the parent (`core/sessions/currentTool.ts`), computed server-side
from the opcode name and the input's most telling field.

Write volume: one small file per tool call, in a directory the child is already
appending to per entry. It is not free, but it is bounded by the child's own
work, and it is the only way DW5's headline line can be true.

### What the panel then reads

`listDescendantSessions` (recursive, §2) → for each descendant, read
`agent.json` (one small read) → the list is complete. No transcript parsing, no
`ensureIndex`, no reconstruction, and the same answer before and after a gateway
restart.

The `goal` is **not** duplicated into `agent.json`: it is already durable as the
child's first user message, and `streamFirstMatch` (StrictIO.hs:52) reads it
without parsing the whole file. The `report` is the child's last assistant
message, read the same way from the end — and only when `state == "done"`, since
a timed-out child has no final message and its partial text must not be shown as
a report.

### 1. Gateway: resolve a child's transcript directory

Same change as revision 1, and still the smallest part. It goes **inside**
`Seal.Gateway.Transcript`, not as a new parameter: `readTranscriptEntriesTimed`
and its wrappers are called from six library sites and twelve test sites, and
it derives four paths from the sid. One private helper, used by all of them:

```haskell
-- | Where a session's transcript files live: its own dir when it has one,
-- otherwise the child dir under the parent that started it. The same
-- resolution Seal.ISA.Ops.Session.sessionReadDir performs, so the opcode and
-- the gateway cannot disagree about where a child's transcript is.
sessionReadDir :: SealPaths -> SessionId -> IO FilePath
sessionReadDir paths sid = do
  own <- doesFileExist (sessionConversationPath paths sid)
  if own then pure (sessionDir paths sid)
  else maybe (sessionDir paths sid) snd <$> resolveChildSessionPath paths sid
```

Export it from `Seal.ISA.Ops.Session` if that is where it belongs; do **not**
add a third copy of the same logic.

**Two further bugs this exposes, both in scope because the child page depends on
them:**

- **`handleTranscript` uses the *active* session's model and timestamp**
  (API.hs:4930-4934: `active <- readIORef (srActive …)`), so a child's entries
  would be reconstructed with whatever tab happens to be focused. The handler
  must read the requested session's own meta (falling back to the child's
  `session.json`), not `srActive`.
- **`srActive` has a second reader**: `handleToolResultSlice` reads it at
  API.hs:4977-4978 and reconstructs a child's part with the focused tab's model,
  so a tool result would come back under the wrong model even after the sizes are
  fixed. Both sites are fixed in PR 1.
- **`handleToolResultSlice`'s staleness check** is wrong for a child, but it is
  **not** a disclosure bug. `PartKey` already carries the session
  (`_partKey_session`, ToolResultPreview.hs:193) and the call site passes
  `sidTxt` (API.hs:4983), so two children cannot share a key. The real residual
  defect is narrower: the key's `_partKey_transcriptBytes` is summed from
  `sessionConversationPath paths sid` and friends (API.hs:4979-4980), which for a
  child resolve to `sessions/<child>/…` and read 0 — so growth is never detected
  and a stale slice can be served for the *same* child and entry. Fix: take the
  sizes from the resolved directory. Worth doing; no security claim attached.

  (An earlier draft of this revision called that "cross-session content
  disclosure". That was wrong, and a false security finding is worse than a
  missing one — it would have gone into the PR body and retired a reviewer who
  could have found something real.)

**All four paths, not one.** `readTranscriptEntriesTimed` derives
`sessionTranscriptPath`, `sessionConversationPath`, `sessionEntriesPath` and
`sessionConversationIndexPath` from the sid (Transcript.hs:209-213, 241,
253-260). Making only the first three directory-aware would leave `ensureIndex`
pointed at `sessions/<childSid>/conversation.idx`. That is not the `~/.seal/`
hazard a round-2 finding claimed — `ensureIndex` returns early when
`conversation.jsonl` is absent (ConvIndex.hs:368) and `buildIndex` refuses
without it (:305), so nothing is created — but it *is* a wrong path, and the one
place where the index would be consulted for the wrong session. Resolve all
four from the one directory.

**Secret redaction is OUT OF SCOPE — handled separately by the operator.**

`Seal.Gateway.Transcript` applies no redaction at all (it renders
`CbToolResult` parts verbatim and ships a `raw` field carrying the on-disk line,
Transcript.hs:512/:592/:835). Today that is harmless for a child because a child
sid through the gateway returns `[]`; after this change it returns the child's
real transcript, so this feature widens the *readership* of a file the separate,
deferred redaction work is about.

The operator is addressing redaction as its own piece of work, so **this design
adds no redaction and makes no claim that the display is safe.** It states the
dependency plainly: *the sub-agent panel renders child transcripts with whatever
redaction the gateway already has — none today — and the separate redaction work
closes that.* Recorded in Requirements as a stated limit of this feature, not a
requirement it meets.

Two things stay in scope regardless, because they are not about secrets:

- **Control and bidi filtering** of `goal`, `report` and `activity`, so a newline
  or U+202E in model-authored text cannot forge or reorder a row. That is row
  integrity, not secrecy.
- **No new tool input reaches the wire** beyond `activity`'s one-line summary,
  which is the operator's own delegation, shown to the operator.

**Parent binding is not decorative.** `resolveChildSessionPath` returns the
first parent whose `agents/<sid>/` contains a conversation file, in
`listDirectory` order (Paths.hs:382-410) — unspecified. So
`/sessions/A/subagents/<child-of-B>` would render B's child under an A
breadcrumb, and `handleTranscript` answers 200+`[]` for an unknown sid rather
than 404 (API.hs:4926-4928), so a wrong parent looks like an empty transcript.
The child routes read the child's own `agent.json`/`session.json` and require
its recorded parent to equal the `:id` in the path; mismatch is a 404. For
**Send again** this is not cosmetic — it would re-run B's goal under A.

### 2. Gateway: the panel's list and a child's task

A new route, at a path that does not collide:

```
GET /api/sessions/:id/subagents
```

camelCase, because that is what every other per-session gateway read uses
(`/transcript` emits `id`/`timestamp`/`payload` via `teLineToFrontend`,
Transcript.hs:499; `SessionInfo` is camelCase; API.hs:5191 states the rule
explicitly). Revision 1 said snake_case and cited `/transcript` for it — that
citation was wrong.

```json
{
  "agents": [
    {
      "runId": "seal-researcher-3f2a",
      "agent": "seal-researcher",
      "childSession": "w-8c1e",
      "parentSession": "w-1a2b",
      "depth": 1,
      "spawn": "background",
      "state": "running",
      "startedAt": "2026-12-14T14:02:11Z",
      "endedAt": null,
      "goal": "Where does the picker get its model list?",
      "report": null,
      "transcript": "available"
    }
  ]
}
```

Built as: `listDescendantSessions paths parentSid` → for each descendant,
read `session.json` and the first/last transcript messages; join the live
registry by `aiSession` for `state`, and take `crStatus` from `aiResult` when
present.

**Fields deliberately absent**, per the requirements' "and nothing else":

- **`steps` and per-row token counts.** Nothing persists a step count, nothing
  computes a child's tokens (`ChildWorkerOutcome … 0 0`, Worker.hs:466), and the
  requirements ask for them only on the child's page summary. They are computed
  there, on load, from the child's own `entries.jsonl` — one read, no polling,
  no durable schema change. Revision 1 proposed adding `rrrSteps`/`rrrTokensIn`
  to the run record for a per-row view the requirements forbid.
- **per-row `outcome`.** The five-word state covers it.

**Cost, and the caps that bound it.** The walk is over disk, so it must be
bounded by something the request controls, not by a spawn-time config:

- **depth cap**: an explicit constant (not `max_spawn_depth`, which is a
  spawn-time check that the tree on disk may already exceed). A tree deeper than
  the cap is truncated with a stated message, not silently cut.
- **count cap** per response (say 200) plus a `truncated` flag, so a pathological
  parent cannot make one GET unbounded.
- **one small read per child** (`agent.json`), and **two** transcript reads per
  child (first user message, last assistant message) only when the row needs
  them — and both via `streamFirstMatch`/tail-seek rather than a full parse
  (`entries.jsonl` is not re-read per child).

Nested children multiply the walk. Say the bound and measure it in the PR: a
session with 20 children and 5 grandchildren, panel open, under a stated budget.

**Security.** Every path is built from a `SessionId` obtained via `mkSessionId`
(the gateway validates `:id` and `:child`), and the walk re-validates each
directory name. No raw text reaches a path. The GET sits behind the same access
control as every other `/api/sessions/:id/*` read; the two POST routes are
covered by `guardApplies` (POST is guarded, API.hs:329-344), stated rather than
assumed. No opcode gains an `again`/`stop` action: an operator re-run and an
agent self-restart are different capabilities and must not converge.

### 3. Gateway: a live frame for a child's state

The one place revision 1 was simply wrong. A plain child emits nothing, so the
panel needs an emission point. Two frames, both reusing the existing
all-subscriber `BeActivity` (StreamBroker.hs:493) with the **child's** session
id, which the frontend already receives regardless of focus (live.ts:70,
socket.ts:152):

- **on spawn**, after `startAgent` succeeds: `{kind: "subagent", state: "starting"|"running"}`;
- **on settle**, in the completion callback that calls
  `registerCompletedAgentResult`: `{kind: "subagent", state: "done"|"failed", outcome}`.

**Where the emission actually goes.** Not from `Ops/Agent.hs`: no module under
`src/Seal/ISA/` imports `Seal.Gateway` at all, and `AgentStartWiring` has no
broker field (Agent.hs:673-700). An earlier draft claimed "the opcode already
holds both handles"; it does not.

The small change is a pair of `Maybe` callbacks beside the existing precedent
`aswOnIdleCompletion` (TurnEngine.hs:1586), closed over `tdBroker` at the wiring
site — for example `aswOnSpawn` and `aswOnSettle`. No new field shape, no
`Seal.ISA` → `Seal.Gateway` import edge, and the nested wiring at
TurnEngine.hs:1855 sets them the same way it already sets `aswOnIdleCompletion`.
That keeps the ISA layer ignorant of the broker, which is the whole point of the
trust split.

**Fallback when no frame arrives.** The panel also reacts to the parent's own
`activity` frames and refetches on a parent `tool-call`. Two honest caveats:
that trigger fires only for depth-1 spawns (a grandchild's spawn emits no parent
tool-call, because the child emits nothing — Worker.hs:446), so depth ≥ 2 relies
on the callback path alone; and a refetch per parent tool call is one full list
walk, which on a long turn is many. Debounce it, or refetch only when the step is
an agent spawn.

With the connection down the panel shows the last known state through the
existing `OfflineNotice` (requirement 12) — name it, rather than leaving "says
so" to the implementer.

### 4. Frontend: the panel, the child page, and the actions

**Core** (`frontend/src/core/agents/`, new):
- `agents.ts` — fetch + decode `GET /api/sessions/:id/subagents`, shaped like
  `core/api/files.ts`.
- `panel.ts` — the store, modelled on `core/files/panel.ts`
  (`loading | ready | failed`, `refresh()`, `watch(live)`).
- **The projection is server-side.** §2's payload carries a finished `state`
  field, so the client has nothing to project from; an earlier draft also
  defined a TypeScript `projectState` taking three inputs the payload does not
  carry. Resolve it one way: the gateway projects, the payload carries the
  answer, and the frontend only renders. That is also what makes the projection
  testable in the language the other gateway rules are tested in. What follows
  is the gateway's rule, written once:

  ```haskell
  -- | The panel's one word for a run. One real source for failure: the
  -- ChildStatus stored in agent.json by the worker, which is the child's own
  -- crStatus. Never the run record's outcome (CsFailed maps to OutcomeOk,
  -- RunRecord.hs:700) and never the registry's display status (CsFailed maps
  -- to Stopped, Registry.hs:222).
  projectState :: ChildStatus -> AgentState
  ```
  | stored `ChildStatus` | Panel word |
  |---|---|
  | `CsCompleted` | `done` |
  | `CsFailed`, `CsError` | `failed` |
  | `CsTimeout` | `failed` |
  | `CsInterrupted` | `stopped` |

  That is the whole rule: four constructors to four words, plus `starting` for a
  row whose `agent.json` says `state: "running"` and whose registry entry is
  `Starting`. There is no `killed` input and no `Ended` word — round 3 deleted
  the first because it had no source, and withdrew the second because the frozen
  requirements close the vocabulary at five and it landed in no counter.

  **A row with no readable `agent.json`** (a child from before this change, or a
  corrupt file) shows **no state word** — a blank in that column, with the row
  still listed and still opening. It is counted in **no bucket**, and the tally
  says how many such rows there are (`● 3 ● 2 ● 1 · 2 unknown`) rather than
  inventing a word. Round 3's "⇒ `Failed`" and round 4's "without a state" were
  two different answers; this is the second, and the tally invariant is stated
  with it: **counters + unknown = rows, always.**

  **Precedence rule** (reviewer 2's S6): a settled `ChildStatus` wins over any
  live status, because a stale runtime entry is exactly what
  `registerCompletedAgentResult` leaves behind. Tested for the conflicting case.

  **The inputs come from `agent.json`, not from the registry.** Revision 2 took
  a `killed` flag from `rrrSuppressAnnounceReason`, written only by
  `cancelRunsForParent` (RunRecord.hs:620) — which mutates records that are never
  created, so that input was always false. Revision 4 deletes it: the worker
  already has the distinction structurally (abort → `CskAbort` →
  `CerInterrupted` → `CsInterrupted`, Worker.hs:499-505), and `CsTimeout` is a
  separate constructor, so the two cannot collide.

  **No child can be left without a settled state** after fixes 1 and 2 of
  revision 4: the spawn record is written before provider resolution, and the
  settle write sits in the masked exception path, so a timeout and an async kill
  both settle. A child that ended therefore has an ended state on disk.

**UI** (`frontend/src/ui/session/`):
- `AgentsPanel.tsx` — the aside, `list-head`, two group headings, fixed-height
  rows. Files panel is the model; CSS is additive in `styles/app.css`.
- `AgentTally.tsx` — the three dot counters, `title` + `aria-label` in words.
- `SubagentPage.tsx` — breadcrumb, run summary (steps and tokens read here, not
  per row), the existing `Transcript` read-only, no composer, and one line of
  copy saying why (requirement: the page must not look broken).
- `PageHead.tsx` — the `agents` control, placed **immediately before** `files`
  (the requirements say "immediately before", not "beside").
- `SessionPage.tsx` — the split gains a second aside. Today it renders
  `FilesPanel` as one conditional (`SessionPage.tsx:248`); both panels become
  independently open, ordered `conversation | Files | Sub-agents` so Files stays
  nearest the conversation. Nothing stacks today, so this is new layout work,
  not a tweak.
- **Focus (DW3).** Each panel's open control holds a ref; closing the panel
  returns focus to that ref — the pattern `FilesPanel` already uses
  (`SessionPage.tsx:248`, `filesButton.current?.focus()`). Both panels' close
  buttons are in the tab order, and opening one does not move focus into it (the
  Files panel does not, and matching it keeps the two consistent).

**The counters (DW2).** Three buckets, and every row lands in exactly one:

| Panel word | Bucket |
|---|---|
| `running`, `starting` | running |
| `done` | done |
| `failed` | failed |
| `stopped` | failed |

`stopped` is **not** counted as failed. The baseline's `Failed` explicitly
excludes "interruption that was not the operator's", so counting the operator's
own Stop there would miscite it and would show someone their own action as a
fault. Instead `stopped` is its own count, shown only when non-zero:
`● 3 running ● 2 done ● 1 failed · 1 stopped`. That is a fourth figure beside
three dots rather than a fourth colour, and the invariant is
**running + done + failed + stopped + unknown = rows**.

> **This changes the frozen three-counter rule (done-when 2) and needs operator
> sign-off.** It is recorded as a decision for the human, not taken here.

**The failed row's words (DW6).** The row must name *what failed* in words a
person can act on. The payload's `cause` is `causeWire`'s closed vocabulary
(TurnFailure.hs:265), mapped to a sentence client-side — the same five
categories the turn-failure card already renders. It is **never** `crError`
and never `show e` (`Delegation.hs:732`), which `TurnFailure.hs:12-26`
documents as able to carry a vault value or a `~/.seal/` path. Where a raw
detail is wanted, `scrubDetail` (Scrub.hs:65) first. The provider and model come
from `agent.json` (written at spawn from the resolved `ChildProviderInfo`), not
from the parent's `session.json`.

**`goal` and `report` are free text and need a control filter.** Not
`sanitizeField` — that is a three-step text-report sanitiser whose length bound
and newline handling are wrong here (Profile/Types.hs:130-146). What these two
fields need is the *control and bidi* half of it: a newline in `goal` forges the
row's state word, and a U+202E reorders it. So: strip Cc/Cf/Zl/Zp and collapse
whitespace; do not bound the length (the child page shows them whole, and the
row clips with `.clip`).

**The report is only a report when the child completed.** On a timeout,
`runChildWithTimeout` kills the thread (Delegation.hs:148) and no final assistant
message is written — the "last assistant message" is a partial answer. Show
`report` only when the settled state is `done`; otherwise omit the line rather
than mislabel a fragment. Do not let a `NO_REPLY` summary become a report either.

**The actions.** Two new gateway routes. Both are state-changing, so both are
covered by `guardApplies` (POST, API.hs:329-344) **and** both check the parent's
archived marker server-side (constraint 4 is not enforceable client-side: archive
is a marker file, `SessionMeta` has no field for it, Store.hs:242-251).

```
POST /api/sessions/:parent/subagents/:child/stop
POST /api/sessions/:parent/subagents/:child/again
```

Both take **no body**; the child id in the path is the only input. Unknown fields
are rejected with 400, so no client can POST a `goal` or an `agent` and obtain an
arbitrary spawn.

- **Stop** must actually stop. `interruptAgent` (Registry.hs:285) writes one
  display field and reaches nothing; the flag a child's turn loop polls is
  `aeAbortFlag` (Loop.hs:482), which is `lookupOrCreateAbortFlag` on the child's
  own sid (Worker.hs:399, 450). The gateway already holds that registry: it is
  the *same object* as the session stop's (`cdAbortReg chanDeps`,
  Serve.hs:751/787/912). So:

  ```haskell
  setSessionAbort (adAbortReg deps) childSid   -- the real stop
  interruptAgent (bRuntime backends) subagentId -- the display word, if a live entry exists
  ```

  Descendants: the same recursive walk, each child stopped the same way.
  `cancelRunsForParent` stays for the session-level Stop and is not reused here.

  Two things to state rather than discover:
  - **A stop that arrives between spawn and the first turn** can be cleared,
    because the flag has `afAcceptedAt = Nothing` and `beginTurn` clears
    unconditionally (Abort.hs:116-120). The session-level path solved this with
    `acceptedAfterStops` (Abort.hs:109); the child path must use the same trick
    or name the race.
  - **A child stopped by its own parent** via `AGENT_MANAGE stop` still
    `killThread`s and deletes its entry (Registry.hs:259), so it loses its row,
    while one stopped from the panel keeps it. That inconsistency is
    pre-existing; the panel should not promise otherwise.

- **Send again** dispatches the existing opcode rather than reimplementing a
  spawn. `AGENT_MANAGE action=handoff` is the established precedent for a
  human-authorized spawn that deliberately skips the role gate
  (`authorizeHandoff`, Agent.hs:892-901), and it already runs
  `runDelegateAsync` with a real worker (Agent.hs:1115). The route reads the
  agent def id and goal from the child's own directory — never from the client —
  and dispatches `AGENT_MANAGE` through the same opcode path.

  **The honest caveat, verified:** `AgentHandoffDeps` (which carries
  `ahdWorker`) is built only *inside a parent turn*
  (TurnEngine.hs:880, :1416), and it closes over that turn's `AppEnv`, config and
  capability set. The gateway does not build one today, and building one outside
  a turn means wiring `mkDelegateWorker` in the gateway — which is exactly the
  seam-widening this design set out to avoid. Two outcomes, and the design says
  which before implementation starts:
  1. If the worker can be built from the gateway's existing handles without
     widening `DelegationWorkerDeps`, dispatch and inherit `authorizeHandoff`,
     the depth cap, `aswPauseFlag` and the tab wiring for free.
  2. If it cannot, **Send again is not in this change**, and that is a scope
     reduction the operator must sign off — it is one half of done-when 6, not an
     engineering timebox outcome. The operator has said to attempt (1) and return
     before removing anything.

**Routing**: `/sessions/:parent/subagents/:child`; one new `Route` variant.

## Risks

| Risk | Mitigation / decision |
|---|---|
| **`agent.json` writes add I/O to every child tool call** | It is one small atomic write in a directory the child already appends a transcript entry to per tool call. If it measures badly, write `activity` on a change of tool rather than on every call. Measure in PR 2 and state the number |
| **Stop's spawn-window race** (a stop before the first turn can be cleared) | Use the `acceptedAfterStops` pattern the session path already uses (Abort.hs:109), or name the race in the code and the design. Tested |
| **Send again cannot be built from the gateway without widening the delegation seam** | The design says so explicitly, with the two outcomes and who decides. Not a "timebox" |
| **A child stopped by its parent loses its row** (pre-existing: `AGENT_MANAGE stop` deletes the entry) | Do not promise otherwise. The panel's own Stop keeps the row; a parent-stopped child disappears. State it in the row's copy if it recurs |
| **The run-record module is dead code with a misleading outcome map** | Filed, not fixed here: `createRun`/`completeRun`/`saveRunRecordToDisk`/`loadRunRecord` uncalled; `CsFailed → OutcomeOk` (RunRecord.hs:700); `crhInterrupted` read nowhere. The issue must name the dangerous parts, not just "registry empty" |
| **`srActive` is a real pre-existing bug** for any session read while another is focused | PR 1 fixes it; it is user-visible today and worth shipping on its own |
| **The child transcript reader does not redact** | OUT OF SCOPE — separate work by the operator. This design adds none, claims none, and states the dependency. It must never describe the display as safe |

## Testing

Every item is stated so it can be written RED first. Where a case is unreachable
by construction, it is not listed — a vacuous assertion is worse than none.

- **`projectState` (pure, total)** — the input is `(state, cause)` from
  `agent.json` plus an optional live `AgentStatus`, so the domain is the
  5-value `ChildStatus` × 5-value `FailureCause`-or-nothing, not the 30-cell
  cross product revision 2 invited. Write it as **precedence rules with one test
  each**, and one QuickCheck property: a settled state never yields
  `starting`/`running`. Plus the one genuinely conflicting case — a live
  `Running` registry entry alongside a settled `done` on disk — asserting the
  disk wins (that is what `registerCompletedAgentResult` leaves behind).
- **The durable record (the heart of the change)** — at spawn, `agent.json`
  exists with `agent`/`provider`/`model`/`spawn`/`depth`/`startedAt`/`state =
  running` and no others; at settle it has `state`, `endedAt`, `cause`; a second
  settle does not overwrite the first's `endedAt`; the file is mode 0600 in a
  0700 dir; a corrupt file is skipped by the reader, not fatal.
- **`activity`** — after a tool call the record's `activity` names that tool and
  a one-line summary; a secret-bearing opcode (`SECRET_MANAGE`) records no
  input line.
- **Gateway list** — a parent with no children (empty, and no button); two
  children; a **grandchild** (depth 2, indented under its parent — the case
  revision 2 could not see); a tree deeper than the cap (truncated with the
  stated message); a corrupt `agent.json` (row present, without a state);
  a child whose transcript is gone (`transcript: "missing"`, row still listed).
- **Parent binding** — a child of B requested under parent A is a **404**; the
  same child under its real parent is 200. Both routes, not just the GET.
- **Gateway transcript** — a child sid resolves the child dir; with `srActive`
  pointing at another session, a child's entries are still reconstructed with the
  *child's* model and timestamp; the part-cache sizes are taken from the resolved
  dir (a grown transcript invalidates the cached part for that same child).
  Redaction is **not** tested here: it is out of scope.
- **Gateway actions** — **Stop actually stops**: the child's turn ends, its
  `agent.json` settles, and a test with a long-running stub child asserts it
  stopped *doing work*, not that a registry field changed. Stop reaches a
  descendant. Stop on a settled child is a no-op success. A stop during the
  spawn-to-first-turn window is not silently lost. Both routes 404 on a wrong
  parent, 400 on a body with an unknown field, and refuse an **archived** parent
  server-side.
- **Frontend core** — store transitions; the tally omits zeros; a `subagent`
  frame for another parent's child is ignored.
- **Browser** — the panel opens; a child page opens; returning shows the parent's
  scroll place; the tally updates when a child settles; a stopped child's row
  remains and reads `Stopped`; an archived session offers neither Stop nor Send
  again.
- **Contrast** — measured on the **shipped** `styles/app.css` in both themes, per
  state, with the numbers in the PR. The mockups' `check.mjs` is not evidence for
  the app: it measures `mockups/subagents/`.

## Rollout

Three PRs, split by seam. Each stands alone.

1. **Transcript correctness (gateway).** The `sessionReadDir` resolution —
   unifying the three existing copies rather than adding a fourth, and putting
   the helper in a neutral module so `Seal.Gateway` does not import
   `Seal.ISA.Ops.Session` — plus the `srActive` fix and the part-cache size fix.
   **Independently shippable and valuable**: it fixes reading any session's
   transcript while another tab is focused, which is a user-visible bug today.
   Redaction is NOT in this PR; it is the operator's separate work.
2. **Durable child records and the list (gateway).** `agent.json` written at
   spawn / on tool call / at settle; the recursive descendant walk with its caps;
   `GET /api/sessions/:id/subagents`; the two `BeActivity` emissions; the two
   POST routes. Stop lands here (it is gateway-side and small); Send again lands
   here **only if** the worker can be built without widening the delegation
   seam — otherwise it does not land at all until the operator decides.
3. **Frontend.** `core/agents` (fetch, store, live reducer), the panel, the
   tally, the child page, the route. No gateway changes, so it cannot block on a
   backend question.

Nothing else is coupled: PR 3 needs 1 and 2; 1 does not need 2.

## Not designed (declared, not hidden)

Two things the requirements ask for that this design does **not** yet specify.
They are listed here rather than implied, because a gate cannot check what is
not written and a plan cannot schedule it.

1. **DW10 — the transcript's turn row names the agents and their states, not
   `AGENT_START`.** No rule, no work item. The shape it needs: `turnWorkParts`
   (labels.ts:63) builds the row from step labels via `whatRan` (labels.ts:38),
   which groups *verbs*; naming agents needs its own grouping by
   `AGENT_START`'s `id`, and a state source for a finished turn — which the
   turn's own record (or the children's `agent.json`) can supply, but the
   mapping is not written.
2. **DW3's panel stacking and focus return** are specified in §4's UI bullets but
   have no test and no layout change beyond "a second aside"; `SessionPage.tsx:248`
   renders one conditional today.

Both are **not** claimed as done anywhere in this document.

## Out of scope (restated so it is not re-litigated)

Steering a sub-agent; the CLI/TUI; delegating from the web UI; cost aggregation;
branch re-run; new notifications; the `AGENT_START` row's disclosure; and "a
parent is not told its child crashed" (turn-failure-visibility decision 4).
