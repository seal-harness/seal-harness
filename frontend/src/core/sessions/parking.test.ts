import type { ApiError, Result } from '../api/client'
import { createParking, PARKING, PARKING_LABELS, parkingChoices, type ParkingState } from './parking'

const ok = <T,>(v: T): Result<T> => ({ ok: true, value: v })
const bad = (kind: ApiError['kind']): Result<never> => ({ ok: false, error: { kind } as ApiError })

/** A `put` that answers only when the test says so, and records every call. */
function deferred() {
  const calls: { id: string; to: string }[] = []
  const waiting: ((r: Result<unknown>) => void)[] = []
  return {
    calls,
    put: (id: string, to: string): Promise<Result<unknown>> => {
      calls.push({ id, to })
      return new Promise((resolve) => waiting.push(resolve))
    },
    resolve: (r: Result<unknown>) => waiting.shift()?.(r),
  }
}

// Requirement 5, and the load-bearing half of it: an Active row offers the three
// parked statuses, AND a parked row offers Active. An implementation that never
// offers Active on a parked row -- the model this design rejects -- passes every
// other test in the plan, so this is asserted as a pure function, not only
// through a rendered menu.
it('offers every status but the row’s own', () => {
  expect(parkingChoices('active')).toEqual(['backlog', 'done', 'canceled'])
  expect(parkingChoices('backlog')).toEqual(['active', 'done', 'canceled'])
  expect(parkingChoices('done')).toEqual(['active', 'backlog', 'canceled'])
  expect(parkingChoices('canceled')).toEqual(['active', 'backlog', 'done'])
})

it('has a word and a label for each of the four, in menu order', () => {
  expect(PARKING).toEqual(['active', 'backlog', 'done', 'canceled'])
  expect(PARKING.map((s) => PARKING_LABELS[s])).toEqual(['Active', 'Backlog', 'Done', 'Canceled'])
})

// Requirement 4, first assertion: choosing a status shows at once, before the
// server has answered. This is why the effective status exists at all.
it('shows the chosen status immediately, while the request is in flight', async () => {
  const d = deferred()
  const p = createParking(d.put)
  const done = p.set('a', 'backlog')
  expect(p.effective('a', 'active')).toBe('backlog')
  expect(p.get().a).toEqual({ phase: 'pending', to: 'backlog' })
  d.resolve(ok({}))
  await done
  expect(p.effective('a', 'active')).toBe('backlog')
})

// The bulk-triage case the single-store shape got wrong: a second row's change
// must not be ignored because the first is still pending.
it('moves a second row while the first is still pending', async () => {
  const d = deferred()
  const p = createParking(d.put)
  const first = p.set('a', 'done')
  const second = p.set('b', 'backlog')
  expect(d.calls).toEqual([{ id: 'a', to: 'done' }, { id: 'b', to: 'backlog' }])
  expect(p.effective('a', 'active')).toBe('done')
  expect(p.effective('b', 'active')).toBe('backlog')
  d.resolve(ok({}))
  d.resolve(ok({}))
  await Promise.all([first, second])
})

it('does not issue a second request for a row already in flight', async () => {
  const d = deferred()
  const p = createParking(d.put)
  const first = p.set('a', 'done')
  const again = p.set('a', 'backlog')
  expect(d.calls).toEqual([{ id: 'a', to: 'done' }])
  d.resolve(ok({}))
  await Promise.all([first, again])
})

// Rollback is per row and restores only the row that failed.
it('a refusal rolls back that row alone and reports it', async () => {
  const d = deferred()
  const p = createParking(d.put)
  const first = p.set('a', 'done')
  const second = p.set('b', 'backlog')
  d.resolve(ok({}))
  d.resolve(bad('refused'))
  const [a, b] = await Promise.all([first, second])
  expect(a.phase).toBe('done')
  expect(b.phase).toBe('refused')
  // The row that succeeded keeps its optimistic value; the refused one falls
  // back to what the list says.
  expect(p.effective('a', 'active')).toBe('done')
  expect(p.effective('b', 'active')).toBe('active')
  expect(p.problem()?.id).toBe('b')
})

it('drops the override once the server’s list agrees', async () => {
  const d = deferred()
  const p = createParking(d.put)
  const done = p.set('a', 'backlog')
  d.resolve(ok({}))
  await done
  expect(p.get().a).toEqual({ phase: 'done', to: 'backlog' })
  // The list still says active: the optimistic value is what a person is
  // looking at, so it stays.
  p.listed('a', 'active')
  expect(p.effective('a', 'active')).toBe('backlog')
  // The list catches up: stop overriding it.
  p.listed('a', 'backlog')
  expect(p.get().a).toEqual({ phase: 'idle' } satisfies ParkingState)
  expect(p.effective('a', 'backlog')).toBe('backlog')
})

it('reports a lost answer as unknown and keeps showing the optimistic value for that row', async () => {
  const d = deferred()
  const p = createParking(d.put)
  const done = p.set('a', 'done')
  d.resolve(bad('unknown'))
  const r = await done
  expect(r.phase).toBe('unknown')
  expect(p.problem()?.error.kind).toBe('unknown')
})
