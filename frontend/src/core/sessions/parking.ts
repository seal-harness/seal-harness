import type { ApiError, Result } from '../api/client'
import { createStore, type Store } from '../store'
import type { ParkingStatus } from '../wire/session'

/**
 * The four words a person can set on a session, in menu and section order.
 *
 * Distinct from `core/sessions/status.ts`, which owns a session's RUN state
 * (idle/working/stopping/failed). This is what a person says about a session;
 * that is what the session is doing. The two live side by side on a session
 * page, so the names must not be confusable.
 */
export const PARKING: readonly ParkingStatus[] = ['active', 'backlog', 'done', 'canceled']

/** What each word says to a person. */
export const PARKING_LABELS: Record<ParkingStatus, string> = {
  active: 'Active',
  backlog: 'Backlog',
  done: 'Done',
  canceled: 'Canceled',
}

/**
 * The statuses a row's menu offers: every status but the row's own.
 *
 * Requirement 3 (a row never offers the status it is already in) and
 * requirement 5 (an Active row offers Backlog/Done/Canceled; a parked row
 * offers Active plus the other two) are both this one function. The Haskell
 * vocabulary deliberately includes `active`; filtering it out here rather than
 * there is what keeps `settableStatuses` a complete menu order.
 */
export function parkingChoices(current: ParkingStatus): ParkingStatus[] {
  return PARKING.filter((s) => s !== current)
}

/**
 * One row's pending change.
 *
 * `pending` and `done` are the optimistic phases: the row shows `to` at once,
 * so a change is visible before the server has answered. `refused`, `failed`
 * and `unknown` are the three ways a request can come back badly, and the row
 * falls back to what the list says.
 */
export type ParkingState =
  | { phase: 'idle' }
  | { phase: 'pending' | 'done'; to: ParkingStatus }
  | { phase: 'refused' | 'failed' | 'unknown'; to: ParkingStatus; error: ApiError }

/** A row's state when nothing is in flight. */
const IDLE: ParkingState = { phase: 'idle' }

export type Parking = Store<Readonly<Record<string, ParkingState>>> & {
  /** Move one session to `to`, at once; resolves once the server has answered. */
  set(id: string, to: ParkingStatus): Promise<ParkingState>
  /** The status to show for a session: the optimistic one while a write is in flight, else the server's. */
  effective(id: string, listed: ParkingStatus): ParkingStatus
  /** Tell it what the session list says now, so a settled change can stop overriding it. */
  listed(id: string, listed: ParkingStatus): void
  /** The last refusal or failure, for the rail's one status line; null when there is none to report. */
  problem(): { id: string; error: ApiError } | null
}

/**
 * The per-session optimistic status store behind the row menu.
 *
 * Keyed per session, not a single slot. The single-slot shape `createArchive`
 * used is correct for one session on one page and silently wrong for bulk
 * triage from the rail: it returns early while a change is in flight, so a
 * second row's change is ignored, and its rollback discards a change that had
 * actually succeeded. Keying by session makes "curate five rows quickly" work,
 * and rolls back only the row that failed.
 */
export function createParking(
  put: (id: string, to: ParkingStatus) => Promise<Result<unknown>>,
): Parking {
  const store = createStore<Readonly<Record<string, ParkingState>>>({})
  let lastProblem: { id: string; error: ApiError } | null = null

  const setEntry = (id: string, next: ParkingState) => {
    const prev = store.get()
    store.set(next.phase === 'idle' && !(id in prev) ? prev : { ...prev, [id]: next })
  }

  const entry = (id: string): ParkingState => store.get()[id] ?? IDLE

  return {
    get: store.get,
    subscribe: store.subscribe,

    async set(id, to) {
      // A second change for the SAME row while one is in flight is ignored —
      // that is what `pending` means. A change for a DIFFERENT row is not.
      if (entry(id).phase === 'pending') return entry(id)
      setEntry(id, { phase: 'pending', to })
      const r = await put(id, to)
      const next: ParkingState = r.ok
        ? { phase: 'done', to }
        : r.error.kind === 'unknown'
        ? { phase: 'unknown', to, error: r.error }
        : r.error.kind === 'failed'
        ? { phase: 'failed', to, error: r.error }
        : { phase: 'refused', to, error: r.error }
      if (next.phase === 'unknown' || next.phase === 'failed' || next.phase === 'refused') {
        lastProblem = { id, error: next.error }
      }
      setEntry(id, next)
      return next
    },

    effective(id, listed) {
      const s = entry(id)
      return s.phase === 'pending' || s.phase === 'done' ? s.to : listed
    },

    listed(id, listed) {
      const s = entry(id)
      // Drop the override once the server agrees, and only then: while it
      // still disagrees the optimistic value is the truth a person is looking
      // at, and dropping it early would make the row jump back for a frame.
      // A refusal or a lost answer is left in place — those already fall back
      // to the list, and the problem line explains why.
      if (s.phase === 'done' && s.to === listed) {
        setEntry(id, IDLE)
        if (lastProblem !== null && lastProblem.id === id) lastProblem = null
      }
    },

    problem() {
      return lastProblem
    },
  }
}
