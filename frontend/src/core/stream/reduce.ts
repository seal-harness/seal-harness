/**
 * Frames to one session's live state: its finished entries in order, the
 * reply being written, and the open questions.
 *
 * Today the live reply always arrives with the id `streaming`, so it gets a
 * made-up `key` that stays the same across its updates and changes when a
 * new response starts: after the finished response entry, or when the text
 * stops continuing the previous text (each response's text starts afresh).
 */

import type { Frame, Ask } from '../wire/stream'
import type { WireEntry } from '../wire/entry'

export type LiveReply = {
  /** Stable while one response is written. */
  key: string
  entry: WireEntry
  text: string
  /** Every reply of the turn so far, when the server sends it. */
  turnText: string | null
}

export type SessionStream = {
  sessionId: string
  /** Finished entries, oldest first. An entry never changes once added. */
  entries: readonly WireEntry[]
  live: LiveReply | null
  asks: readonly Ask[]
  /** Counts live replies so far, for their keys. */
  liveCount: number
}

export function emptySession(sessionId: string): SessionStream {
  return { sessionId, entries: [], live: null, asks: [], liveCount: 0 }
}

/** The text of a response payload's text blocks. */
export function replyText(entry: WireEntry): string {
  const p = entry.payload
  if (typeof p !== 'object' || !Array.isArray(p.content)) return ''
  let out = ''
  for (const b of p.content as unknown[]) {
    if (typeof b === 'object' && b !== null && (b as { type?: unknown }).type === 'text') {
      const t = (b as { text?: unknown }).text
      if (typeof t === 'string') out += t
    }
  }
  return out
}

/** The id to replay after on reconnect: the newest finished entry. */
export function lastEntryId(s: SessionStream): string | undefined {
  return s.entries[s.entries.length - 1]?.id
}

/** Adds entries not already present, keeping the existing objects. */
export function addEntries(s: SessionStream, incoming: readonly WireEntry[]): SessionStream {
  const known = new Set(s.entries.map((e) => e.id))
  const fresh = incoming.filter((e) => {
    if (known.has(e.id)) return false
    known.add(e.id)
    return true
  })
  if (fresh.length === 0) return s
  const finishesReply = s.live !== null && fresh.some((e) => e.direction === 'response')
  return { ...s, entries: [...s.entries, ...fresh], live: finishesReply ? null : s.live }
}

export function reduce(s: SessionStream, f: Frame): SessionStream {
  if (!('sessionId' in f) || f.sessionId !== s.sessionId) return s
  switch (f.type) {
    case 'entry':
      return addEntries(s, [f.entry])
    case 'entry-update': {
      const text = replyText(f.entry)
      const prev = s.live
      if (prev !== null && text.startsWith(prev.text)) {
        if (text === prev.text && f.turnText === prev.turnText) return s
        return { ...s, live: { ...prev, entry: f.entry, text, turnText: f.turnText } }
      }
      const liveCount = s.liveCount + 1
      return { ...s, liveCount, live: { key: `live-${liveCount}`, entry: f.entry, text, turnText: f.turnText } }
    }
    case 'ask':
      return { ...s, asks: [...s.asks.filter((a) => a.id !== f.ask.id), f.ask] }
    case 'ask_resolved':
      return s.asks.some((a) => a.id === f.askId) ? { ...s, asks: s.asks.filter((a) => a.id !== f.askId) } : s
    default:
      return s
  }
}
