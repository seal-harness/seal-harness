import type { Agent } from '../api/agents'
import type { Provider } from '../api/providers'
import { createFakePorts } from '../connection/fakePorts'
import type { Ports } from '../ports'
import {
  agentProblem, agentTitle, changeOf, createAgentsPage, EMPTY_AGENT, fieldsOf, groupAgents, providerChoiceLabel, tickTool, toolChoices,
} from './agents'

function gateway(reply: (req: Parameters<Ports['http']>[0]) => { status: number; body: unknown }) {
  const fake = createFakePorts()
  fake.ports.http = (req) => { fake.requests.push(req); return Promise.resolve(reply(req)) }
  return fake
}

const tick = () => new Promise((done) => setTimeout(done))

const ag = (id: string, more: Partial<Agent> = {}): Agent => ({
  id, displayName: null, provider: null, model: null, instructions: null, tools: 'all', group: null, isDefault: false, ...more,
})

const wire = (id: string, more: Record<string, unknown> = {}) => ({
  id, name: id, displayName: id, provider: 'ollama', model: 'm', system: null, tools: 'all', group: null, isDefault: false, ...more,
})

it('groups agents: those without a group first, then each group by name', () => {
  const groups = groupAgents([ag('b', { group: 'ops' }), ag('a'), ag('c', { group: 'core' }), ag('d', { group: 'ops' })])
  expect(groups.map((g) => [g.label, g.agents.map((a) => a.id)])).toEqual([[null, ['a']], ['core', ['c']], ['ops', ['b', 'd']]])
})

it('shows the display name, or the id without one', () => {
  expect(agentTitle(ag('coder', { displayName: 'Coder' }))).toBe('Coder')
  expect(agentTitle(ag('coder'))).toBe('coder')
})

it('a display name equal to the id reads as none, so a rename does not keep the old name', () => {
  expect(fieldsOf(ag('coder', { displayName: 'coder' })).displayName).toBe('')
  expect(changeOf({ ...fieldsOf(ag('coder', { displayName: 'coder' })), name: 'coder2' }).name).toBe('coder2')
})

it('refuses names the gateway would refuse or that would replace another agent', () => {
  const list = [ag('coder'), ag('writer')]
  const f = { ...EMPTY_AGENT, name: 'new' }
  expect(agentProblem({ ...f, name: ' ' }, list, null)).toBe('Add a name.')
  expect(agentProblem({ ...f, name: 'bad id' }, list, null)).toMatch(/letters, digits/)
  expect(agentProblem({ ...f, name: 'default' }, list, null)).toMatch(/taken by Seal/)
  expect(agentProblem({ ...f, name: 'writer' }, list, null)).toMatch(/already called writer/)
  expect(agentProblem({ ...f, name: 'coder' }, list, list[0]!)).toBeNull()
  expect(agentProblem({ ...f, name: 'writer' }, list, list[0]!)).toMatch(/already called writer/)
  expect(agentProblem({ ...f, group: '../x' }, list, null)).toMatch(/group/)
  expect(agentProblem({ ...f, group: 'a/b' }, list, null)).toMatch(/group/)
  expect(agentProblem({ ...f, group: 'My team' }, list, null)).toMatch(/group/)
  expect(agentProblem({ ...f, group: 'core-1' }, list, null)).toBeNull()
  expect(agentProblem({ ...f, group: '-x' }, list, null)).toMatch(/plain name/)
  expect(agentProblem({ ...f, name: 'coder', group: 'My team' }, list, ag('coder', { group: 'My team' }))).toMatch(/Change it to save/)
  expect(agentProblem({ ...f, name: 'coder', group: 'my-team' }, list, ag('coder', { group: 'My team' }))).toBeNull()
  expect(agentProblem({ ...f, tools: [] }, list, null)).toMatch(/at least one tool/)
  expect(agentProblem(f, list, null)).toBeNull()
})

it('labels a provider with how ready it is', () => {
  const p = (more: Partial<Provider>): Provider => ({
    name: 'ollama', type: 'ollama', isDefault: false, defaultModel: null, models: [], baseUrl: null, auth: 'keyless',
    requiresBaseUrl: false, requiresName: false, readiness: null, readinessModels: null, listedModels: [], listedAt: null, ...more,
  })
  expect(providerChoiceLabel(p({ readiness: 'ready', readinessModels: 1 }))).toBe('Ollama (local) · running · 1 model')
  expect(providerChoiceLabel(p({ readiness: 'not-running' }))).toBe('Ollama (local) · not running')
  expect(providerChoiceLabel(p({ name: 'anthropic', readiness: 'cloud' }))).toBe('Anthropic')
})

it("lists Seal's tools, then the agent's unknown ones; ticks keep Seal's order", () => {
  expect(toolChoices(['A', 'B'], ['B', 'X'])).toEqual([{ name: 'A', known: true }, { name: 'B', known: true }, { name: 'X', known: false }])
  expect(toolChoices(['A'], 'all')).toEqual([{ name: 'A', known: true }])
  expect(tickTool(['C'], 'A', true, ['A', 'B', 'C'])).toEqual(['A', 'C'])
  expect(tickTool(['A', 'C'], 'A', false, ['A', 'B', 'C'])).toEqual(['C'])
})

it('opening the page only reads', async () => {
  const g = gateway(() => ({ status: 200, body: [wire('a')] }))
  const page = createAgentsPage(g.ports)
  await tick()
  expect(page.list.get().data?.map((a) => a.id)).toEqual(['a'])
  expect(g.requests.map((r) => r.method)).toEqual(['GET'])
})

it('creates an agent with every field, then opens it', async () => {
  let made = false
  const g = gateway((req) => {
    if (req.method === 'POST') { made = true; return { status: 201, body: wire('coder') } }
    return { status: 200, body: made ? [wire('coder')] : [] }
  })
  const page = createAgentsPage(g.ports)
  await tick()
  page.editNew({ name: 'coder', group: 'core', displayName: 'Coder', provider: 'ollama', model: 'm', instructions: 'Be careful.', tools: ['FILE_READ'] })
  const r = await page.create()
  expect(r.ok).toBe(true)
  expect(g.requests.find((q) => q.method === 'POST')).toMatchObject({
    path: '/api/agents',
    body: { id: 'coder', name: 'Coder', provider: 'ollama', model: 'm', system: 'Be careful.', tools: ['FILE_READ'], group: 'core' },
  })
  expect(page.selection.get()).toEqual({ kind: 'item', id: 'coder' })
  expect(page.newDrafts.get().items).toEqual({})
})

it('a form with a problem sends nothing', async () => {
  const g = gateway(() => ({ status: 200, body: [wire('coder')] }))
  const page = createAgentsPage(g.ports)
  await tick()
  page.editNew({ ...EMPTY_AGENT, name: 'coder' })
  const r = await page.create()
  expect(r.ok).toBe(false)
  expect(g.requests.map((q) => q.method)).toEqual(['GET'])
})

it('a save sends the fields; a cleared group is sent as empty', async () => {
  const g = gateway((req) => req.method === 'GET'
    ? { status: 200, body: [wire('coder', { group: 'core' })] }
    : { status: 200, body: wire('coder', { model: 'm2' }) })
  const page = createAgentsPage(g.ports)
  await tick()
  const a = page.list.get().data![0]!
  page.edit(a, { ...fieldsOf(a), model: 'm2', group: '' })
  const r = await page.save('coder')
  expect(r.ok).toBe(true)
  const put = g.requests.find((q) => q.method === 'PUT')!
  expect(put.path).toBe('/api/agents/coder')
  expect(put.body).toMatchObject({ model: 'm2', group: '' })
  expect(put.body).not.toHaveProperty('new_id')
  expect(page.list.get().data![0]!.model).toBe('m2')
  expect(page.drafts.get().items).toEqual({})
})

it('a changed name renames the agent and opens it under the new name', async () => {
  let renamed = false
  const g = gateway((req) => {
    if (req.method === 'PUT') { renamed = true; return { status: 200, body: wire('coder2') } }
    return { status: 200, body: [wire(renamed ? 'coder2' : 'coder')] }
  })
  const page = createAgentsPage(g.ports)
  await tick()
  const a = page.list.get().data![0]!
  page.edit(a, { ...fieldsOf(a), name: 'coder2' })
  expect((await page.save('coder')).ok).toBe(true)
  expect(g.requests.find((q) => q.method === 'PUT')).toMatchObject({ path: '/api/agents/coder', body: { new_id: 'coder2' } })
  expect(page.list.get().data!.map((x) => x.id)).toEqual(['coder2'])
  expect(page.selection.get()).toEqual({ kind: 'item', id: 'coder2' })
  expect(page.drafts.get().items).toEqual({})
})

it('a draft whose agent changed elsewhere is not sent until a version is chosen', async () => {
  let model = 'm'
  const g = gateway(() => ({ status: 200, body: [wire('coder', { model })] }))
  const page = createAgentsPage(g.ports)
  await tick()
  page.edit(page.list.get().data![0]!, { ...fieldsOf(page.list.get().data![0]!), instructions: 'mine' })
  model = 'theirs'
  await page.list.reload()
  const now = page.list.get().data![0]!
  expect(page.drift(now)).toBe('changed')
  expect((await page.save('coder')).ok).toBe(false)
  expect(g.requests.some((q) => q.method === 'PUT')).toBe(false)
  page.keepMine(now)
  expect(page.drift(now)).toBe('none')
})

it('sets and clears the default agent, then loads the list again', async () => {
  const g = gateway((req) => (req.method === 'PUT' ? { status: 200, body: { agent: null } } : { status: 200, body: [wire('coder')] }))
  const page = createAgentsPage(g.ports)
  await tick()
  await page.setDefault('coder')
  await page.setDefault(null)
  const puts = g.requests.filter((q) => q.method === 'PUT')
  expect(puts.map((q) => [q.path, q.body])).toEqual([['/api/agents/default', { agent: 'coder' }], ['/api/agents/default', { agent: null }]])
  expect(g.requests.filter((q) => q.method === 'GET')).toHaveLength(3)
})

it('deletes an agent and drops its draft', async () => {
  let gone = false
  const g = gateway((req) => {
    if (req.method === 'DELETE') { gone = true; return { status: 204, body: null } }
    return { status: 200, body: gone ? [] : [wire('coder')] }
  })
  const page = createAgentsPage(g.ports)
  await tick()
  page.edit(page.list.get().data![0]!, { ...fieldsOf(page.list.get().data![0]!), model: 'x' })
  expect((await page.remove('coder')).ok).toBe(true)
  expect(g.requests.find((q) => q.method === 'DELETE')?.path).toBe('/api/agents/coder')
  expect(page.drafts.get().items).toEqual({})
  expect(page.list.get().data).toEqual([])
})
