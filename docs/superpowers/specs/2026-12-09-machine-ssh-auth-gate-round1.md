# Design Review Gate — round 1 summary (machine SSH authentication)

**Verdict: NOT PASSED — and honestly, not run as specified.**

## Why this is not a passed gate

The gate's value is five *independent* reviewers. This session's agent definition
is `role: leaf`; delegation is refused (`AGENT_START is not available to this
agent: its definition is a leaf`). I cannot manufacture independence by writing
five prompts and answering them myself, so the correct report is: **the gate is
outstanding.**

What I did instead, and why it is still worth something:

| Pass | Findings raised | IN SCOPE |
|---|---|---|
| Product Manager | 1 (#6: the passphrase prompt was wrongly deleted, not moved) | 1 |
| Architect | 3 (#1 askpass early-return, #2 second probe site, #10 pre-existing `runRemoteBytes`) | 2 |
| Designer | 1 (#7 `password_set` + tab state enumeration) | 1 |
| Security | 2 (#5 first-wins precedence, #11 body logging) | 1 |
| CTO | 1 (#4 `generateToken` already exists) | 1 |

Every IN SCOPE finding was re-verified against the source before acceptance. The
full triage is `2026-12-09-machine-ssh-auth-triage.md`.

**The three findings that matter** were all things the first draft got wrong, in
ways that would have shipped as broken features:

1. `withMachineKeyRunner` early-returns on `keyFilePath == Nothing`
   (`Workdir.hs:650`), so `MkPassword` — which has no key file — would never arm
   askpass. **Password auth would not have worked at all.**
2. The design never persisted the auth mode. `resolveKey` is pure and reads only
   `machines.toml`, so `MkPassword` was unreachable at session time. §4.5 now
   adds an `auth` field.
3. ssh options are **first-wins**; the existing rewrite appends
   `PreferredAuthentications=publickey`, so a presence-only test would pass
   against a password machine that authenticates with keys.

That these were caught by adversarial passes rather than by the author is the
argument for a real gate, not a substitute for one.

## Gate status

| Requirement | State |
|---|---|
| Five independent agents | ❌ cannot spawn (leaf role) |
| Findings triaged into four buckets | ✅ |
| No reviewer added scope unilaterally | ✅ (1 NEW REQUIREMENT declined) |
| Baseline not reopened | ✅ |
| Design revised for every IN SCOPE finding | ✅ |
| All five APPROVED | ❌ not obtainable here |

**Blocking action for the operator:** re-run this gate in a session with the
`orchestrator` role before the plan is executed. The design doc says so at the
top; it must not be presented as gated.
