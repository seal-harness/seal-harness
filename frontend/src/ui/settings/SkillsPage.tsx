import { Fragment, useState } from 'react'
import { listSkills, type Skill } from '../../core/api/skills'
import { createItemList } from '../../core/settings/list'
import { createSelection, shown } from '../../core/settings/selection'
import { groupSkills, shortName } from '../../core/settings/skills'
import { usePorts, useStore } from '../bind/core'
import { ItemRow } from './ItemRow'
import { SkillEditor } from './SkillEditor'
import { EditorEmpty, EditorLoadFailed, EditorLoading, ListColumn, ListEmpty } from './states'

const GROUP = { padding: '12px 16px 4px' }

export function SkillsPage() {
  const ports = usePorts()
  const [list] = useState(() => createItemList(() => listSkills(ports), (s: Skill) => s.id))
  const [selection] = useState(() => createSelection(ports.tabStore, 'skills'))
  const state = useStore(list)
  const chosen = useStore(selection)
  const skills = state.data ?? []
  const sel = shown(chosen, skills.map((s) => s.id))
  const open = sel.kind === 'item' ? skills.find((s) => s.id === sel.id) : undefined
  return (
    <>
      <ListColumn title="Skills" noun="Skills" state={{ phase: state.phase, hasData: state.data !== undefined }} count={skills.length}>
        {skills.length === 0 ? (
          <ListEmpty title="No skills of your own yet" text="A skill is a set of written instructions that an agent loads when a task calls for it, such as how to write a commit message." />
        ) : groupSkills(skills).map((g) => (
          <Fragment key={g.label ?? ''}>
            {g.label ? <div className="subnav-group" style={GROUP}>{g.label}</div> : null}
            {g.skills.map((s) => (
              <ItemRow key={s.id} title={shortName(s)} meta={s.description} active={s === open} onOpen={() => selection.choose({ kind: 'item', id: s.id })} />
            ))}
          </Fragment>
        ))}
      </ListColumn>
      {open ? <SkillEditor key={open.id} skill={open} />
        : state.data !== undefined ? <EditorEmpty text="Nothing to edit yet. A new skill opens here." />
        : state.phase === 'failed' ? <EditorLoadFailed what="skills" error={state.error} onRetry={list.reload} />
        : <EditorLoading text="Loading skills…" />}
    </>
  )
}
