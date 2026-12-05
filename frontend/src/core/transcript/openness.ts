import type { MessageRow, TranscriptRow } from './messages'

/** How the transcript is shown: the reader's outline, or all of it opened. */
export type ViewMode = 'readable' | 'everything'

/** Readable first: it is the fix for a screenful of collapsed rows. */
export const DEFAULT_VIEW_MODE: ViewMode = 'readable'

/** Whether a row carries thought worth expanding. */
const thinks = (row: TranscriptRow): boolean =>
  row.kind === 'message' && row.thinking !== undefined && row.thinking.length > 0

/**
 * The key of the newest row whose thinking shows; null when no row has any.
 *
 * One backward scan. "Newest" is by position in the list being displayed, so it
 * follows the reply being written: as a new turn streams, the row that gains
 * thinking becomes the newest and the previous block closes in the same render.
 */
export function newestThinking(rows: readonly TranscriptRow[]): string | null {
  for (let i = rows.length - 1; i >= 0; i--) {
    const row = rows[i]!
    if (thinks(row)) return row.key
  }
  return null
}

/** What a view opens by default. */
export type Openness = {
  /** Every step list and preamble is open (Everything). */
  all: boolean
  /**
   * The key of the one reply whose thinking is expanded, in Readable: the
   * newest. Null in Everything, where every one is open instead.
   */
  thinking: string | null
}

/**
 * The openness a view imposes on the rows it shows.
 *
 * Readable expands exactly one thinking block, the newest (A3: the previous
 * collapses as the next appears), and closes the rest. Everything opens every
 * step list, preamble and thinking block. Steps and preambles are absent from
 * Readable altogether, so `all: false` never needs a finer answer for them.
 */
export function opennessOf(mode: ViewMode, rows: readonly TranscriptRow[]): Openness {
  return mode === 'everything'
    ? { all: true, thinking: null }
    : { all: false, thinking: newestThinking(rows) }
}

/**
 * Whether Readable should render a reply's `Thinking` control at all.
 *
 * Absent for a reply that has prose — DoD 2's "not shown at all" — except the
 * newest, whose thought is expanded. Always present for a reply with no prose:
 * it has nothing else to show, and A3a says a block that slides out of the
 * newest position **collapses**, not disappears, so the turn keeps its one
 * line instead of reducing to a bare timestamp.
 */
export function showsThinking(row: MessageRow, open: Openness, everything: boolean): boolean {
  if (everything) return true
  if (row.thinking === undefined || row.thinking.length === 0) return false
  return row.key === open.thinking || row.text.trim() === ''
}

/** Whether a reply's `Thinking` starts expanded. */
export function thinkingExpanded(row: MessageRow, open: Openness, everything: boolean): boolean {
  return everything || row.key === open.thinking
}
