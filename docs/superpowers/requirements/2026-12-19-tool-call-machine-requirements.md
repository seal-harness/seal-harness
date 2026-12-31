# The machine a tool call ran on — Requirements

**Issue**: #477

**Status**: approved 2026-12-19 by the operator. FROZEN — changing a
requirement needs explicit human approval (a scope change request), not a
review fix.

**Branch**: `web/tool-call-machine`

**Scope**: the transcript viewer shows which machine each tool call ran on,
and groups consecutive tool calls by machine so a machine name is stated once
per block.

> **What this document is.** The operator's review surface: complete
> user-facing behaviour, nothing else. ~2 minutes to review.

## The problem

With several execution machines, a session's tool calls can run on different
machines. The transcript viewer shows what the call was and what came back,
but never where it ran. A reader cannot tell a `SHELL_EXEC` on the laptop from
one on the build box.

## Behaviour

### What the viewer shows

Each tool call shown in the transcript carries the machine it **ran on** — the
machine the call was actually dispatched to, not the machine the model asked
for. A call that named no machine ran on the session's machine, and that is
the machine shown.

### Blocks are split by machine

Consecutive tool calls that ran on the same machine form one block. The block
is split whenever the machine changes, so the machine name is stated **once,
in the block's header**, never repeated on every row inside it.

Order is never rearranged: a run that went local, remote, local is three
blocks in that order.

### What the header says

The block header names the machine in the same words the rest of the app uses
(`local`, `mac-mini`, …) — the machine's name, nothing else. The header is the
block's summary line: it already carries the step count, what ran and the
duration, and the machine name is added to that line.

### Calls that never touched a machine

Tool calls that do not run on a machine (harness-internal and audited opcodes:
asking a question, loading a skill) get **no machine heading** — they are not
grouped under a machine name, because they never used one.

*(Amended 2026-12-19 — A1: "reading a file" was removed from this list. File
opcodes are Untrusted and do run on a machine, so they take a heading. See
`2026-12-19-tool-call-machine-requirements-amendments.md`.)*

### A call that could not be dispatched

When the model named a machine that does not exist or is not allowed, the call
failed before running. Such a call is shown with the **name the model asked
for**, marked as not run there (the row reads as failed, as it does today).
The attempt is never hidden.

## Constraints

- **Order is preserved.** Tool calls are never reordered to group by machine.
- **No new fetch, no polling.** The machine rides on the transcript data the
  viewer already loads; the view does not ask for it separately or on a timer.
- **The machine name is the only machine fact shown.** No host, user, port or
  path appears in the transcript — the record carries the name and nothing
  else, and the viewer shows the name and nothing else.
- **No change to what is recorded as a secret.** The machine name is not a
  secret and is shown; nothing else about the call's execution context is.
- **Older transcripts and servers.** A transcript recorded before this change
  (no machine recorded) shows exactly what it shows today — no empty heading
  and no placeholder name.

## Out of scope

- Showing the machine anywhere other than the tool-call blocks in the
  transcript viewer (the session list, the status bar and the sidebar already
  show the session's machine and are unchanged).
- The TUI's own rendering of tool calls.
- Showing the machine on entries that are not tool calls (user messages,
  assistant text, approvals, turn failures).
- Retro-filling the machine into transcripts recorded before this change.

## Done when

1. In the web transcript viewer, a tool call that ran on a machine shows that
   machine in its block's header.
2. A run of consecutive calls on one machine has the machine name exactly
   once, in the header — not once per row.
3. A run that changes machine (A, A, B, A) renders as three blocks, in order,
   each headed by its machine.
4. Tool calls that never touch a machine are not grouped under a machine name.
5. A call naming a machine that could not be used shows the name asked for
   and reads as failed.
6. A transcript with no machine recorded renders as it does today.
7. `make check` is green, and a person has run the viewer and seen 1–6.

## Notes for the design phase

Facts established while capturing this — not requirements:

- The machine is already **recorded**: `Seal.ISA.Dispatch.mkInvocationEntry`
  writes `"machine": <resolved name>` (and `"error": "machine"` when
  resolution failed) into an `EKHarness` entry's `erMeta`, on every untrusted
  opcode dispatch. ~432 such entries exist in a single live session.
- It is **dropped on the way out**: `Seal.Transcript.Reconstruct.harnessPayload`
  emits `op`, `input`, `result`, `channel` and not `machine`;
  `Seal.Gateway.Transcript.reconEntryToFrontend` drops harness entries unless
  `op.name ∈ userSurfacingOps` (`SKILL_LOAD`, `SKILL_MANAGE`, `SETUP_REPO`,
  `ASK_HUMAN`), or the entry carries `approval` or `failure`.
- **Nothing correlates an invocation entry to a tool call**: `erCorrelation`
  is `Nothing` everywhere; the invocation entries carry no `tool_use_id`. They
  do appear in transcript order between the response that listed the
  `tool_use` blocks and the next request carrying the `tool_result`s.
- On the frontend, `ToolCallInfo`, `Call`, `Result`, `Step` and `StepsRow`
  (`core/transcript/rows.ts`, `tools.ts`, `steps.ts`) carry no machine, and
  `ui/session/StepsRow.tsx` renders one flat `<li>` per step under a single
  summary button.
- `SessionInfo.machine` exists (`core/wire/session.ts:50`) and is the
  session's machine, not a per-call one.
