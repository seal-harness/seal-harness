# The machine a tool call ran on — Implementation Plan

**Design**: `docs/superpowers/specs/2026-12-19-tool-call-machine-design.md`
**Requirements**: `docs/superpowers/requirements/2026-12-19-tool-call-machine-requirements.md` (frozen, operator-approved 2026-12-19)
**Branch**: `web/tool-call-machine`
**Date**: 2026-12-19
**Issue**: #477
**Plan Review Gate**: round 1 — Feasibility FAIL, Completeness FAIL, Scope PASS; round 2 — Feasibility FAIL (a third production call site), Completeness FAIL (a sixth test literal); round 3 fixes below. See "Gate status" at the end

Method: strict TDD per unit. Each unit's RED test is written and **run against
the pre-unit tree, with the recorded failure in the commit message**, before its
implementation. A unit's commit is green: any unit that widens a signature also
updates every call site in the same commit (the repo builds with `-Werror`).

## Starting facts, verified during design (not assumptions)

| Fact | Evidence |
|---|---|
| The machine is recorded on every untrusted dispatch | `Dispatch.hs:212-235` `mkInvocationEntry` writes `meta.machine`; 432 such entries in one live `entries.jsonl` |
| On resolution failure `meta.machine` holds the **requested** name + `meta.error = "machine"` | `Dispatch.hs:116-117`, `:128` |
| `harnessPayload` emits `op`/`input`/`result`/`channel` only | `Reconstruct.hs:243-249`; second site (approval) at `:273-283` |
| Harness entries are dropped unless user-surfacing | `Gateway/Transcript.hs:758-768`; `userSurfacingOps` at `:702-703` |
| `erCorrelation` is `Nothing` on every invocation entry | `Dispatch.hs:231,297,344,373` |
| `dispatch`/`dispatchOn` take `OpName -> Value`, no call id | `Dispatch.hs:71-98` |
| `ToolCallId` is a positional newtype, constructor exported, **no** accessor | `src-gateway-types/.../Core.hs:46-48`, `:17` |
| `EKHarness` entries are `Request` direction | `Reconstruct.hs:143` |
| Wire order per turn | `response` → `EKHarness` per call → next `request` (live transcript: 15:54:12.167 / .249 / .285) |
| `Direction` is a closed two-value sum | `src-gateway-types/.../Transcript.hs:5-6` |
| `decodeEntry` rejects any other direction; needs `payload`, `raw` | `core/wire/entry.ts:35-42` |
| Call ids **repeat across responses** | `messages.ts:364`; `Loop.hs:1138` |
| `latest` is built in one pass, rows in a later loop | `messages.ts:365-379`, `:396-415` |
| The zip site for the frontend entry list is a foldable list | `Gateway/Transcript.hs:309` |
| `.bad` / `.mono` / `.clip` / `.grow` exist in `seal.css` | `seal.css:60,57,63,66` |
| Row markup: count `:80`, `row.ran` `:83`, failure mark `:19` | `StepsRow.tsx` |

## File-scope discipline

| Unit | Files (only these) |
|---|---|
| U1 | `src/Seal/ISA/Dispatch.hs` plus **whatever the build names** after the signature change — known: `src/Seal/Agent/Loop.hs:791`, `src/Seal/Core/TurnEngine.hs:1452`, `src/Seal/Agent/Runtime/Delegation/Worker.hs:721`; the 14-file importer list in U1 step 0 is the expected superset |
| U2 | `src/Seal/Transcript/Reconstruct.hs`, `test/Seal/Transcript/ReconstructSpec.hs` |
| U3 | `src/Seal/Gateway/Transcript.hs`, `test/Seal/Gateway/TranscriptSpec.hs` |
| U4 | `frontend/src/core/wire/entry.ts`, `frontend/src/core/wire/entry.test.ts` |
| U5 | `frontend/src/core/transcript/tools.ts`, `steps.ts`, `messages.ts`, `tools.test.ts` (new), `messages.test.ts`, and **every test that builds a full `StepsRow` literal** (they stop compiling under `tsc` when `machine` becomes required): `steps.test.ts`, `labels.test.ts`, `labels.secrecy.test.ts`, `render.test.ts`, `turns.test.ts`, `ui/session/RowTools.test.tsx` |
| U6 | `frontend/src/ui/session/StepsRow.tsx`, `ui/session/StepsRow.test.tsx` (new), `ui/session/StepsRow.browser.test.tsx` (new — the plan named `Transcript.browser.test.tsx`; a focused component browser test is the right home, as `AskCard.browser.test.tsx` is) |
| U7 | `src/Seal/Agent/Loop.hs` only — the one production site that passes the real `Just tcid` |

`seal-harness.cabal` and `test/Main.hs` need **no** edit: U1-U3 add tests to
specs already registered (`test/Main.hs:380,519,612`), and U5/U6 add TS files
only, which vitest's glob picks up (`vitest.config.ts:25,38`).

## U1 — the dispatcher records the call id

Depends on: none. File scope: `Dispatch.hs` + its spec.

**Change**

0. **Every call site — the compiler is the authority.** A grep over Haskell
   cannot enumerate these reliably (a whole-module `import Seal.ISA.Dispatch`
   is indistinguishable from a qualified one by pattern, and applications wrap
   across lines). So: change the signature, run `make build`, and fix **every**
   error it names in this same commit — the package builds `-Werror`, so a
   missed site cannot slip through. Record the list you actually fixed in the
   commit message.

   **The candidate set** — the 14 files that import the module at all
   (`grep -rln "import Seal.ISA.Dispatch" src test exe --include=*.hs`):

   ```
   src/Seal/Agent/Loop.hs                  src/Seal/Agent/Runtime/Delegation/Worker.hs
   src/Seal/Command/Call.hs                src/Seal/Command/Serve.hs
   src/Seal/Core/TurnEngine.hs             test/Seal/Command/CallSpec.hs
   test/Seal/Command/SkillSpec.hs          test/Seal/ISA/DispatchMachineSpec.hs
   test/Seal/ISA/DispatchSpec.hs           test/Seal/ISA/IntegrationSpec.hs
   test/Seal/Phase4Spec.hs                 test/Seal/Phase5Spec.hs
   test/Seal/Phase6aSpec.hs                test/Seal/RepoDiscoverySpec.hs
   ```

   Of these, the **three production** call sites are known and confirmed:
   `src/Seal/Agent/Loop.hs:791`, `src/Seal/Core/TurnEngine.hs:1452`, and
   `src/Seal/Agent/Runtime/Delegation/Worker.hs:721` (a **library** module, so
   it must be in this commit or the library will not compile). The other
   importers import `DispatchError` or a helper — the build confirms which.

   **File scope for U1 is therefore "the files the build names"**, and the list
   above is the expected superset. Update the file-scope table with the actual
   list before committing.

1. `dispatchOn` and `dispatch` gain `Maybe ToolCallId` immediately before
   `OpName` (design §1.1). `dispatch` passes it through to `dispatchOn`.
2. `mkInvocationEntry` gains the call id and writes
   `("callId", String t)` into `erMeta` when `Just (ToolCallId t)`; nothing
   when `Nothing`.
3. Both construction branches thread it: the resolution-failure branch (`:117`)
   and the success branch (`:135`). The two no-machine branches (`:150`, `:154`)
   pass whatever they were given.

**RED (write first, run, record the failure)**
- `Seal.ISA.DispatchSpec`: dispatch with `Just (ToolCallId "c1")` ⇒ the recorded
  entry's `erMeta` has `"callId": "c1"`.
- dispatch with `Nothing` ⇒ no `"callId"` key in `erMeta`.
- a resolution failure (unknown machine name) ⇒ the entry carries **both**
  `"callId"` and `"error": "machine"`.

**DoD**
- [ ] the three RED tests exist and failed before the change
- [ ] `make test` green; `make lint` reports no hints

## U2 — `harnessPayload` carries `machine` and `callId`

Depends on: U1 (the meta key exists). File scope: `Reconstruct.hs` + its spec.

**Change**
- In `harnessPayload`, add `"machine" .= …` and `"callId" .= …` from
  `erMeta`, **only when present** (the emit-only-when-present rule at
  `:237-242`), on **both** construction sites (`:243` and the approval branch
  `:273`).

**RED**
- `Seal.Transcript.ReconstructSpec`: an `EntryRecord` whose `erMeta` has
  `machine` + `callId` ⇒ the payload has both. Missing ⇒ neither key is present
  (assert the **key's absence**, not a null value — the gateway filter keys on
  presence).
- the approval branch emits them too.

**DoD**
- [ ] key-absence asserted, not `null`
- [ ] `make test` green

## U3 — the gateway attaches the machines to the following request entry

Depends on: U2. File scope: `Gateway/Transcript.hs` + its spec.

**Change**
- At the zip site (`:309`), fold with a pending map
  `Map ToolCallId (Text, Bool)`:
  - harness entry with `callId` ⇒ insert `callId ↦ (name, error /= "machine")`
  - harness entry without `callId` ⇒ skip
  - `request` entry ⇒ attach the pending map as `machines`, then **clear**
  - anything else ⇒ pass through
- The map is `{}` (omitted) when empty, so an ordinary request entry is
  byte-identical to today.

**RED**
- a response followed by two harness entries (one running, one failing
  resolution) followed by a request ⇒ the request's `machines` is
  `{c1: {name: local, ran: true}, c2: {name: alpha, ran: false}}`
- the harness entries produce **no** row of their own (count the entries)
- a harness entry with no `callId` contributes nothing
- a `SKILL_LOAD` (user-surfacing) entry still produces its single row and still
  contributes its machine
- **the clear**: a second request with no harness entries between carries no
  `machines`

**DoD**
- [ ] all six RED tests exist and failed first
- [ ] `make test` green

## U4 — the frontend wire accepts `machines`

Depends on: U3 (shape fixed in the design; this unit is pure TS and can be
written against the design's shape). File scope: `entry.ts`, `entry.test.ts`.

**Change**
- `WireEntry.machines?: Record<string, { name: string; ran: boolean }>`
- `decodeEntry` accepts it only on a `direction: 'request'` entry, and only an
  object of `{name: non-empty string, ran: boolean}`; anything else is dropped
  without failing the rest of the entry.

**RED**
- `machines` decodes on a request entry
- absent ⇒ the field is absent
- malformed values (a bare string; a numeric `ran`; an empty name) ⇒ dropped,
  and the entry still decodes
- malformed **keys** (empty key, a key longer than the 64-char bound) ⇒ dropped
- `machines` on a `response` entry ⇒ ignored

**DoD**
- [ ] fail-closed behaviour asserted
- [ ] `make check`'s frontend unit tests green

## U5 — the call carries its machine; blocks split by machine

Depends on: U4. File scope: `tools.ts`, `steps.ts`, `messages.ts`, and the TS
tests (create `tools.test.ts`; extend `messages.test.ts`).

**Change**
- Define `MachineFate` once, in `core/wire/entry.ts` (it is the wire shape),
  and import it where needed: `export type MachineFate = { name: string; ran: boolean }`.
- `Call.machine?: MachineFate` — from the map, never from the tool input.
- `StepsRow.machine: MachineFate | null`.
- In `messageRows`, inside **the existing single entry pass**
  (`messages.ts:368-379`, before the pieces loop):
  ```ts
  for (const [id, fate] of Object.entries(e.machines ?? {})) {
    const call = latest.get(id)
    if (call) machineOf.set(call, fate)
  }
  ```
  `machineOf: Map<Call, MachineFate>` — keyed by the **object**.
- `flush` splits the group where `machineOf.get(call)` differs (compared on
  `name` **and** `ran`), emitting one `StepsRow` per run.
- `StepsRow` cache reuse test gains the machine comparison.
- `Step` unchanged.

**RED** (all in `messages.test.ts` unless noted)
- A, A, B, A ⇒ three `StepsRow`s in order, machines A, B, A
- a run with no machines ⇒ one row, `machine: null`
- `null` next to `local` ⇒ two rows
- **the same call id in two turns** ⇒ each call takes its own turn's machine
- a machine arriving on the request entry after the response still labels the call
- a response whose machine just landed does **not** reuse the cached machine-less row
- a failed `alpha` next to a real `alpha` ⇒ two runs
- **a run of one call with a machine still gets a `StepsRow` with that machine**
  (the boundary case: it is a block of one)
- **every `StepsRow` literal in the test suite takes the new field** — found by
  `grep -rn "kind: 'steps'" frontend/src`: `steps.test.ts:28-31` (a full-object
  `toEqual`), `labels.test.ts`, `labels.secrecy.test.ts`, `render.test.ts`,
  `turns.test.ts`, and `ui/session/RowTools.test.tsx:7-11`. All six fail
  `tsc` (`make check` → `npm run build`) until updated; each gets `machine: null`
- `tools.test.ts`: `Call.machine` is never read from the input

**DoD**
- [ ] no `machine` is ever inferred from the tool input
- [ ] all six `StepsRow` literals updated to `machine: null`, none deleted or loosened
- [ ] `make check` green (typecheck + lint + unit)

## U6 — the header names the machine

Depends on: U5. File scope: `StepsRow.tsx`, `StepsRow.test.tsx` (new),
`StepsRow.browser.test.tsx` (new — replaced the planned
`Transcript.browser.test.tsx`: a focused component browser test is the right
home, as `AskCard.browser.test.tsx` is).

**Change** — in the summary button (`:78`), between the count (`:80`) and
`row.ran` (`:83`):
- `machine === null` ⇒ nothing new (byte-identical to today)
- `ran === true` ⇒ `<span className="mono clip" title={name}>{name}</span>`
- `ran === false` ⇒ the same span with `bad` added, text `not on <name>`
- name sanitised first: strip control chars + bidi overrides, collapse spaces,
  cap 64; empty after that ⇒ treated as `null`

**RED**
- `StepsRow.test.tsx` (new): header shows the name once for a 2-step run; `null`
  renders as today; `ran: false` reads `not on <name>`; a hostile name
  (newline, bidi override, 10 KB) renders safely; **a name that is empty or
  whitespace after sanitisation renders as the `null` case** (design §1.4); a
  long name is clipped with a title; the button's accessible name contains the
  machine
- `StepsRow.browser.test.tsx` (new; the plan named `Transcript.browser.test.tsx`):
  one header names the machine for a three-step run and **no row repeats it** —
  with the block OPEN, so the rows exist to repeat it

**DoD**
- [ ] `seal.css` not edited
- [ ] browser test passes (`npm run test:browser`)

## U7 — the loop passes the real call id

Depends on: U1. File scope: `src/Seal/Agent/Loop.hs` only.

**Change**
- `Loop.hs:791` passes `Just tcid` — the `CbToolUse` id already in scope at
  `:764`.

*Where the other call sites live:* U1's commit carries the signature change
**and** every call-site fill-in it forces (Loop `:791`, `TurnEngine :1452`,
and the test sites all pass `Nothing`), so U1 is green on its own and its file
scope above lists them. U7 is then a one-line behavioural change: the loop
passes the real id instead of `Nothing`, and has its own test proving the
recorded invocation carries it.

**RED**
- a loop-level test (existing dispatch spec or `LoopSpec`) asserting the
  invocation entry recorded for a `tool_use` block carries that block's id.

**DoD**
- [ ] `make check` green with `-Werror`
- [ ] no call site passes a raw `Text` where `ToolCallId` is expected

## Done-when → plan item

| Requirement (Done when) | Covered by |
|---|---|
| 1. a call shows the machine in its block header | U3 → U4 → U5 → U6 |
| 2. the name appears once, in the header | U5 (one `StepsRow` per run) + U6 (browser test) |
| 3. A, A, B, A ⇒ three blocks in order | U5 test |
| 4. machine-less calls are not grouped under a machine | U5 (`machine: null`, no heading) |
| 5. an unusable machine shows the name asked for, reads failed | U1 (error branch) → U3 (`ran: false`) → U6 (`not on <name>`) |
| 6. a transcript with no machine renders as today | U3 (empty map omitted) + U6 (`null` branch) |
| 7. `make check` green + a person has run it | U7 + the manual step below |

## Stated degradations (no unit to build — asserted as *unchanged behaviour*)

The design (§1.2) accepts two degradations; the plan must not silently drop
them, so each gets an assertion that the *old* rendering still happens:

| Degradation | Where | Assertion |
|---|---|---|
| **aborted turn** — no following request entry, so no carrier | design §1.2 | U5: a response with no following request entry yields `StepsRow.machine === null` (renders as today) |
| **page boundary** — a page starting at the request has an empty map | design §1.2 | U5: an entry list whose first entry is a request with no harness entries yields `machine === null` |

Neither invents a new entry; both are "renders as today", which is
requirement 6.

## Verification

- `make check` (build + test + lint + frontend unit + lint) after every unit
- `npm run test:browser` in U6
- **manual (Done-when 7)**: run the gateway, open a session that used two
  machines, confirm the heading, the single name per block, the split after the
  change, no heading on a machine-less block, and a failed call naming an
  unusable machine. Record what was seen in the PR's *How this was verified*.

## Rollback

Single revert of the unit commits. No persisted-format change beyond an
optional `erMeta` key and an optional wire field, both ignored by older
readers — so a revert needs no data migration.

## Gate status

Plan Review Gate: pending (3 adversarial reviewers — Feasibility, Completeness,
Scope & Alignment).
