import type { WireEntry } from '../wire/entry'
import type { Frame } from '../wire/stream'
import { addEntries, emptySession, reduce, type SessionStream } from './reduce'

const entry = (id: string, direction: 'request' | 'response', text: string): WireEntry => ({
  id,
  timestamp: '',
  direction,
  payload: { content: [{ type: 'text', text }] },
  harness: null,
  model: null,
  convLen: null,
  channel: null,
  userId: null,
  internal: null,
  raw: '',
})
const update = (text: string, sessionId = 's1'): Frame => ({
  type: 'entry-update',
  sessionId,
  entry: entry('streaming', 'response', text),
  turnText: null,
})
const done = (id: string, direction: 'request' | 'response', text: string, sessionId = 's1'): Frame => ({
  type: 'entry',
  sessionId,
  entry: entry(id, direction, text),
})
const run = (s: SessionStream, frames: Frame[]) => frames.reduce(reduce, s)

it('a frame for another session changes nothing', () => {
  const s = run(emptySession('s1'), [done('0', 'request', 'hi')])
  expect(reduce(s, done('1', 'response', 'x', 's2'))).toBe(s)
  expect(reduce(s, update('x', 's2'))).toBe(s)
  expect(reduce(s, { type: 'heartbeat' })).toBe(s)
})

it('the live reply keeps one key while it grows, and the finished entry replaces it', () => {
  let s = run(emptySession('s1'), [done('0', 'request', 'hi')])
  const keys = new Set<string>()
  let text = ''
  for (let i = 0; i < 10; i++) {
    text += `word${i} `
    s = reduce(s, update(text))
    keys.add(s.live!.key)
    expect(s.live!.text).toBe(text)
  }
  expect(keys.size).toBe(1)
  const first = s.entries[0]
  s = reduce(s, done('1', 'response', text))
  expect(s.live).toBeNull()
  expect(s.entries.map((e) => e.id)).toEqual(['0', '1'])
  expect(s.entries[0]).toBe(first)

  // The next response of the turn starts afresh and gets a new key.
  s = reduce(s, update('Next'))
  const second = s.live!.key
  expect(keys.has(second)).toBe(false)
  // Text that doesn't continue the live text is another response too.
  s = reduce(s, update('Other'))
  expect(s.live!.key).not.toBe(second)
})

it('a cleared frame is the same reply starting again, keeping its key', () => {
  // A retried model call drops the text the failed attempt streamed: the
  // server sends an empty frame, then the retry's text. The person sees one
  // reply, not two rows, so the key stays the same across the clear.
  let s = reduce(emptySession('s1'), update('DEAD'))
  const key = s.live!.key
  s = reduce(s, update(''))
  expect(s.live!.key).toBe(key)
  expect(s.live!.text).toBe('')
  s = reduce(s, update('LIVE'))
  expect(s.live!.key).toBe(key)
  expect(s.live!.text).toBe('LIVE')
  // The next response of the turn still starts afresh.
  s = reduce(s, update('Next'))
  expect(s.live!.key).not.toBe(key)
})

it('skips entries it already has and tracks open questions', () => {
  const s = run(emptySession('s1'), [done('0', 'request', 'hi')])
  expect(reduce(s, done('0', 'request', 'hi'))).toBe(s)
  const ask: Frame = { type: 'ask', sessionId: 's1', ask: { id: 'q1', question: 'Run?', options: [], kind: 'gate' } }
  const asked = reduce(s, ask)
  expect(asked.asks.map((a) => a.id)).toEqual(['q1'])
  expect(reduce(asked, { type: 'ask_resolved', sessionId: 's1', askId: 'q1', resolution: 'answered' }).asks).toEqual([])
})

it('entries loaded later land in id order, not after what is shown', () => {
  // A frame arrived before the load that holds the older entries.
  let s = run(emptySession('s1'), [done('12', 'request', 'newest')])
  s = addEntries(s, [entry('9', 'request', 'a'), entry('10', 'response', 'b'), entry('11', 'request', 'c'), entry('12', 'request', 'newest')])
  expect(s.entries.map((e) => e.id)).toEqual(['9', '10', '11', '12'])
  // Positions compare as numbers, not as text.
  s = addEntries(s, [entry('100', 'request', 'x'), entry('2', 'request', 'y')])
  expect(s.entries.map((e) => e.id)).toEqual(['2', '9', '10', '11', '12', '100'])
})

it("a loaded list puts a new entry before one it already has that comes after it, whatever their ids", () => {
  // A failed turn's failure entry (a saved id, not a position) arrived live
  // before the load holding the message it answers.
  let s = run(emptySession('s1'), [done('h-7f', 'request', 'Turn failed')])
  s = addEntries(s, [entry('0', 'request', 'Check the build'), entry('h-7f', 'request', 'Turn failed')])
  expect(s.entries.map((e) => e.id)).toEqual(['0', 'h-7f'])
  // And what comes after both in the list still lands after them.
  s = addEntries(s, [entry('0', 'request', 'Check the build'), entry('h-7f', 'request', 'Turn failed'), entry('2', 'request', 'Again')])
  expect(s.entries.map((e) => e.id)).toEqual(['0', 'h-7f', '2'])
})

it("a load from before a turn's failure was written puts its message before that failure", () => {
  // The failure arrived live; a load that started before it was written ends
  // after, holding the message but not the failure. Their ids can't be
  // compared; their places in the conversation can.
  const at = (e: WireEntry, convLen: number): WireEntry => ({ ...e, convLen })
  let s = addEntries(emptySession('s1'), [at(entry('h-7f', 'request', 'Turn failed'), 2)])
  s = addEntries(s, [at(entry('0', 'request', 'Check the build'), 1)])
  expect(s.entries.map((e) => e.id)).toEqual(['0', 'h-7f'])
  // A later message still lands after the failure.
  s = addEntries(s, [at(entry('2', 'request', 'Again'), 3)])
  expect(s.entries.map((e) => e.id)).toEqual(['0', 'h-7f', '2'])
})

it('merging older history keeps the live reply; a newer finished response ends it', () => {
  let s = run(emptySession('s1'), [done('20', 'request', 'go'), update('Writing')])
  const live = s.live
  s = addEntries(s, [entry('18', 'request', 'old'), entry('19', 'response', 'old reply')])
  expect(s.live).toBe(live)
  expect(s.entries.map((e) => e.id)).toEqual(['18', '19', '20'])
  s = addEntries(s, [entry('21', 'response', 'Writing done')])
  expect(s.live).toBeNull()
})

it('a turn that ends, however it ends, ends the live reply', () => {
  for (const outcome of ['failed', 'stopped', 'interrupted', 'completed']) {
    const s = run(emptySession('s1'), [done('0', 'request', 'go'), update('Half a rep')])
    expect(s.live).not.toBeNull()
    const ended = reduce(s, { type: 'activity', sessionId: 's1', activity: { kind: 'turn', turnId: 't1', state: 'ended', outcome } })
    expect(ended.live).toBeNull()
    expect(ended.entries).toBe(s.entries)
  }
  const s = run(emptySession('s1'), [update('Half')])
  const failed = reduce(s, { type: 'activity', sessionId: 's1', activity: { kind: 'turn-error', headline: 'Provider failed', ref: 'r1', timestamp: null } })
  expect(failed.live).toBeNull()
  // A turn still running keeps it.
  const running = reduce(s, { type: 'activity', sessionId: 's1', activity: { kind: 'turn', turnId: 't1', state: 'running', outcome: null } })
  expect(running).toBe(s)
})

it("keeps Seal's notices once each, after the newest entry held when they came", () => {
  const notice = (id: string, text: string): Frame => ({ type: 'notice', sessionId: 's1', id, text })
  const s = run(emptySession('s1'), [notice('adoption-a', 'pinned a'), done('1', 'request', 'hi'), notice('adoption-b', 'pinned b'), notice('adoption-b', 'pinned b')])
  expect(s.notices).toEqual([{ id: 'adoption-a', text: 'pinned a', after: null }, { id: 'adoption-b', text: 'pinned b', after: '1' }])
  expect(s.entries.map((e) => e.id)).toEqual(['1'])
})
