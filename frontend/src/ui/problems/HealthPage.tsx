import { useEffect, useState } from 'react'
import { checkRows, createHealthChecks, liveRow, type CheckRow } from '../../core/health/checks'
import { healthLook } from '../../core/health/summary'
import { format } from '../../core/routes'
import { usePorts, useStore } from '../bind/core'
import { useLive } from '../bind/live'
import { IdleDot, WarnTriangle } from '../kit/icons'
import { useConnection } from '../shell/Connection'
import { navigate } from '../shell/router'
import { useProblemsStores } from './context'
import { LookIcon } from './HealthButton'
import { Back, Check, Cross } from './icons'
import { whenText } from './time'

const LABEL = { width: 120, flexShrink: 0 }
const FAINT_MARK = { width: 20, display: 'flex', justifyContent: 'center', flexShrink: 0 } as const

function Row({ row }: { row: CheckRow }) {
  const s = row.status
  const mark =
    s === 'ok' ? <span className="mark mark-ok" role="img" aria-label="Working"><Check /></span>
    : s === 'attention' ? <span className="mark mark-warn" role="img" aria-label="Needs attention"><WarnTriangle /></span>
    : s === 'failed' ? <span className="mark mark-bad" role="img" aria-label="Not working"><Cross /></span>
    : <span className="faint" role="img" aria-label={s === 'not_applicable' ? 'Not in use' : s === 'not_checked' ? 'Not checked' : 'Unknown'} style={FAINT_MARK}><IdleDot /></span>
  const titleClass = s === 'attention' ? 'warn strong' : s === 'failed' ? 'bad strong' : 'strong'
  return (
    <div className="card-row" style={s === 'attention' ? { background: 'var(--warn-soft)' } : undefined} aria-label={row.label}>
      {mark}
      <span className="t-label" style={LABEL}>{row.label}</span>
      <span className="col-4 grow">
        {row.title && <span className={titleClass}>{row.title}</span>}
        <span className="muted">{row.detail}</span>
      </span>
      {s === 'ok' && <span className="pill pill-ok"><Check />Working</span>}
      {s === 'not_applicable' && <span className="pill">Not in use</span>}
    </div>
  )
}

/** Whether the parts of Seal are working now. Read only: checks can't be run or channels reloaded from here yet. */
export function HealthPage() {
  const ports = usePorts()
  const live = useLive()
  const conn = useConnection()
  const summary = useStore(useProblemsStores().health)
  const [checks] = useState(() => createHealthChecks(ports, live))
  useEffect(() => checks.follow(), [checks])
  const v = useStore(checks)
  const look = summary ? healthLook(summary) : null
  const back = { page: 'problems' } as const
  const rows = v.data ? checkRows(v.data, (iso) => whenText(iso, ports.clock.now())) : null
  return (
    <main className="main" aria-label="System health">
      <div className="page-head">
        <a href={format(back)} className="btn btn-sm btn-quiet" onClick={(e) => { e.preventDefault(); navigate(back) }}><Back />Problems</a>
        <h1 className="t-head">System health</h1>
        {look && (
          <span className={look.tone === 'warn' ? 'pill pill-warn' : look.tone === 'bad' ? 'pill pill-bad' : look.tone === 'ok' ? 'pill pill-ok' : 'pill'}>
            <LookIcon look={look} />{look.text}
          </span>
        )}
      </div>
      <div className="editor-body">
        <div className="col-16" style={{ maxWidth: 880 }}>
          <p className="muted">Whether the parts of Seal are working right now. A single run or session that failed is listed under Problems, not here.</p>
          {rows === null && v.phase === 'loading' && (
            <span className="result is-working" role="status"><span className="spin" aria-hidden="true" style={{ width: 12, height: 12 }} />Checking…</span>
          )}
          {v.phase === 'failed' && (
            <div className="row-12" role="alert">
              <span className="t-meta bad">Couldn't read the checks. {v.error.message}</span>
              <button type="button" className="btn btn-sm" onClick={checks.retry}>Try again</button>
            </div>
          )}
          {rows && (
            <div className="card">
              {rows.map((r) => <Row key={r.id} row={r} />)}
              <Row row={liveRow(conn)} />
            </div>
          )}
          {rows && <span className="muted">Checks can't be run from here yet. These results update by themselves when something changes.</span>}
        </div>
      </div>
    </main>
  )
}
