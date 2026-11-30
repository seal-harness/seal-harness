/**
 * The transcript scroll controller's decisions. It never touches the page:
 * the platform layer measures a `Layout`, asks what position to set, sets it
 * and reports back.
 *
 * The cycle, run after every change to the rows and every size change,
 * before the browser draws:
 *   const target = c.settle(measure()); if (target !== null) set(target); c.record(measure())
 * and on every scroll event: c.scrolled(measure()).
 */
import { pickAnchor, shiftOf, type Box, type Layout } from './anchor'

export interface ScrollController {
  /** The scroll position to set now, or null to leave it. */
  settle(now: Layout): number | null
  /** Remembers the anchor once the page is settled. */
  record(now: Layout): void
  /** A scroll event arrived. */
  scrolled(now: Layout): void
}

export function createScrollController(): ScrollController {
  let anchor: Box | null = null
  let tops = new Map<string, number>()

  const record = (now: Layout) => {
    anchor = pickAnchor(now.boxes, now.view.scrollTop)
    tops = new Map(now.boxes.map((b) => [b.key, b.top]))
  }

  return {
    settle(now) {
      if (!anchor) return null
      // The shift is added to the position read in this same step, so a
      // scroll the reader made since the anchor was recorded is kept.
      const shift = shiftOf(anchor, tops, now)
      return shift !== null && Math.abs(shift) >= 0.5 ? now.view.scrollTop + shift : null
    },
    record,
    scrolled: record,
  }
}
