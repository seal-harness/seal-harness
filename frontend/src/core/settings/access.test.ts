import type { PasskeyDevice } from '../auth/gate'
import { createFakePorts } from '../connection/fakePorts'
import type { HttpRequest, HttpResponse } from '../ports'
import { createAccessPage, labelProblem } from './access'

const tick = () => new Promise((done) => setTimeout(done))

const keys = [{ id: 'k1', label: 'Laptop', created_at: '2026-11-12T10:26:00Z', sign_count: 3, rp_id: 'localhost', added_via: 'cli_token', current: true }]
const options = { challenge: 'Y2g', rpId: 'localhost', timeout: 1000, userVerification: 'required' }

function setup(answer: (req: HttpRequest) => HttpResponse | undefined, device: Partial<PasskeyDevice> = {}) {
  const fake = createFakePorts()
  const stored: string[] = []
  const set = fake.ports.tabStore.set
  fake.ports.tabStore.set = (k, v) => { stored.push(`${k}=${v}`); set(k, v) }
  const reqs: HttpRequest[] = []
  fake.ports.http = (req) => {
    reqs.push(req)
    const a = answer(req)
    if (a) return Promise.resolve(a)
    if (req.path === '/api/auth/credentials' && req.method === 'GET') return Promise.resolve({ status: 200, body: keys })
    if (req.path === '/api/auth/status') return Promise.resolve({ status: 200, body: { state: 'passkey', authenticated: true, origin: null, rp_id: 'localhost', usable_credentials: 1, enrollment_via: 'none' } })
    if (req.path === '/api/auth/enroll/options') return Promise.resolve({ status: 200, body: options })
    return Promise.resolve({ status: 404, body: { error: 'no such endpoint' } })
  }
  const passkeys: PasskeyDevice = {
    support: () => 'ok',
    get: () => Promise.resolve({ ok: true, body: { rawId: 'r', clientDataJSON: 'c', authenticatorData: 'a', signature: 's' } }),
    create: () => Promise.resolve({ ok: true, body: { rawId: 'r', clientDataJSON: 'c', attestationObject: 'o' } }),
    ...device,
  }
  return { page: createAccessPage(fake.ports, passkeys), reqs, stored }
}

it('opening the page sends no write', async () => {
  const { page, reqs } = setup(() => undefined)
  await tick()
  expect(page.list.get().data?.[0]).toMatchObject({ id: 'k1', label: 'Laptop', current: true })
  expect(reqs.every((r) => r.method === 'GET')).toBe(true)
})

it('a link is made after the passkey prompt, shown with its end time, and never written to the tab', async () => {
  const { page, reqs, stored } = setup((req) => (req.path === '/api/auth/enroll/verify'
    ? { status: 200, body: { ok: true, grant_token: 'tok-secret', grant_expires_at: '2026-11-30T12:05:00Z', enroll_url: 'https://seal.example/#enroll=tok-secret' } }
    : undefined))
  await page.makeLink()
  expect(page.link.get()).toEqual({ phase: 'ready', url: 'https://seal.example/#enroll=tok-secret', expiresAt: Date.parse('2026-11-30T12:05:00Z') })
  expect(reqs.find((r) => r.path === '/api/auth/enroll/verify')?.body).toMatchObject({ grant: 'portable', force: false })
  expect(stored.join('\n')).not.toContain('tok-secret')
})

it('a closed prompt is not shown as a made link and sends nothing more', async () => {
  const { page, reqs } = setup(() => undefined, { get: () => Promise.resolve({ ok: false, code: 'not_allowed', message: 'cancelled' }) })
  await page.makeLink()
  expect(page.link.get()).toEqual({ phase: 'cancelled' })
  expect(reqs.some((r) => r.path === '/api/auth/enroll/verify')).toBe(false)
})

it('a link that is already waiting is reported, and replacing it asks for a new one', async () => {
  let calls = 0
  const { page, reqs } = setup((req) => {
    if (req.path !== '/api/auth/enroll/verify') return undefined
    calls++
    return calls === 1
      ? { status: 409, body: { error: 'an enrollment grant minted via ui_token is already armed', code: 'grant_outstanding' } }
      : { status: 200, body: { grant_token: 't', grant_expires_at: null, enroll_url: null } }
  })
  await page.makeLink()
  expect(page.link.get()).toEqual({ phase: 'waiting-elsewhere' })
  await page.makeLink(true)
  expect(page.link.get()).toEqual({ phase: 'ready', url: null, expiresAt: null })
  expect(reqs.filter((r) => r.path === '/api/auth/enroll/verify').map((r) => (r.body as { force: boolean }).force)).toEqual([false, true])
})

it('a refused rename keeps the old name', async () => {
  const { page } = setup((req) => (req.method === 'PUT' ? { status: 400, body: { error: 'the label must not be empty', code: 'invalid_label' } } : undefined))
  await tick()
  expect((await page.rename.start({ id: 'k1', label: 'Desk key' })).phase).toBe('refused')
  expect(page.list.get().data?.[0]?.label).toBe('Laptop')
  expect(labelProblem('  ')).toBe('Add a name.')
  expect(labelProblem('x'.repeat(65))).toMatch(/64/)
})

it('adding a passkey in this browser confirms first, then registers with the grant it got', async () => {
  const { page, reqs } = setup((req) => {
    if (req.path === '/api/auth/enroll/verify') return { status: 200, body: { grant_token: 'g1' } }
    if (req.path === '/api/auth/credentials/options') return { status: 200, body: { challenge: 'Y2g', rp: { id: 'localhost', name: 'Seal' }, user: { id: 'dQ', name: 'u', displayName: 'u' }, pubKeyCredParams: [], timeout: 1, attestation: 'none', authenticatorSelection: {} } }
    if (req.path === '/api/auth/credentials/verify') return { status: 200, body: { ok: true } }
    return undefined
  })
  await page.addInThisBrowser()
  expect(page.addHere.get()).toEqual({ phase: 'done' })
  const verify = reqs.find((r) => r.path === '/api/auth/credentials/verify')
  expect(verify?.headers).toEqual({ 'X-Seal-Enroll-Token': 'g1' })
})
