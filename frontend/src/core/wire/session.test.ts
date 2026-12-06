import { findSession, lists, sessionInfo } from './session'

const wire = {
  id: 's1', agent: null, model: 'm', runtime: 'r', channel: 'web', channelUserId: null, repoUrl: null,
  description: null, autoSummary: null, firstMessageSnippet: 'Hi', createdAt: '2026-12-01T09:00:00Z',
  lastActive: '2026-12-01T09:05:00Z', tokensUsed: 812,
}

it('reads the newest entry and the token total the gateway sends with a session', () => {
  const s = sessionInfo({ ...wire, lastEntryId: '7', lastEntryAt: '2026-12-01T09:05:00Z', tokensTotal: 2048 }, 'session')
  expect(s).toMatchObject({ lastEntryId: '7', lastEntryAt: '2026-12-01T09:05:00Z', tokensTotal: 2048, tokensUsed: 812 })
})

it('a session with no entries yet has no newest entry and no total', () => {
  const s = sessionInfo({ ...wire, lastEntryId: null, lastEntryAt: null, tokensTotal: null }, 'session')
  expect(s).toMatchObject({ lastEntryId: null, lastEntryAt: null, tokensTotal: null })
})

it('a forked session names the session it was forked from; others, and older servers, name none', () => {
  const base = { ...wire, lastEntryId: null, lastEntryAt: null, tokensTotal: null }
  expect(sessionInfo({ ...base, branchedFrom: 's0' }, 'session').branchedFrom).toBe('s0')
  expect(sessionInfo({ ...base, branchedFrom: null }, 'session').branchedFrom).toBeNull()
  expect(sessionInfo(base, 'session').branchedFrom).toBeNull()
})

it('reads the machine a session runs on; an older server names none', () => {
  const base = { ...wire, lastEntryId: null, lastEntryAt: null, tokensTotal: null }
  expect(sessionInfo({ ...base, machine: 'builder' }, 'session').machine).toBe('builder')
  expect(sessionInfo(base, 'session').machine).toBeNull()
  expect(() => sessionInfo({ ...base, machine: 3 }, 'session')).toThrow()
})

const listsWire = { tabSessions: [], recentSessions: [], archivedSessions: [], workingSessionIds: [] }

it('reads the open tabs of the lists, harness details included', () => {
  const l = lists({ ...listsWire, tabs: [
    { index: 0, kind: 'harness', label: 'build', status: 'running', session_id: null, ext_modified: true, stale: false, origin: 'adopted', attach_command: 'tmux attach -t seal:1' },
    { index: 1, kind: 'session:provider', label: null, status: 'idle', session_id: 's1' },
  ] })
  expect(l.tabs).toEqual([
    { index: 0, kind: 'harness', label: 'build', status: 'running', sessionId: null, edited: true, stale: false, origin: 'adopted', attachCommand: 'tmux attach -t seal:1' },
    { index: 1, kind: 'session:provider', label: null, status: 'idle', sessionId: 's1', edited: false, stale: false, origin: null, attachCommand: null },
  ])
})

it('an older server sends no tabs, and a damaged tab is left out', () => {
  expect(lists(listsWire).tabs).toEqual([])
  expect(lists({ ...listsWire, tabs: [{ index: 'x' }, { index: 2, kind: 'harness', label: null, status: 'exited', session_id: null }] }).tabs?.map((t) => t.index)).toEqual([2])
})

it("reads whether Seal adds its guidance; only an explicit false turns it off", () => {
  const base = { ...wire, lastEntryId: null, lastEntryAt: null, tokensTotal: null }
  expect(sessionInfo({ ...base, sealFrontMatter: false }, 'session').sealFrontMatter).toBe(false)
  expect(sessionInfo({ ...base, sealFrontMatter: true }, 'session').sealFrontMatter).toBe(true)
  expect(sessionInfo(base, 'session').sealFrontMatter).toBe(true)
})

it('a session from a server that predates statuses decodes as active', () => {
  const base = { ...wire, lastEntryId: null, lastEntryAt: null, tokensTotal: null }
  expect(sessionInfo({ ...base, sessionStatus: 'backlog' }, 'session').sessionStatus).toBe('backlog')
  expect(sessionInfo({ ...base, sessionStatus: 'done' }, 'session').sessionStatus).toBe('done')
  expect(sessionInfo({ ...base, sessionStatus: 'canceled' }, 'session').sessionStatus).toBe('canceled')
  expect(sessionInfo(base, 'session').sessionStatus).toBe('active')
})

it('a server that predates status sections still lists every session exactly as today', () => {
  // The previous app reads these three arrays and nothing else, so this is the
  // guard that its Recent and Archived lists are untouched by the feature.
  const a = { ...wire, id: 'a' }
  const b = { ...wire, id: 'b' }
  const z = { ...wire, id: 'z' }
  const l = lists({ tabSessions: [a], recentSessions: [b], archivedSessions: [z], workingSessionIds: [] })
  expect(l.tabSessions.map((s) => s.id)).toEqual(['a'])
  expect(l.recentSessions.map((s) => s.id)).toEqual(['b'])
  expect(l.archivedSessions.map((s) => s.id)).toEqual(['z'])
  expect(l.statusSections).toEqual([])
})

it('reads the status sections when the gateway sends them', () => {
  const a = { ...wire, id: 'a', sessionStatus: 'backlog' }
  const l = lists({ ...listsWire, statusSections: [{ status: 'backlog', sessions: [a] }, { status: 'done', sessions: [] }] })
  const sections = l.statusSections ?? []
  expect(sections.map((g) => g.status)).toEqual(['backlog', 'done'])
  expect(sections[0]?.sessions[0]?.id).toBe('a')
  expect(sections[0]?.sessions[0]?.sessionStatus).toBe('backlog')
})

it('finds a session held only in a status section, so its row keeps its title', () => {
  const parked = { ...wire, id: 'parked', sessionStatus: 'backlog', description: 'Later' }
  const l = lists({ ...listsWire, statusSections: [{ status: 'backlog', sessions: [parked] }] })
  expect(findSession(l, 'parked')?.description).toBe('Later')
})
