/**
 * How many turns ended in each session while it was out of sight, for the
 * number beside its unread dot. Counted from the live stream while this
 * page is open (after a reload only the dot remains); a session's count
 * goes once it is seen.
 */

import { createStore, type Store } from '../store'
import type { LiveConnection } from '../stream/live'
import type { LastSeen } from './lastSeen'

export type UnreadCounts = Store<Readonly<Record<string, number>>> & { follow(): () => void }

export function createUnreadCounts(live: Pick<LiveConnection, 'onFrame'>, seen: LastSeen, isShown: (sessionId: string) => boolean): UnreadCounts {
  const store = createStore<Readonly<Record<string, number>>>({})
  // What each counted session's last-seen mark was when counting began; a new mark ends the count.
  const marks = new Map<string, string | null>()
  return {
    get: store.get,
    subscribe: store.subscribe,
    follow() {
      const offFrames = live.onFrame((f) => {
        if (f.type !== 'activity' || f.activity.kind !== 'turn' || f.activity.state !== 'ended' || isShown(f.sessionId)) return
        const id = f.sessionId
        if (!marks.has(id)) marks.set(id, seen.lastSeen(id))
        store.set({ ...store.get(), [id]: (store.get()[id] ?? 0) + 1 })
      })
      const offSeen = seen.subscribe(() => {
        const gone = [...marks].filter(([id, mark]) => seen.lastSeen(id) !== mark).map(([id]) => id)
        if (gone.length === 0) return
        const next = { ...store.get() }
        for (const id of gone) { marks.delete(id); delete next[id] }
        store.set(next)
      })
      return () => { offFrames(); offSeen() }
    },
  }
}
