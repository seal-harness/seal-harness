import { createFakePorts } from '../connection/fakePorts'
import { createLiveConnection } from './live'

const entry = (id: string, direction: 'request' | 'response', text: string) => ({
  id,
  timestamp: '',
  direction,
  payload: { content: [{ type: 'text', text }] },
  harness: null,
  model: null,
  channel: null,
  userId: null,
  internal: null,
  convLen: null,
  raw: '',
})

function setup() {
  const fake = createFakePorts()
  const live = createLiveConnection(fake.ports, 'ws://gw/stream')
  return { ...fake, live }
}

it('focuses the open session, and again after a reconnect from the newest entry', () => {
  const t = setup()
  const s = t.live.openSession('s1', '4')
  t.lastSocket().open()
  expect(t.lastSocket().sent.map((m) => JSON.parse(m))).toEqual([{ op: 'focus', sessionId: 's1', since: '4' }])

  t.lastSocket().push({ type: 'entry', sessionId: 's1', entry: entry('5', 'request', 'hi') })
  t.lastSocket().drop()
  t.advance(250)
  t.lastSocket().open()
  expect(JSON.parse(t.lastSocket().sent[0]!)).toEqual({ op: 'focus', sessionId: 's1', since: '5' })
  t.flushFrames()
  expect(s.get().entries.map((e) => e.id)).toEqual(['5'])
})

it('publishes many frames once per drawn frame, and nothing for other sessions', () => {
  const t = setup()
  const s = t.live.openSession('s1')
  t.live.addEntries('s1', [entry('0', 'request', 'hi')])
  t.flushFrames()
  const first = s.get().entries[0]
  let publishes = 0
  s.subscribe(() => publishes++)
  t.lastSocket().open()

  t.lastSocket().push({ type: 'entry', sessionId: 's2', entry: entry('9', 'request', 'elsewhere') })
  t.lastSocket().push({ type: 'something-new', sessionId: 's1' })
  expect(t.pendingFrames()).toBe(0)

  let text = ''
  for (let i = 0; i < 50; i++) {
    text += 'x'
    t.lastSocket().push({ type: 'entry-update', sessionId: 's1', entry: entry('streaming', 'response', text) })
  }
  expect(publishes).toBe(0)
  t.flushFrames()
  expect(publishes).toBe(1)
  expect(s.get().live?.text).toBe(text)
  expect(s.get().entries[0]).toBe(first)
})
