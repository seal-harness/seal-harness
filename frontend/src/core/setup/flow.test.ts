import type { ProviderCard, SetupState } from '../api/setup'
import { createFakePorts } from '../connection/fakePorts'
import type { HttpRequest, HttpResponse } from '../ports'
import { testFailureSentence } from '../settings/providers'
import { createSetupFlow } from './flow'

const card = (p: Partial<ProviderCard>): ProviderCard => ({
  id: 'anthropic', label: 'anthropic', configured: false, isDefault: false, default_model: null,
  requires_base_url: false, requires_name: false, readiness: null, readiness_models: null, ...p,
})

const state = (vault: 'ready' | 'pending', provider: 'ready' | 'pending', providers: ProviderCard[] = [card({})]): SetupState => ({
  required_complete: vault === 'ready' && provider === 'ready',
  steps: [
    { id: 'vault', required: true, status: vault, detail: null, actions: vault === 'ready' ? [] : ['create'] },
    { id: 'provider', required: true, status: provider, detail: null, actions: ['configure'] },
  ],
  providers,
})

function setup(route: (req: HttpRequest) => HttpResponse | null) {
  const fake = createFakePorts()
  const seen: string[] = []
  fake.ports.http = (req) => {
    seen.push(`${req.method} ${req.path}`)
    const res = route(req)
    return res ? Promise.resolve(res) : new Promise(() => {})
  }
  return { flow: createSetupFlow(fake.ports), seen }
}

it('goes straight to the app when setup was already complete, and to the first open step otherwise', async () => {
  const done = setup(() => ({ status: 200, body: state('ready', 'ready') }))
  await done.flow.reload()
  expect(done.flow.get().open).toBe(true)

  const half = setup(() => ({ status: 200, body: state('ready', 'pending') }))
  await half.flow.reload()
  expect(half.flow.get()).toMatchObject({ open: false, page: 'provider' })
})

it('two clicks on Create vault send one request, and a made vault moves on to the provider', async () => {
  const held = setup((req) => (req.path === '/api/setup' ? { status: 200, body: state('pending', 'pending') } : null))
  await held.flow.reload()
  void held.flow.createVault({ backend: 'local' })
  void held.flow.createVault({ backend: 'local' })
  expect(held.flow.get().vaultBusy).toBe(true)
  expect(held.seen.filter((s) => s === 'POST /api/setup/vault')).toHaveLength(1)

  let made = false
  const t = setup((req) => {
    if (req.path === '/api/setup') return { status: 200, body: state(made ? 'ready' : 'pending', 'pending') }
    made = true
    return { status: 201, body: { recipient: 'age1x', key_type: 'local' } }
  })
  await t.flow.reload()
  expect(t.flow.get().page).toBe('vault')
  await t.flow.createVault({ backend: 'local' })
  expect(t.flow.get()).toMatchObject({ page: 'provider', vaultBusy: false, vaultFailure: null })
})

it('names a missing encryption tool, and keeps other refusals general', async () => {
  const t = setup((req) => req.path === '/api/setup' ? { status: 200, body: state('pending', 'pending') }
    : { status: 422, body: { error: 'a required key-generation tool is not installed', hint: 'install age-keygen or age-plugin-yubikey, then retry' } })
  await t.flow.reload()
  await t.flow.createVault({ backend: 'local' })
  expect(t.flow.get().vaultFailure).toMatchObject({ kind: 'needs-tool', status: 422 })

  const u = setup((req) => req.path === '/api/setup' ? { status: 200, body: state('pending', 'pending') }
    : { status: 409, body: { error: 'another vault setup is already running', hint: 'wait a few seconds and retry' } })
  await u.flow.reload()
  await u.flow.createVault({ backend: 'local' })
  expect(u.flow.get().vaultFailure).toMatchObject({ kind: 'other', message: 'another vault setup is already running', hint: 'wait a few seconds and retry' })
})

it('a local Ollama that is not running cannot be chosen', async () => {
  const t = setup(() => ({ status: 200, body: state('ready', 'pending', [card({ id: 'ollama', configured: true, readiness: 'not-running' }), card({})]) }))
  await t.flow.reload()
  t.flow.selectProvider('ollama')
  t.flow.toConnect()
  expect(t.flow.get().page).toBe('provider')
  t.flow.selectProvider('anthropic')
  t.flow.toConnect()
  expect(t.flow.get().page).toBe('connect')
})

it('saves the key, makes the provider the default, then tests; a failed test is not shown as connected', async () => {
  const bodies: unknown[] = []
  const t = setup((req) => {
    if (req.path === '/api/setup') return { status: 200, body: state('ready', 'pending') }
    bodies.push(req.body)
    if (req.path === '/api/providers/anthropic/test') return { status: 200, body: { ok: false, cause: 'provider-key-rejected', error: 'HTTP 401: re-enter it with /provider add' } }
    return { status: 200, body: {} }
  })
  await t.flow.reload()
  t.flow.toConnect()
  await t.flow.connect({ apiKey: 'sk-secret' })
  expect(t.seen.filter((s) => s !== 'GET /api/setup')).toEqual([
    'POST /api/providers', 'PUT /api/providers/default', 'POST /api/providers/anthropic/test',
  ])
  expect(bodies[0]).toEqual({ name: 'anthropic', api_key: 'sk-secret' })
  expect(t.flow.get().connect).toEqual({ phase: 'test-failed', saved: true, message: testFailureSentence('provider-key-rejected') })
  expect(JSON.stringify(t.flow.get().connect)).not.toMatch(/HTTP|\/provider/)
})

it('a refused save stops before the test and says the key was not saved', async () => {
  const t = setup((req) => req.path === '/api/setup' ? { status: 200, body: state('ready', 'pending') }
    : { status: 500, body: { error: 'vault not configured' } })
  await t.flow.reload()
  t.flow.toConnect()
  await t.flow.connect({ apiKey: 'sk' })
  expect(t.flow.get().connect).toMatchObject({ phase: 'failed', stage: 'save', saved: false })
  expect(t.seen).not.toContain('POST /api/providers/anthropic/test')
})
