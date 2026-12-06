import type { Result } from '../api/client'
import { createStore, type Store } from '../store'
import type { Lists, SessionInfo, SessionMark } from '../wire/session'

/** What `createMark` needs of an error; the api client's `ApiError` satisfies it. */
export type MarkError = { kind: string; message?: string }

export type MarkState =
  | { phase: 'idle' }
  | { phase: 'pending' | 'done'; to: SessionMark }
  | { phase: 'refused' | 'failed' | 'unknown'; to: SessionMark; error: MarkError }

/**
 * Setting one session's mark. Shaped like `createArchive`, and deliberately
 * different in one place: `shown` returns the chosen mark while the request is
 * still `pending`, which is what makes the row leave Active tabs *immediately*
 * (the requirement's "not on the next refresh"). `createArchive` waits for the
 * answer; copying that here would silently fail the requirement, so a test pins
 * it.
 *
 * After a refusal, a failure or a lost answer the row goes back to the listed
 * mark, so the rail never looks like it moved when it did not.
 */
export function createMark(put: (mark: SessionMark) => Promise<Result<unknown>>): Store<MarkState> & {
  set(to: SessionMark): Promise<MarkState>
  /** The session list caught up with what we asked for. */
  listed(mark: SessionMark): void
  /** The mark to draw for a session the list says has `listed`. */
  shown(listed: SessionMark): SessionMark
} {
  const store = createStore<MarkState>({ phase: 'idle' })
  return {
    get: store.get,
    subscribe: store.subscribe,
    async set(to) {
      // A second choice while one is in flight is refused locally, so a
      // double-click cannot queue two marks.
      if (store.get().phase === 'pending') return store.get()
      store.set({ phase: 'pending', to })
      const r = await put(to)
      const next: MarkState = r.ok ? { phase: 'done', to }
        : r.error.kind === 'unknown' ? { phase: 'unknown', to, error: r.error }
        : r.error.kind === 'failed' ? { phase: 'failed', to, error: r.error }
        : { phase: 'refused', to, error: r.error }
      store.set(next)
      return next
    },
    listed(mark) {
      const s = store.get()
      if (s.phase === 'done' && s.to === mark) store.set({ phase: 'idle' })
    },
    shown(listed) {
      const s = store.get()
      return s.phase === 'pending' || s.phase === 'done' ? s.to : listed
    },
  }
}

/** The words a person reads. Done and Abandoned differ only here (decision 6). */
export const MARK_LABELS: Record<SessionMark, string> = {
  active: 'Active',
  on_hold: 'On hold',
  done: 'Done',
  abandoned: 'Abandoned',
}

/**
 * The rail's marks in flight: one store per session, created on first `set`
 * and pruned once it is back to `idle`. Pruning is specified rather than left
 * to whoever writes it — the obvious accidental implementation is an
 * unbounded map keyed by every session ever marked.
 *
 * This lives in `core` (not in `RailList`) so the prune branch sits inside the
 * gated frontend-core coverage: it is logic, not rendering.
 */
export type MarkRegistry = {
  /** The store for a session; an always-idle one when nothing is in flight. */
  store(id: string): Store<MarkState>
  /** The mark to draw for a session the list says has `listed`. */
  shown(id: string, listed: SessionMark): SessionMark
  set(id: string, to: SessionMark): Promise<MarkState>
  /** Drop a store that has settled and been reconciled with the list. */
  prune(id: string): void
  /** How many stores are remembered; 0 once everything settles. */
  size(): number
}

const IDLE_STORE: Store<MarkState> = { get: () => ({ phase: 'idle' }), subscribe: () => () => {} }

export function createMarkRegistry(
  putFor: (id: string) => (mark: SessionMark) => Promise<Result<unknown>>,
): MarkRegistry {
  const stores = new Map<string, ReturnType<typeof createMark>>()
  return {
    store: (id) => stores.get(id) ?? IDLE_STORE,
    shown: (id, listed) => (stores.get(id)?.shown(listed) ?? listed),
    async set(id, to) {
      let s = stores.get(id)
      if (!s) {
        s = createMark(putFor(id))
        stores.set(id, s)
      }
      const state = await s.set(to)
      // Only `pending` leaves the store live; anything else has settled and is
      // reconciled now, so a session cannot accumulate state.
      if (state.phase !== 'pending') {
        s.listed(to)
        if (s.get().phase === 'idle') stores.delete(id)
      }
      return state
    },
    prune(id) {
      const s = stores.get(id)
      if (s && s.get().phase === 'idle') stores.delete(id)
    },
    size: () => stores.size,
  }
}

/** The mark to draw for one session: what its store says to show, else listed. */
export function shownMark(s: SessionInfo, marks: MarkRegistry): SessionMark {
  return marks.shown(s.id, s.mark)
}

function replaceMarks(rows: SessionInfo[], marks: MarkRegistry, changed: { any: boolean }): SessionInfo[] {
  return rows.map((s) => {
    const mark = shownMark(s, marks)
    if (mark === s.mark) return s
    changed.any = true
    return { ...s, mark }
  })
}

/**
 * Replace each session's mark with what its store says to draw. Returns
 * `lists` **by identity** when nothing changed (the common path allocates
 * nothing), else a shallow copy with only the affected sessions replaced.
 *
 * Runs before `groupSessions` and before the lists handed to the keyboard
 * order, so a mark in flight cannot make the rail and Alt+↓ disagree.
 */
export function applyMarks(lists: Lists, marks: MarkRegistry): Lists {
  const changed = { any: false }
  const next: Lists = {
    ...lists,
    tabSessions: replaceMarks(lists.tabSessions, marks, changed),
    recentSessions: replaceMarks(lists.recentSessions, marks, changed),
    archivedSessions: replaceMarks(lists.archivedSessions, marks, changed),
  }
  return changed.any ? next : lists
}
