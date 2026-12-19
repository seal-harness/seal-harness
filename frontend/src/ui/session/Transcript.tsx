import { Fragment, useEffect, useId, useImperativeHandle, useLayoutEffect, useMemo, useRef, useState, type KeyboardEvent, type ReactNode, type Ref } from 'react'
import { flushSync } from 'react-dom'
import type { Route } from '../../core/routes'
import { createScrollController, type ScrollMode } from '../../core/scroll/controller'
import type { PlaceKeeper, ReadingPlace } from '../../core/scroll/position'
import type { TranscriptRow as Row } from '../../core/transcript/messages'
import { anchorFromHash, anchorTarget, entryJson, permalink } from '../../core/transcript/audit'
import { READING_KEYS_HELP, readingKey, stepRow } from '../../core/transcript/keys'
import { countNew, firstNew, markSeen, type SeenMark } from '../../core/transcript/newBelow'
import type { GapState } from '../../core/stream/reduce'
import { drawKey, type TranscriptStore } from '../../core/transcript/session'
import { MOST, type Detail } from '../../core/transcript/detail'
import { liveOverrides, type FoldBundle } from '../../core/transcript/overrides'
import { renderRows, thinkingId, inputId, resultId, turnItemId } from '../../core/transcript/render'
import { groupTurns } from '../../core/transcript/turns'
import type { MessageOrigin } from '../../core/transcript/origin'
import { around, endRange, fix, indexAt, nextRange, place, spanOf, WHOLE, type RowRange } from '../../core/transcript/window'
import { useStore } from '../bind/core'
import { jumpIsSmooth, keepScroll, measureEdges, pinnedKeys, rowAtTop, rowHeights, rowTop, scrollerOf, scrollEvents, viewInContent, type ScrollKeeper } from '../platform/scrollDom'
import { useSlim } from '../shell/useNarrow'
import { EdgeLine, StartOfSession } from './EdgeLine'
import { JumpToLatest } from './JumpToLatest'
import { DecisionRow } from './DecisionRow'
import { failedMessage } from '../../core/drafts/sendAgain'
import { FailureRow, type Continue, type SendAgain } from './FailureRow'
import { MessageRow } from './MessageRow'
import { PreambleRow } from './PreambleRow'
import { RawJsonDialog } from './RawJsonDialog'
import { AuditContext, ForkContext, type Audit } from './RowTools'
import { StepsRow } from './StepsRow'
import { TurnWorkRow } from './TurnWorkRow'
import { copyText } from '../platform/clipboard'
import { useRenderTiming } from '../perf/useRenderTiming'

const SPIN = { width: 12, height: 12 }
const EMPTY = { justifyContent: 'flex-start', padding: 0 }
// The rows keep the transcript's own spacing inside the measured content box.
const GAP = 20
const ROWS = { display: 'flex', flexDirection: 'column', gap: GAP } as const
// A row's height before it was ever on the page.
const GUESS = 120
const NO_ROWS: readonly Row[] = []
const NO_REPLACED: ReadonlyMap<string, string> = new Map()
// A link to a steps row as a whole names none of its steps.
const NO_STEP = ''
// Read by assistive technology only.
const UNSEEN = { position: 'absolute', width: 1, height: 1, overflow: 'hidden', clip: 'rect(0 0 0 0)', whiteSpace: 'nowrap' } as const

/** What a link names: from the rendered rows if the position shows it, else from the pre-fold turns. */
function foldedTargetOf(
  anchor: string | null,
  rows: readonly Row[],
  turns: ReturnType<typeof groupTurns>,
): { key: string; step: string | null } | null {
  if (anchor === null) return null
  const shown = anchorTarget(rows, anchor)
  if (shown) return shown
  // At the first position the row is behind a fold, so `anchorTarget` finds nothing: resolve it
  // against the turns as recorded, and reveal exactly the item the link names.
  for (const turn of turns) {
    for (const r of turn.rows) {
      if (r.key === anchor) return { key: r.key, step: null }
      if (r.kind === 'steps') {
        const step = r.steps.find((x) => x.anchor === anchor)
        if (step) return { key: r.key, step: step.key }
      }
    }
  }
  return null
}

const isTyping = (t: EventTarget | null) =>
  t instanceof HTMLElement && (t.isContentEditable || t.tagName === 'INPUT' || t.tagName === 'TEXTAREA' || t.tagName === 'SELECT')

const Cross = () => (
  <svg width="12" height="12" viewBox="0 0 16 16" fill="none" stroke="currentColor" strokeWidth="2.4" strokeLinecap="round" strokeLinejoin="round" aria-hidden="true">
    <path d="M4 4 L12 12 M12 4 L4 12" />
  </svg>
)

const Up = () => (
  <svg width="12" height="12" viewBox="0 0 16 16" fill="none" stroke="currentColor" strokeWidth="2" strokeLinecap="round" strokeLinejoin="round" aria-hidden="true" style={{ flexShrink: 0 }}>
    <path d="M3 10 L8 5 L13 10" />
  </svg>
)

const Warn = () => (
  <svg width="12" height="12" viewBox="0 0 16 16" fill="currentColor" aria-hidden="true" style={{ flexShrink: 0 }}>
    <path d="M8 1.5 L15 14 H1 Z" />
  </svg>
)

/** The line above the transcript while updates the stream missed are loading, or failed to load. */
function GapLine({ gap, onRetry }: { gap: Exclude<GapState, 'none'>; onRetry: () => void }) {
  if (gap === 'loading') {
    return (
      <div className="topline" role="status">
        <span className="spin" aria-hidden="true" style={SPIN} />
        <span>Some updates were missed. Loading them…</span>
      </div>
    )
  }
  return (
    <div className="topline" role="status">
      <span className="warn" role="img" aria-label="Attention" style={{ display: 'flex' }}><Warn /></span>
      <span>Some updates are missing, so this session may be out of date. Your draft and reading position are kept.</span>
      <span className="push" />
      <button type="button" className="btn btn-xs" aria-label="Try loading the missed updates again" onClick={onRetry}>Try again</button>
    </div>
  )
}

function Failed({ message, onRetry }: { message: string; onRetry: () => void }) {
  return (
    <div className="fail msg" role="alert">
      <div className="fail-head">
        <span className="mark mark-bad" role="img" aria-label="Failed"><Cross /></span>
        <span className="t-head">Could not load messages</span>
      </div>
      <div className="fail-body">
        <div>{message}</div>
        <div className="muted">Loading again changes nothing.</div>
      </div>
      <div className="fail-actions">
        <button type="button" className="btn btn-sm btn-primary" onClick={onRetry}>Try again</button>
      </div>
    </div>
  )
}

/**
 * The session's messages in one scrolling box. While the reader is at the
 * end it follows a growing reply; once they scroll away, nothing that
 * arrives moves what they are reading. Only the rows near the view are on
 * the page; the rest come back as the reader scrolls to them. With `place`
 * the reading place is remembered and the page opens where it was left.
 * With `seen`, a line marks the first message newer than the last time this
 * browser showed the session at the end.
 */
function NewSince() {
  return (
    <div className="row-12" role="separator" aria-label="New since you last looked">
      <span className="divider grow" />
      <span className="t-meta">New since you last looked</span>
      <span className="divider grow" />
    </div>
  )
}

/**
 * The transcript's fold ceremony, so a change that adds or removes rows can settle the
 * page BEFORE it is committed. Every such change goes through `beforeFold` — the level
 * value (whoever changed it, including another tab), a turn's own control, a link's
 * reveal, and a turn starting or finishing — never only the control that caused it.
 *
 * The order is fixed and must not be reordered:
 *
 *   beforeFold [ remember() → prepare() → renderRows → re-anchor range → clear heights+guess ]
 *     → commit the bundle
 *     → layout effect [ remember(), goToGoal(), goToPlace(), apply() ]
 *     → redraw
 *
 * Never `flushSync` before `prepare()`.
 */
export type TranscriptHandle = {
  /** Settles the page for `next`, then commits it. Called synchronously, outside React's render. */
  beforeFold(next: FoldInput): void
}

/** Everything a fold is asked for; `Transcript` completes it into a `FoldBundle`. */
export type FoldInput = {
  level: number
  /** A person's choices, already tagged with the level they were made at. */
  overrides: FoldBundle['overrides']
  /** The row and step a link leads to, if any. */
  anchor: FoldBundle['anchor']
  /** A turn is being written. */
  running: boolean
}

export type SeenRecord = {
  /** The newest entry shown at the end when the session was last open here. */
  before: string | null
  /** The session is being shown at the end, up to this entry. */
  mark(entryId: string): void
}

export function Transcript({
  transcript,
  agent,
  place: placeKeeper,
  seen: seenRecord,
  sendAgain = null,
  cont = null,
  onFork,
  empty,
  detail,
  handle,
  origin,
}: {
  transcript: TranscriptStore
  agent: string
  /**
   * Resolves the session that sent a message from another session. The lists
   * arrive on their own schedule and a name can change at any time, so this is
   * called while rendering, never baked into a row.
   */
  origin?: (id: string) => MessageOrigin | undefined
  place?: PlaceKeeper
  seen?: SeenRecord
  /** Lets a failed turn's card put its message back in the box. */
  sendAgain?: SendAgain | null
  /** Lets a failed turn's card send "continue"; null when nothing can be sent now. */
  cont?: Continue | null
  /** The fork draft's page, offered as a link at each message, step and answer a fork can start at. */
  onFork?: (at: number) => Route
  /** Shown instead of "No messages yet." while there are none, e.g. the session's setup. */
  empty?: ReactNode
  /** How much detail to show. Defaults to the last position, which is what the tests mount. */
  detail?: Detail
  /** Set so a fold can run its ceremony on the page as it is, before the change is committed. */
  handle?: Ref<TranscriptHandle>
}) {
  const sectionRef = useRef<HTMLElement>(null)
  // What scrolls the transcript: the transcript itself, or the page in a slim window.
  const boxRef = useRef<HTMLElement | null>(null)
  const slim = useSlim()
  const contentRef = useRef<HTMLDivElement>(null)
  const keeper = useRef<ScrollKeeper | null>(null)
  const [controller] = useState(() => createScrollController())
  const [mode, setMode] = useState<ScrollMode>(controller.mode())
  // What was on the page when the reader last left the end.
  const seen = useRef<SeenMark | null>(null)
  const shownRows = useRef<readonly Row[]>(NO_ROWS)
  const range = useRef<RowRange>(WHOLE)
  // What is open, committed. The render consumes THIS and nothing else, so the range
  // re-anchored before a change and the rows drawn after it cannot disagree.
  const transcriptId = useRef<string>('session')
  const [bundle, setBundle] = useState<FoldBundle>(() => ({
    level: detail?.get().level ?? MOST, overrides: null, pinned: [], anchor: null, running: false, replaced: NO_REPLACED, version: 0,
  }))
  // The place to go back to once its row is loaded; null when there is none or it was reached.
  const [initialPlace] = useState(() => placeKeeper?.load() ?? null)
  const pending = useRef<ReadingPlace | null>(initialPlace?.at === 'row' ? initialPlace : null)
  // Where a remembered place that could only partly be shown left the view.
  const placedAt = useRef<number | null>(null)
  // The row a link in the address leads to; it wins over the remembered place.
  const [anchor, setAnchor] = useState(() => anchorFromHash(window.location.hash))
  // Where to go once the rows are there: the row a link leads to, or the start of the session.
  const goal = useRef<{ to: 'anchor' | 'start'; asked: boolean; focus: boolean } | null>(anchor ? { to: 'anchor', asked: false, focus: false } : null)
  if (anchor) pending.current = null
  const [raw, setRaw] = useState<{ title: string; text: string } | null>(null)
  const [, redraw] = useState(0)
  // The height of every row that was on the page, so the space left for
  // rows that are not is the space they take, and the scrollbar stands for
  // the whole session; rows never on the page are given the first rows' average.
  const heights = useRef(new Map<string, number>())
  const guess = useRef<number | null>(null)
  const remember = () => {
    const content = contentRef.current
    if (!content) return
    const now = rowHeights(content)
    for (const [k, h] of now) heights.current.set(k, h)
    if (guess.current === null && now.size > 0) guess.current = spanOf([...now.values()], 0) / now.size
  }
  const heightOf = (key: string) => heights.current.get(key) ?? guess.current ?? GUESS
  /** Changes the rows on the page, keeping the reader's place. */
  const showRange = (next: RowRange) => {
    remember()
    keeper.current?.prepare()
    range.current = next
    flushSync(() => redraw((n) => n + 1))
  }

  // The ceremony's inputs are read from the page as it is NOW, so they must be current even
  // when a fold is called from outside React's render (a store subscription, a click).
  const latest = useRef({ turns: [] as ReturnType<typeof groupTurns>, bundle, replaced: NO_REPLACED, running: false, rows: NO_ROWS })

  /**
   * The one pre-commit ceremony. Every change that adds or removes rows calls this BEFORE
   * the change is committed, and it runs in this order, which must not be reordered:
   *
   *   1. remember()      measure the heights about to change
   *   2. prepare()       record the pre-change scrollTop and anchor
   *   3. renderRows()    compute the new rows ONCE, from the same inputs the render will use
   *   4. re-anchor       against the NEW key set, both endpoints
   *   5. clear          heights AND guess, so off-page stand-ins use the new level's heights
   *   6. commit         the bundle, with a bumped version
   *
   * Never `flushSync` before `prepare()`.
   *
   * `turns` and `replaced` are the NEW view's for a fold triggered by the
   * transcript store (a turn starting or ending); for every other caller they
   * are the committed page's.
   */
  const foldTo = (input: FoldInput, turns: ReturnType<typeof groupTurns>, replaced: ReadonlyMap<string, string>) => {
    const now = latest.current
    // 1-2. Settle the page as it is, before anything about to change is measured.
    remember()
    keeper.current?.prepare()
    // 3. The new rows, computed once from the same inputs the render will consume.
    const next: FoldBundle = {
      level: input.level,
      overrides: input.overrides,
      // The pinned set is sampled from the DOM the reader is using, before the change.
      pinned: [...pinnedKeys(contentRef.current ?? sectionRef.current ?? document.body)],
      anchor: input.anchor,
      running: input.running,
      replaced,
      version: now.bundle.version + 1,
    }
    const nextRows = renderRows(turns, next, transcriptId.current)
    // 4. Re-anchor against the NEW key set, in terms of KEYS and never of old indices: a fold
    // both adds and removes rows, so an index into the old list names a different row in the
    // new one. Both endpoints are checked, because `place()` maps a dead `first` to
    // `total - INITIAL` and a dead `last` to `total`, which would silently widen the range to
    // the session's tail.
    const nextKeys = nextRows.map((r) => r.row.key)
    if (nextKeys.length === 0) {
      range.current = WHOLE
    } else {
      const oldKeys = now.rows.map((r) => r.key)
      /** Where a key sits in the new list, or the nearest surviving key on that side. */
      const nearest = (key: string | null, side: 'first' | 'last'): string | null => {
        if (key === null) return null
        if (nextKeys.includes(key)) return key
        const at = oldKeys.indexOf(key)
        if (at < 0) return null
        if (side === 'first') {
          // Walk forward through the old list for the first key that survived.
          for (let i = at; i < oldKeys.length; i++) if (nextKeys.includes(oldKeys[i]!)) return oldKeys[i]!
          return nextKeys[0] ?? null
        }
        // Walk back through the old list for the last key that survived.
        for (let i = at; i >= 0; i--) if (nextKeys.includes(oldKeys[i]!)) return oldKeys[i]!
        return nextKeys[nextKeys.length - 1] ?? null
      }
      const first = range.current.first === null ? null : (nearest(range.current.first, 'first') ?? nextKeys[0] ?? null)
      const last = range.current.last === null ? null : (nearest(range.current.last, 'last') ?? null)
      const fixed = { first, last }
      // `fix` keeps both endpoints live in the new list, and never widens to the tail.
      range.current = fix(nextKeys, fixed)
    }
    // 5. Heights AND the average are stale at the new level; both are cleared, or off-page
    // rows get stand-ins 3-6x too tall and the scrollbar lies.
    heights.current.clear()
    guess.current = null
    // 6. Commit. `flushSync` HERE, after prepare() — never before it — so the layout effect
    // settles and re-measures before the browser draws. Committing without it leaves the
    // correction a frame late, which the reader sees as the row they were on jumping.
    flushSync(() => setBundle(next))
    // The stand-ins were drawn at the guess; one redraw re-measures them at the new level's
    // heights, so the scrollbar keeps standing for the whole session.
    remember()
    redraw((n) => n + 1)
  }
  const beforeFold = (input: FoldInput) => foldTo(input, latest.current.turns, latest.current.replaced)
  useImperativeHandle(handle, () => ({ beforeFold }), [])


  // The level, wherever it came from: the control, this page's subscription, another tab, or a
  // test driving the store. Keyed on the VALUE, so the ceremony cannot be skipped because the
  // change did not come from the control.
  useEffect(() => {
    if (!detail) return
    let was = detail.get().level
    return detail.subscribe(() => {
      const now = detail.get().level
      if (now === was) return
      was = now
      beforeFold({ level: now, overrides: revealFor(now, target), anchor: target, running: runningNow })
    })
  })

  /**
   * The minimal chain that shows what a link names, as a person's choices at `level`.
   *
   * It goes in as overrides, never as a forced-open input: rev 2 passed the anchor to the
   * resolver directly and nothing released it, so the row stayed welded open after a later
   * move to the first position. As overrides they retire with the map.
   */
  const revealFor = (level: number, target: { key: string; step: string | null } | null): FoldBundle['overrides'] => {
    if (target === null) return bundle.overrides
    const map = new Map(liveOverrides(bundle.overrides, level))
    const turn = turns.find((t) => t.rows.some((r) => r.key === target.key))
    if (turn) map.set(turnItemId(turn.id), true)
    if (target.step !== null) {
      map.set(inputId(target.step), true)
      map.set(resultId(target.step), true)
    }
    return { level, map, version: bundle.version + 1 }
  }

  /**
   * A person's own choice about one item — a turn's control, a thinking block, a step's input
   * or result. It overrides the level for that item alone, and never moves the level.
   *
   * The map is tagged with the level it is made at, so a map left over from another position
   * reveals nothing. Opening an item adds rows, so this goes through the ceremony.
   */
  const choose = (id: string, open: boolean) => {
    const at = bundle.level
    const map = new Map(liveOverrides(bundle.overrides, at))
    map.set(id, open)
    beforeFold({ level: at, overrides: { level: at, map, version: bundle.version + 1 }, anchor: bundle.anchor, running: runningNow })
  }

  useLayoutEffect(() => {
    const section = sectionRef.current
    const content = contentRef.current
    if (!section || !content) return
    const scroller = scrollerOf(section)
    boxRef.current = scroller
    let last = controller.mode()
    const k = keepScroll(scroller, content, controller, () => {
      const now = controller.mode()
      if (now === last) return
      last = now
      seen.current = now === 'reading' ? markSeen(shownRows.current) : null
      // The reader scrolled before the remembered place could be shown: theirs wins.
      pending.current = null
      setMode(now)
    })
    keeper.current = k
    // Subscribed before the page's own subscription, so the place is taken
    // from the page as it was, just before the new rows are drawn. A turn
    // starting or finishing changes the fold shape at the first position, so it
    // goes through the same ceremony as a level change — with the new view's
    // rows, since the store has already published them.
    const off = transcript.subscribe(() => {
      const view = transcript.get()
      if (view.phase === 'ready') {
        const running = view.rows.some((r) => r.streaming)
        if (running !== latest.current.running && latest.current.bundle.level === 1) {
          const bundleNow = latest.current.bundle
          foldTo(
            { level: bundleNow.level, overrides: bundleNow.overrides, anchor: bundleNow.anchor, running },
            groupTurns(view.rows),
            view.replaced,
          )
          return
        }
      }
      k.prepare()
    })
    return () => {
      savePlace()
      off()
      k.detach()
      keeper.current = null
      boxRef.current = null
    }
  }, [controller, transcript, slim])

  // Keep vertical wheel scrolling on the transcript: a wheel over a tool
  // result or preamble box that scrolls on its own would scroll that box
  // instead, leaving the transcript apparently stuck on the same rows.
  useEffect(() => {
    const section = sectionRef.current
    if (!section) return
    const onWheel = (e: WheelEvent) => {
      const scroller = boxRef.current
      const target = e.target
      if (!scroller || e.defaultPrevented || e.ctrlKey || e.deltaY === 0 || !(target instanceof Element)) return
      if (Math.abs(e.deltaX) > Math.abs(e.deltaY)) return
      let inner: HTMLElement | null = null
      for (let el: Element | null = target; el && el !== section && el !== scroller; el = el.parentElement) {
        if (el instanceof HTMLElement) {
          const flow = getComputedStyle(el).overflowY
          if ((flow === 'auto' || flow === 'scroll') && el.scrollHeight > el.clientHeight + 1) {
            inner = el
            break
          }
        }
      }
      if (inner === null) return
      e.preventDefault()
      const step = e.deltaMode === 1 ? 16 : e.deltaMode === 2 ? scroller.clientHeight : 1
      scroller.scrollTop += e.deltaY * step
    }
    section.addEventListener('wheel', onWheel, { passive: false })
    return () => section.removeEventListener('wheel', onWheel)
  }, [slim])

  useEffect(() => {
    const onHash = () => {
      const next = anchorFromHash(window.location.hash)
      setAnchor(next)
      goal.current = next ? { to: 'anchor', asked: false, focus: false } : null
    }
    window.addEventListener('hashchange', onHash)
    return () => window.removeEventListener('hashchange', onHash)
  }, [])

  const audit = useMemo<Audit>(() => ({
    async copyLink(to) {
      const url = permalink(window.location.href, to)
      const ok = await copyText(url)
      // The row copied is the one the address leads to now; it is in view already.
      window.history.replaceState(window.history.state, '', url)
      setAnchor(to)
      return ok
    },
    showRaw(id, title) {
      const e = transcript.entry?.(id)
      if (e) setRaw({ title, text: entryJson(e) })
    },
  }), [transcript, setAnchor, setRaw])

  const view = useStore(transcript)
  // The page's rows as recorded; the position's shape is derived from them below.
  const recorded = view.phase === 'ready' ? view.rows : NO_ROWS
  const replacedNow = view.phase === 'ready' ? view.replaced : NO_REPLACED
  // A turn is being written exactly when the live row is present: it is the only row with
  // `streaming: true`, appended when a response starts and replaced when it finishes.
  const runningNow = recorded.some((r) => r.streaming)
  const turns = groupTurns(recorded)
  const shown = renderRows(turns, { ...bundle, replaced: replacedNow, running: runningNow }, transcriptId.current)
  // What the page draws: the position's rows, not every recorded row.
  const rows = useMemo(() => shown.map((r) => r.row), [shown])
  const shapeOf = useMemo(() => new Map(shown.map((r) => [r.row.key, r])), [shown])
  // Kept current for the ceremony, which may be called from outside React's render (a store
  // subscription, a click). Updated in an effect rather than during render: writing a ref while
  // rendering is impure, and the React Compiler is right to refuse to preserve memoization
  // across it. Effects run before any of the callers above can fire.
  useLayoutEffect(() => {
    latest.current = { turns, bundle, replaced: replacedNow, running: runningNow, rows }
  })
  shownRows.current = rows
  const older = view.phase === 'ready' ? view.older : 'start'
  const gap = view.phase === 'ready' ? view.gap : 'none'
  const replaced = replacedNow
  const [nearTop, setNearTop] = useState(false)
  const keys = useMemo(() => rows.map((r) => r.key), [rows])
  const { start, end } = place(keys, range.current)
  range.current = fix(keys, range.current)
  // What the address names, resolved against the RENDERED rows when the position shows it and
  // against the pre-fold turns when it is inside folded content. `anchorTarget` searches the
  // rendered list only, so at the first position it would find nothing. One plain derivation,
  // not two memos: React Compiler could not prove the pair stayed memoized.
  const target = foldedTargetOf(anchor, rows, turns)
  // A link that names a row or step inside folded content: `anchorTarget` searches the RENDERED
  // rows, so at the first position it finds nothing and `goToGoal` would silently do nothing.
  // Resolve it against the pre-fold turns instead, and reveal exactly that item.

  // Remembered so the reveal is not re-applied on every render, which would re-tag the map and
  // lose a choice the reader made after following the link.
  const revealed = useRef<string | null>(null)
  // The reveal: only when the address names something, and only once the rows that hold it are
  // loaded — an anchored step's entry arrives after the first paint, so this retries as `turns`
  // grows rather than giving up on the first attempt.
  useEffect(() => {
    if (target === null) return
    const mark = `${anchor}|${target.key}|${target.step ?? ''}`
    if (revealed.current === mark) return
    // Already shown: nothing to reveal, and nothing is forced open.
    if (rows.some((r) => r.key === target.key)) {
      revealed.current = mark
      return
    }
    revealed.current = mark
    // In a frame, not synchronously in the effect: the fold commits state, and doing that
    // during an effect's body triggers cascading renders. This is the same shape the edge
    // measurement above uses for its own state update.
    const raf = requestAnimationFrame(() => {
      beforeFold({ level: bundle.level, overrides: revealFor(bundle.level, target), anchor: target, running: runningNow })
    })
    return () => cancelAnimationFrame(raf)
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [target])


  // At most one look at the edges per drawn frame, after the frame's changes.
  useEffect(() => {
    const scroller = boxRef.current
    if (!scroller) return
    let raf = 0
    const look = () => {
      raf = 0
      const content = contentRef.current
      if (!content) return
      remember()
      const view = viewInContent(scroller, content)
      // Past every row on the page: put the rows the reader went to there.
      const next = view.missed
        ? around(keys, indexAt(keys.map(heightOf), GAP, view.top), pinnedKeys(content))
        : nextRange(keys, range.current, measureEdges(scroller, content), pinnedKeys(content))
      if (next) showRange(next)
      const near = measureEdges(scroller, content).above < scroller.clientHeight && place(keys, range.current).start === 0
      setNearTop(near)
      if (near && older === 'more') transcript.loadOlder()
      const fresh = seen.current && firstNew(shownRows.current, seen.current)
      const freshTop = fresh ? rowTop(scroller, content, fresh) : null
      if (freshTop !== null && freshTop < scroller.scrollTop + scroller.clientHeight) {
        seen.current = markSeen(shownRows.current)
        redraw((n) => n + 1)
      }
      savePlace()
      if (seenRecord && controller.mode() === 'following') {
        const newest = [...shownRows.current].reverse().find((r) => r.entry !== null)
        if (newest?.entry) seenRecord.mark(newest.entry)
      }
    }
    const onScroll = () => {
      if (raf === 0) raf = requestAnimationFrame(look)
    }
    const events = scrollEvents(scroller)
    events.addEventListener('scroll', onScroll, { passive: true })
    raf = requestAnimationFrame(look)
    return () => {
      events.removeEventListener('scroll', onScroll)
      cancelAnimationFrame(raf)
    }
  }, [transcript, older, keys, slim])

  /** Remembers where the reader is, unless a remembered place is still to be shown. */
  const savePlace = () => {
    const scroller = boxRef.current
    const content = contentRef.current
    if (!placeKeeper || pending.current || !scroller || !content || shownRows.current.length === 0) return
    if (controller.mode() === 'following') return placeKeeper.save({ at: 'end' })
    const top = rowAtTop(scroller, content)
    if (top) placeKeeper.save({ at: 'row', ...top })
  }

  /** Shows the remembered place once its row is on the page, loading earlier messages when it is older. */
  const goToPlace = () => {
    const want = pending.current
    const content = contentRef.current
    if (!want || want.at !== 'row' || !content || rows.length === 0) return
    const at = keys.indexOf(want.key)
    if (at < 0) {
      if (older === 'more') transcript.loadOlder()
      else if (older === 'start') pending.current = null
      return
    }
    const scroller = boxRef.current
    const top = scroller && rowTop(scroller, content, want.key)
    if (top === null || top === undefined) {
      range.current = around(keys, at)
      redraw((n) => n + 1)
      return
    }
    // Moved since the place was partly shown: the reader's scroll wins.
    if (placedAt.current !== null && scroller && Math.abs(scroller.scrollTop - placedAt.current) > 1) {
      pending.current = null
      placedAt.current = null
      return
    }
    const target = top + want.offset
    const reachable = scroller ? target <= scroller.scrollHeight - scroller.clientHeight + 0.5 : true
    pending.current = null
    keeper.current?.placeAt(target, true)
    // Not enough below yet (the reply is still coming back): go on once there is.
    if (!reachable && scroller) {
      pending.current = want
      placedAt.current = scroller.scrollTop
    } else placedAt.current = null
  }

  /** Puts the row on the page around `key` when it isn't; true when it is there. */
  const reveal = (key: string): boolean => {
    const scroller = boxRef.current
    const content = contentRef.current
    if (!scroller || !content) return false
    if (rowTop(scroller, content, key) !== null) return true
    const at = keys.indexOf(key)
    range.current = around(keys, at)
    redraw((n) => n + 1)
    return false
  }

  /**
   * Goes to the row a link leads to, or to the start of the session, once
   * it is loaded: earlier messages are loaded first when it is older.
   */
  const goToGoal = () => {
    const want = goal.current
    if (!want || rows.length === 0) return
    const key = want.to === 'start' ? (older === 'start' ? keys[0] : undefined) : target?.key
    if (key === undefined) {
      // Asked already: wait for the earlier messages, unless loading them failed.
      if (older === 'start' || (older === 'failed' && want.asked)) goal.current = null
      else if (older !== 'loading' && !want.asked) {
        want.asked = true
        transcript.loadOlder()
      }
      return
    }
    if (!reveal(key)) return
    const scroller = boxRef.current
    const content = contentRef.current
    const top = scroller && content ? rowTop(scroller, content, key) : null
    if (top === null) return
    goal.current = null
    pending.current = null
    keeper.current?.placeAt(want.to === 'start' ? 0 : Math.max(0, top - 16), true)
    if (want.focus) {
      setCurrent(key)
      content?.querySelector<HTMLElement>(`[data-scroll-key="${CSS.escape(key)}"]`)?.focus({ preventScroll: true })
    }
  }

  /** Takes the reader to the very start of the session, loading what is not loaded yet. */
  const toStart = (focus: boolean) => {
    goal.current = { to: 'start', asked: false, focus }
    redraw((n) => n + 1)
  }

  /** Takes the reader to the first message that arrived while they read. */
  const toFirstNew = () => {
    const key = seen.current && firstNew(rows, seen.current)
    const content = contentRef.current
    if (!key || !content) return
    const scroller = boxRef.current
    if (scroller && rowTop(scroller, content, key) === null) {
      const at = keys.indexOf(key)
      showRange(around(keys, at))
    }
    keeper.current?.toRow(key, jumpIsSmooth())
  }

  // The message that is the transcript's tab stop.
  const [current, setCurrent] = useState<string | null>(null)
  const tabStop = current !== null && keys.includes(current) ? current : (keys[keys.length - 1] ?? null)
  const helpId = useId()
  // The first row newer than what was seen before; fixed while the page is open.
  const [seenBefore] = useState(() => seenRecord?.before ?? null)
  const newSince = useMemo(() => {
    if (seenBefore === null) return null
    let at = -1
    rows.forEach((r, i) => {
      if (r.entry === seenBefore) at = i
    })
    return at >= 0 ? (rows[at + 1]?.key ?? null) : null
  }, [rows, seenBefore])

  /** Puts the row on the page when it isn't, then gives it focus. */
  const focusRow = (key: string) => {
    const content = contentRef.current
    if (!content) return
    const scroller = boxRef.current
    if (scroller && rowTop(scroller, content, key) === null) {
      const at = keys.indexOf(key)
      showRange(around(keys, at))
    }
    flushSync(() => setCurrent(key))
    content.querySelector<HTMLElement>(`[data-scroll-key="${CSS.escape(key)}"]`)?.focus()
  }

  const onKeyDown = (e: KeyboardEvent<HTMLElement>) => {
    const action = readingKey(e.key, { ctrl: e.ctrlKey, alt: e.altKey, meta: e.metaKey }, isTyping(e.target))
    const scroller = boxRef.current
    if (!action || !scroller) return
    const onRow = (e.target as HTMLElement).closest<HTMLElement>('[data-scroll-key]')?.dataset.scrollKey ?? null
    const go = (key: string | null | undefined) => key && focusRow(key)
    switch (action) {
      case 'next':
      case 'previous':
        go(stepRow(keys, onRow ?? tabStop, action === 'next' ? 1 : -1))
        break
      case 'first':
        toStart(true)
        break
      case 'last':
        keeper.current?.jumpToEnd()
        go(keys[keys.length - 1])
        break
      case 'pageUp':
      case 'pageDown':
        scroller.scrollTop += (action === 'pageDown' ? 1 : -1) * scroller.clientHeight * 0.9
        break
      case 'question': {
        const card = document.querySelector('.dock .ask')
        const target = card?.querySelector<HTMLElement>('button, textarea, input, [tabindex]')
        if (!target) return
        target.focus()
        break
      }
      case 'mine':
        // The operator's own last message. A message another session sent
        // (from: 'session') is deliberately not "mine".
        go([...rows].reverse().find((r) => r.kind === 'message' && r.from === 'you')?.key)
        break
    }
    e.preventDefault()
  }

  const onFocus = (e: { target: EventTarget }) => {
    const key = (e.target as HTMLElement).closest<HTMLElement>('[data-scroll-key]')?.dataset.scrollKey
    if (key && key !== current) setCurrent(key)
  }

  const jump = () => {
    if (range.current.last !== null) showRange(endRange(keys, range.current))
    keeper.current?.jumpToEnd(jumpIsSmooth())
  }

  // Every change to the rows is settled before the browser draws it.
  useLayoutEffect(() => {
    remember()
    goToGoal()
    goToPlace()
    keeper.current?.apply()
  })
  useRenderTiming('transcript', rows.length)

  return (
    <>
      {gap === 'none' ? (
        <EdgeLine older={older} onRetry={transcript.loadOlder} />
      ) : (
        <GapLine gap={gap} onRetry={transcript.retryGap} />
      )}
      <div className="tarea">
        <section
          ref={sectionRef}
          className="transcript"
          aria-label="Messages"
          aria-describedby={helpId}
          aria-busy={view.phase === 'loading' || undefined}
          onKeyDown={onKeyDown}
          onFocus={onFocus}
        >
          <ForkContext.Provider value={onFork ?? null}>
          <AuditContext.Provider value={transcript.entry ? audit : null}>
          <div ref={contentRef} style={ROWS}>
            {view.phase === 'loading' ? (
              <span className="result is-working" role="status">
                <span className="spin" aria-hidden="true" style={SPIN} />
                Loading messages…
              </span>
            ) : view.phase === 'failed' ? (
              <Failed message={view.message} onRetry={transcript.retry} />
            ) : view.rows.length === 0 ? (
              <div className="empty" style={EMPTY}>{empty ?? <span className="muted">No messages yet.</span>}</div>
            ) : (
              <>
              {older === 'start' && start === 0 ? <StartOfSession /> : null}
              {start > 0 ? <div aria-hidden="true" style={{ flexShrink: 0, height: spanOf(keys.slice(0, start).map(heightOf), GAP) }} /> : null}
              {rows.slice(start, end).map((row) => {
                const tab = row.key === tabStop ? 0 : -1
                const targeted = target?.key === row.key
                return (
                  <Fragment key={drawKey(row, replaced)}>
                    {row.key === newSince ? <NewSince /> : null}
                    {row.kind === 'message' && row.failed ? (
                      <FailureRow row={row} message={sendAgain && failedMessage(rows, row.key)} sendAgain={sendAgain} cont={cont} tabIndex={tab} targeted={targeted} />
                    ) : row.kind === 'message' ? (
                      <MessageRow
                        row={row.origin ? { ...row, origin: origin?.(row.origin.id) ?? row.origin } : row}
                        agent={agent}
                        tabIndex={tab}
                        targeted={targeted}
                        detail={bundle.level}
                        header={bundle.level < 3 && shapeOf.get(row.key)?.dayChange !== undefined}
                        thought={shapeOf.get(row.key)?.blocks?.thinking}
                        onToggleThought={(i) => {
                          const open = shapeOf.get(row.key)?.blocks?.thinking?.[i] ?? false
                          choose(thinkingId(row.key, i), !open)
                        }}
                      />
                    ) : row.kind === 'decision' ? (
                      <DecisionRow row={row} tabIndex={tab} targeted={targeted} detail={bundle.level} />
                    ) : row.kind === 'preamble' ? (
                      <PreambleRow
                        row={row}
                        tabIndex={tab}
                        targeted={targeted}
                        detail={bundle.level}
                        open={shapeOf.get(row.key)?.open}
                        onToggle={(next) => choose(`r:${row.key}`, next)}
                      />
                    ) : row.kind === 'steps' ? (
                      <StepsRow
                        row={row}
                        tabIndex={tab}
                        target={targeted ? target.step ?? NO_STEP : null}
                        open={shapeOf.get(row.key)?.open}
                        onToggleOpen={(next) => choose(`r:${row.key}`, next)}
                        inputs={shapeOf.get(row.key)?.steps?.map((s) => s.input)}
                        shown={shapeOf.get(row.key)?.steps?.map((s) => s.result)}
                        onToggleInput={(key, next) => choose(inputId(key), next)}
                        onToggleShown={(key, next) => choose(resultId(key), next)}
                      />
                    ) : row.kind === 'turnwork' ? (
                      <TurnWorkRow
                        row={row}
                        tabIndex={tab}
                        open={shapeOf.get(row.key)?.open ?? false}
                        onToggle={() => choose(turnItemId(row.turnId), !(shapeOf.get(row.key)?.open ?? false))}
                      />
                    ) : null}
                  </Fragment>
                )
              })}
              {end < keys.length ? <div aria-hidden="true" style={{ flexShrink: 0, height: spanOf(keys.slice(end).map(heightOf), GAP) }} /> : null}
              </>
            )}
          </div>
          </AuditContext.Provider>
          </ForkContext.Provider>
        </section>
        <span id={helpId} style={UNSEEN}>{READING_KEYS_HELP}</span>
        {!nearTop && rows.length > 0 ? (
          <div className="tostart">
            <button type="button" className="btn btn-sm" onClick={() => toStart(false)}><Up />Go to start</button>
          </div>
        ) : null}
        {raw ? <RawJsonDialog title={raw.title} text={raw.text} onClose={() => setRaw(null)} /> : null}
        {mode === 'reading' && rows.length > 0 ? (
          <JumpToLatest fresh={seen.current ? countNew(rows, seen.current) : 0} onFresh={toFirstNew} onJump={jump} />
        ) : null}
      </div>
    </>
  )
}
