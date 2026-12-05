/**
 * Readable: the transcript as a reader's outline instead of a log.
 *
 * A tool-heavy session renders as one collapsed row after another and can
 * carry no readable content in a screenful. This keeps what a person wrote,
 * what the agent said to them, and how each turn ended; it drops the working.
 *
 * The rule is stated over the *filtered* sequence: a reply is kept when it is
 * the last one before the next message of yours, or the newest one of all. Two
 * backward passes, no per-row allocation, and the surviving rows are the same
 * objects `messageRows` made, so React redraws nothing that did not change.
 */

import type { MessageRow, TranscriptRow } from './messages'

/** Whether an agent reply has prose — the ordinary "here is what I did" answer. */
function hasProse(row: MessageRow): boolean {
  return row.text.trim() !== ''
}

/** Whether an agent reply has anything at all to show: prose, thought, or the Stopped marker. */
function saysSomething(row: MessageRow): boolean {
  return hasProse(row) || row.thinking !== undefined || row.stopped === true
}

/**
 * The rows a reader wants in Readable, in transcript order.
 *
 * Kept, always:
 *   - every message you wrote;
 *   - every message the agent showed you (`shown`), wherever it falls;
 *   - every row from Seal — a note, a live notice, a failed turn;
 *   - every answered question and approval decision, including `Not answered`
 *     and `Rejected`: a question that went unanswered still says so.
 *
 * Kept, by position: the last agent reply before each of your messages, and the
 * newest agent reply — provided it has something to show.
 *
 * Never kept: step rows (the tools) and preambles (the system prompt, the tools
 * as sent, loaded skills).
 *
 * The switch is exhaustive so a new row kind is a compile error rather than
 * something silently shown: this is a view that suppresses, so it must fail
 * closed.
 */
export function readableRows(rows: readonly TranscriptRow[]): TranscriptRow[] {
  const keep = new Set<number>()
  // `pending` is the newest agent reply seen since the last message of yours,
  // scanned from the end; it is the one that closes that turn.
  let pending = -1
  let newest = -1
  for (let i = rows.length - 1; i >= 0; i--) {
    const row = rows[i]!
    switch (row.kind) {
      case 'message':
        if (row.from === 'you') {
          if (pending >= 0) keep.add(pending)
          pending = -1
          keep.add(i)
        } else if (row.from === 'seal') {
          keep.add(i)
        } else if (row.shown === true) {
          keep.add(i)
        } else if (!saysSomething(row)) {
          // Nothing to show: no prose, no thought, no Stopped marker. Keeping it
          // would render a bare meta line, which is the empty row this view
          // exists to remove. `toRow` never emits one, but the rule must not
          // depend on that.
          break
        } else if (!hasProse(row)) {
          // A reply with no prose — it only thought, or was stopped — is always
          // kept, wherever it falls in the turn, so it never reduces to a bare
          // meta line (A1, A3a). A3 only closes its Thinking; it does not remove
          // the row.
          keep.add(i)
        } else {
          if (newest < 0) newest = i
          if (pending < 0) pending = i
        }
        break
      case 'decision':
        keep.add(i)
        break
      case 'steps':
      case 'preamble':
        break
      default: {
        // A row kind nobody taught this rule about is a bug, not a row to show.
        const unhandled: never = row
        return unhandled
      }
    }
  }
  // The reply that closes the last turn, when the session ends with one.
  if (pending >= 0) keep.add(pending)
  // The newest reply, when no message of yours follows it.
  if (newest >= 0) keep.add(newest)
  return rows.filter((_, i) => keep.has(i))
}
