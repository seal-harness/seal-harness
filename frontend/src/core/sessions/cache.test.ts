import { createFakePorts } from '../connection/fakePorts'
import type { HttpRequest, HttpResponse } from '../ports'
import { createLiveConnection } from '../stream/live'
import { openTranscript } from '../transcript/session'
import type { WireEntry } from '../wire/entry'
import { createSessionCache, entryBytes, type CachedSession } from './cache'

function fake(size: number) {
  const s = { activated: 0, size, activate: () => void s.activated++, entries: (): readonly WireEntry[] => [] }
  return s
}

const made = () => {
  const all = new Map<string, ReturnType<typeof fake>>()
  const sizes: Record<string, number> = {}
  const cache = createSessionCache((id) => {
    const s = fake(sizes[id] ?? 10)
    all.set(id, s)
    return s
  }, { budgetBytes: 100, sizeOf: (s: CachedSession & { size: number }) => s.size })
  return { cache, all, sizes }
}

it('opening a session again gives the same one and lets it take the focus back', () => {
  const { cache } = made()
  const a = cache.open('a')
  cache.open('b')
  expect(a.activated).toBe(0)
  expect(cache.open('a')).toBe(a)
  expect(a.activated).toBe(1)
  expect(cache.openId()).toBe('a')
})

it('beyond the budget drops the least recently opened, never the open one', () => {
  const { cache, sizes } = made()
  sizes.a = 40; sizes.b = 40; sizes.c = 40
  cache.open('a')
  cache.open('b')
  cache.open('a')
  cache.open('c')
  expect(cache.held()).toEqual(['a', 'c'])
  sizes.big = 500
  cache.open('big')
  expect(cache.held()).toEqual(['big'])
})

it('measures entries by their size, once each', () => {
  const e = { id: '1', timestamp: '', direction: 'request', payload: { t: 'x'.repeat(100) }, harness: null, model: null, convLen: null, channel: null, userId: null, internal: null, raw: '' } as const
  expect(entryBytes(e)).toBeGreaterThan(200)
  expect(entryBytes(e)).toBe(entryBytes(e))
})

const said = (id: string, text: string) => ({
  id, timestamp: '2026-11-30T14:02:00Z', direction: 'request',
  payload: { messages: [{ role: 'user', content: [{ type: 'text', text }] }] },
  harness: null, model: null, convLen: null, channel: null, userId: null, internal: null, raw: '',
})

describe('with transcripts', () => {
  function setup() {
    const f = createFakePorts()
    const held = new Map<string, (r: HttpResponse) => void>()
    const asked: string[] = []
    f.ports.http = (req: HttpRequest) => new Promise((resolve) => {
      const path = req.path.split('?')[0]!
      asked.push(path)
      held.set(path, resolve)
    })
    const live = createLiveConnection(f.ports, 'ws://gw/')
    const socket = f.lastSocket()
    socket.open()
    const cache = createSessionCache((id, isOpen) => openTranscript(f.ports, id, live, isOpen))
    const settle = async () => { await new Promise((d) => setTimeout(d)); f.flushFrames() }
    const focusedOn = () => socket.sent.map((m) => JSON.parse(m) as { sessionId?: string; since?: string }).filter((m) => m.sessionId).pop()
    return { cache, held, asked, settle, focusedOn }
  }

  it('switching back shows the held messages at once, with no new load, and focuses from the newest entry', async () => {
    const { cache, held, asked, settle, focusedOn } = setup()
    const a = cache.open('a')
    held.get('/api/sessions/a/transcript')!({ status: 200, body: [said('1', 'hello a')] })
    await settle()
    cache.open('b')
    held.get('/api/sessions/b/transcript')!({ status: 200, body: [] })
    await settle()
    expect(focusedOn()?.sessionId).toBe('b')
    const again = cache.open('a')
    expect(again).toBe(a)
    const v = again.get()
    expect(v.phase === 'ready' && v.rows.map((r) => ('text' in r ? r.text : r.kind))).toEqual(['hello a'])
    expect(asked.filter((p) => p === '/api/sessions/a/transcript')).toHaveLength(1)
    expect(focusedOn()).toMatchObject({ sessionId: 'a', since: '1' })
  })

  it('a load that ends after moving on does not take the focus', async () => {
    const { cache, held, settle, focusedOn } = setup()
    cache.open('a')
    cache.open('b')
    held.get('/api/sessions/b/transcript')!({ status: 200, body: [] })
    await settle()
    held.get('/api/sessions/a/transcript')!({ status: 200, body: [said('1', 'late')] })
    await settle()
    expect(focusedOn()?.sessionId).toBe('b')
  })
})
