import { createFakePorts } from '../connection/fakePorts'
import type { Ports } from '../ports'
import { channelProblems, channelTitle, createChannelsPage, fieldsOf, whoMayWrite } from './channels'

const tick = () => new Promise((done) => setTimeout(done))

const wire = (id: string, extra: Record<string, unknown> = {}) => ({
  id, kind: 'signal', label: null, account: '+447700900001', textChunkLimit: null, allowFrom: ['+447700900117'], authStatus: 'configured', ...extra,
})

it('opening the page reads the list once and writes nothing', async () => {
  const fake = createFakePorts()
  const writes: string[] = []
  fake.ports.tabStore.set = (k) => { writes.push(k) }
  fake.ports.http = (req) => { fake.requests.push(req); return Promise.resolve({ status: 200, body: [wire('on-call', { label: 'on-call' })] }) }
  const page = createChannelsPage(fake.ports)
  await tick()
  expect(fake.requests.map((r) => `${r.method} ${r.path}`)).toEqual(['GET /api/channels'])
  expect(page.list.get().data).toEqual([{ ...wire('on-call', { label: 'on-call' }) }])
  expect(writes).toEqual([])
})

it('a list that could not be read is a failure, not an empty list', async () => {
  const fake = createFakePorts()
  fake.ports.http = () => Promise.resolve({ status: 503, body: { error: 'config unreadable' } })
  const page = createChannelsPage(fake.ports)
  await tick()
  expect(page.list.get()).toMatchObject({ phase: 'failed', error: { message: 'config unreadable' } })
  expect(page.list.get().data).toBeUndefined()
})

it('names a channel by its kind and label, and says who may write', () => {
  expect(channelTitle({ kind: 'telegram', label: 'team bot', id: 'x' })).toBe('Telegram: team bot')
  expect(channelTitle({ kind: 'signal', label: ' ', id: 'signal' })).toBe('Signal: signal')
  expect(whoMayWrite(null)).toBe('Anyone may write')
  expect(whoMayWrite([])).toBe('Nobody may write yet')
  expect(whoMayWrite(['1', '2'])).toBe('2 people may write')
})

/** Fake ports whose gateway answers with `reply`, recording requests and everything stored in the tab. */
function gateway(reply: (req: Parameters<Ports['http']>[0]) => { status: number; body: unknown }) {
  const fake = createFakePorts()
  const stored: string[] = []
  const set = fake.ports.tabStore.set
  fake.ports.tabStore.set = (k, v) => { stored.push(`${k}=${v}`); set(k, v) }
  fake.ports.http = (req) => { fake.requests.push(req); return Promise.resolve(reply(req)) }
  return { ...fake, stored }
}

const tg = (extra: Record<string, unknown> = {}) => wire('team', { kind: 'telegram', label: 'team bot', account: null, allowFrom: ['100000001'], ...extra })

it('a typed token is sent once with the save and never kept in the tab', async () => {
  const g = gateway((req) => req.method === 'GET' ? { status: 200, body: [tg()] } : { status: 200, body: tg({ label: 'renamed' }) })
  const page = createChannelsPage(g.ports)
  await tick()
  const c = page.list.get().data![0]!
  page.edit(c, { ...fieldsOf(c), label: 'renamed' })
  expect((await page.save('team', '123:secret-token')).ok).toBe(true)
  const puts = g.requests.filter((r) => r.method === 'PUT')
  expect(puts).toEqual([expect.objectContaining({ path: '/api/channels/team', body: { label: 'renamed', token: '123:secret-token' } })])
  expect(g.stored.join('\n')).not.toContain('secret-token')
  expect(JSON.stringify(page.drafts.get())).not.toContain('secret-token')
  expect(page.drafts.get().items).toEqual({})
})

it('an empty token field keeps the stored token: nothing about it is sent', async () => {
  const g = gateway((req) => req.method === 'GET' ? { status: 200, body: [tg()] } : { status: 200, body: tg({ textChunkLimit: 3000 }) })
  const page = createChannelsPage(g.ports)
  await tick()
  const c = page.list.get().data![0]!
  page.edit(c, { ...fieldsOf(c), limit: '3000' })
  expect((await page.save('team', '')).ok).toBe(true)
  expect(g.requests.find((r) => r.method === 'PUT')!.body).toEqual({ text_chunk_limit: 3000 })
})

it('removing one person sends the rest of the list; an emptied list stays a list', async () => {
  const g = gateway((req) => req.method === 'GET' ? { status: 200, body: [wire('s', { allowFrom: ['+441', '+442'] })] } : { status: 200, body: wire('s', { allowFrom: [] }) })
  const page = createChannelsPage(g.ports)
  await tick()
  const c = page.list.get().data![0]!
  page.edit(c, { ...fieldsOf(c), people: [] })
  expect((await page.save('s')).ok).toBe(true)
  expect(g.requests.find((r) => r.method === 'PUT')!.body).toEqual({ allow_from: [] })
})

it('an existing list can never be switched to anyone, and a set limit cannot be emptied', () => {
  const listed = tg()
  expect(channelProblems({ ...fieldsOf(listed), who: 'anyone' }, listed, 'telegram').who).toMatch(/can't switch an existing list off/)
  expect(channelProblems({ ...fieldsOf(tg({ allowFrom: null })), who: 'anyone' }, tg({ allowFrom: null }), 'telegram')).toEqual({})
  expect(channelProblems({ ...fieldsOf(listed), limit: '5000' }, listed, 'telegram').limit).toMatch(/1 to 4096/)
  expect(channelProblems({ ...fieldsOf(listed), limit: '5000' }, wire('s'), 'signal')).toEqual({})
  expect(channelProblems({ ...fieldsOf(listed), limit: '' }, tg({ textChunkLimit: 4000 }), 'telegram').limit).toMatch(/Add a limit/)
  expect(channelProblems({ ...fieldsOf(listed), limit: '2.5' }, listed, 'telegram').limit).toMatch(/whole number/)
})

it('a refused save keeps the draft and sends nothing while a field is wrong', async () => {
  const g = gateway((req) => req.method === 'GET' ? { status: 200, body: [tg()] } : { status: 404, body: { error: 'channel not found: team' } })
  const page = createChannelsPage(g.ports)
  await tick()
  const c = page.list.get().data![0]!
  page.edit(c, { ...fieldsOf(c), who: 'anyone' })
  expect(await page.save('team')).toMatchObject({ ok: false, error: { kind: 'refused' } })
  expect(g.requests.filter((r) => r.method === 'PUT')).toHaveLength(0)
  page.edit(c, { ...fieldsOf(c), label: 'x' })
  expect(await page.save('team')).toMatchObject({ ok: false, error: { message: 'channel not found: team' } })
  expect(page.drafts.get().items.team).toMatchObject({ label: 'x' })
})
