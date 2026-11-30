import { createFakePorts } from '../connection/fakePorts'
import { createLiveConnection } from '../stream/live'
import type { HttpRequest, HttpResponse } from '../ports'
import { resetRenderersForTests } from './rows'
import { openTranscript } from './session'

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
  return v.phase === 'ready' ? v.rows.map((r) => r.text) : []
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
  expect(t.get()).toEqual({ phase: 'ready', rows: [] })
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
    return v.phase === 'ready' ? v.rows.map((r) => [r.key, r.text, r.streaming]) : v.phase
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
})
