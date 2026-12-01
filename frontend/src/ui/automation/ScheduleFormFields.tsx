import { useState } from 'react'
import { describeSchedule } from '../../core/automation/cron'
import { REFUSED } from '../../core/automation/preview'
import type { FieldProblems, ScheduleFields } from '../../core/automation/schedules'
import { usePorts } from '../bind/core'
import { FieldError } from './FieldError'
import { ScheduleHelperDialog } from './ScheduleHelperDialog'
import { inSentence, runTime } from './time'
import { useSchedulePreview } from './useSchedulePreview'
import { browserZones, withCurrent } from './zones'

/**
 * The fields shared by a schedule and a new one. `canBeBlank` says whether
 * UTC and the default agent can be chosen: once a schedule has a time zone
 * or an agent, Seal can't clear it. The next run and the verdict on the
 * schedule and time zone come from Seal; `on` says whether a next run is due.
 */
export function ScheduleFormFields({ f, problems, agents, canBeBlank, on, onChange }: {
  f: ScheduleFields
  problems: FieldProblems
  agents: readonly string[]
  canBeBlank: { timezone: boolean; agentId: boolean }
  on: boolean
  onChange: (patch: Partial<ScheduleFields>) => void
}) {
  const ports = usePorts()
  const [zones] = useState(browserZones)
  const [helping, setHelping] = useState(false)
  const preview = useSchedulePreview(problems.schedule ? '' : f.schedule, f.timezone)
  const words = describeSchedule(f.schedule)
  const zone = f.timezone || 'UTC'
  const sealRefused = (code: string) => preview?.phase === 'refused' && preview.code === code
  const scheduleProblem = problems.schedule ?? (sealRefused('invalid_schedule') ? REFUSED.schedule : undefined)
  const zoneProblem = sealRefused('unknown_time_zone') ? REFUSED.timezone : undefined
  const next = preview?.phase === 'ok' && on
    ? preview.nextRuns[0] ? ` Next run: ${inSentence(runTime(preview.nextRuns[0], ports.clock.now()) ?? '')}.` : ' Seal finds no date it runs on in the next year.'
    : ''
  const invalid = (k: keyof FieldProblems) => (problems[k] ? { 'aria-invalid': true as const, 'aria-describedby': `${k}Error` } : {})
  return (
    <>
      <div className="field">
        <label htmlFor="scName">Name</label>
        <input id="scName" className={problems.name ? 'input is-bad' : 'input'} type="text" autoComplete="off" value={f.name} onChange={(e) => onChange({ name: e.target.value })} {...invalid('name')} />
        {problems.name ? <FieldError id="nameError" text={problems.name} /> : null}
      </div>
      <div className="field">
        <label htmlFor="scCron">Schedule</label>
        <div className="row-12">
          <input id="scCron" className={scheduleProblem ? 'input mono grow is-bad' : 'input mono grow'} type="text" autoComplete="off" spellCheck={false} value={f.schedule} onChange={(e) => onChange({ schedule: e.target.value })} aria-describedby="scCronWords"
            {...(scheduleProblem ? { 'aria-invalid': true as const, 'aria-describedby': 'scheduleError' } : {})} />
          <button type="button" className="btn" onClick={() => setHelping(true)}>Help me set it up</button>
        </div>
        {scheduleProblem ? <FieldError id="scheduleError" text={scheduleProblem} />
          : <span className="hint" id="scCronWords">{words ? `Runs ${words.charAt(0).toLowerCase()}${words.slice(1)}, ${zone}.` : `Five parts: minute, hour, day of the month, month, day of the week. Times are in ${zone}.`}{next}</span>}
      </div>
      <div className="row-16">
        <div className="field grow">
          <label htmlFor="scZone">Time zone</label>
          <select id="scZone" className={zoneProblem ? 'select is-bad' : 'select'} value={f.timezone} onChange={(e) => onChange({ timezone: e.target.value })}
            {...(zoneProblem ? { 'aria-invalid': true as const, 'aria-describedby': 'timezoneError' } : {})}>
            {canBeBlank.timezone ? <option value="">UTC</option> : null}
            {withCurrent(zones, f.timezone).map((z) => <option key={z} value={z}>{z}</option>)}
          </select>
          {zoneProblem ? <FieldError id="timezoneError" text={zoneProblem} /> : null}
        </div>
        <div className="field grow">
          <label htmlFor="scAgent">Agent</label>
          <select id="scAgent" className="select" value={f.agentId} onChange={(e) => onChange({ agentId: e.target.value })}>
            {canBeBlank.agentId ? <option value="">Default agent</option> : null}
            {withCurrent(agents, f.agentId).map((a) => <option key={a} value={a}>{a}</option>)}
          </select>
        </div>
      </div>
      <div className="field">
        <label htmlFor="scMsg">Message to the agent</label>
        <textarea id="scMsg" className={problems.message ? 'textarea is-bad' : 'textarea'} rows={3} value={f.message} onChange={(e) => onChange({ message: e.target.value })} aria-describedby="scMsgHint" {...invalid('message')} />
        {problems.message ? <FieldError id="messageError" text={problems.message} /> : <span className="hint" id="scMsgHint">Up to 4,000 characters. It can't start with /.</span>}
      </div>
      {helping ? (
        <ScheduleHelperDialog
          schedule={f.schedule}
          timezone={f.timezone}
          zones={zones}
          zoneCanBeBlank={canBeBlank.timezone}
          onUse={(schedule, timezone) => { onChange({ schedule, timezone }); setHelping(false) }}
          onCancel={() => setHelping(false)}
        />
      ) : null}
    </>
  )
}
