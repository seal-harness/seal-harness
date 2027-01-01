import { useEffect, useRef, useState } from 'react'
import { getSchedule, type Schedule, type ScheduleRun } from '../../core/api/schedules'
import { createResource } from '../../core/resources/resource'
import { usePorts, useStore } from '../bind/core'
import { runTime } from './time'

const KV = { gridTemplateColumns: '120px 1fr 120px 1fr' }
const OUTPUT_TEXT = { whiteSpace: 'pre-wrap', overflowWrap: 'anywhere', margin: 0 } as const
const OUTPUT_BOX = { ...OUTPUT_TEXT, maxHeight: 240, overflow: 'auto' } as const

/**
 * The Last output row: what the newest run printed, as the design D8 table
 * reads it. `output_chars` is the total in all (never the shown text's
 * length); the cut-off line says how much there was.
 */
function lastOutput(run: ScheduleRun | null | undefined): { text: string; cut: string | null } | { line: string } {
  if (!run) return { line: 'Not run yet' }
  if (run.status === 'pending' || run.status === 'running') return { line: 'The program is running.' }
  if (run.status === 'failed') return { line: `The program failed: ${run.error ?? ''}` }
  const kept = run.output ?? ''
  // A blank kept prefix (whatever output_chars says) printed nothing to say.
  if (!kept.trim()) return { line: 'The last run printed nothing' }
  const total = run.outputChars ?? [...kept].length
  const cut = total > [...kept].length ? `… cut off (${total.toLocaleString('en')} characters in all)` : null
  return { text: kept, cut }
}

/**
 * Last and next run, how many runs, and failures in a row, in this
 * browser's time. The next run is read from the gateway; it is never worked
 * out here.
 */
export function ScheduleFigures({ schedule }: { schedule: Schedule }) {
  const ports = usePorts()
  const [detail] = useState(() => createResource(() => getSchedule(ports, schedule.id)))
  const d = useStore(detail)
  // A saved change can move the next run, so it is read again.
  const shownFor = useRef(schedule)
  useEffect(() => {
    if (shownFor.current === schedule) return
    shownFor.current = schedule
    detail.reload()
  }, [detail, schedule])
  const now = ports.clock.now()
  const next = d.data?.nextRun
  // The detail read's newest run row is the freshest answer; the list's
  // summary may carry one too. Prefer the detail's.
  const detailData = d.data?.latestRun ?? null
  return (
    <div className="card">
      <div className="card-pad">
        <div className="kv" style={KV}>
          <span>Last run</span><span>{runTime(schedule.lastRun, now) ?? 'Not run yet'}</span>
          <span>Next run</span>
          <span>{!schedule.enabled ? 'None while off' : next ? runTime(next, now) : d.phase === 'loading' ? 'Loading…' : d.phase === 'failed' ? 'Not known' : 'None'}</span>
          <span>Runs</span><span>{schedule.runs}</span>
          <span>Failures in a row</span><span className={schedule.failuresInARow > 0 ? 'bad strong' : undefined}>{schedule.failuresInARow}</span>
          <span>Id</span><span className="mono">{schedule.id}</span>
        </div>
      </div>
      {schedule.kind === 'program' ? (
        <div className="card-row">
          <div className="col-4">
            <span className="strong">Last output</span>
            {(() => {
              const out = lastOutput(detailData ?? schedule.latestRun)
              if ('line' in out) return <span className="muted">{out.line}</span>
              return (
                <div className="col-4">
                  <pre className="mono" style={OUTPUT_BOX}>{out.text}</pre>
                  {out.cut ? <span className="muted">{out.cut}</span> : null}
                </div>
              )
            })()}
          </div>
        </div>
      ) : null}
      <div className="card-row">
        <span className="muted">
          {schedule.kind === 'program'
            ? "Each run runs this program. Times are in this browser's time zone."
            : "Each run opens its own session. Times are in this browser's time zone."}
        </span>
      </div>
    </div>
  )
}
