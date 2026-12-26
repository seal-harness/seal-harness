import { liveOverrides, resolveOpen, turnFloor, turnOpen, type Overrides, type OverrideMap } from './overrides'

const NONE: Overrides = new Map()

/** A tagged map holding exactly `entries`, made at `level`. */
const tagged = (level: number, entries: [string, boolean][]): OverrideMap => ({ level, map: new Map(entries), version: 1 })

/** The floor for a turn whose items are being resolved at `level`, with `overrides` already live-filtered. */
const floorOf = (level: number, overrides: Overrides, turn: string, running = false) => turnFloor(level, overrides, turn, running)

describe('deciding whether an item is open', () => {
  it('opens an item at the position it first appears at, and not before', () => {
    for (const minLevel of [1, 2, 3]) {
      for (const level of [1, 2, 3]) {
        const open = resolveOpen({ id: 'i:abc', minLevel, overrides: NONE, pinned: false, floor: level })
        expect(open).toBe(level >= minLevel)
      }
    }
  })

  it('lets one item be opened at the first position, and closed at the last', () => {
    const opened = new Map([['i:abc', true]])
    expect(resolveOpen({ id: 'i:abc', minLevel: 3, overrides: opened, pinned: false, floor: 1 })).toBe(true)
    const closed = new Map([['i:abc', false]])
    expect(resolveOpen({ id: 'i:abc', minLevel: 2, overrides: closed, pinned: false, floor: 3 })).toBe(false)
  })

  it('opens an item the reader is using whatever the level says', () => {
    for (const level of [1, 2, 3]) {
      // A row holding focus is open whatever the level or the turn's floor says, so it cannot be
      // folded away out from under the reader.
      expect(resolveOpen({ id: 'i:abc', minLevel: 3, overrides: NONE, pinned: true, floor: level })).toBe(true)
      // An item the person closed *themselves* stays closed: that was an explicit choice, and
      // pinning is about what the level does, not about overriding the person.
      expect(resolveOpen({ id: 'i:abc', minLevel: 3, overrides: new Map([['i:abc', false]]), pinned: true, floor: level })).toBe(false)
    }
  })

  it('consults only the item it was asked about', () => {
    const overrides = new Map([['i:abc', true]])
    expect(resolveOpen({ id: 'i:abc', minLevel: 3, overrides, pinned: false, floor: 1 })).toBe(true)
    expect(resolveOpen({ id: 'i:def', minLevel: 3, overrides, pinned: false, floor: 1 })).toBe(false)
  })
})

describe('a turn as one thing to open', () => {
  it('is closed at the first position and open above it, with nothing chosen', () => {
    expect(turnOpen(1, NONE, 't1')).toBe(false)
    expect(turnOpen(2, NONE, 't1')).toBe(true)
    expect(turnOpen(3, NONE, 't1')).toBe(true)
  })

  it('follows the turn\'s own control, both ways, at the position it was used', () => {
    expect(turnOpen(3, new Map([['turn:t1', false]]), 't1')).toBe(false)
    expect(turnOpen(1, new Map([['turn:t1', true]]), 't1')).toBe(true)
    // Another turn's control says nothing about this one.
    expect(turnOpen(3, new Map([['turn:t2', false]]), 't1')).toBe(true)
  })

  it('raises the floor of every item in a turn it was opened for, and lowers it when closed', () => {
    // Opened at the first position: the turn's level-2 rows become reachable there.
    expect(floorOf(1, new Map([['turn:t1', true]]), 't1')).toBe(2)
    // Closed at the last: its items go back to the conversation shape.
    expect(floorOf(3, new Map([['turn:t1', false]]), 't1')).toBe(1)
  })

  it('keeps a running turn\'s work open at every position, with nothing chosen', () => {
    for (const level of [1, 2, 3]) {
      expect(floorOf(level, NONE, 't1', true)).toBeGreaterThanOrEqual(2)
    }
    expect(floorOf(1, NONE, 't1', true)).toBe(2)
    // Running is derived from the live stream, so no override can close a reply the reader watched arrive.
    expect(floorOf(1, new Map([['turn:t1', false]]), 't1', true)).toBe(2)
  })

  it('never lowers as the position rises', () => {
    let seed = 3
    const rand = () => ((seed = (Math.imul(seed, 1664525) + 1013904223) >>> 0) / 4294967296)
    for (let n = 0; n < 200; n++) {
      // A random set of choices, one per turn and item the generator can name.
      const built = new Map<string, boolean>()
      for (let i = 0; i < 4; i++) {
        if (rand() < 0.5) built.set(`turn:t${i}`, rand() < 0.5)
        if (rand() < 0.5) built.set(`i:${i}`, rand() < 0.5)
      }
      const overrides: Overrides = built
      const running = rand() < 0.3
      const turn = `t${Math.floor(rand() * 4)}`
      let was = 0
      for (const level of [1, 2, 3]) {
        const now = turnFloor(level, overrides, turn, running)
        // Monotonicity: everything open at a position stays open at the next one up.
        expect(now).toBeGreaterThanOrEqual(was)
        was = now
      }
    }
  })
})

describe('a choice is valid only at the position it was made at', () => {
  it('is consulted at its own position', () => {
    const m = tagged(3, [['i:abc', false]])
    expect(liveOverrides(m, 3)).toBe(m.map)
  })

  it('is unreachable at any other position, so a stale map cannot leak into a new one', () => {
    const m = tagged(1, [['turn:t1', true]])
    for (const level of [2, 3]) {
      expect(liveOverrides(m, level).size).toBe(0)
      // The consequence: an item opened at 1 is not open at 3, and a turn closed at 3 is not closed at 1.
      expect(resolveOpen({ id: 'i:abc', minLevel: 3, overrides: liveOverrides(m, level), pinned: false, floor: floorOf(level, liveOverrides(m, level), 't1') })).toBe(level >= 3)
      expect(turnOpen(level, liveOverrides(m, level), 't1')).toBe(level >= 2)
    }
  })

  it('is nothing at all when no choice was made', () => {
    expect(liveOverrides(null, 1).size).toBe(0)
    expect(liveOverrides(null, 3).size).toBe(0)
  })

  it('is retired when the position is chosen again after moving away, not remembered', () => {
    // The reachable consequence of retire-by-tag: 1 → 3 → 1 does not bring a choice made at 1 back,
    // because each move replaces the whole map.
    const at1 = tagged(1, [['i:abc', true]])
    expect(liveOverrides(at1, 3).size).toBe(0)
    const backAt1 = tagged(1, [])
    expect(liveOverrides(backAt1, 1).size).toBe(0)
  })
})
