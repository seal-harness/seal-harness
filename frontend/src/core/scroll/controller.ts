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
 *
 * Two modes. Following keeps the end in view after every change. Reading
 * keeps the anchor still; it starts with any scroll by the reader away from
 * the end and stops when the reader comes back to the end or jumps there.
 */
import { pickAnchor, shiftOf, type Box, type Layout, type View } from './anchor'

export type ScrollMode = 'following' | 'reading'

export interface ScrollController {
  mode(): ScrollMode
  /** The page is about to change the rows. */
  prepare(now: Layout): void
  /** The scroll position to set now, or null to leave it. */
  settle(now: Layout): number | null
  /** Remembers the anchor once the page is settled. */
  record(now: Layout): void
  /** A scroll event arrived. */
  scrolled(now: Layout): void
  /** The reader asked for the end: the position to set, and following from now on. */
  jumpToEnd(view: View): number
  /** Reading from now on, wherever the view is: a remembered place was put back. */
  read(): void
}

export type ScrollOptions = {
  mode?: ScrollMode
  /** How close to the end, in px, still counts as at the end. */
  slack?: number
}

const endOf = (v: View) => Math.max(0, v.contentHeight - v.viewHeight)

export function createScrollController({ mode = 'following', slack = 2 }: ScrollOptions = {}): ScrollController {
  let current: ScrollMode = mode
  // The position when the page was last settled; any other position seen
  // later was the reader's doing, whether or not its scroll event came yet.
  let settledTop: number | null = null
  let anchor: Box | null = null
  let tops = new Map<string, number>()
  // The position read just before a change, kept because the browser may
  // clamp the position while the change is on the page uncorrected.
  let prepared: number | null = null

  const noticeReader = (v: View) => {
    if (settledTop === null || Math.abs(v.scrollTop - settledTop) < 0.5) return
    // Content that got shorter makes the browser pull the position up to the
    // new end; that is not the reader.
    const clamped = v.scrollTop < settledTop && v.scrollTop >= endOf(v) - 0.5
    if (!clamped) current = v.scrollTop >= endOf(v) - slack ? 'following' : 'reading'
  }

  const record = (now: Layout) => {
    settledTop = now.view.scrollTop
    anchor = pickAnchor(now.boxes, now.view.scrollTop)
    tops = new Map(now.boxes.map((b) => [b.key, b.top]))
  }

  return {
    mode: () => current,
    prepare(now) {
      noticeReader(now.view)
      record(now)
      prepared = now.view.scrollTop
    },
    settle(now) {
      const v = now.view
      // The browser pulls the position up to a shorter end when the content
      // gets shorter. That move is not the reader, and the position before it
      // is the real one: the one read in prepare() when a change was prepared
      // for, else the one recorded when the page was last settled — the
      // content can also shrink on its own, when the space standing in for the
      // rows off the page is corrected against the rows now measured. Any
      // other move was the reader.
      const atNewEnd = v.scrollTop >= endOf(v) - 0.5
      const wasBeyond = prepared ?? settledTop
      const clamped = wasBeyond !== null && v.scrollTop < wasBeyond && atNewEnd
      const base = clamped ? wasBeyond : v.scrollTop
      if (!clamped) noticeReader(v)
      prepared = null
      if (current === 'following') {
        const end = endOf(now.view)
        return Math.abs(end - now.view.scrollTop) >= 0.5 ? end : null
      }
      if (!anchor) return null
      // The shift is added to a position read after the anchor was recorded,
      // so a scroll the reader made in between is kept.
      const shift = shiftOf(anchor, tops, now)
      if (shift === null) return null
      const target = base + shift
      return Math.abs(target - now.view.scrollTop) >= 0.5 ? target : null
    },
    record,
    scrolled(now) {
      noticeReader(now.view)
      record(now)
    },
    jumpToEnd(view) {
      current = 'following'
      return endOf(view)
    },
    read() {
      current = 'reading'
    },
  }
}
