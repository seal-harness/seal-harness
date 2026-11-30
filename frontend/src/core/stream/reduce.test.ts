import type { WireEntry } from '../wire/entry'
import type { Frame } from '../wire/stream'
import { emptySession, reduce, type SessionStream } from './reduce'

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

it('skips entries it already has and tracks open questions', () => {
  const s = run(emptySession('s1'), [done('0', 'request', 'hi')])
  expect(reduce(s, done('0', 'request', 'hi'))).toBe(s)
  const ask: Frame = { type: 'ask', sessionId: 's1', ask: { id: 'q1', question: 'Run?', options: [], kind: 'gate' } }
  const asked = reduce(s, ask)
  expect(asked.asks.map((a) => a.id)).toEqual(['q1'])
  expect(reduce(asked, { type: 'ask_resolved', sessionId: 's1', askId: 'q1', resolution: 'answered' }).asks).toEqual([])
})
