import type { WireEntry } from '../wire/entry'
import type { MessageRow } from './messages'
import { withNotices } from './notices'

const entry = (id: string) => ({ id }) as WireEntry
const row = (entry: string | null, text: string): MessageRow => ({
  kind: 'message', key: `${entry}-${text}`, entry, from: 'agent', sender: null, at: '', model: null, tokens: null, text, streaming: false,
})
const text = (rows: ReturnType<typeof withNotices>) => rows.map((r) => (r.kind === 'message' ? r.text : r.kind))

it('puts each notice after the rows of the entry it followed, and keeps its row the same object', () => {
  const entries = [entry('1'), entry('2'), entry('3')]
  const rows = [row('1', 'a'), row('2', 'b'), row('2', 'b2'), row('3', 'c')]
  const notices = [{ id: 'n2', text: 'after two', after: '2' }, { id: 'n0', text: 'first of all', after: null }]
  const out = withNotices(rows, entries, notices)
  expect(text(out)).toEqual(['first of all', 'a', 'b', 'b2', 'after two', 'c'])
  expect(withNotices(rows, entries, notices)[4]).toBe(out[4])
})

it('a notice whose entry is not held goes last; without notices the rows stay as they are', () => {
  const rows = [row('1', 'a')]
  expect(text(withNotices(rows, [entry('1')], [{ id: 'n', text: 'late', after: 'gone' }]))).toEqual(['a', 'late'])
  expect(withNotices(rows, [entry('1')], [])).toEqual(rows)
})

it('a notice that came while the turn a message started was running goes after that message', () => {
  const you = (entry: string, text: string): MessageRow => ({ ...row(entry, text), from: 'you' })
  const entries = [entry('1'), entry('2')]
  const sys = { kind: 'preamble', key: '1-sys', entry: '1', at: '', streaming: false, title: 'System prompt', summary: '', body: '', mono: false, what: 'system' } as const
  const rows = [sys, you('1', 'use the machine'), row('2', 'done')]
  expect(text(withNotices(rows, entries, [{ id: 'n', text: 'pinned host key', after: null }]))).toEqual(['preamble', 'use the machine', 'pinned host key', 'done'])
})
