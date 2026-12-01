import type { ApiError, Result } from '../api/client'
import { createStore, type Store } from '../store'

/** What a person chose for the new session; a field left out uses Seal's default. */
export type StartChoice = { agent?: string; provider?: string; model?: string; machine?: string }

/** The choice with the machine to run on; none leaves it to Seal's default machine. */
export function onMachine(choice: StartChoice, machine: string | null): StartChoice {
  return machine === null ? choice : { ...choice, machine }
}

export type StartApi = {
  create(choice: StartChoice): Promise<Result<{ session_id: string }>>
  send(sessionId: string, message: string): Promise<Result<unknown>>
}

/**
 * Where starting a session stands:
 * - `refused`: Seal said no; no session was made.
 * - `unsure`: no clear answer to the create; a session may exist.
 * - `not-prepared`: the session exists, but setting it up (e.g. cloning its
 *   repository) failed, so the first message wasn't sent.
 * - `not-sent`: the session exists, but Seal didn't take the first message.
 * - `send-unsure`: the session exists; the first message may or may not have arrived.
 */
export type StartState =
  | { phase: 'idle' }
  | { phase: 'creating' }
  | { phase: 'preparing'; sessionId: string }
  | { phase: 'sending'; sessionId: string }
  | { phase: 'started'; sessionId: string }
  | { phase: 'refused'; error: ApiError }
  | { phase: 'unsure'; error: ApiError }
  | { phase: 'not-prepared'; sessionId: string; error: ApiError }
  | { phase: 'not-sent'; sessionId: string; error: ApiError }
  | { phase: 'send-unsure'; sessionId: string }

/** Sets a created session up before its first message, e.g. clones its repository. */
export type Prepare = (sessionId: string) => Promise<Result<unknown>>

/**
 * Start a session with its first message: create it, set it up when
 * there's something to set up, then send the message to it. A failed setup
 * leaves the message unsent until the person sends it anyway. One start runs at a time, and once a session may exist
 * nothing creates another one by itself: after an unclear answer only an
 * explicit `anyway` does, and a message that wasn't taken is sent again
 * to the same session.
 */
export function createStart(api: StartApi): Store<StartState> & {
  start(message: string, choice: StartChoice, opts?: { anyway?: boolean; prepare?: Prepare }): Promise<StartState>
  sendAgain(message: string): Promise<StartState>
  /** Send the first message to a session whose setup failed. */
  sendAnyway(message: string): Promise<StartState>
  /** Forget a refusal, e.g. once the text changes. Does nothing while a session may exist. */
  reset(): void
} {
  const store = createStore<StartState>({ phase: 'idle' })
  const settle = (next: StartState) => { store.set(next); return next }

  const send = async (sessionId: string, message: string): Promise<StartState> => {
    store.set({ phase: 'sending', sessionId })
    const r = await api.send(sessionId, message)
    if (r.ok) return settle({ phase: 'started', sessionId })
    if (r.error.kind === 'unknown') return settle({ phase: 'send-unsure', sessionId })
    return settle({ phase: 'not-sent', sessionId, error: r.error })
  }

  return {
    get: store.get,
    subscribe: store.subscribe,
    async start(message, choice, opts = {}) {
      const now = store.get()
      const free = now.phase === 'idle' || now.phase === 'refused' || (now.phase === 'unsure' && opts.anyway === true)
      if (!free) return now
      store.set({ phase: 'creating' })
      const r = await api.create(choice)
      if (!r.ok) {
        // Only a plain "no" proves nothing was made; anything else may have made a session.
        const no = r.error.kind === 'refused' || r.error.kind === 'signed-out'
        return settle(no ? { phase: 'refused', error: r.error } : { phase: 'unsure', error: r.error })
      }
      const sessionId = r.value.session_id
      if (opts.prepare) {
        store.set({ phase: 'preparing', sessionId })
        const p = await opts.prepare(sessionId)
        if (!p.ok) return settle({ phase: 'not-prepared', sessionId, error: p.error })
      }
      return send(sessionId, message)
    },
    async sendAgain(message) {
      const now = store.get()
      if (now.phase !== 'not-sent') return now
      return send(now.sessionId, message)
    },
    async sendAnyway(message) {
      const now = store.get()
      if (now.phase !== 'not-prepared') return now
      return send(now.sessionId, message)
    },
    reset() {
      if (store.get().phase === 'refused') store.set({ phase: 'idle' })
    },
  }
}
