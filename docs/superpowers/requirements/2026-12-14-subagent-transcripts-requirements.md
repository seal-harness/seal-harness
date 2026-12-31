# Sub-agent transcripts and status — Requirements

**Status**: approved 2026-12-14 (operator accepted both flagged defaults).
**Branch**: `feat/subagent-panel`
**Scope**: the web UI only. A person watching a session that delegated work can
see the sub-agents it started, what each is doing, how each ended, and each
one's own transcript.

**Frozen**: 2026-12-14. Changes from here are scope-change requests requiring
human sign-off, not review fixes.

### Decisions taken at approval (both defaults, accepted by the operator)

1. **Every sub-agent transcript is kept.** A run's `CleanupDelete` no longer
   decides whether its transcript survives; reading back what a helper did is
   the point of the feature. Consequence accepted: disk grows with sub-agent
   count, and the panel must handle transcripts deleted before this change.
2. **A sub-agent's page is read-only.** No composer, no Stop. Stop belongs to
   the parent's panel. Consequence accepted: steering a running sub-agent from
   its own page is not possible.

> **What this document is.** The operator's review surface: the complete
> user-facing behaviour, and nothing else. It is the baseline the design and
> plan are measured against. ~2 minutes to review.

## Needs your call (2)

1. **Do finished sub-agent transcripts outlive their parent?** A child's
   transcript lives under the parent's directory (`sessions/<parent>/agents/<child>/`).
   A child marked `CleanupDelete` is removed when it ends, so its transcript is
   gone. Default: **keep every sub-agent transcript** — reading back what a
   helper did is the point of the feature, and a lost transcript cannot be
   recovered. Consequence: disk grows with sub-agent count, and the UI must
   handle "this transcript is not there any more" for runs that were deleted
   before this change.

2. **What does a sub-agent's page allow?** A child cannot take a message from a
   person (its `ccPrompt` refuses prompts by design), so a composer there would
   be a lie. Default: **the sub-agent's page is read-only** — its transcript,
   what it cost, and what it reported, with no message box and no Stop. Stop
   belongs to the parent's panel. Consequence: you cannot steer a running
   sub-agent from its own page; you stop it from the panel instead.

## Behaviour

### The button

When a session has started at least one sub-agent, a **Sub-agents** button
appears in the page head, immediately before the existing **Files** button. It
opens and closes a panel on the right, by click or by keyboard. Opening it does
not change the transcript's scroll position or the message box's contents.

When a session has started no sub-agents, the button is **not drawn at all** —
not drawn disabled or empty.

The button carries three counters, in this fixed order:

| | Meaning | Colour |
|---|---|---|
| **running** | started, not yet ended | accent |
| **done** | ended without failing | green |
| **failed** | ended in failure | red |

Each counter is a small dot followed by its number. A counter whose count is
zero is **omitted**, so a session with one running agent reads
`Sub-agents ● 1`. The counter's accessible name is the number and the word
(`3 running`), so the colour is never the only thing carrying the meaning.

The counter order never changes. Counts update while the session is open,
without the page being reloaded and without any polling.

### The panel

The panel sits on the right of the conversation, where the Files panel sits, at
the same width and with the same seam and head. Opening one panel does not
close the other; when both are open they stack, Files nearest the conversation.
The panel has a close button, and closing it returns focus to the button that
opened it.

The panel lists the session's sub-agents in two groups, **Running** then
**Finished**, each with a count. Within a group, the most recently started
comes first.

Each row shows, and shows only:

- the agent's name (its agent-def id)
- its state, as one word
- the goal it was given, in the words it was given
- what it is doing now — the tool it is running and that tool's most telling
  input, or, once it has ended, what it reported back
- how long it has been running, or ran for

A row is the **same height whatever its state**, so rows never move as agents
start and finish. Any one of those lines that is too long to fit ends in an
ellipsis rather than wrapping.

An agent that was started by another sub-agent is **indented under** the one
that started it. A session's agents may nest to any depth the harness allows.

An agent that ended in failure says so in red, and names what failed in words a
person can act on — the provider and its model when the provider failed, the
outcome when it did not. It offers **Send again**, which starts a new run of
the same agent with the same goal.

A running agent offers **Stop**, which stops that agent and everything it
started, and nothing else.

A sub-agent whose transcript is no longer on disk says so in its row, and its
row does not open. It is still listed: it ran, and its absence is information.

When the panel is open and the session is archived, the panel still lists the
agents and their states, but **Stop** and **Send again** are not offered.

### Opening one agent

Choosing a row opens that agent's own page. It carries a breadcrumb naming the
session it belongs to and the agent's name, and a way back to the session.

The page shows the agent's own transcript — its task, its steps, and its
replies — read as any other session's transcript is read. Above the transcript
it names the agent, its state, how long it ran, how many steps it took, how
many tokens it used, the provider and model it ran on, and the agent that
started it.

The sub-agent's page has **no message box** and **no composer**: a sub-agent
takes no messages from a person.

Opening a sub-agent's page changes nothing about the parent session: the
parent's turn keeps running, its transcript keeps streaming, and returning to
it shows the place it was left at.

### In the transcript

A turn that delegated shows its sub-agents in the turn's own work row, named by
the agent that ran rather than by the opcode that started it, with each agent's
state. This replaces listing them as undifferentiated tool steps.

### States and wording

The words a person reads:

| State | Word | When |
|---|---|---|
| Running | `Running` | started, not ended |
| Starting | `Starting` | spawned, no first turn yet |
| Done | `Done` | ended, no failure |
| Failed | `Failed` | ended, any failure |
| Stopped | `Stopped` | stopped by the operator |

`Failed` covers every way a run can end badly — error, timeout, crash,
interruption that was not the operator's. A person is not asked to tell a
provider timeout from a provider error to know that an agent did not finish its
work.

## What the user sees

A session head with three agents running, two done, one failed:

```
Cache provider model list   ● working      Sub-agents ● 3 ● 2 ● 1   Files   Copy ID   Archive
```

Nothing delegated — the button is absent:

```
Cache provider model list   ● working                                Files   Copy ID   Archive
```

The panel:

```
Sub-agents                                                  ✕
──────────────────────────────────────────────────────────────
RUNNING                                                      3
● seal-researcher                                  2m 14s
  Where does the picker get its model list?
  SHELL_EXEC rg "listProviderModels"

● seal-designer                                    2m 02s
  What makes the cached list go stale?
  FILE_READ src/core/api/providers.ts

◌ seal-coder                                       1 min 48s
  Write the invalidation test first
  Waiting for its own sub-agents: seal-tester

FINISHED                                                     3
✓ seal-tester                                      2m 31s
    Find the tests that cover the model list
    Reported back: 6 tests cover the list; 2 skip the cache.

✕ seal-reviewer                                       48s
  Review the invalidation design
  ollama-cloud did not answer within 60s
  [Send again]  [Open transcript]
```

A failed agent's page:

```
Cache provider model list / seal-reviewer   ✕ Failed   48s · 2 steps · 3.1k tokens
──────────────────────────────────────────────────────────────────────────────
  Sub-agent started 14:02 by seal-coder, on ollama-cloud / glm-5
  Task: Review the invalidation design
  …its own transcript…
```

## Constraints

1. **No sub-agent content ever reaches the parent's transcript.** The parent's
   conversation gains nothing from this feature; the panel is a view over the
   run records, not an injection into the model's context.
2. **Nothing here lets a sub-agent prompt a person.** A child still cannot call
   `ASK_HUMAN` or an approval gate. The panel shows states; it does not create
   a question a child could block on.
3. **No secrets.** The panel and the child's page show what the run records
   already hold, which is secret-free by construction (`rrrFrozenResultText`
   is the child's final text, never its tool input or secrets). A tool a person
   has configured as secret-bearing shows neither its input nor its result, as
   everywhere else in the transcript.
4. **An archived session is read-only.** No Stop, no Send again.
5. **No polling.** Every change arrives over the existing live connection.
6. **No opcode reads or writes `~/.seal/`.** This feature adds no opcode.
7. **The panel never blocks the conversation.** A person can read and type in
   the session while the panel is open, exactly as with the Files panel.
8. **A sub-agent's page cannot message it.** No composer, no send path.

## Stated limit: secret redaction

**Added 2026-12-14 at operator direction.** The operator is addressing transcript
secret redaction as separate work.

This feature therefore **adds no redaction and makes no claim that the display is
safe.** Concretely: the sub-agent panel and the child page render whatever the
gateway's transcript reader returns, and today that reader applies none — it
emits tool results and a `raw` field verbatim. So a tool result that a separate,
known bug left unredacted on disk becomes visible in the browser, where before
this change a child's transcript was not readable through the gateway at all.

This is recorded as a **limit of this feature**, not a requirement it meets. The
operator accepted it with the redaction work in hand separately.

What stays in scope, because it is row integrity rather than secrecy: control
and bidi characters are stripped from model-authored `goal`, `report` and
`activity`, so a newline or U+202E cannot forge or reorder a row.

## Out of scope

- **Steering a running sub-agent.** A child takes no messages; this feature
  does not change that.
- **The CLI and the TUI.** This is a web-UI feature. The CLI already lists
  agent instances; it is not extended here.
- **Delegating from the web UI.** Only the agent decides to delegate.
- **Cost accounting beyond per-agent tokens.** No aggregate budget view.
- **Re-running a whole branch of agents.** Send again restarts one agent.
- **Notifications when a sub-agent finishes.** Existing completion delivery is
  untouched; no new channel or desktop notification.
- **The `AGENT_START` tool row's own disclosure.** It keeps working as it does;
  the transcript change is to how agents are named within it.
- **Pre-existing: a parent is not told its child crashed.** That is the
  turn-failure-visibility decision 4, untouched here. This feature makes the
  crash *visible to the operator*, which is a different thing from telling the
  model.

## Done when

1. A session that has delegated shows the **Sub-agents** button; one that has
   not shows no such button.
2. The button's three counters match the session's running, done and failed
   counts, omit zeros, and update live as agents start and end.
3. Opening the button opens a panel on the right; closing returns focus to it;
   it stacks with the Files panel when both are open.
4. The panel lists every sub-agent the session started, nested by who started
   whom, grouped Running then Finished, each row a fixed height.
5. Each row shows name, state, goal, current activity or report, and elapsed
   time, and nothing else.
6. A failed row shows the failing provider and model and offers Send again,
   which starts a new run of that agent.
7. A running row offers Stop, which stops that agent and its descendants only.
8. Choosing a row opens the agent's own transcript with a breadcrumb back, a
   summary of its run, and no composer.
9. Returning from a sub-agent's page shows the parent where it was left.
10. The transcript's turn row names the agents that ran and their states,
    rather than the `AGENT_START` opcode.
11. Every state and message is legible in both themes at the design system's
    contrast ratios (4.5:1 for body text, 3:1 for large).
12. No polling: with the live connection down, the panel shows the last known
    state and says so, rather than retrying on a timer.

## Notes for the design phase

Not requirements — facts the design should not have to rediscover.

- **Children cannot prompt.** `childCcPrompt` returns `""` for `ASK_HUMAN` and
  `noPromptReply` for gates (`Seal.Agent.Runtime.Delegation.Worker`). So there
  is deliberately no "waiting for you" state for a sub-agent, and no Answer
  button anywhere in this feature.
- **What the run records already hold.** `SubagentRunRecord` has run id, child
  session, parent session, controller session, start and end times, outcome,
  spawn mode, depth, frozen result text, announce-retry count, cleanup mode and
  generation token. The panel's content is derivable from it.
- **The gateway can already enumerate children.** `handleSessionState` filters
  `listAgents (bRuntime …)` by `aiParentSession` (API.hs ~5073); the same
  registries are reachable as `bRuntime` and `bRunRecords` from `Backends`.
- **The gateway cannot yet read a child's transcript.** `resolveChildSessionPath`
  is used by the ISA session opcodes (`Seal.ISA.Ops.Session`) and the search
  path, *not* by `Seal.Gateway.Transcript`, which resolves only
  `sessionDir paths sid`. The gateway's transcript read needs a child-directory
  fallback before a sub-agent's page can show anything.
- **Live delivery is per-session.** `StreamBroker` broadcasts are filtered by
  the subscriber's focused session; `BeActivity` is the all-subscriber
  exception. A child's activity does not currently reach a subscriber focused on
  the parent — the design must decide how the panel hears about it.
- **Two status vocabularies.** `ChildStatus` is completed / failed / timeout /
  interrupted / error; `AgentStatus` is starting / running / idle / stopped /
  interrupted / crashed. The three buckets above are a deliberate projection of
  both, and the mapping needs to be written down and tested, not inferred.
- **The design language.** Panel width 400–440px, `--surface` ground,
  `1px solid var(--line)` seam, a `list-head` at 56px: the Files panel
  (`frontend/src/ui/session/FilesPanel.tsx`) is the model. Row height must not
  vary with state; long text ends in an ellipsis via `.clip`.
- **The mockups.** `mockups/subagents/` in this session's workdir holds the
  reviewed mockups: `review.html` walks through them, `index.html?scene=…`
  re-renders any of them live, and `check.mjs` measures contrast. They are not
  part of the change.
