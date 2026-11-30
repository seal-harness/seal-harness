import { useEffect, useLayoutEffect, useMemo, useRef, useState } from 'react'
import { flushSync } from 'react-dom'
import { createScrollController, type ScrollMode } from '../../core/scroll/controller'
import type { MessageRow as Row } from '../../core/transcript/messages'
import { countNew, markSeen, type SeenMark } from '../../core/transcript/newBelow'
import type { TranscriptStore } from '../../core/transcript/session'
import { endRange, fix, nextRange, place, WHOLE, type RowRange } from '../../core/transcript/window'
import { useStore } from '../bind/core'
import { jumpIsSmooth, keepScroll, measureEdges, pinnedKeys, type ScrollKeeper } from '../platform/scrollDom'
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
 * the page; the rest come back as the reader scrolls to them.
 */
export function Transcript({ transcript, agent }: { transcript: TranscriptStore; agent: string }) {
  const scrollerRef = useRef<HTMLElement>(null)
  const contentRef = useRef<HTMLDivElement>(null)
  const keeper = useRef<ScrollKeeper | null>(null)
  const [controller] = useState(() => createScrollController())
  const [mode, setMode] = useState<ScrollMode>(controller.mode())
  // What was on the page when the reader last left the end.
  const seen = useRef<SeenMark | null>(null)
  const shownRows = useRef<readonly Row[]>(NO_ROWS)
  const range = useRef<RowRange>(WHOLE)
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
      setMode(now)
    })
    keeper.current = k
    // Subscribed before the page's own subscription, so the place is taken
    // from the page as it was, just before the new rows are drawn.
    const off = transcript.subscribe(() => k.prepare())
    return () => {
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

  const jump = () => {
    if (range.current.last !== null) showRange(endRange(keys, range.current))
    keeper.current?.jumpToEnd(jumpIsSmooth())
  }

  // Every change to the rows is settled before the browser draws it.
  useLayoutEffect(() => keeper.current?.apply())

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
          <JumpToLatest fresh={seen.current ? countNew(rows, seen.current) : 0} onJump={jump} />
        ) : null}
      </div>
    </>
  )
}
