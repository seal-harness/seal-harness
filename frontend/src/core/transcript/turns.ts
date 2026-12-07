/**
 * A session's rows as the conversation they were: one turn per message you
 * sent, plus everything the agent did before it went quiet again. The turn is
 * the unit the viewer groups by and the unit each detail position folds.
 *
 * Grouping uses row order and `from: 'you'` only — never `forkAt`, which is
 * where a fork starts and says nothing about who wrote what — so rows from
 * sessions older than that field group correctly too.
 */

import type { MessageRow, TranscriptRow } from './messages'

/** One of your messages and everything that followed it until you spoke again. */
export type Turn = {
  /** Stable while the turn's opening row is the same row. */
  id: string
  /** Never empty. */
  rows: readonly TranscriptRow[]
  /** Your message that opened the turn; null for the rows before the first one. */
  you: MessageRow | null
  /** The turn's answer: its last reply that is not a note; null when it failed or said nothing. */
  final: MessageRow | null
  /** The row the turn's own control sits after: your message, else the opening turn's first row. */
  header: TranscriptRow
  /** There is something in this turn worth folding. */
  hasWork: boolean
}

/** A note from Seal, a turn failure, and a stopped reply are Seal speaking, not the agent answering. */
const isAgentReply = (r: TranscriptRow): r is MessageRow => r.kind === 'message' && r.from === 'agent'

/**
 * Whether a turn has anything to fold: it ran something, asked something, failed,
 * was stopped, thought, or said more than one thing.
 *
 * A question-only turn counts as work, even though `messages.ts` excludes
 * `ASK_HUMAN` from the steps group and so gives it no steps row: the turn did
 * something (it asked), and the decision row beside it says what.
 */
export function hasWork(turn: Turn): boolean {
  let replies = 0
  for (const r of turn.rows) {
    if (r.kind === 'steps' || r.kind === 'decision') return true
    if (r.kind !== 'message') continue
    if (r.failed || r.stopped) return true
    if (r.thinking && r.thinking.length > 0) return true
    if (isAgentReply(r)) replies++
  }
  return replies >= 2
}

/** The turn's rows as one turn, once its start is known. */
function close(id: string, rows: readonly TranscriptRow[], you: MessageRow | null): Turn {
  // A failed turn shows its failure card instead of an answer, so an intermediate blurb is
  // never presented as the turn's reply immediately before it.
  const failed = rows.some((r) => r.kind === 'message' && r.failed === true)
  const replies = rows.filter(isAgentReply).filter((r) => r.note !== true)
  const final = failed ? null : (replies[replies.length - 1] ?? null)
  const header = you ?? rows[0]!
  const turn: Turn = { id, rows, you, final, header, hasWork: false }
  return { ...turn, hasWork: hasWork(turn) }
}

/** The rows grouped into turns, oldest first, conserving every row in order. */
export function groupTurns(rows: readonly TranscriptRow[]): Turn[] {
  const turns: Turn[] = []
  let start = 0
  let you: MessageRow | null = null
  for (let i = 0; i < rows.length; i++) {
    const r = rows[i]!
    if (r.kind !== 'message' || r.from !== 'you') continue
    // Rows before the first message are the session's opening: one turn, shown, never dropped.
    if (i > start) turns.push(close(you === null ? 'opening' : `turn-${you.key}`, rows.slice(start, i), you))
    start = i
    you = r
  }
  if (start < rows.length) turns.push(close(you === null ? 'opening' : `turn-${you.key}`, rows.slice(start), you))
  return turns
}

/** The parts of a turn's one-line summary, as data; `labels.ts` composes the sentence. */
export type TurnWorkParts = {
  /** The agent that did the work: the turn's first agent sender. */
  sender: string
  /** How long from the first row to the last, when both ends parse and there is more than one row. */
  ms: number | null
  /** How many tool uses the turn ran, or null when it ran none. */
  steps: number | null
  /** What ran, humanised, in one short line; empty when nothing did. */
  what: string
}
