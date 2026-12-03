import type { Ports } from '../ports'
import type { LiveConnection } from '../stream/live'
import type { Frame } from '../wire/stream'
import { createSessionStatus } from './status'

function setup(first: unknown) {
  let push!: (f: Frame) => void
  let snapshot = first
  let asked = 0
  const live = { onFrame: (fn: (f: Frame) => void) => ((push = fn), () => {}), onCatchUp: () => () => {} } as unknown as LiveConnection
  const ports = {
    clock: { now: () => 0, setTimer: () => () => {} },
    http: async () => { asked++; return { status: 200, body: snapshot } },
  } as unknown as Ports
  const status = createSessionStatus(ports, live, 's1')
  status.follow()
  const turn = (state: string, outcome: string | null = null, sessionId = 's1') =>
    push({ type: 'activity', sessionId, activity: { kind: 'turn', turnId: 't1', state, outcome } } as Frame)
  return { status, turn, push, answer: (s: unknown) => { snapshot = s }, asked: () => asked }
}

const tick = () => new Promise((r) => setTimeout(r))

it('after an accepted Stop the state is stopping, not stopped, until the turn ends', async () => {
  const { status, turn } = setup({ turn: null, questions: [] })
  await tick()
  turn('running')
  expect(status.get().state).toEqual({ s: 'working', turnId: 't1' })
  status.stopRequested('t1')
  expect(status.get().state.s).toBe('stopping')
  turn('running')
  turn('stopping')
  expect(status.get().state.s).toBe('stopping')
  turn('ended', 'stopped')
  expect(status.get().state).toEqual({ s: 'idle' })
})

it('starts from the state route, follows only its own session, and shows a failed turn', async () => {
  const { status, turn, push } = setup({ turn: { turnId: 't1', state: 'waiting_for_answer' }, questions: [{ id: 'q' }] })
  await tick()
  expect(status.get()).toEqual({ state: { s: 'working', turnId: 't1' }, waiting: 1, since: null })
  turn('ended', 'completed', 'other')
  expect(status.get().state.s).toBe('working')
  push({ type: 'activity', sessionId: 's1', activity: { kind: 'needs-you', questions: 0, approvals: 0 } } as Frame)
  expect(status.get().waiting).toBe(0)
  turn('ended', 'failed')
  expect(status.get().state).toEqual({ s: 'failed' })
})

it("knows since when the turn runs only from the gateway's state, asking once per new turn", async () => {
  const { status, turn, answer, asked } = setup({ turn: { turnId: 't0', state: 'running', startedAt: '2026-11-30T14:02:00Z' }, questions: [] })
  await tick()
  expect(status.get().since).toBe('2026-11-30T14:02:00Z')
  turn('ended', 'completed')
  expect(status.get().since).toBeNull()
  answer({ turn: { turnId: 't1', state: 'running', startedAt: '2026-11-30T15:10:00Z' }, questions: [] })
  turn('starting')
  turn('running')
  expect(status.get().since).toBeNull()
  await tick()
  expect(status.get().since).toBe('2026-11-30T15:10:00Z')
  expect(asked()).toBe(2)
})

it("an answer about another turn doesn't give this one a start time", async () => {
  const { status, turn, answer } = setup({ turn: null, questions: [] })
  await tick()
  answer({ turn: { turnId: 'older', state: 'stopping', startedAt: '2026-11-30T09:00:00Z' }, questions: [] })
  turn('running')
  await tick()
  expect(status.get().since).toBeNull()
})
