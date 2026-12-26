import { createFakePorts } from '../connection/fakePorts'
import type { Ports } from '../ports'
import { createLiveConnection } from './live'

const HOUR = 3_600_000

/** Runs a connected app with nothing clicked and counts what leaves it. */
function idleTraffic(start: (ports: Ports) => void) {
  const t = createFakePorts()
  start(t.ports)
  const sock = t.lastSocket()
  sock.open()
  for (let elapsed = 0; elapsed < 2 * HOUR; elapsed += 30_000) {
    t.advance(30_000)
    sock.push({ type: 'heartbeat' })
    t.flushFrames()
  }
  return { requests: t.requests.length, sockets: t.sockets.length, sent: sock.sent.length }
}

const app = (ports: Ports) => createLiveConnection(ports, 'ws://gw/stream').openSession('s1')

it('an idle, connected app sends no data requests', () => {
  expect(idleTraffic(app)).toEqual({ requests: 0, sockets: 1, sent: 1 })
})

it('the check catches a request that repeats', () => {
  const polling = (ports: Ports) => {
    app(ports)
    const poll = () => {
      void ports.http({ method: 'GET', path: '/api/lists' })
      ports.clock.setTimer(60_000, poll)
    }
    ports.clock.setTimer(60_000, poll)
  }
  expect(idleTraffic(polling).requests).toBeGreaterThan(0)
})
