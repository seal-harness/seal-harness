import type { Result } from '../api/client'
import { createStore } from '../store'
import type { LiveConnection } from '../stream/live'
import type { ConnState } from '../connection/socket'
import type { Frame } from '../wire/stream'
import type { Lists } from '../wire/session'
import { createLiveLists } from './liveLists'

const empty: Lists = { tabSessions: [], recentSessions: [], workingSessionIds: [], needsYouSessionIds: [] }
const tick = () => new Promise((r) => setTimeout(r))

it('follows lists frames without requests, and reloads once after a reconnect', async () => {
  let push!: (f: Frame) => void
  const state = createStore<ConnState>({ s: 'live' })
  const live = { onFrame: (fn: (f: Frame) => void) => ((push = fn), () => {}), state } as unknown as LiveConnection
  let loads = 0
  const lists = createLiveLists(async () => (loads++, { ok: true, value: empty }) as Result<Lists>, live)
  lists.follow()
  await tick()
  push({ type: 'lists', tabs: [], tabSessions: [], recentSessions: [], workingSessionIds: ['x'], needsYouSessionIds: ['x'] } as unknown as Frame)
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

it('the lists Seal sends after a failed turn mark the session failed, without a reload', async () => {
  let push!: (f: Frame) => void
  const live = { onFrame: (fn: (f: Frame) => void) => ((push = fn), () => {}), state: createStore<ConnState>({ s: 'live' }) } as unknown as LiveConnection
  let loads = 0
  const lists = createLiveLists(async () => (loads++, { ok: true, value: empty }) as Result<Lists>, live)
  lists.follow()
  await tick()
  push({ type: 'lists', tabs: [], recentSessions: [], tabSessions: [], workingSessionIds: [], needsYouSessionIds: [], failedSessionIds: ['s1'] } as unknown as Frame)
  await tick()
  expect(loads).toBe(1)
  expect(lists.get().data?.failedSessionIds).toEqual(['s1'])
})

const following = (load: () => Promise<Result<Lists>>) => {
  let push!: (f: Frame) => void
  const live = { onFrame: (fn: (f: Frame) => void) => ((push = fn), () => {}), state: createStore<ConnState>({ s: 'live' }) } as unknown as LiveConnection
  const lists = createLiveLists(load, live)
  lists.follow()
  return { lists, push: (f: Frame) => push(f) }
}
const turn = (state: string, outcome: string | null = null) =>
  ({ type: 'activity', sessionId: 's1', activity: { kind: 'turn', turnId: 't', state, outcome } }) as Frame
const groupsOf = (l: Lists | undefined) => ({ working: l?.workingSessionIds, failed: l?.failedSessionIds ?? [], needsYou: l?.needsYouSessionIds })

it('the connect-time status frame does not replace the REST-loaded lists', async () => {
  const { lists, push } = following(async () => ({ ok: true, value: { ...empty, needsYouSessionIds: ['kept'] } }))
  await tick()
  push({ type: 'lists-status' } as Frame)
  expect(lists.get().data?.needsYouSessionIds).toEqual(['kept'])
})

it('turn frames move their session at once: starting or running joins Working, ending leaves it', async () => {
  const { lists, push } = following(async () => ({ ok: true, value: empty }))
  await tick()
  push(turn('starting'))
  expect(groupsOf(lists.get().data)).toEqual({ working: ['s1'], failed: [], needsYou: [] })
  push(turn('running'))
  expect(lists.get().data?.workingSessionIds).toEqual(['s1'])
  push({ type: 'activity', sessionId: 's1', activity: { kind: 'needs-you', questions: 1, approvals: 0 } } as Frame)
  push(turn('ended', 'completed'))
  expect(groupsOf(lists.get().data)).toEqual({ working: [], failed: [], needsYou: [] })
})

it('a failed turn or a turn error moves its session to Failed; a later good turn takes it out', async () => {
  const { lists, push } = following(async () => ({ ok: true, value: empty }))
  await tick()
  push(turn('running'))
  push(turn('ended', 'failed'))
  expect(groupsOf(lists.get().data)).toEqual({ working: [], failed: ['s1'], needsYou: [] })
  push(turn('running'))
  push(turn('ended', 'stopped'))
  expect(groupsOf(lists.get().data)).toEqual({ working: [], failed: [], needsYou: [] })
  push(turn('running'))
  push({ type: 'activity', sessionId: 's1', activity: { kind: 'turn-error', headline: 'Turn failed', ref: 'r', timestamp: null } } as Frame)
  expect(groupsOf(lists.get().data)).toEqual({ working: [], failed: ['s1'], needsYou: [] })
})

it('a reload answer that started before a turn frame does not undo it', async () => {
  const answers: ((r: Result<Lists>) => void)[] = []
  const { lists, push } = following(() => new Promise((res) => answers.push(res)))
  answers.shift()!({ ok: true, value: empty })
  await tick()
  push(turn('running'))
  // The frame asked for a reload; its answer is still on the way when the turn ends.
  push(turn('ended', 'failed'))
  answers.shift()!({ ok: true, value: { ...empty, workingSessionIds: ['s1'] } })
  await tick()
  expect(groupsOf(lists.get().data)).toEqual({ working: [], failed: ['s1'], needsYou: [] })
  // The reload asked for after the frame is what counts.
  answers.shift()!({ ok: true, value: { ...empty, failedSessionIds: ['s1'] } })
  await tick()
  expect(groupsOf(lists.get().data)).toEqual({ working: [], failed: ['s1'], needsYou: [] })
  expect(answers).toEqual([])
})

it('a question or a running turn in a session still listed without a title reloads the list once', async () => {
  const untitled = { id: 's1', description: null, autoSummary: null, firstMessageSnippet: null } as unknown as Lists['recentSessions'][number]
  const titled = { id: 's2', description: null, autoSummary: null, firstMessageSnippet: 'Ship it?' } as unknown as Lists['recentSessions'][number]
  // A session that named itself (autoSummary) is NOT untitled: the session's
  // own title already shows in the rail, so a needs-you update must not reload.
  const autoNamed = { id: 's3', description: null, autoSummary: 'Flaky auth test in CI', firstMessageSnippet: null } as unknown as Lists['recentSessions'][number]
  let loads = 0
  const { push } = following(async () => (loads++, { ok: true, value: { ...empty, recentSessions: [untitled, titled, autoNamed] } }))
  await tick()
  push({ type: 'activity', sessionId: 's2', activity: { kind: 'needs-you', questions: 1, approvals: 0 } } as Frame)
  push(turn('starting'))
  push({ type: 'activity', sessionId: 's3', activity: { kind: 'needs-you', questions: 1, approvals: 0 } } as Frame)
  await tick()
  expect(loads).toBe(1)
  push({ type: 'activity', sessionId: 's1', activity: { kind: 'needs-you', questions: 1, approvals: 0 } } as Frame)
  push({ type: 'activity', sessionId: 's1', activity: { kind: 'needs-you', questions: 1, approvals: 0 } } as Frame)
  await tick()
  await tick()
  expect(loads).toBe(3)
})

it('while live updates are down the lists keep what they showed, with no reads; the reconnect catches up once', async () => {
  const state = createStore<ConnState>({ s: 'live' })
  const live = { onFrame: () => () => {}, state } as unknown as LiveConnection
  let loads = 0
  const madeOffline = { ...empty, recentSessions: [{ id: 'made-offline' }] } as unknown as Lists
  const lists = createLiveLists(async () => (loads++, { ok: true, value: loads > 1 ? madeOffline : empty }) as Result<Lists>, live)
  const unfollow = lists.follow()
  await tick()
  state.set({ s: 'reconnecting', attempt: 1, nextTryAt: 0 } as ConnState)
  await tick()
  expect(loads).toBe(1)
  expect(lists.get()).toEqual({ phase: 'ready', data: empty })
  state.set({ s: 'live' })
  await tick()
  expect(loads).toBe(2)
  expect(lists.get().data?.recentSessions.map((x) => x.id)).toEqual(['made-offline'])
  unfollow()
})
