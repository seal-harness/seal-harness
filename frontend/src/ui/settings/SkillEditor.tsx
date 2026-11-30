import { useState } from 'react'
import { createAction } from '../../core/actions/runner'
import type { Skill } from '../../core/api/skills'
import { fieldsOf, shortName, type SkillsPage } from '../../core/settings/skills'
import { usePorts, useStore } from '../bind/core'
import { SaveFailed, SaveStatus } from './results'

export function SkillEditor({ skill, page }: { skill: Skill; page: SkillsPage }) {
  const ports = usePorts()
  const drafts = useStore(page.drafts)
  const draft = drafts.items[skill.id]
  const fields = draft ?? fieldsOf(skill)
  const [at, setAt] = useState(0)
  const [save] = useState(() => createAction(async () => {
    const r = await page.save(skill.id)
    setAt(ports.clock.now())
    return r
  }))
  const saving = useStore(save)
  const quiet = saving.phase === 'idle' || (saving.phase === 'done' && draft !== undefined)
  return (
    <div className="editor">
      <div className="page-head">
        <h2 className="t-head">{shortName(skill)}</h2>
        {skill.group ? <span className="pill">{skill.group}</span> : null}
        {draft ? <span className="unsaved">Unsaved</span> : null}
      </div>
      <div className="editor-body">
        <div className="editor-form">
          <div className="row-16">
            <div className="field grow"><label htmlFor="skName">Name</label><input id="skName" className="input" type="text" value={skill.id} readOnly /></div>
            <div className="field grow"><label htmlFor="skGroup">Group</label><input id="skGroup" className="input" type="text" value={skill.group ?? 'No group'} readOnly /></div>
          </div>
          <div className="field">
            <label htmlFor="skDesc">Description</label>
            <input id="skDesc" className="input" type="text" value={fields.description} onChange={(e) => page.edit(skill, { ...fields, description: e.target.value })} />
          </div>
          <div className="field">
            <label htmlFor="skBody">Instructions</label>
            <textarea id="skBody" className="textarea mono" rows={14} value={fields.body} onChange={(e) => page.edit(skill, { ...fields, body: e.target.value })} />
          </div>
          <span className="t-meta">Loaded by an agent when it asks for it. The name and group can't be changed here.</span>
        </div>
      </div>
      {draft ? <SaveFailed state={saving} at={at} /> : null}
      <div className="editor-actions">
        <div className="editor-status" role="status">
          {!quiet && saving.phase !== 'refused' && saving.phase !== 'failed' ? <SaveStatus state={saving} at={at} what="the skill" />
            : draft ? (
              <span className="unsaved">{drafts.kept ? 'Edited, not saved yet. Kept in this browser tab if you leave the page.' : 'Edited, not saved yet. This browser would not keep it, so it is lost if you leave the page.'}</span>
            ) : null}
        </div>
        <button type="button" className="btn btn-primary" disabled={!draft || saving.phase === 'pending'} onClick={() => void save.start(undefined)}>Save changes</button>
        {draft ? <button type="button" className="btn" onClick={() => page.revert(skill.id)}>Revert</button> : null}
      </div>
    </div>
  )
}
