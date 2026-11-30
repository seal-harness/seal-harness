/**
 * An unlinked test page for the transcript scroll controller: one scrolling
 * box holding a continuous range of generated rows. Only the browser tests
 * render it; its few styles are test fixtures.
 */
import { useEffect, useLayoutEffect, useRef, useState } from 'react'
import { flushSync } from 'react-dom'
import type { ScrollController } from '../../core/scroll/controller'
import { keepScroll, type ScrollKeeper } from '../../ui/platform/scrollDom'
import { makeRow, type GenRow } from './generate'

export type LabHandle = {
  scroller: HTMLDivElement
  content: HTMLDivElement
  /** Shows `n` more rows above the range, making older rows when needed. */
  addAbove(n: number): void
  removeAbove(n: number): void
  removeBelow(n: number): void
  /** A new row at the end of the transcript. */
  append(): void
  /** The last row grows by one block of `px`. */
  grow(px: number): void
  /** Sets the height of one block, like a step opening or closing. */
  setBlock(key: string, index: number, px: number): void
  /** Asks for `n` older rows; they arrive after `delayMs`. */
  loadOlder(n: number, delayMs: number): Promise<void>
  /** Changes the height of the scrolling box, like a window resize. */
  setViewHeight(px: number): void
  /** The reader's jump to the end. */
  jumpToEnd(): void
  range(): { start: number; end: number; total: number }
}

export type LabProps = {
  seed: number
  rows: GenRow[]
  /** Rows on the page at first, counted from the end. */
  initial?: number
  /** Adds and removes rows near the edges as the reader scrolls. */
  auto?: boolean
  height?: number
  /** Keeps the reader's place; without one the page does nothing about it. */
  controller?: ScrollController
  onReady(handle: LabHandle): void
}

type State = { rows: GenRow[]; start: number; end: number; oldest: number; newest: number }

const BATCH = 10

export function ScrollLab({ seed, rows, initial = 40, auto = false, height = 400, controller, onReady }: LabProps) {
  const scrollerRef = useRef<HTMLDivElement>(null)
  const contentRef = useRef<HTMLDivElement>(null)
  const [state, setState] = useState<State>(() => ({
    rows,
    start: Math.max(0, rows.length - initial),
    end: rows.length,
    oldest: rows[0]?.age ?? 0,
    newest: rows[rows.length - 1]?.age ?? 0,
  }))
  const stateRef = useRef(state)
  stateRef.current = state

  const keeper = useRef<ScrollKeeper | null>(null)
  const update = (fn: (s: State) => State) => {
    keeper.current?.prepare()
    flushSync(() => setState(fn))
  }

  const edges = () => {
    const el = scrollerRef.current
    const content = contentRef.current
    if (!el || !content || !auto) return
    const s = stateRef.current
    const screen = el.clientHeight
    const above = el.scrollTop
    const below = el.scrollHeight - el.scrollTop - screen
    const kids = Array.from(content.children) as HTMLElement[]
    if (above < screen && s.start > 0) {
      update((st) => ({ ...st, start: Math.max(0, st.start - BATCH) }))
    } else if (above > 3 * screen) {
      const limit = el.scrollTop - 2 * screen
      let k = 0
      while (k < kids.length - 1 && kids[k]!.offsetTop + kids[k]!.offsetHeight < limit) k++
      if (k > 0) update((st) => ({ ...st, start: st.start + k }))
    }
    if (below < screen && s.end < s.rows.length) {
      update((st) => ({ ...st, end: Math.min(st.rows.length, st.end + BATCH) }))
    } else if (below > 3 * screen) {
      const limit = el.scrollTop + screen + 2 * screen
      let k = 0
      while (k < kids.length - 1 && kids[kids.length - 1 - k]!.offsetTop > limit) k++
      if (k > 0) update((st) => ({ ...st, end: st.end - k }))
    }
  }

  useLayoutEffect(() => {
    const el = scrollerRef.current
    const content = contentRef.current
    if (!el || !content) return
    el.scrollTop = el.scrollHeight
    if (!controller) return
    keeper.current = keepScroll(el, content, controller)
    return () => keeper.current?.detach()
  }, [controller])

  // Every change to the rows is settled before the browser draws it.
  useLayoutEffect(() => keeper.current?.apply())

  useEffect(() => {
    const el = scrollerRef.current
    if (!el || !auto) return
    el.addEventListener('scroll', edges)
    return () => el.removeEventListener('scroll', edges)
  })

  // At most one edge check per frame, after the frame's changes are on screen.
  useEffect(() => {
    if (!auto) return
    const id = requestAnimationFrame(edges)
    return () => cancelAnimationFrame(id)
  })

  useEffect(() => {
    const scroller = scrollerRef.current
    const content = contentRef.current
    if (!scroller || !content) return
    const older = (st: State, n: number): State => {
      const made: GenRow[] = []
      for (let i = n; i >= 1; i--) made.push(makeRow(seed, st.oldest + i, height))
      return { ...st, rows: [...made, ...st.rows], start: st.start + n, end: st.end + n, oldest: st.oldest + n }
    }
    onReady({
      scroller,
      content,
      addAbove: (n) =>
        update((st) => {
          const missing = Math.max(0, n - st.start)
          const grown = missing > 0 ? older(st, missing) : st
          return { ...grown, start: grown.start + missing - n }
        }),
      removeAbove: (n) => update((st) => ({ ...st, start: Math.min(st.end, st.start + n) })),
      removeBelow: (n) => update((st) => ({ ...st, end: Math.max(st.start, st.end - n) })),
      append: () =>
        update((st) => {
          const age = st.newest - 1
          const atEnd = st.end === st.rows.length
          return { ...st, rows: [...st.rows, makeRow(seed, age, height)], newest: age, end: atEnd ? st.end + 1 : st.end }
        }),
      grow: (px) =>
        update((st) => {
          const last = st.rows[st.rows.length - 1]
          if (!last) return st
          return { ...st, rows: [...st.rows.slice(0, -1), { ...last, blocks: [...last.blocks, px] }] }
        }),
      setBlock: (key, index, px) =>
        update((st) => ({
          ...st,
          rows: st.rows.map((r) => (r.key === key ? { ...r, blocks: r.blocks.map((h, i) => (i === index ? px : h)) } : r)),
        })),
      loadOlder: (n, delayMs) =>
        new Promise<void>((resolve) => {
          setTimeout(() => {
            update((st) => {
              const grown = older(st, n)
              return { ...grown, start: 0 }
            })
            resolve()
          }, delayMs)
        }),
      setViewHeight: (px) => {
        scroller.style.height = `${px}px`
      },
      jumpToEnd: () => keeper.current?.jumpToEnd(),
      range: () => ({ start: stateRef.current.start, end: stateRef.current.end, total: stateRef.current.rows.length }),
    })
    // The handle is made once; it reads the latest state through refs.
  }, [])

  return (
    <div
      ref={scrollerRef}
      data-testid="scroller"
      style={{ height, overflowY: 'auto', overflowAnchor: 'none', position: 'relative', font: '14px/20px sans-serif' }}
    >
      <div ref={contentRef}>
        {state.rows.slice(state.start, state.end).map((row) => (
          <div key={row.key} data-scroll-key={row.key} style={{ borderTop: '1px solid #ccc' }}>
            {row.blocks.map((h, i) => (
              <div key={i} data-scroll-key={`${row.key}.${i}`} style={{ height: h, overflow: 'hidden' }}>
                {row.key} block {i}
              </div>
            ))}
          </div>
        ))}
      </div>
    </div>
  )
}
