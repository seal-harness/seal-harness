import type { ApiError, Result } from '../api/client'
import { createStore, type Store } from '../store'

export type ArchiveState =
  | { phase: 'idle' }
  | { phase: 'pending' | 'done'; to: boolean }
  | { phase: 'refused' | 'failed' | 'unknown'; to: boolean; error: ApiError }

/**
 * Archiving or restoring one session. Once Seal took the change, the page
 * shows it until the session list catches up; before that, and after a
 * refusal or a lost answer, it shows what the list says. Seal closes an
 * archived session's tab itself, so `put` is the one request.
 */
export function createArchive(put: (archived: boolean) => Promise<Result<unknown>>): Store<ArchiveState> & {
  set(archived: boolean): Promise<ArchiveState>
  /** Tell it what the session list says now. */
  listed(archived: boolean): void
  shown(listed: boolean): boolean
} {
  const store = createStore<ArchiveState>({ phase: 'idle' })
  return {
    get: store.get,
    subscribe: store.subscribe,
    async set(to) {
      if (store.get().phase === 'pending') return store.get()
      store.set({ phase: 'pending', to })
      const r = await put(to)
      const next: ArchiveState = r.ok ? { phase: 'done', to }
        : r.error.kind === 'unknown' ? { phase: 'unknown', to, error: r.error }
        : r.error.kind === 'failed' ? { phase: 'failed', to, error: r.error }
        : { phase: 'refused', to, error: r.error }
      store.set(next)
      return next
    },
    listed(archived) {
      const s = store.get()
      if (s.phase === 'done' && s.to === archived) store.set({ phase: 'idle' })
    },
    shown(listed) {
      const s = store.get()
      return s.phase === 'done' ? s.to : listed
    },
  }
}
