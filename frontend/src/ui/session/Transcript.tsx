import { useEffect, useLayoutEffect, useMemo, useRef, useState } from 'react'
import { flushSync } from 'react-dom'
import { createScrollController, type ScrollMode } from '../../core/scroll/controller'
import type { PlaceKeeper, ReadingPlace } from '../../core/scroll/position'
import type { MessageRow as Row } from '../../core/transcript/messages'
import { countNew, firstNew, markSeen, type SeenMark } from '../../core/transcript/newBelow'
import type { TranscriptStore } from '../../core/transcript/session'
import { BATCH, INITIAL, endRange, fix, nextRange, place, WHOLE, type RowRange } from '../../core/transcript/window'
import { useStore } from '../bind/core'
import { jumpIsSmooth, keepScroll, measureEdges, pinnedKeys, rowAtTop, rowTop, type ScrollKeeper } from '../platform/scrollDom'
import { EdgeLine } from './EdgeLine'
import { JumpToLatest } from './JumpToLatest'
import { MessageRow } from './MessageRow'

const SPIN = { width: 12, height: 12 }
const EMPTY = { justifyContent: 'flex-start', padding: 0 }
// The rows keep the transcript's own spacing inside the measured content box.
const ROWS = { display: 'flex', flexDirection: 'column', gap: 20 } as const
const NO_ROWS: readonly Row[] = []

const Cross = () => (
  <svg width="12" height="12" viewBox="0 0 16 16" fill="none" stroke="currentColor" strokeWidth="2.4" strokeLinecap="round" strokeLinejoin="round" aria-hidden="true">
    <path d="M4 4 L12 12 M12 4 L4 12" />
  </svg>
)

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
 */
export function Transcript({ transcript, agent, place: placeKeeper }: { transcript: TranscriptStore; agent: string; place?: PlaceKeeper }) {
  const scrollerRef = useRef<HTMLElement>(null)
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
  const [, redraw] = useState(0)
  /** Changes the rows on the page, keeping the reader's place. */
  const showRange = (next: RowRange) => {
    keeper.current?.prepare()
    range.current = next
    flushSync(() => redraw((n) => n + 1))
  }

  useLayoutEffect(() => {
    const scroller = scrollerRef.current
    const content = contentRef.current
    if (!scroller || !content) return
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
    // from the page as it was, just before the new rows are drawn.
    const off = transcript.subscribe(() => k.prepare())
    return () => {
      savePlace()
      off()
      k.detach()
      keeper.current = null
    }
  }, [controller, transcript])

  const view = useStore(transcript)
  const rows = view.phase === 'ready' ? view.rows : NO_ROWS
  shownRows.current = rows
  const older = view.phase === 'ready' ? view.older : 'start'
  const [nearTop, setNearTop] = useState(false)
  const keys = useMemo(() => rows.map((r) => r.key), [rows])
  const { start, end } = place(keys, range.current)
  range.current = fix(keys, range.current)

  // At most one look at the edges per drawn frame, after the frame's changes.
  useEffect(() => {
    const scroller = scrollerRef.current
    if (!scroller) return
    let raf = 0
    const look = () => {
      raf = 0
      const content = contentRef.current
      if (!content) return
      const next = nextRange(keys, range.current, measureEdges(scroller, content), pinnedKeys(content))
      if (next) showRange(next)
      const near = scroller.scrollTop < scroller.clientHeight && place(keys, range.current).start === 0
      setNearTop(near)
      if (near && older === 'more') transcript.loadOlder()
      const fresh = seen.current && firstNew(shownRows.current, seen.current)
      const freshTop = fresh ? rowTop(content, fresh) : null
      if (freshTop !== null && freshTop < scroller.scrollTop + scroller.clientHeight) {
        seen.current = markSeen(shownRows.current)
        redraw((n) => n + 1)
      }
      savePlace()
    }
    const onScroll = () => {
      if (raf === 0) raf = requestAnimationFrame(look)
    }
    scroller.addEventListener('scroll', onScroll, { passive: true })
    raf = requestAnimationFrame(look)
    return () => {
      scroller.removeEventListener('scroll', onScroll)
      cancelAnimationFrame(raf)
    }
  }, [transcript, older, keys])

  /** Remembers where the reader is, unless a remembered place is still to be shown. */
  const savePlace = () => {
    const scroller = scrollerRef.current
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
    const top = rowTop(content, want.key)
    if (top === null) {
      range.current = { first: keys[Math.max(0, at - BATCH)] ?? null, last: at + INITIAL >= keys.length ? null : (keys[at + INITIAL] ?? null) }
      redraw((n) => n + 1)
      return
    }
    pending.current = null
    keeper.current?.placeAt(top + want.offset)
  }

  /** Takes the reader to the first message that arrived while they read. */
  const toFirstNew = () => {
    const key = seen.current && firstNew(rows, seen.current)
    const content = contentRef.current
    if (!key || !content) return
    if (rowTop(content, key) === null) {
      const at = keys.indexOf(key)
      showRange({ first: keys[Math.max(0, at - BATCH)] ?? null, last: at + INITIAL >= keys.length ? null : (keys[at + INITIAL] ?? null) })
    }
    keeper.current?.toRow(key, jumpIsSmooth())
  }

  const jump = () => {
    if (range.current.last !== null) showRange(endRange(keys, range.current))
    keeper.current?.jumpToEnd(jumpIsSmooth())
  }

  // Every change to the rows is settled before the browser draws it.
  useLayoutEffect(() => {
    goToPlace()
    keeper.current?.apply()
  })

  return (
    <>
      <EdgeLine older={older} atStart={nearTop && mode === 'reading'} onRetry={transcript.loadOlder} />
      <div className="tarea">
        <section ref={scrollerRef} className="transcript" aria-label="Messages" aria-busy={view.phase === 'loading' || undefined}>
          <div ref={contentRef} style={ROWS}>
            {view.phase === 'loading' ? (
              <span className="result is-working" role="status">
                <span className="spin" aria-hidden="true" style={SPIN} />
                Loading messages…
              </span>
            ) : view.phase === 'failed' ? (
              <Failed message={view.message} onRetry={transcript.retry} />
            ) : view.rows.length === 0 ? (
              <div className="empty" style={EMPTY}><span className="muted">No messages yet.</span></div>
            ) : (
              rows.slice(start, end).map((row) => <MessageRow key={row.key} row={row} agent={agent} />)
            )}
          </div>
        </section>
        {mode === 'reading' && rows.length > 0 ? (
          <JumpToLatest fresh={seen.current ? countNew(rows, seen.current) : 0} onFresh={toFirstNew} onJump={jump} />
        ) : null}
      </div>
    </>
  )
}
