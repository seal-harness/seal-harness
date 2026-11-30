import { createFakePorts } from '../connection/fakePorts'
import type { ConnState } from '../connection/socket'
import type { HttpRequest, HttpResponse } from '../ports'
import { createStore } from '../store'
import type { LiveConnection } from '../stream/live'
import type { Frame } from '../wire/stream'
import { createProblemsSummary } from './summary'

const tick = () => new Promise((r) => setTimeout(r))

function setup(answer: (req: HttpRequest) => Promise<HttpResponse>) {
  const fake = createFakePorts()
  const asked: string[] = []
  fake.ports.http = (req) => (asked.push(req.path), answer(req))
  let push!: (f: Frame) => void
  const state = createStore<ConnState>({ s: 'connecting' })
  const live = { onFrame: (fn: (f: Frame) => void) => ((push = fn), () => {}), state } as unknown as LiveConnection
  const summary = createProblemsSummary(fake.ports, live)
  summary.follow()
  const hello = (features: string[]) => { state.set({ s: 'live' }); push({ type: 'hello', serverStartedAt: 't', bootId: null, features }) }
  return { summary, push: (f: Frame) => push(f), state, hello, asked }
}

const counts = (version: number, unresolved: number) => ({
  status: 200,
  body: { version, counts: { unresolved, resolved: 0 }, sources: ['session'] },
})

it('is absent until the server offers Problems, and asks nothing then', async () => {
  const t = setup(async () => counts(1, 3))
  expect(t.summary.get().offered).toBe(false)
  t.hello(['seq'])
  await tick()
  expect(t.summary.get()).toMatchObject({ offered: false, count: null })
  expect(t.asked).toEqual([])
})

it('reads the count once, then follows problems frames without asking again', async () => {
  const t = setup(async () => counts(1, 3))
  t.hello(['problems'])
  await tick()
  expect(t.summary.get()).toMatchObject({ offered: true, count: 3, current: true })
  expect(t.asked).toEqual(['/api/problems?state=unresolved&limit=0'])
  t.push({ type: 'problems', version: 2, counts: { unresolved: 4, resolved: 0 } })
  expect(t.summary.get()).toMatchObject({ count: 4, current: true })
  expect(t.asked).toHaveLength(1)
})

it('after a reconnect the old count is marked out of date until it is read again', async () => {
  let release!: () => void
  let n = 3
  const t = setup(() => new Promise((r) => { const v = counts(n, n); release = () => r(v) }))
  t.hello(['problems'])
  release()
  await tick()
  expect(t.summary.get()).toMatchObject({ count: 3, current: true })
  t.state.set({ s: 'reconnecting', attempt: 1, nextTryAt: 0 })
  expect(t.summary.get()).toMatchObject({ count: 3, current: false })
  n = 5
  t.hello(['problems'])
  expect(t.summary.get().current).toBe(false)
  release()
  await tick()
  expect(t.summary.get()).toMatchObject({ count: 5, current: true })
})

it('an answer older than a frame already heard does not undo it', async () => {
  let release!: () => void
  const t = setup(() => new Promise((r) => { release = () => r(counts(1, 1)) }))
  t.hello(['problems'])
  t.push({ type: 'problems', version: 2, counts: { unresolved: 2, resolved: 0 } })
  release()
  await tick()
  expect(t.summary.get()).toMatchObject({ count: 2, version: 2 })
})

it('a failed read keeps the count it had, still marked out of date', async () => {
  let fail = false
  const t = setup(async () => (fail ? { status: 500, body: {} } : counts(1, 2)))
  t.hello(['problems'])
  await tick()
  t.state.set({ s: 'reconnecting', attempt: 1, nextTryAt: 0 })
  fail = true
  t.hello(['problems'])
  await tick()
  expect(t.summary.get()).toMatchObject({ count: 2, current: false })
})
