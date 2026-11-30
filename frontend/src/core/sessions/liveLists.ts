import type { Result } from '../api/client'
import type { Resource } from '../resources/resource'
import { createStore, type Store } from '../store'
import type { LiveConnection } from '../stream/live'
import { lists as decodeLists, type Lists } from '../wire/session'

/**
 * The session lists, kept current by the gateway: `lists` frames replace
 * them, a `needs-you` update moves its session in or out of that group, and
 * a session being created, or a turn starting to run or ending, leads to
 * one reload (titles change then), as does a change to the Problems list (failed sessions). A reconnect also reloads once, as frames may have been missed.
 * Reloads asked for while one is running become a single later one.
 */
export function createLiveLists(load: () => Promise<Result<Lists>>, live: LiveConnection): Store<Resource<Lists>> & {
  follow(): () => void
} {
  const store = createStore<Resource<Lists>>({ phase: 'loading' })
  let latest = 0
  let running = false
  let again = false
  const reload = () => {
    if (running) { again = true; return }
    running = true
    const mine = ++latest
    void load().then((r) => {
      running = false
      if (mine === latest) {
        const data = store.get().data
        store.set(r.ok ? { phase: 'ready', data: r.value } : { phase: 'failed', error: r.error, data })
      }
      if (again) { again = false; reload() }
    })
  }
  const setNeedsYou = (id: string, waiting: boolean) => {
    const data = store.get().data
    if (!data || data.needsYouSessionIds.includes(id) === waiting) return
    const ids = waiting ? [...data.needsYouSessionIds, id] : data.needsYouSessionIds.filter((x) => x !== id)
    store.set({ phase: 'ready', data: { ...data, needsYouSessionIds: ids } })
  }
  reload()
  return {
    get: store.get,
    subscribe: store.subscribe,
    follow() {
      const offFrames = live.onFrame((f) => {
        if (f.type === 'activity') {
          const a = f.activity
          if (a.kind === 'needs-you') {
            // Shown at once; the reload makes sure a load already running can't undo it.
            setNeedsYou(f.sessionId, a.questions + a.approvals > 0)
            if (running) reload()
          }
          else if (a.kind === 'session-created' || (a.kind === 'turn' && (a.state === 'running' || a.state === 'ended'))) reload()
          return
        }
        // A failure was saved: which sessions are marked failed may have changed.
        if (f.type === 'problems') { reload(); return }
        if (f.type !== 'lists') return
        try {
          const data = decodeLists(f)
          latest++
          store.set({ phase: 'ready', data })
        } catch { /* a damaged frame changes nothing */ }
      })
      let wasLive = live.state.get().s === 'live'
      const offState = live.state.subscribe(() => {
        const isLive = live.state.get().s === 'live'
        if (isLive && !wasLive) reload()
        wasLive = isLive
      })
      return () => { offFrames(); offState() }
    },
  }
}
