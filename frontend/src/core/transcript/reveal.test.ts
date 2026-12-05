import type { MessageRow, StepsRow, TranscriptRow } from './messages'
import { placeAfter, revealedRow, withRevealed } from './reveal'

const msg = (over: Partial<MessageRow> & { key: string }): MessageRow => ({
  kind: 'message', entry: over.key, from: 'agent', sender: null, at: '2026-12-05T08:22:00Z',
  model: null, tokens: null, text: '', streaming: false, ...over,
})

const steps = (key: string, anchors: readonly string[]): StepsRow => ({
  kind: 'steps', key, sessionId: 's1', entry: key, at: '2026-12-05T08:22:30Z', streaming: false,
  failed: 0, ms: 1200,
  steps: anchors.map((anchor) => ({
    key: `${key}-${anchor}`, name: 'SHELL_EXEC', input: 'ls', full: '{}', anchor, entry: key,
    result: 'ok', parts: null, done: true, failed: false,
  })),
})

const preamble = (key: string): TranscriptRow => ({
  kind: 'preamble', key, entry: key, at: '2026-12-05T08:21:00Z', streaming: false,
  title: 'System prompt', summary: 'You are Seal', body: 'You are Seal', mono: false,
})

const keyset = (rows: readonly TranscriptRow[]) => rows.map((r) => r.key)

it('a step anchor names the steps row that holds it', () => {
  const all = [msg({ key: 'you', from: 'you' }), steps('st', ['tc-c1']), msg({ key: 'reply', text: 'done' })]
  expect(revealedRow(all, [all[0]!, all[2]!], 'tc-c1')?.key).toBe('st')
})

it('a preamble anchor names its own row', () => {
  const all = [preamble('p'), msg({ key: 'you', from: 'you' })]
  expect(revealedRow(all, [all[1]!], 'p')?.key).toBe('p')
})

it('an interim agent reply is linkable too, not only step rows', () => {
  const all = [msg({ key: 'you', from: 'you' }), msg({ key: 'interim', text: 'working' }), msg({ key: 'closing', text: 'done' })]
  expect(revealedRow(all, [all[0]!, all[2]!], 'interim')?.key).toBe('interim')
})

it('a stopped reply and a thinking-only reply are linkable', () => {
  const stopped = msg({ key: 'stop', stopped: true, text: '' })
  const quiet = msg({ key: 'quiet', thinking: ['hmm'] })
  const all = [msg({ key: 'you', from: 'you' }), stopped, quiet]
  expect(revealedRow(all, [all[0]!], 'stop')?.key).toBe('stop')
  expect(revealedRow(all, [all[0]!], 'quiet')?.key).toBe('quiet')
})

it('nothing to splice when the row is already shown', () => {
  const all = [msg({ key: 'you', from: 'you' }), msg({ key: 'reply', text: 'done' })]
  expect(revealedRow(all, all, 'reply')).toBeNull()
})

it('nothing to splice for an anchor that names nothing, or no anchor at all', () => {
  const all = [msg({ key: 'you', from: 'you' })]
  expect(revealedRow(all, all, 'nowhere')).toBeNull()
  expect(revealedRow(all, all, null)).toBeNull()
})

it('puts the revealed row back in transcript order, so the list stays continuous', () => {
  const all = [msg({ key: 'you', from: 'you' }), steps('st', ['tc-c1']), msg({ key: 'reply', text: 'done' })]
  const shown = [all[0]!, all[2]!]
  const out = withRevealed(shown, all, all[1]!)
  expect(keyset(out)).toEqual(['you', 'st', 'reply'])
})

it('leaves the list exactly as it was when nothing is revealed', () => {
  const shown = [msg({ key: 'a' }), msg({ key: 'b' })]
  expect(keyset(withRevealed(shown, shown, null))).toEqual(['a', 'b'])
})

it('a revealed row that belongs last goes last', () => {
  const all = [msg({ key: 'a' }), msg({ key: 'b' }), steps('st', ['tc-c1'])]
  const out = withRevealed([all[0]!, all[1]!], all, all[2]!)
  expect(keyset(out)).toEqual(['a', 'b', 'st'])
})

it('keeps the reader on the same row when the view still shows it', () => {
  expect(placeAfter(['a', 'b', 'c'], ['a', 'b', 'c'], 'b')).toBe('b')
})

it('falls back to the nearest row above when the view hid the one they were on', () => {
  // Reading `st`; switching to Readable drops it, so `you` — the row above — stands in.
  expect(placeAfter(['you', 'st', 'reply'], ['you', 'reply'], 'st')).toBe('you')
})

it('falls back to the first shown row when nothing above survived', () => {
  expect(placeAfter(['st', 'you', 'reply'], ['reply'], 'st')).toBe('reply')
})

it('has nothing to go to when no rows are shown or no row was named', () => {
  expect(placeAfter(['a'], [], 'a')).toBeNull()
  expect(placeAfter(['a', 'b'], ['a', 'b'], null)).toBeNull()
})

it('has nothing to go to when the named row was never in the old list', () => {
  expect(placeAfter(['a', 'b'], ['a', 'b'], 'gone')).toBeNull()
})
