import { useState } from 'react'
import { createAction } from '../../core/actions/runner'
import { fieldProblems, type SchedulesPage } from '../../core/automation/schedules'
import { usePorts, useStore } from '../bind/core'
import { SaveFailed, SaveStatus } from '../settings/results'
import { BackToList } from '../settings/steps'
import { ScheduleFormFields } from './ScheduleFormFields'

export function NewScheduleEditor({ page }: { page: SchedulesPage }) {
  const ports = usePorts()
  useStore(page.newDrafts)
  const agents = useStore(page.agents).data
  const providers = useStore(page.providers).data
  const f = page.newForm()
  const typed = f.name !== '' || f.schedule !== '' || f.kind !== 'message'
    || f.program !== '' || f.args !== '' || f.workdir !== '' || f.messageAfter || f.message !== ''
  const problems = fieldProblems(f)
  // An empty form is not wrong yet: its fields are marked only once something is typed.
  const shown = typed ? problems : {}
  // A program schedule needs a program, not a message; a message schedule
  // needs a message.
  const missing = !f.name.trim() || !f.schedule.trim() || (f.kind === 'program' ? !f.program.trim() : !f.message.trim())
  const why = missing
    ? (f.kind === 'program' ? 'Add a name, schedule and program.' : 'Add a name, schedule and message.')
    : Object.keys(problems).length > 0 ? 'Fix the fields marked above first.' : null
  const [at, setAt] = useState(0)
  const [create] = useState(() => createAction(async () => {
    const r = await page.create()
    setAt(ports.clock.now())
    return r
  }))
  const state = useStore(create)
  return (
    <div className="editor">
      <div className="page-head">
        <BackToList />
        <h2 className="t-head">New schedule</h2>
        <span className="t-meta">Nothing is created until you press Create schedule</span>
      </div>
      <div className="editor-body">
        <div className="editor-form">
          <ScheduleFormFields
            f={f}
            problems={shown}
            agents={agents}
            providers={providers}
            canBeBlank={{ timezone: true, agentId: true }}
            onChange={(patch) => page.editNew({ ...f, ...patch })}
          />
          <div className="field">
            <label className="check"><input type="checkbox" checked={f.enabled} onChange={(e) => page.editNew({ ...f, enabled: e.target.checked })} />Enabled</label>
            <span className="hint">Off: the schedule is kept but doesn't run until you switch it on.</span>
          </div>
        </div>
      </div>
      <SaveFailed state={state} at={at} title="The schedule was not created" />
      <div className="editor-actions">
        <div className="editor-status" role="status">
          {state.phase === 'pending' || state.phase === 'unknown' ? <SaveStatus state={state} at={at} what="the schedule" />
            : why ? <span className="hint" id="why">{why}</span>
            : <span className="hint">Kept in this browser tab until you create it or cancel.</span>}
        </div>
        <button type="button" className="btn btn-primary" disabled={why !== null || state.phase === 'pending'} aria-describedby={why ? 'why' : undefined} onClick={() => void create.start(undefined)}>Create schedule</button>
        <button type="button" className="btn" onClick={page.cancelNew}>Cancel</button>
      </div>
    </div>
  )
}
