import { cleanup, fireEvent, render, screen } from '@testing-library/react'
import type { HttpRequest, HttpResponse } from '../../core/ports'
import { PortsProvider } from '../bind/core'
import { SetupGate } from './SetupGate'
import { portsAnswering, stubMatchMedia } from './testing'

beforeEach(stubMatchMedia)
afterEach(() => { cleanup(); vi.unstubAllGlobals() })

const anthropic = { id: 'anthropic', label: 'anthropic', configured: false, isDefault: false, default_model: null, models: [], requires_base_url: false, requires_name: false }

const setupBody = (complete: boolean) => ({
  required_complete: complete,
  steps: [
    { id: 'vault', required: true, status: 'ready', detail: 'Key type: `local`.', actions: [] },
    { id: 'provider', required: true, status: complete ? 'ready' : 'pending', detail: null, actions: ['configure'] },
  ],
  providers: [anthropic],
})

function show(route: (req: HttpRequest) => HttpResponse | null) {
  const fake = portsAnswering(route)
  render(<PortsProvider ports={fake.ports}><SetupGate isProtected><p>the app</p></SetupGate></PortsProvider>)
  return fake
}

it('a browser that finds setup complete goes straight to the app', async () => {
  show(() => ({ status: 200, body: setupBody(true) }))
  expect(await screen.findByText('the app')).toBeInTheDocument()
})

it('a key whose test did not pass is not called connected, and setup can only continue knowingly', async () => {
  const fake = show((req) => {
    if (req.path === '/api/setup') return { status: 200, body: setupBody(false) }
    if (req.path === '/api/providers/anthropic/test') return { status: 200, body: { ok: false, error: 'HTTP 401 Unauthorized' } }
    return { status: 200, body: {} }
  })
  // One page now: choosing the provider and connecting it are the same step.
  fireEvent.click(await screen.findByRole('radio', { name: /Anthropic/ }))
  fireEvent.change(screen.getByLabelText('API key'), { target: { value: 'sk-secret' } })
  fireEvent.click(screen.getByRole('button', { name: 'Save and test' }))
  expect(await screen.findByText('Anthropic did not pass the test')).toBeInTheDocument()
  expect(screen.queryByText(/Connected to/)).toBeNull()
  expect(screen.queryByRole('button', { name: /^Continue$/ })).toBeNull()
  expect(screen.getByRole('button', { name: /Continue anyway/ })).toBeInTheDocument()
  // The typed key is gone from the page once it was sent.
  expect(screen.getByLabelText('API key')).toHaveValue('')
  expect(fake.seen.some((r) => r.path === '/api/providers' && JSON.stringify(r.body).includes('sk-secret'))).toBe(true)
})

it('coming back to the window does not read the setup state again', async () => {
  const fake = show(() => ({ status: 200, body: setupBody(false) }))
  expect(await screen.findByRole('radiogroup', { name: 'Model provider' })).toBeInTheDocument()
  const reads = () => fake.seen.filter((r) => r.path === '/api/setup').length
  const before = reads()
  fireEvent.focus(window)
  expect(reads()).toBe(before)
})

it('a setup state refused with 403 says that access has to be set up first', async () => {
  show(() => ({ status: 403, body: { error: 'access control must be configured first', code: 'access_control_required' } }))
  expect(await screen.findByText('Set up access first')).toBeInTheDocument()
  expect(screen.getByText(/seal access-control enroll/)).toBeInTheDocument()
})

it('continuing without a working provider makes the chosen one the default, so a reload goes straight in', async () => {
  const ollama = { ...anthropic, id: 'ollama', label: 'ollama', configured: true, readiness: 'not-running' }
  const fake = show((req) => {
    if (req.path === '/api/setup') return { status: 200, body: { ...setupBody(false), providers: [ollama] } }
    return { status: 200, body: { provider: 'ollama' } }
  })
  fireEvent.click(await screen.findByRole('button', { name: 'Continue without a working provider' }))
  fireEvent.click(screen.getByRole('button', { name: 'Open Seal' }))
  expect(await screen.findByText('the app')).toBeInTheDocument()
  expect(fake.seen.find((r) => r.method === 'PUT')).toMatchObject({ path: '/api/providers/default', body: { provider: 'ollama' } })
})

it('when the default could not be saved, Seal says so and stays on setup', async () => {
  const ollama = { ...anthropic, id: 'ollama', label: 'ollama', configured: true, readiness: 'not-running' }
  show((req) => {
    if (req.path === '/api/setup') return { status: 200, body: { ...setupBody(false), providers: [ollama] } }
    return { status: 500, body: { error: 'disk full' } }
  })
  fireEvent.click(await screen.findByRole('button', { name: 'Continue without a working provider' }))
  fireEvent.click(screen.getByRole('button', { name: 'Open Seal' }))
  expect(await screen.findByText(/disk full/)).toBeInTheDocument()
  expect(screen.queryByText('the app')).toBeNull()
})

it('the provider list names the model each provider would use', async () => {
  show(() => ({ status: 200, body: { ...setupBody(false), providers: [{ ...anthropic, model: 'claude-opus-4-8' }] } }))
  expect(await screen.findByText('claude-opus-4-8')).toBeInTheDocument()
})

// ---------- the rail's line for the provider step (B7) ----------
//
// One function now says what three used to. It is module-private to this file's
// component, so it is exercised through the rail the gate renders — not through
// ProviderStep, which cannot reach it.
//
// The rail renders once a step is done, so each case drives the flow to the
// completion page and reads the Provider row's hint from there.

it('a rejected key, an unreachable provider and a throttled test read differently in the rail', async () => {
  // Driven through the page's own button, so the state is the flow's, not a prop.
  const run = async (answer: unknown) => {
    const fake = show((req) => {
      if (req.path === '/api/setup') return { status: 200, body: { ...setupBody(false), providers: [{ ...anthropic, configured: true, isDefault: false }] } }
      if (req.path.startsWith('/api/providers/') && req.path.endsWith('/test')) return { status: 200, body: answer }
      return { status: 200, body: {} }
    })
    fireEvent.click(await screen.findByRole('radio', { name: /Anthropic/ }))
    fireEvent.click(screen.getByRole('button', { name: /^Use Anthropic and test/ }))
    await screen.findByRole('button', { name: /Continue anyway|^Continue$/ })
    return fake
  }
  // Rejected: a failure, said in the rail.
  await run({ ok: false, cause: 'provider-key-rejected', models: null })
  expect(await screen.findByText('Key rejected')).toBeInTheDocument()

  // Unreachable: also a failure, and the key is named as saved.
  await run({ ok: false, cause: 'provider-timeout', models: null })
  expect(await screen.findByText(/Couldn’t reach it/)).toBeInTheDocument()
})

it('a throttled test is not a failure: the rail says "not tested", never "rejected"', async () => {
  show((req) => {
    if (req.path === '/api/setup') return { status: 200, body: { ...setupBody(false), providers: [{ ...anthropic, configured: true, isDefault: false }] } }
    if (req.path.startsWith('/api/providers/') && req.path.endsWith('/test')) return { status: 200, body: { ok: false, cause: 'provider-rate-limited', models: null } }
    return { status: 200, body: {} }
  })
  fireEvent.click(await screen.findByRole('radio', { name: /Anthropic/ }))
  fireEvent.click(screen.getByRole('button', { name: /^Use Anthropic and test/ }))
  expect(await screen.findByRole('button', { name: 'Continue (key not tested)' })).toBeInTheDocument()
  expect(screen.queryByText('Key rejected')).toBeNull()
})

it('a passing test offers Continue, and the step is still current until it is left', async () => {
  show((req) => {
    if (req.path === '/api/setup') return { status: 200, body: { ...setupBody(false), providers: [{ ...anthropic, configured: true, isDefault: false }] } }
    if (req.path.startsWith('/api/providers/') && req.path.endsWith('/test')) return { status: 200, body: { ok: true, cause: null, models: 38, verified: true, latencyMs: 212 } }
    return { status: 200, body: {} }
  })
  fireEvent.click(await screen.findByRole('radio', { name: /Anthropic/ }))
  fireEvent.click(screen.getByRole('button', { name: /^Use Anthropic and test/ }))
  expect(await screen.findByRole('button', { name: 'Continue' })).toBeInTheDocument()
  // The rail's provider row is where the person still is, so it says so.
  const rail = screen.getByRole('list', { name: 'Setup steps' })
  expect(rail).toHaveTextContent('Choose a provider')
  expect(rail).not.toHaveTextContent('Connect it')
})
