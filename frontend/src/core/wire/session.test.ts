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
