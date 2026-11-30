import { createFakePorts } from '../connection/fakePorts'
import { channelTitle, createChannelsPage, whoMayWrite } from './channels'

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
