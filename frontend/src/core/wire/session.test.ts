import { lists, sessionInfo, sessionTitle } from './session'

it('reads a tool-call tally; a missing or malformed one is null, never a throw', () => {
  const base = { ...wire, lastEntryId: null, lastEntryAt: null, tokensTotal: null }
  expect(sessionInfo({ ...base, toolCalls: { ok: 33, failed: 1 } }, 'session').toolCalls).toEqual({ ok: 33, failed: 1 })
  expect(sessionInfo(base, 'session').toolCalls).toBeNull()
  // A damaged value must not throw: one bad session would drop the whole list frame.
  for (const bad of [{ ok: -1, failed: 0 }, { ok: 1.5, failed: 0 }, { ok: '3', failed: 0 }, { ok: NaN, failed: 0 }, 'nope', null, 7]) {
    expect(() => sessionInfo({ ...base, toolCalls: bad }, 'session')).not.toThrow()
    expect(sessionInfo({ ...base, toolCalls: bad }, 'session').toolCalls).toBeNull()
  }
})

it('keeps the other sessions when one carries a malformed tally', () => {
  const good = { ...wire, id: 's1', lastEntryId: null, lastEntryAt: null, tokensTotal: null, toolCalls: { ok: 2, failed: 1 } }
  const bad = { ...wire, id: 's2', lastEntryId: null, lastEntryAt: null, tokensTotal: null, toolCalls: { ok: 'x', failed: 1 } }
  const l = lists({ tabSessions: [], recentSessions: [bad, good], workingSessionIds: [] })
  expect(l.recentSessions.map((x) => [x.id, x.toolCalls])).toEqual([['s2', null], ['s1', { ok: 2, failed: 1 }]])
})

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

const listsWire = { tabSessions: [], recentSessions: [], workingSessionIds: [] }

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

it('a session that chose its own name shows it; a title the person set still wins', () => {
  const base = { ...wire, lastEntryId: null, lastEntryAt: null, tokensTotal: null }
  // The session's own title (autoSummary) is the name when the person has not named it.
  expect(sessionTitle(sessionInfo({ ...base, description: null, autoSummary: 'Flaky auth test in CI' }, 'session'))).toBe('Flaky auth test in CI')
  // The person's own title always comes first, even when the session named itself.
  expect(sessionTitle(sessionInfo({ ...base, description: 'Mine', autoSummary: 'Flaky auth test in CI' }, 'session'))).toBe('Mine')
})
