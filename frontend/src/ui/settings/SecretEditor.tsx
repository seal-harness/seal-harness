import { useState } from 'react'
import { createAction } from '../../core/actions/runner'
import { secretValueProblem, type SecretsPage } from '../../core/settings/secrets'
import { usePorts, useStore } from '../bind/core'
import { ConfirmDialog } from './ConfirmDialog'
import { SaveFailed, SaveStatus } from './results'
import { BackToList } from './steps'

/**
 * One secret. The stored value is never shown; a new value is typed into a
 * write-only field, sent once, and cleared after Seal confirms it.
 */
export function SecretEditor({ name, page, onTyped }: { name: string; page: SecretsPage; onTyped: (typed: boolean) => void }) {
  const ports = usePorts()
  const [value, setValue] = useState('')
  const [at, setAt] = useState(0)
  const [asking, setAsking] = useState(false)
  const type = (v: string) => { setValue(v); onTyped(v !== '') }
  const [replace] = useState(() => createAction(async (v: string) => {
    const r = await page.replace(name, v)
    setAt(ports.clock.now())
    if (r.ok) type('')
    return r
  }))
  const [remove] = useState(() => createAction(async () => {
    const r = await page.remove(name)
    setAt(ports.clock.now())
    setAsking(false)
    if (r.ok) onTyped(false)
    return r
  }))
  const replacing = useStore(replace)
  const removing = useStore(remove)
  return (
    <div className="editor">
      <div className="page-head"><BackToList /><h2 className="t-head mono">{name}</h2></div>
      <div className="editor-body">
        <div className="editor-form">
          <div className="field">
            <label htmlFor="secName">Name</label>
            <input id="secName" className="input mono" type="text" value={name} readOnly aria-describedby="secNameHint" />
            <span className="hint" id="secNameHint">Names cannot be changed. To rename, add a new secret and delete this one.</span>
          </div>
          <div className="field">
            <label htmlFor="secValue">New value</label>
            <input id="secValue" className="input" type="password" autoComplete="new-password" spellCheck={false} value={value} onChange={(e) => type(e.target.value)} aria-describedby="secValueHint" />
            <span className="hint" id="secValueHint">The stored value is never shown. Typing a new value replaces it.</span>
          </div>
          <p className="t-meta">Values are encrypted in the vault on this machine.</p>
        </div>
      </div>
      <SaveFailed state={replacing} at={at} title="The value was not replaced" revert={false} />
      <SaveFailed state={removing} at={at} title="The secret was not deleted" revert={false} />
      <div className="editor-actions">
        <div className="editor-status" role="status">
          {replacing.phase === 'pending' || replacing.phase === 'unknown' || (replacing.phase === 'done' && !value)
            ? <SaveStatus state={replacing} at={at} what="the value" />
            : <span className="hint">{value && !value.trim() ? secretValueProblem(value) : value ? 'Nothing is stored until you press Replace value. The typed value is lost if you leave.' : 'Type a new value to replace the stored one.'}</span>}
        </div>
        <button type="button" className="btn btn-primary" disabled={secretValueProblem(value) !== null || replacing.phase === 'pending'} onClick={() => void replace.start(value)}>Replace value</button>
        <button type="button" className="btn btn-danger push" onClick={() => setAsking(true)}>Delete secret</button>
      </div>
      {asking ? (
        <ConfirmDialog
          title={<>Delete <span className="mono">{name}</span>?</>}
          confirm="Delete secret"
          busy={removing.phase === 'pending'}
          onConfirm={() => void remove.start(undefined)}
          onCancel={() => setAsking(false)}
        >
          <p className="muted">Seal can't tell what uses this secret. A provider, repository or channel that reads it stops working the next time it needs it.</p>
          <p className="muted">This cannot be undone. The value is never shown, so it cannot be copied out first. To use it again, add the secret again with the same name.</p>
        </ConfirmDialog>
      ) : null}
    </div>
  )
}
