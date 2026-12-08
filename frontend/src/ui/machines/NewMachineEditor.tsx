import { useState } from 'react'
import { createAction } from '../../core/actions/runner'
import { emptyMachineForm, newMachineProblem, type MachineForm, type MachinesPage } from '../../core/machines/machines'
import { usePorts, useStore } from '../bind/core'
import { SaveFailed, SaveStatus } from '../settings/results'
import { BackToList } from '../settings/steps'
import { MachineFields } from './MachineFields'

/** The Add machine form. */
export function NewMachineEditor({ page, onTyped, onCancel }: { page: MachinesPage; onTyped: (typed: boolean) => void; onCancel: () => void }) {
  const ports = usePorts()
  const list = useStore(page.list)
  const [form, setForm] = useState<MachineForm>(emptyMachineForm)
  const [at, setAt] = useState(0)
  const [add] = useState(() => createAction(async (f: MachineForm) => {
    const r = await page.create(f)
    setAt(ports.clock.now())
    if (r.ok) onTyped(false)
    return r
  }))
  const adding = useStore(add)
  const edit = (f: MachineForm) => {
    setForm(f)
    onTyped(Object.values(f).some((v) => v !== ''))
  }
  const problem = newMachineProblem(form, (list.data ?? []).map((m) => m.name))
  return (
    <div className="editor">
      <div className="page-head"><BackToList /><h2 className="t-head">Add machine</h2></div>
      <div className="editor-body">
        <div className="editor-form">
          <div className="field">
            <label htmlFor="mName">Name</label>
            <input id="mName" className="input mono" type="text" autoComplete="off" spellCheck={false} placeholder="linux-builder" value={form.name}
              onChange={(e) => edit({ ...form, name: e.target.value })} aria-describedby="mNameHint" />
            <span className="hint" id="mNameHint">Letters, digits, dots, dashes and underscores; not “local”. Sessions are started on it by this name, and it can’t be changed later.</span>
          </div>
          <MachineFields
            form={form} onChange={edit}
            onGenerate={() => edit({ ...form, key: '', generateKey: true })}
          />
          <p className="t-meta">The first time a session uses the machine, Seal asks you to trust its host key.</p>
        </div>
      </div>
      <SaveFailed state={adding} at={at} title="The machine was not added" revert={false} again="press Add machine again" />
      <div className="editor-actions">
        <div className="editor-status" role="status">
          {adding.phase === 'pending' || adding.phase === 'unknown' ? <SaveStatus state={adding} at={at} what="the machine" />
            : <span className="hint" id="whyNot">{problem ?? 'Nothing is stored until you add it.'}</span>}
        </div>
        <button type="button" className="btn btn-primary" disabled={problem !== null || adding.phase === 'pending'} aria-describedby="whyNot" onClick={() => void add.start(form)}>Add machine</button>
        <button type="button" className="btn" onClick={onCancel}>Cancel</button>
      </div>
    </div>
  )
}
