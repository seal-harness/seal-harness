import { isSettingsUnreadable, isVaultLocked, type ApiError, type Result } from '../api/client'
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

/**
 * What a person can do after a refused or failed action: change what the
 * message points at, try again, reopen the vault, or fix the settings file.
 * Null when the action didn't fail.
 */
export type NextStep = 'change' | 'again' | 'reopen-vault' | 'fix-settings-file'

export function nextStep(s: ActionState): NextStep | null {
  if (s.phase !== 'refused' && s.phase !== 'failed') return null
  if (isSettingsUnreadable(s.error)) return 'fix-settings-file'
  if (isVaultLocked(s.error)) return 'reopen-vault'
  return s.phase === 'refused' ? 'change' : 'again'
}
