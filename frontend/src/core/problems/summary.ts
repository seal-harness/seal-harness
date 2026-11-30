import { getProblems } from '../api/problems'
import type { Ports } from '../ports'
import { createStore, type Store } from '../store'
import type { LiveConnection } from '../stream/live'

/**
 * The Problems menu item and its count.
 * - `offered`: the server listed `problems` when the stream opened.
 * - `count`: the server's unresolved number, never counted here; null until read.
 * - `current`: false while disconnected, and after a reconnect until the count is read again.
 */
export type ProblemsSummary = { offered: boolean; count: number | null; version: number | null; current: boolean }

/**
 * Reads the count once each time the stream opens (frames may have been
 * missed), then follows `problems` frames. Nothing is asked on a timer.
 * An answer older than what a frame already said is dropped.
 */
export function createProblemsSummary(ports: Ports, live: LiveConnection): Store<ProblemsSummary> & {
  follow(): () => void
} {
  const store = createStore<ProblemsSummary>({ offered: false, count: null, version: null, current: false })
  let latest = 0
  const newer = (version: number) => {
    const known = store.get().version
    return known === null || version >= known
  }
  const read = () => {
    const mine = ++latest
    void getProblems(ports, { state: 'unresolved', limit: 0 }).then((r) => {
      if (mine !== latest || !r.ok || !store.get().offered) return
      if (!newer(r.value.version)) {
        store.update((p) => ({ ...p, current: live.state.get().s === 'live' }))
        return
      }
      store.update((p) => ({ ...p, count: r.value.counts.unresolved, version: r.value.version, current: live.state.get().s === 'live' }))
    })
  }
  return {
    get: store.get,
    subscribe: store.subscribe,
    follow() {
      const offFrames = live.onFrame((f) => {
        if (f.type === 'hello') {
          const offered = f.features?.includes('problems') ?? false
          store.update((p) => ({ ...p, offered, current: false }))
          if (offered) read()
        } else if (f.type === 'problems' && store.get().offered && newer(f.version)) {
          store.update((p) => ({ ...p, count: f.counts.unresolved, version: f.version, current: live.state.get().s === 'live' }))
        }
      })
      const offState = live.state.subscribe(() => {
        if (live.state.get().s !== 'live' && store.get().current) store.update((p) => ({ ...p, current: false }))
      })
      return () => { offFrames(); offState() }
    },
  }
}
