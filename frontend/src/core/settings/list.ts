import type { Result } from '../api/client'
import type { Resource } from '../resources/resource'
import { createStore, type Store } from '../store'

export type ItemList<T> = Store<Resource<T[]>> & {
  /** Load again; resolves once the answer is shown (or a newer load took over). */
  reload(): Promise<void>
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
  const change = (fn: (items: T[]) => T[]) => {
    changes++
    const cur = store.get()
    store.set({ ...cur, data: fn(cur.data ?? []) } as Resource<T[]>)
  }
  const reload = () => {
    const mine = ++latestLoad
    const changesAtStart = changes
    const data = store.get().data
    store.set(data === undefined ? { phase: 'loading' } : { phase: 'loading', data })
    return load().then((r) => {
      if (mine !== latestLoad) return
      const now = store.get().data
      if (!r.ok) store.set({ phase: 'failed', error: r.error, data: now })
      else store.set({ phase: 'ready', data: changes === changesAtStart ? r.value : (now ?? r.value) })
    })
  }
  void reload()
  return {
    get: store.get,
    subscribe: store.subscribe,
    reload,
    put: (item) => change((items) => {
      const id = idOf(item)
      return items.some((i) => idOf(i) === id) ? items.map((i) => (idOf(i) === id ? item : i)) : [...items, item]
    }),
    remove: (id) => change((items) => items.filter((i) => idOf(i) !== id)),
  }
}
