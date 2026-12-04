import { useState } from 'react'
import type { Machine } from '../../core/api/machines'
import { createMachinesPage } from '../../core/machines/machines'
import { shown, type Selection } from '../../core/settings/selection'
import { usePorts, useStore } from '../bind/core'
import { useLayout } from '../shell/layout'
import { Plus, Warn } from '../settings/icons'
import { ItemRow } from '../settings/ItemRow'
import { EditorEmpty, EditorLoadFailed, EditorLoading, ListColumn, ListEmpty } from '../settings/states'
import { TwoSteps } from '../settings/steps'
import { useFollowChanges } from '../settings/useFollowChanges'
import { useLeaveGuard } from '../settings/useLeaveGuard'
import { LocalMachine, MachineEditor } from './MachineEditor'
import { NewMachineEditor } from './NewMachineEditor'

const ROW = { flexDirection: 'row' } as const

/** The row's second line: where the machine is, or why Seal can't use it. */
const meta = (m: Machine) => (m.selectable ? m.summary ?? '' : m.reason ?? 'Seal can’t use this machine.')

/** The machines sessions run on: `local` (this one, when allowed) and the ones reached over SSH. */
export function MachinesPage() {
  const { slim } = useLayout()
  const ports = usePorts()
  const [page] = useState(() => createMachinesPage(ports))
  useFollowChanges('machines', page.list)
  const state = useStore(page.list)
  const chosen = useStore(page.selection)
  const [typed, setTyped] = useState(false)
  useLeaveGuard(typed)
  const machines = state.data ?? []
  const sel = shown(chosen, machines.map((m) => m.name))
  const open = sel.kind === 'item' ? machines.find((m) => m.name === sel.id) : undefined
  const choose = (s: Selection) => {
    if (typed && !window.confirm('Leave without saving? What you typed is not kept.')) return
    setTyped(false)
    page.selection.choose(s)
  }
  const startNew = () => choose({ kind: 'new' })
  const make = <button type="button" className="btn btn-sm push" onClick={startNew}><Plus />Add machine</button>
  return (
    <main className="main" style={slim ? undefined : ROW} aria-label="Machines">
      <TwoSteps label="Machines">
        <ListColumn title="Machines" noun="Machines" state={{ phase: state.phase, hasData: state.data !== undefined }} count={machines.length} action={make}>
          {sel.kind === 'new' ? <ItemRow title="New machine" meta="Fill in the form" active onOpen={startNew}><span className="unsaved push">Not added</span></ItemRow> : null}
          {machines.length === 0 ? (
            <ListEmpty title="No machines yet" text="A machine is a computer Seal reaches over SSH to run a session's commands and files there, away from the machine Seal runs on.">
              {sel.kind === 'new' ? null : <button type="button" className="btn btn-primary" onClick={startNew}><Plus />Add a machine</button>}
            </ListEmpty>
          ) : machines.map((m) => (
            <ItemRow key={m.name} title={m.name} mono meta={meta(m)} active={m === open} onOpen={() => choose({ kind: 'item', id: m.name })}>
              {m.isDefault ? <span className="pill pill-acc push">Default</span> : null}
              {m.selectable ? null : <span className={m.isDefault ? 'pill pill-warn' : 'pill pill-warn push'}><Warn />Unusable</span>}
            </ItemRow>
          ))}
        </ListColumn>
        {sel.kind === 'new' && state.data !== undefined ? <NewMachineEditor page={page} onTyped={setTyped} onCancel={() => choose({ kind: 'none' })} />
          : open?.isLocal ? <LocalMachine machine={open} page={page} />
          : open ? <MachineEditor key={open.name} machine={open} page={page} onTyped={setTyped} />
          : state.data !== undefined ? <EditorEmpty text="Nothing to edit yet. A new machine opens here." />
          : state.phase === 'failed' ? <EditorLoadFailed what="machines" error={state.error} onRetry={page.list.reload} />
          : <EditorLoading text="Loading machines…" />}
      </TwoSteps>
    </main>
  )
}
