# Tool availability — design review gate, round 1 findings and triage

Round 1 reviewed design revision 1. **Two of five reviewers reported** (Product
Manager, Designer, both NEEDS_REVISION); the Architect and CTO **timed out**
after 600 s, and the Security reviewer **errored** on a locked keyfile
(`~/.seal/keys/machines/askpass: resource busy (file is locked)`). Their
findings are not in this record, and their verdicts are not counted as
approvals. Round 2 re-runs those three.

Triage rule: the orchestrator assigns the bucket, never the reviewer. A finding
may not add scope on its own authority.

## Verified against source

Every load-bearing claim below was re-checked in the working tree.

| # | Finding | Reviewer | Verification | Bucket |
|---|---|---|---|---|
| 1 | The catalog has **no machine dimension**: `requiredTools :: InstallFacts -> [ToolNeed]` has no scope, so probing `tokyo` would demand `age`, `docker`, `signal-cli`, `qrencode`, `tmux` there | PM (B1) | `uioShellExec`/`uioBinExec` run on the machine; `proc "tmux"` (Tmux.hs:184), `proc "rsync"` (AgentMetaCache.hs:528-533), `proc "ssh-keygen"` (API.hs:6493), `age` (Vault/Age.hs:147) are all spawned **by the gateway**. `tryCodegraphInit` goes through `uioShellExec` (Repo.hs:600), `uioSearchFiles` through `runRemoteShellText` (UntrustedIO.hs:1573) — those are on the machine | **IN SCOPE** — `ToolNeed` gains a scope; the probe filters |
| 2 | **Check tools is unreachable for `local`**: `MachinesPage.tsx:58` renders `LocalMachine` (MachineEditor.tsx:32), a component with no `MachineFields`/`TestConnection` at all | PM (B2), Designer (5) | both files read | **IN SCOPE** — `LocalMachine` named as a host of the control |
| 3 | Decision 7's **"links to Settings › Machines"** is not designed; `HealthPage`'s `Row` (HealthPage.tsx:16-38) emits plain `<span>`s with no link affordance | PM (B3), Designer (6) | file read; route `{page:'machines'}` → `/machines` exists (routes.ts:19-20,133) and `kit/AppLink.tsx` is the nav helper | **IN SCOPE** — `Row` gains an optional link |
| 4 | **The capability sentence and the fix have no delivery path**: §6 returns `ToolStatus` (tool, where, found_at, optional) and §7's `data` has tool/machine/found_at, but §6.3 asks the view to render "the capability sentence and the fix" from nothing | Designer (1) | design.md rev 1 §6.1/§6.2/§7 read against §8 | **IN SCOPE** — the **server renders**; both the tool response and the health `data` carry the rendered `message` |
| 5 | The health row's **copy is unspecified** and `{"checked": n}` cannot produce the requirements' example (`6 tools, 5 needed on this machine`) | Designer (2) | requirements line 154 quoted; rev 1 §7 read | **IN SCOPE** — `data` carries `total`/`needed`/`missing[].message`; `detailFor` strings pinned |
| 6 | **No read path**: only a POST exists, so closing and reopening the editor forgets the result and its time (Done #11) | Designer (3) | rev 1 §6 read; `handleMachineGet` (API.hs:2297) is the only GET | **IN SCOPE** — `GET /api/machines/:name/tools` |
| 7 | **Per-tool `unknown` exists in §13 but not in the model**: §5's status is a closed three-value word, and §6.3's marks are ✓/✗/– with `–` already meaning "Not in use" | Designer (4) | rev 1 §5, §6.3, §13 read | **IN SCOPE** — `unknown` added to the status word and given its own mark and copy |
| 8 | **A probe that cannot reach the machine** has no stated outcome, and rev 1 §6.2's claim "a machine whose key is broken can still be checked" is **false**: the probe goes over the same SSH transport | Designer (4), PM (S2) | `probeTools` runs through `runRemoteShell` (MachineProbe.hs:196 pattern) | **IN SCOPE** — the claim is withdrawn; "could not reach" is its own state, never "missing" |
| 9 | **"A Check tools control on a machine's row"** (requirements line 80) vs rev 1's editor placement; `ItemRow` is a `<button>` (ItemRow.tsx:21), so a nested control is invalid HTML | Designer (5) | both read; `SessionMarkMenu.tsx:116,132` + `data-owns-clicks` (AppLink.tsx:25) is the precedent for a control inside a row | **IN SCOPE** — the machines list row gains a trailing control (§6.4 below) |
| 10 | `tmux` was justified as "the TUI ships in the same binary", which is not a capability predicate | PM (S4) | `HeTmuxMissing` (Handles/Harness.hs:38) is raised when tmux is absent; harness tabs need it (Send.hs:200-203) | **IN SCOPE** — the capability is named, and tmux is **gateway-scoped** (finding 1) |
| 11 | **§9.1 overstates**: `runRealBytes`/`runRealStream` still collapse every non-zero to `ExecRemoteUnreachable` (Remote.hs:350-356, 403-410), and other opcodes will now surface a bare `[exit code: 127]` | PM (S6) | both arms read | **IN SCOPE** — the claim is narrowed; the message contract is restated |
| 12 | `checked_at` is in the state file but never said to be shown; the check's own `checkedAt` is stamped when the check is built, i.e. **now** | Designer (S1) | Health.hs:73 (`_check_checkedAt`), 183 | **IN SCOPE** — the tools check stamps the **recorded** time |
| 13 | Optional tools are listed always, while requirement 122 says "only when the feature is in use" | PM (S5), Designer (S5) | requirements lines 122, 162 | **IN SCOPE** — the reading is stated in §3: a listed optional tool with no feature configured is **omitted**; the requirements' own sample shows `– codegraph` only because it is in the list as an example |
| 14 | A sixth check with `not_checked` makes a fresh install read `Health unknown` (summary.ts:36-40 special-cases only `channels_not_checked`) | Designer (S) | summary.ts:36-40, summary.test.ts read | **IN SCOPE** — accepted and stated; no summary change (the overall state is already `unknown` for other reasons on a fresh install) |
| 15 | Pin the display order and the `local` copy ("this machine") | Designer (S) | — | **IN SCOPE** — order = catalog order; the `local` sentence is pinned in the same exact-text test |
| 16 | "Check tools is a row control, so it needs a second host in the editor for an unsaved machine" | Designer (Q) | `NewMachineEditor.tsx:99` has `TestConnection` | **IN SCOPE** — an unsaved machine shows the result but it is not recorded (same rule as its OS), stated in §6.4 |

## Constraint corrections

| # | Finding | Reviewer | Basis |
|---|---|---|---|
| — | none | — | Every finding in round 1 was IN SCOPE; no reviewer reopened a frozen decision |

## New requirements

| # | Finding | Reviewer | Disposition |
|---|---|---|---|
| — | none | — | — |

## Open questions carried to the operator

None. The two questions the Designer raised are answered by the baseline:
the control goes on the machine's **row** (requirements line 80) *and* in the
editor beside Test connection; the health row is driven by "any machine with a
result" (approved answer 7).

## What round 1 did not cover

The **Architect**, **CTO** and **Security** verdicts are missing: two timed out
and one errored on a locked keyfile. Round 2 must re-run all three on revision
2 before the gate can pass. In particular the following round-1 claims are
**unverified** and are not relied on in revision 2:

- anything the Architect would have checked about `Remote.hs`'s 127 arm, the
  `dispatchOn` machine name, or the `TurnEngine` post-call hook (revision 2
  re-verified those three itself, and cites line numbers);
- the trust-boundary review of the new probe and the new routes (revision 2
  states the controls it assumes and asks the Security reviewer to confirm
  them against `server.hs`'s access middleware).
