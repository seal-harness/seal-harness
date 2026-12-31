import { useState } from 'react'
import { createAction } from '../../core/actions/runner'
import { isVaultLocked } from '../../core/api/client'
import {
  addressWarning, emptyNewProvider, newProviderProblem, offerable, providerLabel, OLLAMA_INSTANCE, type NewProviderForm, type ProvidersPage,
} from '../../core/settings/providers'
import { usePorts, useStore } from '../bind/core'
import { SaveFailed, SaveStatus } from './results'
import { VaultLocked } from './VaultLocked'
import { BackToList } from './steps'

/** Per-kind form copy: the placeholder, the key hint and the model hint. */
const COPY: Record<string, { placeholder: string; keyHint: string; modelHint: string }> = {
  'openai-compatible': {
    placeholder: 'https://models.example.com/v1',
    keyHint: ' Leave it empty if your server needs none.',
    modelHint: '',
  },
  [OLLAMA_INSTANCE]: {
    placeholder: 'http://arrakis.local:11434',
    keyHint: ' Leave it empty if your daemon needs none.',
    modelHint: '',
  },
}

/** The New provider form. Nothing typed here is kept anywhere but this form. */
export function NewProviderEditor({ page, onTyped, onCancel }: {
  page: ProvidersPage
  onTyped: (typed: boolean) => void
  onCancel: () => void
}) {
  const ports = usePorts()
  const all = useStore(page.list).data ?? []
  const kinds = offerable(all)
  const [form, setForm] = useState<NewProviderForm>(() => emptyNewProvider(kinds[0]))
  const [at, setAt] = useState(0)
  const [create] = useState(() => createAction(async (f: NewProviderForm) => {
    const r = await page.create(f)
    setAt(ports.clock.now())
    if (r.ok) onTyped(false)
    return r
  }))
  const state = useStore(create)
  const edit = (f: NewProviderForm) => { setForm(f); onTyped(f.name !== '' || f.address !== '' || f.key !== '' || f.model !== '') }
  const custom = form.type === 'openai-compatible' || form.type === OLLAMA_INSTANCE
  const keyless = form.type === OLLAMA_INSTANCE
  const copy = COPY[form.type]
  const problem = newProviderProblem(form, all)
  const locked = (state.phase === 'failed' || state.phase === 'refused') && isVaultLocked(state.error)
  return (
    <div className="editor">
      <div className="page-head">
        <BackToList />
        <h2 className="t-head">New provider</h2>
        <span className="t-meta">Nothing is created until you press Create provider</span>
      </div>
      <div className="editor-body">
        {locked ? <VaultLocked what="the provider was not created. What you typed is still in the form" onReopen={page.reopenVault} /> : null}
        <div className="editor-form">
          <div className="field">
            <label htmlFor="nType">Provider</label>
            <select id="nType" className="select" value={form.type} onChange={(e) => {
              const type = e.target.value
              edit({ ...form, type, ...(type === OLLAMA_INSTANCE ? { key: '' } : {}) })
            }}>
              {kinds.map((k) => <option key={k} value={k}>{k === 'openai-compatible' ? 'OpenAI-compatible (your own server)' : k === OLLAMA_INSTANCE ? 'Ollama (another machine)' : providerLabel({ name: k })}</option>)}
            </select>
          </div>
          {custom ? (
            <>
              <div className="field">
                <label htmlFor="nName">Name</label>
                <input id="nName" className="input mono" type="text" autoComplete="off" spellCheck={false} value={form.name} onChange={(e) => edit({ ...form, name: e.target.value })} aria-describedby="nNameHint" />
                <span className="hint" id="nNameHint">Lowercase letters, digits and dashes. It can't be changed later.</span>
              </div>
              <div className="field">
                <label htmlFor="nAddr">Address</label>
                <input id="nAddr" className="input" type="text" inputMode="url" autoComplete="off" spellCheck={false} placeholder={copy?.placeholder ?? 'https://models.example.com/v1'} value={form.address} onChange={(e) => edit({ ...form, address: e.target.value })} aria-describedby="nAddrHint" />
                {addressWarning(form.address)
                  ? <span className="hint warn" id="nAddrHint">{addressWarning(form.address)}</span>
                  : <span className="hint" id="nAddrHint">Use https, unless it runs on this machine or on a network you trust.</span>}
              </div>
            </>
          ) : null}
          {keyless ? null : (
            <div className="field">
              <label htmlFor="nKey">API key</label>
              <input id="nKey" className="input" type="password" autoComplete="new-password" spellCheck={false} value={form.key} onChange={(e) => edit({ ...form, key: e.target.value })} aria-describedby="nKeyHint" />
              <span className="hint" id="nKeyHint">Stored in the vault. It is never shown again and never kept as a draft.{copy?.keyHint ?? ''}</span>
            </div>
          )}
          <div className="field">
            <label htmlFor="nModel">Default model</label>
            <input id="nModel" className="input mono" type="text" autoComplete="off" spellCheck={false} value={form.model} onChange={(e) => edit({ ...form, model: e.target.value })} aria-describedby="nModelHint" />
            <span className="hint" id="nModelHint">Type the name exactly as the provider writes it.{custom ? (copy?.modelHint ?? '') : ' Leave it empty to use the one Seal suggests.'}</span>
          </div>
        </div>
      </div>
      {locked ? null : <SaveFailed state={state} at={at} title="The provider was not created" revert={false} />}
      <div className="editor-actions">
        <div className="editor-status" role="status">
          {state.phase === 'pending' || state.phase === 'unknown' ? <SaveStatus state={state} at={at} what="the provider" />
            : <span className="hint" id="nWhy">{problem ?? 'Nothing is stored until you press Create provider.'}</span>}
        </div>
        <button type="button" className="btn btn-primary" disabled={problem !== null || state.phase === 'pending'} aria-describedby="nWhy" onClick={() => void create.start(form)}>Create provider</button>
        <button type="button" className="btn" onClick={onCancel}>Cancel</button>
      </div>
    </div>
  )
}
