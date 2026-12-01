import { sessionInfo } from './session'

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

it("reads whether Seal adds its guidance; only an explicit false turns it off", () => {
  const base = { ...wire, lastEntryId: null, lastEntryAt: null, tokensTotal: null }
  expect(sessionInfo({ ...base, sealFrontMatter: false }, 'session').sealFrontMatter).toBe(false)
  expect(sessionInfo({ ...base, sealFrontMatter: true }, 'session').sealFrontMatter).toBe(true)
  expect(sessionInfo(base, 'session').sealFrontMatter).toBe(true)
})
