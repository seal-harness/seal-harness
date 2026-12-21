# Tool-call success and failure in the status bar — Requirements

**Issue**: #468

**Status**: approved 2026-12-16 by the operator. FROZEN. Amended by A2
(2026-12-19) — see `2026-12-19-tool-call-failure-amendments.md`. — changing a
requirement now needs an explicit scope-change request.
**Branch**: `web/tool-call-status-468`
**Scope**: the session page's status bar in the web app, and the whole-session
tally of tool calls that feeds it.

> **What this document is.** The operator's review surface: the complete
> user-facing behaviour of the feature, and nothing else. It is the baseline
> every later design and plan is measured against.
>
> **Review cost**: ~2 minutes.

---

## Behaviour

The status bar at the bottom of a session page gains one group: the label
`Tools`, then the **count** of the session's tool calls that succeeded, then
the count that failed. **(Amendment A1, 2026-12-17 — the first cut showed
percentages.)**

```
Context 4.1k / 8.2k (50%)   12.3k used in total   Session 01:05   Tools ✓ 33, ✗ 1
```

- The success count carries a compact green check and the failure count a
  compact red cross (a count of zero is still shown, as `0`).
- Both figures cover the **whole session**, not the messages currently loaded
  in the viewer. Scrolling, reloading, or loading earlier messages never
  changes them.
- A session with no tool calls at all shows neither figure: the status bar
  looks exactly as it does today.
- As a session's work proceeds the figures update; the value shown is always
  one the gateway computed from the whole session (never a count the page
  assembled from what it happens to have loaded).
- Hovering a count says what it counts, with the percentage behind it, e.g.
  "33 of 34 tool calls succeeded (97%)".

## Which calls are counted

One tool call is one tool use the agent made and got an answer for.

- **Counted**: every tool call the agent made, whatever the tool.
- **Succeeded** means the call returned a result that is not an error — the
  tool did its job. *(A2)* A command that exited non-zero **succeeded**: the
  command ran, and its exit code is information for the model, not a failed
  call (`grep` exits 1 when nothing matched).
- **Failed** means the tool could not do its job: the call's result was an
  error, the call was denied, it was blocked by the repeat detector, it timed
  out or was interrupted, or the shell could not run the command at all
  (exit code 126/127).
- **Not counted**: a question to the person (`ASK_HUMAN`) or a message shown
  to the person (`SHOW_HUMAN`) — those are the person's own turns in the
  transcript, not tool steps. Also not counted: a call that never came back
  (the turn was killed or interrupted while it ran).

Succeeded and failed always account for every counted call between them.

## How the figures are written

*(Amendment A1, 2026-12-17.)*

- **Counts, not shares**, in the bar: `Tools ✓ 33, ✗ 1`. One percentage tells
  you the other, so a count is what a reader can act on (amendment A1).
- The percentage is in the tooltip, as whole numbers (`97%`, `100%`, `0%`). A
  share that is not zero but rounds to none reads `<1%`; a share that is not
  the whole but rounds to all of it reads `>99%`. The two are rounded
  independently.
- The accessible name of each count says what it counts: "33 tool calls
  succeeded", "1 tool call failed".

## Constraints

- **Whole session, from the gateway.** The page loads only the newest 50
  entries of a session; a count derived from what is loaded would move as the
  reader scrolls. The figure is a session fact, like the token total.
- **No new file read per session.** The tally is derived in the read the
  gateway already makes of the session's `entries.jsonl` for its session lists
  — the same read that gives the token figures.
- **An older gateway shows nothing.** A gateway that does not send the tally
  leaves the status bar as it is today; the page must not invent a figure.
- **No stored migration.** Sessions recorded before this change show no
  figures until they record their next tool call; nothing is backfilled.
- **Nothing secret.** The tally is two integers per session; no tool input,
  result or path is recorded or sent.

## Out of scope

- Per-tool breakdowns ("how often did `SHELL_EXEC` fail") and any drill-down
  from the figures.
- The same figures anywhere else: the session list, the rail, the fork page,
  chat channels, the TUI.
- Counting turn failures, model errors, or anything that is not a tool call.
- Charts, sparklines, or a running average over time.

## Done when

1. A session page whose session has tool calls shows both figures in the
   status bar, with the check and the cross, coloured green and red.
2. The figures are the whole session's: loading earlier messages, scrolling,
   or reloading does not change them.
3. A session with no tool calls shows neither figure.
4. *(A1)* A session of calls that all succeeded shows the count with a `0`
   beside it; one where every call failed shows a `0` and the count.
5. *(A2)* A command that exited non-zero counts as a **success** — it ran,
   and the call did its job. Only a call whose tool could not run (denied,
   blocked, timed out, interrupted, or exit code 126/127) counts as a
   failure.
6. `ASK_HUMAN` and `SHOW_HUMAN` calls are not counted.
7. *(A1)* In the tooltip, a share that rounds to zero reads `<1%`, and one
   that rounds to the whole reads `>99%`.
8. Each figure's tooltip gives the percentage and the counts behind it.
9. A gateway that sends no tally leaves the status bar unchanged.
10. The gateway's per-session cost does not grow: the tally comes out of the
    `entries.jsonl` read that already happens for the session lists.

## Needs your call (4)

1. **How the percent is rounded.** Default: whole numbers, the two rounded
   independently (so they may add to 99–101), and `<1%` / `>99%` at the edges
   so a non-zero count never reads as 0%. *Consequence:* the pair never lies
   about a non-zero failure, at the cost of not always summing to exactly 100.
2. **What counts as a tool call.** Default: every tool call the agent made and
   got a result for, except `ASK_HUMAN` and `SHOW_HUMAN`; denied and
   repeat-blocked calls count as failed. *Consequence:* the figures match the
   step rows the transcript shows, and the person's own questions/messages do
   not dilute them.
3. **When the figures update.** Default: when a turn ends — the same moment
   the token total updates. *Consequence:* during a long turn the figure is the
   one from the turn before; it does not tick with every tool call.
4. **Wording in the bar.** Settled by amendment A1 after the operator tried
   the first cut in a running app: `Tools ✓ 33, ✗ 1`, the counts themselves.

## Amendments

**A1 — the figures are counts under a `Tools` label, not percentages** (approved
2026-12-17 by the operator, after trying the percentages in a running app).
The operator's words: *"it doesn't say anything about what specifically we're
talking about that failed. Also, I think using % makes it a little bit less
informative, because if you know one percentage, you know the other is going to
be one minus that."* The requested format is `Tools ✓ A, ✗ B` — *"where A is the
number of successes in green, and B is the number of failures in red"*.

The Behaviour, "How the figures are written", Done-when 4 and 7, and
"Needs your call" 4 above are updated to match. Full reasoning:
`2026-12-17-tool-call-status-requirements-amendments.md`.

Unchanged: everything under "Which calls are counted", every Constraint (whole
session, from the gateway, no new read, an older gateway shows nothing) and
"Out of scope". The gateway side needs no change — the wire already carries
the two counts.
