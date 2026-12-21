# Requirements amendments — tool-call figures in the status bar

Appended to `docs/superpowers/requirements/2026-12-16-tool-call-status-requirements.md`.
That document is frozen; a change to it is recorded here with its approval, and
the frozen body is edited only to match, marked with the amendment.

---

## A1 — the figures are counts under a `Tools` label, not percentages

**Approved**: 2026-12-17 by the operator, after running the first cut of the
feature in a served app.

**Original text** (Behaviour; "How the percent is written"; Done-when 4 and 7):
two percentages, `✓ 97% succeeded` and `✗ 3% failed`, with the counts in the
tooltip.

**Why it changed** — the operator's two reasons, in their words:

> "it doesn't say anything about what specifically we're talking about that
> failed. Also, I think using % makes it a little bit less informative, because
> if you know one percentage, you know the other is going to be one minus that."

The first is a labelling gap: the old bar said "97% succeeded" without saying
succeeded *of what*. The second is arithmetic redundancy: with two shares of one
whole, the second number carries no information the first did not.

**What changed.**

- The bar shows one group: the label `Tools`, a green check with the **count**
  of calls that succeeded, a comma, and a red cross with the **count** that
  failed — `Tools ✓ 33, ✗ 1`. Requested format: *"`Tools ✓ A, ✗ B` … where A is
  the number of successes in green, and B is the number of failures in red."*
- A count of zero is still shown, as `0`, so both numbers are always readable.
- The **percentage moved to the tooltip**, which now reads *"33 of 34 tool calls
  succeeded (97%)"*. The `<1%` / `>99%` edges and the independent rounding still
  apply there.
- Each count's accessible name says what it counts: *"33 tool calls succeeded"*,
  *"1 tool call failed"*.

**What did not change.**

- Which calls are counted, and what makes one a failure — unchanged.
- Every constraint: the figures cover the whole session, come from the gateway
  as a session fact, cost no extra `entries.jsonl` read, and are absent when an
  older gateway sends no tally.
- The gateway and the wire. `SessionInfo.toolCalls` already carries `{ok, failed}`
  as integers, so this amendment is **frontend-only**: `shareText`'s edges and
  rounding survive, applied to the tooltip text instead of the bar.
