/**
 * Which sessions have something this browser hasn't shown, for the dots in
 * the session list.
 *
 *   const unread = createUnread(ports.sharedStore, ports.clock.now, lastSeenFor(ports.sharedStore), isShown)
 *   unread.isUnread(session)
 *   unread.subscribe(fn)   told when the answer may have changed
 *
 * The session list says each session's newest entry (a request, a reply or
 * a turn failure; tool steps are not counted). A session is unread while
 * that entry is newer than the last-seen record: the newest entry this
 * browser showed at the end of the transcript. So a turn that ends while no
 * tab is open is noticed too. Entries named by their position compare by
 * it; an entry with another kind of id (a turn failure) is news unless it is
 * the one seen.
 *
 * A session this browser never showed is unread only for entries newer than
 * the moment this browser started keeping the record, so the sessions from
 * before don't all show a dot at once.
 */

import type { KeyValuePort } from '../ports'
import type { Store } from '../store'
import type { SessionInfo } from '../wire/session'
import type { LastSeen } from './lastSeen'

const SINCE_KEY = 'seal.lastSeen.since'

export type Unread = Pick<Store<unknown>, 'get' | 'subscribe'> & { isUnread(session: SessionInfo): boolean }

const position = (id: string): number | null => (/^\d+$/.test(id) ? Number(id) : null)

/** When this browser started keeping the record: stored the first time, then read back. */
function keptSince(storage: KeyValuePort, now: () => number): number {
  const stored = Number(storage.get(SINCE_KEY) ?? NaN)
  if (Number.isFinite(stored)) return stored
  const t = now()
  try { storage.set(SINCE_KEY, String(t)) } catch { /* kept for this page only */ }
  return t
}

export function createUnread(storage: KeyValuePort, now: () => number, seen: LastSeen, isShown: (sessionId: string) => boolean): Unread {
  const since = keptSince(storage, now)
  return {
    get: seen.get,
    subscribe: seen.subscribe,
    isUnread(s) {
      const newest = s.lastEntryId
      if (newest === null || isShown(s.id)) return false
      const mark = seen.lastSeen(s.id)
      if (mark === newest) return false
      if (mark === null) return s.lastEntryAt !== null && Date.parse(s.lastEntryAt) > since
      const [a, b] = [position(newest), position(mark)]
      return a === null || b === null || a > b
    },
  }
}
