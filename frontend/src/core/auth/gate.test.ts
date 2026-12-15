import type { AuthStatus } from '../api/auth'
import { createFakePorts } from '../connection/fakePorts'
import type { HttpRequest, HttpResponse } from '../ports'
import { reportSignedOut } from './signedOut'
import { createGate, gateScreen, passkeysElsewhere, wrongAddress, GATE_RETRY, type DeviceResult, type GateState, type PasskeyDevice } from './gate'
import { backoffDelay } from '../connection/backoff'

const status = (p: Partial<AuthStatus> = {}): AuthStatus => ({
  state: 'passkey', authenticated: false, origin: null, rp_id: 'seal.test',
  usable_credentials: 1, enrollment_via: 'none', ...p,
})

const base: GateState = { load: 'ready', checking: false, status: status(), lastTried: null, token: null, busy: null, failure: null, addingDevice: false }

function setup(route: (req: HttpRequest) => HttpResponse | null, answers: { create?: DeviceResult; get?: DeviceResult } = {}) {
  const fake = createFakePorts()
  const seen: string[] = []
  fake.ports.http = (req) => {
    seen.push(`${req.method} ${req.path}${req.headers?.['X-Seal-Enroll-Token'] ? ` token=${req.headers['X-Seal-Enroll-Token']}` : ''}`)
    const res = route(req)
    return res ? Promise.resolve(res) : new Promise(() => {})
  }
  const options = { status: 200, body: { challenge: 'AAAA' } }
  const passkeys: PasskeyDevice = {
    support: () => 'ok',
    create: async () => answers.create ?? { ok: true, body: { rawId: 'x' } },
    get: async () => answers.get ?? { ok: true, body: { rawId: 'y' } },
  }
  const gate = createGate(fake.ports, passkeys)
  return { fake, gate, seen, options }
}

it('decides between sign-in, adding a device, setup and the app from the status', () => {
  expect(gateScreen(base)).toEqual({ kind: 'sign-in' })
  expect(gateScreen({ ...base, addingDevice: true })).toEqual({ kind: 'enrol', mode: 'add' })
  expect(gateScreen({ ...base, token: 'abc' })).toEqual({ kind: 'enrol', mode: 'add' })
  expect(gateScreen({ ...base, status: status({ authenticated: true }) })).toEqual({ kind: 'pass', protected: true })
  expect(gateScreen({ ...base, status: status({ state: 'open', usable_credentials: 0 }) })).toEqual({ kind: 'pass', protected: false })
  expect(gateScreen({ ...base, status: status({ state: 'unconfigured', usable_credentials: 0 }) })).toEqual({ kind: 'enrol', mode: 'first' })
  // Passkeys made for another address can't sign in here: register a new one.
  expect(gateScreen({ ...base, status: status({ usable_credentials: 0 }) })).toEqual({ kind: 'enrol', mode: 'first' })
})

it('shows "cannot reach Seal" before any answer, but a failed re-check keeps an open app open', () => {
  expect(gateScreen({ ...base, status: null, load: 'checking' })).toEqual({ kind: 'checking' })
  expect(gateScreen({ ...base, status: null, load: 'unreachable' })).toEqual({ kind: 'unreachable' })
  expect(gateScreen({ ...base, load: 'unreachable' })).toEqual({ kind: 'unreachable' })
  expect(gateScreen({ ...base, load: 'unreachable', status: status({ authenticated: true }) })).toEqual({ kind: 'pass', protected: true })
})

it('tries again by itself after the server gave no answer', async () => {
  let up = false
  const { fake, gate } = setup((req) => (req.path === '/api/auth/status' && up ? { status: 200, body: status() } : { status: 502, body: null }))
  await gate.refresh()
  expect(gate.get().load).toBe('unreachable')
  // Trying again keeps the page in place instead of flashing another screen.
  void gate.refresh()
  expect(gateScreen(gate.get())).toEqual({ kind: 'unreachable' })
  expect(gate.get().checking).toBe(true)
  await vi.waitFor(() => expect(gate.get().checking).toBe(false))
  up = true
  // Two failed refreshes have queued the second retry, so let that one come due.
  fake.advance(backoffDelay(1, GATE_RETRY))
  await vi.waitFor(() => expect(gate.get().load).toBe('ready'))
  expect(gateScreen(gate.get())).toEqual({ kind: 'sign-in' })
})

it('a closed sign-in prompt is a cancel, not a server failure, and nothing is verified', async () => {
  const t = setup(
    (req) => (req.path === '/api/auth/status' ? { status: 200, body: status() } : req.path === '/api/auth/login/options' ? t.options : null),
    { get: { ok: false, code: 'not_allowed', message: 'closed' } },
  )
  await t.gate.refresh()
  await t.gate.signIn()
  expect(t.gate.get()).toMatchObject({ busy: null, failure: { kind: 'cancelled' } })
  expect(t.seen).not.toContain('POST /api/auth/login/verify')
})

it('a refused link is forgotten and reported as refused', async () => {
  const t = setup((req) =>
    req.path === '/api/auth/status' ? { status: 200, body: status({ state: 'unconfigured', usable_credentials: 0, enrollment_via: 'cli_token' }) }
    : req.path === '/api/auth/register/options' ? { status: 403, body: { error: 'grant invalid', code: 'grant_invalid' } }
    : null)
  t.gate.useLink('abc')
  await t.gate.refresh()
  await t.gate.register()
  expect(t.seen).toContain('POST /api/auth/register/options token=abc')
  expect(t.gate.get()).toMatchObject({ token: null, failure: { kind: 'link-refused' } })
  expect(t.fake.ports.tabStore.get('seal.enroll-token')).toBeNull()
})

it('registering with a link spends the token and re-reads the status', async () => {
  let enrolled = false
  const t = setup((req) => {
    if (req.path === '/api/auth/status') return { status: 200, body: enrolled ? status({ authenticated: true }) : status({ state: 'unconfigured', usable_credentials: 0 }) }
    if (req.path === '/api/auth/register/options') return t.options
    if (req.path === '/api/auth/register/verify') { enrolled = true; return { status: 200, body: { ok: true } } }
    return null
  })
  t.gate.useLink('abc')
  await t.gate.refresh()
  await t.gate.register()
  expect(t.seen).toContain('POST /api/auth/register/verify token=abc')
  expect(t.gate.get().token).toBeNull()
  expect(gateScreen(t.gate.get())).toEqual({ kind: 'pass', protected: true })
})

it('a 401 from any request, or a refused stream, checks sign-in once; nothing else re-checks', async () => {
  let signedIn = true
  const { gate, seen } = setup((req) => {
    if (req.path === '/api/auth/status') return { status: 200, body: status({ authenticated: signedIn }) }
    return { status: 401, body: null }
  })
  const unfollow = gate.follow()
  await gate.refresh()
  expect(gateScreen(gate.get())).toEqual({ kind: 'pass', protected: true })
  const checks = () => seen.filter((s) => s === 'GET /api/auth/status').length
  expect(checks()).toBe(1)

  signedIn = false
  reportSignedOut()
  // A second hint while the check runs does not start another.
  reportSignedOut()
  await vi.waitFor(() => expect(gate.get().checking).toBe(false))
  expect(checks()).toBe(2)
  expect(gateScreen(gate.get())).toEqual({ kind: 'sign-in' })

  unfollow()
  reportSignedOut()
  expect(checks()).toBe(2)
})

it('a hint during a sign-in is left to the sign-in', async () => {
  const { gate, seen } = setup((req) => (req.path === '/api/auth/status' ? { status: 200, body: status() } : null))
  const unfollow = gate.follow()
  await gate.refresh()
  void gate.signIn()
  expect(gate.get().busy).toBe('sign-in')
  reportSignedOut()
  expect(seen.filter((s) => s === 'GET /api/auth/status')).toHaveLength(1)
  unfollow()
})

it('signing out asks the server to end this sign-in, then the status says signed out', async () => {
  let signedIn = true
  const t = setup((req) => {
    if (req.path === '/api/auth/status') return { status: 200, body: status({ authenticated: signedIn }) }
    if (req.path === '/api/auth/logout') { signedIn = false; return { status: 200, body: {} } }
    return null
  })
  await t.gate.refresh()
  expect(gateScreen(t.gate.get())).toEqual({ kind: 'pass', protected: true })
  const r = await t.gate.signOut()
  expect(r.ok).toBe(true)
  expect(t.seen).toContain('POST /api/auth/logout')
  expect(gateScreen(t.gate.get())).toEqual({ kind: 'sign-in' })
})

it('a refused sign-out says why and keeps the app open', async () => {
  const t = setup((req) =>
    req.path === '/api/auth/status' ? { status: 200, body: status({ authenticated: true }) }
    : req.path === '/api/auth/logout' ? { status: 500, body: { error: 'disk full' } } : null)
  await t.gate.refresh()
  const r = await t.gate.signOut()
  expect(r.ok).toBe(false)
  expect(gateScreen(t.gate.get())).toEqual({ kind: 'pass', protected: true })
})

it('names the address passkeys are checked at when this page was opened at another', () => {
  expect(wrongAddress(status({ origin: 'https://seal.test' }), 'http://192.168.1.2:8080')).toBe('https://seal.test')
  expect(wrongAddress(status({ origin: 'https://seal.test' }), 'https://seal.test')).toBeNull()
  expect(wrongAddress(status({ origin: null }), 'https://seal.test')).toBeNull()
})

it('tells passkeys made for another address from no passkeys at all', () => {
  expect(passkeysElsewhere(status({ usable_credentials: 0, rp_mismatch: true }))).toBe(true)
  expect(passkeysElsewhere(status({ usable_credentials: 0, rp_mismatch: false }))).toBe(false)
  expect(passkeysElsewhere(status({ usable_credentials: 1, rp_mismatch: true }))).toBe(false)
  expect(passkeysElsewhere(status({ state: 'unconfigured', usable_credentials: 0, rp_mismatch: true }))).toBe(false)
})
