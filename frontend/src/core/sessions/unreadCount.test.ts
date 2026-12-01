import { createFakePorts } from '../connection/fakePorts'
import type { LiveConnection } from '../stream/live'
import type { Frame } from '../wire/stream'
import { createLastSeen } from './lastSeen'
import { createUnreadCounts } from './unreadCount'

const ended = (sessionId: string) => ({ type: 'activity', sessionId, activity: { kind: 'turn', turnId: 't', state: 'ended', outcome: 'completed' } }) as Frame

it('counts the turns that ended in a session out of sight, until the session is seen', () => {
  let listener: ((f: Frame) => void) | null = null
  const push = (f: Frame) => listener?.(f)
  const live = { onFrame: (fn: (f: Frame) => void) => ((listener = fn), () => { listener = null }) } as unknown as LiveConnection
  const seen = createLastSeen(createFakePorts().ports.sharedStore)
  let shown = 'open'
  const counts = createUnreadCounts(live, seen, (id) => id === shown)
  const stop = counts.follow()
  push(ended('a'))
  push(ended('a'))
  push(ended('open'))
  push({ type: 'activity', sessionId: 'a', activity: { kind: 'turn', turnId: 't', state: 'running', outcome: null } } as Frame)
  expect(counts.get()).toEqual({ a: 2 })
  shown = 'a'
  seen.markSeen('a', '7')
  expect(counts.get()).toEqual({})
  shown = 'open'
  push(ended('a'))
  expect(counts.get()).toEqual({ a: 1 })
  stop()
  push(ended('a'))
  expect(counts.get()).toEqual({ a: 1 })
})
