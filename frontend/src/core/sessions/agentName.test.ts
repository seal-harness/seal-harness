import type { SessionInfo } from '../wire/session'
import { agentName, providerName } from './agentName'

const session = (agent: string | null): SessionInfo => ({
  id: 's1', agent, model: 'm', runtime: 'local', channel: 'web', channelUserId: null, repoUrl: null,
  description: null, autoSummary: null, firstMessageSnippet: null, createdAt: '', lastActive: '', tokensUsed: null, tokensTotal: null, lastEntryId: null, lastEntryAt: null, mark: 'active',
})

it("names the session's agent, and Seal when it has none or is not known yet", () => {
  expect(agentName(session('seal-coder'))).toBe('seal-coder')
  expect(agentName(session(null))).toBe('Seal')
  expect(agentName(session(''))).toBe('Seal')
  expect(agentName(undefined)).toBe('Seal')
})

it('reads the provider from the runtime, and nothing from a runtime that names none', () => {
  expect(providerName({ ...session(null), runtime: 'session:ollama' })).toBe('ollama')
  expect(providerName({ ...session(null), runtime: 'session:' })).toBeNull()
  expect(providerName(session(null))).toBeNull()
  expect(providerName(undefined)).toBeNull()
})
