import type { KeyValuePort } from '../ports'

/**
 * "Since you last looked in this browser": the newest failure time this
 * browser has shown, kept in storage every tab shares. Only the server's
 * times are kept, never this computer's clock, and the time only moves
 * forward. Nothing is saved on the server.
 */
const KEY = 'seal.problems.lastLooked'

/** The saved time, or null when there is none (first visit, cleared or unavailable storage). */
export function readLastLooked(store: KeyValuePort): string | null {
  let v: string | null
  try { v = store.get(KEY) } catch { return null }
  return v !== null && !Number.isNaN(Date.parse(v)) ? v : null
}

/** Saves `at` unless a later time is already saved. Storage that refuses changes nothing. */
export function saveLastLooked(store: KeyValuePort, at: string): void {
  const next = Date.parse(at)
  if (Number.isNaN(next)) return
  const saved = readLastLooked(store)
  if (saved !== null && Date.parse(saved) >= next) return
  try { store.set(KEY, at) } catch { /* not saved; the next visit can't tell what's new */ }
}

/** The newest `lastAt` among the items, as the server wrote it. */
export function newestLastAt(items: readonly { lastAt: string }[]): string | null {
  let best: string | null = null
  for (const i of items) {
    const t = Date.parse(i.lastAt)
    if (!Number.isNaN(t) && (best === null || t > Date.parse(best))) best = i.lastAt
  }
  return best
}
