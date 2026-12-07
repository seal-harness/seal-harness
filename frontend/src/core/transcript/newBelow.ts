/**
 * Counts the messages that arrived below while the reader was reading
 * further up. The reply that was being written when reading began counts
 * as seen while it grows; once finished it counts as one new message.
 */

/** What is read of a row here. */
type Row = { key: string; streaming: boolean; kind?: string }

/**
 * Whether a row is a message the reader could count as new.
 *
 * A turn's work line is synthesized, not received, so it is never a new message. The
 * skip is by **kind**, not by `entry: null`: that field is not unique to synthesized
 * rows — the reply being written and Seal's notices both have it — so skipping on it
 * would stop a growing reply from counting as new once it finished.
 */
const isNewsworthy = (row: Row): boolean => row.kind !== 'turnwork'

export type SeenMark = { lastFinished: string | null; live: string | null }

export function markSeen(rows: readonly Row[]): SeenMark {
  let lastFinished: string | null = null
  for (let i = rows.length - 1; i >= 0; i--) {
    if (!rows[i]!.streaming && isNewsworthy(rows[i]!)) {
      lastFinished = rows[i]!.key
      break
    }
  }
  const last = rows[rows.length - 1]
  return { lastFinished, live: last?.streaming ? last.key : null }
}

/** The first of the new messages, or null when there are none. */
export function firstNew(rows: readonly Row[], mark: SeenMark): string | null {
  const from = mark.lastFinished === null ? 0 : rows.findIndex((r) => r.key === mark.lastFinished) + 1
  if (from <= 0 && mark.lastFinished !== null) return null
  for (let i = from; i < rows.length; i++) if (rows[i]!.key !== mark.live && isNewsworthy(rows[i]!)) return rows[i]!.key
  return null
}

export function countNew(rows: readonly Row[], mark: SeenMark): number {
  let from = 0
  if (mark.lastFinished !== null) {
    const at = rows.findIndex((r) => r.key === mark.lastFinished)
    if (at < 0) return 0
    from = at + 1
  }
  let n = 0
  for (let i = from; i < rows.length; i++) if (rows[i]!.key !== mark.live && isNewsworthy(rows[i]!)) n++
  return n
}

/** "1 new message below", "3 new messages below". */
export function newBelowText(n: number): string {
  return `${n} new ${n === 1 ? 'message' : 'messages'} below`
}
