import type { MessageRow, TranscriptRow } from './messages'
import { newestThinking, opennessOf, showsThinking, thinkingExpanded } from './openness'

const msg = (over: Partial<MessageRow> & { key: string }): MessageRow => ({
  kind: 'message', entry: over.key, from: 'agent', sender: null, at: '2026-12-05T08:22:00Z',
  model: null, tokens: null, text: '', streaming: false, ...over,
})

const thought = (key: string, text = 'I should look first.') => msg({ key, thinking: [text] })
const replied = (key: string, text: string) => msg({ key, text })
const steps = (key: string): TranscriptRow => ({
  kind: 'steps', key, sessionId: 's1', entry: key, at: '2026-12-05T08:22:30Z', streaming: false,
  steps: [], failed: 0, ms: 1200,
})
const preamble = (key: string): TranscriptRow => ({
  kind: 'preamble', key, entry: key, at: '2026-12-05T08:21:00Z', streaming: false,
  title: 'Tools', summary: '1 tool', body: '[]', mono: true,
})

it('Everything opens every step list, preamble and thinking block', () => {
  expect(opennessOf('everything', [thought('a'), steps('s')])).toEqual({ all: true, thinking: null })
})

it('Readable closes them all and expands one thinking block', () => {
  expect(opennessOf('readable', [thought('a'), steps('s')])).toEqual({ all: false, thinking: 'a' })
})

it('finds no newest thinking in rows with none', () => {
  expect(newestThinking([])).toBeNull()
  expect(newestThinking([replied('a', 'done'), steps('s'), preamble('p')])).toBeNull()
})

it('names the last row that has thinking, not the first', () => {
  expect(newestThinking([thought('a'), replied('b', 'x'), thought('c')])).toBe('c')
})

it('slides: a third block makes the second close, because the newest moved', () => {
  const before = opennessOf('readable', [thought('a'), thought('b')])
  expect(before.thinking).toBe('b')
  const after = opennessOf('readable', [thought('a'), thought('b'), thought('c')])
  expect(after.thinking).toBe('c')
  // `b` no longer matches the newest, so it is no longer expanded.
  expect(thinkingExpanded(thought('b'), after, false)).toBe(false)
  expect(thinkingExpanded(thought('c'), after, false)).toBe(true)
})

it('a prose-less reply that is newest shows its thinking expanded (A1 and A3 together)', () => {
  const rows = [thought('a'), thought('quiet')]
  const open = opennessOf('readable', rows)
  expect(showsThinking(thought('quiet'), open, false)).toBe(true)
  expect(thinkingExpanded(thought('quiet'), open, false)).toBe(true)
})

it('a prose-less reply that is not newest shows its thinking closed, not absent (A3a)', () => {
  const rows = [thought('a'), thought('b'), thought('c')]
  const open = opennessOf('readable', rows)
  expect(showsThinking(thought('a'), open, false)).toBe(true)
  expect(thinkingExpanded(thought('a'), open, false)).toBe(false)
})

it('a reply that has prose shows no thinking line in Readable, even when it is newest', () => {
  // Its own words are the answer; the thought behind them is working, not a message.
  const rows = [msg({ key: 'spoken', text: 'did it', thinking: ['hmm'] })]
  const open = opennessOf('readable', rows)
  expect(open.thinking).toBe('spoken')
  expect(showsThinking(msg({ key: 'spoken', text: 'did it', thinking: ['hmm'] }), open, false)).toBe(false)
  expect(thinkingExpanded(msg({ key: 'spoken', text: 'did it', thinking: ['hmm'] }), open, false)).toBe(false)
})

it('Everything shows thinking on every reply and expands it all', () => {
  const open = opennessOf('everything', [])
  const row = msg({ key: 'any', text: 'did it', thinking: ['hmm'] })
  expect(showsThinking(row, open, true)).toBe(true)
  expect(thinkingExpanded(row, open, true)).toBe(true)
})

it('a reply with no thinking never shows a control', () => {
  const open = opennessOf('readable', [replied('plain', 'done')])
  expect(showsThinking(replied('plain', 'done'), open, false)).toBe(false)
})

it('a row whose thinking list is empty is not a newest', () => {
  expect(newestThinking([msg({ key: 'e', thinking: [] })])).toBeNull()
})
