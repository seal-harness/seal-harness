import { useState } from 'react'
import { createAction } from '../../core/actions/runner'
import { groupProblem } from '../../core/settings/groups'
import { newSkillProblem, type SkillsPage } from '../../core/settings/skills'
import { FieldError } from '../automation/FieldError'
import { usePorts, useStore } from '../bind/core'
import { SaveFailed, SaveStatus } from './results'
import { BackToList } from './steps'

export function NewSkillEditor({ page }: { page: SkillsPage }) {
  const ports = usePorts()
  useStore(page.newDrafts)
  const list = useStore(page.list)
  const f = page.newForm()
  const problem = newSkillProblem(f, list.data ?? [])
  const groupWrong = groupProblem(f.group)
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
        <h2 className="t-head">New skill</h2>
        <span className="t-meta">Nothing is created until you press Create skill</span>
      </div>
      <div className="editor-body">
        <div className="editor-form">
          <div className="row-16">
            <div className="field grow">
              <label htmlFor="nName">Name</label>
              <input id="nName" className="input" type="text" autoComplete="off" value={f.name} onChange={(e) => page.editNew({ ...f, name: e.target.value })} aria-describedby="nNameHint" />
              <span className="hint" id="nNameHint">Letters, digits, dashes and underscores. The name can't be changed later.</span>
            </div>
            <div className="field grow">
              <label htmlFor="nGroup">Group</label>
              <input id="nGroup" className={groupWrong ? 'input is-bad' : 'input'} type="text" autoComplete="off" value={f.group} onChange={(e) => page.editNew({ ...f, group: e.target.value })}
                aria-invalid={groupWrong ? true : undefined} aria-describedby={groupWrong ? 'nGroupError' : 'nGroupHint'} />
              {groupWrong ? <FieldError id="nGroupError" text={groupWrong} /> : <span className="hint" id="nGroupHint">Optional. Skills of one group are listed together. It can't be changed later.</span>}
            </div>
          </div>
          <div className="field">
            <label htmlFor="nDesc">Description</label>
            <input id="nDesc" className="input" type="text" autoComplete="off" value={f.description} onChange={(e) => page.editNew({ ...f, description: e.target.value })} aria-describedby="nDescHint" />
            <span className="hint" id="nDescHint">Agents use this to decide when to load the skill.</span>
          </div>
          <div className="field">
            <label htmlFor="nBody">Instructions</label>
            <textarea id="nBody" className="textarea mono" rows={10} value={f.body} onChange={(e) => page.editNew({ ...f, body: e.target.value })} />
          </div>
        </div>
      </div>
      <SaveFailed state={state} at={at} title="The skill was not created" />
      <div className="editor-actions">
        <div className="editor-status" role="status">
          {state.phase === 'pending' || state.phase === 'unknown' ? <SaveStatus state={state} at={at} what="the skill" />
            : problem ? <span className="hint" id="why">{problem}</span>
            : <span className="hint">Kept in this browser tab until you create it or cancel.</span>}
        </div>
        <button type="button" className="btn btn-primary" disabled={problem !== null || state.phase === 'pending'} aria-describedby={problem ? 'why' : undefined} onClick={() => void create.start(undefined)}>Create skill</button>
        <button type="button" className="btn" onClick={page.cancelNew}>Cancel</button>
      </div>
    </div>
  )
}
