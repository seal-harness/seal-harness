import { formatAge } from '../time'
import type { SessionInfo } from '../wire/session'
import { groupSessions, markListed, noSessions, originParts, sessionKind, sessionOrigin, startedText, visible } from './list'
import { HISTORY_WINDOWS } from './history'
import type { Lists, ParkingStatus } from '../wire/session'

const s = (id: string, lastActive: string, more: Partial<SessionInfo> = {}): SessionInfo => ({
  id, lastActive, agent: null, model: 'm', runtime: 'r', channel: 'web', channelUserId: null, repoUrl: null,
  description: null, autoSummary: null, firstMessageSnippet: null, createdAt: lastActive, tokensUsed: null, tokensTotal: null, lastEntryId: null, lastEntryAt: null, ...more,
})


/**
 * A `Lists` in the shape the server sends now: the status projection carries
 * every session, and the legacy buckets still carry their own (overlapping)
 * subsets. Tests that do not care about the legacy buckets pass the same rows
 * through both, which is what the real server does.
 */
const listsOf = (rows: SessionInfo[], extra: Partial<Lists> = {}): Lists => ({
  tabSessions: [], recentSessions: rows, archivedSessions: [],
  workingSessionIds: [], needsYouSessionIds: [],
  statusSections: PARKING_ORDER.map((status) => ({
    status,
    sessions: rows.filter((r) => (r.sessionStatus ?? 'active') === status),
  })).filter((g) => g.sessions.length > 0),
  ...extra,
})

const PARKING_ORDER: readonly ParkingStatus[] = ['active', 'backlog', 'done', 'canceled']

it('groups by status and only by status: each session lands in exactly one section', () => {
  const a = s('a', '2026-01-01T10:00:00Z'), b = s('b', '2026-01-01T11:00:00Z', { sessionStatus: 'backlog' })
  const c = s('c', '2026-01-01T09:00:00Z', { sessionStatus: 'done' }), d = s('d', '2026-01-01T12:00:00Z', { sessionStatus: 'canceled' })
  const g = groupSessions(listsOf([a, b, c, d], { needsYouSessionIds: ['a'] }))
  expect(g.active.map((x) => x.id)).toEqual(['a'])
  expect(g.needsYou.map((x) => x.id)).toEqual(['a'])
  expect(g.backlog.map((x) => x.id)).toEqual(['b'])
  expect(g.done.map((x) => x.id)).toEqual(['c'])
  expect(g.canceled.map((x) => x.id)).toEqual(['d'])
})

// Requirement 2, and the reason Active is a real stored status rather than
// derived from tab presence: a session whose status is active belongs under
// Active whether or not it has an open tab.
it('Active holds a status-active session with no tab at all', () => {
  const a = s('a', '2026-01-01T10:00:00Z')
  const g = groupSessions(listsOf([a], { tabSessions: [], recentSessions: [a] }))
  expect(g.active.map((x) => x.id)).toEqual(['a'])
})

// The showstopper: marking a tabbed session Done must move it to Done, not
// nowhere. A tab is a badge, never a section.
it('a tabbed session marked done appears under Done, not nowhere', () => {
  const a = s('a', '2026-01-01T10:00:00Z', { sessionStatus: 'done' })
  const g = groupSessions(listsOf([a], { tabSessions: [a], recentSessions: [] }))
  expect(g.active).toEqual([])
  expect(g.done.map((x) => x.id)).toEqual(['a'])
})

// Requirement 4's mechanism: the optimistic status wins over the list until
// the server's list agrees.
it('the effective status moves a row before the server has answered', () => {
  const a = s('a', '2026-01-01T10:00:00Z')
  const l = listsOf([a])
  expect(groupSessions(l).active.map((x) => x.id)).toEqual(['a'])
  const optimistic = groupSessions(l, () => false, () => 'backlog')
  expect(optimistic.active).toEqual([])
  expect(optimistic.backlog.map((x) => x.id)).toEqual(['a'])
})

// A /bg session is not in statusSections at all, so it never reaches the rail.
it('a /bg session is absent from every section', () => {
  const a = s('a', '2026-01-01T10:00:00Z'), bg = s('bg', '2026-01-01T11:00:00Z')
  // The server omits /bg from statusSections but keeps it in the legacy buckets.
  const g = groupSessions(listsOf([a], { recentSessions: [a, bg] }))
  expect([...g.active, ...g.backlog, ...g.done, ...g.canceled].map((x) => x.id)).toEqual(['a'])
})

it('Active tabs: what waits for a person first, then failed, unread, read, and working last; newest first in each', () => {
  const at = (h: number) => `2026-01-01T${String(h).padStart(2, '0')}:00:00Z`
  const tabs = [
    s('work-new', at(23)), s('work-old', at(1)),
    s('read-new', at(22)), s('read-old', at(2)),
    s('unread-old', at(3)), s('unread-new', at(21)),
    s('failed', at(4)),
    s('asks-old', at(5)), s('asks-new', at(20)),
  ]
  const g = groupSessions(
    listsOf(tabs, { tabSessions: tabs, recentSessions: [], workingSessionIds: ['work-new', 'work-old', 'asks-old'], needsYouSessionIds: ['asks-old', 'asks-new'], failedSessionIds: ['failed'] }),
    (x) => x.id.startsWith('unread') || x.id === 'work-new' || x.id === 'failed',
  )
  expect(g.active.map((x) => x.id)).toEqual(['asks-new', 'asks-old', 'failed', 'unread-new', 'unread-old', 'read-new', 'read-old', 'work-new', 'work-old'])
})

it('says what each session is doing: waiting for a person over working, failed only when neither', () => {
  const l = { tabSessions: [], recentSessions: [], archivedSessions: [], workingSessionIds: ['a', 'b'], needsYouSessionIds: ['a'], failedSessionIds: ['a', 'b', 'c'] }
  expect(['a', 'b', 'c', 'd'].map((id) => sessionKind(l, id))).toEqual(['needs-you', 'working', 'failed', 'idle'])
})

it('a session with an unresolved problem stays failed until it works or waits again', () => {
  const a = s('a', '2026-01-01T10:00:00Z'), b = s('b', '2026-01-01T11:00:00Z')
  const lists = listsOf([a, b], { failedSessionIds: ['a', 'b'] })
  // Ranking is inside Active and independent of status, so the failed session
  // sorts above the one with nothing to report.
  expect(groupSessions(lists).active.map((x) => x.id)).toEqual(['b', 'a'])
  const busy = groupSessions({ ...lists, workingSessionIds: ['a'], needsYouSessionIds: ['b'] })
  expect(busy.active.map((x) => x.id)).toEqual(['b', 'a'])
})

it('a session a harness works in is left out of the groups; the Harnesses group lists it', () => {
  const a = s('a', '2026-01-01T10:00:00Z'), b = s('b', '2026-01-01T11:00:00Z'), c = s('c', '2026-01-01T09:00:00Z')
  const tab = (index: number, kind: string, sessionId: string) =>
    ({ index, kind, label: null, status: 'running', sessionId, edited: false, stale: false, origin: null, attachCommand: null })
  const g = groupSessions(listsOf([a, b, c], {
    tabSessions: [a], needsYouSessionIds: ['b'],
    tabs: [tab(0, 'harness', 'b'), tab(1, 'session:ai', 'a'), tab(2, 'harness', 'c')],
  }))
  expect(g.needsYou).toEqual([])
  expect(g.active.map((x) => x.id)).toEqual(['a'])
  // b and c are harness-held, so no status section holds them either.
  expect([...g.backlog, ...g.done, ...g.canceled]).toEqual([])
})

// Design §4.2 trap 3: `noSessions` drives the start page's first-run copy. A
// person whose only sessions are parked must not be told "Setup is complete.
// Every session starts here" -- which is false, and hides the rows they came
// for. So it counts the status projection, not the legacy buckets.
it('counts a parked-only account as having sessions', () => {
  const parked = s('p', '2026-01-01T10:00:00Z', { sessionStatus: 'backlog' })
  const l = listsOf([parked], { recentSessions: [] })
  expect(noSessions(l)).toBe(false)
  expect(noSessions(listsOf([]))).toBe(true)
})

it('names where a session came from', () => {
  expect(sessionOrigin(s('a', '', { repoUrl: 'git@github.com:x/seal-harness.git' }))).toBe('Web · seal-harness')
  expect(sessionOrigin(s('a', '', { channel: 'telegram', channelUserId: '42' }))).toBe('Telegram: 42')
  expect(sessionOrigin(s('a', '', { repoUrl: 'git@github.com:x/seal-harness.git', machine: 'builder' }))).toBe('Web · seal-harness · on builder')
  expect(sessionOrigin(s('a', '', { machine: 'local' }))).toBe('Web')
})

it('says whether a session was started in the browser, also when it names its channel', () => {
  expect(originParts(s('a', '')).web).toBe(true)
  expect(originParts(s('a', '', { channel: 'web' }))).toMatchObject({ from: 'Web', web: true })
  expect(originParts(s('a', '', { channel: 'telegram', channelUserId: '42' }))).toMatchObject({ from: 'Telegram: 42', web: false })
})

it('gives an age in the four forms', () => {
  const now = Date.parse('2026-01-02T12:00:00Z')
  const ago = (ms: number) => new Date(now - ms).toISOString()
  expect([59e3, 60e3, 23 * 3600e3, 24 * 3600e3].map((ms) => formatAge(now, ago(ms)))).toEqual(['now', '1m', '23h', '1d'])
  expect(formatAge(now, null)).toBe('')
})

it('a listed failed session reads as failed when idle, but working or waiting still shows', () => {
  const lists = { tabSessions: [], recentSessions: [], archivedSessions: [], workingSessionIds: [], needsYouSessionIds: [], failedSessionIds: ['a'] }
  const idle = { state: { s: 'idle' } as const, waiting: 0, since: null }
  expect(markListed(idle, lists, 'a').state).toEqual({ s: 'failed' })
  expect(markListed(idle, lists, 'b').state).toEqual({ s: 'idle' })
  expect(markListed({ ...idle, state: { s: 'working', turnId: 't' } }, lists, 'a').state.s).toBe('working')
  expect(markListed({ ...idle, waiting: 1 }, lists, 'a').state.s).toBe('idle')
})

it('an idle session the server lists as waiting reads as waiting, not failed', () => {
  const lists = { tabSessions: [], recentSessions: [], archivedSessions: [], workingSessionIds: [], needsYouSessionIds: ['a'], failedSessionIds: ['a'] }
  const idle = { state: { s: 'idle' } as const, waiting: 0, since: null }
  expect(markListed(idle, lists, 'a')).toMatchObject({ state: { s: 'idle' }, waiting: 1 })
  expect(markListed({ ...idle, state: { s: 'working', turnId: 't' } }, lists, 'a')).toMatchObject({ state: { s: 'working' }, waiting: 0 })
})

it('says who started a session: the browser, an agent or a chat channel', () => {
  expect(startedText(s('a', '', { machine: 'local' }))).toBe('Started in the web app · on local')
  expect(startedText(s('a', '', { channel: 'agent', agent: 'Coder' }))).toBe('Started by an agent · Coder')
  expect(startedText(s('a', '', { channel: 'telegram', repoUrl: 'git@github.com:x/seal.git' }))).toBe('Started from Telegram · seal')
})

// Requirement 9: the history window. It governs Active-without-a-tab, Done and
// Canceled; never Backlog; never a session with an open tab or one waiting for a
// person. `now` is passed in, so none of this needs a frozen clock.
const weeks = (n: number) => Date.parse('2026-11-25T12:00:00Z') - n * 7 * 24 * 60 * 60 * 1000
const NOW = weeks(0)
const ids = (rows: SessionInfo[]) => rows.map((r) => r.id)
const ago = (n: number) => new Date(weeks(n)).toISOString()

const groupsOf = (extra: Partial<Lists> = {}) => groupSessions(listsOf([
  s('recent', ago(0)),
  s('old', ago(40)),
  s('parked', ago(400), { sessionStatus: 'backlog' }),
  s('finished', ago(40), { sessionStatus: 'done' }),
  s('dropped', ago(40), { sessionStatus: 'canceled' }),
], extra))

it('the window never thins the Backlog: not decaying is what Backlog is for', () => {
  const g = groupsOf()
  expect(ids(g.backlog)).toEqual(['parked'])
  for (const w of HISTORY_WINDOWS) expect(ids(visible(g, w, NOW, new Set()).backlog)).toEqual(['parked'])
})

it('the window thins Active, Done and Canceled alike', () => {
  const g = groupsOf()
  expect(ids(g.active)).toEqual(['recent', 'old'])
  const today = visible(g, 'today', NOW, new Set())
  expect(ids(today.active)).toEqual(['recent'])
  expect(ids(today.done)).toEqual([])
  expect(ids(today.canceled)).toEqual([])
  expect(ids(visible(g, 'month', NOW, new Set()).done)).toEqual([])
  expect(ids(visible(g, 'all', NOW, new Set()).done)).toEqual(['finished'])
  expect(ids(visible(g, 'all', NOW, new Set()).canceled)).toEqual(['dropped'])
})

it('a tabbed or waiting Done session stays at every setting: closing the tab is the lever', () => {
  const g = groupsOf()
  expect(ids(visible(g, 'today', NOW, new Set()).done)).toEqual([])
  // An open tab keeps it listed under Done: its badge says it is still open.
  expect(ids(visible(g, 'today', NOW, new Set(['finished'])).done)).toEqual(['finished'])
  // So does waiting for a person — and that half is derivable without a parameter.
  const waiting = groupSessions(listsOf([
    s('finished', ago(40), { sessionStatus: 'done' }),
  ], { needsYouSessionIds: ['finished'] }))
  expect(ids(waiting.done)).toEqual(['finished'])
  expect(ids(visible(waiting, 'today', NOW, new Set()).done)).toEqual(['finished'])
  // A tabbed Active session is kept too, so its badge never loses its row.
  expect(ids(visible(g, 'today', NOW, new Set(['old'])).active)).toEqual(['recent', 'old'])
})

it('all is the identity for every section it is allowed to touch', () => {
  const g = groupsOf()
  const all = visible(g, 'all', NOW, new Set())
  expect(all.active).toEqual(g.active)
  expect(all.backlog).toEqual(g.backlog)
  expect(all.done).toEqual(g.done)
  expect(all.canceled).toEqual(g.canceled)
  // needsYou is an ordering aid, not a section: untouched, at every setting.
  for (const w of HISTORY_WINDOWS) expect(visible(g, w, NOW, new Set()).needsYou).toEqual(g.needsYou)
})
