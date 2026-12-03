import { request } from '../api/client'
import { nullable, obj, str } from '../decode'
import type { Ports } from '../ports'
import { createStore, type Store } from '../store'
import type { LiveConnection } from '../stream/live'

/** What a session is doing, as the page head shows it. */
export type SessionState =
  | { s: 'idle' }
  | { s: 'working'; turnId: string }
  | { s: 'stopping'; turnId: string | null }
  | { s: 'failed' }

/** `since`: when the running turn started, as the gateway said; null when unknown or idle. */
export type SessionStatus = { state: SessionState; waiting: number; since: string | null }

const snapshot = obj({
  turn: nullable(obj({ turnId: str, state: str, startedAt: nullable(str) })),
  questions: (v: unknown) => (Array.isArray(v) ? v.length : 0),
})

function fromTurn(turnId: string, state: string): SessionState {
  if (state === 'stopping') return { s: 'stopping', turnId }
  return { s: 'working', turnId }
}

/**
 * A session's state: one request to the gateway's state route when it is
 * opened, and again each time the live connection catches up on missed
 * updates (a turn may have ended or failed meanwhile), then the `turn` and
 * `needs-you` frames. "Stopped" or "failed"
 * is only shown once the gateway says the turn ended. Turn frames carry no
 * start time, so a turn that starts later is looked up once on the state route.
 */
export function createSessionStatus(ports: Ports, live: LiveConnection, sessionId: string): Store<SessionStatus> & {
  stopRequested(turnId: string | null): void
  /** Follow the session's frames; returns the function that stops following. */
  follow(): () => void
} {
  const store = createStore<SessionStatus>({ state: { s: 'idle' }, waiting: 0, since: null })
  // Counts turn frames, so a state read that a frame overtook isn't applied.
  let heard = 0
  const path = `/api/sessions/${encodeURIComponent(sessionId)}/state`
  const asked = new Set<string>()
  /** The turn `since` belongs to. */
  let sinceTurn: string | null = null
  const turnOf = (s: SessionState) => (s.s === 'working' || s.s === 'stopping' ? s.turnId : null)
  const learnStart = (turnId: string) => {
    if (asked.has(turnId)) return
    asked.add(turnId)
    void request(ports, { method: 'GET', path }, snapshot).then((r) => {
      const t = r.ok ? r.value.turn : null
      if (!t || t.turnId !== turnId || !t.startedAt) return
      const at = t.startedAt
      if (turnOf(store.get().state) !== turnId) return
      sinceTurn = turnId
      store.update((p) => ({ ...p, since: at }))
    })
  }
  const onFrame = (f: Parameters<Parameters<LiveConnection['onFrame']>[0]>[0]) => {
    if (f.type !== 'activity' || f.sessionId !== sessionId) return
    const a = f.activity
    if (a.kind === 'turn') {
      heard++
      const state: SessionState = a.state !== 'ended' ? fromTurn(a.turnId, a.state)
        : a.outcome === 'failed' ? { s: 'failed' } : { s: 'idle' }
      const ended = a.state === 'ended'
      store.update((p) => ({
        state,
        waiting: ended ? 0 : p.waiting,
        since: !ended && sinceTurn === a.turnId ? p.since : null,
      }))
      if (ended || sinceTurn !== a.turnId) sinceTurn = null
      if (!ended && sinceTurn === null) learnStart(a.turnId)
    } else if (a.kind === 'needs-you') {
      store.update((p) => ({ ...p, waiting: a.questions + a.approvals }))
    } else if (a.kind === 'turn-error') {
      heard++
      store.update(() => ({ state: { s: 'failed' }, waiting: 0, since: null }))
    }
  }
  const load = () => {
    const before = heard
    void request(ports, { method: 'GET', path }, snapshot).then((r) => {
      if (!r.ok || heard !== before) return
      const t = r.value.turn
      if (t) asked.add(t.turnId)
      sinceTurn = t?.startedAt ? t.turnId : null
      store.set({ state: t ? fromTurn(t.turnId, t.state) : { s: 'idle' }, waiting: r.value.questions, since: t?.startedAt ?? null })
    })
  }
  load()
  return {
    get: store.get,
    subscribe: store.subscribe,
    stopRequested(turnId) {
      store.update((p) => (p.state.s === 'working' || p.state.s === 'stopping' ? { ...p, state: { s: 'stopping', turnId } } : p))
    },
    follow() {
      const offFrames = live.onFrame(onFrame)
      const offCatchUp = live.onCatchUp((id) => { if (id === sessionId) load() })
      return () => {
        offFrames()
        offCatchUp()
      }
    },
  }
}

/** Ask the gateway to stop the session's running turn. */
export const stopTurn = (ports: Ports, sessionId: string) =>
  request(
    ports,
    { method: 'POST', path: `/api/sessions/${encodeURIComponent(sessionId)}/stop` },
    obj({ turn: nullable(obj({ turnId: str, state: str })), aborted: (v: unknown) => v === true, pending: nullable((v) => v === true) }),
  )

