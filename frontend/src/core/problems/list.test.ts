import { createFakePorts } from '../connection/fakePorts'
import type { ConnState } from '../connection/socket'
import type { HttpRequest, HttpResponse } from '../ports'
import { createStore } from '../store'
import type { LiveConnection } from '../stream/live'
import type { Frame } from '../wire/stream'
import { createProblemsPage } from './list'
import { readLastLooked, saveLastLooked } from './since'

const tick = async () => { for (let i = 0; i < 3; i++) await new Promise((r) => setTimeout(r)) }

const item = (id: string, lastAt: string) => ({
  id, state: 'unresolved', source: { kind: 'session', id: 's-' + id, label: null, available: true },
  cause: { code: 'provider-error', headline: 'the provider returned an error' }, startedBy: 'web',
  firstAt: lastAt, lastAt, count: 1, sessionId: 's-' + id, entryId: null, ref: 'r', providerType: 'ollama', detail: null, resolved: null,
})

type Answer = (q: URLSearchParams, req: HttpRequest) => Promise<HttpResponse> | HttpResponse

function setup(answer: Answer, opts: { visible?: boolean; saved?: string } = {}) {
  const fake = createFakePorts()
  const asked: HttpRequest[] = []
  fake.ports.http = async (req) => {
    asked.push(req)
    return answer(new URL(req.path, 'http://x').searchParams, req)
  }
  if (opts.saved) saveLastLooked(fake.ports.sharedStore, opts.saved)
  let push!: (f: Frame) => void
  const state = createStore<ConnState>({ s: 'live' })
  const live = { onFrame: (fn: (f: Frame) => void) => ((push = fn), () => {}), state } as unknown as LiveConnection
  const page = createProblemsPage(fake.ports, live, () => opts.visible ?? true)
  page.follow()
  return { page, asked, push: (f: Frame) => push(f), state, shared: fake.ports.sharedStore }
}

const reply = (items: unknown[], extra: Record<string, unknown> = {}) => ({
  status: 200,
  body: { version: 1, counts: { unresolved: items.length, resolved: 0 }, sources: ['session', 'schedule'], items, nextBefore: null, ...extra },
})

it('opening the page only reads; the saved time moves after the load, to the newest failure shown', async () => {
  const t = setup((q) => reply(q.get('limit') === '0' ? [] : [item('a', '2026-11-30T10:00:00Z'), item('b', '2026-11-30T09:00:00Z')], q.has('since') ? { counts: { unresolved: 2, resolved: 0, unresolvedSince: 1 } } : {}), { saved: '2026-11-30T09:30:00Z' })
  await tick()
  expect(t.asked.every((r) => r.method === 'GET')).toBe(true)
  expect(t.page.get()).toMatchObject({ phase: 'ready', since: '2026-11-30T09:30:00Z', counts: { unresolved: 2, since: 1 } })
  expect(readLastLooked(t.shared)).toBe('2026-11-30T10:00:00Z')
  // The visit keeps comparing with the time it started with.
  expect(t.page.get().since).toBe('2026-11-30T09:30:00Z')
})

it('a failed load, a hidden tab or a live update never moves the saved time', async () => {
  const failed = setup(() => ({ status: 500, body: {} }), { saved: '2026-11-29T00:00:00Z' })
  await tick()
  expect(failed.page.get().phase).toBe('failed')
  expect(readLastLooked(failed.shared)).toBe('2026-11-29T00:00:00Z')

  const hidden = setup(() => reply([item('a', '2026-11-30T10:00:00Z')]), { visible: false, saved: '2026-11-29T00:00:00Z' })
  await tick()
  expect(readLastLooked(hidden.shared)).toBe('2026-11-29T00:00:00Z')

  let newest = '2026-11-30T10:00:00Z'
  const t = setup(() => reply([item('a', newest)]), { saved: '2026-11-29T00:00:00Z' })
  await tick()
  expect(readLastLooked(t.shared)).toBe('2026-11-30T10:00:00Z')
  newest = '2026-11-30T12:00:00Z'
  t.push({ type: 'problems', version: 2, counts: { unresolved: 1, resolved: 0 } })
  await tick()
  expect(t.page.get().items[0]?.lastAt).toBe('2026-11-30T12:00:00Z')
  expect(readLastLooked(t.shared)).toBe('2026-11-30T10:00:00Z')
})

it('with no saved time there is no "since" number and no "since" request', async () => {
  const t = setup(() => reply([item('a', '2026-11-30T10:00:00Z')]))
  await tick()
  expect(t.page.get()).toMatchObject({ since: null, counts: { since: null } })
  expect(t.asked.some((r) => r.path.includes('since='))).toBe(false)
  t.page.choose('since')
  await tick()
  expect(t.page.get()).toMatchObject({ filter: 'since', phase: 'ready', items: [], counts: { since: null } })
})

it('a late answer for an older choice cannot replace the newer list', async () => {
  const pending: ((r: HttpResponse) => void)[] = []
  const t = setup((q) => (q.get('state') === 'resolved' ? reply([]) : new Promise((r) => pending.push(r))))
  t.page.choose('resolved')
  await tick()
  expect(t.page.get()).toMatchObject({ filter: 'resolved', phase: 'ready', items: [] })
  pending.forEach((r) => r(reply([item('late', '2026-11-30T10:00:00Z')])))
  await tick()
  expect(t.page.get()).toMatchObject({ filter: 'resolved', items: [] })
})

it('Show more continues from nextBefore with since, and a second click loads nothing more', async () => {
  const t = setup((q) => {
    if (q.get('before') === 'c1') return reply([item('b', '2026-11-30T09:00:00Z')])
    return reply([item('a', '2026-11-30T10:00:00Z')], { nextBefore: 'c1', counts: { unresolved: 2, resolved: 0, unresolvedSince: 2 } })
  }, { saved: '2026-11-29T00:00:00Z' })
  t.page.choose('since')
  await tick()
  t.page.showMore()
  t.page.showMore()
  await tick()
  const more = t.asked.filter((r) => r.path.includes('before='))
  expect(more).toHaveLength(1)
  expect(more[0]!.path).toContain('since=2026-11-29T00%3A00%3A00Z')
  expect(t.page.get().items.map((i) => i.id)).toEqual(['a', 'b'])
  expect(t.page.get().nextBefore).toBeNull()
})

it('a burst of problems frames causes one reload; an old version none', async () => {
  let loads = 0
  const t = setup(() => (loads++, reply([])))
  await tick()
  const before = loads
  t.push({ type: 'problems', version: 1, counts: { unresolved: 0, resolved: 0 } })
  for (let v = 2; v < 6; v++) t.push({ type: 'problems', version: v, counts: { unresolved: 0, resolved: 0 } })
  await tick()
  expect(loads - before).toBe(2)
})

it('reload reads the list again with the rows kept on screen; a resolved one is gone', async () => {
  let resolved = false
  const t = setup(() => reply(resolved ? [] : [item('a', '2026-11-30T10:00:00Z')]))
  await tick()
  expect(t.page.get().items.map((i) => i.id)).toEqual(['a'])
  resolved = true
  t.page.reload()
  expect(t.page.get().phase).toBe('ready')
  await tick()
  expect(t.page.get().items).toEqual([])
})

it('reads how a problem was resolved, and when an earlier one was, from the list', async () => {
  const t = setup((q) => reply(q.get('state') === 'resolved'
    ? [{ ...item('a', '2026-11-30T10:00:00Z'), state: 'resolved', resolved: { at: '2026-11-30T11:00:00Z', how: 'worked-again' }, reopenedAfter: '2026-11-29T08:00:00Z' }]
    : []))
  t.page.choose('resolved')
  await tick()
  expect(t.page.get().items[0]).toMatchObject({ resolved: { at: '2026-11-30T11:00:00Z', how: 'worked-again' }, reopenedAfter: '2026-11-29T08:00:00Z' })
})
