import { createFakePorts } from '../connection/fakePorts'
import type { HttpRequest } from '../ports'
import { createSecretsPage, secretNameProblem, secretValueProblem } from './secrets'

const tick = () => new Promise((done) => setTimeout(done))

function gateway(names: string[]) {
  const fake = createFakePorts()
  const stored: string[] = []
  const set = fake.ports.tabStore.set
  fake.ports.tabStore.set = (k, v) => { stored.push(`${k}=${v}`); set(k, v) }
  const reqs: HttpRequest[] = []
  fake.ports.http = (req) => {
    reqs.push(req)
    if (req.method === 'GET') return Promise.resolve({ status: 200, body: [...names] })
    if (req.method === 'POST') names.push((req.body as { name: string }).name)
    return Promise.resolve({ status: req.method === 'POST' ? 201 : 200, body: { name: 'x' } })
  }
  return { ports: fake.ports, stored, reqs }
}

it('a value is sent once and never kept in the tab', async () => {
  const g = gateway(['GITHUB_TOKEN'])
  const page = createSecretsPage(g.ports)
  await tick()
  expect((await page.replace('GITHUB_TOKEN', 'hunter2-value')).ok).toBe(true)
  expect((await page.add('NEW_KEY', 'other-value')).ok).toBe(true)
  expect(g.reqs.filter((r) => JSON.stringify(r.body ?? '').includes('hunter2-value'))).toHaveLength(1)
  expect(g.reqs.find((r) => r.method === 'PUT')).toMatchObject({ path: '/api/secrets/GITHUB_TOKEN', body: { value: 'hunter2-value' } })
  expect(g.reqs.find((r) => r.method === 'POST')).toMatchObject({ path: '/api/secrets', body: { name: 'NEW_KEY', value: 'other-value' } })
  expect(g.stored.join('\n')).not.toMatch(/hunter2-value|other-value/)
  expect(page.list.get().data).toEqual([{ name: 'GITHUB_TOKEN' }, { name: 'NEW_KEY' }])
  expect(page.selection.get()).toEqual({ kind: 'item', id: 'NEW_KEY' })
})

it('adding a name that exists is refused unless the replace was confirmed', async () => {
  const g = gateway(['GITHUB_TOKEN'])
  const page = createSecretsPage(g.ports)
  await tick()
  expect(await page.add('GITHUB_TOKEN', 'v')).toMatchObject({ ok: false, error: { kind: 'refused' } })
  expect(g.reqs.map((r) => r.method)).toEqual(['GET'])
  expect((await page.add('GITHUB_TOKEN', 'v', true)).ok).toBe(true)
  expect(g.reqs[1]).toMatchObject({ method: 'PUT', path: '/api/secrets/GITHUB_TOKEN' })
})

it('checks a new name', () => {
  expect(secretNameProblem('')).toMatch(/Add a name/)
  expect(secretNameProblem('has space')).toMatch(/letters, digits/)
  expect(secretNameProblem('OK_NAME-1')).toBeNull()
})

it('refuses a value of only spaces, as before', async () => {
  expect(secretValueProblem('')).toMatch(/Add a name and a value/)
  expect(secretValueProblem('   ')).toMatch(/only spaces/)
  expect(secretValueProblem(' x ')).toBeNull()
  const g = gateway(['GITHUB_TOKEN'])
  const page = createSecretsPage(g.ports)
  await tick()
  expect(await page.add('NEW_KEY', '   ')).toMatchObject({ ok: false, error: { kind: 'refused' } })
  expect(await page.replace('GITHUB_TOKEN', ' \t ')).toMatchObject({ ok: false, error: { kind: 'refused' } })
  expect(g.reqs.map((r) => r.method)).toEqual(['GET'])
})
