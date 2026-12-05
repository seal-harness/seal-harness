# Learnings: Mid-turn sub-agent completion delivery

**Captured**: 2026-12-04 (post-implementation, pre-PR self-reflect)
**Branch**: `fix/mid-turn-completion-drain`
**Incident**: session `20261204-040229-700` — three sub-agent completions never
delivered; the parent polled for 45 minutes and gave up.
**Diagnosis of record**: `docs/plans/2026-10-22-subagent-completion-delivery-diagnosis.md`

These are durable facts about the completion-delivery path that a future agent
should not have to rediscover.

---

## 1. The completion sidecar is drained in exactly ONE place, and that place is turn start

**The fact.** `readAndClearCompletions` (`Seal.Handles.Transcript`) has a single
production caller: `TurnEngine.runTurnBody` (`src/Seal/Core/TurnEngine.hs:947`),
at the top of a turn. Nothing in `Seal.Agent.Loop` referenced it before this
branch.

**Why it bites.** `wakeIdleSession` refuses to start a wake-up while a turn is
in flight (`Gateway/Send.hs:518`). If the parent stays inside one `runTurn` —
which it does whenever the model keeps making tool calls — the sidecar is never
drained again. The completion is not lost, just permanently invisible until the
model happens to end its turn.

**The tell in `seal.log`** (two lines, both Warning):
```
[idle-diag] wakeIdleSession: skipping (turn in flight); pendingCompletions=N
[completion-diag] N sub-agent completion(s) still pending when the turn ended
```
Repeated `skipping (turn in flight)` with a rising count *is* the bug. Two other
skip reasons (`wake mutex held`, provider-resolution early return) are benign in
comparison.

**How to confirm on a live session, without reading code:**
```bash
S=~/.seal/state/sessions/<sid>
wc -l "$S/agent-completions.jsonl"                          # pending, undelivered
grep -c '<subagent-id> completed' "$S/conversation.jsonl"   # 0 = never reached the model
```

## 2. The fix is a *parameter*, not an `AgentEnv` field

`AgentEnv` (`src/Seal/Agent/Env.hs`) is built by hand in **54** places — 52 in
`test/Seal/Agent/LoopSpec.hs` alone — and `-Wmissing-fields` is a fatal warning
here. Adding a field means editing all 54 or the build breaks.

`runTurnWithCompletions :: AgentEnv -> IO [Message] -> Text -> [AttachmentRef] -> App ()`
threads the drain where it is actually needed (the loop), keeps
`runTurn`/`runTurnWithAttachments` unchanged, and costs **one line** at the one
call site that needs it. Check the blast radius before adding a record field:
`grep -rc '<firstField> =' src/ test/`.

## 3. Deliver completions into the loop's in-memory conversation, not the file

This is option **C** in the diagnosis doc §6 — the one it recommends and that
was deferred in favour of the one-line durable-write fix (D1).

Why it is right: `Seal.Agent.Loop` builds the model's context from `prior <-
itwReadConversation`, a direct file read taken *before* `goWithRetry`. A write
into the transcript "behind the loop's back" can lose a race with that read
(diagnosis §3, measured 100% miss at production conversation size) and desyncs
the writer's positional diff. Appending to the loop's own `[Message]` means the
completions travel *with* the list the writer is asked to record — alignment
holds by construction, with no extra fsync and no second source of truth.

## 4. Tool calls are `mapM`'d, so the drain fires after each *batch*, not each call

`results <- mapM dispatchOne toolUses` — the whole batch runs, then the loop
recurses into `go`. A completion arriving **during** a blocking tool call
cannot be delivered until that call returns; the turn is held by the opcode and
interrupting a running opcode is not on the table. That is deliberate, and there
is a test pinning it. In the incident the `sleep 600` did return, and the next
request carried the verdicts — which is exactly the improvement.

## 5. Two drains must not double-deliver

The engine still drains at turn start (and records the durable
`subagent-completion` entry for what it finds). The loop's drain runs on the
first `go` of the same turn. This is safe **only because
`readAndClearCompletions` is destructive** — it clears the sidecar as it reads.
If that ever becomes a non-destructive peek, this becomes a double-delivery bug.
There is a test for it.

## 6. Test-infra gotcha: `NewSpec`'s temp dirs accumulate in `/tmp`

`test/Seal/Command/NewSpec.hs:79 tempSealPaths` names its directory with
`show <$> atomicModifyIORef' uniqueCounter`, and `uniqueCounter` restarts at 0
in every process. Repeated local runs reuse `seal-new-spec-0`, `-1`, … and
`listSessions` then sees two sessions where the test expects one:

```
expected: [Nothing]
  but got: [Nothing,Nothing]
```

This reproduces on `main` and is unrelated to any change in this branch. Clear
with `rm -rf "$(python3 -c 'import tempfile;print(tempfile.gettempdir())')"/seal-new-spec-*`
before believing a `Seal.Command.New` failure. A real fix would mix the pid into
the suffix.

## 7. Not fixed here, and it matters

A `CsError` child still reaches its parent with **no cause**:

| defect | site |
|---|---|
| `crError = Nothing` on the worker path | `Delegation.hs:768` |
| correlation ref is the literal `"<worker>"` | `Worker.hs:691` |
| children are given `aeLogPath = Nothing`, and `appendSessionLog Nothing` is a no-op | `Worker.hs:442`, `Log.hs:58` |

So a child that dies of a provider error produces a transcript entry whose
`failure` has `cause: provider-error, ref: "<worker>"` and — because the log
path is nothing — no operator-visible record anywhere. The parent sees
`status=CsError` and nothing else. The `TurnFailure` vocabulary exists; it is
being dropped at the delegation boundary. Deserves its own issue.
