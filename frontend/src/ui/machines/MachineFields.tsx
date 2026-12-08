import { useState } from 'react'
import { createAction } from '../../core/actions/runner'
import type { Result } from '../../core/api/client'
import type { Machine } from '../../core/api/machines'
import type { MachineForm } from '../../core/machines/machines'
import { useStore } from '../bind/core'

/** Host, user, port and workspace: the fields every machine reached over SSH has. */
export function MachineFields({ form, onChange, disabled, onGenerate, portHint = 'The SSH port. Empty means 22.' }: {
  form: MachineForm; onChange: (f: MachineForm) => void; disabled?: boolean
  /** Ask Seal to generate a keypair. Absent where generating makes no sense. */
  onGenerate?: () => void
  portHint?: string
}) {
  const text = (id: string, label: string, key: keyof MachineForm, placeholder: string, hint: string, mono = true) => (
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
          placeholder="An existing key file, or make one" value={form.key} disabled={disabled}
          aria-describedby="mKeyHint" onChange={(e) => onChange({ ...form, key: e.target.value })}
        />
        <span className="hint" id="mKeyHint">
          Name an existing key file to use it, or press Make a key to have Seal create one and show you
          its public half to paste into <span className="mono">authorized_keys</span>. A key with a
          passphrase is asked for its passphrase when you save.
        </span>
        {onGenerate && !disabled
          ? <button type="button" className="btn btn-sm" onClick={onGenerate}>Make a key</button>
          : null}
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
