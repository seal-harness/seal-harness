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
 * to one reload (titles and order change then), as do a question in a
 * session still listed without a title and a change to the Problems list
 * (failed sessions). A reconnect also reloads once, as frames
 * may have been missed. Reloads asked for while one is running become a
 * single later one, and an answer to a reload that started before a frame
 * moved a session is dropped, so it can't undo the move.
 */
export function createLiveLists(load: () => Promise<Result<Lists>>, live: LiveConnection): Store<Resource<Lists>> & {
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
        // A failure was saved: which sessions are marked failed may have changed.
        if (f.type === 'problems') { reload(); return }
        if (f.type !== 'lists') return
        try {
          const data = decodeLists(f)
          latest++
          store.set({ phase: 'ready', data })
        } catch { /* a damaged frame changes nothing */ }
      })
      let wasLive = live.state.get().s === 'live'
      const offState = live.state.subscribe(() => {
        const isLive = live.state.get().s === 'live'
        if (isLive && !wasLive) reload()
        wasLive = isLive
      })
      return () => { offFrames(); offState() }
    },
  }
}
