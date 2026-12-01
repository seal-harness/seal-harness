import { createFakePorts } from '../connection/fakePorts'
import type { WireEntry } from '../wire/entry'
import { createFork } from '../api/sessions'
import { copiedEntries } from './fork'

const entry = (id: string, convLen: number | null): WireEntry => ({
  id, timestamp: '', direction: 'request', payload: {}, harness: null, model: null, convLen, channel: null, userId: null, internal: null, raw: '',
})

it('a fork copies the entries up to the chosen point, and nothing without a place in the conversation', () => {
  const entries = [entry('0', 1), entry('1', 2), entry('2', 2), entry('3', 4), entry('4', null)]
  expect(copiedEntries(entries, 2).map((e) => e.id)).toEqual(['0', '1', '2'])
})

it('asks Seal for a new session that starts with the original session\'s first lines', async () => {
  const fake = createFakePorts()
  fake.answerHttp(() => ({ status: 200, body: { session_id: 's2' } }))
  const r = await createFork(fake.ports, 's1', 4)
  expect(r).toEqual({ ok: true, value: { session_id: 's2' } })
  expect(fake.requests.map((q) => [q.method, q.path, q.body])).toEqual([['POST', '/api/sessions/new', { branch_from: 's1', branch_conv_len: 4 }]])
})
