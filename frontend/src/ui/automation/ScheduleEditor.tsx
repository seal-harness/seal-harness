import type { Schedule } from '../../core/api/schedules'
import { scheduleWords } from '../../core/automation/schedules'
import { ScheduleFigures } from './ScheduleFigures'
import { ScheduleStatePill } from './ScheduleStatePill'

/** One schedule. */
export function ScheduleEditor({ schedule }: { schedule: Schedule }) {
  const zone = schedule.timezone ?? 'UTC'
  return (
    <div className="editor">
      <div className="page-head">
        <h2 className="t-head">{schedule.name}</h2>
        <ScheduleStatePill schedule={schedule} />
        <span className="t-meta">Sends a message to an agent on a schedule</span>
      </div>
      <div className="editor-body">
        <div className="editor-form">
          <div className="field"><label htmlFor="scName">Name</label><input id="scName" className="input" type="text" value={schedule.name} readOnly /></div>
          <div className="field">
            <label htmlFor="scCron">Schedule</label>
            <input id="scCron" className="input mono" type="text" value={schedule.schedule} readOnly aria-describedby="scCronWords" />
            <span className="hint" id="scCronWords">{scheduleWords(schedule)}, {zone}</span>
          </div>
          <div className="row-16">
            <div className="field grow"><label htmlFor="scZone">Time zone</label><input id="scZone" className="input" type="text" value={zone} readOnly /></div>
            <div className="field grow"><label htmlFor="scAgent">Agent</label><input id="scAgent" className="input" type="text" value={schedule.agentId ?? 'Default agent'} readOnly /></div>
          </div>
          <div className="field"><label htmlFor="scMsg">Message to the agent</label><textarea id="scMsg" className="textarea" rows={3} value={schedule.message} readOnly /></div>
          <ScheduleFigures schedule={schedule} />
        </div>
      </div>
    </div>
  )
}
