/**
 * Which sessions have something this browser hasn't shown, for the dots in
 * the session list.
 *
 *   const unread = createUnread(ports.sharedStore, lastSeenFor(ports.sharedStore), live, isShown)
 *   unread.follow()        listen to the stream; returns the function that stops
 *   unread.isUnread(id)
 *   unread.subscribe(fn)   told when the answer may have changed
 *
 * The session lists carry no entry ids (nor a time that moves when entries
 * are added), so the newest entry can't be compared with the last-seen
 * record directly. Instead, when the stream says a turn of a session ended
 * while it wasn't shown, the last-seen entry at that moment is noted
 * beside it, in the shared store. The session is unread while its
 * last-seen entry is still that one: once the transcript is shown at the
 * end again, the record moves on and the dot goes. A turn that ends while
 * no tab of this browser is open is not noticed.
 */

import type { KeyValuePort } from '../ports'
import { createStore, type Store } from '../store'
import type { LiveConnection } from '../stream/live'
import type { LastSeen } from './lastSeen'

const keyOf = (sessionId: string) => `seal.changedSince.${sessionId}`

export type Unread = Store<number> & { isUnread(sessionId: string): boolean; follow(): () => void }

export function createUnread(storage: KeyValuePort, seen: LastSeen, live: LiveConnection, isShown: (sessionId: string) => boolean): Unread {
  const version = createStore(0)
  const bump = () => version.set(version.get() + 1)
  return {
    get: version.get,
    subscribe(fn) {
      const offOwn = version.subscribe(fn)
      const offSeen = seen.subscribe(fn)
      return () => { offOwn(); offSeen() }
    },
    isUnread(id) {
      const noted = storage.get(keyOf(id))
      return noted !== null && noted === (seen.lastSeen(id) ?? '')
    },
    follow: () => live.onFrame((f) => {
      if (f.type !== 'activity' || f.activity.kind !== 'turn' || f.activity.state !== 'ended' || isShown(f.sessionId)) return
      try { storage.set(keyOf(f.sessionId), seen.lastSeen(f.sessionId) ?? '') } catch { return }
      bump()
    }),
  }
}
