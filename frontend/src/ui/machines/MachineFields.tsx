import { useRef, useState } from 'react'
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
export function TestConnection({ page, name, disabled, onTested, body }: {
  page: MachinesPage; name: string; disabled?: boolean
  /**
   * The fields to reach, when they are not saved yet. The Add machine form
   * tests what is about to be added, not what happens to be on disk.
   */
  body?: TestMachineBody
  /** Called with the result so a caller can gate something on success. */
  onTested?: (r: Result<ConnectionTest>) => void
}) {
  // The action is created once, so it must not capture the first render's props:
  // `onTested` closes over the form as it was typed at mount, and a caller that
  // gates on the result would compare against a stale value. Keep the latest in
  // a ref and call through it.
  const latest = useRef({ page, name, body, onTested })
  latest.current = { page, name, body, onTested }
  const [test] = useState(() => createAction(async (_arg: undefined) => {
    const { page, name, body, onTested } = latest.current
    const r = await page.test(name, undefined, body)
    onTested?.(r)
    return r.ok && r.value.ok ? r : { ok: false as const, error: { kind: 'refused' as const, message: r.ok ? (r.value.error ?? 'The machine did not answer.') : r.error.message } }
  }))
  const state = useStore(test)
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
