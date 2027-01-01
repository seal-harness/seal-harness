import { useState } from 'react'
import { createAction } from '../../core/actions/runner'
import { isStaleVersion } from '../../core/api/client'
import type { Schedule } from '../../core/api/schedules'
import { fieldProblems, fieldsOf, type SchedulesPage } from '../../core/automation/schedules'
import { usePorts, useStore } from '../bind/core'
import { ChooseVersion } from '../settings/ChangedElsewhere'
import { ConfirmDialog } from '../settings/ConfirmDialog'
import { ConflictNotice } from '../settings/ConflictNotice'
import { SaveFailed, SaveStatus } from '../settings/results'
import { BackToList } from '../settings/steps'
import { ActionFailed } from './ActionFailed'
import { ScheduleFigures } from './ScheduleFigures'
import { ScheduleFormFields } from './ScheduleFormFields'
import { ScheduleStatePill } from './ScheduleStatePill'

/** One schedule, with unsaved edits kept in this tab. */
export function ScheduleEditor({ schedule, page }: { schedule: Schedule; page: SchedulesPage }) {
  const ports = usePorts()
  const drafts = useStore(page.drafts)
  useStore(page.refused)
  const conflicted = page.conflicted(schedule.id)
  const agents = useStore(page.agents).data
  const providers = useStore(page.providers).data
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
  const [asking, setAsking] = useState(false)
  const [remove] = useState(() => createAction(async () => {
    const r = await page.remove(schedule.id)
    setAt(ports.clock.now())
    setAsking(false)
    return r
  }))
  const removing = useStore(remove)
  const edit = (patch: Partial<typeof f>) => page.edit(schedule, { ...f, ...patch })
  const quiet = saving.phase === 'idle' || (saving.phase === 'done' && draft !== undefined)
  return (
    <div className="editor">
      <div className="page-head">
        <BackToList />
        <h2 className="t-head">{schedule.name}</h2>
        <ScheduleStatePill schedule={schedule} />
        {draft ? <span className="unsaved">Unsaved</span> : null}
        <span className="t-meta">{draft && blocked && schedule.enabled ? 'Keeps running as saved until a valid change is saved' : schedule.kind === 'program' ? 'Runs a program on a schedule' : 'Sends a message to an agent on a schedule'}</span>
      </div>
      <div className="editor-body">
        <div className="editor-form">
          <ScheduleFormFields
            f={f}
            problems={problems}
            agents={agents}
            providers={providers}
            canBeBlank={{ timezone: !schedule.timezone, agentId: !schedule.agentId }}
            onChange={edit}
          />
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
      {conflicted && draft ? (
        <ConflictNotice
          what="schedule"
          rows={[
            { label: 'Name', mine: draft.name, saved: schedule.name },
            { label: 'Schedule', mine: draft.schedule, saved: schedule.schedule },
            { label: 'Time zone', mine: draft.timezone || 'UTC', saved: schedule.timezone ?? 'UTC' },
            { label: 'What it runs', mine: draft.kind === 'program' ? 'Run a program' : 'Message an agent', saved: schedule.kind === 'program' ? 'Run a program' : 'Message an agent' },
            { label: 'Program', mine: draft.program, saved: schedule.program },
            { label: 'Arguments', mine: draft.args, saved: schedule.args },
            { label: 'Working directory', mine: draft.workdir || '(home directory)', saved: schedule.workdir ?? '(home directory)' },
            { label: 'Message after', mine: draft.messageAfter ? 'Yes' : 'No', saved: schedule.messageAfter ? 'Yes' : 'No' },
            { label: 'Agent', mine: draft.agentId || 'Default agent', saved: schedule.agentId ?? 'Default agent' },
            { label: 'Provider', mine: draft.provider || 'Default', saved: schedule.provider ?? 'Default' },
            { label: 'Model', mine: draft.model || 'Default', saved: schedule.model ?? 'Default' },
            { label: 'Message', mine: draft.message || '(none)', saved: schedule.message || '(none)' },
            { label: 'Run once', mine: draft.oneShot ? 'Yes' : 'No', saved: schedule.oneShot ? 'Yes' : 'No' },
          ]}
          onKeepMine={() => page.keepMine(schedule)}
          onLoadSaved={() => page.revert(schedule.id)}
        />
      ) : null}
      {draft && !(saving.phase === 'refused' && isStaleVersion(saving.error)) ? <SaveFailed state={saving} at={at} /> : null}
      <ActionFailed state={removing} at={at} title="The schedule was not deleted" />
      <ActionFailed state={toggling} at={at} title={schedule.enabled ? 'The schedule was not switched off' : 'The schedule was not switched on'} />
      <div className="editor-actions">
        <div className="editor-status" role="status">
          {removing.phase === 'unknown' ? <span className="warn">No answer from Seal. The schedule is still listed, so it was probably not deleted.</span>
            : conflicted ? <ChooseVersion />
            : !quiet && saving.phase !== 'refused' && saving.phase !== 'failed' ? <SaveStatus state={saving} at={at} what="the schedule" />
            : draft && blocked ? <span className="unsaved" id="scSaveWhy">Not saved. Fix the {Object.keys(problems).length > 1 ? 'fields marked above' : problems.schedule ? 'schedule' : problems.name ? 'name' : problems.program ? 'program' : problems.args ? 'arguments' : problems.workdir ? 'working directory' : 'message'} first.</span>
            : draft ? <span className="unsaved">{drafts.kept ? 'Edited, not saved yet. Kept in this browser tab if you leave the page.' : 'Edited, not saved yet. This browser would not keep it, so it is lost if you leave the page.'}</span>
            : null}
        </div>
        <button type="button" className="btn btn-primary" disabled={!draft || blocked || conflicted || saving.phase === 'pending'} aria-describedby={draft && blocked ? 'scSaveWhy' : undefined} onClick={() => void save.start(undefined)}>Save changes</button>
        {draft ? <button type="button" className="btn" onClick={() => page.revert(schedule.id)}>Revert</button> : null}
        <button type="button" className="btn btn-danger push" onClick={() => setAsking(true)}>Delete schedule</button>
      </div>
      {asking ? (
        <ConfirmDialog
          title={<>Delete {schedule.name}?</>}
          confirm="Delete schedule"
          busy={removing.phase === 'pending'}
          onConfirm={() => void remove.start(undefined)}
          onCancel={() => setAsking(false)}
        >
          <p className="muted">The schedule stops and is removed from Seal. Sessions it already opened are kept. This cannot be undone.</p>
          {draft ? <p className="muted">Your unsaved edits to this schedule are dropped too.</p> : null}
        </ConfirmDialog>
      ) : null}
    </div>
  )
}
