import { createFakePorts } from '../connection/fakePorts'
import { createLiveConnection } from '../stream/live'
import type { HttpRequest, HttpResponse } from '../ports'
import { resetRenderersForTests } from './rows'
import { drawKey, openTranscript } from './session'

const said = (id: string, text: string) => ({
  id,
  timestamp: '2026-11-30T14:02:00Z',
  direction: 'request',
  payload: { messages: [{ role: 'user', content: [{ type: 'text', text }] }] },
  harness: null,
  model: null,
  convLen: null,
  channel: null,
  userId: null,
  internal: null,
  raw: '',
})

/** Ports whose HTTP replies are released by the test, per path. */
function heldPorts() {
  const fake = createFakePorts()
  const held = new Map<string, (r: HttpResponse) => void>()
  fake.ports.http = (req: HttpRequest) => new Promise((resolve) => held.set(req.path.split('?')[0]!, resolve))
  const answer = (path: string, body: unknown, status = 200) => held.get(path)!({ status, body })
  /** Lets replies arrive, then draws a frame. */
  const settle = async () => {
    await new Promise((done) => setTimeout(done))
    fake.flushFrames()
  }
  return { ...fake, answer, settle }
}

/** A transcript with a live connection whose socket never opens. */
const quiet = (ports: Parameters<typeof openTranscript>[0], id: string) => openTranscript(ports, id, createLiveConnection(ports, 'ws://gw/'))

function texts(t: ReturnType<typeof openTranscript>): string[] {
  const v = t.get()
  return v.phase === 'ready' ? v.rows.map((r) => (r.kind === 'message' ? r.text : r.kind)) : []
}

beforeEach(() => resetRenderersForTests())

it('two sessions answered in reverse order each keep their own messages', async () => {
  const { ports, answer, settle } = heldPorts()
  const a = quiet(ports, 'a')
  const b = quiet(ports, 'b')
  answer('/api/sessions/b/transcript', [said('0', 'for b')])
  await settle()
  answer('/api/sessions/a/transcript', [said('0', 'for a')])
  await settle()
  expect(texts(a)).toEqual(['for a'])
  expect(texts(b)).toEqual(['for b'])
})

it('is loading until the first answer, then empty when the session has no messages', async () => {
  const { ports, answer, settle } = heldPorts()
  const t = quiet(ports, 'a')
  expect(t.get()).toEqual({ phase: 'loading' })
  answer('/api/sessions/a/transcript', [])
  await settle()
  expect(t.get()).toEqual({ phase: 'ready', rows: [], older: 'start', gap: 'none', replaced: new Map() })
})

it('a damaged body ends as failed, Try again loads again, and a later damaged body changes no rows', async () => {
  const { ports, answer, settle } = heldPorts()
  const t = quiet(ports, 'a')
  answer('/api/sessions/a/transcript', '<html>proxy error</html>')
  await settle()
  expect(t.get()).toMatchObject({ phase: 'failed' })

  t.retry()
  expect(t.get()).toEqual({ phase: 'loading' })
  answer('/api/sessions/a/transcript', [said('0', 'hello')])
  await settle()
  const shown = t.get()
  expect(texts(t)).toEqual(['hello'])

  t.retry()
  answer('/api/sessions/a/transcript', { not: 'a list' })
  await settle()
  expect(t.get()).toBe(shown)
})

describe('live', () => {
  const reply = (id: string, text: string) => ({ ...said(id, ''), direction: 'response', timestamp: id === 'streaming' ? '' : '2026-11-30T14:03:00Z', payload: { content: [{ type: 'text', text }] } })

  async function opened() {
    const fake = heldPorts()
    const live = createLiveConnection(fake.ports, 'ws://gw/')
    fake.lastSocket().open()
    const t = openTranscript(fake.ports, 'a', live)
    fake.answer('/api/sessions/a/transcript', [said('0', 'hello')])
    await fake.settle()
    const push = (frame: unknown) => {
      fake.lastSocket().push(frame)
      fake.flushFrames()
    }
    return { ...fake, t, push }
  }
  const rows = (t: ReturnType<typeof openTranscript>) => {
    const v = t.get()
    return v.phase === 'ready' ? v.rows.map((r) => [r.key, r.kind === 'message' ? r.text : r.kind, r.streaming]) : v.phase
  }

  it('streams the session after its first load, replaying from the newest loaded entry', async () => {
    const { lastSocket } = await opened()
    expect(lastSocket().sent.map((m) => JSON.parse(m))).toEqual([{ op: 'focus', sessionId: 'a', since: '0' }])
  })

  it('a reply grows under one key while it is written, then the finished entry takes its place, without a reload', async () => {
    const { t, push, requests } = await opened()
    const sent = requests.length
    push({ type: 'entry-update', sessionId: 'a', entry: reply('streaming', 'Rec') })
    push({ type: 'entry-update', sessionId: 'a', entry: reply('streaming', 'Received') })
    expect(rows(t)).toEqual([['0-user', 'hello', false], ['live-1', 'Received', true]])
    push({ type: 'entry', sessionId: 'a', entry: reply('1', 'Received it') })
    expect(rows(t)).toEqual([['0-user', 'hello', false], ['1', 'Received it', false]])
    expect(requests.length).toBe(sent)
  })

  it('the finished reply is drawn under the key the reply had while it was written', async () => {
    const { t, push } = await opened()
    push({ type: 'entry-update', sessionId: 'a', entry: reply('streaming', 'Received') })
    push({ type: 'entry', sessionId: 'a', entry: reply('1', 'Received it') })
    const v = t.get()
    if (v.phase !== 'ready') throw new Error(v.phase)
    expect(v.rows.map((r) => drawKey(r, v.replaced))).toEqual(['0-user', 'live-1'])
  })
})

describe('earlier messages', () => {
  const many = (from: number, n: number) => Array.from({ length: n }, (_, i) => said(String(from + i), `m${from + i}`))

  async function full() {
    const fake = heldPorts()
    const calls: string[] = []
    const held = fake.ports.http
    fake.ports.http = (req) => {
      calls.push(req.path)
      return held(req)
    }
    const live = createLiveConnection(fake.ports, 'ws://gw/')
    const t = openTranscript(fake.ports, 'a', live)
    fake.answer('/api/sessions/a/transcript', many(100, 50))
    await fake.settle()
    return { ...fake, t, calls }
  }
  const older = (t: ReturnType<typeof openTranscript>) => {
    const v = t.get()
    return v.phase === 'ready' ? v.older : v.phase
  }

  it('a first load that is not full is the start of the session', async () => {
    const { ports, answer, settle } = heldPorts()
    const t = quiet(ports, 'a')
    answer('/api/sessions/a/transcript', many(0, 3))
    await settle()
    expect(older(t)).toBe('start')
  })

  it('a first load Seal says has more before it is not the start, even when it is not full', async () => {
    const { ports, settle } = heldPorts()
    const answers: ((r: HttpResponse) => void)[] = []
    ports.http = () => new Promise((resolve) => answers.push(resolve))
    const t = quiet(ports, 'a')
    // Entries Seal does not show (e.g. its own steps) can make the newest page short.
    answers[0]!({ status: 200, body: many(5, 49), hasMore: true })
    await settle()
    expect(older(t)).toBe('more')
  })

  it('a full first load Seal says has nothing before it is the start', async () => {
    const { ports, settle } = heldPorts()
    const answers: ((r: HttpResponse) => void)[] = []
    ports.http = () => new Promise((resolve) => answers.push(resolve))
    const t = quiet(ports, 'a')
    answers[0]!({ status: 200, body: many(0, 50), hasMore: false })
    await settle()
    expect(older(t)).toBe('start')
  })

  it('a full first load may have more before it; loading them puts them first and reaches the start', async () => {
    const { t, answer, settle, calls } = await full()
    expect(older(t)).toBe('more')
    t.loadOlder()
    expect(older(t)).toBe('loading')
    t.loadOlder()
    expect(calls).toEqual(['/api/sessions/a/transcript?limit=50', '/api/sessions/a/transcript'])
    answer('/api/sessions/a/transcript', many(0, 150))
    await settle()
    expect(older(t)).toBe('start')
    const shown = texts(t)
    expect(shown).toHaveLength(150)
    expect(shown[0]).toBe('m0')
    expect(shown[100]).toBe('m100')
  })

  it('a failed load keeps the rows as they were and can be tried again', async () => {
    const { t, answer, settle } = await full()
    const before = t.get()
    t.loadOlder()
    answer('/api/sessions/a/transcript', 'oops', 500)
    await settle()
    expect(older(t)).toBe('failed')
    expect(t.get().phase === 'ready' && t.get()).toMatchObject({ rows: before.phase === 'ready' ? before.rows : [] })
    t.loadOlder()
    expect(older(t)).toBe('loading')
  })
})

it('shows that missed updates are loading, then the missed messages in order', async () => {
  const { ports, answer, settle, lastSocket } = heldPorts()
  const t = quiet(ports, 'a')
  answer('/api/sessions/a/transcript', [said('0', 'first')])
  await settle()
  lastSocket().open()
  lastSocket().push({ type: 'entry', sessionId: 'a', entry: said('3', 'fourth') })
  lastSocket().push({ type: 'replay-end', sessionId: 'a', lastReplayedEntryId: '3', resync: true })
  await settle()
  expect(t.get()).toMatchObject({ phase: 'ready', gap: 'loading' })
  answer('/api/sessions/a/transcript', [said('0', 'first'), said('1', 'second'), said('2', 'third'), said('3', 'fourth')], 500)
  answer('/api/sessions/a/state', { turn: null })
  await settle()
  expect(t.get()).toMatchObject({ gap: 'failed' })
  t.retryGap()
  answer('/api/sessions/a/transcript', [said('0', 'first'), said('1', 'second'), said('2', 'third'), said('3', 'fourth')])
  answer('/api/sessions/a/state', { turn: null })
  await settle()
  expect(t.get()).toMatchObject({ gap: 'none' })
  expect(texts(t)).toEqual(['first', 'second', 'third', 'fourth'])
})

it("shows Seal's notice where it came, between the messages, as Seal's", async () => {
  const { ports, answer, settle, lastSocket } = heldPorts()
  const t = quiet(ports, 'a')
  answer('/api/sessions/a/transcript', [said('0', 'first')])
  await settle()
  lastSocket().open()
  lastSocket().push({ type: 'entry', sessionId: 'a', entry: { id: 'adoption-builder', role: 'assistant', content: 'pinned host key for machine "builder".' } })
  lastSocket().push({ type: 'entry', sessionId: 'a', entry: { ...said('1', ''), direction: 'response', payload: { content: [{ type: 'text', text: 'second' }] } } })
  await settle()
  expect(texts(t)).toEqual(['first', 'pinned host key for machine "builder".', 'second'])
  const v = t.get()
  expect(v.phase === 'ready' && v.rows[1]).toMatchObject({ kind: 'message', from: 'seal', sender: 'Seal', key: 'notice-adoption-builder' })
})
