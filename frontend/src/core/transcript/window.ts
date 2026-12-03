/**
 * Which rows of a long transcript are on the page: one continuous range,
 * the view plus about two screens on each side. Near an edge rows are
 * added there; rows far beyond an edge are dropped, except rows the reader
 * is using (focus, selected text), which are never dropped. Pure; the page
 * measures the edges and keeps the range.
 *
 * A range names rows by key, so rows added before the first (earlier
 * messages) or after the last don't shift it. `last: null` reaches the end
 * and takes in every row that arrives.
 */

export type RowRange = { first: string | null; last: string | null }

/** Measured on the page, in px. */
export type Edges = {
  /** Content above the view. */
  above: number
  /** Content below the view. */
  below: number
  /** The view's height. */
  screen: number
  /** Rows on the page entirely more than two screens above the view, counted from the top. */
  farAbove: number
  /** The same below the view, counted from the bottom. */
  farBelow: number
}

/** Rows added at an edge in one step. */
export const BATCH = 10
/** Rows on the page when the range starts. */
export const INITIAL = 40

export const WHOLE: RowRange = { first: null, last: null }

/** The range as indices into `keys`: rows `start` up to, not including, `end`. */
export function place(keys: readonly string[], r: RowRange): { start: number; end: number } {
  const total = keys.length
  let start = r.first === null ? Math.max(0, total - INITIAL) : keys.indexOf(r.first)
  if (start < 0) start = Math.max(0, total - INITIAL)
  let end = r.last === null ? total : keys.indexOf(r.last) + 1
  if (end <= start) end = total
  return { start, end }
}

function rangeOf(keys: readonly string[], start: number, end: number): RowRange {
  return { first: keys[start] ?? null, last: end >= keys.length ? null : (keys[end - 1] ?? null) }
}

/** The range named by its rows' keys, so later changes at either end leave it where it is. */
export function fix(keys: readonly string[], r: RowRange): RowRange {
  if (keys.length === 0) return r
  const { start, end } = place(keys, r)
  return rangeOf(keys, start, end)
}

/**
 * The next range after a look at the edges, or null to keep it. `pinned`
 * are keys of rows that must stay on the page.
 */
export function nextRange(keys: readonly string[], r: RowRange, edges: Edges, pinned: ReadonlySet<string>): RowRange | null {
  const total = keys.length
  if (total === 0) return null
  const { start, end } = place(keys, r)
  let lowest = Number.POSITIVE_INFINITY
  let highest = Number.NEGATIVE_INFINITY
  for (let i = start; i < end; i++) {
    if (pinned.has(keys[i]!)) {
      lowest = Math.min(lowest, i)
      highest = Math.max(highest, i)
    }
  }
  let s = start
  let e = end
  const { above, below, screen } = edges
  if (above < screen && s > 0) s = Math.max(0, s - BATCH)
  else if (above > 3 * screen && edges.farAbove > 0) s = Math.min(s + edges.farAbove, lowest, e - 1)
  if (below < screen && e < total) e = Math.min(total, e + BATCH)
  else if (below > 3 * screen && edges.farBelow > 0) e = Math.max(e - edges.farBelow, highest + 1, s + 1)
  if (s === start && e === end) return null
  return rangeOf(keys, s, e)
}

/** The range for a jump to the end: the last rows, keeping the current start when it is already near the end. */
export function endRange(keys: readonly string[], r: RowRange): RowRange {
  const { start } = place(keys, r)
  return rangeOf(keys, Math.max(start, keys.length - INITIAL), keys.length)
}

/** The range around row `at`: a batch above it and a start's worth below, stretched to keep the `pinned` rows. */
export function around(keys: readonly string[], at: number, pinned: ReadonlySet<string> = new Set()): RowRange {
  let s = Math.max(0, at - BATCH)
  let e = Math.min(keys.length, at + INITIAL + 1)
  keys.forEach((k, i) => {
    if (!pinned.has(k)) return
    s = Math.min(s, i)
    e = Math.max(e, i + 1)
  })
  return rangeOf(keys, s, e)
}

/** The height `heights` take with `gap` between them, as one block. */
export function spanOf(heights: readonly number[], gap: number): number {
  if (heights.length === 0) return 0
  let sum = 0
  for (const h of heights) sum += h
  return sum + gap * (heights.length - 1)
}

/** The row at `y` px below the top of the first row, rows having `heights` and `gap` between them. */
export function indexAt(heights: readonly number[], gap: number, y: number): number {
  let bottom = 0
  for (let i = 0; i < heights.length; i++) {
    bottom += heights[i]! + gap
    if (y < bottom) return i
  }
  return Math.max(0, heights.length - 1)
}
