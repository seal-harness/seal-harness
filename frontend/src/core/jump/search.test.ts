import type { Lists, SessionInfo } from '../wire/session'
import { chosenKey, jumpResults, moveChoice } from './search'

const s = (id: string, title: string, lastActive = '2026-01-01T10:00:00Z'): SessionInfo => ({
  id, lastActive, agent: null, model: 'm', runtime: 'r', channel: 'web', channelUserId: null, repoUrl: null,
  description: title, autoSummary: null, firstMessageSnippet: null, createdAt: lastActive, tokensUsed: null,
})
const lists = (more: Partial<Lists> = {}): Lists => ({ tabSessions: [], recentSessions: [], archivedSessions: [], thinkingSessionIds: [], needsYouSessionIds: [], ...more })
const SETTINGS = [{ section: 'agents' as const, label: 'Agents' }, { section: 'secrets' as const, label: 'Secrets' }]

it('finds sessions by title, ignoring case, and marks the matching part', () => {
  const l = lists({ recentSessions: [s('a', 'Telegram pairing flow'), s('b', 'Cron tests')], archivedSessions: [s('z', 'Old TELEGRAM notes')] })
  const r = jumpResults(l, 'tele', SETTINGS)
  expect(r.map((i) => i.key)).toEqual(['session:a', 'session:z'])
  expect(r[0]).toMatchObject({ group: 'Sessions', label: 'Telegram pairing flow', match: [0, 4], target: { page: 'session', id: 'a' } })
  expect(r[1]!.detail).toMatch(/^Archived/)
})

it('lists settings pages that match, and every session and page for an empty search', () => {
  const l = lists({ tabSessions: [s('a', 'Write notes')] })
  expect(jumpResults(l, 'sec', SETTINGS).map((i) => i.key)).toEqual(['settings:secrets'])
  expect(jumpResults(l, '  ', SETTINGS).map((i) => i.key)).toEqual(['session:a', 'settings:agents', 'settings:secrets'])
  expect(jumpResults(undefined, '', SETTINGS).map((i) => i.key)).toEqual(['settings:agents', 'settings:secrets'])
})

it('keeps the chosen result while the session list changes, and falls back to the first when it goes', () => {
  const before = jumpResults(lists({ recentSessions: [s('a', 'Alpha', '2026-01-01T10:00:00Z'), s('b', 'Beta', '2026-01-01T09:00:00Z')] }), '', [])
  expect(chosenKey(before, 'session:b')).toBe('session:b')
  // A new session arrives at the top: the choice stays on b, not on position 2.
  const after = jumpResults(lists({ recentSessions: [s('c', 'Gamma', '2026-01-01T11:00:00Z'), s('a', 'Alpha', '2026-01-01T10:00:00Z'), s('b', 'Beta', '2026-01-01T09:00:00Z')] }), '', [])
  expect(after.map((i) => i.key)).toEqual(['session:c', 'session:a', 'session:b'])
  expect(chosenKey(after, 'session:b')).toBe('session:b')
  expect(chosenKey(after, 'session:gone')).toBe('session:c')
  expect(chosenKey([], 'session:b')).toBeUndefined()
})

it('moves the choice up and down, stopping at the ends', () => {
  const r = jumpResults(lists({ recentSessions: [s('a', 'A', '2026-01-01T10:00:00Z'), s('b', 'B', '2026-01-01T09:00:00Z')] }), '', [])
  expect(moveChoice(r, 'session:a', 1)).toBe('session:b')
  expect(moveChoice(r, 'session:b', 1)).toBe('session:b')
  expect(moveChoice(r, 'session:b', -1)).toBe('session:a')
  expect(moveChoice(r, 'session:a', -1)).toBe('session:a')
})
