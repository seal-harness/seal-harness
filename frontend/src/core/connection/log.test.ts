import { createFakePorts } from './fakePorts'
import { createLogSink, LOG_WINDOW_MS } from './log'

function setup() {
  const fake = createFakePorts()
  const sent: { level: 'debug' | 'info' | 'warn'; msg: string }[] = []
  const sink = createLogSink({ clock: fake.ports.clock, send: (level, msg) => void sent.push({ level, msg }) })
  return { fake, sent, sink }
}

it('joins the lines of one window into a single request', () => {
  const { fake, sent, sink } = setup()
  // One failed reconnect reports its parts at once; they leave as one line.
  sink.log('warn', 'closed before open')
  sink.log('warn', 'retry in 500ms after 1 failure(s)')
  sink.log('info', 'connecting attempt=2')
  expect(sent).toHaveLength(0)
  fake.advance(LOG_WINDOW_MS)
  expect(sent).toHaveLength(1)
  expect(sent[0]!.msg).toBe('closed before open | retry in 500ms after 1 failure(s) | connecting attempt=2')
})

it('reports the worst level of the lines it joins', () => {
  const { fake, sent, sink } = setup()
  sink.log('info', 'a')
  sink.log('warn', 'b')
  sink.log('debug', 'c')
  fake.advance(LOG_WINDOW_MS)
  expect(sent[0]!.level).toBe('warn')
})

it('sends nothing for a window with no lines, and opens a new window per burst', () => {
  const { fake, sent, sink } = setup()
  fake.advance(10_000)
  expect(sent).toHaveLength(0)
  sink.log('info', 'first')
  fake.advance(LOG_WINDOW_MS)
  sink.log('info', 'second')
  fake.advance(LOG_WINDOW_MS)
  expect(sent.map((l) => l.msg)).toEqual(['first', 'second'])
})

it('flush sends what is waiting at once; dispose drops it', () => {
  const { fake, sent, sink } = setup()
  sink.log('info', 'urgent')
  sink.flush()
  expect(sent.map((l) => l.msg)).toEqual(['urgent'])
  // The flushed window leaves no second send behind.
  fake.advance(LOG_WINDOW_MS)
  expect(sent).toHaveLength(1)
  sink.log('info', 'never sent')
  sink.dispose()
  fake.advance(LOG_WINDOW_MS)
  expect(sent).toHaveLength(1)
})

it('a send that throws does not stop the next window', () => {
  const fake = createFakePorts()
  const sent: string[] = []
  let boom = true
  const sink = createLogSink({
    clock: fake.ports.clock,
    send: (_level, msg) => {
      if (boom) throw new Error('network')
      sent.push(msg)
    },
  })
  sink.log('info', 'lost')
  fake.advance(LOG_WINDOW_MS)
  boom = false
  sink.log('info', 'kept')
  fake.advance(LOG_WINDOW_MS)
  expect(sent).toEqual(['kept'])
})
