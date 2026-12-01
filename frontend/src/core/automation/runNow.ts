import { createAction, type ActionState } from '../actions/runner'
import { runScheduleNow } from '../api/schedules'
import type { Ports } from '../ports'
import type { Store } from '../store'

/** Seal's refusals of Run now in its own words, by code. */
const REFUSALS: Record<string, string> = {
  run_in_progress: 'A run is already in progress.',
  person_required: 'Only a person signed in to Seal can start a run.',
}

/**
 * Run now for one schedule: one run per click. A click while the last one
 * is under way does nothing. A click after a request that got no answer
 * sends the same change id again, so Seal starts that run at most once;
 * any answer ends the id.
 */
export function createRunNow(ports: Ports, scheduleId: string): Store<ActionState> & { start(): Promise<ActionState> } {
  let changeId: string | null = null
  const action = createAction(async () => {
    changeId ??= ports.ids.next()
    const r = await runScheduleNow(ports, scheduleId, changeId)
    if (r.ok || r.error.kind !== 'unknown') changeId = null
    if (!r.ok && r.error.code !== undefined && REFUSALS[r.error.code]) {
      return { ok: false, error: { ...r.error, message: REFUSALS[r.error.code]! } }
    }
    return r
  })
  return { get: action.get, subscribe: action.subscribe, start: () => action.start(undefined) }
}
