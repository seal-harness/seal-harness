import type { HttpRequest, Ports } from '../ports'
import { addTypedModel, clearSessionAgent, getRepoHistory, getUiState, listSessionAgents, putLastOptions, setupRepo, SETUP_REPO_DEADLINE_MS } from './sessionSetup'

function portsAnswering(status: number, body: unknown) {
  const reqs: HttpRequest[] = []
  const deadlines: number[] = []
  const ports = {
    clock: { now: () => 0, setTimer: (ms: number) => (deadlines.push(ms), () => {}) },
    http: async (req: HttpRequest) => (reqs.push(req), { status, body }),
  } as unknown as Ports
  return { ports, reqs, deadlines }
}

it('asks Seal to clone with a two-minute deadline, leaving out a blank branch', async () => {
  const p = portsAnswering(200, { ok: true, message: 'Cloned' })
  expect(await setupRepo(p.ports, 's 1', ' git://h/r ', '  ')).toEqual({ ok: true, value: { message: 'Cloned' } })
  await setupRepo(p.ports, 's1', 'git://h/r', ' dev ')
  expect(p.reqs.map((r) => [r.method, r.path, r.body])).toEqual([
    ['POST', '/api/sessions/s%201/setup-repo', { url: 'git://h/r' }],
    ['POST', '/api/sessions/s1/setup-repo', { url: 'git://h/r', branch: 'dev' }],
  ])
  expect(p.deadlines).toEqual([SETUP_REPO_DEADLINE_MS, SETUP_REPO_DEADLINE_MS])
  expect(SETUP_REPO_DEADLINE_MS).toBe(120_000)
})

it("passes on Seal's reason when the clone fails", async () => {
  const p = portsAnswering(400, { error: 'SETUP_REPO: invalid url: url is empty' })
  expect(await setupRepo(p.ports, 's1', 'x')).toMatchObject({ ok: false, error: { kind: 'refused', message: 'SETUP_REPO: invalid url: url is empty' } })
})

it('reads the addresses used before', async () => {
  expect(await getRepoHistory(portsAnswering(200, { last_options: null, custom_models: [], repo_history: ['git@h:a/b'] }).ports)).toEqual({ ok: true, value: ['git@h:a/b'] })
  expect(await getRepoHistory(portsAnswering(200, { last_options: null }).ports)).toEqual({ ok: true, value: [] })
})

it('reads the remembered choices, the typed models and the addresses in one go', async () => {
  const body = { last_options: { kind: 'provider', provider: 'ollama', model: 'qwen3', useCustomModel: true, repo: 'git@h:a/b' }, custom_models: ['qwen3'], repo_history: ['git@h:a/b'] }
  expect(await getUiState(portsAnswering(200, body).ports)).toEqual({
    ok: true, value: { last: { provider: 'ollama', model: 'qwen3', repo: 'git@h:a/b' }, typedModels: ['qwen3'], repoHistory: ['git@h:a/b'] },
  })
  expect(await getUiState(portsAnswering(200, { last_options: null }).ports)).toEqual({ ok: true, value: { last: null, typedModels: [], repoHistory: [] } })
})

it('remembers the last choices in the shape the old app reads too, and a typed model', async () => {
  const p = portsAnswering(200, { ok: true })
  await putLastOptions(p.ports, { provider: 'ollama', model: 'qwen3', typed: true, repo: '' })
  await addTypedModel(p.ports, ' qwen3 ')
  expect(p.reqs.map((r) => [r.method, r.path, r.body])).toEqual([
    ['PUT', '/api/ui/state', { kind: 'provider', provider: 'ollama', model: 'qwen3', useCustomModel: true, repo: '' }],
    ['POST', '/api/ui/custom-models', { model: 'qwen3' }],
  ])
})

it('lists the agents a session can use, its own repository agents included', async () => {
  const p = portsAnswering(200, [{ id: 'r--agents-md', name: 'r--agents-md', displayName: 'Repo', isDefault: true, provider: null, model: null, system: null, tools: 'all', group: null }])
  expect(await listSessionAgents(p.ports, 's 1')).toMatchObject({ ok: true, value: [{ id: 'r--agents-md', displayName: 'Repo', isDefault: true }] })
  expect(p.reqs[0]?.path).toBe('/api/sessions/s%201/agents')
})

it('clears the agent with an empty name', async () => {
  const p = portsAnswering(200, { ok: true })
  await clearSessionAgent(p.ports, 's1')
  expect(p.reqs[0]).toMatchObject({ method: 'PUT', path: '/api/sessions/s1/agent', body: { agent: '' } })
})
