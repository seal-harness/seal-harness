import type { Result } from '../api/client'
import { createStore } from '../store'
import type { LiveConnection } from '../stream/live'
import type { ConnState } from '../connection/socket'
import type { Frame } from '../wire/stream'
import type { Lists } from '../wire/session'
import { createLiveLists } from './liveLists'

const empty: Lists = { tabSessions: [], recentSessions: [], archivedSessions: [], thinkingSessionIds: [], needsYouSessionIds: [] }
const tick = () => new Promise((r) => setTimeout(r))

it('follows lists frames without requests, and reloads once after a reconnect', async () => {
  let push!: (f: Frame) => void
  const state = createStore<ConnState>({ s: 'live' })
  const live = { onFrame: (fn: (f: Frame) => void) => ((push = fn), () => {}), state } as unknown as LiveConnection
  let loads = 0
  const lists = createLiveLists(async () => (loads++, { ok: true, value: empty }) as Result<Lists>, live)
  lists.follow()
  await tick()
  push({ type: 'lists', tabs: [], tabSessions: [], recentSessions: [], archivedSessions: [], thinkingSessionIds: ['x'], needsYouSessionIds: ['x'] } as unknown as Frame)
  expect(lists.get().data?.needsYouSessionIds).toEqual(['x'])
  expect(loads).toBe(1)
  state.set({ s: 'reconnecting', attempt: 1, nextTryAt: 0 } as ConnState)
  state.set({ s: 'live' })
  await tick()
  expect(loads).toBe(2)
})

it('a needs-you update moves its session; turns ending in a burst cause one reload', async () => {
  let push!: (f: Frame) => void
  const live = { onFrame: (fn: (f: Frame) => void) => ((push = fn), () => {}), state: createStore<ConnState>({ s: 'live' }) } as unknown as LiveConnection
  let loads = 0
  const lists = createLiveLists(async () => (loads++, { ok: true, value: empty }) as Result<Lists>, live)
  lists.follow()
  await tick()
  push({ type: 'activity', sessionId: 's1', activity: { kind: 'needs-you', questions: 1, approvals: 0 } } as Frame)
  expect(lists.get().data?.needsYouSessionIds).toEqual(['s1'])
  push({ type: 'activity', sessionId: 's1', activity: { kind: 'needs-you', questions: 0, approvals: 0 } } as Frame)
  expect(lists.get().data?.needsYouSessionIds).toEqual([])
  for (let i = 0; i < 5; i++) push({ type: 'activity', sessionId: 's1', activity: { kind: 'turn', turnId: 't', state: 'ended', outcome: 'completed' } } as Frame)
  await tick()
  await tick()
  expect(loads).toBe(3)
})

it('a change to the Problems list reloads once, so failed sessions are marked', async () => {
  let push!: (f: Frame) => void
  const live = { onFrame: (fn: (f: Frame) => void) => ((push = fn), () => {}), state: createStore<ConnState>({ s: 'live' }) } as unknown as LiveConnection
  let loads = 0
  const lists = createLiveLists(async () => (loads++, { ok: true, value: { ...empty, failedSessionIds: loads > 1 ? ['s1'] : [] } }) as Result<Lists>, live)
  lists.follow()
  await tick()
  push({ type: 'problems', version: 2, counts: { unresolved: 1, resolved: 0 } })
  await tick()
  expect(loads).toBe(2)
  expect(lists.get().data?.failedSessionIds).toEqual(['s1'])
})
