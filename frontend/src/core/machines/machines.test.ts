import { createFakePorts } from '../connection/fakePorts'
import type { HttpRequest, HttpResponse } from '../ports'
import {
  createMachinesPage, emptyMachineForm, type MachineForm, withLocalDefault, formOfMachine, machineChanged, machineFieldsProblem, machineNameProblem, machinePatch, newMachineBody, newMachineProblem,
} from './machines'

const tick = () => new Promise((done) => setTimeout(done))

const wire = (name: string, more: Record<string, unknown> = {}) => ({
  name, host: `${name}.example.test`, user: 'seal', port: 22, workspace: '/srv/seal', is_default: false, is_local: false, selectable: true, reason: null, summary: `${name}.example.test · seal`, ...more,
})
const local = { name: 'local', host: null, user: null, port: null, workspace: null, is_default: true, is_local: true, selectable: true, reason: null, summary: 'this machine' }
const detail = (name: string, more: Record<string, unknown> = {}) => ({
  name, host: `${name}.example.test`, user: 'seal', port: 22, workspace: '/srv/seal',
  is_default: false, is_local: false, auth: null, key_algorithm: null, password_set: false, key_seal_owned: false, ...more,
})

it('a new name follows the rules Seal applies, and is not one already used', () => {
  expect(machineNameProblem('', [])).toBe('Add a name.')
  expect(machineNameProblem('a'.repeat(65), [])).toMatch(/64/)
  expect(machineNameProblem('linux builder', [])).toMatch(/letters, digits/)
  expect(machineNameProblem('local', [])).toMatch(/kept for Seal/)
  expect(machineNameProblem('default', [])).toMatch(/kept for Seal/)
  expect(machineNameProblem('-x', [])).toMatch(/dash or a dot/)
  expect(machineNameProblem('.x', [])).toMatch(/dash or a dot/)
  expect(machineNameProblem('builder', ['builder'])).toMatch(/already exists/)
  expect(machineNameProblem('linux-builder_2.a', ['builder'])).toBeNull()
  expect(machineNameProblem('a'.repeat(64), [])).toBeNull()
})

it('host, user and workspace are needed; the port is empty or 1 to 65535', () => {
  const f = { ...emptyMachineForm(), name: 'b', host: 'h', user: 'u', workspace: '/w' }
  expect(machineFieldsProblem(f)).toBeNull()
  expect(machineFieldsProblem({ ...f, host: ' ' })).toMatch(/host, a user and a workspace/)
  expect(machineFieldsProblem({ ...f, user: '' })).toMatch(/host, a user and a workspace/)
  expect(machineFieldsProblem({ ...f, workspace: '' })).toMatch(/host, a user and a workspace/)
  for (const port of ['0', '65536', 'x', '22.5', '-1']) expect(machineFieldsProblem({ ...f, port })).toMatch(/1 to 65535/)
  for (const port of ['1', '2222', '65535', ' 22 ']) expect(machineFieldsProblem({ ...f, port })).toBeNull()
  expect(newMachineProblem({ ...f, name: 'local' }, [])).toMatch(/kept for Seal/)
})

it('an empty port is left out: 22 for a new machine, the stored port for a change', () => {
  const f = { name: ' b ', host: ' h ', user: 'u', port: '', workspace: '/w', key: '' } as MachineForm
  expect(newMachineBody(f)).toEqual({ name: 'b', host: 'h', user: 'u', workspace: '/w', auth: 'key' })
  expect(newMachineBody({ ...f, port: '2222' })).toEqual({ name: 'b', host: 'h', user: 'u', port: 2222, workspace: '/w', auth: 'key' })
  expect(machinePatch(f)).toEqual({ host: 'h', user: 'u', workspace: '/w', auth: 'key' })
  expect(JSON.stringify(machinePatch(f))).not.toContain('port')
  expect(machinePatch({ ...f, port: '2222' })).toEqual({ host: 'h', user: 'u', port: 2222, workspace: '/w', auth: 'key' })
})

it('asking Seal to make a key survives the body builders, for a new machine and a change', () => {
  // The regression this guards: "generate" used to be expressed as an empty `key`
  // string, which both body builders drop as "nothing set". Pressing Make a key
  // therefore sent no key field at all and Seal made nothing — silently.
  const f = { name: 'b', host: 'h', user: 'u', port: '', workspace: '/w', key: '' } as MachineForm
  expect(newMachineBody(f)).not.toHaveProperty('key')
  expect(machinePatch(f)).not.toHaveProperty('key')

  const asking = { ...f, auth: 'generate' as const }
  expect(newMachineBody(asking)).toMatchObject({ auth: 'generate' })
  expect(newMachineBody(asking)).not.toHaveProperty('key')
  const pending = { ...asking, pendingKey: { token: 'a'.repeat(32), publicKey: 'ssh-ed25519 AAA' } }
  expect(newMachineBody(pending)).toMatchObject({ auth: 'generate', pending_key: 'a'.repeat(32) })
  expect(machinePatch(pending)).toMatchObject({ auth: 'generate', pending_key: 'a'.repeat(32) })
  // And the port is still omitted, so the two behaviours stay independent.
  expect(newMachineBody(asking)).not.toHaveProperty('port')
})

it('a passphrase answer is sent as typed once or as a stored secret name', () => {
  const f = { ...emptyMachineForm(), name: 'b', host: 'h', user: 'u', workspace: '/w', key: '/k' }
  const typed = machinePatch({ ...f, keyPassphrase: { kind: 'passphrase', value: 'hunter2' } })
  expect(typed).toMatchObject({ key_passphrase: 'hunter2' })
  expect(typed).not.toHaveProperty('key_passphrase_secret')
  const stored = machinePatch({ ...f, keyPassphrase: { kind: 'secret', name: 'MY_PASS' } })
  expect(stored).toMatchObject({ key_passphrase_secret: 'MY_PASS' })
  expect(stored).not.toHaveProperty('key_passphrase')
})

it('Use no key sends the explicit clear spelling, and only that', () => {
  const f = { ...emptyMachineForm(), name: 'b', host: 'h', user: 'u', workspace: '/w', auth: 'key' as const, key: '', clearKey: true }
  expect(machinePatch(f)).toMatchObject({ auth: 'none' })
  expect(machinePatch({ ...f, clearKey: false })).not.toHaveProperty('password')
  expect(machinePatch({ ...f, clearKey: false })).toMatchObject({ auth: 'key' })
})

it('a named key file is sent as given, and clears any generate request', () => {
  const f = { name: 'b', host: 'h', user: 'u', port: '', workspace: '/w', key: '  /home/me/.ssh/id  ' } as MachineForm
  expect(machinePatch(f)).toHaveProperty('key', '/home/me/.ssh/id')
  expect(newMachineBody(f)).toHaveProperty('key', '/home/me/.ssh/id')
  // Typing a path wins over a stale generate flag.
  expect(machinePatch({ ...f, auth: 'key' })).toHaveProperty('key', '/home/me/.ssh/id')
})

it('asking for a key counts as a change, and reverting is not', () => {
  const d = { name: 'b', host: 'h', user: 'u', port: 22, workspace: '/w', isDefault: false, isLocal: false, key: null, keyPublic: null, auth: null, keyAlgorithm: null, passwordSet: false, keySealOwned: false, os: null }
  expect(machineChanged(d, { ...formOfMachine(d), auth: 'generate', pendingKey: { token: 't', publicKey: 'p' } })).toBe(true)
  expect(machineChanged(d, formOfMachine(d))).toBe(false)
})

it('a form is changed only when it says something other than what is stored', () => {
  const d = { name: 'b', host: 'h', user: 'u', port: 22, workspace: '/w', isDefault: false, isLocal: false, key: null, keyPublic: null, auth: null, keyAlgorithm: null, passwordSet: false, keySealOwned: false, os: null }
  expect(formOfMachine(d)).toMatchObject({ name: 'b', host: 'h', user: 'u', port: '22', workspace: '/w', key: '', auth: 'key' })
  expect(machineChanged(d, formOfMachine(d))).toBe(false)
  expect(machineChanged(d, { ...formOfMachine(d), port: '' })).toBe(false)
  expect(machineChanged({ ...d, port: 2222 }, { ...formOfMachine(d), port: '' })).toBe(false)
  expect(machineChanged(d, { ...formOfMachine(d), port: '2222' })).toBe(true)
  expect(machineChanged(d, { ...formOfMachine(d), host: ' h ' })).toBe(false)
  expect(machineChanged(d, { ...formOfMachine(d), user: 'v' })).toBe(true)
})

function gateway() {
  const fake = createFakePorts()
  const rows: Record<string, unknown>[] = [wire('zeta'), local, wire('alpha', { selectable: false, host: null, reason: 'host is required' })]
  const reqs: HttpRequest[] = []
  let answer: (req: HttpRequest) => HttpResponse | null = () => null
  fake.ports.http = (req: HttpRequest) => {
    reqs.push(req)
    const given = answer(req)
    if (given) return Promise.resolve(given)
    if (req.method === 'GET' && req.path === '/api/machines') return Promise.resolve({ status: 200, body: { machines: rows, default: 'local' } })
    return Promise.resolve({ status: 200, body: null })
  }
  return { fake, rows, reqs, answerWith: (fn: typeof answer) => { answer = fn } }
}

it('lists machines by name, with why one cannot be used', async () => {
  const g = gateway()
  const page = createMachinesPage(g.fake.ports)
  await tick()
  const ms = page.list.get().data ?? []
  expect(ms.map((m) => m.name)).toEqual(['alpha', 'local', 'zeta'])
  expect(ms[0]).toMatchObject({ selectable: false, reason: 'host is required' })
  expect(ms[1]).toMatchObject({ isLocal: true, isDefault: true, summary: 'this machine' })
})

it('adds a machine, opens it, and loads the list again; a bad name is never sent', async () => {
  const g = gateway()
  const page = createMachinesPage(g.fake.ports)
  await tick()
  const f = { name: 'zeta', host: 'h', user: 'u', port: '', workspace: '/w', key: '' } as MachineForm
  expect(await page.create(f)).toMatchObject({ ok: false, error: { kind: 'refused', message: 'A machine called zeta already exists.' } })
  expect(g.reqs.filter((r) => r.method === 'POST')).toEqual([])
  g.answerWith((req) => {
    if (req.method !== 'POST') return null
    g.rows.push(wire('beta'))
    return { status: 201, body: detail('beta') }
  })
  const made = await page.create({ ...f, name: 'beta', port: '2222' })
  expect(made.ok).toBe(true)
  expect(g.reqs.find((r) => r.method === 'POST')).toMatchObject({ path: '/api/machines', body: { name: 'beta', host: 'h', user: 'u', port: 2222, workspace: '/w', auth: 'key' } })
  expect(page.selection.get()).toEqual({ kind: 'item', id: 'beta' })
  expect((page.list.get().data ?? []).map((m) => m.name)).toContain('beta')
})

it("shows Seal's reason when it refuses, and changes nothing", async () => {
  const g = gateway()
  const page = createMachinesPage(g.fake.ports)
  await tick()
  g.answerWith((req) => (req.method === 'PUT' ? { status: 400, body: { error: 'host "localhost" is this machine' } } : null))
  const before = page.list.get()
  const r = await page.save('zeta', { name: 'zeta', host: 'localhost', user: 'u', port: '22', workspace: '/w', key: '' } as MachineForm)
  expect(r).toMatchObject({ ok: false, error: { kind: 'refused', message: 'host "localhost" is this machine' } })
  expect(page.list.get()).toBe(before)
})

it('saves a change, deletes, and makes a machine the default, each by its own route', async () => {
  const g = gateway()
  const page = createMachinesPage(g.fake.ports)
  await tick()
  g.answerWith((req) => (req.method === 'PUT' && req.path === '/api/machines/zeta' ? { status: 200, body: detail('zeta', { user: 'v' }) } : null))
  expect(await page.save('zeta', { name: 'zeta', host: 'zeta.example.test', user: 'v', port: '', workspace: '/srv/seal', key: '' } as MachineForm)).toMatchObject({ ok: true, value: { user: 'v' } })
  expect(g.reqs.find((r) => r.method === 'PUT')).toMatchObject({ method: 'PUT', path: '/api/machines/zeta', body: { host: 'zeta.example.test', user: 'v', workspace: '/srv/seal', auth: 'key' } })
  page.selection.choose({ kind: 'item', id: 'zeta' })
  g.answerWith((req) => (req.method === 'DELETE' ? { status: 204, body: null } : null))
  expect((await page.remove('zeta')).ok).toBe(true)
  expect(g.reqs.find((r) => r.method === 'DELETE')?.path).toBe('/api/machines/zeta')
  expect(page.selection.get()).toEqual({ kind: 'none' })
  expect((await page.makeDefault('local')).ok).toBe(true)
  expect(g.reqs.find((r) => r.path === '/api/machines/default')).toMatchObject({ method: 'PUT', body: { name: 'local' } })
})

it('with no default stored, local is the default: new sessions run there, so it shows so', async () => {
  const g = gateway()
  g.answerWith((req) => (req.method === 'GET' && req.path === '/api/machines'
    ? { status: 200, body: { machines: [wire('zeta'), { ...local, is_default: false }], default: null } } : null))
  const page = createMachinesPage(g.fake.ports)
  await tick()
  expect((page.list.get().data ?? []).map((m) => [m.name, m.isDefault])).toEqual([['local', true], ['zeta', false]])
  expect(withLocalDefault([wire('zeta')].map((w) => ({ ...w, isDefault: false, isLocal: false, selectable: true, reason: null, summary: null })), null)
    .map((m) => m.isDefault)).toEqual([false])
})
