import { useEffect, useState } from 'react'
import type { ProblemItem } from '../../core/api/problems'
import { createProblemsPage, PAGE, type Filter, type ProblemsView } from '../../core/problems/list'
import { notCoveredText, sourcesText } from '../../core/problems/words'
import { format } from '../../core/routes'
import { findSession, sessionTitle, type Lists } from '../../core/wire/session'
import { usePorts, useStore } from '../bind/core'
import { useLive } from '../bind/live'
import { useConnection } from '../shell/Connection'
import { navigate } from '../shell/router'
import { badgeCount } from './context'
import { Cross } from '../health/icons'
import { MarkResolved } from './MarkResolved'
import { ProblemCard } from './ProblemCard'
import { problemReport } from '../../core/problems/report'
import { ReportDialog } from '../setup/ReportDialog'
import { clockText } from '../health/time'

const SPIN = { width: 12, height: 12 }
const COLUMN = { maxWidth: 880 }

function Chip({ label, active, count, bad, onClick }: { label: string; active: boolean; count: number | null; bad?: boolean; onClick: () => void }) {
  return (
    <button type="button" className={active ? 'chip is-active' : 'chip'} aria-pressed={active} onClick={onClick}>
      {label}
      {count === null ? null : bad && count > 0 ? <span className="badge badge-bad">{badgeCount(count)}</span> : <span className="muted">{badgeCount(count)}</span>}
    </button>
  )
}

function Chips({ v, choose }: { v: ProblemsView; choose: (f: Filter) => void }) {
  return (
    <div className="row" role="group" aria-label="Show" style={{ flexWrap: 'wrap' }}>
      <Chip label="Unresolved" active={v.filter === 'unresolved'} count={v.counts.unresolved} bad onClick={() => choose('unresolved')} />
      <Chip label="Since you last looked in this browser" active={v.filter === 'since'} count={v.since === null ? null : v.counts.since} onClick={() => choose('since')} />
      <Chip label="Resolved" active={v.filter === 'resolved'} count={v.counts.resolved} onClick={() => choose('resolved')} />
    </div>
  )
}

function LoadFailed({ message, onRetry }: { message: string; onRetry: () => void }) {
  return (
    <div className="fail" role="alert" style={{ maxWidth: 640 }}>
      <div className="fail-head">
        <span className="mark mark-bad" role="img" aria-label="Failed"><Cross /></span>
        <span className="t-head">Could not load the problems</span>
      </div>
      <div className="fail-body">
        <p>{message} This doesn't mean there are no problems.</p>
      </div>
      <div className="fail-actions">
        <button type="button" className="btn btn-sm btn-primary" onClick={onRetry}>Try again</button>
      </div>
    </div>
  )
}

/** What the chosen list says when it has no rows. */
function NoRows({ v }: { v: ProblemsView }) {
  const sources = v.sources ?? []
  if (v.filter === 'since') {
    if (v.since === null) return null
    return <span className="t-label">Nothing new since you last looked in this browser</span>
  }
  if (v.filter === 'resolved') return <span className="t-label">Nothing resolved</span>
  if ((v.counts.resolved ?? 0) > 0) {
    return (
      <>
        <span className="t-label">Nothing unresolved</span>
        <span className="muted">{v.counts.resolved} resolved problems are listed under Resolved.</span>
      </>
    )
  }
  return (
    <div className="col-4">
      <span className="t-label">No problems in {sourcesText(sources, 'or')}</span>
      <span className="muted">{notCoveredText(sources)} aren't included, so there may be some that aren't listed here.</span>
    </div>
  )
}

function ShowMore({ v, onMore }: { v: ProblemsView; onMore: () => void }) {
  const total = v.filter === 'since' ? v.counts.since : v.filter === 'resolved' ? v.counts.resolved : v.counts.unresolved
  if (v.nextBefore === null && v.more !== 'failed') return null
  return (
    <div className="row-12">
      <button type="button" className="btn btn-sm" disabled={v.more === 'loading'} onClick={onMore}>
        {v.more === 'loading' && <span className="spin" aria-hidden="true" style={SPIN} />}Show {PAGE} more
      </button>
      <span className="t-meta">Showing {v.items.length}{total === null ? '' : ` of ${total}`}, newest first</span>
      {v.more === 'failed' && <span className="t-meta bad" role="status">Couldn't load more. The rows above are unchanged.</span>}
    </div>
  )
}

function titleOf(lists: Lists | undefined, item: ProblemItem): string | undefined {
  const s = lists && item.source.kind === 'session' ? findSession(lists, item.source.id) : undefined
  return s ? sessionTitle(s) : undefined
}

/** Failures from every source the server records, in one place. */
export function ProblemsPage({ lists }: { lists?: Lists }) {
  const ports = usePorts()
  const live = useLive()
  const conn = useConnection()
  const [page] = useState(() => createProblemsPage(ports, live, () => document.visibilityState === 'visible'))
  useEffect(() => page.follow(), [page])
  const v = useStore(page)
  const [asOf, setAsOf] = useState<number | null>(null)
  const [reporting, setReporting] = useState<ProblemItem | null>(null)
  const isLive = conn.s === 'live'
  // While disconnected the list may be out of date: say since when. Noted
  // once when the connection drops (state set during render, guarded).
  if (!isLive && asOf === null) setAsOf(ports.clock.now())
  if (isLive && asOf !== null) setAsOf(null)
  const health = { page: 'health' } as const
  const sources = v.sources ?? []
  const nothingAtAll = v.phase === 'ready' && v.counts.unresolved === 0 && v.counts.resolved === 0
  const meta = v.counts.unresolved === null ? null
    : nothingAtAll ? `0 unresolved in ${sourcesText(sources)}`
    : `${v.counts.unresolved} unresolved`
  return (
    <main className="main" aria-label="Problems">
      <div className="page-head">
        <h1 className="t-head">Problems</h1>
        {v.phase === 'loading'
          ? <span className="result is-working" role="status"><span className="spin" aria-hidden="true" style={SPIN} />Loading…</span>
          : meta && <span className="t-meta">{meta}</span>}
        {asOf !== null && <span className="t-meta" role="status">As of {clockText(asOf)}, may be out of date</span>}
        <a href={format(health)} className="btn btn-sm push" onClick={(e) => { e.preventDefault(); navigate(health) }}>System health</a>
      </div>
      <div className="editor-body">
        <div className="col-16" style={COLUMN}>
          {!nothingAtAll && sources.length > 0 && (
            <p className="muted" style={{ minHeight: 40 }}>
              Failures from {sourcesText(sources)}, grouped when the same one repeats. Failures inside background agents are not included.
            </p>
          )}
          <Chips v={v} choose={page.choose} />
          {v.since === null && v.phase !== 'loading' && <span className="t-meta" role="status">Can't tell what's new in this browser yet</span>}
          {v.phase === 'failed' && v.error && <LoadFailed message={v.error.message} onRetry={page.retry} />}
          {v.phase === 'ready' && v.items.length === 0 && <NoRows v={v} />}
          {v.phase !== 'loading' && v.items.map((item) => (
            <ProblemCard
              key={item.id}
              item={item}
              now={ports.clock.now()}
              sessionTitle={titleOf(lists, item)}
              actions={
                <>
                  <button type="button" className="btn btn-sm" onClick={() => setReporting(item)}>Copy report</button>
                  {item.resolved === null && <MarkResolved problemId={item.id} onDone={page.reload} onCheck={page.reload} />}
                </>
              }
            />
          ))}
          {v.phase === 'ready' && <ShowMore v={v} onMore={page.showMore} />}
          {v.phase === 'ready' && <span className="t-meta">The count changes only when Seal confirms a result. If Seal refuses a change, its reason appears beside the button and the problem stays here.</span>}
        </div>
      </div>
      {reporting && <ReportDialog make={(build) => problemReport(reporting, build)} onClose={() => setReporting(null)} />}
    </main>
  )
}
