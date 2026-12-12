import { useEffect, useRef, useState } from 'react'
import { createAction } from '../../core/actions/runner'
import type { ApiError } from '../../core/api/client'
import type { HostKeyInfo, KeyPassphraseSource, Machine, MachineDetail } from '../../core/api/machines'
import { editorTestBody, formOfMachine, machineAuthProblem, machineChanged, machineFieldsProblem, MUST_TEST, type MachineForm, type MachinesPage } from '../../core/machines/machines'
import { usePorts, useStore } from '../bind/core'
import { ConfirmDialog } from '../settings/ConfirmDialog'
import { Warn } from '../settings/icons'
import { SaveFailed, SaveStatus } from '../settings/results'
import { BackToList } from '../settings/steps'
import { HostKeyPrompt, MachineDefault, MachineFields, SshAuthentication, TestConnection } from './MachineFields'

/** The form as far as the list knows it, until the stored machine is read. */
const formOfSummary = (m: Machine): MachineForm => ({
  name: m.name, host: m.host ?? '', user: m.user ?? '', port: m.port ? String(m.port) : '', workspace: m.workspace ?? '', key: '',
  auth: 'key', keySealOwned: false, keyAlgorithm: null, pendingKey: null, password: '', passwordRevision: 0, clearKey: false,
})

function Unusable({ reason }: { reason: string | null }) {
  return (
    <div className="notice" role="status">
      <span className="warn" role="img" aria-label="Attention" style={{ display: 'flex', height: 20, alignItems: 'center' }}><Warn /></span>
      <div className="col-4">
        <span className="t-label">Seal can’t use this machine</span>
        <span className="muted">{reason ?? 'Its settings are not complete.'} Sessions can’t run on it until this is fixed.</span>
      </div>
    </div>
  )
}

/** `local`: the machine Seal itself runs on. Nothing to set; it can only be made the default. */
export function LocalMachine({ machine, page }: { machine: Machine; page: MachinesPage }) {
  return (
    <div className="editor">
      <div className="page-head"><BackToList /><h2 className="t-head mono">{machine.name}</h2><span className="pill">This machine</span></div>
      <div className="editor-body">
        <div className="editor-form">
          <p className="muted">Sessions on <span className="mono">local</span> run their commands on the machine Seal itself runs on. It has no address, user or workspace to set, and it can’t be deleted.</p>
          <MachineDefault machine={machine} onMake={() => page.makeDefault(machine.name)} />
        </div>
      </div>
    </div>
  )
}

/** One machine reached over SSH. Its name stays; everything else can change. */
export function MachineEditor({ machine: m, page, onTyped }: { machine: Machine; page: MachinesPage; onTyped: (typed: boolean) => void }) {
  const ports = usePorts()
  const secrets = useStore(page.secretNames)
  const [stored, setStored] = useState<MachineDetail | null>(null)
  const [readError, setReadError] = useState<ApiError | null>(null)
  const [form, setForm] = useState<MachineForm>(() => formOfSummary(m))
  // Whether the person typed since the form was last filled from Seal.
  const edited = useRef(false)
  const [reads, setReads] = useState(0)
  // Read the stored machine again whenever the list changes, and fill the form while nothing is typed.
  useEffect(() => {
    let current = true
    void page.detail(m.name).then((r) => {
      if (!current) return
      if (!r.ok) { setReadError(r.error); return }
      setReadError(null)
      setStored(r.value)
      if (!edited.current) setForm(formOfMachine(r.value))
    })
    return () => { current = false }
  }, [page, m, reads])
  const changed = stored !== null && machineChanged(stored, form)
  // Without a default, Seal starts new sessions on local, when it may.
  const localUsable = (useStore(page.list).data ?? []).some((x) => x.isLocal && x.selectable)
  const edit = (f: MachineForm) => {
    edited.current = true
    setForm(f)
    // The old fingerprint belongs to the old host.
    if (f.host !== form.host) setConfirmHostKey(undefined)
    onTyped(stored !== null && machineChanged(stored, f))
  }
  const reset = (d: MachineDetail) => {
    edited.current = false
    setStored(d)
    setForm(formOfMachine(d))
    setTestedAuth(null)
    onTyped(false)
  }
  const [at, setAt] = useState(0)
  // Set when Seal refuses the save because an encrypted key needs a passphrase.
  const [passphraseAsked, setPassphraseAsked] = useState(false)
  // Read the stored secret names only when the prompt appears; an ordinary
  // form load touches nothing.
  useEffect(() => { if (passphraseAsked) page.loadSecretNames() }, [passphraseAsked, page])
  // The probe a successful Test covered. Any change to the connection fields
  // withdraws the pass, so a differently-typed password cannot ride it.
  const [testedAuth, setTestedAuth] = useState<string | null>(null)
  const [testRetry, setTestRetry] = useState(0)
  const [hostKeyAsk, setHostKeyAsk] = useState<HostKeyInfo | null>(null)
  const [confirmHostKey, setConfirmHostKey] = useState<string | undefined>(undefined)
  const [asking, setAsking] = useState(false)
  const [save] = useState(() => createAction(async (f: MachineForm) => {
    const r = await page.save(m.name, f)
    setAt(ports.clock.now())
    if (r.ok) { reset(r.value); return r }
    // Seal refuses an encrypted key with no passphrase. That is a question for
    // the human, not an error: ask, then retry with the answer. The test is on
    // the error CODE, not on an English sentence — a message-based match would
    // silently stop working the first time anyone reworded the refusal.
    if (r.error.code === 'key_passphrase_required') setPassphraseAsked(true)
    return r
  }))
  const [remove] = useState(() => createAction(async () => {
    const r = await page.remove(m.name)
    setAt(ports.clock.now())
    setAsking(false)
    if (r.ok) onTyped(false)
    return r
  }))
  const saving = useStore(save)
  const removing = useStore(remove)
  const passwordSet = stored?.passwordSet ?? false
  const authProbe = JSON.stringify([
    form.host.trim(), form.user.trim(), form.port.trim(), form.auth, form.key.trim(),
    form.pendingKey?.token ?? '', form.password !== '', form.passwordRevision, form.clearKey,
  ])
  const storedProbe = stored === null ? '' : JSON.stringify([
    stored.host, stored.user, String(stored.port), stored.auth === 'password' ? 'password' : 'key',
    (stored.key ?? '').trim(), '', false, 0, false,
  ])
  const authChanged = stored !== null && authProbe !== storedProbe
  const mustTest = authChanged && testedAuth !== authProbe
  const problem = machineFieldsProblem(form) ?? machineAuthProblem(form, passwordSet) ?? (mustTest ? MUST_TEST : null)
  return (
    <div className="editor">
      <div className="page-head">
        <BackToList />
        <h2 className="t-head mono">{m.name}</h2>
        {m.isDefault ? <span className="pill pill-acc">Default</span> : null}
        {changed ? <span className="unsaved">Unsaved</span> : null}
      </div>
      <div className="editor-body">
        <div className="editor-form">
          {m.selectable ? null : <Unusable reason={m.reason} />}
          {stored?.os
            ? <div className="field">
                <span className="t-label">Operating system</span>
                <span className="muted mono">{stored.os}</span>
                <span className="hint">Found by Test connection. Seal records it so it can be used without asking the machine again.</span>
              </div>
            : null}
          {readError ? (
            <div className="row-12" role="alert">
              <span className="bad">Its settings could not be read: {readError.message}</span>
              <button type="button" className="btn btn-sm" onClick={() => setReads((n) => n + 1)}>Try again</button>
            </div>
          ) : null}
          <div className="field">
            <label htmlFor="mName">Name</label>
            <input id="mName" className="input mono" type="text" value={m.name} readOnly aria-describedby="mNameHint" />
            <span className="hint" id="mNameHint">Names can’t be changed. To rename, add a new machine and delete this one.</span>
          </div>
          <MachineFields form={form} onChange={edit} disabled={stored === null}
            portHint="The SSH port. Left empty, the stored port stays." />
          <SshAuthentication
            page={page} name={m.name} form={form} onChange={edit} disabled={stored === null}
            existing passwordSet={passwordSet} canCreateKey={stored !== null}
            needsPassphrase={passphraseAsked} passphraseBusy={saving.phase === 'pending'} secrets={secrets}
            onCancelPassphrase={() => setPassphraseAsked(false)}
            onSubmitPassphrase={(source: KeyPassphraseSource) => {
              setPassphraseAsked(false)
              void save.start({ ...form, keyPassphrase: source })
            }}
          />
          <TestConnection
            page={page} name={m.name}
            disabled={stored === null || machineFieldsProblem(form) !== null || machineAuthProblem(form, passwordSet) !== null}
            body={editorTestBody(form)}
            confirmHostKey={confirmHostKey}
            autoRun={testRetry}
            onNeedsPassphrase={() => setPassphraseAsked(true)}
            onNeedsHostKey={(info) => { setHostKeyAsk(info); setConfirmHostKey(undefined) }}
            onTested={(r) => setTestedAuth(r.ok && r.value.ok ? authProbe : null)}
          />
          <MachineDefault machine={m} onMake={() => page.makeDefault(m.name)} />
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
      <SaveFailed state={saving} at={at} />
      <SaveFailed state={removing} at={at} title="The machine was not deleted" revert={false} />
      <div className="editor-actions">
        <div className="editor-status" role="status">
          {saving.phase === 'pending' || saving.phase === 'unknown' || (saving.phase === 'done' && !changed)
            ? <SaveStatus state={saving} at={at} what="the change" />
            : <span className="hint">{stored === null ? 'Reading its settings…' : changed ? problem ?? 'Nothing is stored until you press Save changes.' : ''}</span>}
        </div>
        <button type="button" className="btn btn-primary" disabled={!changed || problem !== null || saving.phase === 'pending'} onClick={() => void save.start(form)}>Save changes</button>
        {changed && stored ? <button type="button" className="btn" onClick={() => reset(stored)}>Revert</button> : null}
        <button type="button" className="btn btn-danger push" onClick={() => setAsking(true)}>Delete machine</button>
      </div>
      {asking ? (
        <ConfirmDialog title={<>Delete <span className="mono">{m.name}</span>?</>} confirm="Delete machine" busy={removing.phase === 'pending'}
          onConfirm={() => void remove.start(undefined)} onCancel={() => setAsking(false)}>
          <p className="muted">Seal forgets this machine. Nothing on the machine itself is touched.</p>
          <ul className="muted" style={{ paddingLeft: 20 }}>
            <li>Sessions that run on it can no longer reach it.</li>
            {m.isDefault ? <li>It is the default now. {localUsable ? <>After deleting, new sessions run on <span className="mono">local</span>.</> : 'After deleting, no machine is the default.'}</li> : null}
            <li>This can’t be undone. To use the machine again, add it again.</li>
          </ul>
        </ConfirmDialog>
      ) : null}
    </div>
  )
}
