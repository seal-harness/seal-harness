import { useEffect, useState } from 'react'
import type { HostKeyInfo, KeyPassphraseSource, NewMachineBody } from '../../core/api/machines'
import { createAction } from '../../core/actions/runner'
import { authField, emptyMachineForm, machineAuthProblem, machineFieldsProblem, MUST_TEST, newMachineProblem, type MachineForm, type MachinesPage } from '../../core/machines/machines'
import { usePorts, useStore } from '../bind/core'
import { SaveFailed, SaveStatus } from '../settings/results'
import { BackToList } from '../settings/steps'
import { HostKeyPrompt, MachineFields, SshAuthentication, TestConnection } from './MachineFields'

/** The Add machine form. */
export function NewMachineEditor({ page, onTyped, onCancel }: { page: MachinesPage; onTyped: (typed: boolean) => void; onCancel: () => void }) {
  const ports = usePorts()
  const list = useStore(page.list)
  const secrets = useStore(page.secretNames)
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
  const probeKey = JSON.stringify([
    form.name.trim(), form.host.trim(), form.user.trim(), form.port.trim(), form.workspace.trim(),
    form.auth, form.key.trim(), form.pendingKey?.token ?? '', form.password !== '',
    form.passwordRevision, form.clearKey,
  ])
  const [tested, setTested] = useState<string | null>(null)
  // A passphrase the human gave for this encrypted key. Held here rather than in
  // the form so it is not re-rendered into the page, and passed to the test so
  // answering the prompt retries immediately instead of leaving them stuck.
  const [keyPass, setKeyPass] = useState<KeyPassphraseSource | undefined>(undefined)
  const [askingPass, setAskingPass] = useState(false)
  // The prompt can offer a passphrase already in the vault. Read the names only
  // when the prompt actually appears, so an ordinary form load touches nothing.
  useEffect(() => { if (askingPass) page.loadSecretNames() }, [askingPass, page])
  // Bumped when a passphrase arrives. Passed to the test as a prop so the test
  // re-runs by itself: leaving the operator to press Test connection again, with
  // nothing on screen saying their answer was accepted, is the dead end this
  // whole flow exists to remove.
  const [testRetry, setTestRetry] = useState(0)
  // An unpinned host key is a question for the human: show its fingerprint,
  // then retry the test with the confirmation that pins it.
  const [hostKeyAsk, setHostKeyAsk] = useState<HostKeyInfo | null>(null)
  const [confirmHostKey, setConfirmHostKey] = useState<string | undefined>(undefined)
  const edit = (f: MachineForm) => {
    setForm(f)
    // A different key or auth mode means a different passphrase; asking again
    // is honest. A different host means the old fingerprint is not this host's.
    if (f.key !== form.key || f.auth !== form.auth) setKeyPass(undefined)
    if (f.host !== form.host) setConfirmHostKey(undefined)
    onTyped(f.name !== '' || f.host !== '' || f.user !== '' || f.workspace !== '')
  }
  const problem = newMachineProblem(form, (list.data ?? []).map((m) => m.name))
    ?? machineAuthProblem(form, false)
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
          <MachineFields form={form} onChange={edit} />
          <SshAuthentication
            page={page} name={form.name.trim()} form={form} onChange={edit}
            existing={false} passwordSet={false}
            canCreateKey={form.name.trim() !== '' && machineFieldsProblem(form) === null}
            needsPassphrase={askingPass} passphraseBusy={false} secrets={secrets}
            onCancelPassphrase={() => setAskingPass(false)}
            onSubmitPassphrase={(source) => {
              setAskingPass(false)
              setKeyPass(source)
              setTestRetry((n) => n + 1)
            }}
          />
          <TestConnection
            key={testRetry}
            page={page} name={form.name.trim()} disabled={problem !== null}
            body={unsavedBody(form)}
            keyPassphrase={keyPass}
            confirmHostKey={confirmHostKey}
            autoRun={testRetry}
            onNeedsPassphrase={() => setAskingPass(true)}
            onNeedsHostKey={(info) => { setHostKeyAsk(info); setConfirmHostKey(undefined) }}
            onTested={(r) => setTested(r.ok ? probeKey : null)}
          />
        </div>
      </div>
      {hostKeyAsk ? (
        <div className="editor-notice">
          <HostKeyPrompt
            info={hostKeyAsk} busy={false}
            onCancel={() => setHostKeyAsk(null)}
            onConfirm={() => {
              setConfirmHostKey(hostKeyAsk.fingerprint)
              setHostKeyAsk(null)
              setTestRetry((n) => n + 1)
            }}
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
function unsavedBody(f: MachineForm): NewMachineBody & { name: string } {
  const port = f.port.trim()
  return {
    name: f.name.trim(), host: f.host.trim(), user: f.user.trim(),
    ...(port ? { port: Number(port) } : {}), workspace: f.workspace.trim(),
    ...authField(f),
  }
}
