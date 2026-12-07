import { createFakePorts } from '../connection/fakePorts'
import { HINTS, LEVELS, MOST, LEVEL_KEY, createDetail, detailFor, readLevel } from './detail'

/** A seeded generator, as the transcript's own property tests use. */
function rand(seed: number): () => number {
  let s = seed >>> 0
  return () => {
    s = (Math.imul(s, 1664525) + 1013904223) >>> 0
    return s / 4294967296
  }
}

/** A random short string built from what a corrupted or hand-edited setting could hold. */
const ALPHABET = ['0', '1', '2', '3', '4', '9', '.', '-', ' ', 'a', 'x']

function someString(r: () => number): string {
  // Length pinned to 1..4 so a run can neither always produce '' nor a long tail.
  const n = 1 + Math.floor(r() * 4)
  let out = ''
  for (let i = 0; i < n; i++) out += ALPHABET[Math.floor(r() * ALPHABET.length)]!
  return out
}

describe('positions', () => {
  it('reads any stored value as a position on the scale', () => {
    for (const stored of [null, '', '0', '9', 'abc', '2.5', '-1', ' 2 ', '00', 'true']) {
      const level = readLevel(stored)
      expect(level).toBeGreaterThanOrEqual(1)
      expect(level).toBeLessThanOrEqual(MOST)
      expect(Number.isInteger(level)).toBe(true)
    }
  })

  it('reads a position that was really chosen as itself, and anything else as the first', () => {
    expect(readLevel('1')).toBe(1)
    expect(readLevel('2')).toBe(2)
    expect(readLevel('3')).toBe(3)
    // Nothing chosen, or a value that is not a position: the session opens at 1.
    expect(readLevel(null)).toBe(1)
    expect(readLevel('')).toBe(1)
    expect(readLevel('abc')).toBe(1)
    // Only whole positions are positions; 2.5 is not one, so it is not rounded into 2 or 3.
    expect(readLevel('2.5')).toBe(1)
    // Beyond either end of the scale.
    expect(readLevel('0')).toBe(1)
    expect(readLevel('-1')).toBe(1)
    expect(readLevel('9')).toBe(MOST)
  })

  it('reads every random string as a position, and not always the same one', () => {
    const r = rand(1)
    const seen: number[] = []
    for (let i = 0; i < 200; i++) {
      const stored = someString(r)
      const level = readLevel(stored)
      expect(level).toBeGreaterThanOrEqual(1)
      expect(level).toBeLessThanOrEqual(MOST)
      seen.push(level)
    }
    // Defeats a readLevel that answers 1 to everything: the generator must reach more than one position.
    expect(new Set(seen).size).toBeGreaterThanOrEqual(2)
  })

  it('has a hint for every position, and no others', () => {
    expect(HINTS.length).toBe(LEVELS)
    expect(MOST).toBe(LEVELS)
    for (const hint of HINTS) expect(hint.trim().length).toBeGreaterThan(0)
  })
})

describe('the level this reader chose', () => {
  it('starts at the first position, and stores nothing for someone who never chose', () => {
    const { ports } = createFakePorts()
    const wrote = vi.spyOn(ports.sharedStore, 'set')
    const detail = createDetail(ports.sharedStore)
    expect(detail.get()).toEqual({ level: 1, kept: true })
    expect(wrote).not.toHaveBeenCalled()
  })

  it('keeps a chosen position for the next page of this browser', () => {
    const { ports } = createFakePorts()
    const first = createDetail(ports.sharedStore)
    first.choose(3)
    expect(first.get()).toEqual({ level: 3, kept: true })
    expect(ports.sharedStore.get(LEVEL_KEY)).toBe('3')
    expect(createDetail(ports.sharedStore).get().level).toBe(3)
  })

  it('clamps a position past either end of the scale', () => {
    const { ports } = createFakePorts()
    const detail = createDetail(ports.sharedStore)
    detail.choose(99)
    expect(detail.get().level).toBe(MOST)
    detail.choose(0)
    expect(detail.get().level).toBe(1)
    detail.choose(-4)
    expect(detail.get().level).toBe(1)
  })

  it('says nothing when the position it is already on is chosen again', () => {
    const { ports } = createFakePorts()
    const detail = createDetail(ports.sharedStore)
    detail.choose(2)
    const told = vi.fn()
    detail.subscribe(told)
    const wrote = vi.spyOn(ports.sharedStore, 'set')
    detail.choose(2)
    expect(told).not.toHaveBeenCalled()
    // The same position is not news, so nothing is written either.
    expect(wrote).not.toHaveBeenCalled()
    detail.choose(3)
    expect(told).toHaveBeenCalledTimes(1)
  })

  it('still applies a position the browser refuses to keep, and says so', () => {
    const { ports } = createFakePorts()
    ports.sharedStore.set = () => { throw new Error('quota') }
    const detail = createDetail(ports.sharedStore)
    detail.choose(3)
    expect(detail.get()).toEqual({ level: 3, kept: false })
  })

  it('takes a position chosen in another tab at once', () => {
    const fake = createFakePorts()
    const detail = createDetail(fake.ports.sharedStore)
    const told = vi.fn()
    detail.subscribe(told)
    fake.changeElsewhere(LEVEL_KEY, '2')
    expect(detail.get().level).toBe(2)
    expect(told).toHaveBeenCalledTimes(1)
    // Another setting changed: the level is left alone.
    fake.changeElsewhere('seal.theme', 'dark')
    expect(told).toHaveBeenCalledTimes(1)
    // Another tab cleared everything: back to the first position.
    fake.changeElsewhere(null, null)
    expect(detail.get().level).toBe(1)
    expect(told).toHaveBeenCalledTimes(2)
  })

  it('is one level for the reader, shared by every part of the page', () => {
    const { ports } = createFakePorts()
    const a = detailFor(ports.sharedStore)
    const b = detailFor(ports.sharedStore)
    expect(a).toBe(b)
    a.choose(2)
    expect(b.get().level).toBe(2)
  })

  it('lives in the store every tab shares, not in this tab alone', () => {
    const { ports } = createFakePorts()
    // The level is remembered across restarts and applies to every tab, so it cannot be
    // held in a tab's own store: passing one is refused when the code is compiled.
    // @ts-expect-error a tab's store is not shared between tabs
    expect(() => detailFor(ports.tabStore)).toThrow()
  })
})
