import type { Lists, SessionInfo } from '../wire/session'
import { nextNeedingYou, sessionKey, sessionKeyTarget, stepSession } from './navigation'

const s = (id: string, minutesAgo: number): SessionInfo => ({
  id, agent: null, model: 'm', runtime: 'r', channel: null, channelUserId: null, repoUrl: null,
  description: id, autoSummary: null, firstMessageSnippet: null, createdAt: '2026-11-30T10:00:00Z',
  lastActive: new Date(Date.parse('2026-11-30T12:00:00Z') - minutesAgo * 60_000).toISOString(), tokensUsed: null, tokensTotal: null, lastEntryId: null, lastEntryAt: null, mark: 'active',
})

// List order: needs you n1, n2; working w; idle i1, i2; archived x.
const lists: Lists = {
  tabSessions: [],
  recentSessions: [s('i2', 50), s('n2', 20), s('w', 5), s('i1', 30), s('n1', 10)],
  archivedSessions: [s('x', 1)],
  workingSessionIds: ['w'],
  needsYouSessionIds: ['n1', 'n2'],
}

it('next that needs you goes through the Needs you group and wraps round', () => {
  expect(nextNeedingYou(lists, undefined)).toBe('n1')
  expect(nextNeedingYou(lists, 'i1')).toBe('n1')
  expect(nextNeedingYou(lists, 'n1')).toBe('n2')
  expect(nextNeedingYou(lists, 'n2')).toBe('n1')
})

it('next that needs you is none when no other session needs you', () => {
  expect(nextNeedingYou({ ...lists, needsYouSessionIds: [] }, 'i1')).toBeUndefined()
  expect(nextNeedingYou({ ...lists, needsYouSessionIds: ['n1'] }, 'n1')).toBeUndefined()
})

it('next and previous follow the list order and stop at the ends', () => {
  expect(stepSession(lists, 'n2', 1)).toBe('w')
  expect(stepSession(lists, 'w', 1)).toBe('i1')
  expect(stepSession(lists, 'i1', -1)).toBe('w')
  expect(stepSession(lists, 'i2', 1)).toBeUndefined()
  expect(stepSession(lists, 'n1', -1)).toBeUndefined()
})

it('with no session open, or an archived one, next is the first and previous the last', () => {
  expect(stepSession(lists, undefined, 1)).toBe('n1')
  expect(stepSession(lists, 'x', -1)).toBe('i2')
})

it('reads Alt with the arrow keys, and nothing with other modifiers', () => {
  const k = (key: string, mods: Partial<Record<'altKey' | 'shiftKey' | 'ctrlKey' | 'metaKey', boolean>>) =>
    sessionKey({ key, altKey: false, shiftKey: false, ctrlKey: false, metaKey: false, ...mods })
  expect(k('ArrowDown', { altKey: true })).toBe('next')
  expect(k('ArrowUp', { altKey: true })).toBe('previous')
  expect(k('ArrowDown', { altKey: true, shiftKey: true })).toBe('next-needs-you')
  expect(k('ArrowDown', {})).toBeNull()
  expect(k('ArrowDown', { altKey: true, ctrlKey: true })).toBeNull()
  expect(k('ArrowLeft', { altKey: true })).toBeNull()
  expect(sessionKeyTarget(lists, 'n1', 'next-needs-you')).toBe('n2')
  expect(sessionKeyTarget(lists, 'w', 'previous')).toBe('n2')
})

it('next and previous follow the Active tabs order: failed above working', () => {
  const withFailed: Lists = { ...lists, recentSessions: [...lists.recentSessions, s('f', 40)], failedSessionIds: ['f'] }
  expect(stepSession(withFailed, 'n2', 1)).toBe('f')
  expect(stepSession(withFailed, 'f', 1)).toBe('w')
  expect(stepSession(withFailed, 'w', 1)).toBe('i1')
})

it('next and previous put unread tabs above read ones, as the list does', () => {
  const tabbed: Lists = { ...lists, tabSessions: [s('t-read', 1), s('t-unread', 60)] }
  const unread = (x: { id: string }) => x.id === 't-unread'
  expect(sessionKeyTarget(tabbed, 'n2', 'next', unread)).toBe('t-unread')
  expect(sessionKeyTarget(tabbed, 't-unread', 'next', unread)).toBe('t-read')
  expect(sessionKeyTarget(tabbed, 't-read', 'next', unread)).toBe('w')
})
