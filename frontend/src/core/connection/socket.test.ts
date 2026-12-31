import { createFakePorts } from './fakePorts'
import { createStreamSocket } from './socket'
import { onSignedOut } from '../auth/signedOut'

const heartbeat = { type: 'heartbeat' }

function setup() {
  const fake = createFakePorts()
  const sock = createStreamSocket(fake.ports, 'ws://gw/stream')
  return { ...fake, sock }
}

it('goes live on open and passes on usable frames only', () => {
  const t = setup()
  const frames: string[] = []
  t.sock.onFrame((f) => frames.push(f.type))
  expect(t.sock.state.get()).toEqual({ s: 'connecting' })
  expect(t.sock.send('x')).toBe(false)
  t.lastSocket().open()
  expect(t.sock.state.get()).toEqual({ s: 'live' })
  t.lastSocket().push('{"type":"brand-new"}')
  t.lastSocket().push('garbage')
  t.lastSocket().push(heartbeat)
  expect(frames).toEqual(['heartbeat'])
  expect(t.sock.send('x')).toBe(true)
})

it('reconnects after drops with a delay that grows to its cap, and resets after a good frame', () => {
  const t = setup()
  const delays: number[] = []
  for (let i = 0; i < 8; i++) {
    t.lastSocket().drop()
    const st = t.sock.state.get()
    if (st.s !== 'reconnecting') throw new Error(st.s)
    delays.push(st.nextTryAt - t.ports.clock.now())
    const before = t.sockets.length
    t.advance(st.nextTryAt - t.ports.clock.now() - 1)
    expect(t.sockets.length).toBe(before)
    t.advance(1)
    expect(t.sockets.length).toBe(before + 1)
  }
  // A server that stays down is retried every 15 s, not every 5 s.
  expect(delays).toEqual([500, 1000, 2000, 4000, 8000, 15_000, 15_000, 15_000])

  t.lastSocket().open()
  t.lastSocket().push(heartbeat)
  t.lastSocket().drop()
  expect(t.sock.state.get()).toMatchObject({ attempt: 1, nextTryAt: t.ports.clock.now() + 500 })
})

it('gives up on a socket that does not open in time', () => {
  const t = setup()
  t.advance(29_999)
  expect(t.sockets).toHaveLength(1)
  t.advance(1)
  expect(t.sockets[0]!.closed).toBe(true)
  t.advance(500)
  expect(t.sockets).toHaveLength(2)
})

it('keeps a socket that hears heartbeats and replaces one that falls silent', () => {
  const t = setup()
  t.lastSocket().open()
  for (let i = 0; i < 20; i++) {
    t.advance(30_000)
    t.lastSocket().push(heartbeat)
  }
  expect(t.sockets).toHaveLength(1)
  t.advance(89_999)
  expect(t.sockets[0]!.closed).toBe(false)
  t.advance(1)
  expect(t.sockets[0]!.closed).toBe(true)
  expect(t.sock.state.get().s).toBe('reconnecting')
  // The abandoned socket's late close doesn't schedule a second attempt.
  t.sockets[0]!.drop()
  t.advance(500)
  expect(t.sockets).toHaveLength(2)
  t.advance(60_000)
  expect(t.sockets).toHaveLength(3) // the new one never opened: deadline, then retry
})

it('stays closed after close', () => {
  const t = setup()
  t.lastSocket().open()
  t.sock.close()
  expect(t.sock.state.get()).toEqual({ s: 'closed' })
  t.sockets[0]!.drop()
  t.advance(600_000)
  expect(t.sockets).toHaveLength(1)
})

it('a socket closed before it opened hints that sign-in may be lost; a drop after opening does not', () => {
  let hints = 0
  const stop = onSignedOut(() => hints++)
  const t = setup()
  t.lastSocket().drop()
  expect(hints).toBe(1)
  t.advance(60_000)
  t.lastSocket().open()
  t.lastSocket().drop()
  expect(hints).toBe(1)
  stop()
})
