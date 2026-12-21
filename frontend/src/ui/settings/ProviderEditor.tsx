import { useState } from 'react'
import { createAction } from '../../core/actions/runner'
import { isVaultLocked } from '../../core/api/client'
import type { Provider, ProviderTest } from '../../core/api/providers'
import {
  addressWarning, changeOf, changeProblem, editorStatus, formOf, hasAddress, modelSuggestions, providerLabel, providerPill, testStillHolds, type ProviderForm, type ProvidersPage,
} from '../../core/settings/providers'
import { usePorts, useStore } from '../bind/core'
import { ConfirmDialog } from './ConfirmDialog'
import { DefaultToggle } from './DefaultToggle'
import { ModelTags } from './ModelTags'
import { ProviderTestResult } from './ProviderTestResult'
import { SaveFailed, SaveStatus } from './results'
import { StatePill } from './StatePill'
import { VaultLocked } from './VaultLocked'
import { BackToList } from './steps'

function keyPlaceholder(p: Provider): string {
  if (p.auth === 'api-key') return 'A key is saved. Type a new one to replace it.'
  if (p.auth === 'oauth') return 'Signed in. Type an API key to use one instead.'
  if (p.auth === 'vault-locked') return "The vault is locked, so Seal can't tell whether a key is saved."
  return 'No key saved yet.'
}

/**
 * One provider. The key field is write-only: it starts empty, is sent once
 * on Save, and is cleared after Seal confirms it. Test uses the saved key.
 */
export function ProviderEditor({ provider: p, page, onTyped }: { provider: Provider; page: ProvidersPage; onTyped: (typed: boolean) => void }) {
  const ports = usePorts()
  const [form, setForm] = useState<ProviderForm>(() => formOf(p))
  const [at, setAt] = useState(0)
  const [asking, setAsking] = useState(false)
  const [tested, setTested] = useState<ProviderTest | null>(null)
  /** The status line shows the result of the action pressed last. */
  const [last, setLast] = useState<'save' | 'test'>('save')
  const edit = (f: ProviderForm) => { setForm(f); onTyped(f.key !== '' || Object.keys(changeOf(p, f)).length > 0) }
  const [save] = useState(() => createAction(async (f: ProviderForm) => {
    const r = await page.save(p.name, f)
    setAt(ports.clock.now())
    if (r.ok) { setForm(formOf(r.value)); onTyped(false) }
    return r
  }))
  const [test] = useState(() => createAction(async () => {
    setTested(null)
    const r = await page.test(p.name)
    if (r.ok) setTested(r.value)
    return r
  }))
  // "is the built-in Ollama" is the NAME, never the type: an instance has
  // type 'ollama' AND its own name.
  const builtInOllama = p.name === 'ollama'
  const ollamaInstance = p.type === 'ollama' && !builtInOllama
  const [remove] = useState(() => createAction(async () => {
    const r = await (builtInOllama ? page.reset(p.name) : page.remove(p.name))
    setAt(ports.clock.now())
    setAsking(false)
    if (r.ok) {
      onTyped(false)
      // The list was loaded again; the form shows what Seal has now.
      const now = builtInOllama ? page.list.get().data?.find((x) => x.name === p.name) : undefined
      if (now) setForm(formOf(now))
    }
    return r
  }))
  const saving = useStore(save)
  const testing = useStore(test)
  const removing = useStore(remove)
  const changed = Object.keys(changeOf(p, form)).length > 0
  const problem = changeProblem(p, form)
  // A failed test is newer than the state in the list, which may still say Running. A save that
  // changes the key or the address clears it; any other save leaves it true, so it stays shown.
  const testFailed = testing.phase === 'failed' || testing.phase === 'refused' || testing.phase === 'unknown' || (testing.phase === 'done' && tested?.ok === false)
  const shows = editorStatus({ saving: saving.phase, testing: testing.phase, testFailed, last, changed })
  const pill = testFailed ? { text: 'Test failed', tone: 'bad' as const } : providerPill(p)
  const lockedSave = (saving.phase === 'failed' || saving.phase === 'refused') && isVaultLocked(saving.error)
  const name = providerLabel(p)
  // What the provider listed: from the test just run, else what Seal last fetched.
  const listed = tested?.ok && tested.modelNames.length > 0 ? tested.modelNames : p.listedModels
  return (
    <div className="editor">
      <div className="page-head">
        <BackToList />
        <h2 className="t-head">{name}</h2>
        {p.isDefault ? <span className="pill pill-acc">Default</span> : null}
        {pill ? <StatePill {...pill} /> : null}
        {changed ? <span className="unsaved">Unsaved</span> : null}
      </div>
      <div className="editor-body">
        {p.auth === 'vault-locked' || lockedSave
          ? <VaultLocked what={lockedSave ? 'the key was not saved. It is still in the form' : `Seal can't use ${name} now`} onReopen={page.reopenVault} />
          : null}
        <div className="editor-form">
          {p.auth === 'keyless' ? <p className="muted">{builtInOllama ? 'Ollama on this machine needs no key.' : 'This Ollama needs no key.'}</p> : (
            <div className="field">
              <label htmlFor="prKey">API key</label>
              <input id="prKey" className="input" type="password" autoComplete="new-password" spellCheck={false} value={form.key}
                placeholder={keyPlaceholder(p)} onChange={(e) => edit({ ...form, key: e.target.value })} aria-describedby="prKeyHint" />
              <span className="hint" id="prKeyHint">Stored in the vault and never shown again. Leave empty to keep the current key.</span>
            </div>
          )}
          {hasAddress(p) ? (
            <div className="field">
              <label htmlFor="prAddr">Address</label>
              <input id="prAddr" className="input" type="text" inputMode="url" autoComplete="off" spellCheck={false} value={form.address}
                placeholder={ollamaInstance ? 'http://arrakis.local:11434' : p.requiresBaseUrl ? 'https://models.example.com/v1' : 'Empty: its usual address'} onChange={(e) => edit({ ...form, address: e.target.value })}
                aria-describedby="prAddrHint" />
              {addressWarning(form.address) ? <span className="hint warn" id="prAddrHint">{addressWarning(form.address)}</span>
                : <span className="hint" id="prAddrHint">{ollamaInstance ? 'Where Ollama answers.' : p.requiresBaseUrl ? 'Where your server answers.' : `Leave empty to use ${name}'s usual address${p.name === 'ollama' ? ' on this machine' : ''}.`}</span>}
            </div>
          ) : null}
          <div className="field">
            <label htmlFor="prModel">Default model</label>
            <input id="prModel" className="input mono" type="text" autoComplete="off" spellCheck={false} list="prModelList" value={form.defaultModel}
              onChange={(e) => edit({ ...form, defaultModel: e.target.value })} aria-describedby="prModelHint" />
            <datalist id="prModelList">{modelSuggestions(form.models, listed).map((m) => <option key={m} value={m} />)}</datalist>
            <span className="hint" id="prModelHint">{listed.length > 0 ? 'Pick one the provider listed, or type the name exactly as the provider writes it.' : 'Type the name exactly as the provider writes it.'}</span>
          </div>
          <ModelTags models={form.models} listed={listed} onChange={(models) => edit({ ...form, models })} />
          <DefaultToggle provider={p} onMake={() => page.makeDefault(p.name)} />
        </div>
      </div>
      {lockedSave ? null : <SaveFailed state={saving} at={at} />}
      <SaveFailed state={removing} at={at} title={builtInOllama ? `${name} was not reset` : 'The provider was not removed'} revert={false} />
      <div className="editor-actions">
        <div className="editor-status" role="status">
          {shows === 'save' ? <SaveStatus state={saving} at={at} what="the change" />
            : shows === 'test' ? <ProviderTestResult name={name} keyless={p.auth === 'keyless'} state={testing} result={tested} />
            : <span className="hint" id="prWhy">{problem ?? (form.key ? 'Test connection uses the saved key. Save the new key first to test it.' : changed ? 'Nothing is stored until you press Save changes.' : '')}</span>}
        </div>
        <button type="button" className="btn btn-primary" disabled={!changed || problem !== null || saving.phase === 'pending'} onClick={() => { setLast('save'); if (!testStillHolds(changeOf(p, form))) { test.reset(); setTested(null) } void save.start(form) }}>Save changes</button>
        {changed ? <button type="button" className="btn" onClick={() => edit(formOf(p))}>Revert</button> : null}
        <button type="button" className="btn" disabled={form.key !== '' || testing.phase === 'pending'} aria-describedby="prWhy" onClick={() => { setLast('test'); void test.start(undefined) }}>Test connection</button>
        <button type="button" className="btn btn-danger push" onClick={() => setAsking(true)}>{builtInOllama ? 'Reset to defaults' : 'Remove provider'}</button>
      </div>
      {asking && builtInOllama ? (
        <ConfirmDialog title={<>Reset {name}?</>} confirm="Reset to defaults" busy={removing.phase === 'pending'}
          onConfirm={() => void remove.start(undefined)} onCancel={() => setAsking(false)}>
          <p className="muted">Seal forgets the address, default model and models you saved for {name}, and uses Ollama on this machine with its own default model again.</p>
          <ul className="muted" style={{ paddingLeft: 20 }}>
            {p.isDefault ? <li>New sessions have no provider until you choose one for them.</li> : null}
            <li>Models already downloaded into Ollama are not touched.</li>
          </ul>
        </ConfirmDialog>
      ) : asking ? (
        <ConfirmDialog title={<>Remove {name}?</>} confirm="Remove provider" busy={removing.phase === 'pending'}
          onConfirm={() => void remove.start(undefined)} onCancel={() => setAsking(false)}>
          <p className="muted">This removes {name}'s key from the vault{(p.type === 'openai-compatible' && p.name !== 'openai-compatible') || ollamaInstance ? ' and its settings' : ''}. Other providers and secrets are not touched.</p>
          <ul className="muted" style={{ paddingLeft: 20 }}>
            <li>Agents and sessions that use {name} stop working until it is set up again.</li>
            {p.isDefault ? <li>New sessions have no provider until you choose another one for them.</li> : null}
            <li>If Seal can't remove the key, nothing is changed.</li>
          </ul>
        </ConfirmDialog>
      ) : null}
    </div>
  )
}
