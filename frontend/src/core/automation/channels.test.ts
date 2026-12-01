import { createFakePorts } from '../connection/fakePorts'
import type { Ports } from '../ports'
import { channelProblems, channelTitle, createChannelsPage, fieldsOf, newChannelId, newChannelProblems, whoMayWrite, EMPTY_NEW_CHANNEL } from './channels'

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
  expect(channelProblems({ ...fieldsOf(wire('s')), limit: '5000' }, wire('s'), 'signal')).toEqual({})
  expect(channelProblems({ ...fieldsOf(listed), limit: '' }, tg({ textChunkLimit: 4000 }), 'telegram').limit).toMatch(/Add a limit/)
  expect(channelProblems({ ...fieldsOf(listed), limit: '2.5' }, listed, 'telegram').limit).toMatch(/whole number/)
})

it('a label emptied while editing is refused; a channel saved without one may stay without one', () => {
  expect(channelProblems({ ...fieldsOf(tg()), label: '  ' }, tg(), 'telegram').label).toBe('Add a label.')
  expect(channelProblems(fieldsOf(tg({ label: null })), tg({ label: null }), 'telegram')).toEqual({})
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

it('a new channel gets an id from its kind and label that is not in use', () => {
  expect(newChannelId('telegram', 'Team Bot!', [])).toBe('telegram-team-bot')
  expect(newChannelId('telegram', 'Team Bot', ['telegram-team-bot', 'telegram-team-bot-2'])).toBe('telegram-team-bot-3')
  expect(newChannelId('signal', '  ', [])).toBe('signal')
  expect(newChannelId('signal', '-- on call --', [])).toBe('signal-on-call')
})

it('a new Telegram channel needs a label and a token; a Signal one a valid account number', () => {
  expect(newChannelProblems(EMPTY_NEW_CHANNEL, '')).toEqual({ label: 'Add a label.', token: 'Add the bot token.' })
  expect(newChannelProblems({ ...EMPTY_NEW_CHANNEL, label: 'x' }, '1:t')).toEqual({})
  expect(newChannelProblems({ ...EMPTY_NEW_CHANNEL, kind: 'signal', label: 'x', account: '0770' }, '').account).toMatch(/^Start with \+/)
  expect(newChannelProblems({ ...EMPTY_NEW_CHANNEL, kind: 'signal', label: 'x', account: '3f2504e0-4f89-41d3-9a0c-0305e82c3301' }, '')).toEqual({})
})

it('a new channel may set its message length limit; an empty one is left to Seal', async () => {
  expect(newChannelProblems({ ...EMPTY_NEW_CHANNEL, label: 'x', limit: '5000' }, '1:t').limit).toMatch(/4096/)
  expect(newChannelProblems({ ...EMPTY_NEW_CHANNEL, label: 'x', limit: '2000' }, '1:t')).toEqual({})
  const g = gateway((req) => req.method === 'GET' ? { status: 200, body: [] } : { status: 201, body: tg({ id: 'telegram-x' }) })
  const page = createChannelsPage(g.ports)
  await tick()
  page.editNew({ ...EMPTY_NEW_CHANNEL, label: 'x', limit: ' 2000 ' })
  expect((await page.create('1:t')).ok).toBe(true)
  expect(g.requests.find((r) => r.method === 'POST')?.body).toMatchObject({ text_chunk_limit: 2000 })
})

it('create sends the token once, an explicit empty list for "only these people", and opens the channel', async () => {
  const g = gateway((req) => req.method === 'GET' ? { status: 200, body: [] } : { status: 201, body: tg({ id: 'telegram-team-bot', allowFrom: [] }) })
  const page = createChannelsPage(g.ports)
  await tick()
  page.selection.choose({ kind: 'new' })
  page.editNew({ ...EMPTY_NEW_CHANNEL, label: 'team bot' })
  expect((await page.create('123:new-secret')).ok).toBe(true)
  expect(g.requests.find((r) => r.method === 'POST')).toMatchObject({
    path: '/api/channels',
    body: { id: 'telegram-team-bot', kind: 'telegram', label: 'team bot', token: '123:new-secret', allow_from: [] },
  })
  expect(g.stored.join('\n')).not.toContain('new-secret')
  expect(page.selection.get()).toEqual({ kind: 'item', id: 'telegram-team-bot' })
  expect(page.newDrafts.get().items).toEqual({})
})

it('"anyone" leaves the list out; a create with no answer counts as made only when the channel appears', async () => {
  let listed: unknown[] = []
  const g = gateway((req) => (req.method === 'GET' ? { status: 200, body: listed } : { status: 201, body: null }))
  const page = createChannelsPage(g.ports)
  await tick()
  page.editNew({ ...EMPTY_NEW_CHANNEL, kind: 'signal', label: 'on call', account: '+44 7700 900001', who: 'anyone' })
  g.ports.http = (req) => { g.requests.push(req); return req.method === 'GET' ? Promise.resolve({ status: 200, body: listed }) : Promise.reject(new Error('offline')) }
  expect(await page.create()).toMatchObject({ ok: false, error: { kind: 'unknown' } })
  const sent = g.requests.find((r) => r.method === 'POST')!.body as Record<string, unknown>
  expect(sent).toEqual({ id: 'signal-on-call', kind: 'signal', label: 'on call', account: '+447700900001' })
  listed = [wire('signal-on-call', { allowFrom: null })]
  expect((await page.create()).ok).toBe(true)
  expect(page.selection.get()).toEqual({ kind: 'item', id: 'signal-on-call' })
})

it('delete removes only that channel once Seal confirms; a failed delete keeps it listed', async () => {
  let listed = [wire('a'), wire('b')]
  let answer: { status: number; body: unknown } = { status: 500, body: { error: 'config unwritable' } }
  const g = gateway((req) => {
    if (req.method === 'GET') return { status: 200, body: listed }
    if (answer.status === 204) listed = listed.filter((c) => `/api/channels/${c.id}` !== req.path)
    return answer
  })
  const page = createChannelsPage(g.ports)
  await tick()
  expect(await page.remove('a')).toMatchObject({ ok: false, error: { kind: 'failed', message: 'config unwritable' } })
  expect(page.list.get().data!.map((c) => c.id)).toEqual(['a', 'b'])
  answer = { status: 204, body: null }
  expect((await page.remove('a')).ok).toBe(true)
  expect(page.list.get().data!.map((c) => c.id)).toEqual(['b'])
})
