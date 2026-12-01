import { createAction, type ActionState } from '../actions/runner'
import { resolveProblem } from '../api/problems'
import type { Ports } from '../ports'
import type { Store } from '../store'

/** Seal's refusals of Mark resolved in its own words, by code. */
const REFUSALS: Record<string, string> = {
  person_required: "Seal refused this: this browser isn't allowed to mark problems as resolved.",
  not_found: 'Seal no longer has this problem.',
}

/**
 * Mark resolved for one problem: one request per click; a click while one
 * is under way does nothing. Resolving one that another tab resolved first
 * is done, not an error. A request with no answer ends as unknown: it may
 * have happened, so the page checks the list again rather than guessing.
 */
export function createResolve(ports: Ports, problemId: string): Store<ActionState> & { start(): Promise<ActionState>; reset(): void } {
  const action = createAction(async () => {
    const r = await resolveProblem(ports, problemId)
    if (!r.ok && r.error.code !== undefined && REFUSALS[r.error.code]) {
      return { ok: false, error: { ...r.error, message: REFUSALS[r.error.code]! } }
    }
    return r
  })
  return { get: action.get, subscribe: action.subscribe, start: () => action.start(undefined), reset: action.reset }
}
