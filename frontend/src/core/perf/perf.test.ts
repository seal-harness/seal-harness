import { createStore } from '../store'
import type { KeyValuePort } from '../ports'
import { createPerf, isPerfToggle, parseServerTiming, PERF_KEY, perfGroups, perfReport, restorePerf, routeName, summary, togglePerf } from './perf'

function clock() {
  let t = 0
  return { now: () => t, advance: (ms: number) => { t += ms } }
}

function memoryStore(): KeyValuePort & { data: Map<string, string> } {
  const data = new Map<string, string>()
  return { data, get: (k) => data.get(k) ?? null, set: (k, v) => { data.set(k, v) }, remove: (k) => { data.delete(k) } }
}

it('records nothing while off, and tells no one', () => {
  const c = clock()
  const p = createPerf({ now: c.now })
  const heard = vi.fn()
  p.subscribe(heard)
  const done = p.begin('transcript.load')
  c.advance(5)
  done(3)
  p.record('server.GET /api/lists', 7)
  expect(p.get().operations.size).toBe(0)
  expect(heard).not.toHaveBeenCalled()
})

it('a measurement while off is one shared do-nothing function', () => {
  const p = createPerf({ now: () => 0 })
  expect(p.begin('a')).toBe(p.begin('b'))
})

it('while on, a measured region keeps its time, count and details, newest first', () => {
  const c = clock()
  const p = createPerf({ now: c.now })
  p.setEnabled(true)
  const first = p.begin('transcript.load')
  c.advance(12.345)
  first(50, { session: 's1' })
  const second = p.begin('transcript.load')
  c.advance(3)
  second()
  expect(p.get().operations.get('transcript.load')).toEqual([{ durMs: 3 }, { durMs: 12.35, count: 50, meta: { session: 's1' } }])
})

it('each operation keeps only its newest samples', () => {
  const p = createPerf({ now: () => 0, capacity: 4 })
  p.setEnabled(true)
  for (let i = 1; i <= 10; i++) p.record('stream.frame', i)
  expect(p.get().operations.get('stream.frame')!.map((s) => s.durMs)).toEqual([10, 9, 8, 7])
})

it('keeps a bounded number of operations, dropping the one heard from longest ago', () => {
  const p = createPerf({ now: () => 0, maxOperations: 3 })
  p.setEnabled(true)
  p.record('a', 1)
  p.record('b', 1)
  p.record('c', 1)
  p.record('a', 2)
  p.record('d', 1)
  expect([...p.get().operations.keys()].sort()).toEqual(['a', 'c', 'd'])
})

it('turning it off forgets the samples; get() is the same object until something changes', () => {
  const p = createPerf({ now: () => 0 })
  p.setEnabled(true)
  p.record('a', 1)
  const snap = p.get()
  expect(p.get()).toBe(snap)
  p.setEnabled(false)
  expect(p.get()).toEqual({ enabled: false, operations: new Map() })
  p.setEnabled(true)
  expect(p.get().operations.size).toBe(0)
})

it('the setting is kept under the old name, so an earlier choice carries over; samples use the finer clock', () => {
  const store = memoryStore()
  store.set(PERF_KEY, '1')
  expect(PERF_KEY).toBe('seal.perf')
  const p = createPerf({ now: () => 0 })
  let t = 100
  restorePerf(p, { clock: { now: () => 0, precise: () => t, setTimer: () => () => {} }, sharedStore: { ...store, onChange: () => () => {} } })
  expect(p.enabled()).toBe(true)
  const done = p.begin('a')
  t = 107.5
  done()
  expect(p.get().operations.get('a')).toEqual([{ durMs: 7.5 }])
  togglePerf(p, store)
  expect(p.enabled()).toBe(false)
  expect(store.data.has(PERF_KEY)).toBe(false)
  togglePerf(p, store)
  expect(store.get(PERF_KEY)).toBe('1')
})

it('toggling still works when the setting cannot be stored', () => {
  const p = createPerf({ now: () => 0 })
  togglePerf(p, { get: () => null, set: () => { throw new Error('full') }, remove: () => {} })
  expect(p.enabled()).toBe(true)
})

it('Ctrl or Cmd with Shift and P toggles; Alt keys are left alone', () => {
  const k = (key: string, m: Partial<{ ctrlKey: boolean; metaKey: boolean; shiftKey: boolean; altKey: boolean }>) =>
    ({ key, ctrlKey: false, metaKey: false, shiftKey: false, altKey: false, ...m })
  expect(isPerfToggle(k('P', { ctrlKey: true, shiftKey: true }))).toBe(true)
  expect(isPerfToggle(k('p', { metaKey: true, shiftKey: true }))).toBe(true)
  expect(isPerfToggle(k('P', { shiftKey: true }))).toBe(false)
  expect(isPerfToggle(k('p', { ctrlKey: true }))).toBe(false)
  expect(isPerfToggle(k('P', { ctrlKey: true, shiftKey: true, altKey: true }))).toBe(false)
  expect(isPerfToggle(k('ArrowDown', { altKey: true }))).toBe(false)
})

it('names a request by its route, not by the session or item it is about', () => {
  expect(routeName('GET', '/api/sessions/20261130-183333-627/transcript?limit=50')).toBe('GET /api/sessions/:id/transcript')
  expect(routeName('POST', '/api/sessions/new')).toBe('POST /api/sessions/new')
  expect(routeName('POST', '/api/sessions/a%2Fb/questions/q1/answer')).toBe('POST /api/sessions/:id/questions/:id/answer')
  expect(routeName('GET', '/api/providers/ollama/models/llama3/context')).toBe('GET /api/providers/:id/models/:id/context')
  expect(routeName('PUT', '/api/agents/default')).toBe('PUT /api/agents/default')
})

it("reads the server's own phase timings", () => {
  expect(parseServerTiming('tt;dur=42;desc="total", fr;dur=3;desc="file-read", src;desc="conv+entries", n;desc="127"')).toEqual([
    { name: 'tt', dur: 42, desc: 'total' },
    { name: 'fr', dur: 3, desc: 'file-read' },
    { name: 'src', desc: 'conv+entries' },
    { name: 'n', desc: '127' },
  ])
  expect(parseServerTiming('a;desc="x, y";dur=1,,b')).toEqual([{ name: 'a', desc: 'x, y', dur: 1 }, { name: 'b' }])
  expect(parseServerTiming('')).toEqual([])
})

it('recordServerTiming files each phase under the operation, with the source and entry count', () => {
  const p = createPerf({ now: () => 0 })
  p.setEnabled(true)
  p.recordServerTiming('tt;dur=42;desc="total", pr;dur=18;desc="parse", src;desc="conv+entries", n;desc="127"', 'transcript')
  const ops = p.get().operations
  expect(ops.get('server.transcript.total')).toEqual([{ durMs: 42, count: 127, meta: { source: 'conv+entries' } }])
  expect(ops.get('server.transcript.parse')).toEqual([{ durMs: 18, count: 127, meta: { source: 'conv+entries' } }])
})

it('groups operations by their first word in a fixed order, and sums up each', () => {
  const ops = new Map([
    ['zzz', [{ durMs: 1 }]],
    ['render.transcript.commit', [{ durMs: 2 }]],
    ['server.GET /api/lists', [{ durMs: 9 }, { durMs: 1 }, { durMs: 5 }]],
    ['transcript.load', [{ durMs: 4, count: 50 }]],
  ])
  expect(perfGroups(ops).map((g) => [g.label, g.operations.map((o) => o.name)])).toEqual([
    ['Transcript', ['transcript.load']],
    ['Server', ['server.GET /api/lists']],
    ['Render', ['render.transcript.commit']],
    ['Other', ['zzz']],
  ])
  expect(summary(ops.get('server.GET /api/lists')!)).toEqual({ last: 9, median: 5, max: 9, samples: 3 })
  const report = perfReport({ enabled: true, operations: ops })
  expect(report).toContain('## Server')
  expect(report).toContain('server.GET /api/lists: last=9 med=5 max=9 (3 samples)')
  expect(report).toContain('transcript.load: last=4 med=4 max=4 (1 samples) n=50')
  expect(perfReport({ enabled: true, operations: new Map() })).toBe('No samples yet.')
})

it('is a store a page can follow', () => {
  const p = createPerf({ now: () => 0 })
  const s = createStore(0)
  expect(typeof p.subscribe).toBe(typeof s.subscribe)
  const heard = vi.fn()
  const off = p.subscribe(heard)
  p.setEnabled(true)
  p.record('a', 1)
  off()
  p.record('a', 2)
  expect(heard).toHaveBeenCalledTimes(2)
})
