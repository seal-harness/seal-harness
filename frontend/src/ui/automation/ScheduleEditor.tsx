import { useState } from 'react'
import { createAction } from '../../core/actions/runner'
import type { Schedule } from '../../core/api/schedules'
import { describeSchedule } from '../../core/automation/cron'
import { fieldProblems, fieldsOf, type SchedulesPage } from '../../core/automation/schedules'
import { usePorts, useStore } from '../bind/core'
import { SaveFailed, SaveStatus } from '../settings/results'
import { ActionFailed } from './ActionFailed'
import { FieldError } from './FieldError'
import { ScheduleFigures } from './ScheduleFigures'
import { ScheduleStatePill } from './ScheduleStatePill'
import { browserZones, withCurrent } from './zones'

/** One schedule, with unsaved edits kept in this tab. */
export function ScheduleEditor({ schedule, page }: { schedule: Schedule; page: SchedulesPage }) {
  const ports = usePorts()
  const drafts = useStore(page.drafts)
  const agents = useStore(page.agents).data ?? []
  const [zones] = useState(browserZones)
  const draft = drafts.items[schedule.id]
  const f = draft ?? fieldsOf(schedule)
  const problems = fieldProblems(f)
  const blocked = Object.keys(problems).length > 0
  const [at, setAt] = useState(0)
  const [save] = useState(() => createAction(async () => {
    const r = await page.save(schedule.id)
    setAt(ports.clock.now())
    return r
  }))
  const saving = useStore(save)
  const [toggle] = useState(() => createAction(async (on: boolean) => {
    const r = await page.setEnabled(schedule.id, on)
    setAt(ports.clock.now())
    return r
  }))
  const toggling = useStore(toggle)
  const edit = (patch: Partial<typeof f>) => page.edit(schedule, { ...f, ...patch })
  const words = describeSchedule(f.schedule)
  const zone = f.timezone || 'UTC'
  const quiet = saving.phase === 'idle' || (saving.phase === 'done' && draft !== undefined)
  return (
    <div className="editor">
      <div className="page-head">
        <h2 className="t-head">{schedule.name}</h2>
        <ScheduleStatePill schedule={schedule} />
        {draft ? <span className="unsaved">Unsaved</span> : null}
        <span className="t-meta">{draft && blocked && schedule.enabled ? 'Keeps running as saved until a valid change is saved' : 'Sends a message to an agent on a schedule'}</span>
      </div>
      <div className="editor-body">
        <div className="editor-form">
          <div className="field">
            <label htmlFor="scName">Name</label>
            <input id="scName" className={problems.name ? 'input is-bad' : 'input'} type="text" autoComplete="off" value={f.name} onChange={(e) => edit({ name: e.target.value })} aria-invalid={problems.name ? true : undefined} aria-describedby={problems.name ? 'scNameError' : undefined} />
            {problems.name ? <FieldError id="scNameError" text={problems.name} /> : null}
          </div>
          <div className="field">
            <label htmlFor="scCron">Schedule</label>
            <input id="scCron" className={problems.schedule ? 'input mono is-bad' : 'input mono'} type="text" autoComplete="off" spellCheck={false} value={f.schedule} onChange={(e) => edit({ schedule: e.target.value })} aria-invalid={problems.schedule ? true : undefined} aria-describedby={problems.schedule ? 'scCronError' : 'scCronWords'} />
            {problems.schedule ? <FieldError id="scCronError" text={problems.schedule} />
              : <span className="hint" id="scCronWords">{words ? `${words}, ${zone}` : `Five parts: minute, hour, day of the month, month, day of the week. Times are in ${zone}.`}</span>}
          </div>
          <div className="row-16">
            <div className="field grow">
              <label htmlFor="scZone">Time zone</label>
              <select id="scZone" className="select" value={f.timezone} onChange={(e) => edit({ timezone: e.target.value })}>
                {schedule.timezone ? null : <option value="">UTC</option>}
                {withCurrent(zones, f.timezone).map((z) => <option key={z} value={z}>{z}</option>)}
              </select>
            </div>
            <div className="field grow">
              <label htmlFor="scAgent">Agent</label>
              <select id="scAgent" className="select" value={f.agentId} onChange={(e) => edit({ agentId: e.target.value })}>
                {schedule.agentId ? null : <option value="">Default agent</option>}
                {withCurrent(agents.map((a) => a.id), f.agentId).map((a) => <option key={a} value={a}>{a}</option>)}
              </select>
            </div>
          </div>
          <div className="field">
            <label htmlFor="scMsg">Message to the agent</label>
            <textarea id="scMsg" className={problems.message ? 'textarea is-bad' : 'textarea'} rows={3} value={f.message} onChange={(e) => edit({ message: e.target.value })} aria-invalid={problems.message ? true : undefined} aria-describedby={problems.message ? 'scMsgError' : undefined} />
            {problems.message ? <FieldError id="scMsgError" text={problems.message} /> : null}
          </div>
          <div className="field">
            <label className="check"><input type="checkbox" checked={schedule.enabled} disabled={toggling.phase === 'pending'} onChange={(e) => void toggle.start(e.target.checked)} aria-describedby="scOnHint" />Enabled</label>
            <span className="hint" id="scOnHint">
              {toggling.phase === 'unknown' ? 'No answer from Seal, so it is not known whether this changed. The list was loaded again.'
                : draft ? 'Switches the saved schedule on or off at once. Your unsaved edits are not saved by this.'
                : 'Switches the schedule on or off at once.'}
            </span>
          </div>
          <ScheduleFigures schedule={schedule} />
        </div>
      </div>
      {draft ? <SaveFailed state={saving} at={at} /> : null}
      <ActionFailed state={toggling} at={at} title={schedule.enabled ? 'The schedule was not switched off' : 'The schedule was not switched on'} />
      <div className="editor-actions">
        <div className="editor-status" role="status">
          {!quiet && saving.phase !== 'refused' && saving.phase !== 'failed' ? <SaveStatus state={saving} at={at} what="the schedule" />
            : draft && blocked ? <span className="unsaved" id="scSaveWhy">Not saved. Fix the {Object.keys(problems).length > 1 ? 'fields marked above' : problems.schedule ? 'schedule' : problems.name ? 'name' : 'message'} first.</span>
            : draft ? <span className="unsaved">{drafts.kept ? 'Edited, not saved yet. Kept in this browser tab if you leave the page.' : 'Edited, not saved yet. This browser would not keep it, so it is lost if you leave the page.'}</span>
            : null}
        </div>
        <button type="button" className="btn btn-primary" disabled={!draft || blocked || saving.phase === 'pending'} aria-describedby={draft && blocked ? 'scSaveWhy' : undefined} onClick={() => void save.start(undefined)}>Save changes</button>
        {draft ? <button type="button" className="btn" onClick={() => page.revert(schedule.id)}>Revert</button> : null}
      </div>
    </div>
  )
}
