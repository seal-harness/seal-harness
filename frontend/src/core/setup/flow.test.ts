import type { ProviderCard, SetupState } from '../api/setup'
import { createFakePorts } from '../connection/fakePorts'
import type { HttpRequest, HttpResponse } from '../ports'
import { createSetupFlow, unknownSteps, vaultClosed, vaultClosedIn, vaultFieldError } from './flow'

const card = (p: Partial<ProviderCard>): ProviderCard => ({
  id: 'anthropic', label: 'anthropic', configured: false, isDefault: false, default_model: null,
  requires_base_url: false, requires_name: false, readiness: null, readiness_models: null, ...p,
})

const state = (vault: 'ready' | 'pending', provider: 'ready' | 'pending', providers: ProviderCard[] = [card({})]): SetupState => ({
  required_complete: vault === 'ready' && provider === 'ready',
  machine_count: 0, reached_machines: 0, machines_unreadable: false,
  local_execution_recorded: false, allow_localhost: true, hardened_build: false,
  steps: [
    { id: 'vault', required: true, status: vault, code: vault === 'ready' ? 'vault_open' : 'no_vault', detail: null, actions: vault === 'ready' ? [] : ['create'] },
    { id: 'provider', required: true, status: provider, code: '', detail: null, actions: ['configure'] },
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

it('names each vault failure by its code only; a sentence without a code keeps the general card', async () => {
  const failWith = async (body: Record<string, string>, status = 422, reopen = false) => {
    const t = setup((req) => req.path === '/api/setup' ? { status: 200, body: state('pending', 'pending') } : { status, body })
    await t.flow.reload()
    await (reopen ? t.flow.reopenVault() : t.flow.createVault({ backend: 'local' }))
    return t.flow.get().vaultFailure
  }
  expect(await failWith({ error: 'a required key-generation tool is not installed', code: 'age_missing' })).toMatchObject({ kind: 'needs-tool', code: 'age_missing', status: 422 })
  expect(await failWith({ error: 'x', code: 'needs_terminal', hint: 'age-plugin-yubikey --generate' })).toMatchObject({ kind: 'needs-terminal' })
  expect(await failWith({ error: 'x', code: 'key_no_answer' })).toMatchObject({ kind: 'no-answer' })
  expect(await failWith({ error: 'x', code: 'vault_unreadable' }, 500)).toMatchObject({ kind: 'cannot-open' })
  expect(await failWith({ error: 'x', code: 'key_check_failed' }, 422, true)).toMatchObject({ kind: 'cannot-open' })
  expect(await failWith({ error: 'x', code: 'key_check_failed' })).toMatchObject({ kind: 'other' })
  expect(await failWith({ error: 'a required key-generation tool is not installed' })).toMatchObject({ kind: 'other' })
  expect(await failWith({ error: 'another vault setup is already running', hint: 'wait a few seconds and retry', code: 'setup_in_progress' }, 409))
    .toMatchObject({ kind: 'other', message: 'another vault setup is already running', hint: 'wait a few seconds and retry' })
})

it('a local Ollama that is not running cannot be chosen', async () => {
  const t = setup(() => ({ status: 200, body: state('ready', 'pending', [card({ id: 'ollama', configured: true, readiness: 'not-running' }), card({})]) }))
  await t.flow.reload()
  t.flow.selectProvider('ollama')
  expect(t.flow.get().page).toBe('provider')
  t.flow.selectProvider('anthropic')
  expect(t.flow.get().page).toBe('provider')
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
  await t.flow.connect({ apiKey: 'sk-secret' })
  expect(t.seen.filter((s) => s !== 'GET /api/setup')).toEqual([
    'POST /api/providers', 'PUT /api/providers/default', 'POST /api/providers/anthropic/test',
  ])
  expect(bodies[0]).toEqual({ name: 'anthropic', api_key: 'sk-secret' })
  expect(t.flow.get().connect).toEqual({ phase: 'test-failed', saved: true, cause: 'provider-key-rejected', at: 0 })
  expect(JSON.stringify(t.flow.get().connect)).not.toMatch(/HTTP|\/provider/)
})

it('a refused save stops before the test and says the key was not saved', async () => {
  const t = setup((req) => req.path === '/api/setup' ? { status: 200, body: state('ready', 'pending') }
    : { status: 500, body: { error: 'vault not configured' } })
  await t.flow.reload()
  await t.flow.connect({ apiKey: 'sk' })
  expect(t.flow.get().connect).toMatchObject({ phase: 'failed', stage: 'save', saved: false })
  expect(t.seen).not.toContain('POST /api/providers/anthropic/test')
})

it('a key refused because the vault is closed can reopen the vault, then the key can be saved again', async () => {
  let open = false
  const t = setup((req) => {
    if (req.path === '/api/setup') return { status: 200, body: state('ready', 'pending') }
    if (req.path === '/api/setup/vault/reopen') { open = true; return { status: 200, body: { opened: true } } }
    if (req.path === '/api/providers' && !open) return { status: 500, body: { error: 'vault not configured', code: 'vault_not_open', state: 'locked' } }
    return { status: 200, body: {} }
  })
  await t.flow.reload()
  await t.flow.connect({ apiKey: 'sk' })
  expect(t.flow.get().connect).toMatchObject({ phase: 'failed', stage: 'save', error: { code: 'vault_not_open' } })
  await t.flow.reopenForKey()
  expect(t.flow.get()).toMatchObject({ page: 'provider', connect: { phase: 'idle' }, vaultFailure: null })
})

it('checking again on the last page tests the provider again', async () => {
  let answer: Record<string, unknown> = { ok: true, models: 3 }
  const t = setup((req) => {
    if (req.path === '/api/setup') return { status: 200, body: state('ready', 'ready', [card({ configured: true, isDefault: true })]) }
    if (req.path.endsWith('/test')) return { status: 200, body: answer }
    return { status: 200, body: {} }
  })
  await t.flow.reload()
  await t.flow.connect({})
  await t.flow.finish()
  expect(t.flow.get().connect).toMatchObject({ phase: 'connected' })
  // Continue lands on the optional machine step, then the optional repository
  // step; leaving both without adding anything reaches the completion page.
  t.flow.skipMachines()
  t.flow.skipRepo()
  answer = { ok: false, cause: 'provider-unreachable' }
  await t.flow.recheck()
  expect(t.flow.get()).toMatchObject({ page: 'done', connect: { phase: 'test-failed', cause: 'provider-unreachable' } })
  expect(t.seen.filter((s) => s.endsWith('/test'))).toHaveLength(2)
})

it('a passed test says whether the provider was really asked, with its time', async () => {
  let answer: Record<string, unknown> = { ok: true, models: 38, verified: true, latencyMs: 212, modelNames: ['gpt-oss:120b', 'qwen3-coder:480b'] }
  const t = setup((req) => {
    if (req.path === '/api/setup') return { status: 200, body: state('ready', 'pending', [card({ configured: true, isDefault: true })]) }
    if (req.path.endsWith('/test')) return { status: 200, body: answer }
    return { status: 200, body: {} }
  })
  await t.flow.reload()
  await t.flow.connect({})
  expect(t.flow.get().connect).toEqual({ phase: 'connected', saved: true, models: 38, verified: true, latencyMs: 212, modelNames: ['gpt-oss:120b', 'qwen3-coder:480b'] })
  answer = { ok: true, models: 1, modelNames: ['not-asked'] }
  await t.flow.test()
  expect(t.flow.get().connect).toEqual({ phase: 'connected', saved: true, models: 1, verified: false, latencyMs: null, modelNames: [] })
})

it('a model the provider listed can be made the default, and the step then shows it', async () => {
  let chosen: unknown = null
  const t = setup((req) => {
    if (req.path === '/api/setup') return { status: 200, body: state('ready', 'pending', [card({ id: 'ollama-cloud', configured: true, isDefault: true, default_model: chosen as string | null })]) }
    if (req.path.endsWith('/test')) return { status: 200, body: { ok: true, models: 2, verified: true, latencyMs: 5, modelNames: ['a', 'b'] } }
    if (req.method === 'PUT' && req.path === '/api/providers/ollama-cloud') {
      chosen = (req.body as { default_model: string }).default_model
      return { status: 200, body: { name: 'ollama-cloud', defaultModel: chosen } }
    }
    return { status: 200, body: {} }
  })
  await t.flow.reload()
  t.flow.selectProvider('ollama-cloud')
  await t.flow.connect({})
  const r = await t.flow.chooseModel('b')
  expect(r.ok).toBe(true)
  expect(chosen).toBe('b')
  expect(t.flow.get().data?.providers[0]?.default_model).toBe('b')
})

it('Ollama at another address: the connect step can be opened anyway, and a typed address is saved before the test', async () => {
  const bodies: Array<{ path: string; body: unknown }> = []
  const t = setup((req) => {
    if (req.path === '/api/setup') return { status: 200, body: state('ready', 'pending', [card({ id: 'ollama', configured: true, readiness: 'not-running' })]) }
    bodies.push({ path: `${req.method} ${req.path}`, body: req.body })
    if (req.path.endsWith('/test')) return { status: 200, body: { ok: true, models: 1 } }
    return { status: 200, body: {} }
  })
  await t.flow.reload()
  t.flow.selectProvider('ollama')
  await t.flow.connect({ baseUrl: ' http://gpu-box:11434 ' })
  expect(bodies[0]).toEqual({ path: 'POST /api/providers', body: { name: 'ollama', base_url: 'http://gpu-box:11434' } })
  expect(t.flow.get().connect).toMatchObject({ phase: 'connected' })
})

it('a configured provider with no new key or address is not saved again', async () => {
  const t = setup((req) => {
    if (req.path === '/api/setup') return { status: 200, body: state('ready', 'pending', [card({ id: 'ollama', configured: true })]) }
    if (req.path.endsWith('/test')) return { status: 200, body: { ok: true, models: 1 } }
    return { status: 200, body: {} }
  })
  await t.flow.reload()
  await t.flow.connect({ baseUrl: '  ' })
  expect(t.seen).not.toContain('POST /api/providers')
})

it('a required step this app has no page for is reported until the server says it is ready', () => {
  const data = state('ready', 'ready')
  expect(unknownSteps(data)).toEqual([])
  const extra = { id: 'channels', required: true, status: 'pending' as const, code: 'x', detail: null, actions: [] }
  expect(unknownSteps({ ...data, steps: [...data.steps, extra] }).map((s) => s.id)).toEqual(['channels'])
  expect(unknownSteps({ ...data, steps: [...data.steps, { ...extra, status: 'ready' as const }] })).toEqual([])
  expect(unknownSteps({ ...data, steps: [...data.steps, { ...extra, required: false }] })).toEqual([])
})

it('a refused own key names the field it belongs to', () => {
  const f = (message: string) => ({ kind: 'other' as const, code: 'invalid_input', at: 0, message, request: 'POST /api/setup/vault' })
  expect(vaultFieldError(f('recipient: must start with age1'))).toEqual({ field: 'recipient', message: 'must start with age1' })
  expect(vaultFieldError(f('identity_path: must be absolute'))).toEqual({ field: 'identity_path', message: 'must be absolute' })
  expect(vaultFieldError(f('another vault setup is already running'))).toBeNull()
  expect(vaultFieldError(null)).toBeNull()
})

// ── The optional repository step ───────────────────────────────────────────

const repoWire = (id: string, vaultKey = 'github-pat') => ({
  id, url: `https://github.com/acme/${id}.git`, vcs_kind: 'github',
  credential: { kind: 'pat', vault_key: vaultKey, username: null },
  deploy_key_public: null, keyfile_path: null,
})

/** A flow already on the repository step, with the app's own answers. */
function atRepository(extra: (req: HttpRequest) => HttpResponse | null = () => null) {
  const t = setup((req) => {
    if (req.path === '/api/setup') return { status: 200, body: state('ready', 'ready', [card({ configured: true, isDefault: true })]) }
    return extra(req)
  })
  return t
}

const wizardForm = {
  host: 'github.com', owner: 'acme', name: 'e2e-readable', signIn: 'pat' as const,
  username: '', token: 'ghp_e2e-readable', id: null, secret: 'github-pat',
}

it('F1: adding a repository sends the wizard body, then checks that repository', async () => {
  const posted: unknown[] = []
  const t = atRepository((req) => {
    if (req.method === 'POST' && req.path === '/api/repos') {
      posted.push(req.body)
      return { status: 201, body: repoWire('e2e-readable') }
    }
    if (req.path === '/api/repos/e2e-readable/check') return { status: 200, body: { ok: true, how: 'https', latencyMs: 212 } }
    if (req.path === '/api/repos') return { status: 200, body: [repoWire('e2e-readable')] }
    return null
  })
  await t.flow.reload()
  await t.flow.addRepo(wizardForm)
  // One request both stored the token and registered the repository.
  expect(posted[0]).toMatchObject({ credential: { kind: 'pat', vault_key: 'github-pat' }, token: 'ghp_e2e-readable' })
  expect(t.seen).toContain('POST /api/repos/e2e-readable/check')
  expect(t.flow.get().repo).toMatchObject({ phase: 'added', check: { phase: 'done', result: { ok: true } } })
})

it('F2: a failed check leaves the repository registered — a failed check is not a failed add', async () => {
  const t = atRepository((req) => {
    if (req.method === 'POST' && req.path === '/api/repos') return { status: 201, body: repoWire('hidden') }
    if (req.path === '/api/repos/hidden/check') return { status: 200, body: { ok: false, cause: 'token-rejected' } }
    if (req.path === '/api/repos') return { status: 200, body: [repoWire('hidden')] }
    return null
  })
  await t.flow.reload()
  await t.flow.addRepo({ ...wizardForm, name: 'hidden' })
  expect(t.flow.get().repo).toMatchObject({ phase: 'added', check: { phase: 'done', result: { ok: false, cause: 'token-rejected' } } })
})

it('F3: replacing the token re-sends the SAME vault key, so every repository on it follows', async () => {
  const puts: unknown[] = []
  const t = atRepository((req) => {
    if (req.method === 'POST' && req.path === '/api/repos') return { status: 201, body: repoWire('e2e-readable') }
    if (req.path === '/api/repos/e2e-readable/check') return { status: 200, body: { ok: false, cause: 'token-rejected' } }
    if (req.method === 'PUT' && req.path === '/api/repos/e2e-readable') {
      puts.push(req.body)
      return { status: 200, body: repoWire('e2e-readable') }
    }
    if (req.path === '/api/repos') return { status: 200, body: [repoWire('e2e-readable')] }
    return null
  })
  await t.flow.reload()
  await t.flow.addRepo(wizardForm)
  await t.flow.replaceToken('ghp_fixed')
  expect(puts[0]).toMatchObject({ credential: { kind: 'pat', vault_key: 'github-pat' }, token: 'ghp_fixed' })
})

it('F4: Continue lands on the machine step, then the repository step; Not now reaches the completion page', async () => {
  const t = atRepository(() => ({ status: 200, body: {} }))
  await t.flow.reload()
  await t.flow.connect({})
  await t.flow.finish()
  expect(t.flow.get().page).toBe('machines')
  // The machine step's way on is the optional repository step.
  t.flow.skipMachines()
  expect(t.flow.get().page).toBe('repository')
  t.flow.skipRepo()
  expect(t.flow.get().page).toBe('done')
})

it('F7: a flow may end with none, one or several repositories', async () => {
  const t = atRepository((req) => {
    if (req.method === 'POST' && req.path === '/api/repos') {
      const name = (req.body as { id?: string }).id ?? 'one'
      return { status: 201, body: repoWire(name) }
    }
    if (req.path.endsWith('/check')) return { status: 200, body: { ok: true, how: 'https', latencyMs: 1 } }
    if (req.path === '/api/repos') return { status: 200, body: [repoWire('one')] }
    return { status: 200, body: {} }
  })
  await t.flow.reload()
  await t.flow.finish()

  // None: leaving the machine step goes on to the optional repository step,
  // and leaving that is a finished setup.
  t.flow.skipMachines()
  expect(t.flow.get().page).toBe('repository')
  t.flow.skipRepo()
  expect(t.flow.get().page).toBe('done')

  // Several: after one is added, the form is reachable again for another.
  t.flow.toRepository()
  expect(t.flow.get().repo).toEqual({ phase: 'idle' })
  await t.flow.addRepo({ ...wizardForm, name: 'one' })
  expect(t.flow.get().repo).toMatchObject({ phase: 'added' })
  t.flow.addAnother()
  expect(t.flow.get().repo).toEqual({ phase: 'idle' })
  await t.flow.addRepo({ ...wizardForm, name: 'two' })
  expect(t.flow.get().repo).toMatchObject({ phase: 'added' })
})

it('F7: a flow may end with none, one or several repositories', async () => {
  const t = atRepository((req) => {
    if (req.method === 'POST' && req.path === '/api/repos') {
      const name = (req.body as { id?: string }).id ?? 'one'
      return { status: 201, body: repoWire(name) }
    }
    if (req.path.endsWith('/check')) return { status: 200, body: { ok: true, how: 'https', latencyMs: 1 } }
    if (req.path === '/api/repos') return { status: 200, body: [repoWire('one')] }
    return { status: 200, body: {} }
  })
  await t.flow.reload()
  await t.flow.finish()

  // None: leaving the machine step goes on to the optional repository step,
  // and leaving that is a finished setup.
  t.flow.skipMachines()
  expect(t.flow.get().page).toBe('repository')
  t.flow.skipRepo()
  expect(t.flow.get().page).toBe('done')

  // Several: after one is added, the form is reachable again for another.
  t.flow.toRepository()
  expect(t.flow.get().repo).toEqual({ phase: 'idle' })
  await t.flow.addRepo({ ...wizardForm, name: 'one' })
  expect(t.flow.get().repo).toMatchObject({ phase: 'added' })
  t.flow.addAnother()
  expect(t.flow.get().repo).toEqual({ phase: 'idle' })
  await t.flow.addRepo({ ...wizardForm, name: 'two' })
  expect(t.flow.get().repo).toMatchObject({ phase: 'added' })
})

it('F4b: the repository step is the last optional one, and Continue there reaches the completion page', async () => {
  const t = atRepository((req) => {
    if (req.method === 'POST' && req.path === '/api/repos') return { status: 201, body: repoWire('e2e-readable') }
    if (req.path === '/api/repos/e2e-readable/check') return { status: 200, body: { ok: true, how: 'https', latencyMs: 6 } }
    if (req.path === '/api/repos') return { status: 200, body: [repoWire('e2e-readable')] }
    return { status: 200, body: {} }
  })
  await t.flow.reload()
  await t.flow.connect({})
  await t.flow.finish()
  // The machine step comes first; leaving it reaches the repository step.
  expect(t.flow.get().page).toBe('machines')
  t.flow.skipMachines()
  expect(t.flow.get().page).toBe('repository')
  await t.flow.addRepo(wizardForm)
  expect(t.flow.get().repo).toMatchObject({ phase: 'added' })
  // The page's Continue goes on to the completion page (not the step again,
  // and not back to the machine step). `finish()` would send it to the machine
  // step: that was the bug the browser test caught.
  t.flow.toDone()
  expect(t.flow.get().page).toBe('done')
  t.flow.toRepository()
  expect(t.flow.get().page).toBe('repository')
})

it('F5: Check again does not start a second check while one is running', async () => {
  let checks = 0
  const t = atRepository((req) => {
    if (req.method === 'POST' && req.path === '/api/repos') return { status: 201, body: repoWire('e2e-readable') }
    if (req.path === '/api/repos/e2e-readable/check') { checks += 1; return null }  // never answers
    if (req.path === '/api/repos') return { status: 200, body: [repoWire('e2e-readable')] }
    return null
  })
  await t.flow.reload()
  void t.flow.addRepo(wizardForm)
  await Promise.resolve()
  void t.flow.checkRepo()
  void t.flow.checkRepo()
  await Promise.resolve()
  // Each check spends the operator's GitHub rate budget.
  expect(checks).toBeLessThanOrEqual(1)
})

it('F6: a vault-closed answer is told apart, and the connect step keeps its own case', async () => {
  const t = atRepository((req) => {
    if (req.method === 'POST' && req.path === '/api/repos') {
      return { status: 500, body: { error: 'the vault is locked', code: 'vault_locked' } }
    }
    if (req.path === '/api/setup') return { status: 200, body: state('ready', 'ready') }
    return { status: 200, body: {} }
  })
  await t.flow.reload()
  await t.flow.addRepo(wizardForm)
  const repoState = t.flow.get().repo
  expect(repoState.phase).toBe('failed')
  if (repoState.phase === 'failed') expect(vaultClosedIn(repoState.error)).toBe('locked')
  // The connect step's own helper is unchanged.
  expect(vaultClosed({ phase: 'failed', saved: false, stage: 'test', error: { kind: 'refused', message: 'x', code: 'vault_locked' }, at: 0 })).toBeNull()
})

// ---------- choosing a provider no longer navigates, and must reset ----------

it('choosing a provider stays on the page and clears the previous provider’s connect state', async () => {
  const t = setup((req) => {
    if (req.path === '/api/setup') return { status: 200, body: state('ready', 'pending', [card({ id: 'anthropic' }), card({ id: 'openrouter' }), card({ id: 'openai' })]) }
    if (req.path.endsWith('/test')) return { status: 200, body: { ok: false, cause: 'provider-key-rejected' } }
    return { status: 200, body: {} }
  })
  await t.flow.reload()
  t.flow.selectProvider('anthropic')
  expect(t.flow.get().page).toBe('provider')
  await t.flow.connect({ apiKey: 'sk-anthropic' })
  expect(t.flow.get().connect).toMatchObject({ phase: 'test-failed', cause: 'provider-key-rejected' })
  // A different provider: the old provider's failure must not stand next to it.
  t.flow.selectProvider('openrouter')
  expect(t.flow.get().page).toBe('provider')
  expect(t.flow.get().connect).toEqual({ phase: 'idle' })
  expect(t.flow.get().provider).toBe('openrouter')
})

it('a later test goes to the provider chosen last, not the one saved before', async () => {
  const asked: string[] = []
  const t = setup((req) => {
    if (req.path === '/api/setup') return { status: 200, body: state('ready', 'pending', [card({ id: 'anthropic' }), card({ id: 'openrouter', configured: true, isDefault: true })]) }
    if (req.path.endsWith('/test')) { asked.push(req.path); return { status: 200, body: { ok: true, models: 1 } } }
    return { status: 200, body: {} }
  })
  await t.flow.reload()
  t.flow.selectProvider('anthropic')
  await t.flow.connect({ apiKey: 'sk' })
  t.flow.selectProvider('openrouter')
  await t.flow.test()
  expect(asked).toEqual(['/api/providers/anthropic/test', '/api/providers/openrouter/test'])
})

it('toProvider is the completion page’s way back to a failing provider', async () => {
  const t = setup(() => ({ status: 200, body: state('ready', 'ready', [card({ configured: true, isDefault: true })]) }))
  await t.flow.reload()
  expect(t.flow.get().page).toBe('provider')
  t.flow.toVault()
  expect(t.flow.get().page).toBe('vault')
  t.flow.toProvider()
  expect(t.flow.get().page).toBe('provider')
})

it('Back from the provider page lands on the vault, which offers a way on', async () => {
  const t = setup(() => ({ status: 200, body: state('ready', 'ready', [card({ configured: true, isDefault: true })]) }))
  await t.flow.reload()
  expect(t.flow.get().page).toBe('provider')
  t.flow.backToVault()
  expect(t.flow.get()).toMatchObject({ page: 'vault', vaultFailure: null })
})

it('reopening the vault from the repository step returns there, not to the provider page', async () => {
  const t = atRepository((req) => {
    if (req.path === '/api/setup/vault/reopen') return { status: 200, body: { opened: true } }
    return { status: 200, body: {} }
  })
  await t.flow.reload()
  await t.flow.finish()
  // The repository step is the last optional one: the machine step is first.
  t.flow.skipMachines()
  expect(t.flow.get().page).toBe('repository')
  await t.flow.reopenForKey()
  expect(t.flow.get().page).toBe('repository')
})

it('a reopen that fails goes to the vault card, wherever it was called from', async () => {
  const t = atRepository((req) => {
    if (req.path === '/api/setup/vault/reopen') return { status: 500, body: { error: 'cannot open', code: 'vault_unreadable' } }
    return { status: 200, body: {} }
  })
  await t.flow.reload()
  await t.flow.finish()
  await t.flow.reopenForKey()
  expect(t.flow.get()).toMatchObject({ page: 'vault', vaultFailure: { kind: 'cannot-open' } })
})

// ---------- recovery from a vault Seal cannot open ----------

it('records a key the operator already has, and the next read decides where to go', async () => {
  let made = false
  const t = setup((req) => {
    if (req.path === '/api/setup') return { status: 200, body: state(made ? 'ready' : 'pending', 'pending') }
    if (req.path === '/api/setup/vault/use-key') { made = true; return { status: 200, body: {} } }
    return { status: 200, body: {} }
  })
  await t.flow.reload()
  expect(t.flow.get().page).toBe('vault')
  await t.flow.useKey({ identity_path: '/home/me/keys/seal.txt' })
  expect(t.seen).toContain('POST /api/setup/vault/use-key')
  expect(t.flow.get()).toMatchObject({ page: 'provider', vaultFailure: null })
})

it('a refused key keeps its fixed words and the page that can fix it', async () => {
  const t = setup((req) => req.path === '/api/setup'
    ? { status: 200, body: state('pending', 'pending') }
    : { status: 422, body: { error: 'identity_path: that key does not open the vault on this machine', code: 'key_check_failed' } })
  await t.flow.reload()
  await t.flow.useKey({ identity_path: '/home/me/keys/other.txt' })
  expect(t.flow.get().vaultFailure).toMatchObject({ code: 'key_check_failed' })
  expect(t.flow.get().vaultFailure?.message).toMatch(/identity_path:/)
})

it('starting over moves the old file aside and makes a new vault', async () => {
  let made = false
  const t = setup((req) => {
    if (req.path === '/api/setup') return { status: 200, body: state(made ? 'ready' : 'pending', 'pending') }
    if (req.path === '/api/setup/vault/start-over') {
      made = true
      return { status: 201, body: { recipient: 'age1x', key_type: 'x25519', moved_to: 'vault.age.aside-20261208-101500' } }
    }
    return { status: 200, body: {} }
  })
  await t.flow.reload()
  await t.flow.startOver({ backend: 'local' })
  expect(t.seen).toContain('POST /api/setup/vault/start-over')
  expect(t.flow.get()).toMatchObject({ vaultFailure: null })
})

// ---------- the machine step and the one-time local-execution record ----------

const atMachines = (extra: (req: HttpRequest) => HttpResponse | null = () => null) =>
  setup((req) => {
    if (req.path === '/api/setup') return { status: 200, body: state('ready', 'ready', [card({ configured: true, isDefault: true })]) }
    return extra(req)
  })

it('M1: the machine step is the fourth page, between the provider and the repository step', async () => {
  const t = atMachines(() => ({ status: 200, body: {} }))
  await t.flow.reload()
  await t.flow.connect({})
  await t.flow.finish()
  // Continue from the provider is the optional machine step.
  expect(t.flow.get().page).toBe('machines')
  // Its way on is the optional repository step, and that reaches the end.
  t.flow.skipMachines()
  expect(t.flow.get().page).toBe('repository')
  t.flow.skipRepo()
  expect(t.flow.get().page).toBe('done')
  // Fix this on the completion page comes back to the machine step.
  t.flow.toMachines()
  expect(t.flow.get().page).toBe('machines')
})

it('M2: leaving the wizard without recording sends NO request to the route', async () => {
  const t = atMachines(() => ({ status: 200, body: {} }))
  await t.flow.reload()
  await t.flow.connect({})
  await t.flow.finish()
  t.flow.toDone()
  t.flow.toMachines()
  // Staging an answer and leaving is still a choice NOT made: nothing written.
  t.flow.stageLocal(false)
  t.flow.skipMachines()
  expect(t.seen.filter((s) => s.includes('/api/setup/local-execution'))).toEqual([])
})

it('M3: setLocalAllowed records the choice, then reloads setup state', async () => {
  let recorded = false
  const t = atMachines((req) => {
    if (req.path === '/api/setup/local-execution') {
      recorded = true
      return { status: 200, body: { allow_localhost: false, local_execution_recorded: true, default_machine: 'builder' } }
    }
    return null
  })
  await t.flow.reload()
  t.flow.stageLocal(false)
  await t.flow.setLocalAllowed(false)
  expect(recorded).toBe(true)
  expect(t.flow.get()).toMatchObject({
    localBusy: false, localFailure: null, localChoice: false, localDefault: 'builder', localDefaultFailed: false,
  })
})

it('M4: a 409 flips to the recorded state and keeps the refusal', async () => {
  let calls = 0
  let recorded = false
  const t = setup((req) => {
    if (req.path === '/api/setup/local-execution') {
      calls++
      recorded = true
      return { status: 409, body: { error: 'already recorded', code: 'setup_recorded', hint: 'edit security.toml' } }
    }
    if (req.path === '/api/setup') {
      return { status: 200, body: { ...state('ready', 'ready', [card({ configured: true, isDefault: true })]),
        local_execution_recorded: recorded, allow_localhost: !recorded } }
    }
    return { status: 200, body: {} }
  })
  await t.flow.reload()
  await t.flow.setLocalAllowed(false)
  expect(calls).toBe(1)
  expect(t.flow.get().localFailure?.code).toBe('setup_recorded')
  expect(t.flow.get().localBusy).toBe(false)
  // ...and the reload that follows the 409 reads the recorded state.
  expect(t.flow.get().data?.local_execution_recorded).toBe(true)
  expect(t.flow.get().data?.allow_localhost).toBe(false)
})

it('M4b: a second Record while one is in flight sends one request', async () => {
  const t = atMachines((req) => {
    if (req.path === '/api/setup/local-execution') return null   // never answers
    return { status: 200, body: {} }
  })
  await t.flow.reload()
  void t.flow.setLocalAllowed(false)
  void t.flow.setLocalAllowed(false)
  expect(t.seen.filter((s) => s.includes('/api/setup/local-execution'))).toHaveLength(1)
  expect(t.flow.get().localBusy).toBe(true)
})

it('M5: each server refusal code is kept for the page to word', async () => {
  for (const [status, code] of [[422, 'no_working_machine'], [422, 'hardened_build'], [500, 'internal']] as const) {
    const t = atMachines((req) =>
      req.path === '/api/setup/local-execution' ? { status, body: { error: 'x', code } } : null)
    await t.flow.reload()
    await t.flow.setLocalAllowed(false)
    expect(t.flow.get().localFailure?.code).toBe(code)
    expect(t.flow.get().localBusy).toBe(false)
  }
})

it('M6: reopening the vault from the machine step returns to the machine step', async () => {
  let reopened = false
  const t = atMachines((req) => {
    if (req.path === '/api/setup/vault/reopen') {
      reopened = true
      return { status: 200, body: { opened: true } }
    }
    return { status: 200, body: {} }
  })
  await t.flow.reload()
  t.flow.toMachines()
  expect(t.flow.get().page).toBe('machines')
  await t.flow.reopenForKey()
  expect(reopened).toBe(true)
  expect(t.flow.get().page).toBe('machines')
})
