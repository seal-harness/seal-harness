import { formatAge } from '../time'
import type { SessionInfo } from '../wire/session'
import { groupSessions, markFailed, sessionOrigin } from './list'

const s = (id: string, lastActive: string, more: Partial<SessionInfo> = {}): SessionInfo => ({
  id, lastActive, agent: null, model: 'm', runtime: 'r', channel: 'web', channelUserId: null, repoUrl: null,
  description: null, autoSummary: null, firstMessageSnippet: null, createdAt: lastActive, tokensUsed: null, tokensTotal: null, lastEntryId: null, lastEntryAt: null, ...more,
})

it('groups sessions by what they are doing, newest first, each once', () => {
  const a = s('a', '2026-01-01T10:00:00Z'), b = s('b', '2026-01-01T11:00:00Z'), c = s('c', '2026-01-01T09:00:00Z')
  const g = groupSessions({ tabSessions: [a, b], recentSessions: [a, c], archivedSessions: [s('z', '2026-01-01T08:00:00Z')], thinkingSessionIds: ['c', 'b'], needsYouSessionIds: ['b'] })
  expect(g.needsYou.map((x) => x.id)).toEqual(['b'])
  expect(g.working.map((x) => x.id)).toEqual(['c'])
  expect(g.idle.map((x) => x.id)).toEqual(['a'])
  expect(g.archived.map((x) => x.id)).toEqual(['z'])
})

it('a session with an unresolved problem stays in Failed until it works or waits again', () => {
  const a = s('a', '2026-01-01T10:00:00Z'), b = s('b', '2026-01-01T11:00:00Z'), z = s('z', '2026-01-01T08:00:00Z')
  const lists = { tabSessions: [], recentSessions: [a, b], archivedSessions: [z], thinkingSessionIds: [], needsYouSessionIds: [], failedSessionIds: ['a', 'b', 'z'] }
  expect(groupSessions(lists).failed.map((x) => x.id)).toEqual(['b', 'a'])
  expect(groupSessions(lists).idle).toEqual([])
  const busy = groupSessions({ ...lists, thinkingSessionIds: ['a'], needsYouSessionIds: ['b'] })
  expect(busy.failed).toEqual([])
  expect(busy.archived.map((x) => x.id)).toEqual(['z'])
})

it('a session a harness works in is left out of the groups; the Harnesses group lists it', () => {
  const a = s('a', '2026-01-01T10:00:00Z'), b = s('b', '2026-01-01T11:00:00Z'), c = s('c', '2026-01-01T09:00:00Z')
  const tab = (index: number, kind: string, sessionId: string) =>
    ({ index, kind, label: null, status: 'running', sessionId, edited: false, stale: false, origin: null, attachCommand: null })
  const g = groupSessions({
    tabSessions: [a], recentSessions: [b, c], archivedSessions: [], thinkingSessionIds: [], needsYouSessionIds: ['b'],
    tabs: [tab(0, 'harness', 'b'), tab(1, 'session:ai', 'a'), tab(2, 'harness', 'c')],
  })
  expect(g.needsYou).toEqual([])
  expect(g.idle.map((x) => x.id)).toEqual(['a'])
})

it('names where a session came from', () => {
  expect(sessionOrigin(s('a', '', { repoUrl: 'git@github.com:x/seal-harness.git' }))).toBe('Web app · seal-harness')
  expect(sessionOrigin(s('a', '', { channel: 'telegram', channelUserId: '42' }))).toBe('Telegram: 42')
  expect(sessionOrigin(s('a', '', { repoUrl: 'git@github.com:x/seal-harness.git', machine: 'builder' }))).toBe('Web app · seal-harness · on builder')
  expect(sessionOrigin(s('a', '', { machine: 'local' }))).toBe('Web app')
})

it('gives an age in the four forms', () => {
  const now = Date.parse('2026-01-02T12:00:00Z')
  const ago = (ms: number) => new Date(now - ms).toISOString()
  expect([59e3, 60e3, 23 * 3600e3, 24 * 3600e3].map((ms) => formatAge(now, ago(ms)))).toEqual(['now', '1m', '23h', '1d'])
  expect(formatAge(now, null)).toBe('')
})

it('a listed failed session reads as failed when idle, but working or waiting still shows', () => {
  const lists = { tabSessions: [], recentSessions: [], archivedSessions: [], thinkingSessionIds: [], needsYouSessionIds: [], failedSessionIds: ['a'] }
  const idle = { state: { s: 'idle' } as const, waiting: 0, since: null }
  expect(markFailed(idle, lists, 'a').state).toEqual({ s: 'failed' })
  expect(markFailed(idle, lists, 'b').state).toEqual({ s: 'idle' })
  expect(markFailed({ ...idle, state: { s: 'working', turnId: 't' } }, lists, 'a').state.s).toBe('working')
  expect(markFailed({ ...idle, waiting: 1 }, lists, 'a').state.s).toBe('idle')
})
