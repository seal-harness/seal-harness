import { useId, useState, type ReactNode } from 'react'
import type { ProblemItem } from '../../core/api/problems'
import { format } from '../../core/routes'
import { causeSentence } from '../../core/setup/causes'
import { sourceText, startedByText, timesText } from '../../core/problems/words'
import { ChevronDown, ChevronRight, IdleDot } from '../kit/icons'
import { copyText } from '../platform/clipboard'
import { navigate } from '../shell/router'
import { Check, Cross } from '../health/icons'
import { atText, whenText } from '../health/time'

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

/**
 * The failure's own text, behind a closed "Details" disclosure. Shown as plain
 * text (React escapes it; never markup), with the reference. "Copy details"
 * copies the text only; the report is copied elsewhere and never holds it.
 */
function Details({ detail, refText }: { detail: string; refText: string | null }) {
  const id = useId()
  const [open, setOpen] = useState(false)
  const [copy, setCopy] = useState<'idle' | 'copied' | 'refused'>('idle')
  const doCopy = async () => setCopy((await copyText(detail)) ? 'copied' : 'refused')
  return (
    <div className="col" style={{ gap: 8, marginTop: 4 }}>
      <button type="button" className="details" aria-expanded={open} aria-controls={`${id}-detail`} onClick={() => { setOpen(!open); setCopy('idle') }}>
        {open ? <ChevronDown /> : <ChevronRight />}
        <span className="strong nowrap">Details</span><span className="muted wrap">The error message as Seal received it</span>
      </button>
      {open ? (
        <div id={`${id}-detail`} className="col" style={{ gap: 8 }}>
          <pre className="detail-text">{detail}</pre>
          <div className="row" style={{ flexWrap: 'wrap' }}>
            {refText !== null && <span className="t-meta">Reference: <span className="mono">{refText}</span></span>}
            <button type="button" className="btn btn-sm" onClick={() => void doCopy()}>Copy details</button>
            <span role="status" className="t-meta">{copy === 'copied' ? 'Copied' : copy === 'refused' ? 'The browser refused the clipboard; select the text to copy it' : ''}</span>
          </div>
        </div>
      ) : null}
    </div>
  )
}

/** How a resolved problem was resolved, saying only what Seal recorded. */
function resolvedText(item: ProblemItem, now: number): string | null {
  const r = item.resolved
  if (r === null) return null
  return r.how === 'worked-again' ? `Resolved: worked again ${atText(r.at, now)}` : `Marked resolved ${atText(r.at, now)}`
}

/** One problem: its fixed sentence, what failed and when, how it started, and whether and how it was resolved. */
export function ProblemCard({ item, now, sessionTitle, actions }: { item: ProblemItem; now: number; sessionTitle?: string; actions?: ReactNode }) {
  const started = startedByText(item.startedBy)
  const line = [sourceText(item, sessionTitle), whenText(item.lastAt, now), timesText(item.count)].filter(Boolean).join(' · ')
  const resolved = resolvedText(item, now)
  return (
    <article className="card card-pad" aria-label={causeSentence(item.cause.code)}>
      <div className="row-12" style={{ alignItems: 'flex-start' }}>
        {resolved === null
          ? <span className="mark mark-bad" role="img" aria-label="Unresolved"><Cross /></span>
          : <span className="mark mark-ok" role="img" aria-label="Resolved"><Check /></span>}
        <div className="col grow">
          <h2 className="t-head wrap">{causeSentence(item.cause.code)}</h2>
          <span className="muted wrap">{line}</span>
          {resolved !== null && <span className="t-meta">{resolved}</span>}
          {item.reopenedAfter !== null && <div><span className="pill pill-warn">Happened again after being resolved {atText(item.reopenedAfter, now)}</span></div>}
          {started && <div><span className="pill"><IdleDot />{started}</span></div>}
          <div className="row" style={{ marginTop: 4, flexWrap: 'wrap' }}>
            <OpenSession item={item} />
            {actions}
          </div>
          {item.detail !== null && <Details detail={item.detail} refText={item.ref} />}
        </div>
      </div>
    </article>
  )
}
