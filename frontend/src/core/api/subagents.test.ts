import type { Ports } from '../ports'
import { againSubagent, listSubagents, stopSubagent, subagentList } from './subagents'

const row = (over: Record<string, unknown> = {}) => ({
  agent: 'seal-coder',
  provider: 'ollama-cloud',
  model: 'glm-5',
  childSession: 'w-1',
  parentSession: 'w-0',
  depth: 1,
  state: 'running',
  startedAt: '2026-12-14T14:02:11Z',
  endedAt: null,
  cause: null,
  activity: null,
  transcript: 'available',
  ...over,
})

describe('subagentList', () => {
  it('reads a row with every field the panel shows', () => {
    const v = subagentList({
      agents: [row({ activity: { tool: 'SHELL_EXEC', line: 'rg "listProviderModels"' }, cause: 'provider-timeout' })],
      truncated: false,
    })
    expect(v.truncated).toBe(false)
    expect(v.agents).toHaveLength(1)
    expect(v.agents[0]).toMatchObject({
      agent: 'seal-coder',
      childSession: 'w-1',
      depth: 1,
      state: 'running',
      transcript: 'available',
      cause: 'provider-timeout',
      activity: { tool: 'SHELL_EXEC', line: 'rg "listProviderModels"' },
    })
  })

  it('carries the provider and model, so a failed row can name what failed', () => {
    const v = subagentList({ agents: [row()], truncated: false })
    expect(v.agents[0]!.provider).toBe('ollama-cloud')
    expect(v.agents[0]!.model).toBe('glm-5')
  })

  it('keeps a row with no state, because such a row is still listed and still opens', () => {
    const v = subagentList({ agents: [row({ state: null })], truncated: false })
    expect(v.agents[0]!.state).toBeNull()
  })

  it('rejects a state word it does not know, rather than rendering it', () => {
    expect(() => subagentList({ agents: [row({ state: 'killed' })], truncated: false })).toThrow(/unknown sub-agent state/)
  })

  it('treats an unrecognised transcript value as missing, the safe reading', () => {
    const v = subagentList({ agents: [row({ transcript: 'gone' })], truncated: false })
    expect(v.agents[0]!.transcript).toBe('missing')
  })

  it('reports truncation', () => {
    expect(subagentList({ agents: [], truncated: true }).truncated).toBe(true)
  })
})

describe('the three routes', () => {
  const recorder = () => {
    const calls: { method: string; path: string }[] = []
    const ports = {
      clock: { now: () => 0, setTimer: () => () => {} },
      http: async (req: { method: string; path: string }) => {
        calls.push({ method: req.method, path: req.path })
        return { status: 200, body: { agents: [], truncated: false } }
      },
    } as unknown as Ports
    return { calls, ports }
  }

  it('lists with the session id encoded into the path', async () => {
    const { calls, ports } = recorder()
    await listSubagents(ports, 'a/b')
    expect(calls[0]).toEqual({ method: 'GET', path: '/api/sessions/a%2Fb/subagents' })
  })

  it('stops by child session id', async () => {
    const { calls, ports } = recorder()
    await stopSubagent(ports, 'p', 'c/d')
    expect(calls[0]).toEqual({ method: 'POST', path: '/api/sessions/p/subagents/c%2Fd/stop' })
  })

  it('sends it again by child session id', async () => {
    const { calls, ports } = recorder()
    await againSubagent(ports, 'p', 'c')
    expect(calls[0]).toEqual({ method: 'POST', path: '/api/sessions/p/subagents/c/again' })
  })
})
