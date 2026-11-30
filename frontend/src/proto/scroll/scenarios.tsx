/**
 * The scroll checks, each a fixed sequence of steps on the test page that
 * returns the worst error it saw in any drawn frame, in px. A working
 * controller keeps every one at 1 px or less.
 */
import { userEvent } from 'vitest/browser'
import type { ScrollController } from '../../core/scroll/controller'
import { driftOf, frame, frames, keyAt, mountLab, readAt, topOf, worstGapToEnd } from './checks'
import type { LabHandle } from './page'
import { startSampler } from './sampler'

type Make = () => ScrollController

export async function addAbove(make: Make, seed = 1): Promise<number> {
  const h = await mountLab(make(), { seed })
  await readAt(h, 0.5)
  return driftOf(h, keyAt(h), () => h.addAbove(20))
}

export async function olderRowsArriveLate(make: Make): Promise<number> {
  const h = await mountLab(make(), { initial: 200 })
  await readAt(h, 0.05)
  return driftOf(h, keyAt(h), () => h.loadOlder(30, 20))
}

export async function removeAbove(make: Make, seed = 1): Promise<number> {
  const h = await mountLab(make(), { seed })
  await readAt(h, 0.7)
  return driftOf(h, keyAt(h), () => h.removeAbove(20))
}

export async function removeBelow(make: Make, seed = 1): Promise<number> {
  const h = await mountLab(make(), { seed })
  await readAt(h, 0.3)
  return driftOf(h, keyAt(h), () => h.removeBelow(20))
}

/** The reader scrolls past the anchor row and, before the scroll is reported, that row and all above it are removed. */
export async function removeAnchorAfterUnseenScroll(make: Make): Promise<number> {
  const h = await mountLab(make(), { seed: 4 })
  await readAt(h, 0.5)
  const { index, past } = rowAtTop(h)
  if (past >= 300) throw new Error('the row at the top is too tall for this check')
  const key = keyAt(h, (past + 100) / h.scroller.clientHeight)
  return driftOf(
    h,
    key,
    () => {
      h.scroller.scrollTop += past
      h.removeAbove(index + 1)
    },
    past,
  )
}

export async function followWhileGrowing(make: Make): Promise<number> {
  const h = await mountLab(make())
  return worstGapToEnd(h, async () => {
    for (let i = 0; i < 5; i++) {
      h.grow(120)
      await frame()
      h.append()
      await frame()
    }
  })
}

export async function growWhileReading(make: Make): Promise<number> {
  const h = await mountLab(make())
  await readAt(h, 0.6)
  return driftOf(h, keyAt(h), async () => {
    for (let i = 0; i < 5; i++) {
      h.grow(120)
      h.append()
      await frame()
    }
  })
}

export async function backToEnd(make: Make): Promise<number> {
  const h = await mountLab(make())
  await readAt(h, 0.6)
  await readAt(h, 1)
  return worstGapToEnd(h, () => h.grow(200))
}

export async function jumpToEnd(make: Make): Promise<number> {
  const h = await mountLab(make())
  await readAt(h, 0.3)
  h.jumpToEnd()
  await frames(2)
  return worstGapToEnd(h, () => h.grow(200))
}

/** While following, a scroll up and then an update, before the scroll event. */
export async function scrollThenUpdate(make: Make): Promise<number> {
  const h = await mountLab(make())
  return driftOf(
    h,
    keyAt(h, 0.3),
    async () => {
      h.scroller.scrollTop -= 200
      h.grow(120)
      await frame()
      h.append()
    },
    -200,
  )
}

/** While following, an update and then a scroll up in the same task; later updates leave the reader alone. */
export async function updateThenScroll(make: Make): Promise<number> {
  const h = await mountLab(make())
  return driftOf(
    h,
    keyAt(h, 0.3),
    async () => {
      h.grow(120)
      h.scroller.scrollTop -= 200
      await frame()
      h.grow(120)
      h.append()
    },
    120 - 200,
  )
}

/** How far the content was ever pushed back against a wheel scroll up while older rows arrived. */
export async function wheelWhileLoading(make: Make): Promise<number> {
  const h = await mountLab(make(), { initial: 200 })
  await readAt(h, 0.08)
  const key = keyAt(h)
  const sampler = startSampler(() => topOf(h, key))
  await sampler.frames(1)
  const loading = h.loadOlder(30, 40)
  await userEvent.wheel(h.scroller, { delta: { y: -60 }, times: 5 })
  await loading
  await sampler.frames(6)
  const tops = sampler.stop()
  if (h.range().total !== 230) throw new Error('the older rows did not arrive')
  if (tops[tops.length - 1]! - tops[0]! < 100) throw new Error('the wheel did not scroll')
  // Scrolling up moves the content down: every frame must be at or below the last.
  return tops.slice(1).reduce((worst, t, i) => Math.max(worst, tops[i]! - t), 0)
}

/** The row at the top of the view: its place in the range, and how far below the top of the view it ends, plus 10 px. */
function rowAtTop(h: LabHandle): { index: number; past: number } {
  const top = h.scroller.scrollTop
  const rows = Array.from(h.content.children) as HTMLElement[]
  const index = rows.findIndex((r) => r.offsetTop + r.offsetHeight > top)
  const row = rows[index]!
  return { index, past: row.offsetTop + row.offsetHeight - top + 10 }
}
