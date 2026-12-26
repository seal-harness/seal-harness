import { describe, expect, it } from 'vitest'
import type { MessageRow } from './messages'
import { countNew, firstNew, markSeen, newBelowText } from './newBelow'

const row = (key: string, streaming = false): MessageRow => ({
  kind: 'message', key, entry: streaming ? null : key, from: 'agent', sender: null, at: '', model: null, tokens: null, text: key, streaming,
})

describe('new messages below', () => {
  it('counts the messages added after reading began', () => {
    const mark = markSeen([row('a'), row('b')])
    expect(countNew([row('a'), row('b')], mark)).toBe(0)
    expect(countNew([row('a'), row('b'), row('c'), row('d', true)], mark)).toBe(2)
  })

  it('the reply being written when reading began is seen while it grows, and new once finished', () => {
    const mark = markSeen([row('a'), row('live-1', true)])
    expect(countNew([row('a'), row('live-1', true)], mark)).toBe(0)
    expect(countNew([row('a'), row('r1')], mark)).toBe(1)
  })

  it('counts every message of a session that was empty when reading began', () => {
    expect(countNew([row('a'), row('b')], markSeen([]))).toBe(2)
  })

  it('names the first new message, skipping the reply that was already being written', () => {
    const mark = markSeen([row('a'), row('live-1', true)])
    expect(firstNew([row('a'), row('live-1', true)], mark)).toBeNull()
    expect(firstNew([row('a'), row('live-1', true), row('c'), row('d')], mark)).toBe('c')
  })

  it('reads like the design', () => {
    expect([newBelowText(1), newBelowText(3)]).toEqual(['1 new message below', '3 new messages below'])
  })
})

describe('the rows this feature synthesizes', () => {
  const work = (key: string) => ({ kind: 'turnwork', key, streaming: false }) as unknown as MessageRow

  it('never counts a turn\'s work line as a new message', () => {
    const mark = markSeen([row('a')])
    // A work line arriving below is not something the reader received.
    expect(countNew([row('a'), work('turn-1-work')], mark)).toBe(0)
    expect(firstNew([row('a'), work('turn-1-work')], mark)).toBeNull()
    // A real message after one is still counted, and named.
    expect(countNew([row('a'), work('turn-1-work'), row('b')], mark)).toBe(1)
    expect(firstNew([row('a'), work('turn-1-work'), row('b')], mark)).toBe('b')
  })

  it('counts the reply being written and Seal\'s notices exactly as it does today', () => {
    // The regression this guards: `entry: null` is on all three shapes, so skipping by that
    // field would silently stop counting the live row and the notices.
    const mark = markSeen([row('a')])
    expect(countNew([row('a'), row('live-1', true)], mark)).toBe(1)
    const notice = { kind: 'message', key: 'notice-1', entry: null, from: 'seal', sender: 'Seal', at: '', model: null, tokens: null, text: 'n', streaming: false } as MessageRow
    expect(countNew([row('a'), notice], mark)).toBe(1)
  })
})
