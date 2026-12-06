import { formatAge } from '../time'
import type { SessionInfo } from '../wire/session'
import { groupSessions, markListed, originParts, sessionKind, sessionOrigin, startedText } from './list'
import { listOrder, nextNeedingYou } from './navigation'
import { applyMarks, createMarkRegistry } from './mark'
import type { Lists } from '../wire/session'

const s = (id: string, lastActive: string, more: Partial<SessionInfo> = {}): SessionInfo => ({
  id, lastActive, agent: null, model: 'm', runtime: 'r', channel: 'web', channelUserId: null, repoUrl: null,
  description: null, autoSummary: null, firstMessageSnippet: null, createdAt: lastActive, tokensUsed: null, tokensTotal: null, lastEntryId: null, lastEntryAt: null, mark: 'active', ...more,
})

it('open tabs and busy sessions are Active tabs; the rest is Idle, newest first; each once', () => {
  const a = s('a', '2026-01-01T10:00:00Z'), b = s('b', '2026-01-01T11:00:00Z'), c = s('c', '2026-01-01T09:00:00Z'), d = s('d', '2026-01-01T12:00:00Z')
  const g = groupSessions({ tabSessions: [a, b], recentSessions: [a, c, d], archivedSessions: [s('z', '2026-01-01T08:00:00Z')], workingSessionIds: ['c', 'b'], needsYouSessionIds: ['b'] })
  // b needs you, a is an idle tab, c works (not in a tab, still active, below the idle tab).
  expect(g.active.map((x) => x.id)).toEqual(['b', 'a', 'c'])
  expect(g.needsYou.map((x) => x.id)).toEqual(['b'])
  expect(g.idle.map((x) => x.id)).toEqual(['d'])
  expect(g.archived.map((x) => x.id)).toEqual(['z'])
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
    { tabSessions: tabs, recentSessions: [], archivedSessions: [], workingSessionIds: ['work-new', 'work-old', 'asks-old'], needsYouSessionIds: ['asks-old', 'asks-new'], failedSessionIds: ['failed'] },
    (x) => x.id.startsWith('unread') || x.id === 'work-new' || x.id === 'failed',
  )
  expect(g.active.map((x) => x.id)).toEqual(['asks-new', 'asks-old', 'failed', 'unread-new', 'unread-old', 'read-new', 'read-old', 'work-new', 'work-old'])
})

it('says what each session is doing: waiting for a person over working, failed only when neither', () => {
  const l = { tabSessions: [], recentSessions: [], archivedSessions: [], workingSessionIds: ['a', 'b'], needsYouSessionIds: ['a'], failedSessionIds: ['a', 'b', 'c'] }
  expect(['a', 'b', 'c', 'd'].map((id) => sessionKind(l, id))).toEqual(['needs-you', 'working', 'failed', 'idle'])
})

it('a session with an unresolved problem stays failed until it works or waits again', () => {
  const a = s('a', '2026-01-01T10:00:00Z'), b = s('b', '2026-01-01T11:00:00Z'), z = s('z', '2026-01-01T08:00:00Z')
  const lists = { tabSessions: [], recentSessions: [a, b], archivedSessions: [z], workingSessionIds: [], needsYouSessionIds: [], failedSessionIds: ['a', 'b', 'z'] }
  expect(groupSessions(lists).active.map((x) => x.id)).toEqual(['b', 'a'])
  expect(groupSessions(lists).idle).toEqual([])
  const busy = groupSessions({ ...lists, workingSessionIds: ['a'], needsYouSessionIds: ['b'] })
  expect(busy.active.map((x) => x.id)).toEqual(['b', 'a'])
  expect(busy.archived.map((x) => x.id)).toEqual(['z'])
})

it('a session a harness works in is left out of the groups; the Harnesses group lists it', () => {
  const a = s('a', '2026-01-01T10:00:00Z'), b = s('b', '2026-01-01T11:00:00Z'), c = s('c', '2026-01-01T09:00:00Z')
  const tab = (index: number, kind: string, sessionId: string) =>
    ({ index, kind, label: null, status: 'running', sessionId, edited: false, stale: false, origin: null, attachCommand: null })
  const g = groupSessions({
    tabSessions: [a], recentSessions: [b, c], archivedSessions: [], workingSessionIds: [], needsYouSessionIds: ['b'],
    tabs: [tab(0, 'harness', 'b'), tab(1, 'session:ai', 'a'), tab(2, 'harness', 'c')],
  })
  expect(g.needsYou).toEqual([])
  expect(g.active.map((x) => x.id)).toEqual(['a'])
  expect(g.idle).toEqual([])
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

// --- U7: mark placement -----------------------------------------------------

const marked = (id: string, mark: SessionInfo['mark'], more: Partial<SessionInfo> = {}) =>
  s(id, '2026-01-01T10:00:00Z', { mark, ...more })

describe('a marked session is filed where the mark says', () => {
  const listsFor = (rows: SessionInfo[], extra: Partial<Lists> = {}): Lists =>
    ({ tabSessions: [], recentSessions: rows, archivedSessions: [], workingSessionIds: [], needsYouSessionIds: [], ...extra })

  // The requirement is "immediately, including a working, needs-you or failed
  // session": the mark outranks every one of those signals.
  it('On hold leaves Active tabs for the onHold group, even with a tab, working, needing you or failed', () => {
    for (const extra of [
      {},
      { tabSessions: null },
      { workingSessionIds: ['x'] },
      { needsYouSessionIds: ['x'] },
      { failedSessionIds: ['x'] },
    ] as Partial<Lists>[]) {
      const row = marked('x', 'on_hold')
      const l: Lists = {
        ...listsFor([row]),
        ...(extra.tabSessions === null ? { tabSessions: [row] } : extra),
      } as Lists
      const g = groupSessions(l)
      expect(g.active.map((n) => n.id)).toEqual([])
      expect(g.onHold.map((n) => n.id)).toEqual(['x'])
      expect(g.idle.map((n) => n.id)).toEqual([])
    }
  })

  it('Done and Abandoned leave Active tabs for Recent, even with a tab, working, needing you or failed', () => {
    for (const mark of ['done', 'abandoned'] as const) {
      for (const extra of [
        {},
        { tabSessions: null },
        { workingSessionIds: ['x'] },
        { needsYouSessionIds: ['x'] },
        { failedSessionIds: ['x'] },
      ] as Partial<Lists>[]) {
        const row = marked('x', mark)
        const l: Lists = {
          ...listsFor([row]),
          ...(extra.tabSessions === null ? { tabSessions: [row] } : extra),
        } as Lists
        const g = groupSessions(l)
        expect(g.active.map((n) => n.id)).toEqual([])
        expect(g.idle.map((n) => n.id)).toEqual(['x'])
        expect(g.onHold.map((n) => n.id)).toEqual([])
      }
    }
  })

  it('needsYou excludes a marked session, so Alt+Shift+↓ cannot jump to an invisible row', () => {
    const l = listsFor([marked('n', 'done')], { needsYouSessionIds: ['n'] })
    expect(groupSessions(l).needsYou.map((x) => x.id)).toEqual([])
    expect(nextNeedingYou(l, undefined)).toBeUndefined()
  })

  it('Archived still wins over a mark', () => {
    const row = marked('x', 'done')
    const l: Lists = { ...listsFor([]), archivedSessions: [row] }
    const g = groupSessions(l)
    expect(g.archived.map((n) => n.id)).toEqual(['x'])
    expect(g.idle.map((n) => n.id)).toEqual([])
  })

  // Round 2: the requirements' placement table has no harness carve-out, so
  // the mark outranks the harness. Reachability is stated in the test: a
  // harness-run session has no Active-tabs row, so the only ways into this
  // state are a raw PUT …/mark or a harness adopting a marked session. This is
  // defensive correctness (constraint 1), not a flow a person drives.
  it('a harness-run marked session leaves the harness for On hold, and an active one stays', () => {
    const tab = (index: number, sessionId: string) =>
      ({ index, kind: 'harness', label: 'hx', status: 'running', sessionId, edited: false, stale: false, origin: null, attachCommand: null })
    const parked = marked('p', 'on_hold')
    const l: Lists = { ...listsFor([parked]), tabs: [tab(2, 'p')] }
    const g = groupSessions(l)
    // The mark outranks the harness, so the session is listed as a session.
    expect(g.onHold.map((n) => n.id)).toEqual(['p'])
    expect(g.active.map((n) => n.id)).toEqual([])
  })

  it('a harness-run MARKED session leaves the harness for On hold / Recent; an active one stays', () => {
    const tab = (index: number, sessionId: string) =>
      ({ index, kind: 'harness', label: 'hx', status: 'running', sessionId, edited: false, stale: false, origin: null, attachCommand: null })
    const run = marked('h', 'done')
    const active = marked('a', 'active')
    const l: Lists = {
      ...listsFor([run, active]),
      tabs: [tab(2, 'h'), tab(3, 'a')],
    }
    const g = groupSessions(l)
    // The marked one is filed by its mark ...
    expect(g.idle.map((n) => n.id)).toEqual(['h'])
    // ... and the active one is still suppressed in favour of its harness row.
    expect(g.active.map((n) => n.id)).toEqual([])
  })

  it('listOrder is Active tabs, then On hold, then Recent', () => {
    // 'a' has a tab, so it is in Active tabs; 'h' is parked; 'r' is finished.
    const a = marked('a', 'active')
    const l: Lists = { ...listsFor([marked('r', 'done'), marked('h', 'on_hold'), a]), tabSessions: [a] }
    expect(groupSessions(l).active.map((n) => n.id)).toEqual(['a'])
    expect(listOrder(l)).toEqual(['a', 'h', 'r'])
  })

  // Constraint 1 mid-flight: the keyboard order uses the SAME lists the rail
  // draws, so a mark in flight cannot make them disagree.
  it('the keyboard order follows the marked lists, so a pending mark cannot make rail and Alt+↓ disagree', () => {
    const registry = createMarkRegistry(() => async () => ({ ok: true, value: {} }))
    const a = marked('a', 'active')
    const b = marked('b', 'active')
    const base: Lists = { ...listsFor([a, b]), tabSessions: [a, b] }
    void registry.set('a', 'done')
    const shownLists = applyMarks(base, registry)
    // The rail draws 'a' in Recent; the keyboard order agrees rather than
    // stepping to a row the person cannot see.
    expect(groupSessions(shownLists).idle.map((n) => n.id)).toEqual(['a'])
    expect(listOrder(shownLists)).toEqual(['b', 'a'])
    // Unmarked, the same lists step a -> b, so the assertion above is about
    // the pending mark and not about the fixture.
    expect(listOrder(base)).toEqual(['a', 'b'])
  })
})
