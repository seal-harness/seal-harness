import { Fragment, useState } from 'react'
import { shown } from '../../core/settings/selection'
import { createSkillsPage, groupSkills, shortName } from '../../core/settings/skills'
import { usePorts, useStore } from '../bind/core'
import { GroupHeading, useFolded } from './GroupHeading'
import { Plus } from './icons'
import { ItemRow } from './ItemRow'
import { NewSkillEditor } from './NewSkillEditor'
import { SkillEditor } from './SkillEditor'
import { EditorEmpty, EditorLoadFailed, EditorLoading, ListColumn, ListEmpty } from './states'
import { useFollowChanges } from './useFollowChanges'
import { useLeaveGuard } from './useLeaveGuard'

export function SkillsPage() {
  const ports = usePorts()
  const [page] = useState(() => createSkillsPage(ports))
  useFollowChanges('skills', page.list)
  const state = useStore(page.list)
  const chosen = useStore(page.selection)
  const drafts = useStore(page.drafts)
  const newDraft = useStore(page.newDrafts).items.form
  useLeaveGuard(Object.keys(drafts.items).length > 0 || newDraft !== undefined)
  const skills = state.data ?? []
  const sel = shown(chosen, skills.map((s) => s.id))
  const open = sel.kind === 'item' ? skills.find((s) => s.id === sel.id) : undefined
  const startNew = () => page.selection.choose({ kind: 'new' })
  const groups = useFolded()
  const make = <button type="button" className="btn btn-sm push" onClick={startNew}><Plus />New skill</button>
  return (
    <>
      <ListColumn title="Skills" noun="Skills" state={{ phase: state.phase, hasData: state.data !== undefined }} count={skills.length} action={make}>
        {sel.kind === 'new' ? (
          <ItemRow title="New skill" meta="Fill in the form" active onOpen={startNew}><span className="unsaved push">Not created</span></ItemRow>
        ) : null}
        {skills.length === 0 ? (
          <ListEmpty title="No skills of your own yet" text="A skill is a set of written instructions that an agent loads when a task calls for it, such as how to write a commit message.">
            {sel.kind === 'new' ? null : <button type="button" className="btn btn-primary" onClick={startNew}><Plus />Create a skill</button>}
          </ListEmpty>
        ) : groupSkills(skills).map((g) => (
          <Fragment key={g.label ?? ''}>
            {g.label ? <GroupHeading label={g.label} count={g.skills.length} open={!groups.folded(g.label)} onToggle={() => groups.toggle(g.label ?? '')} /> : null}
            {g.label && groups.folded(g.label) ? null : g.skills.map((s) => (
              <ItemRow key={s.id} title={shortName(s)} meta={s.description} active={s === open} onOpen={() => page.selection.choose({ kind: 'item', id: s.id })}>
                {drafts.items[s.id] ? <span className="unsaved push">Unsaved</span> : null}
              </ItemRow>
            ))}
          </Fragment>
        ))}
      </ListColumn>
      {sel.kind === 'new' && state.data !== undefined ? <NewSkillEditor page={page} />
        : open ? <SkillEditor key={open.id} skill={open} page={page} />
        : state.data !== undefined ? <EditorEmpty text="Nothing to edit yet. A new skill opens here." />
        : state.phase === 'failed' ? <EditorLoadFailed what="skills" error={state.error} onRetry={page.list.reload} />
        : <EditorLoading text="Loading skills…" />}
    </>
  )
}
