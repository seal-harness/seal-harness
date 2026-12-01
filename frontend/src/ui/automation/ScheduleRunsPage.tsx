import { useEffect, useState, type ReactNode } from 'react'
import { getSchedule, listScheduleRuns, type ScheduleRun } from '../../core/api/schedules'
import { failedInARow, runResult, tookText } from '../../core/automation/runs'
import { scheduleWords } from '../../core/automation/schedules'
import { createResource } from '../../core/resources/resource'
import { format, type Route } from '../../core/routes'
import { followChanges } from '../../core/settings/live'
import { usePorts, useStore } from '../bind/core'
import { useLive } from '../bind/live'
import { navigate } from '../shell/router'
import { Check, ChevronLeft, Cross } from '../settings/icons'
import { inSentence, runTime } from './time'
import { RunNowButton } from './useRunNow'

const GRID = { display: 'grid', gridTemplateColumns: 'minmax(120px, 176px) minmax(0, 310px) 92px minmax(0, 1fr)', alignItems: 'center', columnGap: 16 }
const HEAD = { ...GRID, minHeight: 41, padding: '0 16px' }
const ROW = { ...GRID, minHeight: 49 }
const TABLE = { maxWidth: 880 }
const SPIN = { width: 12, height: 12 }
const CARD = { maxWidth: 640 }
const INLINE = { display: 'inline-flex', alignItems: 'center', gap: 6 }


/** One link that opens a page of the new app in place. */
function Link({ to, className, label, children }: { to: Route; className?: string; label?: string; children: ReactNode }) {
  return <a href={format(to)} className={className} aria-label={label} onClick={(e) => { e.preventDefault(); navigate(to) }}>{children}</a>
}

function Row({ run, now }: { run: ScheduleRun; now: number }) {
  const failed = run.status === 'failed'
  const ended = run.status === 'completed' || failed
  return (
    <div className="card-row" role="row" style={ROW}>
      <span role="cell" className="strong">{runTime(run.startedAt, now) ?? run.startedAt}{run.manual ? <span className="t-meta"> · Run now</span> : null}</span>
      <span role="cell" className="row-12">
        {failed ? <span className="mark mark-bad" role="img" aria-label="Failed"><Cross size={10} /></span>
          : ended ? <span className="mark mark-ok" role="img" aria-label="Finished"><Check size={10} /></span>
          : <span className="spin" aria-hidden="true" style={SPIN} />}
        <span className={failed ? 'bad strong' : undefined}>{runResult(run)}</span>
      </span>
      <span role="cell">{tookText(run) ?? ''}</span>
      <span role="cell">{run.sessionId ? <Link to={{ page: 'session', id: run.sessionId }}>Open session</Link> : <span className="t-meta">No session</span>}</span>
    </div>
  )
}

/**
 * A schedule's runs: when each started, how it ended and its session. A
 * failed run says only "Failed"; Seal keeps no reason it could show.
 */
export function ScheduleRunsPage({ id }: { id: string }) {
  const ports = usePorts()
  const live = useLive()
  const [schedule] = useState(() => createResource(() => getSchedule(ports, id)))
  const [runs] = useState(() => createResource(() => listScheduleRuns(ports, id)))
  useEffect(() => followChanges(live, 'schedule-runs', runs.reload), [live, runs])
  useEffect(() => followChanges(live, 'schedules', schedule.reload), [live, schedule])
  const s = useStore(schedule)
  const r = useStore(runs)
  const now = ports.clock.now()
  const back: Route = { page: 'automation', section: 'schedules' }
  const sc = s.data
  const list = r.data
  const failed = list ? failedInARow(list) : 0
  const total = Math.max(sc?.runs ?? 0, list?.length ?? 0)
  return (
    <div className="editor">
      <div className="page-head">
        <Link to={back} className="btn btn-sm btn-quiet" label="Back to the schedules"><ChevronLeft />Schedules</Link>
        <h2 className="t-head">{sc?.name ?? id}</h2>
        {sc ? <span className="t-meta">Runs · {scheduleWords(sc).charAt(0).toLowerCase()}{scheduleWords(sc).slice(1)}, {sc.timezone ?? 'UTC'}</span> : null}
        <span className="push" />
        {sc ? <RunNowButton scheduleId={id} className="btn btn-sm" /> : null}
      </div>
      <div className="editor-body">
        {list ? (
          <>
            <div className="col-12">
              <div className="row-16">
                <span className="strong">{total === 1 ? '1 run' : `${total} runs`}</span>
                {failed > 0 ? <span className="bad strong" style={INLINE}><Cross size={10} />{failed === 1 ? 'The last run failed' : `The last ${failed} failed`}</span> : null}
                {sc ? <span>Next run: {!sc.enabled ? 'none while off' : sc.nextRun ? inSentence(runTime(sc.nextRun, now) ?? '') : 'none'}</span> : null}
              </div>
              {list.length === 0 ? (
                <div className="card"><div className="card-pad"><p className="muted">No runs yet. Each run is listed here once it starts.</p></div></div>
              ) : (
                <div className="card" role="table" aria-label="Runs" style={TABLE}>
                  <div className="t-meta" role="row" style={HEAD}>
                    <span role="columnheader">Started</span><span role="columnheader">Result</span><span role="columnheader">Took</span><span role="columnheader">Session</span>
                  </div>
                  {list.map((run) => <Row key={`${run.startedAt}-${run.sessionId ?? ''}`} run={run} now={now} />)}
                </div>
              )}
            </div>
            {list.length < total ? <span className="t-meta">Showing the {list.length} newest of {total} runs. Seal keeps the newest 100.</span> : null}
          </>
        ) : r.phase === 'failed' ? (
          <div className="fail" style={CARD} role="alert">
            <div className="fail-head">
              <span className="mark mark-bad" role="img" aria-label="Failed"><Cross size={10} /></span>
              <span className="t-head">Could not load the runs</span>
            </div>
            <div className="fail-body"><p>{r.error.message} This says nothing about whether the schedule ran.</p></div>
            <div className="fail-actions"><button type="button" className="btn btn-sm btn-primary" onClick={runs.reload}>Try again</button></div>
          </div>
        ) : (
          <span className="result is-working" role="status"><span className="spin" aria-hidden="true" style={SPIN} />Loading runs…</span>
        )}
      </div>
    </div>
  )
}
