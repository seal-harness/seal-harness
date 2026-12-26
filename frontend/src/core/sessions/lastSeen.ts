/**
 * The newest entry this browser has shown of each session at the end of
 * its transcript, kept across tabs and restarts. The transcript marks it;
 * the session list can subscribe to tell what is unread.
 *
 *   const seen = lastSeenFor(ports.sharedStore)
 *   seen.markSeen(sessionId, entryId)
 *   seen.lastSeen(sessionId)      entry id, or null when never seen
 *   seen.subscribe(fn); seen.get()  a new object after every change
 *
 * Changes made in other tabs are read on the next lastSeen() call, but not
 * announced to subscribers.
 */

import type { KeyValuePort } from '../ports'
import { createStore, type Store } from '../store'

export type LastSeen = Store<Readonly<Record<string, string>>> & {
  markSeen(sessionId: string, entryId: string): void
  lastSeen(sessionId: string): string | null
}

const keyOf = (sessionId: string) => `seal.lastSeen.${sessionId}`

export function createLastSeen(storage: KeyValuePort): LastSeen {
  const store = createStore<Readonly<Record<string, string>>>({})
  const lastSeen = (sessionId: string) => storage.get(keyOf(sessionId)) ?? store.get()[sessionId] ?? null
  return {
    get: store.get,
    subscribe: store.subscribe,
    lastSeen,
    markSeen(sessionId, entryId) {
      if (store.get()[sessionId] === entryId && storage.get(keyOf(sessionId)) === entryId) return
      try {
        storage.set(keyOf(sessionId), entryId)
      } catch {
        // Kept for this page only when storage refuses it.
      }
      store.set({ ...store.get(), [sessionId]: entryId })
    },
  }
}

const shared = new WeakMap<KeyValuePort, LastSeen>()

/** The one record for this storage, so the transcript and the list share it. */
export function lastSeenFor(storage: KeyValuePort): LastSeen {
  let s = shared.get(storage)
  if (!s) {
    s = createLastSeen(storage)
    shared.set(storage, s)
  }
  return s
}
