import { request, type ApiError, type Result } from '../api/client'
import { setArchived } from '../api/sessions'
import { arr, nullable, num, obj, str } from '../decode'
import type { Ports } from '../ports'
import { createStore, type Store } from '../store'

export type ArchiveState =
  | { phase: 'idle' }
  | { phase: 'pending' | 'done'; to: boolean }
  | { phase: 'refused' | 'failed' | 'unknown'; to: boolean; error: ApiError }

/**
 * Archiving or restoring one session. Once Seal took the change, the page
 * shows it until the session list catches up; before that, and after a
 * refusal or a lost answer, it shows what the list says.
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

const tabs = arr(obj({ index: num, session_id: nullable(str) }))

/**
 * Archive or restore a session. A session with an open tab stays in the
 * list whatever its flag says, so archiving also closes the session's tab,
 * looked up by the session's id just before.
 */
export async function putArchived(ports: Ports, sessionId: string, archived: boolean): Promise<Result<unknown>> {
  const r = await setArchived(ports, sessionId, archived)
  if (!r.ok || !archived) return r
  const open = await request(ports, { method: 'GET', path: '/api/tabs' }, tabs)
  if (!open.ok) return open
  const tab = open.value.find((t) => t.session_id === sessionId)
  if (!tab) return r
  return request(ports, { method: 'POST', path: `/api/tabs/${tab.index}/close` }, (v) => v)
}
