import { describe, expect, it } from 'vitest'
import { BATCH, INITIAL, WHOLE, around, endRange, fix, indexAt, nextRange, place, spanOf, type Edges, type RowRange } from './window'

const keys = (n: number, prefix = 'r') => Array.from({ length: n }, (_, i) => `${prefix}${i}`)
const quiet: Edges = { above: 2000, below: 2000, screen: 1000, farAbove: 0, farBelow: 0 }
const none = new Set<string>()

describe('the rows on the page', () => {
  it('start with the newest rows and reach the end', () => {
    expect(place(keys(500), WHOLE)).toEqual({ start: 500 - INITIAL, end: 500 })
    expect(place(keys(5), WHOLE)).toEqual({ start: 0, end: 5 })
  })

  it('stay where they are when rows arrive before or after them', () => {
    const r = fix(keys(100), WHOLE)
    const grown = [...keys(30, 'old'), ...keys(100), 'new']
    const { start, end } = place(grown, r)
    expect(grown.slice(start, end)).toEqual([...keys(100).slice(100 - INITIAL), 'new'])
  })

  it('grow near an edge and shrink far from one', () => {
    const k = keys(200)
    const r: RowRange = { first: 'r100', last: 'r149' }
    expect(nextRange(k, r, { ...quiet, above: 10 }, none)).toEqual({ first: `r${100 - BATCH}`, last: 'r149' })
    expect(nextRange(k, r, { ...quiet, below: 10 }, none)).toEqual({ first: 'r100', last: `r${149 + BATCH}` })
    expect(nextRange(k, r, { ...quiet, above: 5000, farAbove: 7 }, none)).toEqual({ first: 'r107', last: 'r149' })
    expect(nextRange(k, r, { ...quiet, below: 5000, farBelow: 7 }, none)).toEqual({ first: 'r100', last: 'r142' })
    expect(nextRange(k, r, quiet, none)).toBeNull()
  })

  it('never drop a row the reader is using, nor anything between it and the view', () => {
    const k = keys(200)
    const r: RowRange = { first: 'r100', last: 'r149' }
    expect(nextRange(k, r, { ...quiet, above: 5000, farAbove: 20 }, new Set(['r104']))).toEqual({ first: 'r104', last: 'r149' })
    expect(nextRange(k, r, { ...quiet, below: 5000, farBelow: 20 }, new Set(['r140']))).toEqual({ first: 'r100', last: 'r140' })
    expect(nextRange(k, r, { ...quiet, above: 5000, farAbove: 20 }, new Set(['r100']))).toBeNull()
  })

  it('reaching the last row takes in every row that arrives after it', () => {
    const k = keys(200)
    const r = nextRange(k, { first: 'r100', last: 'r195' }, { ...quiet, below: 10 }, none)!
    expect(r.last).toBeNull()
    expect(place([...k, 'new'], r).end).toBe(201)
  })

  it('a jump to the end shows the last rows', () => {
    const k = keys(500)
    expect(endRange(k, { first: 'r10', last: 'r60' })).toEqual({ first: `r${500 - INITIAL}`, last: null })
    expect(endRange(k, { first: 'r490', last: 'r495' })).toEqual({ first: 'r490', last: null })
  })

  it('random steps keep one continuous, bounded range that always holds the pinned rows', () => {
    let seed = 7
    const rand = () => ((seed = (Math.imul(seed, 1664525) + 1013904223) >>> 0) / 4294967296)
    const k = keys(1000)
    let r = fix(k, WHOLE)
    for (let i = 0; i < 2000; i++) {
      const { start, end } = place(k, r)
      const pin = rand() < 0.3 ? k[start + Math.floor(rand() * (end - start))]! : null
      const edges: Edges = {
        above: rand() * 5000, below: rand() * 5000, screen: 1000,
        farAbove: Math.floor(rand() * (end - start)), farBelow: Math.floor(rand() * (end - start)),
      }
      r = nextRange(k, r, edges, pin ? new Set([pin]) : none) ?? r
      const now = place(k, r)
      expect(now.end).toBeGreaterThan(now.start)
      expect(now.end - now.start).toBeLessThanOrEqual(end - start + 2 * BATCH)
      if (pin) expect(k.indexOf(pin)).toBeGreaterThanOrEqual(now.start)
      if (pin) expect(k.indexOf(pin)).toBeLessThan(now.end)
    }
  })
})

describe('rows the reader went past', () => {
  it('take the space of their heights and the gaps between them', () => {
    expect(spanOf([], 20)).toBe(0)
    expect(spanOf([100], 20)).toBe(100)
    expect(spanOf([100, 50, 30], 20)).toBe(220)
  })

  it('are found by where they are', () => {
    const h = [100, 50, 30]
    expect(indexAt(h, 20, 0)).toBe(0)
    expect(indexAt(h, 20, 119)).toBe(0)
    expect(indexAt(h, 20, 120)).toBe(1)
    expect(indexAt(h, 20, 189)).toBe(1)
    expect(indexAt(h, 20, 190)).toBe(2)
    expect(indexAt(h, 20, 10_000)).toBe(2)
    expect(indexAt([], 20, 50)).toBe(0)
  })

  it('are put on the page with a batch above and a start below, keeping the pinned rows', () => {
    const k = keys(200)
    expect(around(k, 100)).toEqual({ first: `r${100 - BATCH}`, last: `r${100 + INITIAL}` })
    expect(around(k, 3)).toEqual({ first: 'r0', last: `r${3 + INITIAL}` })
    expect(around(k, 190)).toEqual({ first: `r${190 - BATCH}`, last: null })
    expect(around(k, 100, new Set(['r20']))).toEqual({ first: 'r20', last: `r${100 + INITIAL}` })
    expect(around(k, 50, new Set(['r170']))).toEqual({ first: `r${50 - BATCH}`, last: 'r170' })
  })
})
