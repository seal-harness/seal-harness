import { useState } from 'react'
import { createAction } from '../../core/actions/runner'
import { isStaleVersion } from '../../core/api/client'
import type { Skill } from '../../core/api/skills'
import { fieldsOf, shortName, skillGroupProblem, type SkillsPage } from '../../core/settings/skills'
import { FieldError } from '../automation/FieldError'
import { usePorts, useStore } from '../bind/core'
import { ChooseVersion } from './ChangedElsewhere'
import { ConflictNotice } from './ConflictNotice'
import { ConfirmDialog } from './ConfirmDialog'
import { Warn } from './icons'
import { SaveFailed, SaveStatus } from './results'
import { BackToList } from './steps'

export function SkillEditor({ skill, page }: { skill: Skill; page: SkillsPage }) {
  const ports = usePorts()
  const drafts = useStore(page.drafts)
  useStore(page.refused)
  const draft = drafts.items[skill.id]
  const fields = draft ?? fieldsOf(skill)
  const [at, setAt] = useState(0)
  const [save] = useState(() => createAction(async () => {
    const r = await page.save(skill.id)
    setAt(ports.clock.now())
    return r
  }))
  const saving = useStore(save)
  const [asking, setAsking] = useState(false)
  const [remove] = useState(() => createAction(async () => {
    const r = await page.remove(skill.id)
    setAt(ports.clock.now())
    setAsking(false)
    return r
  }))
  const removing = useStore(remove)
  const drift = page.drift(skill)
  const groupWrong = skillGroupProblem(skill)
  const quiet = saving.phase === 'idle' || (saving.phase === 'done' && draft !== undefined)
  return (
    <div className="editor">
      <div className="page-head">
        <BackToList />
        <h2 className="t-head">{shortName(skill)}</h2>
        {skill.group ? <span className="pill">{skill.group}</span> : null}
        {draft ? <span className="unsaved">Unsaved</span> : null}
      </div>
      <div className="editor-body">
        <div className="editor-form">
          <div className="row-16">
            <div className="field grow"><label htmlFor="skName">Name</label><input id="skName" className="input" type="text" value={shortName(skill)} readOnly /></div>
            <div className="field grow">
              <label htmlFor="skGroup">Group</label>
              <input id="skGroup" className={groupWrong ? 'input is-bad' : 'input'} type="text" value={skill.group ?? 'No group'} readOnly
                aria-invalid={groupWrong ? true : undefined} aria-describedby={groupWrong ? 'skGroupError' : undefined} />
              {groupWrong ? <FieldError id="skGroupError" text={groupWrong} /> : null}
            </div>
          </div>
          <div className="field">
            <label htmlFor="skDesc">Description</label>
            <input id="skDesc" className="input" type="text" value={fields.description} onChange={(e) => page.edit(skill, { ...fields, description: e.target.value })} />
          </div>
          <div className="field">
            <label htmlFor="skBody">Instructions</label>
            <textarea id="skBody" className="textarea mono" rows={10} value={fields.body} onChange={(e) => page.edit(skill, { ...fields, body: e.target.value })} />
          </div>
          <span className="t-meta">Loaded by an agent when it asks for it. The name and group can't be changed here.</span>
        </div>
      </div>
      {drift === 'changed' && draft ? (
        <ConflictNotice
          what="skill"
          rows={[
            { label: 'Description', mine: draft.description, saved: skill.description },
            { label: 'Instructions', mine: draft.body, saved: skill.body },
          ]}
          onKeepMine={() => page.keepMine(skill)}
          onLoadSaved={() => page.revert(skill.id)}
        />
      ) : null}
      {draft && !(saving.phase === 'refused' && isStaleVersion(saving.error)) ? <SaveFailed state={saving} at={at} /> : null}
      <SaveFailed state={removing} at={at} title="The skill was not deleted" edited={draft !== undefined} revert={draft !== undefined} again="press Delete skill again" />
      <div className="editor-actions">
        <div className="editor-status" role="status">
          {drift === 'changed' ? <ChooseVersion />
            : !quiet && saving.phase !== 'refused' && saving.phase !== 'failed' ? <SaveStatus state={saving} at={at} what="the skill" />
            : drift === 'unknown' ? <span className="row warn"><Warn /><span>Seal can't tell whether this skill was changed elsewhere since you started editing. Saving replaces what is stored.</span></span>
            : draft ? (
              <span className="unsaved">{drafts.kept ? 'Edited, not saved yet. Kept in this browser tab if you leave the page.' : 'Edited, not saved yet. This browser would not keep it, so it is lost if you leave the page.'}</span>
            ) : null}
        </div>
        <button type="button" className="btn btn-primary" disabled={!draft || groupWrong !== null || drift === 'changed' || saving.phase === 'pending'} onClick={() => void save.start(undefined)}>Save changes</button>
        {draft ? <button type="button" className="btn" onClick={() => page.revert(skill.id)}>Revert</button> : null}
        <button type="button" className="btn btn-danger push" onClick={() => setAsking(true)}>Delete skill</button>
      </div>
      {asking ? (
        <ConfirmDialog
          title={<>Delete <span className="mono">{shortName(skill)}</span>?</>}
          confirm="Delete skill"
          busy={removing.phase === 'pending'}
          onConfirm={() => void remove.start(undefined)}
          onCancel={() => setAsking(false)}
        >
          <p className="muted">This removes the skill from Seal. Agents can no longer load it. This cannot be undone.</p>
          {draft ? <p className="muted">Your unsaved edits to this skill are dropped too.</p> : null}
        </ConfirmDialog>
      ) : null}
    </div>
  )
}
