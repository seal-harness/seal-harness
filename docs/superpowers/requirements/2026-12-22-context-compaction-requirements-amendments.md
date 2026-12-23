# Requirements amendments — harness loop hardening: context compaction

Appended to `docs/superpowers/requirements/2026-12-21-harness-loop-hardening-requirements.md`
(behaviour 6, Done-when 16–20). That document is frozen; a change to it is
recorded here with its approval, and the frozen body is edited only to match,
marked with the amendment.

**Approved**: awaiting the operator (2026-12-22).
**Status**: approved 2026-12-22 by the operator — all four flagged defaults
accepted. FROZEN alongside the baseline; changing A1 now needs a scope-change
request.

---

## Context

Behaviour 6 already specifies the checkpoint: at 80% of the input budget,
older history is replaced by a model-written summary, the recent tail is kept
by size (about 20,000 tokens, or a quarter of the window when smaller), the
person sees a marker in the transcript, the full history stays on disk, the
next turn starts from the same checkpoint, and a summarizer failure falls back
to drop-oldest-with-notice.

The 2026-12-22 research note (context compaction across harnesses; agent notes,
not committed) found one cheaper step the baseline does not mention: **prune
old tool results before calling any model**. Every serious harness does this
first, and the baseline's own behaviour 3 already defines the shape of an
elided result (its reference line plus a sentence naming the log file).

**The tail-by-size item needs no amendment** — behaviour 6 already states it.

---

## A1 — old tool results are pruned before any summary is written

**What changes.** Compaction gains one step ahead of the summary: when a
request reaches the threshold, old tool results **outside the recent tail**
are shortened — no model call — and the request is measured again. Only if it
still does not fit does Seal write a summary.

- **Order.** Prune → re-measure → summarize only if it still does not fit.
  A conversation that fits after pruning gets no summary and costs no extra
  model call.
- **What the model sees for a pruned result.** Its reference line
  (`[output → 000012.log, 812345 bytes]`) plus a sentence naming the log file
  and how to read it with `SESSION_MANAGE read_output` — the same shape as a
  result elided by the turn budget in behaviour 3. The body is not sent.
- **What is kept.** The result stays a tool result: its `is_error` flag and
  its pairing with the tool call that produced it are untouched. A pruned
  result never splits a call from its result.
- **The transcript is unchanged.** Pruning changes the request only, like
  today's truncation; the full result remains on disk and the
  checkpoint/marker behaviour of behaviour 6 is unchanged.
- **A result with no log file is never pruned.** The five opcodes that bypass
  the output cap (`SECRET_MANAGE`, `ASK_HUMAN`, `SHOW_HUMAN`, `SKILL_LOAD`,
  `SKILL_MANAGE load`) produce no log, so there is no file to point at.
- **A pruned result is still complete in its log file** — the same guarantee
  behaviour 3 gives.

**What did not change.**

- The threshold: 80% of the room a request has for input (the model's window
  minus the output cap Seal asks for).
- The recent tail: kept by size (~20,000 tokens, or a quarter of the window
  when smaller), never split between a tool call and its result.
- The checkpoint, the marker, the same-checkpoint-next-turn rule, and the
  fallback to drop-oldest-with-notice on a summarizer failure.
- Every constraint in the frozen document.

---

## Done when (in addition to the frozen 22)

23. When a request reaches the threshold, old tool results outside the recent
    tail are replaced by their reference line and a sentence naming the log
    file, and the request is re-measured before any summary call is made.
24. A conversation that fits after pruning is sent with no summary written and
    no extra model call.
25. A pruned result keeps its error flag and its tool-call pairing; its log
    file still holds the full output.
26. A result produced by `SECRET_MANAGE`, `ASK_HUMAN`, `SHOW_HUMAN`,
    `SKILL_LOAD` or `SKILL_MANAGE load` is never pruned.
27. Pruning changes the request only: the transcript still holds every full
    tool result afterwards.

---

## Flagged decisions taken (4)

1. **Pruning is transient** — the transcript keeps the full result; a later
   turn prunes from the full history again. (Consistent with today's
   truncation, which is a per-request view.)
2. **A pruned result keeps its reference line only**, not a head/tail preview.
   The body is in the log, and the reference line is what behaviour 3 already
   leaves when a result is elided.
3. **No log, no pruning** — the five bypass opcodes are left as they are,
   because a pointer to a log that does not exist would be untrue.
4. **Prune before summarize, always** — the summary is the last resort, never
   the first step.
