import { describe, expect, it } from 'vitest'
import { createScrollController } from '../../core/scroll/controller'
import * as check from './scenarios'

const make = () => createScrollController()
const seeds = [1, 2, 3]

describe('keeping the reader’s place', () => {
  it.each(seeds)('adding 20 rows above moves nothing on screen (seed %i)', async (seed) => {
    expect(await check.addAbove(make, seed)).toBeLessThanOrEqual(1)
  })

  it('older rows that arrive late are added above without moving anything', async () => {
    expect(await check.olderRowsArriveLate(make)).toBeLessThanOrEqual(1)
  })

  it.each(seeds)('removing 20 rows above moves nothing on screen (seed %i)', async (seed) => {
    expect(await check.removeAbove(make, seed)).toBeLessThanOrEqual(1)
  })

  it.each(seeds)('removing 20 rows below moves nothing on screen (seed %i)', async (seed) => {
    expect(await check.removeBelow(make, seed)).toBeLessThanOrEqual(1)
  })

  it('removing the rows above, the anchor among them, right after an unseen scroll keeps the new place', async () => {
    expect(await check.removeAnchorAfterUnseenScroll(make)).toBeLessThanOrEqual(1)
  })
})
