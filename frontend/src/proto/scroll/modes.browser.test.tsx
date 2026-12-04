import { describe, expect, it } from 'vitest'
import { createScrollController } from '../../core/scroll/controller'
import * as check from './scenarios'

const make = () => createScrollController()

describe('following the end', () => {
  it('keeps the end in view after every update while following', async () => {
    expect(await check.followWhileGrowing(make)).toBeLessThanOrEqual(1)
  })

  it('a growing last row moves nothing while reading', async () => {
    expect(await check.growWhileReading(make)).toBeLessThanOrEqual(1)
  })

  it('reaching the end again goes back to following', async () => {
    expect(await check.backToEnd(make)).toBeLessThanOrEqual(1)
  })

  it('the jump goes to the end and follows it', async () => {
    expect(await check.jumpToEnd(make)).toBeLessThanOrEqual(1)
  })
})

describe('the view never moves against the reader', () => {
  it('a scroll up, then an update before the scroll event: the scroll is kept', async () => {
    expect(await check.scrollThenUpdate(make)).toBeLessThanOrEqual(1)
  })

  it('an update, then a scroll up in the same task: the end is not forced back', async () => {
    expect(await check.updateThenScroll(make)).toBeLessThanOrEqual(1)
  })

  it('a wheel scroll while older rows load is never pushed back when they arrive', async () => {
    expect(await check.wheelWhileLoading(make)).toBeLessThanOrEqual(1)
  })
})
