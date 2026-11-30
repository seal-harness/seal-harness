import type { Skill } from '../../core/api/skills'
import { shortName } from '../../core/settings/skills'

export function SkillEditor({ skill }: { skill: Skill }) {
  return (
    <div className="editor">
      <div className="page-head">
        <h2 className="t-head">{shortName(skill)}</h2>
        {skill.group ? <span className="pill">{skill.group}</span> : null}
      </div>
      <div className="editor-body">
        <div className="editor-form">
          <div className="row-16">
            <div className="field grow"><label htmlFor="skName">Name</label><input id="skName" className="input" type="text" value={skill.id} readOnly /></div>
            <div className="field grow"><label htmlFor="skGroup">Group</label><input id="skGroup" className="input" type="text" value={skill.group ?? 'No group'} readOnly /></div>
          </div>
          <div className="field"><label htmlFor="skDesc">Description</label><input id="skDesc" className="input" type="text" value={skill.description} readOnly /></div>
          <div className="field"><label htmlFor="skBody">Instructions</label><textarea id="skBody" className="textarea mono" rows={14} value={skill.body} readOnly /></div>
          <span className="t-meta">Loaded by an agent when it asks for it.</span>
        </div>
      </div>
    </div>
  )
}
