/**
 * The transcript scroll controller's decisions. It never touches the page:
 * the platform layer measures a `Layout`, asks what position to set, sets it
 * and reports back.
 *
 * Just before the page changes the rows: c.prepare(measure()).
 * After every change to the rows and every size change, before the browser
 * draws:
 *   const target = c.settle(measure()); if (target !== null) set(target); c.record(measure())
 * On every scroll event: c.scrolled(measure()).
 */
import { pickAnchor, shiftOf, type Box, type Layout } from './anchor'

export interface ScrollController {
  /** The page is about to change the rows. */
  prepare(now: Layout): void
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
  // The position read just before a change, kept because the browser may
  // clamp the position while the change is on the page uncorrected.
  let prepared: number | null = null

  const record = (now: Layout) => {
    anchor = pickAnchor(now.boxes, now.view.scrollTop)
    tops = new Map(now.boxes.map((b) => [b.key, b.top]))
  }

  return {
    prepare(now) {
      record(now)
      prepared = now.view.scrollTop
    },
    settle(now) {
      const base = prepared ?? now.view.scrollTop
      prepared = null
      if (!anchor) return null
      // The shift is added to a position read after the anchor was recorded,
      // so a scroll the reader made in between is kept.
      const shift = shiftOf(anchor, tops, now)
      if (shift === null) return null
      const target = base + shift
      return Math.abs(target - now.view.scrollTop) >= 0.5 ? target : null
    },
    record,
    scrolled: record,
  }
}
