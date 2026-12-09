import { useEffect, useRef, useState } from 'react'
import { createAction } from '../../core/actions/runner'
import type { Result } from '../../core/api/client'
import type { ConnectionTest, Machine, TestMachineBody } from '../../core/api/machines'
import type { MachineForm, MachinesPage } from '../../core/machines/machines'
import { useStore } from '../bind/core'

/**
 * Test connection: reach the machine and report what was found. Its own action
 * with its own result, never part of Save — a test changes nothing about the
 * machine's settings (the gateway does record the OS it discovers, and the list
 * is re-read afterwards).
 */
export function TestConnection({ page, name, disabled, onTested, body, keyPassphrase, onNeedsPassphrase, autoRun = 0 }: {
  page: MachinesPage; name: string; disabled?: boolean
  /**
   * The fields to reach, when they are not saved yet. The Add machine form
   * tests what is about to be added, not what happens to be on disk.
   */
  body?: TestMachineBody
  /** A passphrase the human just gave for an encrypted key. */
  keyPassphrase?: string
  /**
   * Run the test whenever this changes to a new nonzero value. Used after a
   * passphrase is supplied so the test continues on its own.
   */
  autoRun?: number
  /** Called when the gateway says the key needs a passphrase. */
  onNeedsPassphrase?: () => void
  /** Called with the result so a caller can gate something on success. */
  onTested?: (r: Result<ConnectionTest>) => void
}) {
  // The action is created once, so it must not capture the first render's props:
  // `onTested` closes over the form as it was typed at mount, and a caller that
  // gates on the result would compare against a stale value. Keep the latest in
  // a ref and call through it.
  const latest = useRef({ page, name, body, onTested, keyPassphrase, onNeedsPassphrase })
  latest.current = { page, name, body, onTested, keyPassphrase, onNeedsPassphrase }
  const [test] = useState(() => createAction(async (_arg: undefined) => {
    const { page, name, body, onTested, keyPassphrase, onNeedsPassphrase } = latest.current
    const r = await page.test(name, keyPassphrase, body)
    // An encrypted key with no passphrase is a question, not a failure: say so
    // and let the caller ask, rather than showing the raw refusal.
    if (!r.ok && r.error.code === 'key_passphrase_required') {
      onNeedsPassphrase?.()
      return r
    }
    onTested?.(r)
    return r.ok && r.value.ok ? r : { ok: false as const, error: { kind: 'refused' as const, message: r.ok ? (r.value.error ?? 'The machine did not answer.') : r.error.message } }
  }))
  const state = useStore(test)
  // Run when the caller says to, and only once per value.
  const ranFor = useRef(0)
  useEffect(() => {
    if (autoRun !== 0 && ranFor.current !== autoRun) {
      ranFor.current = autoRun
      void test.start(undefined)
    }
  }, [autoRun, test])
  const busy = state.phase === 'pending'
  return (
    <div className="col-4">
      <div className="row-12">
        <button type="button" className="btn" disabled={disabled || busy} onClick={() => void test.start(undefined)}>
          {busy ? 'Testing…' : 'Test connection'}
        </button>
        <span className="hint" role="status" id={`mTest${name}`}>
          {busy ? 'Reaching the machine. This can take a few seconds.'
            : state.phase === 'done' ? 'The machine answered.'
            : state.phase === 'refused' || state.phase === 'failed' ? `Not connected: ${state.error.message}`
            : state.phase === 'unknown' ? 'No answer in time, so whether it connected is not known.'
            : ''}
        </span>
      </div>
    </div>
  )
}


export function PassphrasePrompt({ busy, onSubmit, onCancel }: {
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


/** The form's text-valued fields. 'key' is excluded: it has its own control. */
type StringField = 'host' | 'user' | 'port' | 'workspace'

/** Host, user, port and workspace: the fields every machine reached over SSH has. */
export function MachineFields({ form, onChange, disabled, onGenerate, portHint = 'The SSH port. Empty means 22.' }: {
  form: MachineForm; onChange: (f: MachineForm) => void; disabled?: boolean
  /** Record that Seal should make a keypair. Always supplied by both editors. */
  onGenerate: () => void
  portHint?: string
}) {
  const text = (id: string, label: string, key: StringField, placeholder: string, hint: string, mono = true) => (
    <div className="field">
      <label htmlFor={id}>{label}</label>
      <input
        id={id} className={mono ? 'input mono' : 'input'} type="text" autoComplete="off" spellCheck={false} placeholder={placeholder}
        value={form[key]} disabled={disabled} aria-describedby={`${id}Hint`} onChange={(e) => onChange({ ...form, [key]: e.target.value })}
        {...(key === 'port' ? { inputMode: 'numeric' as const } : {})}
      />
      <span className="hint" id={`${id}Hint`}>{hint}</span>
    </div>
  )
  return (
    <>
      {text('mHost', 'Host', 'host', 'builder.example.com', 'The name or address Seal reaches it at over SSH. Never this machine itself.')}
      {text('mUser', 'User', 'user', 'seal', 'The user Seal signs in as.')}
      {text('mPort', 'Port', 'port', '22', portHint)}
      {text('mWorkspace', 'Workspace', 'workspace', '/srv/seal/workspace', 'The folder on that machine where sessions keep their files.')}
      <div className="field">
        <label htmlFor="mKey">Key</label>
        <input
          id="mKey" className="input mono" type="text" autoComplete="off" spellCheck={false}
          placeholder="An existing key file, or leave blank to have Seal make one"
          value={form.key} disabled={disabled || form.generateKey}
          aria-describedby="mKeyHint" onChange={(e) => onChange({ ...form, key: e.target.value })}
        />
        <span className="hint" id="mKeyHint">
          {form.generateKey
            ? 'Seal will make a key when you save, and show you its public half to paste into authorized_keys.'
            : <>Name an existing key file to use it, or press Make a key to have Seal create one. A key with a
              passphrase is asked for its passphrase when you save.</>}
        </span>
        <div className="row-12">
          <button type="button" className="btn btn-sm" disabled={disabled} onClick={onGenerate}>Make a key</button>
          {form.generateKey
            ? <button type="button" className="btn btn-sm" disabled={disabled}
                aria-label="Cancel make a key"
                onClick={() => onChange({ ...form, generateKey: false })}>Cancel</button>
            : null}
        </div>
      </div>
    </>
  )
}

/**
 * "Use this machine for new sessions" is its own action with its own
 * result, never part of Save. It can only be turned on: choosing another
 * machine is how it moves.
 */
export function MachineDefault({ machine, onMake }: { machine: Machine; onMake: () => Promise<Result<unknown>> }) {
  const [make] = useState(() => createAction(onMake))
  const state = useStore(make)
  return (
    <div className="col-4">
      <label className="check">
        <input type="checkbox" checked={machine.isDefault} disabled={machine.isDefault || !machine.selectable || state.phase === 'pending'} aria-describedby="mDefHint"
          onChange={() => void make.start(undefined)} />
        Use this machine for new sessions
      </label>
      <span className="hint" id="mDefHint" role="status">
        {state.phase === 'pending' ? 'Changing…'
          : state.phase === 'refused' || state.phase === 'failed' ? `Not changed: ${state.error.message}`
          : state.phase === 'unknown' ? 'No answer from Seal, so it is not known whether this changed. The list was loaded again.'
          : machine.isDefault ? 'New sessions run here unless another machine is chosen for them. To change that, make another machine the default.'
          : !machine.selectable ? 'Seal can’t use this machine, so it can’t be the default.'
          : ''}
      </span>
    </div>
  )
}
