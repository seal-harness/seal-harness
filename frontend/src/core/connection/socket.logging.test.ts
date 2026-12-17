import { createFakePorts } from './fakePorts'
import { createStreamSocket } from './socket'
import { createLogSink, LOG_WINDOW_MS } from './log'

const heartbeat = { type: 'heartbeat' }

/**
 * The socket reports through a sink the page gives it, so a test can read
 * what one burst of trouble reports without waiting a window.
 */
function setup() {
  const fake = createFakePorts()
  const sent: { level: 'debug' | 'info' | 'warn'; msg: string }[] = []
  const sink = createLogSink({ clock: fake.ports.clock, send: (level, msg) => void sent.push({ level, msg }) })
  const sock = createStreamSocket(fake.ports, 'ws://gw/stream', {}, sink)
  return { ...fake, sock, sent }
}

it('a server that stays down sends one log a cycle, not one per line', () => {
  const t = setup()
  // The server never answers: each socket is closed before it opens.
  for (let i = 0; i < 3; i++) {
    t.lastSocket().drop()
    t.advance(LOG_WINDOW_MS)
    expect(t.sent).toHaveLength(i + 1)
    // Let the retry fire, so the next cycle starts a fresh attempt.
    t.advance(15_000)
  }
  expect(t.sent).toHaveLength(3)
  // The one line of a cycle still says everything the three used to.
  expect(t.sent[2]!.msg).toContain('closed')
  expect(t.sent[2]!.msg).toContain('retrying in')
  expect(t.sent[2]!.msg).toContain('attempt 3')
  expect(t.sent[2]!.level).toBe('warn')
})

it('a healthy connection reports a frame without a request per frame', () => {
  const t = setup()
  t.lastSocket().open()
  t.lastSocket().push(heartbeat)
  t.lastSocket().push(heartbeat)
  t.advance(LOG_WINDOW_MS)
  // Opening said its piece; heartbeats are not logged, so nothing more came.
  expect(t.sent).toHaveLength(1)
  expect(t.sent[0]!.msg).toContain('open after')
})
