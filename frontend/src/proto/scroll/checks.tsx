/**
 * Shared steps for the scroll checks: mount the test page with a controller,
 * pick what the reader is looking at, and measure how far it moves in any
 * drawn frame while something changes.
 */
import { render } from 'vitest-browser-react'
import type { ScrollController } from '../../core/scroll/controller'
import { generate } from './generate'
import { ScrollLab, type LabHandle } from './page'
import { startSampler, worstDrift } from '../../test/browser/sampler'

export const frame = () => new Promise<void>((r) => requestAnimationFrame(() => r()))
export const frames = async (n: number) => {
  for (let i = 0; i < n; i++) await frame()
}

export async function mountLab(
  controller: ScrollController,
  opts: { seed?: number; count?: number; initial?: number } = {},
): Promise<LabHandle> {
  const seed = opts.seed ?? 1
  let handle: LabHandle | undefined
  await render(
    <ScrollLab
      seed={seed}
      rows={generate(seed, opts.count ?? 200)}
      initial={opts.initial ?? 60}
      controller={controller}
      onReady={(h) => (handle = h)}
    />,
  )
  await frames(2)
  if (!handle) throw new Error('page not ready')
  return handle
}

/** Scrolls to `fraction` of the way down and waits until things are quiet. */
export async function readAt(h: LabHandle, fraction: number): Promise<void> {
  h.scroller.scrollTop = (h.scroller.scrollHeight - h.scroller.clientHeight) * fraction
  await frames(3)
}

/** The key of the innermost anchorable element at a height inside the view (0 top, 1 bottom). */
export function keyAt(h: LabHandle, fraction = 0.5): string {
  const r = h.scroller.getBoundingClientRect()
  const hit = document.elementFromPoint(r.left + 10, r.top + r.height * fraction)
  const key = hit?.closest<HTMLElement>('[data-scroll-key]')?.dataset.scrollKey
  if (!key) throw new Error('nothing under the point')
  return key
}

/** Where the element with `key` is, relative to the top of the view. */
export function topOf(h: LabHandle, key: string): number {
  const el = h.content.querySelector(`[data-scroll-key="${key}"]`)
  if (!el) return Number.POSITIVE_INFINITY
  return el.getBoundingClientRect().top - h.scroller.getBoundingClientRect().top
}

/**
 * The worst on-screen move of the element with `key`, sampled after every
 * frame, while `act` runs. `readerMoved` is how far the reader's own scroll
 * inside `act` should move it, which is not counted.
 */
export async function driftOf(h: LabHandle, key: string, act: () => unknown, readerMoved = 0): Promise<number> {
  const from = topOf(h, key)
  const sampler = startSampler(() => topOf(h, key))
  await sampler.frames(2)
  const before = worstDrift(sampler.samples, from)
  const cut = sampler.samples.length
  await act()
  await sampler.frames(4)
  return Math.max(before, worstDrift(sampler.stop().slice(cut), from - readerMoved))
}

/** Distance from the bottom of the view to the end of the content, after every frame while `act` runs. */
export async function worstGapToEnd(h: LabHandle, act: () => unknown): Promise<number> {
  const el = h.scroller
  const sampler = startSampler(() => el.scrollHeight - el.clientHeight - el.scrollTop)
  await sampler.frames(1)
  await act()
  await sampler.frames(4)
  return worstDrift(sampler.stop(), 0)
}
