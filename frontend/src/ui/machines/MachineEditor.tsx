import { useEffect, useRef, useState } from 'react'
import { createAction } from '../../core/actions/runner'
import type { ApiError } from '../../core/api/client'
import type { Machine, MachineDetail } from '../../core/api/machines'
import { formOfMachine, machineChanged, machineFieldsProblem, type MachineForm, type MachinesPage } from '../../core/machines/machines'
import { usePorts, useStore } from '../bind/core'
import { ConfirmDialog } from '../settings/ConfirmDialog'
import { Warn } from '../settings/icons'
import { SaveFailed, SaveStatus } from '../settings/results'
import { BackToList } from '../settings/steps'
import { MachineDefault, MachineFields, TestConnection } from './MachineFields'

/** The form as far as the list knows it, until the stored machine is read. */
const formOfSummary = (m: Machine): MachineForm => ({
  name: m.name, host: m.host ?? '', user: m.user ?? '', port: m.port ? String(m.port) : '', workspace: m.workspace ?? '', key: '',
})

/**
 * The public half of the key Seal made for this machine. Public data — it is
 * what goes into the machine's `authorized_keys` — so showing it is safe. The
 * private half never leaves the harness, and the passphrase lives in the vault.
 */
/**
 * Asked once, at save time, for the passphrase of an existing encrypted key.
 *
 * The alternative — saving the machine and letting it fail at connect — is
 * exactly the failure #424 was filed about: a machine that silently cannot
 * connect until someone tries to use it. Asking here means the passphrase goes
 * into the vault once and the machine is usable from the moment it is saved.
 *
 * The value is held in local state and handed straight to the save action; it is
 * not part of the machine form, so it is not re-rendered into the page or kept
 * around after the save.
 */
function PassphrasePrompt({ busy, onSubmit, onCancel }: {
  busy: boolean; onSubmit: (pass: string) => void; onCancel: () => void
}) {
  const [pass, setPass] = useState('')
  return (
    <div className="notice" role="dialog" aria-labelledby="mPassTitle">
      <div className="col-4">
        <span className="t-label" id="mPassTitle">This key has a passphrase</span>
        <span className="muted">
          Seal needs it once, to store it in the vault. It is never shown again and never written to disk
          in the clear.
        </span>
        <div className="field">
          <label htmlFor="mPass">Passphrase</label>
          <input
            id="mPass" className="input" type="password" autoComplete="off" value={pass}
            disabled={busy} onChange={(e) => setPass(e.target.value)}
          />
        </div>
        <div className="row-12">
          <button type="button" className="btn btn-primary" disabled={busy || pass === ''} onClick={() => onSubmit(pass)}>
            Save with this passphrase
          </button>
          <button type="button" className="btn" disabled={busy} onClick={onCancel}>Cancel</button>
        </div>
      </div>
    </div>
  )
}

function PublicKey({ pub }: { pub: string }) {
  const [copied, setCopied] = useState(false)
  return (
    <div className="field">
      <label htmlFor="mKeyPub">Public key</label>
      <textarea id="mKeyPub" className="input mono" readOnly rows={3} value={pub} aria-describedby="mKeyPubHint" />
      <div className="row-12">
        <button
          type="button" className="btn btn-sm"
          onClick={() => {
            void navigator.clipboard?.writeText(pub).then(() => {
              setCopied(true)
              setTimeout(() => setCopied(false), 2000)
            })
          }}
        >
          {copied ? 'Copied' : 'Copy'}
        </button>
        <span className="hint" id="mKeyPubHint" role="status">
          {copied
            ? 'Copied. Paste it into this machine’s ~/.ssh/authorized_keys.'
            : 'Add this line to the machine’s ~/.ssh/authorized_keys. Seal keeps the private half.'}
        </span>
      </div>
    </div>
  )
}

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
    onTyped(stored !== null && machineChanged(stored, f))
  }
  const reset = (d: MachineDetail) => {
    edited.current = false
    setStored(d)
    setForm(formOfMachine(d))
    onTyped(false)
  }
  const [at, setAt] = useState(0)
  // Set when Seal refuses the save because an encrypted key needs a passphrase.
  const [passphraseAsked, setPassphraseAsked] = useState(false)
  const [asking, setAsking] = useState(false)
  const [save] = useState(() => createAction(async (f: MachineForm) => {
    const r = await page.save(m.name, f, f.keyPassphrase)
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
  const problem = machineFieldsProblem(form)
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
          <MachineFields
            form={form} onChange={edit} disabled={stored === null}
            portHint="The SSH port. Left empty, the stored port stays."
            onGenerate={() => {
              // Marks the form, it does not save: generating replaces whatever
              // key is stored, so it goes through the ordinary Save changes
              // path where the operator can still back out with Revert.
              edited.current = true
              const f = { ...form, key: '', generateKey: true }
              setForm(f)
              // The form is disabled until the stored machine is read, so the
              // button cannot be pressed before this exists.
              if (stored) onTyped(machineChanged(stored, f))
            }}
          />
          {stored?.keyPublic ? <PublicKey pub={stored.keyPublic} /> : null}
          <TestConnection page={page} name={m.name} disabled={stored === null} />
          <MachineDefault machine={m} onMake={() => page.makeDefault(m.name)} />
        </div>
      </div>
      {passphraseAsked ? (
        <div className="editor-notice">
        <PassphrasePrompt
          busy={saving.phase === 'pending'}
          onCancel={() => setPassphraseAsked(false)}
          onSubmit={(pass) => {
            setPassphraseAsked(false)
            void save.start({ ...form, keyPassphrase: pass } as MachineForm)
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
