import type { WireEntry } from '../wire/entry'
import { anchorFromHash, anchorTarget, entryJson, jsonPreview, permalink, readJson } from './audit'
import type { TranscriptRow } from './messages'

const base = { id: 'e1', timestamp: '', direction: 'request', harness: null, model: null, convLen: null, channel: null, userId: null, internal: null } as const

it('shows an entry as stored on disk, or its payload when there is no stored line', () => {
  expect(entryJson({ ...base, payload: { a: 1 }, raw: '{"_te_id":"e1"}' })).toBe('{"_te_id":"e1"}')
  expect(entryJson({ ...base, payload: { a: 1 }, raw: '' })).toBe('{\n  "a": 1\n}')
  expect(entryJson({ ...base, payload: 'plain', raw: '' } as WireEntry)).toBe('plain')
})

it('reads JSON with JSON held in strings opened up, and leaves text that is not JSON as it is', () => {
  const r = readJson('{"payload":"{\\"x\\":[1,2]}","note":"{not json"}')
  expect(r.value).toEqual({ payload: { x: [1, 2] }, note: '{not json' })
  expect(r.pretty).toBe('{\n  "payload": {\n    "x": [\n      1,\n      2\n    ]\n  },\n  "note": "{not json"\n}')
  expect(readJson('not json')).toEqual({ value: undefined, pretty: 'not json' })
})

it('sums up a closed value in one line, naming a few telling fields', () => {
  expect(jsonPreview([1, 2])).toBe('[2 items]')
  expect(jsonPreview({ name: 'SHELL_EXEC', x: 1 })).toBe('{2 keys} name: "SHELL_EXEC"')
  expect(jsonPreview('a\nb')).toBe('"a…"')
  expect(jsonPreview(null)).toBe('null')
  expect(jsonPreview({ description: 'x'.repeat(80) })).toBe(`{1 key} description: "${'x'.repeat(60)}…"`)
})

const rows = [
  { kind: 'message', key: '1-user' },
  { kind: 'steps', key: 'steps-2-a', steps: [{ key: '2-a', anchor: 'tc-a' }, { key: '2-b', anchor: 'tc-b' }] },
] as unknown as TranscriptRow[]

it('finds the row a link leads to, and the step inside a steps row', () => {
  expect(anchorTarget(rows, '1-user')).toEqual({ key: '1-user', step: null })
  expect(anchorTarget(rows, 'tc-b')).toEqual({ key: 'steps-2-a', step: '2-b' })
  expect(anchorTarget(rows, 'nope')).toBeNull()
})

it('makes a link to a row from the page address, and reads it back', () => {
  expect(permalink('http://h/sessions/a?ui=new#old', '1-user')).toBe('http://h/sessions/a?ui=new#1-user')
  expect(permalink('http://h/sessions/a', 'tc-x y')).toBe('http://h/sessions/a#tc-x%20y')
  expect(anchorFromHash('#tc-x%20y')).toBe('tc-x y')
  expect(anchorFromHash('')).toBeNull()
  expect(anchorFromHash('#%E0')).toBeNull()
})
