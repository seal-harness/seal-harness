import { formatAge } from '../time'
import type { SessionInfo } from '../wire/session'
import { groupSessions, sessionOrigin } from './list'

const s = (id: string, lastActive: string, more: Partial<SessionInfo> = {}): SessionInfo => ({
  id, lastActive, agent: null, model: 'm', runtime: 'r', channel: 'web', channelUserId: null, repoUrl: null,
  description: null, autoSummary: null, firstMessageSnippet: null, createdAt: lastActive, tokensUsed: null, ...more,
})

it('groups sessions by what they are doing, newest first, each once', () => {
  const a = s('a', '2026-01-01T10:00:00Z'), b = s('b', '2026-01-01T11:00:00Z'), c = s('c', '2026-01-01T09:00:00Z')
  const g = groupSessions({ tabSessions: [a, b], recentSessions: [a, c], archivedSessions: [s('z', '2026-01-01T08:00:00Z')], thinkingSessionIds: ['c', 'b'], needsYouSessionIds: ['b'] })
  expect(g.needsYou.map((x) => x.id)).toEqual(['b'])
  expect(g.working.map((x) => x.id)).toEqual(['c'])
  expect(g.idle.map((x) => x.id)).toEqual(['a'])
  expect(g.archived.map((x) => x.id)).toEqual(['z'])
})

it('names where a session came from', () => {
  expect(sessionOrigin(s('a', '', { repoUrl: 'git@github.com:x/seal-harness.git' }))).toBe('Web app · seal-harness')
  expect(sessionOrigin(s('a', '', { channel: 'telegram', channelUserId: '42' }))).toBe('Telegram: 42')
})

it('gives an age in the four forms', () => {
  const now = Date.parse('2026-01-02T12:00:00Z')
  const ago = (ms: number) => new Date(now - ms).toISOString()
  expect([59e3, 60e3, 23 * 3600e3, 24 * 3600e3].map((ms) => formatAge(now, ago(ms)))).toEqual(['now', '1m', '23h', '1d'])
  expect(formatAge(now, null)).toBe('')
})
