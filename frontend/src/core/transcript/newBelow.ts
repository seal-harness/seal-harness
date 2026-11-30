/**
 * Counts the messages that arrived below while the reader was reading
 * further up. The reply that was being written when reading began counts
 * as seen while it grows; once finished it counts as one new message.
 */

import type { MessageRow } from './messages'

export type SeenMark = { lastFinished: string | null; live: string | null }

export function markSeen(rows: readonly MessageRow[]): SeenMark {
  let lastFinished: string | null = null
  for (let i = rows.length - 1; i >= 0; i--) {
    if (!rows[i]!.streaming) {
      lastFinished = rows[i]!.key
      break
    }
  }
  const last = rows[rows.length - 1]
  return { lastFinished, live: last?.streaming ? last.key : null }
}

export function countNew(rows: readonly MessageRow[], mark: SeenMark): number {
  let from = 0
  if (mark.lastFinished !== null) {
    const at = rows.findIndex((r) => r.key === mark.lastFinished)
    if (at < 0) return 0
    from = at + 1
  }
  let n = 0
  for (let i = from; i < rows.length; i++) if (rows[i]!.key !== mark.live) n++
  return n
}

/** "1 new message below", "3 new messages below". */
export function newBelowText(n: number): string {
  return `${n} new ${n === 1 ? 'message' : 'messages'} below`
}
