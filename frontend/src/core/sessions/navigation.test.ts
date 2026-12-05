import type { Lists, ParkingStatus, SessionInfo } from '../wire/session'
import { groupSessions } from './list'
import { listOrder, nextNeedingYou, sessionKey, sessionKeyTarget, stepSession } from './navigation'

const s = (id: string, minutesAgo: number, status: ParkingStatus = 'active'): SessionInfo => ({
  id, agent: null, model: 'm', runtime: 'r', channel: null, channelUserId: null, repoUrl: null,
  description: id, autoSummary: null, firstMessageSnippet: null, createdAt: '2026-11-30T10:00:00Z',
  lastActive: new Date(Date.parse('2026-11-30T12:00:00Z') - minutesAgo * 60_000).toISOString(), tokensUsed: null, tokensTotal: null, lastEntryId: null, lastEntryAt: null,
  sessionStatus: status,
})

/**
 * A `Lists` shaped the way the server sends it: `statusSections` is the total
 * projection the railway groups from, and the legacy buckets still carry their
 * own subsets.
 */
// Active order, which the assertions below spell out:
//   needs-you (newest first): n1, n2
//   failed:                   f
//   unread:                   t-unread
//   idle (newest first):      i1, i2, x
//   working (last):           w
// `x` is a legacy-archived session, which reads as done — so it is NOT in
// Active, and the traverse order must not reach it.
const ACTIVE_ROWS = [s('i2', 50), s('n2', 20), s('w', 5), s('i1', 30), s('n1', 10)]

const lists: Lists = {
  tabSessions: [],
  recentSessions: ACTIVE_ROWS,
  archivedSessions: [s('x', 1, 'done')],
  workingSessionIds: ['w'],
  needsYouSessionIds: ['n1', 'n2'],
  statusSections: [
    { status: 'active', sessions: ACTIVE_ROWS },
    { status: 'done', sessions: [s('x', 1, 'done')] },
    { status: 'backlog', sessions: [s('p', 1, 'backlog')] },
  ],
}

const ALL_SHOWN = { backlog: true, done: true, canceled: true }
const NONE_SHOWN = { backlog: false, done: false, canceled: false }

it('next that needs you goes through the Needs you group and wraps round', () => {
  const g = groupSessions(lists)
  expect(nextNeedingYou(g, undefined)).toBe('n1')
  expect(nextNeedingYou(g, 'i1')).toBe('n1')
  expect(nextNeedingYou(g, 'n1')).toBe('n2')
  expect(nextNeedingYou(g, 'n2')).toBe('n1')
})

it('next that needs you is none when no other session needs you', () => {
  expect(nextNeedingYou(groupSessions({ ...lists, needsYouSessionIds: [] }), 'i1')).toBeUndefined()
  expect(nextNeedingYou(groupSessions({ ...lists, needsYouSessionIds: ['n1'] }), 'n1')).toBeUndefined()
})

it('next and previous walk Active and stop at its ends when the folds are shut', () => {
  const g = groupSessions(lists)
  // Active order: n1, n2, i1, i2, w. `p` is parked and its fold is collapsed,
  // so the keyboard does not walk into it.
  expect(listOrder(g, NONE_SHOWN)).toEqual(['n1', 'n2', 'i1', 'i2', 'w'])
  expect(stepSession(g, 'n2', 1, NONE_SHOWN)).toBe('i1')
  expect(stepSession(g, 'i2', 1, NONE_SHOWN)).toBe('w')
  expect(stepSession(g, 'w', 1, NONE_SHOWN)).toBeUndefined()
  expect(stepSession(g, 'n1', -1, NONE_SHOWN)).toBeUndefined()
})

// Collapsed sections are not traversed — that is what collapsed means. An
// expanded one is, in the order the rail shows it.
it('an expanded fold is traversed, a collapsed one is not', () => {
  const g = groupSessions(lists)
  expect(listOrder(g, NONE_SHOWN)).not.toContain('p')
  expect(listOrder(g, ALL_SHOWN)).toContain('p')
  // Expanded: Active, then the parked folds in rail order (backlog, done,
  // canceled). 'x' is done, so it is reached now that its fold is open.
  expect(stepSession(g, 'w', 1, ALL_SHOWN)).toBe('p')
  expect(stepSession(g, 'p', 1, ALL_SHOWN)).toBe('x')
  expect(stepSession(g, 'x', 1, ALL_SHOWN)).toBeUndefined()
})

it('with no session open, or one that is not in the current order, next is the first and previous the last', () => {
  const g = groupSessions(lists)
  expect(stepSession(g, undefined, 1, NONE_SHOWN)).toBe('n1')
  // 'x' is done, so it is in no Active order at all; previous falls to the last.
  expect(stepSession(g, 'x', -1, NONE_SHOWN)).toBe('w')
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
  expect(sessionKeyTarget(groupSessions(lists), 'n1', 'next-needs-you', NONE_SHOWN)).toBe('n2')
  expect(sessionKeyTarget(groupSessions(lists), 'w', 'previous', NONE_SHOWN)).toBe('i2')
})

it('next and previous follow the Active order: failed above working', () => {
  const rows = [...ACTIVE_ROWS, s('f', 40)]
  const g = groupSessions({
    ...lists,
    recentSessions: rows,
    failedSessionIds: ['f'],
    statusSections: [{ status: 'active', sessions: rows }],
  })
  // failed ranks above idle, so the order is n1, n2, f, i1, i2, w.
  expect(listOrder(g, NONE_SHOWN)).toEqual(['n1', 'n2', 'f', 'i1', 'i2', 'w'])
  expect(stepSession(g, 'n2', 1, NONE_SHOWN)).toBe('f')
  expect(stepSession(g, 'f', 1, NONE_SHOWN)).toBe('i1')
})

it('next and previous put unread sessions above read ones, as the list does', () => {
  const rows = [...ACTIVE_ROWS, s('t-read', 70), s('t-unread', 80)]
  const g = groupSessions(
    { ...lists, tabSessions: [s('t-read', 70), s('t-unread', 80)], recentSessions: rows, statusSections: [{ status: 'active', sessions: rows }] },
    (x) => x.id === 't-unread',
  )
  // unread ranks above idle: n1, n2, t-unread, then i1, i2, t-read (newest
  // first), then w last.
  expect(listOrder(g, NONE_SHOWN)).toEqual(['n1', 'n2', 't-unread', 'i1', 'i2', 't-read', 'w'])
  expect(stepSession(g, 'n2', 1, NONE_SHOWN)).toBe('t-unread')
  expect(stepSession(g, 't-unread', 1, NONE_SHOWN)).toBe('i1')
})

// The optimistic status map is what makes the keyboard agree with the eye: a
// row moved to Backlog must leave the traverse order at once.
it('an optimistic status takes a row out of the Active traverse order', () => {
  const g = groupSessions(lists, undefined, (x) => (x.id === 'w' ? 'backlog' : x.sessionStatus ?? 'active'))
  expect(listOrder(g, NONE_SHOWN)).not.toContain('w')
  expect(listOrder(g, ALL_SHOWN)).toContain('w')
})
