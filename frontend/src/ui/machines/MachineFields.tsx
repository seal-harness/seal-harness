import { useEffect, useRef, useState } from 'react'
import { createAction } from '../../core/actions/runner'
import type { Result } from '../../core/api/client'
import type { ConnectionTest, HostKeyInfo, KeyPassphraseSource, Machine, NewMachineBody, TestMachineBody } from '../../core/api/machines'
import { authField, type AuthMode, type MachineForm } from '../../core/machines/machines'
import type { MachineCreateApi } from './useAddMachineForm'
import { useStore } from '../bind/core'

/**
 * Test connection: reach the machine and report what was found. Its own action
 * with its own result, never part of Save — a test changes nothing about the
 * machine's settings (the gateway does record the OS it discovers, and the list
 * is re-read afterwards).
 */
export function TestConnection({ page, name, disabled, onTested, body, keyPassphrase, onNeedsPassphrase, onNeedsHostKey, confirmHostKey, autoRun = 0 }: {
  page: MachineCreateApi; name: string; disabled?: boolean
  /** The fingerprint the operator just confirmed; pins it and retries. */
  confirmHostKey?: string
  /** Called when the host key is unpinned; show the fingerprint for confirmation. */
  onNeedsHostKey?: (info: HostKeyInfo) => void
  /**
   * The fields to reach, when they are not saved yet. The Add machine form
   * tests what is about to be added, not what happens to be on disk.
   */
  body?: TestMachineBody
  /** A passphrase the human just gave for an encrypted key. */
  keyPassphrase?: KeyPassphraseSource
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
  const latest = useRef({ page, name, body, onTested, keyPassphrase, onNeedsPassphrase, onNeedsHostKey, confirmHostKey })
  latest.current = { page, name, body, onTested, keyPassphrase, onNeedsPassphrase, onNeedsHostKey, confirmHostKey }
  const [test] = useState(() => createAction(async (_arg: undefined) => {
    const { page, name, body, onTested, keyPassphrase, onNeedsPassphrase, onNeedsHostKey, confirmHostKey } = latest.current
    const probeBody = confirmHostKey ? { ...body, confirm_host_key: confirmHostKey } : body
    const r = await page.test(name, keyPassphrase, probeBody)
    // An encrypted key with no passphrase is a question, not a failure: say so
    // and let the caller ask, rather than showing the raw refusal.
    if (!r.ok && r.error.code === 'key_passphrase_required') {
      onNeedsPassphrase?.()
      return r
    }
    // An unpinned host key is a fingerprint question for the human. Only after
    // they confirm it does a retry pin it, so a Test button never trusts a
    // machine silently.
    if (r.ok && r.value.hostKey) {
      onNeedsHostKey?.(r.value.hostKey)
      return { ok: false as const, error: { kind: 'refused' as const, message: 'Confirm the host key to continue.' } }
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


/**
 * The fingerprint of an unpinned host key. Trust is a human decision: show the
 * whole SHA256 fingerprint and continue only after they compare it with the
 * machine's own `ssh-keygen -lf` output.
 */
export function HostKeyPrompt({ info, busy, onConfirm, onCancel }: {
  info: HostKeyInfo; busy: boolean; onConfirm: () => void; onCancel: () => void
}) {
  // Bringing the prompt into view: it is below the form that asked for it, so
  // without this a person who pressed Test connection sees nothing change on
  // a tall page. On mount, because the prompt appears only after the test.
  const box = useRef<HTMLDivElement>(null)
  useEffect(() => { box.current?.scrollIntoView?.({ block: 'nearest' }) }, [])
  return (
    <div className="notice" role="dialog" aria-labelledby="mHostKeyTitle" ref={box}>
      <div className="col-4">
        <span className="t-label" id="mHostKeyTitle">Confirm this machine’s host key</span>
        <span className="muted">
          Seal has not seen <span className="mono">{info.host}</span> before. Compare this fingerprint with
          the machine’s own <span className="mono">ssh-keygen -lf /etc/ssh/ssh_host_*_key.pub</span>
          {' '}before you trust it.
        </span>
        <span className="mono" id="mHostKeyFingerprint" role="status">{info.fingerprint}</span>
        <div className="row-12">
          <button type="button" className="btn btn-primary" disabled={busy} onClick={onConfirm}>
            Trust this key and continue
          </button>
          <button type="button" className="btn" disabled={busy} onClick={onCancel}>Cancel</button>
        </div>
      </div>
    </div>
  )
}


export function PassphrasePrompt({ busy, secrets, onSubmit, onCancel }: {
  busy: boolean
  /** Names already in the vault, offered instead of typing a passphrase again. */
  secrets: readonly string[]
  onSubmit: (source: KeyPassphraseSource) => void
  onCancel: () => void
}) {
  // '' means type a new passphrase; any other value names a stored secret.
  const [source, setSource] = useState('')
  const [pass, setPass] = useState('')
  const typed = source === ''
  return (
    <div className="notice" role="dialog" aria-labelledby="mPassTitle">
      <div className="col">
        <span className="t-label" id="mPassTitle">This key has a passphrase</span>
        <span className="muted">
          Seal needs it once, to store it in the vault. It is never shown again and never written to disk
          in the clear.{secrets.length > 0 ? ' A passphrase already in the vault can be used by name.' : ''}
        </span>
        {secrets.length > 0 ? (
          <div className="field">
            <label htmlFor="mPassSource">Where the passphrase comes from</label>
            <select id="mPassSource" className="select" value={source} disabled={busy} onChange={(e) => setSource(e.target.value)}>
              <option value="">Enter a new passphrase</option>
              {secrets.map((name) => <option key={name} value={name}>Use the stored secret {name}</option>)}
            </select>
          </div>
        ) : null}
        {typed ? (
          <div className="field">
            <label htmlFor="mPass">Passphrase</label>
            <input
              id="mPass" className="input" type="password" autoComplete="off" value={pass}
              disabled={busy} onChange={(e) => setPass(e.target.value)}
            />
          </div>
        ) : null}
        <div className="row-12" style={{ marginTop: 12 }}>
          <button type="button" className="btn btn-primary" disabled={busy || (typed && pass === '')}
            onClick={() => onSubmit(typed ? { kind: 'passphrase', value: pass } : { kind: 'secret', name: source })}>
            {typed ? 'Save with this passphrase' : 'Use this stored secret'}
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
export function MachineFields({ form, onChange, disabled, portHint = 'The SSH port. Empty means 22.' }: {
  form: MachineForm; onChange: (f: MachineForm) => void; disabled?: boolean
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
    </>
  )
}

/** The exact words the UI uses for the algorithm advice. */
export const ED25519_WARNING =
  'This is an ed25519 key, which Seal does not consider secure. Use an ecdsa-sha2-nistp384 key instead.'

/**
 * The three authentication tabs. One tabpanel follows the selected tab; the
 * fields of the other tabs are not rendered at all. Pending keys are minted by
 * the server and held by its token until Save promotes them.
 */
export function SshAuthentication({ page, name, form, onChange, disabled, existing, passwordSet, canCreateKey, needsPassphrase, secrets, onSubmitPassphrase, onCancelPassphrase, passphraseBusy }: {
  page: MachineCreateApi; name: string; form: MachineForm; onChange: (f: MachineForm) => void
  disabled?: boolean; existing: boolean; passwordSet: boolean; canCreateKey: boolean
  needsPassphrase?: boolean
  /** Stored secret names, offered when a key asks for its passphrase. */
  secrets: readonly string[]
  onSubmitPassphrase?: (source: KeyPassphraseSource) => void
  onCancelPassphrase?: () => void
  passphraseBusy?: boolean
}) {
  const [busy, setBusy] = useState(false)
  const [error, setError] = useState<string | null>(null)
  const [copied, setCopied] = useState(false)
  const id = 'mAuth'
  const tab = (mode: AuthMode, label: string) => (
    <button type="button" role="tab" id={`${id}-${mode}`} aria-selected={form.auth === mode}
      aria-controls={`${id}-panel`} className={`btn btn-sm${form.auth === mode ? ' btn-primary' : ''}`}
      disabled={disabled} onClick={() => onChange({ ...form, auth: mode, clearKey: false, password: mode === 'password' ? form.password : '' })}>
      {label}
    </button>
  )
  const discardPending = async () => {
    if (form.pendingKey) await page.discardPendingKey(name, form.pendingKey.token)
  }
  const createKey = async (replace: boolean) => {
    setBusy(true)
    setError(null)
    if (replace) await discardPending()
    const r = await page.createPendingKey(name)
    setBusy(false)
    if (r.ok) {
      onChange({ ...form, auth: 'generate', pendingKey: { token: r.value.pendingKey, publicKey: r.value.publicKey }, clearKey: false })
    } else {
      setError(r.error.message)
    }
  }
  const useNoKey = () => {
    void discardPending()
    onChange({ ...form, auth: 'key', key: '', pendingKey: null, clearKey: existing })
  }
  // The typed path is classified (debounced) so the ed25519 warning appears
  // before Save, without an ssh subprocess on this side.
  useEffect(() => {
    if (form.auth !== 'key') return
    const key = form.key.trim()
    if (key === '') {
      if (form.keyAlgorithm !== null) onChange({ ...form, keyAlgorithm: null })
      return
    }
    let live = true
    const timer = setTimeout(() => {
      void page.classifyKey(key).then((r) => {
        if (live && r.ok) onChange({ ...form, keyAlgorithm: r.value })
      })
    }, 400)
    return () => { live = false; clearTimeout(timer) }
    // eslint-disable-next-line react-hooks/exhaustive-deps -- onChange is a setter; only the path selects the call.
  }, [form.auth, form.key])

  const warning = form.keyAlgorithm === 'ssh-ed25519'
    ? <span className="warn" role="status">{ED25519_WARNING}</span>
    : null

  return (
    <div className="field">
      <span className="t-label" id={`${id}-label`}>Sign in with</span>
      <span className="row" role="tablist" aria-labelledby={`${id}-label`}>
        {tab('key', 'Existing key')}
        {tab('generate', 'Make new key')}
        {tab('password', 'Password')}
      </span>
      <div id={`${id}-panel`} role="tabpanel" aria-labelledby={`${id}-${form.auth}`} tabIndex={0}>
        {form.auth === 'key' ? (
          <div className="col-4">
            <div className="field">
              <label htmlFor="mKey">SSH private key file</label>
              <input id="mKey" className="input mono" type="text" autoComplete="off" spellCheck={false}
                placeholder="An existing key file, or press Create key"
                value={form.key} disabled={disabled}
                aria-describedby="mKeyHint" onChange={(e) => onChange({ ...form, key: e.target.value, clearKey: false })} />
              <span className="hint" id="mKeyHint">
                Name an existing key file to use it
                {form.keySealOwned ? ', or make a new one. This key was made by Seal.' : '.'}
                {' '}A key with a passphrase is asked for its passphrase when you save.
              </span>
            </div>
            {warning}
            {form.keySealOwned ? (
              <div className="row-12">
                <button type="button" className="btn btn-sm" disabled={disabled || !canCreateKey} onClick={() => void createKey(true)}>
                  Create key
                </button>
                <span className="hint">Makes a new ecdsa-sha2-nistp384 key; the stored one is replaced when you save.</span>
              </div>
            ) : null}
            {needsPassphrase && onSubmitPassphrase && onCancelPassphrase
              ? <PassphrasePrompt busy={passphraseBusy ?? false} secrets={secrets} onSubmit={onSubmitPassphrase} onCancel={onCancelPassphrase} />
              : null}
          </div>
        ) : form.auth === 'generate' ? (
          <div className="col-4">
            {form.pendingKey ? (
              <>
                <div className="field">
                  <label htmlFor="mPendingPub">Public key</label>
                  <textarea id="mPendingPub" className="input mono" readOnly rows={3} value={form.pendingKey.publicKey}
                    aria-describedby="mPendingHint" />
                  <span className="hint" id="mPendingHint">Add this line to the machine’s ~/.ssh/authorized_keys. Seal keeps the private half.</span>
                </div>
                <div className="row-12">
                  <button type="button" className="btn btn-sm"
                    onClick={() => {
                      void navigator.clipboard?.writeText(form.pendingKey?.publicKey ?? '').then(() => {
                        setCopied(true)
                        setTimeout(() => setCopied(false), 2000)
                      })
                    }}>{copied ? 'Copied' : 'Copy'}</button>
                  <button type="button" className="btn btn-sm" disabled={busy || !canCreateKey} onClick={() => void createKey(true)}>
                    Create a different key
                  </button>
                  <button type="button" className="btn btn-sm" disabled={busy} onClick={useNoKey}>Use no key</button>
                </div>
              </>
            ) : (
              <div className="col-4">
                <span className="muted">No key yet.</span>
                <span className="hint">Seal makes an ecdsa-sha2-nistp384 key and shows its public half before you save.</span>
                <div className="row-12">
                  <button type="button" className="btn btn-sm btn-primary" disabled={disabled || busy || !canCreateKey} onClick={() => void createKey(false)}>
                    {busy ? 'Making a key…' : 'Create key'}
                  </button>
                  <button type="button" className="btn btn-sm" disabled={busy} onClick={useNoKey}>Use no key</button>
                </div>
              </div>
            )}
            {error ? <span className="bad" role="alert">{error}</span> : null}
          </div>
        ) : (
          <div className="col-4">
            <div className="field">
              <label htmlFor="mPassword">Password</label>
              <input id="mPassword" className="input" type="password" autoComplete="new-password"
                value={form.password} disabled={disabled}
                aria-describedby="mPasswordHint"
                onChange={(e) => onChange({ ...form, password: e.target.value, passwordRevision: form.passwordRevision + 1 })} />
              <span className="hint" id="mPasswordHint">
                {passwordSet ? 'A password is stored. Leave this empty to keep it.' : 'Enter the password Seal should use to sign in.'}
              </span>
            </div>
          </div>
        )}
      </div>
    </div>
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

/**
 * The fields to test before a machine has been saved: the Add form's Test
 * connection sends exactly what is about to be created.
 */
export function unsavedBody(f: MachineForm): NewMachineBody & { name: string } {
  const port = f.port.trim()
  return {
    name: f.name.trim(), host: f.host.trim(), user: f.user.trim(),
    ...(port ? { port: Number(port) } : {}), workspace: f.workspace.trim(),
    ...authField(f),
  }
}
