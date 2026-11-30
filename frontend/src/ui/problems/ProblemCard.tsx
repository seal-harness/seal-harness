import type { ReactNode } from 'react'
import type { ProblemItem } from '../../core/api/problems'
import { format } from '../../core/routes'
import { causeSentence, sourceText, startedByText, timesText } from '../../core/problems/words'
import { IdleDot } from '../kit/icons'
import { navigate } from '../shell/router'
import { Cross } from './icons'
import { whenText } from './time'

/**
 * Where "Open session" leads. A session problem whose session is gone says
 * so; a problem without a session has no link. `ref` never opens anything.
 */
function OpenSession({ item }: { item: ProblemItem }) {
  const id = item.sessionId
  if (id === null) return null
  if (item.source.kind === 'session' && !item.source.available) return <span className="t-meta">Session no longer exists</span>
  const route = { page: 'session', id } as const
  return (
    <a href={format(route)} className="btn btn-sm" onClick={(e) => { e.preventDefault(); navigate(route) }}>Open session</a>
  )
}

/** One unresolved problem: its fixed sentence, what failed and when, and how it started. */
export function ProblemCard({ item, now, sessionTitle, actions }: { item: ProblemItem; now: number; sessionTitle?: string; actions?: ReactNode }) {
  const started = startedByText(item.startedBy)
  const line = [sourceText(item, sessionTitle), whenText(item.lastAt, now), timesText(item.count)].filter(Boolean).join(' · ')
  return (
    <article className="card card-pad" aria-label={causeSentence(item.cause.code)}>
      <div className="row-12" style={{ alignItems: 'flex-start' }}>
        <span className="mark mark-bad" role="img" aria-label="Unresolved"><Cross /></span>
        <div className="col grow">
          <h2 className="t-head wrap">{causeSentence(item.cause.code)}</h2>
          <span className="muted wrap">{line}</span>
          {started && <div><span className="pill"><IdleDot />{started}</span></div>}
          <div className="row" style={{ marginTop: 4, flexWrap: 'wrap' }}>
            <OpenSession item={item} />
            {actions}
          </div>
        </div>
      </div>
    </article>
  )
}
