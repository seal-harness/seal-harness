import { useState } from 'react'
import type { NewMachineBody } from '../../core/api/machines'
import { createAction } from '../../core/actions/runner'
import { emptyMachineForm, newMachineProblem, type MachineForm, type MachinesPage } from '../../core/machines/machines'
import { usePorts, useStore } from '../bind/core'
import { SaveFailed, SaveStatus } from '../settings/results'
import { BackToList } from '../settings/steps'
import { MachineFields, TestConnection } from './MachineFields'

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
  // A machine may only be added once Seal has actually reached it. This is the
  // one place the rule lives: `tested` is the name the last successful test ran
  // against, so editing anything that a test depends on withdraws the pass
  // rather than letting a stale pass stand for a machine that has since changed.
  //
  // The pass is bound to everything a reachability test depends on (name, host,
  // user, port, workspace, key), so changing any of them withdraws it. A stale
  // pass that still enabled Add machine would defeat the point.
  const probeKey = JSON.stringify([form.name.trim(), form.host.trim(), form.user.trim(), form.port.trim(), form.workspace.trim(), form.key.trim(), form.generateKey ?? false])
  const [tested, setTested] = useState<string | null>(null)
  const edit = (f: MachineForm) => {
    setForm(f)
    onTyped(Object.values(f).some((v) => v !== ''))
  }
  const problem = newMachineProblem(form, (list.data ?? []).map((m) => m.name))
  const mustTest = tested !== probeKey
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
          <TestConnection
            page={page} name={form.name.trim()} disabled={problem !== null}
            body={unsavedBody(form)}
            onTested={(r) => setTested(r.ok ? probeKey : null)}
          />
          <p className="t-meta">The first time a session uses the machine, Seal asks you to trust its host key.</p>
        </div>
      </div>
      <SaveFailed state={adding} at={at} title="The machine was not added" revert={false} again="press Add machine again" />
      <div className="editor-actions">
        <div className="editor-status" role="status">
          {adding.phase === 'pending' || adding.phase === 'unknown' ? <SaveStatus state={adding} at={at} what="the machine" />
            : <span className="hint" id="whyNot">{problem ?? (mustTest ? 'Test the connection first: Seal will only add a machine it can reach.' : 'Nothing is stored until you add it.')}</span>}
        </div>
        <button type="button" className="btn btn-primary" disabled={problem !== null || mustTest || adding.phase === 'pending'} aria-describedby="whyNot" onClick={() => void add.start(form)}>Add machine</button>
        <button type="button" className="btn" onClick={onCancel}>Cancel</button>
      </div>
    </div>
  )
}

/** The fields to test before this machine has been saved. */
function unsavedBody(f: MachineForm): NewMachineBody & { name: string } {
  const port = f.port.trim()
  return {
    name: f.name.trim(), host: f.host.trim(), user: f.user.trim(),
    ...(port ? { port: Number(port) } : {}), workspace: f.workspace.trim(),
    // An explicit empty key means "Seal will make one". It has to survive here
    // too, or a machine set to generate is tested with no key and then added
    // with one — testing something other than what is about to be created.
    ...(f.generateKey ? { key: '' } : f.key.trim() ? { key: f.key.trim() } : {}),
  }
}
