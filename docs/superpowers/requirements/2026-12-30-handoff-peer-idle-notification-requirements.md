# Handoff peer: tell the originating session when it is waiting for input — Requirements

**Status**: approved 2026-12-30 (operator took defaults 1–4 and directed the
answer to 5).
**Branch**: to be cut from `main` (e.g. `feat/handoff-peer-idle-notice`)

**Frozen**: 2026-12-30. Changes from here are scope-change requests requiring
human sign-off, not review fixes.

**Amended 2026-12-30 by the operator** (plan review gate, Scope & Alignment
finding 1). The notice's rendered text departs from the "What the user sees"
example in two ways, both accepted explicitly:

1. **Every line drawn from the peer is prefixed `| `** — the quoted reply block
   is rendered as `| <line>` rather than at column 0, so a peer's own reply
   cannot forge a harness-looking line at the start of a line.
2. **The quoted reply is capped at 600 characters and the question at 240**,
   truncated with the repo's truncation marker (`[content truncated]`), so the
   text injected into the originator's context is bounded.

Everything else in the "What the user sees" example stands as written.

**Amended 2026-12-30 by the operator** (plan review gate, Scope & Alignment
finding). Constraint 3's "one for an originator that is idle wakes it" holds on
the gateway only. On the CLI the notice is still delivered to the originator's
sidecar, but an idle CLI originator is not woken — it reads the notice at its
next turn. Accepted as gateway-only wake.

**Signed off 2026-12-30 by the operator** (plan review gate finding 32): a peer
spawned from a CLI session whose **first turn spawned sub-agents of its own**
produces its first notice only when it next runs a turn (the first-turn idle gate
suppresses it and there is no CLI wake). Nothing is lost; the notice is delayed.
Accepted.

### Decisions taken at approval

1–4. The operator accepted defaults 1–4 as written below.

5. **The operator directed that the peer's completion notification can be
   turned off** with an option on the `AGENT_MANAGE action=handoff` call. The
   option and its default are specified under **Behaviour** ("Turning it off").

**Scope**: an agent that starts a top-level session with `AGENT_MANAGE
action=handoff` is told, in its own transcript, when that session has stopped
thinking and is waiting for input.

> **What this document is.** The operator's review surface: complete
> user-facing behaviour, nothing else. It is the baseline the design and plan
> are measured against. ~2 minutes to review.

### The problem in one line

A handoff session is a top-level peer. The session that spawned it is told once
— when the peer's own autonomous run ends — and the very same result text tells
it *"no completion notification will be delivered to you"*, so a managing agent
believes the only way to know what happened next is to poll `SESSION_GET` or
`AGENT_MANAGE status`. Anything that happens to that session afterwards (a
person answers its question, it finishes a turn someone asked it for, it stops
mid-task) is invisible to the session that started it.

## Needs your call (5)

1. **One notice per idle, or two for the first run?** Today the originator
   already receives a `[subagent … completed]` message when the handoff's
   autonomous run ends. Default: **one message per idle transition** — for a
   handoff peer, that first message *is* the peer notice (same facts, peer
   wording), so the originator never gets two messages for one turn ending.
   Consequence: the handoff completion message's shape changes (it stops
   carrying the sub-agent's `NO_REPLY` tail and the "no notification" line),
   and the tests pinning today's text move.

2. **Does a peer blocked on a question notify too?** A peer that asks (or gates
   for) a person is *needs-you*, not idle: its turn is still in flight, blocked
   in the prompt. Default: **yes** — that is the most useful thing a managing
   agent can be told, and the notice says it is waiting for an answer and names
   the question. Consequence: a second trigger point beside "turn ended and
   idle", and the notice has two states a reader must be able to tell apart.

3. **Does a turn the originator did not ask for notify it?** If a *person* types
   into the peer session, the peer runs a turn and goes idle again. Default:
   **yes, it notifies** — the originator's plan may need updating and the
   originator is the party that must not be lied to about what it is managing.
   Consequence: a person chatting with a peer wakes the originator on each of
   that peer's turns.

4. **Transitive?** A handoff peer that itself hands off to another peer.
   Default: **no, the direct originator only** — each session is told about the
   sessions it spawned, and nobody else's. Consequence: a session managing a
   manager must be told by its own peer (which can, with `SESSION_SEND`); there
   is no fan-out to a grand-originator.

5. **A way to turn it off?** Default: **no knob in this version** — every
   handoff peer reports; a fire-and-forget handoff can no longer be silent
   (today it is silent in practice, whatever the result text says).
   Consequence: an originator that genuinely wants to be left alone cannot say
   so; if you want it, it is one `notify` boolean on the handoff input,
   defaulting true.
   **Decided by the operator: add the option.** A handoff call may turn the
   peer's completion notification off, on by default. See "Turning it off"
   under Behaviour.

## Behaviour

### Who reports to whom

- Every session spawned by `AGENT_MANAGE action=handoff` (a **peer**) reports to
  the session that spawned it.
- **Not** `AGENT_START` children: those already tell their parent when they
  finish, and that is unchanged.
- **Not** transitively (flagged decision 4).

### Turning it off

`AGENT_MANAGE action=handoff` takes an optional boolean that turns the peer's
completion notification off.

- **On by default.** A handoff that does not mention the option reports as this
  document describes.
- **Off for the peer's whole life**, not just its first turn: a peer handed off
  with the option off never notifies its originator — not when its autonomous
  turn ends, and not when any later turn of it ends.
- **Off means nothing is delivered and nothing is woken.** The originator's
  transcript gains no message and an idle originator is not woken. No
  "notifications suppressed" line is added anywhere.
- The handoff result text the originator receives says which way the option was
  set, so the originator is never left believing it will be told when it will
  not be.
- The option changes nothing else about the handoff: the peer is still a
  top-level session with its own workdir, repo and tab, and `SESSION_GET` still
  reads its transcript.
- A value that is not a boolean is refused, as with the other typed fields of
  the call.

### When the originator is told

A notice is delivered at the moment a peer **stops thinking and is waiting for
input**, which is one of:

- **Idle** — the peer's turn has ended and it is not working: no turn in flight,
  no running sub-agents of its own. This is the same instant the web UI shows
  the session as idle.
- **Waiting for an answer** — the peer asked a person a question (or opened an
  approval gate) and its turn is blocked on the answer (flagged decision 2).

It is **not** delivered for: a tool call in the middle of a turn, a peer that is
still working, a peer that is itself waiting on its own sub-agents, or a turn
that has merely paused between steps.

### What the originator receives

One message per idle transition, in the originator's own transcript, carrying:

- the peer's session id (the handle the originator uses to reply)
- the peer's title when it has one, else the agent it runs
- which state it is in: **waiting for input**, **waiting for an answer**, or
  **failed**
- the peer's last reply text, when it has one (the same text the completion
  notice carries today)
- the question it is waiting on, when it is waiting for an answer
- what to do next: reply with `SESSION_SEND` to that session, or `NO_REPLY` when
  no action is needed

A peer that stopped because its turn **failed** is reported as failed, and
never as waiting for input.

The message is durable: if the originator is mid-turn it is delivered at the
originator's next model request; if the originator is idle it wakes it, exactly
as a sub-agent completion does today.

### The handoff result text becomes true

`AGENT_MANAGE action=handoff` today returns a text that ends:

> No completion notification will be delivered to you — the new session is a
> top-level peer, not a child. Use SESSION_GET with the session_id to read its
> transcript when needed, or AGENT_MANAGE action=status with the subagent_id to
> check its status.

With this change that is false in both halves. The result text must say what
will happen — that the originator is told when the peer stops thinking and is
waiting for input, and that `SESSION_GET` is for reading its transcript rather
than for checking whether it is done. `AGENT_MANAGE`'s own description must stop
describing handoff as fire-and-forget.

## What the user sees

An originator's model context, after the peer titled *Setup repo step* answers
and goes idle:

```
[session 20261230-142233-901-a1b2 "Setup repo step" is waiting for input]
agent=seal-coder child_session=20261230-142233-901-a1b2
It finished its turn and has nobody to answer.

Its last reply:
Cloned the repo, created branch setup-repo-step, and opened the plan. Ready for
the design review.

Reply with SESSION_SEND to 20261230-142233-901-a1b2, or NO_REPLY if no action is
needed.
```

The same peer, blocked on a question:

```
[session 20261230-142233-901-a1b2 "Setup repo step" is waiting for an answer]
agent=seal-coder child_session=20261230-142233-901-a1b2
It asked a question and cannot continue until someone answers it.

Question (1 open):
Which branch should the fix land on?

Reply with SESSION_SEND mode="answer" to 20261230-142233-901-a1b2 to answer it,
or NO_REPLY if the person should answer instead.
```

The handoff result the originator sees at spawn time:

```
vtag--coder-8c1e | 20261230-142233-901-a1b2 | running (handoff) | repo: https://…

You will be told when this session stops thinking and is waiting for input.
Use SESSION_GET with the session_id to read its transcript.
```

The same result with the notification turned off:

```
vtag--coder-8c1e | 20261230-142233-901-a1b2 | running (handoff) | repo: https://…

You will NOT be told when this session stops thinking — notifications are off
for it. Use SESSION_GET with the session_id to read its transcript.
```

## Constraints

These are invariants a person would notice being violated.

1. **Never two messages for one event.** One idle transition produces one
   notice, whatever else the mechanism sends. (Flagged decision 1.)
2. **A notice never causes a notice.** A notice delivered to an originator does
   not itself wake the peer, and so cannot ping-pong between two sessions;
   the existing bound on consecutive wake-up turns still applies.
3. **Nothing is lost.** A notice for an originator that is busy waits for its
   next model request; one for an originator that is idle wakes it.
4. **No secrets.** A notice carries the peer's own last reply text, its state,
   its session id and its question — never tool input, never a path under
   `~/.seal/`.
5. **The originator is told the truth.** A failed peer is reported as failed; a
   peer still working is never reported as waiting.
6. **No new opcode; no opcode reads or writes under `~/.seal/`.**
7. **No new UI in this version.** The notice is model-visible only; the rail
   already shows the peer's own state (working, needs-you, idle, failed).
8. **The option is respected for the peer's whole life.** Turning notifications
   off is not "skip the first one"; a peer handed off with the option off is
   silent to its originator forever.

## Out of scope

Stated so they are not re-litigated during design review.

- **Sub-agent (`AGENT_START`) delivery.** Unchanged: one completion when its
  run ends.
- **Any new screen, row, badge or panel.** No notice row in the originator's
  transcript, no rail change. The operator already sees each peer as its own
  top-level session.
- **The operator being notified** — no chat-channel or desktop notification of
  a peer going idle. `/watch` on a chat channel is a separate mechanism.
- **The originator acting for the peer** — no auto-answer, no auto-reply, no
  auto-stop of a peer that is waiting. The originator decides.
- **Polling.** No timers, no "check again in N seconds", no status-poll loop.
- **Compacting or summarising notices** in the originator's context.
- **Reaping a peer session** (stopping or deleting one the originator no
  longer wants). Separate work.
- **`RunRecord`** (the durable run-record registry) — it has no production
  callers; this feature does not revive it.

## Done when

1. A session that spawns a peer with `AGENT_MANAGE action=handoff` receives one
   notice when that peer's turn ends and it is idle.
2. A second turn in the same peer (started by the originator or by a person)
   produces a second notice when it ends.
3. The notice names the peer by session id, title (when it has one) and agent;
   says it is waiting for input; and quotes the peer's last reply when there is
   one.
4. A peer blocked on a question notifies the originator with the question text
   and says it is waiting for an answer.
5. A peer whose turn failed is reported as failed, not as waiting.
6. A peer that is still working — running a tool, or waiting on its own
   sub-agents — produces no notice.
7. One idle transition never yields two messages: the first autonomous run's
   end produces the peer notice only.
8. A notice arriving while the originator is mid-turn is delivered at the
   originator's next model request; one arriving while the originator is idle
   wakes it.
9. A peer's handoff to a further peer notifies only the immediate spawner.
10. `AGENT_MANAGE action=handoff`'s result text no longer says no notification
    will be delivered, and `AGENT_MANAGE`'s description no longer calls handoff
    fire-and-forget.
11. A handoff whose notification option is off produces no notice and no wake at
    any point in that peer's life, and its result text says so; the handoff is
    otherwise unchanged.
12. An `AGENT_START` child's completion behaves exactly as it does today.
13. `make check` passes, and the new behaviour is covered by tests that fail
    against the code before this change.

## Notes for the design phase

Facts the design should not have to rediscover — **not** requirements.

- **The first-run path already exists.** `handleHandoff`
  (`src/Seal/ISA/Ops/Agent.hs` ~1091) registers the peer with
  `registerRunningPeer`, appends `completionMessage result` to the caller's
  sidecar, and fires `aswOnIdleCompletion` → `wakeIdleSession`. The gap is that
  the *worker* only ever runs the peer's first turn; every later turn runs
  through the ordinary gateway path (`runSessionTurn` in
  `src/Seal/Core/TurnEngine.hs`, with `noteLastTurnOutcome`,
  `broadcastHarnessStatus … "idle"` and `tdOnTurnEnd`), which has no idea a
  handoff spawned that session.
- **The only durable link from peer to originator is the peer's run record.**
  `sessions/<peer>/agent.json` carries `arParentSession` = the spawning session
  (`writeSpawnRecord`, from `dwdParentSid`). `session.json` has
  `smParent = Nothing` for a handoff peer, so `SessionMeta` cannot answer "who
  spawned this?".
- **"Waiting for input" is the idle broadcast.** `broadcastHarnessStatus … "idle"`
  is suppressed while `hasRunningChildren` is true (`TurnEngine.hs` ~740).
  A question open is *not* idle — the turn is in flight, blocked in `ccPrompt`
  — and `Seal.Transcript.OpenQuestion.waitsForAnswer` is the durable test for
  it.
- **Delivery is the sidecar.** `appendCompletionToSidecar` writes a user-role
  message to `sessions/<originator>/agent-completions.jsonl`;
  `readAndClearCompletions` drains it into the model's next request
  (`Seal.Agent.Loop.go`); `wakeIdleSession` (`src/Seal/Gateway/Send.hs`) runs a
  synthetic turn when the originator is idle, bounded by `maxWakeTurns = 10`.
  A notice must ride this path to survive a busy originator.
- **A harness notice needs an injection marker.** `Seal.Agent.Injection`
  enumerates every synthetic user-role message (`Injection`,
  `injectionMarkers`, `injectionMarker`, `classifyInjected`) and
  `classifyMessage` uses it to classify a message as `AuthorHarness` so that
  compaction and search do not attribute it to the operator. `InjectionSpec`
  pins the markers; `SearchSpec` has a "does NOT match a subagent-completion
  notice under FilterUser" case.
- **Completion notices are already invisible in the web UI.**
  `Seal.Gateway.Transcript.reconEntryToFrontend` drops `EKHarness` entries whose
  harness tag is not in `userSurfacingOps`; `subagent-completion` is not, so
  today's completion is model-visible only. Anything this feature adds should
  stay in the same class unless the operator says otherwise.
- **The peer can already write to its originator.** `SESSION_SEND` refuses only
  the sender itself and its own ancestors, and a peer's lineage is `[peer]`
  alone — so the return channel exists; what is missing is the automatic "I am
  done thinking" trigger.
- **The peer's first autonomous turn cannot ask.** The worker runs it with
  `ccPrompt = childCcPrompt` (gate → `noPromptReply`, `ASK_HUMAN` → `""`). Turns
  a person starts in that session later go through the gateway and can ask.
- **The stale text.** `encodeHandoffSpawnInfos` (Agent.hs ~1219) still returns
  "No completion notification will be delivered to you", written before WU-4
  wired the sidecar append and the wake hook; `AGENT_MANAGE`'s `toDesc` still
  says handoff is "fire-and-forget".
