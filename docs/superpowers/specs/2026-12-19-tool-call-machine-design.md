# The machine a tool call ran on — Design

**Issue**: #477 · **Requirements**: `docs/superpowers/requirements/2026-12-19-tool-call-machine-requirements.md` (FROZEN)

**Review history**: round 1 — all five reviewers CHANGES REQUIRED; round 2 — PM
and CTO APPROVED, Architect / Designer / Security CHANGES REQUIRED; round 3 —
Security APPROVED, Designer's last two blockers fixed (the `ran: false` span
now gets `clip` + `title`; the `row.ran` citation corrected to
`StepsRow.tsx:83`), Architect's round-2 blockers all closed.

## The problem in one paragraph

The dispatcher already records which machine each untrusted opcode ran on
(`Seal.ISA.Dispatch.mkInvocationEntry` writes `meta.machine` on an `EKHarness`
entry). That record is dropped twice: `Seal.Transcript.Reconstruct.harnessPayload`
does not include it, and `Seal.Gateway.Transcript.reconEntryToFrontend` discards
harness entries that are not user-surfacing. Nothing correlates an invocation
entry to the `tool_use` block it came from. The frontend model (`Call`, `Step`,
`StepsRow`) has no machine field, and `StepsRow.tsx` renders steps as one flat
list.

Three layers: **carry** the machine to the browser, **pair** it with the tool
call, **group** the calls into machine-headed blocks.

## 1. Carry the machine, keyed on the tool-call id

### 1.1 Dispatch learns the call id

`dispatch` / `dispatchOn` (`src/Seal/ISA/Dispatch.hs:71-98`) take
`OpName -> Value` and know nothing about which `tool_use` asked.
`Seal.Agent.Loop.dispatchOne` does — it matches `CbToolUse tcid name input`
(`Loop.hs:764`).

**Shape of the change (decided):** add the call id as a new argument
immediately before the opcode name:

```haskell
dispatchOn :: Registry -> IndexedTranscriptHandle -> BackendExec -> UIOEnv
           -> ToolTimeoutConfig -> AbortFlag
           -> Maybe ToolCallId          -- NEW
           -> OpName -> Value
           -> App (Either DispatchError OpResult)
```

`ToolCallId` is the existing positional newtype with its constructor exported
(`src-gateway-types/.../Core.hs:46-48`, re-exported `Seal.Core.Types:12`).
There is no `unToolCallId` accessor — deconstruct by pattern-match
`ToolCallId t`.

Call sites: `Loop.hs:791` passes `Just tcid`; `TurnEngine.hs:1452`
(`callDispatcher`, the channel/CLI surface — no provider `tool_use`) passes
`Nothing`. The ~68 test call sites gain a `Nothing` — mechanical churn, tests
still assert what they did.

`mkInvocationEntry` (`Dispatch.hs:212-235`) writes the id into `erMeta` beside
`op`/`input`/`machine`: `("callId", String t)` when present. **Both** branches
that build an invocation entry thread it — the resolution-failure branch
(`:117`) and the success branch (`:135`).

No new secret surface: the call id is the provider-assigned opaque id already
stored on the `tool_use` block, written to the transcript's own `erMeta`.

### 1.2 The gateway puts the machine on the request entry

`Seal.Transcript.Reconstruct.harnessPayload` (`Reconstruct.hs:243-249`) emits
`op`, `input`, `result`, `channel`, reading them from `erMeta` (`:246-253`).
Add `machine` and `callId`, both `Maybe`, **emitted only when present** —
never as `null`, because the gateway filter keys on key presence
(`:237-242`). Note the approval branch (`:273-283`) is a **second** construction
site in the same function; it must carry them too (an approved call has a
machine like any other).

Then, in `Seal.Gateway.Transcript`, the request entry that **follows** the
harness entries already exists and is already sent to the browser. Attach the
machines to it:

```json
{ "id": "…", "direction": "request", …, "machines": { "<callId>": { "name": "local", "ran": true } } }
```

- No new `direction`: `data Direction = Request | Response`
  (`src-gateway-types/.../Transcript.hs:5-6`) is untouched.
- No new entry kind: the number of entries the browser sees is unchanged, so
  no blank row and no new path through `decodeEntry`.
- The harness entries themselves are still dropped exactly as today
  (`reconEntryToFrontend` ~`:758-768`, unchanged); they are *read*, not
  emitted.
- Adding a `machines` key to the request entry breaks no existing test
  (`TranscriptSpec` reads fields via `getTopField`, `:176`).

#### The fold window (specified — round-2 blocker)

At the zip site (`Gateway/Transcript.hs:309`, which folds over
`reconstructed` — a list, so a stateful fold is available):

- Walk the entries in order with a **pending map** `Map ToolCallId (Text, Bool)`.
- An `EKHarness` entry with `callId` in its meta: add
  `callId ↦ (name, error /= "machine")` — `ran: false` when the entry carries
  `error == "machine"`, which is the only case where `meta.machine` holds the
  *requested* name rather than the one that ran.
- An `EKHarness` entry with **no** `callId` (channel/CLI dispatch): skipped.
- A **request** entry: attach the pending map as `machines`, then **clear the
  pending map**. Clearing is what stops a repeated `call_xml_N` (ids are
  synthesised per response — `Loop.hs:1138`) from leaking a machine into a
  later turn.
- Any other entry: pass through, pending map untouched.

So the map is scoped strictly to the run of harness entries between the
preceding response and this request, and is empty again afterwards.

#### Two degradations, stated

- **A page boundary.** `reconstructed` is a *page*
  (`reconstructStreamingPage`, start = `length evs - n`, `:307`; the WS replay
  uses `ReadLastN 50`, `Stream.hs:476`). If a page starts after the harness
  entries but at the request entry, the map is empty for it and those calls
  render with no heading — today's rendering. Accepted: the alternative is
  re-reading further back for a cosmetic header.
- **An aborted turn.** When a turn is cut short after the response,
  `Loop.hs:688-710` writes no following `EKRequest` — the next request comes
  only on the next user message or tool dispatch. So those calls have no
  carrier and render as today (no heading). Accepted: no new entry is invented
  for it.

### 1.3 Wire shape

`WireEntry` (`frontend/src/core/wire/entry.ts`) gains one optional field:

```ts
/** How each of the request's tool results fared on a machine, by tool-call id. */
machines?: Record<string, { name: string; ran: boolean }>
```

- `ran` is the discriminator the designer asked for (round-2 blocker 4): it
  separates "ran on alpha" from "could not run on alpha", which a bare string
  cannot express.
- `decodeEntry` (`entry.ts:53` is an explicit object literal — the one
  construction site to touch) accepts it optionally, **only** on a
  `direction: 'request'` entry, and only an object whose keys are non-empty
  short strings and whose values are `{name: non-empty string, ran: boolean}`.
  Anything else is dropped (fail-closed) without failing the rest of the entry.
- Absent ⇒ no field: an older server is fine; an older frontend ignores it.
- `direction` stays `'request' | 'response'`.

### 1.4 Trust and sanitisation

The map is server-built (from `erMeta` the dispatcher wrote) and only read off a
request entry; an iterated `Object.entries` into a `Map`, so no prototype risk.

On `ran: false` the name came from the model's tool input
(`Dispatch.hs:116-117` passes `machineField input` verbatim). Before rendering
on **both** paths: strip control characters and bidi overrides, collapse
whitespace, cap at 64 chars (the bound the machine pages advertise,
`core/machines/machines.ts:67`). An empty result after stripping ⇒ the name is
shown as absent (no "not on " with nothing after it). Tested (§5).

## 2. Pair it with the call (frontend core)

The calls live on the response entry; the machines arrive on the request entry
right after. Resolve them the way results are already resolved: by the
**newest tool use before it with that id** — the rule `messages.ts:364` already
documents (*"ids repeat across responses"*).

**The machine loop runs in the first pass**, beside `latest.set`
(`messages.ts:368-379`), not in the row loop:

```ts
const latest = new Map<string, Call>()
const machineOf = new Map<Call, MachineFate>()     // keyed by the Call object
for (const e of entries) {
  for (const [id, fate] of Object.entries(e.machines ?? {})) {
    const call = latest.get(id)                     // newest tool use BEFORE it
    if (call) machineOf.set(call, fate)
  }
  for (const p of piecesOf.get(e)?.pieces ?? []) {
    if ('call' in p) latest.set(p.call.id, p.call)  // …as today
    …
  }
}
```

This is the round-2 correction: `latest` is fully populated by the end of that
pass, so a `latest.get(id)` in the *row* loop would return a **later** turn's
call with the same id. Doing the lookup inside the pass — while `latest` holds
only what came *before* — is what makes "newest before it" true. (The machines
loop is placed before the pieces loop, so a response's own call is never
matched by its own request.)

- Keyed by the **`Call` object**, not by the id string, so two turns that
  reused an id hold two different fates.
- Set in that one place only. `piecesOf`'s per-entry cache is left untouched —
  no stale-`WeakMap` problem.
- `Call` (`core/transcript/tools.ts`) gains `machine?: MachineFate`; the
  grouping step (§3) is its only reader.
- `Step` gains **nothing**: the header reads the run's machine from the
  `StepsRow` (a per-step field would have no consumer).

Nothing infers a machine from the tool input and nothing falls back to
`SessionInfo.machine`. A call with no map entry stays `undefined` — an old
transcript, an aborted turn, or a page boundary.

**Which calls are machine-less.** `FILE_READ` / `SEARCH_FILES` / `FILE_WRITE`
are `UntrustedOpcode`s (`Ops/File.hs:145,239,327`) and *do* resolve a machine —
`resolveMachineForCall` returns the session machine when `machine` is absent
(`Dispatch.hs:399-400`), so they get a machine and a heading. Only
Trusted/Audited opcodes (`ASK_HUMAN`, `SKILL_MANAGE`, `MEMORY_MANAGE`,
`AGENT_MANAGE`, …) never resolve one: those keep `machine === undefined` and no
heading. The requirements' "reading a file" example was the one place the frozen
text and the code disagreed. **Resolved 2026-12-19 by the operator: follow the
code** — file opcodes are Untrusted and do run on a machine, so they take a
heading. Recorded as requirements amendment A1
(`2026-12-19-tool-call-machine-requirements-amendments.md`).

## 3. Group the calls into machine-headed blocks

Today `messageRows` groups a run of `call` pieces into one `StepsRow`
(`messages.ts` ~`:383-395`). `flush` becomes: **split the group where the
machine fate changes**, one `StepsRow` per run.

- Walk the group in call order; start a new run when `machineOf.get(call)`
  differs from the previous call's — compared on **`(name, ran)`**, so a call
  that failed on `alpha` never merges with one that ran on `alpha` (round-2
  blocker 5: their headings say different things).
- The run's `StepsRow` gains `machine: MachineFate | null` — the fate shared by
  the run, `null` when the run has none.
- `stepsRow(...)` keeps its shape; only the call site splits.
- **Order is untouched**: runs are emitted in call order.
- **`null` is not a fate**: `null` → `local` is a change, so a machine-less run
  never merges with a machine run.
- **`stepsCache` reuse test** must include the machine:
  `had.entry === newest && sameFate(had.machine, machine) && had.steps.length ===
  … && every(s => s === steps[i])`. Without it, a run whose membership is
  unchanged but whose machine just landed would reuse the stale machine-less
  row and the heading would never appear. Key the cache per run's first call,
  as today's `group[0]`.
- A run of one call with a machine still gets a heading.

## 4. Render the header

`ui/session/StepsRow.tsx` renders the summary button (`:78`). From
`row.machine`, three cases:

| `row.machine` | Header |
|---|---|
| `null` | **exactly today's output**: `<n> steps` · `row.ran` — no placeholder (requirement 6) |
| `{name, ran: true}` | `<n> steps` · `<name>` · `row.ran` |
| `{name, ran: false}` | `<n> steps` · `not on <name>` · `row.ran` |

**Classes and width** (named, not "in the failure style"): both machine cases
get the same span — `mono clip`, with a `title` of the full name — so a
64-char name ellipsises rather than crushing `row.ran` (`muted clip grow`,
`StepsRow.tsx:83`). For `ran: false` that span also carries `bad` (the failure
class, `seal.css:60`), so it reads `not on <name>` in the failure colour,
still clipped and still titled.

The span sits between the count (`strong nowrap`, `:80`) and `row.ran` in the
same flex row. `.clip` is `min-width: 0; overflow: hidden; text-overflow:
ellipsis; white-space: nowrap` (`seal.css:63`) — that `min-width: 0` is what
lets the span shrink below its content width, and `row.ran` keeps `.grow`.
The name is capped at 64 chars during sanitisation (§1.4), so the span is
bounded even if the flex behaves differently from the `:95` pattern, which
sits in a `.col-4 grow` column and is precedent for the class combination
rather than for the flex context.

- The machine is inside the toggle button, so it enters the button's accessible
  name. Intended (the header states the block), and tested; no `aria-label` is
  added or changed. Words only — no Cross icon (the failed *row*, not the
  header, carries the failure mark at `:19`).
- An empty name after sanitisation renders as the `null` case (no header text).
- `seal.css` is not edited.

## 5. Tests

**Haskell**

- `test/Seal/ISA/DispatchSpec.hs` — a dispatch with a call id writes
  `meta.callId`; with `Nothing`, no `callId` key; the resolution-failure branch
  writes it too.
- `test/Seal/Transcript/ReconstructSpec.hs` — `harnessPayload` emits
  `machine` + `callId` when present, omits both when absent; the approval
  branch does too.
- `test/Seal/Gateway/TranscriptSpec.hs` — the *request* entry following a
  response carries `machines: {<callId>: {name, ran: true}}`; an entry with
  `error: "machine"` gives `ran: false` with the requested name; a harness
  entry with no `callId` contributes nothing; the harness entry itself still
  produces no row; a `userSurfacingOps` entry keeps its single row and still
  contributes; **the map is cleared after attaching** (a second request with no
  harness entries does not repeat the first turn's map).

**TypeScript**

- `core/transcript/tools.test.ts` (new) — `Call.machine` comes from the map,
  never from the tool input.
- `core/transcript/messages.test.ts` — A, A, B, A ⇒ three `StepsRow`s in order
  with machines A, B, A; a run with no machines ⇒ one row, `machine: null`;
  `null` next to `local` ⇒ two rows; **the same call id in two turns takes its
  own turn's machine**; a machine arriving on the request entry after the
  response still labels the call; a response whose machine just landed does not
  reuse the cached machine-less row; a failed `alpha` next to a real `alpha` ⇒
  two runs.
- `core/wire/entry.test.ts` — `machines` decodes; absent ⇒ no field; malformed
  maps dropped fail-closed without failing the entry; `machines` ignored on a
  response entry.
- `ui/session/StepsRow.test.tsx` (new) — the header names the machine once;
  `null` renders as today; `ran: false` reads `not on <name>` in `bad`; a
  hostile name (newline, bidi override, 10 KB) renders safely; a long name is
  clipped with a title; the button's accessible name contains the machine.
- `ui/session/Transcript.browser.test.tsx` — one block header names the machine
  for a two-step run and no row repeats it.

**Manual (Done-when 7)** — a person runs the gateway and the viewer against a
session that used two machines and sees: a headed block, the name once, a
second block after the change, no heading on a machine-less block, and a failed
call naming an unusable machine. The PR records what was seen.

## 6. Out of scope (per requirements)

The TUI; session list / status bar / sidebar; retro-filling old transcripts;
non-tool-call entries (user message, assistant text, approval, turn failures).

## 7. Alternatives considered

| Alternative | Why not |
|---|---|
| A new harness/machine entry on the wire | `Direction` is a closed two-value sum and `decodeEntry` rejects a third; a per-dispatch entry would also fall through to a blank row |
| Fold `machine` onto the **response** entry | Recorded *after* the response; would need buffering or gateway state |
| Infer from the tool input's `machine` argument | That is the *requested* name; misreports fallback, says nothing on failure |
| Fall back to `SessionInfo.machine` | Claims calls ran on the session machine when they may have run elsewhere |
| Widen `userSurfacingOps` | Adds a visible row per invocation — a UI change nobody asked for |
| Session-wide `Map<callId, machine>` | Call ids repeat across responses (`messages.ts:364`) — would mislabel |
| A bare machine string on the wire | Cannot tell "ran on alpha" from "failed on alpha" |
| One block per machine across the whole run | Reorders calls; the transcript's order is the point |
