import { describe, expect, it } from 'vitest'
import { createScrollController } from '../../core/scroll/controller'
import type { LabHandle } from './page'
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

  it.each(seeds)('removing 20 rows above moves nothing on screen (seed %i)', async (seed) => {
    const h = await mountLab(createScrollController(), { seed })
    await readAt(h, 0.7)
    const key = keyAt(h)
    expect(await driftOf(h, key, () => h.removeAbove(20))).toBeLessThanOrEqual(1)
  })

  it.each(seeds)('removing 20 rows below moves nothing on screen (seed %i)', async (seed) => {
    const h = await mountLab(createScrollController(), { seed })
    await readAt(h, 0.3)
    const key = keyAt(h)
    expect(await driftOf(h, key, () => h.removeBelow(20))).toBeLessThanOrEqual(1)
  })

  it('removing the rows above, the anchor among them, right after an unseen scroll keeps the new place', async () => {
    const h = await mountLab(createScrollController(), { seed: 4 })
    await readAt(h, 0.5)
    const { index, past } = rowAtTop(h)
    expect(past).toBeLessThan(300)
    const key = keyAt(h, (past + 100) / h.scroller.clientHeight)
    const drift = await driftOf(
      h,
      key,
      () => {
        h.scroller.scrollTop += past
        h.removeAbove(index + 1)
      },
      past,
    )
    expect(drift).toBeLessThanOrEqual(1)
  })
})

/** The row at the top of the view: its place in the range, and how far its bottom is below the top of the view. */
function rowAtTop(h: LabHandle): { index: number; past: number } {
  const top = h.scroller.scrollTop
  const rows = Array.from(h.content.children) as HTMLElement[]
  const index = rows.findIndex((r) => r.offsetTop + r.offsetHeight > top)
  const row = rows[index]!
  return { index, past: row.offsetTop + row.offsetHeight - top + 10 }
}

