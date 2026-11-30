import { createFakePorts } from '../connection/fakePorts'
import { createLiveConnection } from '../stream/live'
import { createLastSeen } from './lastSeen'
import { createUnread } from './unread'

function setup(shown = new Set<string>()) {
  const f = createFakePorts()
  const live = createLiveConnection(f.ports, 'ws://gw/')
  const seen = createLastSeen(f.ports.sharedStore)
  const unread = createUnread(f.ports.sharedStore, seen, live, (id) => shown.has(id))
  unread.follow()
  f.lastSocket().open()
  const ended = (sessionId: string) => f.lastSocket().push({ type: 'activity', sessionId, activity: { kind: 'turn', turnId: 't', state: 'ended', outcome: 'completed' } })
  return { ...f, seen, unread, ended }
}

it('a session is unread after a turn of it ends, until it is seen at a newer entry', () => {
  const { seen, unread, ended } = setup()
  seen.markSeen('a', 'e1')
  expect(unread.isUnread('a')).toBe(false)
  let told = 0
  unread.subscribe(() => told++)
  ended('a')
  expect(unread.isUnread('a')).toBe(true)
  expect(told).toBe(1)
  seen.markSeen('a', 'e5')
  expect(unread.isUnread('a')).toBe(false)
  expect(told).toBe(2)
})

it('a session never seen is unread once a turn of it ends; one shown at the time is not', () => {
  const { unread, ended } = setup(new Set(['open']))
  ended('new')
  ended('open')
  expect(unread.isUnread('new')).toBe(true)
  expect(unread.isUnread('open')).toBe(false)
  expect(unread.isUnread('other')).toBe(false)
})

it('other tabs and a reload read the same note', () => {
  const { ports, seen, ended } = setup()
  seen.markSeen('a', 'e1')
  ended('a')
  const again = createUnread(ports.sharedStore, createLastSeen(ports.sharedStore), createLiveConnection(ports, 'ws://gw/'), () => false)
  expect(again.isUnread('a')).toBe(true)
})

it('a running turn changes nothing', () => {
  const { unread, lastSocket } = setup()
  lastSocket().push({ type: 'activity', sessionId: 'a', activity: { kind: 'turn', turnId: 't', state: 'running' } })
  expect(unread.isUnread('a')).toBe(false)
})
