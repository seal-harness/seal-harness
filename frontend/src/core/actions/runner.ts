import type { ApiError, Result } from '../api/client'
import { createStore, type Store } from '../store'

export type ActionState =
  | { phase: 'idle' }
  | { phase: 'pending' }
  | { phase: 'done' }
  | { phase: 'refused' | 'failed'; error: ApiError }
  | { phase: 'unknown'; error: ApiError }

/**
 * One user action, run at most once at a time. A second start while the
 * first is pending does nothing. A request with no answer ends as
 * `unknown`, never as failed or done, because it may have happened.
 */
export function createAction<A>(run: (arg: A) => Promise<Result<unknown>>): Store<ActionState> & {
  start(arg: A): Promise<ActionState>
  reset(): void
} {
  const store = createStore<ActionState>({ phase: 'idle' })
  return {
    get: store.get,
    subscribe: store.subscribe,
    reset: () => store.set({ phase: 'idle' }),
    async start(arg) {
      if (store.get().phase === 'pending') return store.get()
      store.set({ phase: 'pending' })
      const r = await run(arg)
      const next: ActionState = r.ok ? { phase: 'done' }
        : r.error.kind === 'refused' || r.error.kind === 'signed-out' ? { phase: 'refused', error: r.error }
        : r.error.kind === 'unknown' ? { phase: 'unknown', error: r.error }
        : { phase: 'failed', error: r.error }
      store.set(next)
      return next
    },
  }
}
