import type { Result } from '../api/client'
import { createStore, type Store } from '../store'
import { problemOf } from './problem'

export type DownloadState =
  | { phase: 'idle' }
  | { phase: 'pending'; path: string }
  /** `truncated`: the gateway sent only the first part of a file over its limit. */
  | { phase: 'done'; path: string; truncated: boolean }
  | { phase: 'failed'; path: string; message: string }

/**
 * Saving one file at a time through a request. A second start while one is
 * running does nothing; only a confirmed save reads as done.
 */
export function createDownload(save: (path: string) => Promise<Result<{ truncated: boolean }>>): Store<DownloadState> & {
  start(path: string): Promise<void>
  reset(): void
} {
  const store = createStore<DownloadState>({ phase: 'idle' })
  return {
    get: store.get,
    subscribe: store.subscribe,
    reset: () => { if (store.get().phase !== 'pending') store.set({ phase: 'idle' }) },
    async start(path) {
      if (store.get().phase === 'pending') return
      store.set({ phase: 'pending', path })
      const r = await save(path)
      store.set(r.ok ? { phase: 'done', path, truncated: r.value.truncated } : { phase: 'failed', path, message: problemOf(r.error).text })
    },
  }
}
