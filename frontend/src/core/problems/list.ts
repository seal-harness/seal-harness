import type { ApiError, Result } from '../api/client'
import { getProblems, type ProblemItem, type ProblemsQuery, type ProblemsReply } from '../api/problems'
import type { Ports } from '../ports'
import { createStore, type Store } from '../store'
import type { LiveConnection } from '../stream/live'
import { newestLastAt, readLastLooked, saveLastLooked } from './since'

export type Filter = 'unresolved' | 'since' | 'resolved'

export type ProblemsView = {
  filter: Filter
  /** The time this visit compares with, kept for the whole visit; null when this browser can't tell. */
  since: string | null
  /** `loading` only before the shown list has any answer; a reload keeps the rows on screen. */
  phase: 'loading' | 'ready' | 'failed'
  error: ApiError | null
  items: ProblemItem[]
  nextBefore: string | null
  /** The server's numbers; null until known. */
  counts: { unresolved: number | null; resolved: number | null; since: number | null }
  /** The kinds of failure the server records; null until known. */
  sources: string[] | null
  more: 'idle' | 'loading' | 'failed'
}

/** The server's page size. */
export const PAGE = 50

/**
 * The Problems page. Opening it reads the saved "last looked" time, loads
 * the list (with that time, for the "since" count), and only then, if the
 * load worked and the tab is visible, saves the newest failure time it
 * showed. Reloads after a `problems` frame or a reconnect never move the
 * saved time. The newest choice of list wins: an answer for an older choice
 * or page is dropped. Nothing here asks on a timer.
 */
export function createProblemsPage(ports: Ports, live: LiveConnection, visible: () => boolean): Store<ProblemsView> & {
  choose(f: Filter): void
  showMore(): void
  retry(): void
  /** Read the list again, keeping the rows on screen; after a change made here. */
  reload(): void
  follow(): () => void
} {
  const store = createStore<ProblemsView>({
    filter: 'unresolved',
    since: readLastLooked(ports.sharedStore),
    phase: 'loading',
    error: null,
    items: [],
    nextBefore: null,
    counts: { unresolved: null, resolved: null, since: null },
    sources: null,
    more: 'idle',
  })
  let gen = 0
  let version = -1
  let running = false
  let again = false
  let visitSaved = false

  const listQuery = (v: ProblemsView): ProblemsQuery | null =>
    v.filter === 'resolved' ? { state: 'resolved', limit: PAGE }
    : v.filter === 'since' ? (v.since === null ? null : { state: 'unresolved', limit: PAGE, since: v.since })
    : { state: 'unresolved', limit: PAGE }

  const load = () => {
    const mine = ++gen
    running = true
    const v = store.get()
    const listQ = listQuery(v)
    // The "since" count comes with any list asked with `since`; otherwise one counts-only request.
    const countQ: ProblemsQuery | null = listQ?.since !== undefined ? null
      : v.since !== null ? { state: 'unresolved', limit: 0, since: v.since }
      : listQ === null ? { state: 'unresolved', limit: 0 }
      : null
    const none = Promise.resolve(null)
    void Promise.all([listQ ? getProblems(ports, listQ) : none, countQ ? getProblems(ports, countQ) : none]).then(([list, count]) => {
      if (mine !== gen) return
      running = false
      apply(v.filter, list, count)
      if (again) { again = false; load() }
    })
  }

  const apply = (filter: Filter, list: Result<ProblemsReply> | null, count: Result<ProblemsReply> | null) => {
    if (list && !list.ok) {
      store.update((p) => ({ ...p, phase: 'failed', error: list.error }))
      return
    }
    const reply = list?.value ?? null
    const counted = count?.ok ? count.value : null
    const known = reply ?? counted
    if (!known) {
      store.update((p) => ({ ...p, phase: 'failed', error: count && !count.ok ? count.error : p.error }))
      return
    }
    version = Math.max(version, reply?.version ?? -1, counted?.version ?? -1)
    store.update((p) => ({
      ...p,
      phase: 'ready',
      error: null,
      items: reply?.items ?? [],
      nextBefore: reply?.nextBefore ?? null,
      more: 'idle',
      sources: known.sources,
      counts: {
        unresolved: known.counts.unresolved,
        resolved: known.counts.resolved,
        since: (reply?.counts.unresolvedSince ?? counted?.counts.unresolvedSince) ?? null,
      },
    }))
    if (!visitSaved && filter === 'unresolved' && reply) {
      visitSaved = true
      const newest = newestLastAt(reply.items)
      if (newest !== null && visible()) saveLastLooked(ports.sharedStore, newest)
    }
  }

  /** A reload asked for while one runs becomes one more after it. */
  const reloadSoon = () => {
    if (running) again = true
    else load()
  }

  load()

  return {
    get: store.get,
    subscribe: store.subscribe,
    choose(filter) {
      if (store.get().filter === filter) return
      again = false
      store.update((p) => ({ ...p, filter, phase: 'loading', error: null, items: [], nextBefore: null, more: 'idle' }))
      load()
    },
    showMore() {
      const v = store.get()
      const q = listQuery(v)
      if (!q || v.nextBefore === null || v.more === 'loading' || running) return
      const mine = gen
      store.update((p) => ({ ...p, more: 'loading' }))
      void getProblems(ports, { ...q, before: v.nextBefore }).then((r) => {
        if (mine !== gen) return
        if (!r.ok) { store.update((p) => ({ ...p, more: 'failed' })); return }
        store.update((p) => {
          const seen = new Set(p.items.map((i) => i.id))
          return { ...p, items: [...p.items, ...r.value.items.filter((i) => !seen.has(i.id))], nextBefore: r.value.nextBefore, more: 'idle' }
        })
      })
    },
    retry() {
      store.update((p) => ({ ...p, phase: p.items.length ? p.phase : 'loading' }))
      again = false
      load()
    },
    reload: reloadSoon,
    follow() {
      const offFrames = live.onFrame((f) => {
        if (f.type === 'problems' && f.version > version) reloadSoon()
      })
      let wasLive = live.state.get().s === 'live'
      const offState = live.state.subscribe(() => {
        const isLive = live.state.get().s === 'live'
        if (isLive && !wasLive) reloadSoon()
        wasLive = isLive
      })
      return () => { offFrames(); offState() }
    },
  }
}
