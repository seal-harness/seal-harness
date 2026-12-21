import type { Lists, OpenTab, SessionInfo } from '../wire/session'
import { chatAddress, followTab, harnessActivity, harnessSessionIds, harnessTabs, identityOf, isDead, sessionTab, statusText, stillOpen, tabChar, tabDestination, tabTitle } from './tabs'

const tab = (index: number, more: Partial<OpenTab> = {}): OpenTab => ({
  index, kind: 'harness', label: `h${index}`, status: 'running', sessionId: null, edited: false, stale: false, origin: null, attachCommand: null, ...more,
})

const session = (id: string, description: string): SessionInfo => ({
  id, agent: null, model: 'm', runtime: 'r', channel: 'web', channelUserId: null, repoUrl: null, description, autoSummary: null,
  firstMessageSnippet: null, createdAt: '', lastActive: '', tokensUsed: null, tokensTotal: null, lastEntryId: null, lastEntryAt: null, mark: 'active',
})

const lists = (tabs: OpenTab[], sessions: SessionInfo[] = []): Lists =>
  ({ tabSessions: sessions, recentSessions: [], archivedSessions: [], workingSessionIds: [], needsYouSessionIds: [], tabs })

it('lists harnesses and session-less tabs; a tab showing a session is listed as that session', () => {
  const l = lists([tab(0), tab(1, { kind: 'session:provider', label: null, sessionId: 's1' }), tab(2, { kind: 'shell', label: null }), tab(3, { sessionId: 's2' })])
  expect(harnessTabs(l).map((t) => t.index)).toEqual([0, 2, 3])
  expect(harnessTabs({ ...l, tabs: undefined })).toEqual([])
})

it('names a tab by its session, else by the harness, never blank', () => {
  const l = lists([], [session('s1', 'Fix the build')])
  expect(tabTitle(tab(0, { sessionId: 's1' }), l)).toBe('Fix the build')
  expect(tabTitle(tab(0, { sessionId: 'gone' }), l)).toBe('h0')
  expect(tabTitle(tab(0, { label: null }), l)).toBe('Unnamed harness')
  expect(tabTitle(tab(0, { kind: 'shell:ssh', label: null }), undefined)).toBe('Shell')
})

it('says the status in words; exited and orphaned are dead', () => {
  expect(['running', 'idle', 'exited', 'orphaned', 'paused'].map((status) => statusText(tab(0, { status })))).toEqual(['Running', 'Idle', 'Exited', 'Orphaned', 'paused'])
  expect(['running', 'idle', 'exited', 'orphaned'].map((status) => isDead(tab(0, { status })))).toEqual([false, false, true, true])
})

it('follows a harness when the tabs are renumbered, and notices when it is gone', () => {
  const seen = identityOf(tab(2))
  expect(followTab([tab(0), tab(1), tab(2)], 2, null)?.index).toBe(2)
  expect(followTab([tab(0), tab(1), tab(2)], 2, seen)?.index).toBe(2)
  // Tab 0 closed: what was 2 is now 1, and index 2 is empty or holds another tab.
  expect(followTab([tab(0, { label: 'h1' }), tab(1, { label: 'h2' })], 2, seen)?.index).toBe(1)
  expect(followTab([tab(0), tab(1), tab(2, { label: 'other' })], 2, seen)).toBeNull()
  expect(followTab([], 0, null)).toBeNull()
})

it("an old tab address leads to the tab's session, its harness page, or the start page", () => {
  const tabs = [tab(0), tab(1, { kind: 'session:provider', label: null, sessionId: 's1' }), tab(2, { sessionId: 's2' })]
  expect(tabDestination(tabs, 1)).toEqual({ page: 'session', id: 's1' })
  expect(tabDestination(tabs, 0)).toEqual({ page: 'harness', index: 0 })
  expect(tabDestination(tabs, 2)).toEqual({ page: 'harness', index: 2 })
  expect(tabDestination(tabs, 7)).toEqual({ page: 'start' })
})

it('the Harnesses group opens again when a harness is added, and otherwise stays as the person left it', () => {
  expect(stillOpen(false, 1, 2)).toBe(true)
  expect(stillOpen(false, 2, 2)).toBe(false)
  expect(stillOpen(false, 2, 1)).toBe(false)
  expect(stillOpen(true, 2, 1)).toBe(true)
})

it('names a tab by one character, 0-9 then a-z, the way chat channels address it', () => {
  expect([0, 1, 9, 10, 11, 35].map(tabChar)).toEqual(['0', '1', '9', 'a', 'b', 'z'])
  // Two-character ids: at least one digit, so a tab id is never a word.
  expect([36, 37, 71, 72, 395, 396, 655].map(tabChar)).toEqual(['00', '01', '0z', '10', '9z', 'a0', 'z9'])
  expect([-1, 656, 1.5].map(tabChar)).toEqual([null, null, null])
  expect(chatAddress(tab(3))).toBe('/3')
  expect(chatAddress(tab(12))).toBe('/c')
  expect(chatAddress(tab(40))).toBe('/04')
  expect(chatAddress(tab(656))).toBeNull()
})

it("finds a session's tab: its own tab first, else the harness working in it", () => {
  const own = tab(4, { kind: 'session:ai', label: null, sessionId: 's1' })
  const l = lists([tab(0, { sessionId: 's1' }), own, tab(5, { sessionId: 's2' })])
  expect(sessionTab(l, 's1')).toBe(own)
  expect(sessionTab(l, 's2')?.index).toBe(5)
  expect(sessionTab(l, 'none')).toBeUndefined()
  expect(sessionTab({ ...l, tabs: undefined }, 's1')).toBeUndefined()
})

it('the sessions a harness works in are listed under the harness, not again on their own', () => {
  const l = lists([tab(0, { sessionId: 's1' }), tab(1, { kind: 'session:ai', label: null, sessionId: 's2' }), tab(2)])
  expect([...harnessSessionIds(l)]).toEqual(['s1'])
})

it("a harness row shows its session's state: needs you, working, failed, or nothing", () => {
  const base = lists([])
  const t = tab(0, { sessionId: 's1' })
  expect(harnessActivity(t, base)).toBeNull()
  expect(harnessActivity(tab(0), { ...base, workingSessionIds: ['s1'] })).toBeNull()
  expect(harnessActivity(t, { ...base, failedSessionIds: ['s1'] })).toBe('failed')
  expect(harnessActivity(t, { ...base, failedSessionIds: ['s1'], workingSessionIds: ['s1'] })).toBe('working')
  expect(harnessActivity(t, { ...base, workingSessionIds: ['s1'], needsYouSessionIds: ['s1'] })).toBe('needs-you')
})
