import type { Result, ApiError } from '../api/client'
import { createStore, type Store } from '../store'

export type Resource<T> =
  | { phase: 'loading'; data?: T }
  | { phase: 'ready'; data: T }
  | { phase: 'failed'; error: ApiError; data?: T }

/**
 * Data loaded from the gateway. A reply to an older load never replaces a
 * newer one, and a failed load keeps the data it had.
 */
export function createResource<T>(load: () => Promise<Result<T>>): Store<Resource<T>> & { reload(): void } {
  const store = createStore<Resource<T>>({ phase: 'loading' })
  let latest = 0
  const reload = () => {
    const mine = ++latest
    const data = store.get().data
    store.set(data === undefined ? { phase: 'loading' } : { phase: 'loading', data })
    void load().then((r) => {
      if (mine !== latest) return
      store.set(r.ok ? { phase: 'ready', data: r.value } : { phase: 'failed', error: r.error, data })
    })
  }
  reload()
  return { get: store.get, subscribe: store.subscribe, reload }
}
