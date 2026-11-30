import { describe, expect, it } from 'vitest'
import { createScrollController } from '../../core/scroll/controller'
import { driftOf, keyAt, mountLab, readAt } from './checks'

const seeds = [1, 2, 3]

describe('keeping the reader’s place', () => {
  it.each(seeds)('adding 20 rows above moves nothing on screen (seed %i)', async (seed) => {
    const h = await mountLab(createScrollController(), { seed })
    await readAt(h, 0.5)
    const key = keyAt(h)
    expect(await driftOf(h, key, () => h.addAbove(20))).toBeLessThanOrEqual(1)
    expect(h.range().start).toBeLessThan(140)
  })

  it('older rows that arrive late are added above without moving anything', async () => {
    const h = await mountLab(createScrollController(), { initial: 200 })
    await readAt(h, 0.05)
    const key = keyAt(h)
    expect(await driftOf(h, key, () => h.loadOlder(30, 20))).toBeLessThanOrEqual(1)
  })
})
