/**
 * The real transcript, mounted with made-up rows in a page laid out like the
 * session page, for real-browser scroll checks. Rows are seeded so every run
 * draws the same page.
 */
import '../../styles/seal.css'
import '../../styles/app.css'
import { useState } from 'react'
import { render } from 'vitest-browser-react'
import { createFakePorts } from '../../core/connection/fakePorts'
import { PortsProvider } from '../../ui/bind/core'
import { ViewControl } from '../../ui/session/ViewControl'
import type { ViewMode } from '../../core/transcript/openness'
import type { PlaceKeeper } from '../../core/scroll/position'
import { createStore, type WritableStore } from '../../core/store'
import type { MessageRow, TranscriptRow } from '../../core/transcript/messages'
import type { OlderState, TranscriptView } from '../../core/transcript/session'
import { scrollerOf } from '../../ui/platform/scrollDom'
import { Transcript, type SeenRecord } from '../../ui/session/Transcript'
import { startSampler, worstDrift } from './sampler'

export const frame = () => new Promise<void>((r) => requestAnimationFrame(() => r()))
export const frames = async (n: number) => {
  for (let i = 0; i < n; i++) await frame()
}

const WORDS = 'the parser now rejects a step of zero and three tests cover it while ranges that run backwards are refused too'.split(' ')

function rand(seed: number): () => number {
  let s = seed >>> 0
  return () => {
    s = (Math.imul(s, 1664525) + 1013904223) >>> 0
    return s / 4294967296
  }
}

/** A paragraph of `words` words. */
export function words(r: () => number, n: number): string {
  const out: string[] = []
  for (let i = 0; i < n; i++) out.push(WORDS[Math.floor(r() * WORDS.length)]!)
  return out.join(' ') + '.'
}

export function makeRows(count: number, seed = 1, prefix = 'm'): MessageRow[] {
  const r = rand(seed)
  const rows: MessageRow[] = []
  for (let i = 0; i < count; i++) {
    const paragraphs = r() < 0.7 ? 1 : 1 + Math.floor(r() * 4)
    const text = Array.from({ length: paragraphs }, () => words(r, 5 + Math.floor(r() * 60))).join('\n\n')
    rows.push({
      kind: 'message',
      key: `${prefix}${i}`,
      entry: `${prefix}${i}`,
      from: i % 2 === 0 ? 'you' : 'agent',
      sender: i % 2 === 0 ? 'You' : null,
      at: '2026-11-30T14:02:00Z',
      model: null,
      tokens: null,
      text,
      streaming: false,
    })
  }
  return rows
}

export type Mounted = {
  source: WritableStore<TranscriptView> & { retry(): void; loadOlder(): void; retryGap(): void }
  /** How often the transcript asked for earlier messages. */
  olderAsked(): number
  setOlder(older: OlderState): void
  /** Puts `rows` before the first row, as a finished load of earlier messages does. */
  prepend(rows: readonly TranscriptRow[]): void
  readonly scroller: HTMLElement
  /** Leaves the page and opens it again, like switching to another session and back. */
  remount(): Promise<void>
  rows(): readonly TranscriptRow[]
  setRows(rows: readonly TranscriptRow[]): void
  /** The reply being written grows by `n` words; starts one when there is none. */
  grow(n: number): void
  /** A finished message arrives at the end. */
  append(text?: string): void
}

export async function mountTranscript(
  rows: readonly TranscriptRow[],
  height = 600,
  older: OlderState = 'start',
  place?: PlaceKeeper,
  seen?: SeenRecord,
  slim = false,
): Promise<Mounted> {
  let asked = 0
  const source = Object.assign(createStore<TranscriptView>({ phase: 'ready', rows, older, gap: 'none', replaced: new Map() }), {
    retry: () => {},
    retryGap: () => {},
    loadOlder: () => void asked++,
  })
  let show: (on: boolean) => void = () => {}
  function Host() {
    const [on, setOn] = useState(true)
    show = setOn
    return (
      <div className={slim ? 'seal is-narrow is-slim' : 'seal'} style={{ height, display: 'flex', flexDirection: 'column' }}>
        {slim ? <div style={{ height: 80, flexShrink: 0 }}>Page head</div> : null}
        {on ? <Transcript transcript={source} agent="seal-coder" place={place} seen={seen} /> : null}
        {slim ? <div style={{ height: 120, flexShrink: 0 }}>Message box</div> : null}
      </div>
    )
  }
  await render(<Host />)
  await frames(2)
  // The newest transcript on the page is this one.
  const find = () => {
    const all = document.querySelectorAll<HTMLElement>('section.transcript')
    const el = all[all.length - 1]
    if (!el) throw new Error('no transcript')
    return scrollerOf(el)
  }
  let scroller = find()
  const r = rand(99)
  let appended = 0
  const current = () => {
    const v = source.get()
    return v.phase === 'ready' ? v.rows : []
  }
  const olderNow = (): OlderState => {
    const v = source.get()
    return v.phase === 'ready' ? v.older : 'start'
  }
  const setRows = (next: readonly TranscriptRow[]) => source.set({ phase: 'ready', rows: next, older: olderNow(), gap: 'none', replaced: new Map() })
  return {
    source,
    get scroller() {
      return scroller
    },
    async remount() {
      show(false)
      await frames(2)
      show(true)
      await frames(3)
      scroller = find()
    },
    olderAsked: () => asked,
    setOlder: (o) => source.set({ phase: 'ready', rows: current(), older: o, gap: 'none', replaced: new Map() }),
    prepend: (more) => source.set({ phase: 'ready', rows: [...more, ...current()], older: 'start', gap: 'none', replaced: new Map() }),
    rows: current,
    setRows,
    grow(n) {
      const all = current()
      const last = all[all.length - 1]
      if (last?.kind === 'message' && last.streaming) setRows([...all.slice(0, -1), { ...last, text: `${last.text} ${words(r, n)}` }])
      else setRows([...all, { kind: 'message', key: `live-${all.length}`, entry: null, from: 'agent', sender: null, at: '', model: null, tokens: null, text: words(r, n), streaming: true }])
    },
    append(text) {
      const all = current()
      appended++
      setRows([...all, { kind: 'message', key: `new-${appended}`, entry: `new-${appended}`, from: 'you', sender: 'You', at: '', model: null, tokens: null, text: text ?? words(r, 20), streaming: false }])
    },
  }
}

export type Density = {
  /** The scroller, re-read after every toggle. */
  readonly scroller: HTMLElement
  rows(): readonly TranscriptRow[]
  /** The view currently shown. */
  mode(): ViewMode
  /** Clicks the real control, as a reader would. */
  toggle(to: ViewMode): Promise<void>
  grow(n: number): void
  append(): void
  /** What is on the page, by key, in order. */
  shownKeys(): string[]
  /** The key of the row at the top of the view, or null. */
  topKey(): string | null
}

/**
 * The real transcript with a real view control, in a page laid out like the
 * session page. Mounting the control (rather than calling `onChange`) is the
 * point: it exercises the capture-before-change ordering that keeps the
 * reader's place, which calling the setter directly would bypass.
 */
export async function mountDensity(
  rows: readonly TranscriptRow[],
  start: ViewMode = 'readable',
  height = 600,
): Promise<Density> {
  const ports = createFakePorts().ports
  const source = Object.assign(
    createStore<TranscriptView>({ phase: 'ready', rows, older: 'start', gap: 'none', replaced: new Map() }),
    { retry: () => {}, retryGap: () => {}, loadOlder: () => {} },
  )
  let mode: ViewMode = start
  let setRows: (r: readonly TranscriptRow[]) => void = () => {}
  // The same seam SessionPage uses: capture before the view changes.
  const captureRef = { current: null as (() => void) | null }
  const r = rand(77)
  function Host() {
    const [m, set] = useState<ViewMode>(start)
    mode = m
    setRows = useState<readonly TranscriptRow[]>(rows)[1]
    return (
      <PortsProvider ports={ports}>
        <div className="seal" style={{ height, display: 'flex', flexDirection: 'column' }}>
          <div className="page-head session-head">
            <h1 className="t-head">Session</h1>
            <ViewControl mode={m} onChange={set} beforeChange={() => captureRef.current?.()} />
          </div>
          <Transcript transcript={source} agent="seal-coder" density={m} captureRef={captureRef} />
        </div>
      </PortsProvider>
    )
  }
  await render(<Host />)
  await frames(3)
  const current = () => {
    const v = source.get()
    return v.phase === 'ready' ? v.rows : []
  }
  const find = () => {
    const all = document.querySelectorAll<HTMLElement>('section.transcript')
    const el = all[all.length - 1]
    if (!el) throw new Error('no transcript')
    return scrollerOf(el)
  }
  return {
    get scroller() {
      return find()
    },
    rows: current,
    mode: () => mode,
    async toggle(to) {
      const button = [...document.querySelectorAll('button')].find((b) => b.textContent === (to === 'readable' ? 'Readable' : 'Everything'))
      if (!button) throw new Error(`no ${to} button`)
      button.click()
      await frames(4)
    },
    grow(n) {
      const all = current()
      const last = all[all.length - 1]
      if (last?.kind === 'message' && last.streaming) setRows([...all.slice(0, -1), { ...last, text: `${last.text} ${words(r, n)}` }])
      else setRows([...all, { kind: 'message', key: `live-${all.length}`, entry: null, from: 'agent', sender: null, at: '', model: null, tokens: null, text: words(r, n), streaming: true }])
    },
    append() {
      const all = current()
      setRows([...all, { kind: 'message', key: `new-${all.length}`, entry: `new-${all.length}`, from: 'you', sender: 'You', at: '', model: null, tokens: null, text: words(r, 20), streaming: false }])
    },
    shownKeys() {
      const el = find()
      return [...el.querySelectorAll<HTMLElement>('[data-scroll-key]')].map((n) => n.dataset.scrollKey ?? '')
    },
    topKey() {
      const el = find()
      const box = el.getBoundingClientRect()
      for (let dy = 0; dy < box.height; dy += 6) {
        const hit = document.elementFromPoint(box.left + 40, box.top + dy)
        const key = hit?.closest<HTMLElement>('[data-scroll-key]')?.dataset.scrollKey
        if (key) return key
      }
      return null
    },
  }
}

/** Scrolls to `fraction` of the way down, as the reader would, and waits until things are quiet. */
export async function readAt(m: Mounted, fraction: number): Promise<void> {
  m.scroller.scrollTop = (m.scroller.scrollHeight - m.scroller.clientHeight) * fraction
  await frames(3)
}

/** Scrolls up as the reader would until the first row is on the page and in view. */
export async function toTop(m: Mounted): Promise<void> {
  const first = m.rows()[0]?.key
  for (let i = 0; i < 50; i++) {
    m.scroller.scrollTop = 0
    await frames(2)
    if (m.scroller.scrollTop === 0 && m.scroller.querySelector(`[data-scroll-key="${first}"]`)) break
  }
  await frames(2)
}

/** The key of the row at a height inside the view (0 top, 1 bottom). */
export function keyAt(m: Mounted, fraction = 0.5): string {
  const r = m.scroller.getBoundingClientRect()
  // The point may fall in the space between two rows; look a little lower.
  for (let dy = 0; dy < 120; dy += 8) {
    const hit = document.elementFromPoint(r.left + 40, r.top + r.height * fraction + dy)
    const key = hit?.closest<HTMLElement>('[data-scroll-key]')?.dataset.scrollKey
    if (key) return key
  }
  throw new Error('nothing under the point')
}

export function topOf(m: Mounted, key: string): number {
  const el = m.scroller.querySelector(`[data-scroll-key="${key}"]`)
  if (!el) return Number.POSITIVE_INFINITY
  return el.getBoundingClientRect().top - m.scroller.getBoundingClientRect().top
}

/** The worst on-screen move of the row `key` in any drawn frame while `act` runs. */
export async function driftOf(m: Mounted, key: string, act: () => unknown): Promise<number> {
  const from = topOf(m, key)
  const sampler = startSampler(() => topOf(m, key))
  await sampler.frames(1)
  await act()
  await sampler.frames(4)
  return worstDrift(sampler.stop(), from)
}

export const gapToEnd = (m: Mounted) => m.scroller.scrollHeight - m.scroller.clientHeight - m.scroller.scrollTop

/** The largest distance from the end of the content to the bottom of the view, in any drawn frame while `act` runs. */
export async function worstGapToEnd(m: Mounted, act: () => unknown): Promise<number> {
  const sampler = startSampler(() => gapToEnd(m))
  await sampler.frames(1)
  await act()
  await sampler.frames(4)
  return worstDrift(sampler.stop(), 0)
}
