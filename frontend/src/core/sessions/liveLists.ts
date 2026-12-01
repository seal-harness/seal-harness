import type { Result } from '../api/client'
import type { Resource } from '../resources/resource'
import { createStore, type Store } from '../store'
import type { LiveConnection } from '../stream/live'
import { findSession, lists as decodeLists, type Lists } from '../wire/session'

/**
 * The session lists, kept current by the gateway: `lists` frames replace
 * them; a `needs-you` update moves its session in or out of that group, and
 * a turn moves its session at once, the way the page head shows it: starting
 * or running joins Working, ending leaves Working (and Needs you), to Failed
 * when the turn failed or reported an error, out of Failed otherwise.
 * A session being created, or a turn starting to run or ending, still leads
 * to one reload (titles and order change then), as does a question in a
 * session still listed without a title. A reconnect also reloads once, as
 * frames may have been missed, and while live updates are down (given a
 * timer) the lists are read again every few seconds, so they don't stand
 * still meanwhile. Reloads asked for while one is running become a
 * single later one, and an answer to a reload that started before a frame
 * moved a session is dropped, so it can't undo the move.
 */
/** How often the lists are read while live updates are down. */
export const DOWN_RELOAD_MS = 3000

export function createLiveLists(
  load: () => Promise<Result<Lists>>,
  live: LiveConnection,
  setTimer?: (ms: number, fn: () => void) => () => void,
): Store<Resource<Lists>> & {
  follow(): () => void
} {
  const store = createStore<Resource<Lists>>({ phase: 'loading' })
  let latest = 0
  let running = false
  let again = false
  const reload = () => {
    if (running) { again = true; return }
    running = true
    const mine = ++latest
    void load().then((r) => {
      running = false
      if (mine === latest) {
        const data = store.get().data
        store.set(r.ok ? { phase: 'ready', data: r.value } : { phase: 'failed', error: r.error, data })
      }
      if (again) { again = false; reload() }
    })
  }
  type Move = { working?: boolean; failed?: boolean; needsYou?: boolean }
  const toggle = (ids: string[], id: string, on: boolean | undefined) =>
    on === undefined || ids.includes(id) === on ? ids : on ? [...ids, id] : ids.filter((x) => x !== id)
  const untitled = (id: string) => {
    const data = store.get().data
    const s = data && findSession(data, id)
    return data !== undefined && !(s?.description || s?.autoSummary || s?.firstMessageSnippet)
  }
  /** Shown at once; a reload already running is answered too early to count, so one more follows. */
  const move = (id: string, m: Move) => {
    const data = store.get().data
    if (data) {
      latest++
      store.set({ phase: 'ready', data: {
        ...data,
        thinkingSessionIds: toggle(data.thinkingSessionIds, id, m.working),
        failedSessionIds: toggle(data.failedSessionIds ?? [], id, m.failed),
        needsYouSessionIds: toggle(data.needsYouSessionIds, id, m.needsYou),
      } })
    }
    if (running) reload()
  }
  reload()
  return {
    get: store.get,
    subscribe: store.subscribe,
    follow() {
      const offFrames = live.onFrame((f) => {
        if (f.type === 'activity') {
          const a = f.activity
          if (a.kind === 'needs-you') move(f.sessionId, { needsYou: a.questions + a.approvals > 0 })
          else if (a.kind === 'turn-error') move(f.sessionId, { working: false, failed: true, needsYou: false })
          else if (a.kind === 'turn' && a.state === 'ended') move(f.sessionId, { working: false, failed: a.outcome === 'failed', needsYou: false })
          else if (a.kind === 'turn' && (a.state === 'starting' || a.state === 'running')) move(f.sessionId, { working: true })
          if (a.kind === 'session-created' || (a.kind === 'turn' && (a.state === 'running' || a.state === 'ended'))) reload()
          // A turn waiting for an answer has not ended, so no new list comes for it:
          // a session still listed without a title gets its first message as one now.
          else if (a.kind === 'needs-you' && untitled(f.sessionId)) reload()
          return
        }
        if (f.type !== 'lists') return
        try {
          const data = decodeLists(f)
          latest++
          store.set({ phase: 'ready', data })
        } catch { /* a damaged frame changes nothing */ }
      })
      let wasLive = live.state.get().s === 'live'
      // One timer at a time, set again after each read while still down.
      let stopTimer: (() => void) | null = null
      const down = () => { const s = live.state.get().s; return s !== 'live' && s !== 'closed' }
      const whileDown = () => {
        if (!setTimer || stopTimer || !down()) return
        stopTimer = setTimer(DOWN_RELOAD_MS, () => { stopTimer = null; if (down()) { reload(); whileDown() } })
      }
      const offState = live.state.subscribe(() => {
        const isLive = live.state.get().s === 'live'
        if (isLive && !wasLive) reload()
        wasLive = isLive
        if (down()) whileDown()
        else { stopTimer?.(); stopTimer = null }
      })
      whileDown()
      return () => { offFrames(); offState(); stopTimer?.(); stopTimer = null }
    },
  }
}
