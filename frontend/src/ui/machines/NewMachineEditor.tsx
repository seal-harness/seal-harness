import { useEffect, useState } from 'react'
import { createAction } from '../../core/actions/runner'
import { authField, machineFieldsProblem, MUST_TEST, type MachineForm, type MachinesPage } from '../../core/machines/machines'
import { usePorts, useStore } from '../bind/core'
import { SaveFailed, SaveStatus } from '../settings/results'
import { BackToList } from '../settings/steps'
import { HostKeyPrompt, MachineFields, SshAuthentication, TestConnection } from './MachineFields'
import { useAddMachineForm } from './useAddMachineForm'

/** The Add machine form (Settings › Machines). */
export function NewMachineEditor({ page, onTyped, onCancel }: { page: MachinesPage; onTyped: (typed: boolean) => void; onCancel: () => void }) {
  const ports = usePorts()
  const list = useStore(page.list)
  const secrets = useStore(page.secretNames)
  const taken = (list.data ?? []).map((m) => m.name)
  const a = useAddMachineForm({
    create: (f) => page.create(f),
    createPendingKey: page.createPendingKey, discardPendingKey: page.discardPendingKey,
    classifyKey: page.classifyKey, test: page.test,
  }, taken, onTyped)
  const [at, setAt] = useState(0)
  const [add] = useState(() => createAction(async (f: MachineForm) => {
    const r = await page.create(f)
    setAt(ports.clock.now())
    if (r.ok) onTyped(false)
    return r
  }))
  const adding = useStore(add)
  const { form, edit, problem, mustTest } = a
  // The prompt can offer a passphrase already in the vault. Read the names only
  // when the prompt actually appears, so an ordinary form load touches nothing.
  useEffect(() => { if (a.askingPass) page.loadSecretNames() }, [a.askingPass, page])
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
          <MachineFields form={form} onChange={edit} />
          <SshAuthentication
            page={page} name={form.name.trim()} form={form} onChange={edit}
            existing={false} passwordSet={false}
            canCreateKey={form.name.trim() !== '' && machineFieldsProblem(form) === null}
            needsPassphrase={a.askingPass} passphraseBusy={false} secrets={secrets}
            onCancelPassphrase={() => a.setAskingPass(false)}
            onSubmitPassphrase={a.answerPassphrase}
          />
          <TestConnection
            key={a.testRetry}
            page={page} name={form.name.trim()} disabled={problem !== null}
            body={unsavedBody(form)}
            keyPassphrase={a.keyPass}
            confirmHostKey={a.confirmHostKey}
            autoRun={a.testRetry}
            onNeedsPassphrase={() => a.setAskingPass(true)}
            onNeedsHostKey={a.askHostKey}
            onTested={(r) => a.onTested(r.ok)}
          />
        </div>
      </div>
      {a.hostKeyAsk ? (
        <div className="editor-notice">
          <HostKeyPrompt
            info={a.hostKeyAsk} busy={false}
            onCancel={() => a.setHostKeyAsk(null)}
            onConfirm={() => { if (a.hostKeyAsk) a.confirmHost(a.hostKeyAsk.fingerprint) }}
          />
        </div>
      ) : null}
      <SaveFailed state={adding} at={at} title="The machine was not added" revert={false} again="press Add machine again" />
      <div className="editor-actions">
        <div className="editor-status" role="status">
          {adding.phase === 'pending' || adding.phase === 'unknown' ? <SaveStatus state={adding} at={at} what="the machine" />
            : <span className="hint" id="whyNot">{problem ?? (mustTest ? MUST_TEST : 'Nothing is stored until you add it.')}</span>}
        </div>
        <button type="button" className="btn btn-primary" disabled={problem !== null || mustTest || adding.phase === 'pending'} aria-describedby="whyNot" onClick={() => void add.start(form)}>Add machine</button>
        <button type="button" className="btn" onClick={onCancel}>Cancel</button>
      </div>
    </div>
  )
}

/** The fields to test before this machine has been saved. */
function unsavedBody(f: MachineForm) {
  const port = f.port.trim()
  return {
    name: f.name.trim(), host: f.host.trim(), user: f.user.trim(),
    ...(port ? { port: Number(port) } : {}), workspace: f.workspace.trim(),
    ...authField(f),
  }
}
