# Sub-agent transcripts — design review gate, round 1 findings and triage

Round 1 reviewed design revision 1. Two of five reviewers reported (Architect,
Product); the CTO errored, and Designer and Security had not reported at the
time of writing. This file records every finding, the verification performed,
and the bucket assigned, so revision 2 and any later round can be measured
against it.

Triage rule: the orchestrator assigns the bucket, never the reviewer. A finding
may not add scope on its own authority.

## Verified against source

Every load-bearing claim below was re-checked in the working tree; the `rg`
pattern or file:line is given so it can be re-run.

| # | Finding | Reviewer | Verification | Bucket |
|---|---|---|---|---|
| 1 | `createRun`/`completeRun` have no production call sites; the run-record registry is never written, so `listRunsForParent` always returns `[]` | Architect (B2), PM (B1) | `rg -n 'createRun\|completeRun' -g '*.hs'` → only `RunRecord.hs` + `RunRecordSpec.hs` | IN SCOPE — data source replaced |
| 2 | `GET /api/sessions/:id/agents` already exists (`handleSessionAgents`, API.hs:3121) and feeds the setup agent dropdown (`sessionSetup.ts:79`) | Architect (B1), PM (B2) | API.hs:623 dispatch; handler read | IN SCOPE — route renamed to `/subagents` |
| 3 | A nested (plain `AGENT_START`) child broadcasts no state and no tool call: `Worker.hs:374` gates the run-start hook on `topLevel`; `aeOnToolCall = \_ _ -> pure ()` (Worker.hs:446) | Architect (B3), PM (B3) | both lines read | IN SCOPE — new emission point specified |
| 4 | `CsFailed -> (OutcomeOk, EndComplete)` (RunRecord.hs:700); registry maps `CsFailed -> Stopped` (Registry.hs:222). Only `crStatus` is truthful | Architect (B6) | both mappings read | IN SCOPE — projection uses `ChildStatus` |
| 5 | `ChildWorkerOutcome … 0 0` is hard-coded (Worker.hs:466, "Report 0 for now") | PM (B7) | line read | IN SCOPE — per-row tokens dropped; page sums entries |
| 6 | The wire-casing precedent was backwards: `/transcript` is camelCase (`teLineToFrontend`, Transcript.hs:499); API.hs:5191 states the rule | Architect (B5) | lines read | IN SCOPE — route payload is camelCase |
| 7 | `stopAgent` `killThread`s **and deletes** the registry entry (Registry.hs:259-273), so a stopped agent loses its row; `interruptAgent` (Registry.hs:285) is the cooperative one | Architect (stop does not cascade), PM (B4) | both read | IN SCOPE — Stop uses `interruptAgent`; descendants walked explicitly |
| 8 | `saveRunRecordToDisk`/`loadRunRecord` also have no production call sites, so the module's documented durability is unimplemented | PM (P1) | `rg` → only `RunRecordSpec.hs` | PRE-EXISTING — file an issue; revision 2 depends on none of it |
| 9 | `CleanupDelete` is genuinely never consulted by any `removeDirectoryRecursive` site | PM (C1), Architect (verified list) | all four discard sites read | CONSTRAINT CORRECTION — no action; requirement decision 1 already holds |
| 10 | "Let me message a running sub-agent from its page" | PM (N1) | barred by `childCcPrompt` (Worker.hs:319) and frozen decision 2 | NEW REQUIREMENT — **declined**, recorded for the file |

## Accepted without further verification (design-level, no source claim)

| # | Finding | Reviewer | Bucket | Action in revision 2 |
|---|---|---|---|---|
| 11 | Per-row `steps`/`tokens` are creep: requirements' DW5 says "and nothing else"; those figures belong on the child page | PM (S1) | IN SCOPE | fields removed from the row payload; computed on the child page from `entries.jsonl` |
| 12 | `handleToolResultSlice`'s part-cache key collides across children (sizes read 0) | Architect, PM (B6) | IN SCOPE | key includes the session id; sizes from the resolved dir |
| 13 | `handleTranscript` builds entries with the **active** session's model/timestamp (`srActive`) | PM (B6) | IN SCOPE | read the requested session's meta |
| 14 | The `"transcript"` probe should test `conversation.jsonl`, not `entries.jsonl` (a child can be conversation-only) | Architect | IN SCOPE | probe `conversation.jsonl` |
| 15 | Revision 1 claimed "one PR" for six coupled changes | CTO (pre-read) | IN SCOPE | split into three PRs with seams and order |
| 16 | `projectState` mixes up `ChildStatus` and `RunOutcome` | Architect (B6) | IN SCOPE | table rewritten on `ChildStatus` |
| 17 | A settled `ChildStatus` must beat a stale live `AgentStatus` | PM (S6) | IN SCOPE | precedence rule stated and tested |
| 18 | `listRunsForParent` filters direct parents only; nesting needs a recursive walk | PM (Q3) | IN SCOPE | disk walk (nested dirs) replaces it |
| 19 | Filter `aiPeer` — handoffs would otherwise list as sub-agents | Architect | IN SCOPE | noted; the disk walk does not see handoffs at all (they are top-level), which resolves it |
| 20 | Child page should say in words why there is no composer | PM (S7) | IN SCOPE | one line of copy specified |
| 21 | Say where the archived state comes from, so Stop is not offered | PM (B5) | IN SCOPE | payload gains no field; the panel reads the parent's archived state, which the page already knows |
| 22 | Record measured contrast per state in both themes | PM (S5) | IN SCOPE | testing section requires the numbers in the PR |

## Questions answered in revision 2

- **Q1 (Architect): wire the run-record lifecycle, or read the disk?** Read the
  disk. Wiring the lifecycle is a subsystem that gates a UI feature; it is
  filed instead.
- **Q2 (Architect): is the goal `ctGoal` and not `ctDescription`?** Yes —
  `ctGoal` is the child's first user message, and the requirements say "the goal
  it was given". The disk read takes the first user message, which is `ctGoal`
  by construction.
- **Q3 (Architect): casing?** camelCase, confirmed against `teLineToFrontend`
  and API.hs:5191.
- **Q1 (PM): is `srActive` swapped per request?** No — it is process-global
  (Send.hs:1118), which is why finding 13 is a real bug and not a false alarm.
- **Q2 (PM): what does the panel show for a session that did delegate, given the
  empty registry?** The disk walk: the button is present and the rows come from
  `session.json` + the live registry's `aiStatus`.

## Not verified

The reviewers ran no build, no test and no live gateway. Claims about which
handler wins a duplicate route, and about live behaviour under a real broker, are
inference from the dispatcher's ordered matches. Revision 2's own claims are
sourced to file:line but have likewise not been executed; the plan's first work
unit is what turns them into observed behaviour.
