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

/**
 * Whether missed updates are being loaded: `loading` after the server said
 * the stream left something out (or restarted), `failed` when that load
 * failed. `none` otherwise.
 */
export type GapState = 'none' | 'loading' | 'failed'

/** A line Seal said in the session that is not stored; `after` is the newest entry held when it came. */
export type Notice = { id: string; text: string; after: string | null }

export type SessionStream = {
  sessionId: string
  /** Finished entries, oldest first. An entry never changes once added. */
  entries: readonly WireEntry[]
  live: LiveReply | null
  asks: readonly Ask[]
  /** Lines Seal said that are not stored; they last while the page holds the session. */
  notices: readonly Notice[]
  /** Counts live replies so far, for their keys. */
  liveCount: number
  /** Finished response entry id to the key of the live reply it took the place of. */
  replaced: ReadonlyMap<string, string>
  gap: GapState
}

export function emptySession(sessionId: string): SessionStream {
  return { sessionId, entries: [], live: null, asks: [], notices: [], liveCount: 0, replaced: new Map(), gap: 'none' }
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

/** An entry's place in its transcript, when its id is one; null for a saved id. */
function position(id: string): number | null {
  return /^\d+$/.test(id) ? Number(id) : null
}

/**
 * Whether `held` comes after `e` in the transcript: by their ids when both
 * are positions, else by the conversation length after each (a turn's
 * failure has a saved id, but its place in the conversation). False when
 * neither says.
 */
function comesAfter(held: WireEntry, e: WireEntry): boolean {
  const a = position(held.id)
  const b = position(e.id)
  if (a !== null && b !== null) return a > b
  return held.convLen !== null && e.convLen !== null && held.convLen > e.convLen
}

/**
 * Puts `e` after the last entry that doesn't come after it: an entry that
 * can't be placed against the one before it keeps the order it arrived in.
 */
function insertInOrder(entries: WireEntry[], e: WireEntry): void {
  let i = entries.length
  while (i > 0 && comesAfter(entries[i - 1]!, e)) i--
  entries.splice(i, 0, e)
}

/**
 * Adds entries not already present, keeping the existing objects. `incoming`
 * is in the transcript's order: a new entry goes just before the first entry
 * after it in `incoming` that is already held, so an entry whose id is not a
 * position (a turn's failure) that arrived first still ends up after the
 * entries before it. Otherwise it goes in id order. A new response entry
 * ends the live reply only when it is the newest entry: older history
 * merged in never clears it.
 */
export function addEntries(s: SessionStream, incoming: readonly WireEntry[]): SessionStream {
  const held = new Set(s.entries.map((e) => e.id))
  const known = new Set(held)
  const fresh = incoming.filter((e) => {
    if (known.has(e.id)) return false
    known.add(e.id)
    return true
  })
  if (fresh.length === 0) return s
  // For each incoming entry, the first entry after it that is already held.
  const before = new Map<WireEntry, string>()
  let next: string | undefined
  for (let i = incoming.length - 1; i >= 0; i--) {
    const e = incoming[i]!
    if (next !== undefined) before.set(e, next)
    if (held.has(e.id)) next = e.id
  }
  const entries = [...s.entries]
  for (const e of fresh) {
    const anchor = before.get(e)
    const at = anchor === undefined ? -1 : entries.findIndex((h) => h.id === anchor)
    if (at >= 0) entries.splice(at, 0, e)
    else insertInOrder(entries, e)
  }
  const newest = entries[entries.length - 1]!
  const finishesReply = s.live !== null && newest.direction === 'response' && fresh.includes(newest)
  if (!finishesReply || s.live === null) return { ...s, entries }
  return { ...s, entries, live: null, replaced: new Map(s.replaced).set(newest.id, s.live.key) }
}

export function reduce(s: SessionStream, f: Frame): SessionStream {
  if (!('sessionId' in f) || f.sessionId !== s.sessionId) return s
  switch (f.type) {
    case 'entry':
      return addEntries(s, [f.entry])
    case 'entry-update': {
      const text = replyText(f.entry)
      const prev = s.live
      // A cleared frame (`text === ''`) is the same reply starting again — a
      // retried model call drops the text the failed attempt streamed — so it
      // keeps the reply's key; the next frame's text grows from nothing.
      if (prev !== null && (text.startsWith(prev.text) || text === '')) {
        if (text === prev.text && f.turnText === prev.turnText) return s
        return { ...s, live: { ...prev, entry: f.entry, text, turnText: f.turnText } }
      }
      const liveCount = s.liveCount + 1
      return { ...s, liveCount, live: { key: `live-${liveCount}`, entry: f.entry, text, turnText: f.turnText } }
    }
    case 'notice':
      if (s.notices.some((n) => n.id === f.id)) return s
      return { ...s, notices: [...s.notices, { id: f.id, text: f.text, after: s.entries[s.entries.length - 1]?.id ?? null }] }
    case 'ask':
      return { ...s, asks: [...s.asks.filter((a) => a.id !== f.ask.id), f.ask] }
    case 'activity': {
      // A turn that ended, however it ended, writes nothing more to its reply.
      const a = f.activity
      const ended = (a.kind === 'turn' && a.state === 'ended') || a.kind === 'turn-error'
      return ended && s.live !== null ? { ...s, live: null } : s
    }
    case 'ask_resolved':
      return s.asks.some((a) => a.id === f.askId) ? { ...s, asks: s.asks.filter((a) => a.id !== f.askId) } : s
    default:
      return s
  }
}
