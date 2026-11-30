/**
 * The scroll checks, each a fixed sequence of steps on the test page that
 * returns the worst error it saw in any drawn frame, in px. A working
 * controller keeps every one at 1 px or less.
 */
import { userEvent } from 'vitest/browser'
import type { ScrollController } from '../../core/scroll/controller'
import { driftOf, frame, frames, keyAt, mountLab, readAt, topOf, worstGapToEnd } from './checks'
import type { LabHandle } from './page'
import { startSampler, worstDrift } from '../../test/browser/sampler'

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

/** While following, the last row shrinks: the view stays at the end and keeps following. */
export async function shrinkAtEnd(make: Make): Promise<number> {
  const h = await mountLab(make())
  h.grow(300)
  await frames(2)
  const last = h.content.lastElementChild as HTMLElement
  const key = last.dataset.scrollKey ?? ''
  const shrink = await worstGapToEnd(h, () => h.setBlock(key, last.children.length - 1, 10))
  return Math.max(shrink, await worstGapToEnd(h, () => h.grow(200)))
}

/** While reading, a row above the view opens and closes, like a step being expanded. */
export async function stepAboveOpensAndCloses(make: Make, seed = 1): Promise<number> {
  const h = await mountLab(make(), { seed })
  await readAt(h, 0.5)
  const above = rowsAbove(h, 0)
  const row = above[above.length - 1]!
  const key = row.dataset.scrollKey ?? ''
  const was = (row.children[0] as HTMLElement).offsetHeight
  return driftOf(h, keyAt(h), async () => {
    h.setBlock(key, 0, was + 300)
    await frames(2)
    h.setBlock(key, 0, was)
  })
}

/** While reading, the window gets shorter and taller: what is at the top of the view stays there. */
export async function resizeWhileReading(make: Make): Promise<number> {
  const h = await mountLab(make())
  await readAt(h, 0.5)
  return driftOf(h, keyAt(h, 0.05), async () => {
    h.setViewHeight(250)
    await frames(2)
    h.setViewHeight(450)
  })
}

/** While following, the window gets shorter and taller: the end stays in view. */
export async function resizeWhileFollowing(make: Make): Promise<number> {
  const h = await mountLab(make())
  return worstGapToEnd(h, async () => {
    h.setViewHeight(250)
    await frames(2)
    h.setViewHeight(450)
  })
}

/** Reading in the middle of a message taller than the screen while it grows and rows above it are removed. */
export async function tallMessageReadInMiddle(make: Make): Promise<number> {
  const h = await mountLab(make())
  for (let i = 0; i < 6; i++) h.grow(240)
  await frames(2)
  const last = h.content.lastElementChild as HTMLElement
  h.scroller.scrollTop = last.offsetTop + last.offsetHeight / 2
  await frames(3)
  return driftOf(h, keyAt(h), async () => {
    h.grow(240)
    await frames(1)
    h.removeAbove(10)
    await frames(1)
    h.grow(240)
  })
}

/**
 * A seeded run of mixed steps while reading: rows added and removed at
 * both ends, growth at the end, rows above resized, and scrolls by the
 * reader. After each step, the content under the middle of the view has
 * moved only by the reader's own scroll.
 */
export async function randomSteps(make: Make, seed: number, steps = 30): Promise<number> {
  const h = await mountLab(make(), { seed, count: 400, initial: 120 })
  await readAt(h, 0.5)
  let state = seed >>> 0
  const rand = () => {
    state = (Math.imul(state, 1664525) + 1013904223) >>> 0
    return state / 4294967296
  }
  const el = h.scroller
  let worst = 0
  for (let i = 0; i < steps; i++) {
    const key = keyAt(h)
    const from = topOf(h, key)
    const sampler = startSampler(() => topOf(h, key))
    let moved = 0
    const r = rand()
    if (r < 0.15) {
      h.addAbove(1 + Math.floor(rand() * 15))
    } else if (r < 0.3) {
      const k = rowsAbove(h, 50).length
      if (k > 0) h.removeAbove(1 + Math.floor(rand() * k))
    } else if (r < 0.4) {
      const k = rowsBelow(h, 50).length
      if (k > 0) h.removeBelow(1 + Math.floor(rand() * k))
    } else if (r < 0.55) {
      h.grow(20 + Math.floor(rand() * 200))
    } else if (r < 0.65) {
      h.append()
    } else if (r < 0.8) {
      const above = rowsAbove(h, 0)
      const row = above[Math.floor(rand() * above.length)]
      if (row) h.setBlock(row.dataset.scrollKey ?? '', 0, 20 + Math.floor(rand() * 300))
    } else {
      const end = el.scrollHeight - el.clientHeight
      const target = Math.max(0, Math.min(end - 50, el.scrollTop + (rand() - 0.5) * 400))
      const before = el.scrollTop
      el.scrollTop = target
      moved = before - el.scrollTop
    }
    await sampler.frames(3)
    worst = Math.max(worst, worstDrift(sampler.stop(), from + moved))
  }
  return worst
}

/** Rows that end more than `margin` px above the top of the view. */
function rowsAbove(h: LabHandle, margin: number): HTMLElement[] {
  const limit = h.scroller.scrollTop - margin
  return (Array.from(h.content.children) as HTMLElement[]).filter((r) => r.offsetTop + r.offsetHeight < limit)
}

/** Rows that start more than `margin` px below the bottom of the view. */
function rowsBelow(h: LabHandle, margin: number): HTMLElement[] {
  const limit = h.scroller.scrollTop + h.scroller.clientHeight + margin
  return (Array.from(h.content.children) as HTMLElement[]).filter((r) => r.offsetTop > limit)
}

/** The row at the top of the view: its place in the range, and how far below the top of the view it ends, plus 10 px. */
function rowAtTop(h: LabHandle): { index: number; past: number } {
  const top = h.scroller.scrollTop
  const rows = Array.from(h.content.children) as HTMLElement[]
  const index = rows.findIndex((r) => r.offsetTop + r.offsetHeight > top)
  const row = rows[index]!
  return { index, past: row.offsetTop + row.offsetHeight - top + 10 }
}
