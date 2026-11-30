/**
 * The page half of the scroll controller: measures the scrolling box, sets
 * its position and watches sizes. Elements that can serve as anchors carry
 * a `data-scroll-key` attribute.
 */
import type { Layout } from '../../core/scroll/anchor'
import type { ScrollController } from '../../core/scroll/controller'

export function measure(scroller: HTMLElement, content: HTMLElement): Layout {
  const origin = scroller.getBoundingClientRect().top + scroller.clientTop - scroller.scrollTop
  const boxes = Array.from(content.querySelectorAll<HTMLElement>('[data-scroll-key]'), (el) => {
    const r = el.getBoundingClientRect()
    return { key: el.dataset.scrollKey ?? '', top: r.top - origin, height: r.height }
  })
  return {
    view: { scrollTop: scroller.scrollTop, viewHeight: scroller.clientHeight, contentHeight: scroller.scrollHeight },
    boxes,
  }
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
  jumpToEnd(): void
  detach(): void
}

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
  scroller.style.overflowAnchor = 'none'
  const apply = () => {
    const target = controller.settle(measure(scroller, content))
    if (target !== null) setScrollTop(scroller, target)
    controller.record(measure(scroller, content))
    onChange()
  }
  const onScroll = () => {
    controller.scrolled(measure(scroller, content))
    onChange()
  }
  scroller.addEventListener('scroll', onScroll, { passive: true })
  const unobserve = observeSize([scroller, content], apply)
  controller.record(measure(scroller, content))
  return {
    prepare: () => controller.prepare(measure(scroller, content)),
    apply,
    jumpToEnd() {
      setScrollTop(scroller, controller.jumpToEnd(measure(scroller, content).view))
      controller.record(measure(scroller, content))
      onChange()
    },
    detach() {
      unobserve()
      scroller.removeEventListener('scroll', onScroll)
    },
  }
}
