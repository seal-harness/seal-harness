# On hold row status menu — Learnings

**PR** #465 · **Branch** `web/on-hold-row-mark-menu` · **Date** 2026-12-17

A one-component change: On hold rows in the session rail get the same
chevron/drop-down as Active tabs, minus the On hold item.

## 1. Amending a frozen requirements doc, in this repo's idiom

The 2026-12-06 session-status requirements are marked **Frozen** ("changes are
scope-change requests requiring human sign-off") — but they are not edited in a
new file or a changelog. An accepted operator change is recorded *in place*,
three ways, each stamped with the operator and the date:

1. a paragraph in the header block: `**Amended by the operator (YYYY-MM-DD)**: …`
   ending "Everything else in this document stands."
2. the affected decision line rewritten and tagged `*(Amended by the operator,
   YYYY-MM-DD.)*`
3. the "Done when" item restated in its new form (not "was X, now Y")

The design doc gets the same header paragraph plus a parenthetical at the
section it names ("amended by the operator, YYYY-MM-DD: …"). Copy the existing
"Amended 2026-12-06 by the operator" block as the template; the file's
convention is that the amendment is *visible*, not that the old wording is
erased.

## 2. The rail's control is driven by a list, not a boolean

`SessionRow`/`Group` took `canMark: boolean`. Passing the mark list itself
(`marks?: readonly SessionMark[]`) makes "which rows have the control" and
"what the control offers" one fact, so the On hold section is just a different
list (`ON_HOLD_MARKS`) instead of a second code path.
