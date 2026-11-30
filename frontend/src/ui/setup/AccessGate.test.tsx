import { render, screen } from '@testing-library/react'
import { createGate, type PasskeyDevice } from '../../core/auth/gate'
import { AccessGate } from './AccessGate'
import { portsAnswering, stubMatchMedia } from './testing'

beforeEach(stubMatchMedia)
afterEach(() => vi.unstubAllGlobals())

const device: PasskeyDevice = { support: () => 'ok', create: async () => ({ ok: true, body: {} }), get: async () => ({ ok: true, body: {} }) }

const statusPorts = (body: object) => portsAnswering((req) => (req.path === '/api/auth/status' ? { status: 200, body } : null))

const signedOut = { state: 'passkey', authenticated: false, origin: null, rp_id: 'seal.test', usable_credentials: 1, enrollment_via: 'none' }

it('a signed-out browser sees the sign-in screen, not the app', async () => {
  const gate = createGate(statusPorts(signedOut).ports, device)
  render(<AccessGate gate={gate} support="ok">{() => <p>the app</p>}</AccessGate>)
  expect(await screen.findByRole('heading', { name: 'Sign in to Seal Harness' })).toBeInTheDocument()
  expect(screen.queryByText('the app')).toBeNull()
})

it('a signed-in browser sees the app', async () => {
  const gate = createGate(statusPorts({ ...signedOut, authenticated: true }).ports, device)
  render(<AccessGate gate={gate} support="ok">{(a) => <p>the app {a.protected ? 'protected' : 'open'}</p>}</AccessGate>)
  expect(await screen.findByText('the app protected')).toBeInTheDocument()
})

it('over plain HTTP the passkey button is off and the page says why', async () => {
  const gate = createGate(statusPorts({ ...signedOut, state: 'unconfigured', usable_credentials: 0, enrollment_via: 'cli_window' }).ports, device)
  render(<AccessGate gate={gate} support="insecure">{() => <p>the app</p>}</AccessGate>)
  expect(await screen.findByRole('heading', { name: 'Protect this page' })).toBeInTheDocument()
  expect(screen.getByText('Passkeys are not available at this address')).toBeInTheDocument()
  expect(screen.getByRole('button', { name: 'Register a passkey' })).toBeDisabled()
})
