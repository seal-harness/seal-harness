/**
 * The sessions opened recently, kept in memory so switching back to one
 * shows it at once and then catches up from the live stream.
 *
 *   const cache = createSessionCache((id, isOpen) => openTranscript(ports, id, live, isOpen), { budgetBytes })
 *   const t = cache.open(id)   the same transcript as last time, if still held; it takes the live focus
 *   cache.openId()             the session shown now
 *
 * Exactly one session is open at a time, and only it holds the live focus:
 * a session opened earlier never takes it back by itself. Sessions held
 * past the byte budget are dropped, least recently opened first; the open
 * one is never dropped, however large it is.
 */

import type { WireEntry } from '../wire/entry'

export interface CachedSession {
  /** Shown again: take the live focus back, and catch up. */
  activate(): void
  /** The finished entries it holds, to measure it. */
  entries(): readonly WireEntry[]
}

/** About 16 MB of entries. */
export const DEFAULT_BUDGET_BYTES = 16_000_000

const sizes = new WeakMap<WireEntry, number>()

/** Roughly the bytes an entry takes in memory: its text twice over (two bytes a character). */
export function entryBytes(e: WireEntry): number {
  let n = sizes.get(e)
  if (n === undefined) {
    n = JSON.stringify(e).length * 2
    sizes.set(e, n)
  }
  return n
}

export function sessionBytes(s: CachedSession): number {
  let n = 0
  for (const e of s.entries()) n += entryBytes(e)
  return n
}

export function createSessionCache<T extends CachedSession>(
  make: (sessionId: string, isOpen: () => boolean) => T,
  { budgetBytes = DEFAULT_BUDGET_BYTES, sizeOf = sessionBytes }: { budgetBytes?: number; sizeOf?: (s: T) => number } = {},
): { open(sessionId: string): T; openId(): string | undefined; held(): string[] } {
  // Least recently opened first; a Map keeps insertion order.
  const held = new Map<string, T>()
  let current: string | undefined

  const trim = () => {
    let total = 0
    const measured = [...held].map(([id, s]) => {
      const n = sizeOf(s)
      total += n
      return [id, n] as const
    })
    for (const [id, n] of measured) {
      if (total <= budgetBytes) break
      if (id === current) continue
      held.delete(id)
      total -= n
    }
  }

  return {
    open(sessionId) {
      const known = held.get(sessionId)
      current = sessionId
      let s: T
      if (known) {
        held.delete(sessionId)
        held.set(sessionId, known)
        known.activate()
        s = known
      } else {
        s = make(sessionId, () => current === sessionId)
        held.set(sessionId, s)
      }
      trim()
      return s
    },
    openId: () => current,
    held: () => [...held.keys()],
  }
}
