import { decodeEntry, decodeEntryList } from './entry'

// Shapes as the gateway sends them (a finished response and the live reply).
const finished = {
  channel: null,
  convLen: 2,
  direction: 'response',
  harness: null,
  id: '1',
  internal: null,
  model: 'llama3.2',
  payload: { content: [{ text: 'hello', type: 'text' }] },
  raw: '',
  timestamp: '2026-11-30T18:33:34.091Z',
  userId: null,
}

const live = {
  id: 'streaming',
  turnText: 'hello',
  timestamp: '',
  direction: 'response',
  payload: { content: [{ type: 'text', text: 'hello' }] },
  harness: null,
  model: null,
  channel: null,
  userId: null,
  internal: null,
  raw: '',
}

it('accepts the entries the gateway sends', () => {
  const a = decodeEntry(finished)
  expect(a.ok && a.value).toEqual({ ...finished })
  const b = decodeEntry(live)
  expect(b.ok && b.value.convLen).toBeNull()
  expect(b.ok && 'turnText' in b.value).toBe(false)
  expect(decodeEntry({ ...finished, payload: '{"a":1}' }).ok).toBe(true)
})

it('keeps how a response ended, when the gateway says', () => {
  const stopped = decodeEntry({ ...finished, outcome: 'stopped', responseId: 'r1', turnId: 't1' })
  expect(stopped.ok && stopped.value.outcome).toBe('stopped')
  const unsaid = decodeEntry({ ...finished, outcome: null })
  expect(unsaid.ok && 'outcome' in unsaid.value).toBe(false)
  expect(decodeEntry({ ...finished, outcome: 3 }).ok).toBe(false)
})

it('rejects a damaged entry as a whole', () => {
  for (const bad of [
    null,
    [],
    { ...finished, id: '' },
    { ...finished, id: 7 },
    { ...finished, direction: 'sideways' },
    { ...finished, payload: null },
    { ...finished, payload: [1] },
    { ...finished, model: 3 },
    { ...finished, internal: 'yes' },
    { ...finished, convLen: '2' },
    { ...finished, raw: undefined },
  ]) {
    expect(decodeEntry(bad).ok).toBe(false)
  }
})

it('a list keeps the good entries and counts the damaged ones', () => {
  const r = decodeEntryList([finished, { ...finished, id: 2 }, live])
  expect(r.entries.map((e) => e.id)).toEqual(['1', 'streaming'])
  expect(r.rejected).toBe(1)
  expect(decodeEntryList({ not: 'a list' })).toEqual({ entries: [], rejected: 1 })
})
