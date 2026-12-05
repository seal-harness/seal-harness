import { Fragment, useEffect, useId, useLayoutEffect, useMemo, useRef, useState, type KeyboardEvent, type MutableRefObject, type ReactNode } from 'react'
import { flushSync } from 'react-dom'
import type { Route } from '../../core/routes'
import { createScrollController, type ScrollMode } from '../../core/scroll/controller'
import type { PlaceKeeper, ReadingPlace } from '../../core/scroll/position'
import type { TranscriptRow as Row } from '../../core/transcript/messages'
import { anchorFromHash, anchorTarget, entryJson, permalink } from '../../core/transcript/audit'
import { opennessOf, showsThinking, thinkingExpanded, type ViewMode } from '../../core/transcript/openness'
import { readableRows } from '../../core/transcript/readable'
import { placeAfter, revealedRow, withRevealed } from '../../core/transcript/reveal'
import { READING_KEYS_HELP, readingKey, stepRow } from '../../core/transcript/keys'
import { countNew, firstNew, markSeen, type SeenMark } from '../../core/transcript/newBelow'
import type { GapState } from '../../core/stream/reduce'
import { drawKey, type TranscriptStore } from '../../core/transcript/session'
import { around, endRange, fix, indexAt, nextRange, place, spanOf, WHOLE, type RowRange } from '../../core/transcript/window'
import { useStore } from '../bind/core'
import { jumpIsSmooth, keepScroll, measureEdges, pinnedKeys, rowAtTop, rowHeights, rowTop, scrollerOf, scrollEvents, viewInContent, type ScrollKeeper } from '../platform/scrollDom'
import { useSlim } from '../shell/useNarrow'
import { EdgeLine } from './EdgeLine'
import { JumpToLatest } from './JumpToLatest'
import { DecisionRow } from './DecisionRow'
import { failedMessage } from '../../core/drafts/sendAgain'
import { FailureRow, type Continue, type SendAgain } from './FailureRow'
import { MessageRow } from './MessageRow'
import { PreambleRow } from './PreambleRow'
import { RawJsonDialog } from './RawJsonDialog'
import { AuditContext, ForkContext, type Audit } from './RowTools'
import { StepsRow } from './StepsRow'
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
  density = 'everything',
  captureRef,
  onChangeDensity,
}: {
  transcript: TranscriptStore
  agent: string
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
  /**
   * Readable keeps an outline, Everything every row opened. Defaults to
   * Everything so a caller that does not offer the choice (the fork draft) is
   * unchanged.
   */
  density?: ViewMode
  /** Set by the page that owns the choice: called before the view changes, while the old rows are on the page. */
  captureRef?: MutableRefObject<(() => void) | null>
  /** Lets the empty state offer the other view; absent where the page offers no choice. */
  onChangeDensity?: (mode: ViewMode) => void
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
  // The place to go back to once its row is loaded; null when there is none or it was reached.
  const [initialPlace] = useState(() => placeKeeper?.load() ?? null)
  const pending = useRef<ReadingPlace | null>(initialPlace?.at === 'row' ? initialPlace : null)
  // Where a remembered place that could only partly be shown left the view.
  const placedAt = useRef<number | null>(null)
  // The place the reader was at when they changed the view: captured while the
  // old rows are still on the page, restored after the new ones are drawn.
  const captured = useRef<{ at: 'end' } | { at: 'row'; key: string; offset: number; keysBefore: readonly string[] } | null>(null)
  // The keys as last drawn. The capture effect's deps leave the rows out on
  // purpose (a dependency on them would tear the keeper down), so it reads the
  // list through this ref rather than a stale closure.
  const keysNow = useRef<readonly string[]>([])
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
    if (captureRef) {
      captureRef.current = () => {
        const top = rowAtTop(scroller, content)
        // A pure read: touching the controller here would leave `prepared` set
        // on a no-op click and corrupt the next settle.
        // Following, or at the very end: stay there. Anything else is a row.
        const gap = scroller.scrollHeight - scroller.clientHeight - scroller.scrollTop
        captured.current = controller.mode() === 'following' || gap <= 2
          ? { at: 'end' }
          : top === null ? null : { at: 'row', ...top, keysBefore: keysNow.current }
      }
    }
    // Subscribed before the page's own subscription, so the place is taken
    // from the page as it was, just before the new rows are drawn.
    const off = transcript.subscribe(() => k.prepare())
    return () => {
      savePlace()
      off()
      k.detach()
      keeper.current = null
      boxRef.current = null
    }
  }, [controller, transcript, slim])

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
  const rows = view.phase === 'ready' ? view.rows : NO_ROWS
  shownRows.current = rows
  const older = view.phase === 'ready' ? view.older : 'start'
  const gap = view.phase === 'ready' ? view.gap : 'none'
  const replaced = view.phase === 'ready' ? view.replaced : NO_REPLACED
  const [nearTop, setNearTop] = useState(false)
  // What the view shows, in transcript order. Readable drops the working; a row
  // a link names is spliced back where it belongs, whatever the view keeps.
  const shown = useMemo(() => (density === 'readable' ? readableRows(rows) : rows), [rows, density])
  const revealed = useMemo(() => (density === 'readable' ? revealedRow(rows, shown, anchor) : null), [rows, shown, anchor, density])
  const display = useMemo(() => withRevealed(shown, rows, revealed), [shown, rows, revealed])
  const open = useMemo(() => opennessOf(density, display), [density, display])
  const everything = density === 'everything'
  const keys = useMemo(() => display.map((r) => r.key), [display])
  keysNow.current = keys
  // The revealed row must survive the window and the reading keys, or the link
  // would show it for one frame and then drop it.
  const pinned = useMemo(() => {
    const set = new Set<string>()
    if (revealed) set.add(revealed.key)
    return set
  }, [revealed])
  const { start, end } = place(keys, range.current)
  range.current = fix(keys, range.current)
  const target = useMemo(() => (anchor ? anchorTarget(rows, anchor) : null), [rows, anchor])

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
      const keep = pinnedKeys(content)
      for (const key of pinned) keep.add(key)
      const next = view.missed
        ? around(keys, indexAt(keys.map(heightOf), GAP, view.top), keep)
        : nextRange(keys, range.current, measureEdges(scroller, content), keep)
      if (next) showRange(next)
      // A short page (Readable often is) starts at row 0 without the reader
      // having scrolled anywhere, so "at the top" alone would walk the whole
      // history on every open. Only ask for older messages when there is
      // content above to scroll into.
      const edges = measureEdges(scroller, content)
      const near = edges.above < scroller.clientHeight && place(keys, range.current).start === 0
      setNearTop(near)
      const scrolledPast = edges.above > 0 || scroller.scrollHeight > scroller.clientHeight + 1
      if (near && older === 'more' && scrolledPast) transcript.loadOlder()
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
      // The row exists but this view hides it: loading earlier messages would
      // never find it and would walk the whole history. Go to the nearest
      // shown row instead.
      if (rows.some((r) => r.key === want.key)) {
        pending.current = null
        const shownKeys = new Set(keys)
        const above = rows.slice(0, rows.findIndex((r) => r.key === want.key)).reverse().find((r) => shownKeys.has(r.key))
        const stand = above?.key ?? keys[0]
        if (stand !== undefined) keeper.current?.toRow(stand, false)
        return
      }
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

  /**
   * Puts the reader back where they were after the view changed. The captured
   * place is a row key and an offset, taken while the old rows were on the
   * page; here the new ones are drawn, so the row is found again (or the
   * nearest shown one above it) and the view is placed there.
   *
   * Consumed once and cleared: this effect runs on every render.
   */
  const goToCaptured = () => {
    const want = captured.current
    if (!want) return
    const scroller = boxRef.current
    const content = contentRef.current
    if (!scroller || !content) return
    if (want.at === 'end') {
      captured.current = null
      keeper.current?.jumpToEnd()
      return
    }
    const stand = placeAfter(want.keysBefore, keys, want.key)
    if (stand === null) {
      captured.current = null
      return
    }
    // Not on the page yet: widen the window around it and go on next render.
    // `showRange` is not used here because it flushes synchronously, which a
    // layout effect must not do.
    if (rowTop(scroller, content, stand) === null) {
      range.current = around(keys, keys.indexOf(stand))
      redraw((n) => n + 1)
      return
    }
    captured.current = null
    const top = rowTop(scroller, content, stand)
    if (top === null) return
    const offset = stand === want.key ? want.offset : 0
    keeper.current?.placeAt(top + offset, controller.mode() === 'reading')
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
  // The first row the reader can see that follows the last entry they saw. The
  // mark is resolved in the full transcript, then the first following row that
  // this view shows stands in — otherwise a filtered-out step row would drop
  // the separator entirely.
  const newSince = useMemo(() => {
    if (seenBefore === null) return null
    let at = -1
    rows.forEach((r, i) => {
      if (r.entry === seenBefore) at = i
    })
    if (at < 0) return null
    const after = new Set(rows.slice(at + 1).map((r) => r.key))
    return display.find((r) => after.has(r.key))?.key ?? null
  }, [rows, display, seenBefore])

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
    goToCaptured()
    keeper.current?.apply()
  })
  useRenderTiming('transcript', rows.length)

  return (
    <>
      {gap === 'none' ? (
        <EdgeLine older={older} atStart={nearTop && mode === 'reading'} onRetry={transcript.loadOlder} />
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
            ) : display.length === 0 ? (
              // Rows exist but this view shows none: say so, and name the other
              // view rather than claim the session is empty.
              <div className="empty" style={EMPTY} role="status">
                <span className="strong">Nothing to read here.</span>
                <span className="muted">This session&apos;s turns left no message for this view to show.</span>
                <button type="button" className="btn btn-sm" onClick={() => onChangeDensity?.('everything')}>Show everything</button>
              </div>
            ) : (
              <>
              {start > 0 ? <div aria-hidden="true" style={{ flexShrink: 0, height: spanOf(keys.slice(0, start).map(heightOf), GAP) }} /> : null}
              {display.slice(start, end).map((row) => {
                const tab = row.key === tabStop ? 0 : -1
                const targeted = target?.key === row.key
                return (
                  <Fragment key={drawKey(row, replaced)}>
                    {row.key === newSince ? <NewSince /> : null}
                    {row.kind === 'message' && row.failed ? (
                      <FailureRow row={row} message={sendAgain && failedMessage(rows, row.key)} sendAgain={sendAgain} cont={cont} tabIndex={tab} targeted={targeted} />
                    ) : row.kind === 'message' ? (
                      <MessageRow
                        row={row}
                        agent={agent}
                        tabIndex={tab}
                        targeted={targeted}
                        show={row.thinking !== undefined && showsThinking(row, open, everything)}
                        open={thinkingExpanded(row, open, everything)}
                      />
                    ) : row.kind === 'decision' ? (
                      <DecisionRow row={row} tabIndex={tab} targeted={targeted} />
                    ) : row.kind === 'preamble' ? (
                      <PreambleRow row={row} tabIndex={tab} targeted={targeted} openDefault={open.all || targeted} />
                    ) : (
                      <StepsRow row={row} tabIndex={tab} target={targeted ? target.step ?? NO_STEP : null} openDefault={open.all} />
                    )}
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
