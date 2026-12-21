import type { Notice } from '../stream/reduce'
import type { WireEntry } from '../wire/entry'
import type { MessageRow, TranscriptRow } from './messages'

// A notice never changes, so its row is made once.
const made = new WeakMap<Notice, MessageRow>()

function noticeRow(n: Notice): MessageRow {
  const had = made.get(n)
  if (had) return had
  const row: MessageRow = { kind: 'message', key: `notice-${n.id}`, entry: null, from: 'seal', sender: 'Seal', at: '', model: null, tokens: null, text: n.text, streaming: false }
  made.set(n, row)
  return row
}

/**
 * The rows with Seal's notices put where they came: after the rows of the
 * newest entry held then, before the rows of any entry after it. A notice
 * whose entry is no longer held goes last.
 */
export function withNotices(rows: readonly TranscriptRow[], entries: readonly WireEntry[], notices: readonly Notice[]): TranscriptRow[] {
  if (notices.length === 0) return [...rows]
  const order = new Map(entries.map((e, i) => [e.id, i]))
  const placeOf = (n: Notice) => (n.after === null ? -1 : order.get(n.after) ?? Number.POSITIVE_INFINITY)
  const sorted = [...notices].sort((a, b) => (placeOf(a) === placeOf(b) ? 0 : placeOf(a) < placeOf(b) ? -1 : 1))
  const out: TranscriptRow[] = []
  let next = 0
  for (const row of rows) {
    const at = row.entry === null ? undefined : order.get(row.entry)
    // The message that started a turn is stored only when the turn asks the
    // model, so a notice from early in that turn goes after it. The opener is
    // the operator's own or another session's (SESSION_SEND) — both start one.
    const started = row.kind === 'message' && (row.from === 'you' || row.from === 'session')
    // What the model was sent first comes with that message, so it goes before the notice too.
    if (!started && row.kind !== 'preamble') while (next < sorted.length && at !== undefined && placeOf(sorted[next]!) < at) out.push(noticeRow(sorted[next++]!))
    out.push(row)
    if (started) while (next < sorted.length && at !== undefined && placeOf(sorted[next]!) < at) out.push(noticeRow(sorted[next++]!))
  }
  while (next < sorted.length) out.push(noticeRow(sorted[next++]!))
  return out
}
