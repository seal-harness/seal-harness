import type { MessageRow, TranscriptRow } from './messages'
import { readableRows } from './readable'

/** A message row, as the transcript builds one; only the fields the filter reads. */
const msg = (over: Partial<MessageRow> & { key: string }): MessageRow => ({
  kind: 'message', entry: over.key, from: 'agent', sender: null, at: '2026-12-05T08:22:00Z',
  model: null, tokens: null, text: '', streaming: false, ...over,
})

const you = (key: string, text = 'do the thing') => msg({ key, from: 'you', sender: 'You', text })
const agent = (key: string, text = 'done') => msg({ key, from: 'agent', text })
const thinkingOnly = (key: string) => msg({ key, from: 'agent', text: '', thinking: ['I should look first.'] })
const stopped = (key: string) => msg({ key, from: 'agent', text: '', thinking: ['cut short'], stopped: true })
const shown = (key: string, text = 'a question to you') => msg({ key, from: 'agent', sender: null, text, shown: true })
const sealNote = (key: string, text = 'Model changed to fake:latest') => msg({ key, from: 'seal', sender: 'Seal', text, note: true })
const failure = (key: string) => msg({ key, from: 'seal', sender: 'seal-coder', text: 'Turn failed', failed: true, forkAt: 3 })
const decision = (key: string): TranscriptRow => ({
  kind: 'decision', key, entry: key, at: '2026-12-05T08:23:00Z', streaming: false,
  question: 'Delete it?', answer: 'yes', outcome: 'Approved', ok: true, tool: 'FILE_WRITE', input: 'x',
})
const steps = (key: string): TranscriptRow => ({
  kind: 'steps', key, sessionId: 's1', entry: key, at: '2026-12-05T08:22:30Z', streaming: false,
  steps: [], failed: 0, ms: 1200,
})
const preamble = (key: string): TranscriptRow => ({
  kind: 'preamble', key, entry: key, at: '2026-12-05T08:21:00Z', streaming: false,
  title: 'System prompt', summary: 'You are Seal', body: 'You are Seal', mono: false,
})

const kept = (rows: readonly TranscriptRow[]) => readableRows(rows).map((r) => r.key)

it('keeps every message you wrote, wherever it is', () => {
  // Two replies per turn, so the rule is actually exercised: only the second is the turn's conclusion.
  const rows = [you('a'), agent('a1', 'working'), agent('a2'), you('c'), agent('c1', 'working'), agent('c2'), you('e')]
  expect(kept(rows)).toEqual(['a', 'a2', 'c', 'c2', 'e'])
})

it('keeps only the last agent reply of a turn', () => {
  const rows = [you('a'), agent('b1', 'first'), agent('b2', 'second'), agent('b3', 'third'), you('c')]
  expect(kept(rows)).toEqual(['a', 'b3', 'c'])
})

it('keeps the session newest reply, which comes before no message of yours', () => {
  expect(kept([you('a'), agent('b'), agent('newest', 'all done')])).toEqual(['a', 'newest'])
})

it('keeps that reply once, when it is both the turn last and the newest overall', () => {
  // The two backward passes both name `b`; a Set keeps it from being emitted twice.
  expect(kept([you('a'), agent('b')])).toEqual(['a', 'b'])
})

it('keeps a reply that wrote no prose but thought (A1)', () => {
  expect(kept([you('a'), thinkingOnly('t1'), you('b')])).toEqual(['a', 't1', 'b'])
})

it('keeps a prose-less reply even when a newer one follows it (A3a)', () => {
  // It stays so its closed Thinking control can show; A3 only closes it.
  expect(kept([you('a'), thinkingOnly('t1'), agent('b', 'later')])).toEqual(['a', 't1', 'b'])
})

it('keeps a stopped reply, whose only body is the Stopped marker', () => {
  expect(kept([you('a'), stopped('s1'), you('b')])).toEqual(['a', 's1', 'b'])
})

it('drops an agent reply with no text, no thinking and no stop', () => {
  expect(kept([you('a'), msg({ key: 'empty', from: 'agent', text: '   ' }), you('b')])).toEqual(['a', 'b'])
})

it('never keeps a steps row or a preamble', () => {
  expect(kept([preamble('p1'), you('a'), steps('st1'), agent('b'), steps('st2'), preamble('p2')])).toEqual(['a', 'b'])
})

it('keeps every decision, including one that was not answered', () => {
  const no: TranscriptRow = {
    kind: 'decision', key: 'd0', entry: 'd0', at: '2026-12-05T08:23:00Z', streaming: false,
    question: 'Delete it?', answer: null, outcome: 'Not answered', ok: false, tool: null, input: '',
  }
  expect(kept([you('a'), decision('d1'), no, agent('b')])).toEqual(['a', 'd1', 'd0', 'b'])
})

it('keeps every row from Seal: a note, a live notice, a failed turn', () => {
  const notice = msg({ key: 'notice-1', from: 'seal', sender: 'Seal', at: '', text: 'Seal restarted' })
  expect(kept([you('a'), sealNote('n1'), notice, failure('f1')])).toEqual(['a', 'n1', 'notice-1', 'f1'])
})

it('keeps a message the agent showed you wherever it falls in the turn (A2)', () => {
  expect(kept([you('a'), shown('h1'), agent('b1', 'interim'), shown('h2'), agent('b2', 'closing'), you('c')]))
    .toEqual(['a', 'h1', 'h2', 'b2', 'c'])
})

it('keeps the reply being written, which is the newest', () => {
  // The live reply replaces the turn's conclusion: it is the same turn, and newest.
  const live = msg({ key: 'live', entry: null, from: 'agent', text: 'thinking about it', streaming: true })
  expect(kept([you('a'), agent('b1', 'working'), live])).toEqual(['a', 'live'])
})

it('a session with no message of yours still keeps its newest agent reply', () => {
  expect(kept([preamble('p1'), agent('b1', 'one'), agent('b2', 'two')])).toEqual(['b2'])
})

it('an empty transcript stays empty', () => {
  expect(kept([])).toEqual([])
})

it('returns the same row objects, so React redraws nothing that did not change', () => {
  const a = you('a')
  const b = agent('b')
  const out = readableRows([a, steps('s'), b])
  expect(out[0]).toBe(a)
  expect(out[1]).toBe(b)
})

it('keeps transcript order', () => {
  const rows = [you('a'), agent('b'), decision('d'), sealNote('n'), you('c')]
  expect(kept(rows)).toEqual(['a', 'b', 'd', 'n', 'c'])
})
