import { describe, expect, it } from 'vitest'
import type { ScrollController } from '../../core/scroll/controller'
import { createBrokenController } from './broken'
import * as check from './scenarios'

// Every check that needs a correction must catch a controller that skips it.
const needsCorrection = [
  check.addAbove,
  check.olderRowsArriveLate,
  check.removeAbove,
  check.removeAnchorAfterUnseenScroll,
  check.followWhileGrowing,
  check.backToEnd,
  check.jumpToEnd,
  check.updateThenScroll,
  check.shrinkAtEnd,
  check.stepAboveOpensAndCloses,
  check.resizeWhileFollowing,
  check.tallMessageReadInMiddle,
  function randomSteps(make: () => ScrollController) {
    return check.randomSteps(make, 11)
  },
]

describe('a controller that skips the correction', () => {
  it.each(needsCorrection.map((c) => [c.name, c] as const))('is caught by the %s check', async (_, run) => {
    expect(await run(createBrokenController)).toBeGreaterThan(1)
  })
})
