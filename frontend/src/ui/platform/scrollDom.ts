/**
 * The page half of the scroll controller: measures the scrolling box, sets
 * its position and watches sizes. Elements that can serve as anchors carry
 * a `data-scroll-key` attribute.
 */
import type { Layout } from '../../core/scroll/anchor'
import type { Edges } from '../../core/transcript/window'
import type { ScrollController } from '../../core/scroll/controller'
import { jumpPosition, jumpStart } from '../../core/scroll/jump'

/**
 * The element that scrolls the transcript: the transcript itself, or in a
 * slim window, where the whole page scrolls, the nearest ancestor that
 * scrolls, or the document.
 */
export function scrollerOf(el: HTMLElement): HTMLElement {
  for (let at: HTMLElement | null = el; at; at = at.parentElement) {
    const y = getComputedStyle(at).overflowY
    if ((y === 'auto' || y === 'scroll') && at !== document.body) return at
  }
  return (document.scrollingElement as HTMLElement | null) ?? document.documentElement
}

const isDocument = (scroller: HTMLElement) => scroller === document.scrollingElement

/** Where the scroller's scroll events arrive: the document's arrive at the window. */
export const scrollEvents = (scroller: HTMLElement): HTMLElement | Window => (isDocument(scroller) ? window : scroller)

/** Where the top of the scroller's view is on screen. */
function viewTop(scroller: HTMLElement): number {
  return isDocument(scroller) ? 0 : scroller.getBoundingClientRect().top + scroller.clientTop
}

/** Where an element is in the scrolled content (0 is the top of everything the scroller scrolls). */
function contentBox(origin: number, el: Element): { top: number; height: number } {
  const r = el.getBoundingClientRect()
  return { top: r.top - origin, height: r.height }
}

const originOf = (scroller: HTMLElement) => viewTop(scroller) - scroller.scrollTop

const rowsOf = (content: HTMLElement) => (Array.from(content.children) as HTMLElement[]).filter((el) => el.dataset.scrollKey)

export function measure(scroller: HTMLElement, content: HTMLElement): Layout {
  const origin = originOf(scroller)
  const boxes = Array.from(content.querySelectorAll<HTMLElement>('[data-scroll-key]'), (el) => ({
    key: el.dataset.scrollKey ?? '',
    ...contentBox(origin, el),
  }))
  return {
    view: { scrollTop: scroller.scrollTop, viewHeight: scroller.clientHeight, contentHeight: scroller.scrollHeight },
    boxes,
  }
}

/**
 * How much of the rows on the page lies beyond each edge of the view, and
 * which rows are far beyond it. The space standing in for rows that are not
 * on the page does not count.
 */
export function measureEdges(scroller: HTMLElement, content: HTMLElement): Edges {
  const screen = scroller.clientHeight
  const top = scroller.scrollTop
  const origin = originOf(scroller)
  const rows = rowsOf(content).map((el) => contentBox(origin, el))
  const first = rows[0] ?? contentBox(origin, content)
  const last = rows[rows.length - 1] ?? first
  let farAbove = 0
  while (farAbove < rows.length - 1 && rows[farAbove]!.top + rows[farAbove]!.height < top - 2 * screen) farAbove++
  let farBelow = 0
  while (farBelow < rows.length - 1 && rows[rows.length - 1 - farBelow]!.top > top + 3 * screen) farBelow++
  return { above: Math.max(0, top - first.top), below: Math.max(0, last.top + last.height - top - screen), screen, farAbove, farBelow }
}

/** The heights of the rows on the page, by key. */
export function rowHeights(content: HTMLElement): Map<string, number> {
  return new Map(rowsOf(content).map((el) => [el.dataset.scrollKey ?? '', el.getBoundingClientRect().height]))
}

/**
 * Where the top of the view is, measured from the top of the content, and
 * whether no row on the page is in view: the reader went past them, e.g.
 * by dragging the scrollbar.
 */
export function viewInContent(scroller: HTMLElement, content: HTMLElement): { top: number; missed: boolean } {
  const origin = originOf(scroller)
  const top = scroller.scrollTop
  const bottom = top + scroller.clientHeight
  const rows = rowsOf(content).map((el) => contentBox(origin, el))
  const missed = rows.length > 0 && !rows.some((b) => b.top < bottom && b.top + b.height > top)
  return { top: top - contentBox(origin, content).top, missed }
}

/** Keys of the rows holding keyboard focus or either end of the selected text. */
export function pinnedKeys(content: HTMLElement): Set<string> {
  const keys = new Set<string>()
  const add = (node: Node | null | undefined) => {
    const el = node instanceof Element ? node : node?.parentElement
    const row = el?.closest<HTMLElement>('[data-scroll-key]')
    if (row && content.contains(row) && row.dataset.scrollKey) keys.add(row.dataset.scrollKey)
  }
  add(document.activeElement)
  const sel = document.getSelection()
  if (sel && !sel.isCollapsed) {
    add(sel.anchorNode)
    add(sel.focusNode)
  }
  return keys
}

/** The row at the top of the view and how far the view is into it. */
export function rowAtTop(scroller: HTMLElement, content: HTMLElement): { key: string; offset: number } | null {
  const top = scroller.scrollTop
  const origin = originOf(scroller)
  for (const el of rowsOf(content)) {
    const b = contentBox(origin, el)
    if (b.top + b.height > top) return { key: el.dataset.scrollKey ?? '', offset: top - b.top }
  }
  return null
}

/** The top of the row `key` in the scrolled content, or null when it isn't on the page. */
export function rowTop(scroller: HTMLElement, content: HTMLElement, key: string): number | null {
  const el = rowsOf(content).find((r) => r.dataset.scrollKey === key)
  return el ? contentBox(originOf(scroller), el).top : null
}

export function setScrollTop(scroller: HTMLElement, top: number): void {
  scroller.scrollTop = top
}

/** Calls `fn` whenever one of `targets` changes size, before that frame is drawn. */
export function observeSize(targets: Element[], fn: () => void): () => void {
  if (typeof ResizeObserver === 'undefined') return () => {}
  const ro = new ResizeObserver(fn)
  for (const t of targets) ro.observe(t)
  return () => ro.disconnect()
}

export type ScrollKeeper = {
  /** Run just before changing the rows. */
  prepare(): void
  /** Run after every change to the rows, before the browser draws. */
  apply(): void
  /**
   * Goes to the end and follows it from then on. Animated when `smooth`;
   * any scroll by the reader during the animation stops it for good.
   */
  jumpToEnd(smooth?: boolean): void
  /** Puts the view at `top`, as if the reader had scrolled there; with `read`, reading even at the end. */
  placeAt(top: number, read?: boolean): void
  /** Brings the row `key` to the top of the view, animated when `smooth`. */
  toRow(key: string, smooth?: boolean): void
  detach(): void
}

/** The jump is instant with reduced motion or in a hidden page. */
export function jumpIsSmooth(): boolean {
  if (typeof document !== 'undefined' && document.hidden) return false
  return !(typeof matchMedia === 'function' && matchMedia('(prefers-reduced-motion: reduce)').matches)
}

/** Space left above a row brought to the top of the view, in px. */
const ROW_MARGIN = 16

const SCROLL_KEYS = new Set(['ArrowUp', 'ArrowDown', 'PageUp', 'PageDown', 'Home', 'End', ' '])

/**
 * Connects a controller to a scrolling box. The browser's own scroll
 * anchoring is switched off so every engine behaves the same. `onChange`
 * runs after every step that may have changed the controller's mode.
 */
export function keepScroll(
  scroller: HTMLElement,
  content: HTMLElement,
  controller: ScrollController,
  onChange: () => void = () => {},
): ScrollKeeper {
  const anchoring = scroller.style.overflowAnchor
  scroller.style.overflowAnchor = 'none'
  // The document's scroll events arrive at the window.
  const events = scrollEvents(scroller)
  // The running jump: the position it last set, and how to stop it.
  let jump: { at: number; stop(): void } | null = null
  const apply = () => {
    const target = controller.settle(measure(scroller, content))
    if (target !== null) setScrollTop(scroller, target)
    controller.record(measure(scroller, content))
    if (jump) jump.at = scroller.scrollTop
    onChange()
  }
  const jumpNow = () => {
    jump?.stop()
    setScrollTop(scroller, controller.jumpToEnd(measure(scroller, content).view))
    controller.record(measure(scroller, content))
    onChange()
  }
  /**
   * Moves towards `target()`, read again every frame, and calls `finish`
   * at the end. Any scroll by the reader on the way stops it for good.
   */
  const animate = (target: () => number, finish: () => void) => {
    jump?.stop()
    const v = measure(scroller, content).view
    const from = jumpStart(v.scrollTop, target(), v.viewHeight)
    setScrollTop(scroller, from)
    controller.record(measure(scroller, content))
    const started = performance.now()
    let raf = 0
    const onKey = (e: KeyboardEvent) => {
      if (SCROLL_KEYS.has(e.key)) stop()
    }
    const stop = () => {
      cancelAnimationFrame(raf)
      scroller.removeEventListener('wheel', stop)
      scroller.removeEventListener('touchstart', stop)
      scroller.removeEventListener('pointerdown', stop)
      scroller.removeEventListener('keydown', onKey)
      jump = null
    }
    const running = { at: scroller.scrollTop, stop }
    jump = running
    scroller.addEventListener('wheel', stop, { passive: true })
    scroller.addEventListener('touchstart', stop, { passive: true })
    scroller.addEventListener('pointerdown', stop)
    scroller.addEventListener('keydown', onKey)
    const step = (now: number) => {
      // Moved by something other than the jump: the reader scrolled.
      if (Math.abs(scroller.scrollTop - running.at) > 1) return stop()
      const top = jumpPosition(from, target(), now - started)
      if (top === null) {
        stop()
        return finish()
      }
      setScrollTop(scroller, top)
      controller.record(measure(scroller, content))
      running.at = scroller.scrollTop
      raf = requestAnimationFrame(step)
    }
    raf = requestAnimationFrame(step)
  }
  const endTop = () => scroller.scrollHeight - scroller.clientHeight
  const rowTarget = (key: string) => () => Math.min(endTop(), Math.max(0, (rowTop(scroller, content, key) ?? scroller.scrollTop) - ROW_MARGIN))
  const placeAt = (top: number, read = false) => {
    jump?.stop()
    setScrollTop(scroller, top)
    controller.scrolled(measure(scroller, content))
    if (read) controller.read()
    onChange()
  }
  const onScroll = () => {
    controller.scrolled(measure(scroller, content))
    onChange()
  }
  events.addEventListener('scroll', onScroll, { passive: true })
  const unobserve = observeSize([scroller, content], apply)
  controller.record(measure(scroller, content))
  return {
    prepare: () => controller.prepare(measure(scroller, content)),
    apply,
    jumpToEnd: (smooth = false) => (smooth ? animate(endTop, jumpNow) : jumpNow()),
    placeAt,
    toRow(key, smooth = false) {
      const target = rowTarget(key)
      if (smooth) animate(target, () => placeAt(target()))
      else placeAt(target())
    },
    detach() {
      jump?.stop()
      unobserve()
      events.removeEventListener('scroll', onScroll)
      scroller.style.overflowAnchor = anchoring
    },
  }
}
