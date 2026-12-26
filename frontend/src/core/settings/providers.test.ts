import type { Provider } from '../api/providers'
import { createFakePorts } from '../connection/fakePorts'
import type { HttpRequest, HttpResponse } from '../ports'
import {
  addModel, typedModels, addressProblem, addressWarning, changeOf, changeProblem, formOf, hasAddress, createProvidersPage, newProviderProblem, newProviderBody, offerable, providerPill, splitProviders, testFailureSentence,
  editorStatus, modelSuggestions, testStillHolds, isSetUp, OLLAMA_INSTANCE,
} from './providers'

const tick = () => new Promise((done) => setTimeout(done))

const wire = (name: string, extra: Record<string, unknown> = {}) => ({
  name, type: name, isDefault: false, defaultModel: null, models: [], baseUrl: null, authStatus: 'none',
  requiresBaseUrl: false, requiresName: false, ...extra,
})

const prov = (name: string, extra: Partial<Provider> = {}): Provider => ({
  name, type: name, isDefault: false, defaultModel: null, models: [], baseUrl: null, auth: 'none',
  requiresBaseUrl: false, requiresName: false, readiness: null, readinessModels: null, listedModels: [], listedAt: null, ...extra,
})

function gateway(rows: Record<string, unknown>[], answer: (req: HttpRequest) => HttpResponse | undefined = () => undefined) {
  const fake = createFakePorts()
  const stored: string[] = []
  const set = fake.ports.tabStore.set
  fake.ports.tabStore.set = (k, v) => { stored.push(`${k}=${v}`); set(k, v) }
  const reqs: HttpRequest[] = []
  fake.ports.http = (req) => {
    reqs.push(req)
    const custom = answer(req)
    if (custom) return Promise.resolve(custom)
    if (req.method === 'GET') return Promise.resolve({ status: 200, body: rows })
    if (req.method === 'DELETE') return Promise.resolve({ status: 204, body: null })
    return Promise.resolve({ status: 200, body: wire('anthropic', { authStatus: 'api-key' }) })
  }
  return { ports: fake.ports, stored, reqs }
}

it('a provider is never shown as working before a test: a saved key says only that', () => {
  expect(providerPill(prov('anthropic', { auth: 'api-key' }))).toEqual({ text: 'Key saved', tone: 'plain' })
  expect(providerPill(prov('anthropic', { auth: 'vault-locked' }))).toEqual({ text: 'Vault locked', tone: 'bad' })
  expect(providerPill(prov('ollama', { auth: 'keyless', readiness: 'not-running' }))?.tone).toBe('warn')
})

it("a provider whose state Seal can't tell says so", () => {
  expect(providerPill(prov('ollama', { auth: 'keyless', readiness: 'unknown' }))).toEqual({ text: 'Status unknown', tone: 'warn' })
  expect(providerPill(prov('openai', { auth: 'api-key', readiness: 'cloud' }))).toEqual({ text: 'Key saved', tone: 'plain' })
})

it('lists set-up providers with the default first, and the rest as not set up', () => {
  const { setUp, notSetUp } = splitProviders([
    prov('anthropic', { auth: 'api-key' }), prov('openai'), prov('ollama', { auth: 'keyless', isDefault: true }),
    prov('team-llm', { type: 'openai-compatible', requiresBaseUrl: true }), prov('openai-compatible', { type: 'openai-compatible' }),
  ])
  expect(setUp.map((p) => p.name)).toEqual(['ollama', 'anthropic', 'team-llm'])
  expect(notSetUp.map((p) => p.name)).toEqual(['openai', 'openai-compatible'])
})

it('the Add form refuses an empty or space-only key, a taken name and an address that is not http(s)', () => {
  const all = [prov('openai'), prov('anthropic', { auth: 'api-key' }), prov('team-llm', { type: 'openai-compatible' })]
  expect(offerable(all)).toEqual(['openai', 'ollama-instance', 'openai-compatible'])
  expect(newProviderProblem({ type: 'openai', name: '', address: '', key: '   ', model: '' }, all)).toBe('Add the API key.')
  expect(newProviderProblem({ type: 'anthropic', name: '', address: '', key: 'k', model: '' }, all)).toBe('Choose a provider.')
  const custom = { type: 'openai-compatible', name: 'team-llm', address: 'https://llm.example.com/v1', key: '', model: 'm' }
  expect(newProviderProblem(custom, all)).toMatch(/already exists/)
  expect(newProviderProblem({ ...custom, name: 'default' }, all)).toMatch(/Seal uses itself/)
  expect(newProviderProblem({ ...custom, name: 'new-llm', address: 'ftp://llm.example.com' }, all)).toMatch(/http/)
  expect(newProviderProblem({ ...custom, name: 'new-llm', address: 'llm.example.com' }, all)).toMatch(/http/)
  expect(newProviderProblem({ ...custom, name: 'new-llm', address: 'http://192.168.1.50:8000/v1' }, all)).toBeNull()
  expect(newProviderProblem({ ...custom, name: 'new-llm', address: 'http://localhost:8000/v1' }, all)).toBeNull()
})

it('plain http to another machine is allowed with a warning, as before', () => {
  expect(addressProblem('http://gpu-box.lan:11434')).toBeNull()
  expect(addressWarning('http://gpu-box.lan:11434')).toMatch(/unencrypted/)
  expect(addressWarning('http://192.168.1.50:8000/v1')).toMatch(/unencrypted/)
  expect(addressWarning('http://localhost:11434')).toBeNull()
  expect(addressWarning('http://127.0.0.1:8000/v1')).toBeNull()
  expect(addressWarning('https://llm.example.com/v1')).toBeNull()
  expect(addressWarning('')).toBeNull()
  expect(addressProblem('http://')).not.toBeNull()
})

it('a save sends only what changed, and a key only when one was typed', () => {
  const p = prov('openai', { auth: 'api-key', defaultModel: 'a', models: ['a'] })
  expect(changeOf(p, { key: '', address: '', defaultModel: 'a', models: ['a'] })).toEqual({})
  expect(changeOf(p, { key: '  sk-new  ', address: 'https://x', defaultModel: 'b', models: ['a', 'b'] }))
    .toEqual({ api_key: 'sk-new', default_model: 'b', models: ['a', 'b'] })
  expect(addModel(['a'], ' a ')).toEqual(['a'])
  expect(addModel(['a'], 'b')).toEqual(['a', 'b'])
})

it('several model names typed at once are added each as its own model', () => {
  expect(addModel(['a'], 'b, c\nd,, a ,\r\ne')).toEqual(['a', 'b', 'c', 'd', 'e'])
  expect(addModel([], 'qwen3:8b llama3')).toEqual(['qwen3:8b', 'llama3'])
  expect(addModel(['a'], ' , \n')).toEqual(['a'])
  expect(typedModels('b, c\nb')).toEqual(['b', 'c'])
})

it('a new key is sent once, trimmed, and never written to the tab', async () => {
  const g = gateway([wire('anthropic', { authStatus: 'api-key' }), wire('openai')], (req) =>
    req.method === 'POST' ? { status: 201, body: wire('openai', { authStatus: 'api-key' }) } : undefined)
  const page = createProvidersPage(g.ports)
  await tick()
  expect((await page.save('anthropic', { key: ' sk-ant-secret ', address: '', defaultModel: '', models: [] })).ok).toBe(true)
  expect((await page.create({ type: 'openai', name: '', address: '', key: 'sk-oai-secret', model: '' })).ok).toBe(true)
  expect(g.reqs.find((r) => r.method === 'PUT')).toMatchObject({ path: '/api/providers/anthropic', body: { api_key: 'sk-ant-secret' } })
  expect(g.reqs.find((r) => r.method === 'POST')).toMatchObject({ path: '/api/providers', body: { name: 'openai', api_key: 'sk-oai-secret' } })
  expect(g.reqs.filter((r) => JSON.stringify(r.body ?? '').includes('secret'))).toHaveLength(2)
  expect(g.stored.join('\n')).not.toMatch(/secret/)
  expect(page.selection.get()).toEqual({ kind: 'item', id: 'openai' })
})

it('a refused removal changes nothing on the page; a removal Seal confirms reloads the list', async () => {
  const rows = [wire('anthropic', { authStatus: 'api-key' })]
  let refuse = true
  const g = gateway(rows, (req) => (req.method === 'DELETE' && refuse
    ? { status: 500, body: { error: "the provider's key could not be removed from the vault; nothing was changed" } } : undefined))
  const page = createProvidersPage(g.ports)
  await tick()
  page.selection.choose({ kind: 'item', id: 'anthropic' })
  const before = page.list.get()
  expect(await page.remove('anthropic')).toMatchObject({ ok: false, error: { kind: 'failed' } })
  expect(page.list.get()).toBe(before)
  expect(page.selection.get()).toEqual({ kind: 'item', id: 'anthropic' })
  expect(g.reqs.map((r) => r.method)).toEqual(['GET', 'DELETE'])
  refuse = false
  rows[0] = wire('anthropic')
  expect((await page.remove('anthropic')).ok).toBe(true)
  expect(g.reqs.map((r) => `${r.method} ${r.path}`)).toEqual(['GET /api/providers/all', 'DELETE /api/providers/anthropic', 'DELETE /api/providers/anthropic', 'GET /api/providers/all'])
  expect(page.list.get().data?.[0]?.auth).toBe('none')
})


describe('the models a provider listed', () => {
  it('come with the list, and read as none when the gateway never listed them', async () => {
    const page = createProvidersPage(gateway([
      wire('ollama-cloud', { listedModels: ['gpt-oss:120b', 'qwen3-coder:480b'], listedAt: '2026-12-01T10:00:00Z' }),
      wire('anthropic'),
    ]).ports)
    await tick()
    const [cloud, anthropic] = page.list.get().data ?? []
    expect(cloud?.listedModels).toEqual(['gpt-oss:120b', 'qwen3-coder:480b'])
    expect(cloud?.listedAt).toBe('2026-12-01T10:00:00Z')
    expect(anthropic?.listedModels).toEqual([])
    expect(anthropic?.listedAt).toBeNull()
  })

  it('come back from a test by name, and read as none when absent', async () => {
    const page = createProvidersPage(gateway([], (req) => req.path === '/api/providers/mock/test'
      ? { status: 200, body: { ok: true, models: 2, verified: true, latencyMs: 5, modelNames: ['a', 'b'] } }
      : req.path === '/api/providers/old/test' ? { status: 200, body: { ok: true, models: 1, verified: false } } : undefined).ports)
    const r = await page.test('mock')
    expect(r.ok && r.value.modelNames).toEqual(['a', 'b'])
    const old = await page.test('old')
    expect(old.ok && old.value.modelNames).toEqual([])
  })

  it('are suggested after the ones used often, once each', () => {
    expect(modelSuggestions(['b', 'x'], ['a', 'b', 'c'])).toEqual(['b', 'x', 'a', 'c'])
    expect(modelSuggestions([], [])).toEqual([])
  })
})

describe('a failed test is worded from its cause code only', () => {
  const raw = 'the endpoint rejected the API key (HTTP 401) — re-enter it with /provider remove and /provider add. Traceback <html>'
  it.each([
    ['provider-key-rejected', /rejected the API key/],
    ['provider-rate-limited', /rate limiting/],
    ['provider-error', /^The provider returned an error\.$/],
    ['unusable-response', /^The answer was unusable\.$/],
    ['provider-unreachable', /could not be reached/],
  ])('%s', async (cause, sentence) => {
    const page = createProvidersPage(gateway([], (req) => req.path === '/api/providers/mock/test'
      ? { status: 200, body: { ok: false, cause, error: raw } } : undefined).ports)
    const r = await page.test('mock')
    expect(r.ok).toBe(true)
    if (!r.ok) return
    expect(r.value.ok).toBe(false)
    const words = testFailureSentence(r.value.cause)
    expect(words).toMatch(sentence)
    expect(JSON.stringify(r.value)).not.toContain('/provider')
    expect(words).not.toMatch(/\/provider|\/model|HTTP|Traceback|<html>/)
  })

  it('an unknown or missing code gets a general sentence', () => {
    expect(testFailureSentence('something-new')).toBe('The provider did not pass the test.')
    expect(testFailureSentence(null)).toBe('The provider did not pass the test.')
  })
})

describe('the editor shows the most important current fact', () => {
  const base = { saving: 'idle', testing: 'idle', testFailed: false, last: 'save', changed: false } as const
  it('a failed test outranks Saved, even when Save was pressed after it', () => {
    expect(editorStatus({ ...base, saving: 'done', testing: 'done', testFailed: true, last: 'save' })).toBe('test')
  })
  it('a save in progress, or one whose outcome is unknown, is shown first', () => {
    expect(editorStatus({ ...base, saving: 'pending', testing: 'done', testFailed: true })).toBe('save')
    expect(editorStatus({ ...base, saving: 'unknown', testing: 'done', testFailed: true })).toBe('save')
  })
  it('Saved shows after a save, and a passed test after a test', () => {
    expect(editorStatus({ ...base, saving: 'done', testing: 'done', last: 'save' })).toBe('save')
    expect(editorStatus({ ...base, saving: 'done', testing: 'done', last: 'test' })).toBe('test')
    expect(editorStatus({ ...base, saving: 'done', changed: true })).toBe('hint')
  })
  it('a test result still holds after a save that changes neither the key nor the address', () => {
    expect(testStillHolds({ default_model: 'm', models: ['m'] })).toBe(true)
    expect(testStillHolds({ api_key: 'k' })).toBe(false)
    expect(testStillHolds({ base_url: 'http://127.0.0.1:9' })).toBe(false)
  })
})

it('resetting Ollama forgets its saved settings and keeps it open', async () => {
  const g = gateway([wire('ollama', { authStatus: 'keyless', baseUrl: 'http://gpu-box:11434' })])
  const page = createProvidersPage(g.ports)
  await tick()
  page.selection.choose({ kind: 'item', id: 'ollama' })
  expect((await page.reset('ollama')).ok).toBe(true)
  expect(g.reqs.map((r) => `${r.method} ${r.path}`)).toEqual(['GET /api/providers/all', 'DELETE /api/providers/ollama', 'GET /api/providers/all'])
  expect(page.selection.get()).toEqual({ kind: 'item', id: 'ollama' })
})

it("Anthropic's address can be set and cleared in Settings; a custom provider's can't be cleared", () => {
  const ant = prov('anthropic', { auth: 'api-key', baseUrl: 'https://proxy.example.com' })
  expect(hasAddress(ant)).toBe(true)
  expect(changeOf(ant, { ...formOf(ant), address: '' })).toEqual({ base_url: '' })
  expect(changeProblem(ant, { ...formOf(ant), address: '' })).toBeNull()
  expect(changeOf(ant, { ...formOf(ant), address: 'https://other.example.com' })).toEqual({ base_url: 'https://other.example.com' })
  const plain = prov('anthropic', { auth: 'api-key' })
  expect(changeOf(plain, formOf(plain))).toEqual({})
  const custom = prov('team-llm', { type: 'openai-compatible', requiresBaseUrl: true, baseUrl: 'http://localhost:8000/v1' })
  expect(changeOf(custom, { ...formOf(custom), address: '' })).toEqual({})
  expect(hasAddress(prov('openai'))).toBe(false)
})

// ---- WU5: an Ollama instance ("Ollama (another machine)") ------------------

it('21: the dropdown offers Ollama (another machine) after the built-ins and before the generic kind', () => {
  const all = [prov('anthropic', { auth: 'api-key' }), prov('openai'), prov('ollama', { auth: 'keyless' })]
  // ollama is set up (keyless), so it is not offered; the instance option is.
  expect(offerable(all)).toEqual(['openai', OLLAMA_INSTANCE, 'openai-compatible'])
})

it('21: the form value is ollama-instance, and a custom name cannot collide with it', () => {
  expect(OLLAMA_INSTANCE).toBe('ollama-instance')
  const all = [prov('openai')]
  const form = { type: OLLAMA_INSTANCE, name: 'ollama-instance', address: 'http://arrakis.local:11434', key: '', model: 'qwen4' }
  // not reserved: the NAME "ollama-instance" is an ordinary custom name
  expect(newProviderProblem(form, all)).toBeNull()
})

it('22: the instance form needs a name, an address and a model, and accepts an empty key', () => {
  const all = [prov('openai')]
  const ok = { type: OLLAMA_INSTANCE, name: 'arrakis-ollama', address: 'http://arrakis.local:11434', key: '', model: 'qwen4' }
  expect(newProviderProblem(ok, all)).toBeNull()
  expect(newProviderProblem({ ...ok, name: '' }, all)).toBeTruthy()
  expect(newProviderProblem({ ...ok, address: '' }, all)).toBeTruthy()
  expect(newProviderProblem({ ...ok, model: '' }, all)).toBeTruthy()
  // a key is optional, and a space-only key counts as none
  expect(newProviderProblem({ ...ok, key: '   ' }, all)).toBeNull()
})

it('22b: the instance body sends type ollama and the address VERBATIM (no /v1 appended)', () => {
  const body = newProviderBody({ type: OLLAMA_INSTANCE, name: 'arrakis-ollama', address: 'http://arrakis.local:11434', key: '', model: 'qwen4' })
  expect(body).toEqual({ name: 'arrakis-ollama', type: 'ollama', base_url: 'http://arrakis.local:11434', default_model: 'qwen4' })
})

it('22b: the instance body carries api_key only when one was typed', () => {
  const base = { type: OLLAMA_INSTANCE, name: 'arrakis-ollama', address: 'http://arrakis.local:11434', model: 'qwen4' }
  expect('api_key' in newProviderBody({ ...base, key: '' })).toBe(false)
  expect(newProviderBody({ ...base, key: 'k' }).api_key).toBe('k')
})

it('22c: changeProblem refuses an EMPTY address for an Ollama instance, and leaves the generic kind as it was', () => {
  const inst = prov('arrakis-ollama', { type: 'ollama', requiresBaseUrl: true, baseUrl: 'http://arrakis.local:11434' })
  expect(changeProblem(inst, { ...formOf(inst), address: '' })).not.toBeNull()
  expect(changeProblem(inst, { ...formOf(inst), address: 'http://other:11434' })).toBeNull()
  // Constraint 6: the generic OpenAI-compatible behaviour is unchanged
  const generic = prov('team-llm', { type: 'openai-compatible', requiresBaseUrl: true, baseUrl: 'http://localhost:8000/v1' })
  expect(changeProblem(generic, { ...formOf(generic), address: '' })).toBeNull()
})

it('23e: an Ollama instance is set up (lands in setUp) and keyless gets the No key needed pill', () => {
  // The widening itself: type 'ollama' + its own name, auth none -> still SET UP
  // (without the widening isSetUp is false and ProvidersPage would not list it).
  const bare = prov('arrakis-ollama', { type: 'ollama', auth: 'none', requiresBaseUrl: true, baseUrl: 'http://arrakis.local:11434' })
  expect(isSetUp(bare)).toBe(true)
  const { setUp } = splitProviders([bare, prov('openai')])
  expect(setUp.map((p) => p.name)).toContain('arrakis-ollama')
  const inst = prov('arrakis-ollama', { type: 'ollama', auth: 'keyless', readiness: 'ready', requiresBaseUrl: true, baseUrl: 'http://arrakis.local:11434' })
  expect(providerPill(inst)).toEqual({ text: 'Running', tone: 'ok' })
  expect(providerPill({ ...inst, readiness: null })).toEqual({ text: 'No key needed', tone: 'plain' })
  // the built-in ollama is NOT a custom instance
  expect(isSetUp(prov('ollama', { type: 'ollama', auth: 'none' }))).toBe(false)
})

it('23: a provider row with type ollama and a readiness renders its badge', () => {
  expect(providerPill(prov('arrakis-ollama', { type: 'ollama', auth: 'keyless', readiness: 'ready' })))
    .toEqual({ text: 'Running', tone: 'ok' })
})
