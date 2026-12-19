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

// ---------------------------------------------------------------------------
// Issue #477: the machine each tool call ran on, keyed by tool-call id.
// It rides on the REQUEST entry the gateway attaches it to.
// ---------------------------------------------------------------------------

const withMachines = (machines: unknown) => ({ ...finished, direction: 'request', machines })

it('decodes the machines map on a request entry', () => {
  const r = decodeEntry(withMachines({ c1: { name: 'local', ran: true }, c2: { name: 'alpha', ran: false } }))
  expect(r.ok).toBe(true)
  expect(r.ok && r.value.machines).toEqual({
    c1: { name: 'local', ran: true },
    c2: { name: 'alpha', ran: false },
  })
})

it('leaves machines out when the gateway does not send one', () => {
  const r = decodeEntry(finished)
  expect(r.ok && 'machines' in r.value).toBe(false)
  const empty = decodeEntry(withMachines({}))
  expect(empty.ok && 'machines' in empty.value).toBe(false)
})

it('ignores machines on a response entry — only a request answers a call', () => {
  const r = decodeEntry({ ...finished, machines: { c1: { name: 'local', ran: true } } })
  expect(r.ok).toBe(true)
  expect(r.ok && 'machines' in r.value).toBe(false)
})

it('drops a malformed machines map without failing the entry', () => {
  for (const bad of [
    { c1: 'local' },
    { c1: { name: 'local', ran: 'yes' } },
    { c1: { name: '', ran: true } },
    { '': { name: 'local', ran: true } },
    { c1: { name: 'local' } },
    'local',
    7,
    null,
  ]) {
    const r = decodeEntry(withMachines(bad))
    expect(r.ok).toBe(true)
    expect(r.ok && 'machines' in r.value).toBe(false)
  }
})

it('drops only the damaged pair and keeps the sound ones', () => {
  const r = decodeEntry(withMachines({ c1: { name: 'local', ran: true }, c2: 'nonsense' }))
  expect(r.ok).toBe(true)
  expect(r.ok && r.value.machines).toEqual({ c1: { name: 'local', ran: true } })
})

it('bounds the machines key: 64 is kept, 65 and empty are dropped', () => {
  const longest = 'k'.repeat(64)
  const kept = decodeEntry(withMachines({ [longest]: { name: 'local', ran: true } }))
  expect(kept.ok && kept.value.machines?.[longest]).toEqual({ name: 'local', ran: true })
  for (const bad of [{ ['k'.repeat(65)]: { name: 'local', ran: true } }, { '': { name: 'local', ran: true } }]) {
    const r = decodeEntry(withMachines(bad))
    expect(r.ok).toBe(true)
    expect(r.ok && 'machines' in r.value).toBe(false)
  }
})

it('refuses a prototype key, and keeps the sound pair beside it', () => {
  const r = decodeEntry(withMachines(JSON.parse(
    '{"__proto__":{"name":"evil","ran":true},"constructor":{"name":"evil","ran":true},"c1":{"name":"local","ran":true}}',
  )))
  expect(r.ok).toBe(true)
  if (r.ok) {
    expect(r.value.machines).toEqual({ c1: { name: 'local', ran: true } })
    // the object's prototype must be untouched
    expect(Object.getPrototypeOf(r.value.machines)).toBe(Object.prototype)
    expect((r.value.machines as Record<string, unknown>).name).toBeUndefined()
  }
})

it('drops a machine name longer than the bound the machine pages use', () => {
  const long = 'a'.repeat(65)
  const r = decodeEntry(withMachines({ c1: { name: long, ran: true } }))
  expect(r.ok).toBe(true)
  expect(r.ok && 'machines' in r.value).toBe(false)
})
