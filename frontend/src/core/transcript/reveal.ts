/**
 * A link always shows what it names, without changing the view.
 *
 * Readable hides step rows, preambles and interim replies — and every one of
 * those is a row a permalink can name, because each carries its own
 * `RowTools`. A filtered view would otherwise answer a link with nothing: the
 * row it names is not in the list, `keys.indexOf` is -1, and the page either
 * does nothing or re-renders forever.
 *
 * So the named row is spliced into the displayed list for as long as the
 * address names it. This module decides *which* row that is; the page decides
 * how to render it (opened) and where it goes.
 */

import { anchorTarget } from './audit'
import type { TranscriptRow } from './messages'

/**
 * The row a link names that the current view does not show, or null when there
 * is nothing to splice.
 *
 * Resolves against the **unfiltered** rows, so it does not matter what the view
 * keeps. `anchorTarget` already matches any row's own key and additionally
 * resolves a step's `#tc-…` anchor to the steps row that holds it, so the rule
 * is kind-agnostic: whatever the anchor names is what comes back.
 */
export function revealedRow(
  rows: readonly TranscriptRow[],
  shown: readonly TranscriptRow[],
  anchor: string | null,
): TranscriptRow | null {
  if (!anchor) return null
  const target = anchorTarget(rows, anchor)
  if (!target) return null
  if (shown.some((row) => row.key === target.key)) return null
  return rows.find((row) => row.key === target.key) ?? null
}

/**
 * The displayed list with the revealed row put back where it belongs.
 *
 * The row keeps its place in transcript order, so the page stays one
 * continuous list and the window, the reading keys and the scroll anchor all
 * work unchanged.
 */
export function withRevealed(shown: readonly TranscriptRow[], rows: readonly TranscriptRow[], revealed: TranscriptRow | null): TranscriptRow[] {
  if (!revealed) return [...shown]
  const at = rows.findIndex((row) => row.key === revealed.key)
  if (at < 0) return [...shown]
  // Insert before the first shown row that comes after it in the full list.
  const after = new Set(rows.slice(at + 1).map((row) => row.key))
  const insertAt = shown.findIndex((row) => after.has(row.key))
  const out = [...shown]
  out.splice(insertAt < 0 ? out.length : insertAt, 0, revealed)
  return out
}

/**
 * The key to show after the rows are replaced by a different set for the same
 * reading position, or null when there is nothing to go to.
 *
 * `top` is the row that was at the top of the view before the change. When it
 * is still shown, it stays; when the view hid it, the nearest row at or above
 * it in the old order stands in — which is the requirement's "the nearest
 * visible row above it". Keys present in both lists are the only candidates,
 * because every other row is gone.
 */
export function placeAfter(keysBefore: readonly string[], keysAfter: readonly string[], top: string | null): string | null {
  if (keysAfter.length === 0) return null
  if (top === null) return null
  const at = keysBefore.indexOf(top)
  if (at < 0) return null
  const shownNow = new Set(keysAfter)
  // Walk back from the row the reader was on to the nearest one still shown.
  for (let i = at; i >= 0; i--) {
    const key = keysBefore[i]!
    if (shownNow.has(key)) return key
  }
  // Nothing at or above it survived: the first row still shown is the nearest.
  return keysAfter[0] ?? null
}
