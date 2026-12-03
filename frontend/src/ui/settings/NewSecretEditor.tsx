import { useState } from 'react'
import { createAction } from '../../core/actions/runner'
import { secretNameProblem, secretValueProblem, type SecretsPage } from '../../core/settings/secrets'
import { usePorts, useStore } from '../bind/core'
import { ConfirmDialog } from './ConfirmDialog'
import { Warn } from './icons'
import { SaveFailed, SaveStatus } from './results'
import { BackToList } from './steps'

/** The Add secret form. Nothing typed here is kept anywhere but this form. */
export function NewSecretEditor({ page, onTyped, onCancel }: { page: SecretsPage; onTyped: (typed: boolean) => void; onCancel: () => void }) {
  const ports = usePorts()
  useStore(page.list)
  const [name, setName] = useState('')
  const [value, setValue] = useState('')
  const [asking, setAsking] = useState(false)
  const [at, setAt] = useState(0)
  const [add] = useState(() => createAction(async (a: { name: string; value: string; confirmed: boolean }) => {
    const r = await page.add(a.name, a.value, a.confirmed)
    setAt(ports.clock.now())
    setAsking(false)
    if (r.ok) onTyped(false)
    return r
  }))
  const adding = useStore(add)
  const n = name.trim()
  const problem = secretNameProblem(n) ?? secretValueProblem(value)
  const taken = problem === null && page.exists(n)
  const typed = (nm: string, v: string) => { setName(nm); setValue(v); onTyped(nm !== '' || v !== '') }
  const save = () => (taken ? setAsking(true) : void add.start({ name: n, value, confirmed: false }))
  return (
    <div className="editor">
      <div className="page-head"><BackToList /><h2 className="t-head">Add secret</h2></div>
      <div className="editor-body">
        <div className="editor-form">
          <div className="field">
            <label htmlFor="newName">Name</label>
            <input id="newName" className="input mono" type="text" autoComplete="off" spellCheck={false} value={name} onChange={(e) => typed(e.target.value, value)} aria-describedby="newNameHint" />
            <span className="hint" id="newNameHint">Letters, digits, dashes and underscores. A name cannot be changed later.</span>
          </div>
          {taken ? (
            <div className="notice">
              <span className="warn" role="img" aria-label="Attention" style={{ display: 'flex', height: 20, alignItems: 'center' }}><Warn /></span>
              <div className="col-4"><span className="t-label">A secret with this name already exists</span><span className="muted">Saving replaces its value.</span></div>
            </div>
          ) : null}
          <div className="field">
            <label htmlFor="newValue">Value</label>
            <input id="newValue" className="input" type="password" autoComplete="new-password" spellCheck={false} value={value} onChange={(e) => typed(name, e.target.value)} aria-describedby="newValueHint" />
            <span className="hint" id="newValueHint">Shown as dots. After saving, the value is never shown again and this field is cleared.</span>
          </div>
          <p className="t-meta">Values are encrypted in the vault on this machine.</p>
        </div>
      </div>
      <SaveFailed state={adding} at={at} title="The secret was not saved" revert={false} />
      <div className="editor-actions">
        <div className="editor-status" role="status">
          {adding.phase === 'pending' || adding.phase === 'unknown' ? <SaveStatus state={adding} at={at} what="the secret" />
            : <span className="hint" id="whyNot">{problem ?? 'Nothing is stored until you save.'}</span>}
        </div>
        <button type="button" className="btn btn-primary" disabled={problem !== null || adding.phase === 'pending'} aria-describedby="whyNot" onClick={save}>Save secret</button>
        <button type="button" className="btn" onClick={onCancel}>Cancel</button>
      </div>
      {asking ? (
        <ConfirmDialog
          title={<>Replace <span className="mono">{n}</span>?</>}
          confirm="Replace value"
          busy={adding.phase === 'pending'}
          onConfirm={() => void add.start({ name: n, value, confirmed: true })}
          onCancel={() => setAsking(false)}
        >
          <p className="muted">A secret with this name is already stored. Saving puts the value you typed in its place.</p>
          <ul className="muted" style={{ paddingLeft: 20 }}>
            <li>The current value is lost. It cannot be shown or brought back.</li>
            <li>Whatever uses this secret gets the new value at once. Seal can't tell what that is.</li>
          </ul>
        </ConfirmDialog>
      ) : null}
    </div>
  )
}
