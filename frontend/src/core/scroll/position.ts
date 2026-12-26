/**
 * Where the reader was in a session, kept in this tab so switching
 * sessions, Back and Forward, and a reload return to the same place: the
 * row at the top of the view and how far into it, or the end when they
 * were following it.
 */

import type { KeyValuePort } from '../ports'

export type ReadingPlace = { at: 'end' } | { at: 'row'; key: string; offset: number }

export type PlaceKeeper = {
  load(): ReadingPlace | null
  save(place: ReadingPlace): void
}

const keyOf = (sessionId: string) => `seal.reading.${sessionId}`

function decode(text: string | null): ReadingPlace | null {
  if (text === null) return null
  try {
    const v = JSON.parse(text) as { at?: unknown; key?: unknown; offset?: unknown }
    if (v.at === 'end') return { at: 'end' }
    if (v.at === 'row' && typeof v.key === 'string' && typeof v.offset === 'number' && Number.isFinite(v.offset)) {
      return { at: 'row', key: v.key, offset: v.offset }
    }
  } catch {
    // A damaged record is no record.
  }
  return null
}

export function readingPlace(store: KeyValuePort, sessionId: string): PlaceKeeper {
  let last: string | null = null
  return {
    load: () => decode(store.get(keyOf(sessionId))),
    save(place) {
      const text = JSON.stringify(place)
      if (text === last) return
      try {
        store.set(keyOf(sessionId), text)
        last = text
      } catch {
        // Full or blocked storage: the place is simply not remembered.
      }
    },
  }
}
