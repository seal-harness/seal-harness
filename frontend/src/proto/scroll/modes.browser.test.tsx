import { describe, expect, it } from 'vitest'
import { userEvent } from 'vitest/browser'
import { createScrollController } from '../../core/scroll/controller'
import { driftOf, frame, frames, keyAt, mountLab, readAt, topOf, worstGapToEnd } from './checks'
import { startSampler } from './sampler'

describe('following the end', () => {
  it('keeps the end in view after every update while following', async () => {
    const h = await mountLab(createScrollController())
    const gap = await worstGapToEnd(h, async () => {
      for (let i = 0; i < 5; i++) {
        h.grow(120)
        await frame()
        h.append()
        await frame()
      }
    })
    expect(gap).toBeLessThanOrEqual(1)
  })

  it('a growing last row moves nothing while reading', async () => {
    const h = await mountLab(createScrollController())
    await readAt(h, 0.6)
    const key = keyAt(h)
    const drift = await driftOf(h, key, async () => {
      for (let i = 0; i < 5; i++) {
        h.grow(120)
        h.append()
        await frame()
      }
    })
    expect(drift).toBeLessThanOrEqual(1)
  })

  it('reaching the end again goes back to following', async () => {
    const h = await mountLab(createScrollController())
    await readAt(h, 0.6)
    await readAt(h, 1)
    expect(await worstGapToEnd(h, () => h.grow(200))).toBeLessThanOrEqual(1)
  })

  it('the jump goes to the end and follows it', async () => {
    const h = await mountLab(createScrollController())
    await readAt(h, 0.3)
    h.jumpToEnd()
    await frames(2)
    expect(await worstGapToEnd(h, () => h.grow(200))).toBeLessThanOrEqual(1)
  })
})

describe('the view never moves against the reader', () => {
  it('a scroll up, then an update before the scroll event: the scroll is kept', async () => {
    const h = await mountLab(createScrollController())
    const key = keyAt(h, 0.3)
    const drift = await driftOf(
      h,
      key,
      async () => {
        h.scroller.scrollTop -= 200
        h.grow(120)
        await frame()
        h.append()
      },
      -200,
    )
    expect(drift).toBeLessThanOrEqual(1)
  })

  it('an update, then a scroll up in the same task: the end is not forced back', async () => {
    const h = await mountLab(createScrollController())
    const key = keyAt(h, 0.3)
    const drift = await driftOf(
      h,
      key,
      async () => {
        h.grow(120)
        h.scroller.scrollTop -= 200
        await frame()
        h.grow(120)
        h.append()
      },
      120 - 200,
    )
    expect(drift).toBeLessThanOrEqual(1)
  })

  it('a wheel scroll while older rows load is never pushed back when they arrive', async () => {
    const h = await mountLab(createScrollController(), { initial: 200 })
    await readAt(h, 0.08)
    const key = keyAt(h)
    const sampler = startSampler(() => topOf(h, key))
    await sampler.frames(1)
    const loading = h.loadOlder(30, 40)
    await userEvent.wheel(h.scroller, { delta: { y: -60 }, times: 5 })
    await loading
    await sampler.frames(6)
    const tops = sampler.stop()
    // Scrolling up moves the content down: every frame is at or below the last.
    const pushedBack = tops.slice(1).reduce((worst, t, i) => Math.max(worst, tops[i]! - t), 0)
    expect(pushedBack).toBeLessThanOrEqual(1)
    expect(tops[tops.length - 1]! - tops[0]!).toBeGreaterThan(100)
    expect(h.range().total).toBe(230)
  })
})
