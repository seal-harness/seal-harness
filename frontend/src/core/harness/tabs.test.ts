import type { Lists, OpenTab, SessionInfo } from '../wire/session'
import { followTab, harnessTabs, identityOf, isDead, statusText, stillOpen, tabDestination, tabTitle } from './tabs'

const tab = (index: number, more: Partial<OpenTab> = {}): OpenTab => ({
  index, kind: 'harness', label: `h${index}`, status: 'running', sessionId: null, edited: false, stale: false, origin: null, attachCommand: null, ...more,
})

const session = (id: string, description: string): SessionInfo => ({
  id, agent: null, model: 'm', runtime: 'r', channel: 'web', channelUserId: null, repoUrl: null, description, autoSummary: null,
  firstMessageSnippet: null, createdAt: '', lastActive: '', tokensUsed: null, tokensTotal: null, lastEntryId: null, lastEntryAt: null,
})

const lists = (tabs: OpenTab[], sessions: SessionInfo[] = []): Lists =>
  ({ tabSessions: sessions, recentSessions: [], archivedSessions: [], thinkingSessionIds: [], needsYouSessionIds: [], tabs })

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
