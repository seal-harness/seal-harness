import { useEffect, useRef, useState } from 'react'
import { getSchedule, type Schedule } from '../../core/api/schedules'
import { createResource } from '../../core/resources/resource'
import { format, type Route } from '../../core/routes'
import { usePorts, useStore } from '../bind/core'
import { useFeature } from '../bind/live'
import { navigate } from '../shell/router'
import { runTime } from './time'

const KV = { gridTemplateColumns: '120px 1fr 120px 1fr' }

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
  const runsListed = useFeature('schedule-runs')
  const runs: Route = { page: 'automation', section: 'schedules', runsOf: schedule.id }
  const next = d.data?.nextRun
  return (
    <div className="card">
      <div className="card-pad">
        <div className="kv" style={KV}>
          <span>Last run</span><span>{runTime(schedule.lastRun, now) ?? 'Not run yet'}</span>
          <span>Next run</span>
          <span>{!schedule.enabled ? 'None while off' : next ? runTime(next, now) : d.phase === 'loading' ? 'Loading…' : d.phase === 'failed' ? 'Not known' : 'None'}</span>
          <span>Runs</span><span>{schedule.runs}</span>
          <span>Failures in a row</span><span className={schedule.failuresInARow > 0 ? 'bad strong' : undefined}>{schedule.failuresInARow}</span>
        </div>
      </div>
      <div className="card-row">
        <span className="muted">Each run opens its own session. Times are in this browser's time zone.</span>
        {runsListed ? <a href={format(runs)} className="btn btn-sm push" onClick={(e) => { e.preventDefault(); navigate(runs) }}>See all runs</a> : null}
      </div>
    </div>
  )
}
