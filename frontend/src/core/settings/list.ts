import type { Result } from '../api/client'
import type { Resource } from '../resources/resource'
import { createStore, type Store } from '../store'

export type ItemList<T> = Store<Resource<T[]>> & {
  /** Load again; resolves once the answer is shown (or a newer load took over). */
  reload(): Promise<void>
  /**
   * Load again because something changed elsewhere. Calls in the same turn
   * share one load; calls while a load runs cause exactly one more after it,
   * so no change is missed.
   */
  refresh(): void
  /** Replace the item with the same id, or add it at the end. */
  put(item: T): void
  remove(id: string): void
}

/**
 * A settings list loaded from the gateway. A load that started before a
 * local change (a save or delete the gateway confirmed) never undoes it,
 * and a failed load keeps the items it had.
 */
export function createItemList<T>(load: () => Promise<Result<T[]>>, idOf: (item: T) => string): ItemList<T> {
  const store = createStore<Resource<T[]>>({ phase: 'loading' })
  let latestLoad = 0
  let changes = 0
  let busy = false
  let queued = false
  let again = false
  const change = (fn: (items: T[]) => T[]) => {
    changes++
    const cur = store.get()
    store.set({ ...cur, data: fn(cur.data ?? []) } as Resource<T[]>)
  }
  const reload = () => {
    const mine = ++latestLoad
    const changesAtStart = changes
    const data = store.get().data
    busy = true
    store.set(data === undefined ? { phase: 'loading' } : { phase: 'loading', data })
    return load().then((r) => {
      if (mine !== latestLoad) return
      busy = false
      const now = store.get().data
      if (!r.ok) store.set({ phase: 'failed', error: r.error, data: now })
      else store.set({ phase: 'ready', data: changes === changesAtStart ? r.value : (now ?? r.value) })
      if (again) { again = false; void reload() }
    })
  }
  const refresh = () => {
    if (busy) { again = true; return }
    if (queued) return
    queued = true
    void Promise.resolve().then(() => {
      queued = false
      if (busy) again = true
      else void reload()
    })
  }
  void reload()
  return {
    get: store.get,
    subscribe: store.subscribe,
    reload,
    refresh,
    put: (item) => change((items) => {
      const id = idOf(item)
      return items.some((i) => idOf(i) === id) ? items.map((i) => (idOf(i) === id ? item : i)) : [...items, item]
    }),
    remove: (id) => change((items) => items.filter((i) => idOf(i) !== id)),
  }
}
