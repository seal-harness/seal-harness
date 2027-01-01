import { act, cleanup, fireEvent, render, screen } from '@testing-library/react'
import { getLists } from '../../core/api/sessions'
import { createGate, type PasskeyDevice } from '../../core/auth/gate'
import { AccessGate } from './AccessGate'
import { portsAnswering, stubMatchMedia, withPorts } from './testing'

beforeEach(stubMatchMedia)
afterEach(() => { cleanup(); vi.unstubAllGlobals() })

const device: PasskeyDevice = { support: () => 'ok', create: async () => ({ ok: true, body: {} }), get: async () => ({ ok: true, body: {} }) }

const statusPorts = (body: object) => portsAnswering((req) => (req.path === '/api/auth/status' ? { status: 200, body } : null))

const signedOut = { state: 'passkey', authenticated: false, origin: null, rp_id: 'seal.test', usable_credentials: 1, enrollment_via: 'none' }

it('a signed-out browser sees the sign-in screen, not the app', async () => {
  const gate = createGate(statusPorts(signedOut).ports, device)
  render(<AccessGate gate={gate} support="ok">{() => <p>the app</p>}</AccessGate>, { wrapper: withPorts })
  expect(await screen.findByRole('heading', { name: 'Sign in to Seal Harness' })).toBeInTheDocument()
  expect(screen.queryByText('the app')).toBeNull()
})

it('a signed-in browser sees the app', async () => {
  const gate = createGate(statusPorts({ ...signedOut, authenticated: true }).ports, device)
  render(<AccessGate gate={gate} support="ok">{(a) => <p>the app {a.protected ? 'protected' : 'open'}</p>}</AccessGate>, { wrapper: withPorts })
  expect(await screen.findByText('the app protected')).toBeInTheDocument()
})

it('over plain HTTP the passkey button is off and the page says why', async () => {
  const gate = createGate(statusPorts({ ...signedOut, state: 'unconfigured', usable_credentials: 0, enrollment_via: 'cli_window' }).ports, device)
  render(<AccessGate gate={gate} support="insecure">{() => <p>the app</p>}</AccessGate>, { wrapper: withPorts })
  expect(await screen.findByRole('heading', { name: 'Protect this page' })).toBeInTheDocument()
  expect(screen.getByText('Passkeys are not available at this address')).toBeInTheDocument()
  expect(screen.getByRole('button', { name: 'Register a passkey' })).toBeDisabled()
})

it('coming back to the window checks nothing; a 401 from a request shows the sign-in screen', async () => {
  let signedIn = true
  const fake = portsAnswering((req) => {
    if (req.path === '/api/auth/status') return { status: 200, body: { ...signedOut, authenticated: signedIn } }
    return { status: 401, body: { error: 'sign in' } }
  })
  const gate = createGate(fake.ports, device)
  render(<AccessGate gate={gate} support="ok">{() => <p>the app</p>}</AccessGate>, { wrapper: withPorts })
  expect(await screen.findByText('the app')).toBeInTheDocument()
  const checks = () => fake.seen.filter((r) => r.path === '/api/auth/status').length
  expect(checks()).toBe(1)

  fireEvent.focus(window)
  expect(checks()).toBe(1)

  signedIn = false
  await act(async () => { await getLists(fake.ports) })
  expect(await screen.findByRole('heading', { name: 'Sign in to Seal Harness' })).toBeInTheDocument()
  expect(screen.queryByText('the app')).toBeNull()
  expect(checks()).toBe(2)
})

it('in front of the app, coming back to the window checks again', async () => {
  const fake = statusPorts(signedOut)
  const gate = createGate(fake.ports, device)
  render(<AccessGate gate={gate} support="ok">{() => <p>the app</p>}</AccessGate>, { wrapper: withPorts })
  await screen.findByRole('heading', { name: 'Sign in to Seal Harness' })
  const checks = () => fake.seen.filter((r) => r.path === '/api/auth/status').length
  expect(checks()).toBe(1)
  fireEvent.focus(window)
  await vi.waitFor(() => expect(checks()).toBe(2))
})

it('a pasted enrolment link is used to register', async () => {
  const fake = portsAnswering((req) => {
    if (req.path === '/api/auth/status') return { status: 200, body: { ...signedOut, state: 'unconfigured', usable_credentials: 0, enrollment_via: 'cli_token' } }
    if (req.path === '/api/auth/register/options') return { status: 200, body: { challenge: 'AAAA' } }
    return null
  })
  const gate = createGate(fake.ports, device)
  render(<AccessGate gate={gate} support="ok">{() => <p>the app</p>}</AccessGate>, { wrapper: withPorts })
  await screen.findByRole('heading', { name: 'Protect this page' })
  expect(screen.getByRole('button', { name: 'Register a passkey' })).toBeDisabled()
  fireEvent.change(screen.getByLabelText('Enrolment link or code'), { target: { value: 'http://localhost:8080/#enroll=ABC123' } })
  fireEvent.click(screen.getByRole('button', { name: 'Use it' }))
  expect(await screen.findByText(/Enrolment link received/)).toBeInTheDocument()
  fireEvent.click(screen.getByRole('button', { name: 'Register a passkey' }))
  await vi.waitFor(() => expect(fake.seen.some((r) => r.path === '/api/auth/register/options' && r.headers?.['X-Seal-Enroll-Token'] === 'abc123')).toBe(true))
})

it('says when the page was opened at another address than passkeys are checked at, with a link', async () => {
  const gate = createGate(statusPorts({ ...signedOut, origin: 'https://seal.example' }).ports, device)
  render(<AccessGate gate={gate} support="ok">{() => <p>the app</p>}</AccessGate>, { wrapper: withPorts })
  expect(await screen.findByText('Open Seal at its own address')).toBeInTheDocument()
  expect(screen.getByRole('link', { name: 'Open https://seal.example' })).toHaveAttribute('href', 'https://seal.example')
})

it('says why a new passkey is needed when the old ones were made for another address', async () => {
  const gate = createGate(statusPorts({ ...signedOut, usable_credentials: 0, rp_mismatch: true, origin: window.location.origin }).ports, device)
  render(<AccessGate gate={gate} support="ok">{() => <p>the app</p>}</AccessGate>, { wrapper: withPorts })
  expect(await screen.findByText('The passkeys Seal has were made for another address')).toBeInTheDocument()
  expect(screen.queryByText('Open Seal at its own address')).toBeNull()
})
