import { useState } from 'react'
import { createSecretsPage } from '../../core/settings/secrets'
import { shown, type Selection } from '../../core/settings/selection'
import { usePorts, useStore } from '../bind/core'
import { Plus } from './icons'
import { ItemRow } from './ItemRow'
import { NewSecretEditor } from './NewSecretEditor'
import { SecretEditor } from './SecretEditor'
import { EditorEmpty, EditorLoadFailed, EditorLoading, ListColumn, ListEmpty } from './states'
import { useLeaveGuard } from './useLeaveGuard'

export function SecretsPage() {
  const ports = usePorts()
  const [page] = useState(() => createSecretsPage(ports))
  const state = useStore(page.list)
  const chosen = useStore(page.selection)
  const [typed, setTyped] = useState(false)
  useLeaveGuard(typed)
  const secrets = state.data ?? []
  const sel = shown(chosen, secrets.map((s) => s.name))
  const choose = (s: Selection) => {
    if (typed && !window.confirm('Leave without saving? The value you typed is not kept.')) return
    setTyped(false)
    page.selection.choose(s)
  }
  const startNew = () => choose({ kind: 'new' })
  const make = <button type="button" className="btn btn-sm push" onClick={startNew}><Plus />Add secret</button>
  return (
    <>
      <ListColumn title="Secrets" noun="Secrets" state={{ phase: state.phase, hasData: state.data !== undefined }} count={secrets.length} action={make}>
        {sel.kind === 'new' ? <ItemRow title="New secret" meta="Fill in the form" active onOpen={startNew}><span className="unsaved push">Not saved</span></ItemRow> : null}
        {secrets.length === 0 ? (
          <ListEmpty title="No secrets yet" text="A secret is a value such as an API key or token, kept encrypted in the vault. Providers, repositories and channels refer to it by name.">
            {sel.kind === 'new' ? null : <button type="button" className="btn btn-primary" onClick={startNew}><Plus />Add a secret</button>}
          </ListEmpty>
        ) : secrets.map((s) => (
          <ItemRow key={s.name} title={s.name} mono active={sel.kind === 'item' && sel.id === s.name} onOpen={() => choose({ kind: 'item', id: s.name })} />
        ))}
      </ListColumn>
      {sel.kind === 'new' && state.data !== undefined ? <NewSecretEditor page={page} onTyped={setTyped} onCancel={() => choose({ kind: 'none' })} />
        : sel.kind === 'item' ? <SecretEditor key={sel.id} name={sel.id} page={page} onTyped={setTyped} />
        : state.data !== undefined ? <EditorEmpty text="Nothing to edit yet. A new secret opens here." />
        : state.phase === 'failed' ? <EditorLoadFailed what="secrets" error={state.error} onRetry={page.list.reload} />
        : <EditorLoading text="Loading secrets…" />}
    </>
  )
}
